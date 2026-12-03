<?php
//
// Action Information. The details view for one or more Action History rows
// (the "Get Info" target): the per-endpoint transfer progress of each
// action, rendered client-side by LuminumTable from the JSON served by
// /api/actionhistory.php?action=... and kept live via AJAX polling (one
// second while the action is not complete; a finished action's polling
// stops after its first data load, and the manual refresh keeps working).
//
// Each selected action renders as one stacked section: a right-aligned
// Pause/Stop button row (disabled stubs for now - the pause label flips to
// Resume while the action is paused, and the pause button is permanently
// disabled once the action is stopped or complete), the blue content box,
// and the endpoint table below it. The upper half of the box is split in
// two by a narrow vertical divider: the left side carries one horizontal
// progress bar per endpoint status - Waiting (dark gray), Downloading
// (dark blue), Running (medium blue), Completed (green), Expired (yellow),
// Failed (red) - each scaled from 0 to the total number of endpoints
// targeted by the action; the right side carries the action details in a
// vertical list (Action Name, Action ID, Status, Package - with a link to
// the package's Get Info page - Issuer, Interval, Distribute Over, Start
// Time, End Time, Description; the no-backing-data fields show a
// placeholder). The endpoint table (checkbox, Computer Name, Action
// Status - the two data columns are equal width and left-justified) has
// one row per endpoint - the same data the bars count - the standard top
// row (refresh, displayed-of-total Items, text filter) and a "Get Action
// Logs" button in the standard button position, enabled once one or more
// endpoints are selected. The footer carries the action's completion
// clock: it ticks from the action's start (the first enqueued command's
// server timestamp, skew-corrected against the server clock each poll, so
// it stays accurate across page navigations) until every endpoint is
// terminal, then reads the action's total duration (the last terminal
// transfer minus the start). The PHP here is only the page shell; all
// data flows through the API.
//
// The page supports stacked details for multiple actions: the Action
// History page's "Get Info" passes the selected action ids as one
// comma-separated action= parameter (PHP collapses repeated keys, so a
// list travels in a single value). Keep the well-formed ids in order,
// de-duplicated.
$raw = isset($_GET['action']) && is_string($_GET['action']) ? $_GET['action'] : '';
$raw = array_filter(array_map('trim', explode(',', $raw)));
$actions = array();
foreach ($raw as $a) {
	if (is_string($a)
		&& preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i', $a)
		&& !in_array($a, $actions, true)) {
		$actions[] = $a;
	}
}
?>
<div class="content">
	<h1>Action Information</h1>

	<?php if (count($actions) === 0): ?>
	<p style="font-weight: normal;">No action was specified. <a href="/index.php?view=actionhistory">Back to Action History</a></p>
	<?php else: ?>

	<?php foreach ($actions as $i => $action): ?>
	<div class="pagecol" style="<?php if ($i > 0) { print 'margin-top: 20px;'; } ?>">
		<!-- The Pause/Stop row: disabled stubs for now, right-aligned to
		     the box's right edge (the pagecol shares the box's width).
		     The pause label and the permanent disable track the action's
		     state in JS. -->
		<div class="pageactions">
			<button id="aipause-<?php print $i; ?>" class="formgo" style="margin-right: 0;" disabled="disabled">Pause Action</button>
			<button id="aistop-<?php print $i; ?>" class="formgo" style="margin-right: 0;" disabled="disabled">Stop Action</button>
		</div>
		<div class="module-content">
			<!-- The upper half: the endpoint status bars (left) and the action
			     details (right), split by a narrow vertical divider. -->
			<div style="display: flex; align-items: stretch; margin-top: 10px;">
				<div style="flex: 1; min-width: 0; display: flex; flex-direction: column; justify-content: center; gap: 10px; padding-right: 15px;">
					<?php
					// The six endpoint statuses, in bar order, with their fill
					// colors. The labels carry the detail list's size/weight
					// and a colon; the track is a light gray so every fill
					// (the darkest is the Waiting #555) reads against it.
					$ai_bars = [
						['waiting', 'Waiting:', '#555'],
						['downloading', 'Downloading:', '#1f4e79'],
						['running', 'Running:', '#4a90d9'],
						['completed', 'Completed:', '#0ec940'],
						['expired', 'Expired:', '#f0ad4e'],
						['failed', 'Failed:', '#cf1104'],
					];
					foreach ($ai_bars as $bar):
						list($key, $label, $color) = $bar;
						?>
					<div style="display: flex; align-items: center; gap: 8px;">
						<span style="width: 110px; text-align: right; font-weight: bold; font-size: 14px;"><?php print $label; ?></span>
						<div style="flex: 1; height: 18px; background-color: #999; border-radius: 3px; overflow: hidden;">
							<div id="aibar-<?php print $key; ?>-<?php print $i; ?>" style="height: 100%; width: 0%; background-color: <?php print $color; ?>;"></div>
						</div>
						<span id="aicount-<?php print $key; ?>-<?php print $i; ?>" style="width: 24px; font-weight: normal;">0</span>
					</div>
					<?php endforeach; ?>
				</div>
				<div style="width: 2px; background-color: #8aa8c8; margin: 5px 0;"></div>
				<div style="flex: 1; min-width: 0; display: flex; flex-direction: column; justify-content: center; gap: 8px; padding-left: 15px;">
					<?php
					// The action details, in list order. The placeholder rows
					// (Action Name, Interval, Distribute Over, Description)
					// carry no backing data yet; the API serves null and the
					// JS shows an em dash. The Package row additionally
					// carries the openlink to the package's Get Info page.
					$ai_details = [
						['ainame', 'Action Name:'],
						['aiactionid', 'Action ID:'],
						['aistatus', 'Status:'],
						['aipackage', 'Package:'],
						['aiissuer', 'Issuer:'],
						['aiinterval', 'Interval:'],
						['aidistribute', 'Distribute Over:'],
						['aistart', 'Start Time:'],
						['aiend', 'End Time:'],
						['aidescription', 'Description:'],
					];
					foreach ($ai_details as $det):
						list($id, $label) = $det;
						?>
					<div style="display: flex; align-items: baseline; gap: 8px;">
						<span style="width: 130px; text-align: right; font-weight: bold; font-size: 14px;"><?php print $label; ?></span>
						<span id="<?php print $id; ?>-<?php print $i; ?>" style="font-weight: normal; word-break: break-all;">&mdash;</span>
						<?php if ($id === 'aipackage'): ?>
						<!-- The package's Get Info page link (the reserved
						     info URL; the page is built later): hidden until
						     the API reports a package id. The icon is sized
						     to the text's height and centered on the row. -->
						<a id="aipkglink-<?php print $i; ?>" href="#" style="display: none; align-self: center;"><img src="icons/openlink.png" alt="Get Info" title="Get Info" style="height: 16px; width: auto;"></a>
						<?php endif; ?>
					</div>
					<?php endforeach; ?>
				</div>
			</div>

			<!-- The lower half: the standard endpoint table and its button. -->
			<div class="pageactions">
				<button id="getlogs-<?php print $i; ?>" class="formgo" style="margin-top: 5px; margin-right: 0;" disabled="disabled">Get Action Logs</button>
			</div>
			<table id="aitable-<?php print $i; ?>" style="margin-top: 10px; table-layout: fixed;">
			<colgroup><col style="width: 32px;"><col><col></colgroup>
			<tr class="luminum-bar"><td colspan="3"><div style="position: absolute; padding-top: 5px; padding-left: 5px;"><img id="airefresh-<?php print $i; ?>" src="icons/refresh.png" style="cursor: pointer; width: 15px; height: 15px; vertical-align: top;" onclick="AI_PAGES[<?php print $i; ?>].refresh()">&nbsp;&nbsp;<span id="aiviscount-<?php print $i; ?>">0</span> of <span id="aitotcount-<?php print $i; ?>">0</span> Items <span id="aiselcount-<?php print $i; ?>"></span></div><div style="float: right; text-align: right; padding-right: 5px;">Filter: <input type="text" id="aifilter-<?php print $i; ?>" style="font-size: 15px; padding: 3px; margin-top: 0;" maxlength="64"></div></td></tr>
			<tbody id="aitable-head-<?php print $i; ?>"></tbody>
			<tbody data-luminum-body id="aitable-body-<?php print $i; ?>"></tbody>
			<tr class="luminum-bar" style="height: 35px;"><td colspan="3"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i><span id="aifootprefix-<?php print $i; ?>">Action Running...</span> <span id="aiqueryms-<?php print $i; ?>">0.00</span> Seconds</i></div></td></tr>
			</table>
		</div>
	</div>
	<?php endforeach; ?>
	<?php endif; ?>
</div>

<?php if (count($actions) > 0): ?>
<script src="layout/table.js"></script>
<script>
'use strict';

var AI_ACTIONS = <?php print json_encode($actions); ?>;

// The endpoint statuses, in bar order: the key (the bar/count element
// suffix) and the API status string (the bars' fill colors live in the
// page markup).
var AI_STATUSES = [
	{ key: 'waiting', label: 'Waiting' },
	{ key: 'downloading', label: 'Downloading' },
	{ key: 'running', label: 'Running' },
	{ key: 'completed', label: 'Completed' },
	{ key: 'expired', label: 'Expired' },
	{ key: 'failed', label: 'Failed' }
];

// One controller per stacked action section; the refresh icon's inline
// onclick reaches its section through this array.
var AI_PAGES = [];

function aiCreate(idx, actionId) {
	// The two data columns are both flexible: under table-layout: fixed
	// they split the table's leftover width equally, and neither sets a
	// text-align, so both columns are left-justified.
	var config = {
		emptyMessage: 'No endpoints',
		searchKeys: ['hostname', 'status'],
		columns: [
			{ type: 'checkbox', width: '15px', inputClass: 'airow', idPrefix: 'ID',
			  header: '<input id="aiselectall-' + idx + '" type="checkbox">' },
			{ key: 'hostname', label: 'Computer Name' },
			{ key: 'status', label: 'Action Status',
			  render: function (row) { return LuminumTable.escapeHTML(row.status); } }
		]
	};

	var state = { selected: {}, text: '', sort: null };
	var action = null;
	var tableEl = document.getElementById('aitable-' + idx);
	var tableBody = tableEl.querySelector('tbody[data-luminum-body]');
	var clock = { skew: 0, ticker: null };
	var poller = null;

	function byId(id) { return document.getElementById(id + '-' + idx); }

	// The endpoint status bars: each bar's track spans 0..total endpoints, so
	// the fill is the status's share of the action's endpoints.
	function bars(a) {
		var counts = {};
		AI_STATUSES.forEach(function (s) { counts[s.label] = 0; });
		var list = a.endpointlist || [];
		list.forEach(function (e) {
			if (counts.hasOwnProperty(e.status)) { counts[e.status]++; }
		});
		var total = list.length;
		AI_STATUSES.forEach(function (s) {
			var fill = byId('aibar-' + s.key);
			var count = byId('aicount-' + s.key);
			if (fill) { fill.style.width = (total > 0 ? Math.round((counts[s.label] / total) * 10000) / 100 : 0) + '%'; }
			if (count) { count.textContent = counts[s.label]; }
		});
	}

	// The action details list. The values are plain text (no status
	// coloring); the placeholder fields (Action Name, Interval, Distribute
	// Over, Description) have no backing data yet and show an em dash. The
	// Package row carries the openlink to the package's Get Info page (the
	// reserved info URL) once the API reports a package id.
	function details(a) {
		byId('ainame').textContent = a.name || '—';
		byId('aiactionid').textContent = a.action || '—';
		byId('aistatus').textContent = a.actionstatus || '—';
		byId('aipackage').textContent = a.package || '—';
		var link = byId('aipkglink');
		if (a.pkgid) {
			link.href = '/index.php?view=packages&action=info&id=' + a.pkgid;
			link.style.display = '';
		} else {
			link.style.display = 'none';
		}
		byId('aiissuer').textContent = a.issuer || '—';
		byId('aiinterval').textContent = a.interval || '—';
		byId('aidistribute').textContent = a.distribute || '—';
		byId('aistart').textContent = a.created || '—';
		byId('aiend').textContent = a.ended || '—';
		byId('aidescription').textContent = a.description || '—';
	}

	// The Pause/Stop row is a disabled stub for now; the pause label tracks
	// the action's state (Resume while it is paused) so the wiring is an
	// enable when the backend lands.
	function pauseStop(a) {
		byId('aipause').textContent = (a.status === 'PAUSED') ? 'Resume Action' : 'Pause Action';
	}

	// The action's endpoint rows (LuminumTable keys the checkbox on row.id, so
	// the endpoint's UID is carried as the row id).
	function rows() {
		if (!action) { return []; }
		return (action.endpointlist || []).map(function (e) {
			return { id: e.uid, hostname: e.hostname, status: e.status };
		});
	}

	// Re-render the table and the top row's counters (displayed of total,
	// selected) from the current data + state - the same pattern as the
	// Action History page.
	function apply() {
		var rs = rows();
		LuminumTable.render(tableEl, config, { rows: rs }, state);
		var visible = LuminumTable.filterRows(rs, config, state);
		var sel = 0;
		rs.forEach(function (r) { if (state.selected[r.id]) { sel++; } });
		byId('aiviscount').textContent = visible.length;
		byId('aitotcount').textContent = rs.length;
		byId('aiselcount').textContent = sel > 0 ? '(' + sel + ' Selected)' : '';
		var all = byId('aiselectall');
		if (all) { all.checked = visible.length > 0 && visible.every(function (r) { return state.selected[r.id]; }); }
		updateButtons();
	}

	// The "Get Action Logs" button tracks the table selection: enabled once
	// one or more endpoints are selected. (The logs page it opens is built
	// later; the button only enables for now.)
	function updateButtons() {
		var sel = 0;
		rows().forEach(function (r) {
			if (state.selected[r.id]) { sel++; }
		});
		byId('getlogs').disabled = sel === 0;
	}

	// --- the action completion clock -------------------------------------------
	// The footer clock measures the action's elapsed time, not the page's: it
	// ticks from the action's start (created_ts, the first enqueued command's
	// server timestamp) at 100 ms while the action is not complete, and stops
	// on "Action Completed in" with the action's total duration (the last
	// terminal transfer minus the start) once every endpoint is terminal. The
	// elapsed time is computed on the server clock (the client clock is
	// skew-corrected against server_ts on every poll), so the reading stays
	// accurate when the user navigates away and back - a reload re-anchors to
	// the same server timestamps.
	function serverNow() { return Date.now() / 1000 + clock.skew; }

	function setFooter(prefix, seconds) {
		byId('aifootprefix').textContent = prefix;
		byId('aiqueryms').textContent = seconds.toFixed(2);
	}

	function tick() {
		if (action && action.actionstatus !== 'Closed' && action.created_ts) {
			setFooter('Action Running...', Math.max(0, serverNow() - action.created_ts));
		}
	}

	function startClock() {
		if (!clock.ticker) { clock.ticker = setInterval(tick, 100); }
		tick();
	}

	function stopClock() {
		if (clock.ticker) { clearInterval(clock.ticker); clock.ticker = null; }
		if (action && action.created_ts) {
			var total = (action.ended_ts > action.created_ts)
				? (action.ended_ts - action.created_ts)
				: Math.max(0, serverNow() - action.created_ts);
			setFooter('Action Completed in', total);
		}
	}

	function render(data) {
		action = (data.actions && data.actions.length > 0) ? data.actions[0] : null;
		if (action) {
			// The server clock offset for this poll (server seconds minus
			// client seconds); the clock reads the server time, not the
			// client's.
			clock.skew = data.server_ts ? (data.server_ts - Date.now() / 1000) : 0;
			details(action);
			bars(action);
			pauseStop(action);
		}
		apply();
		// The clock runs while the action is not closed (every endpoint
		// terminal - including a full timeout - is Closed) and stops with
		// the total duration once it is. An unknown action id (no action
		// served) leaves the clock idle.
		if (!action) { stopClock(); }
		else if (action.actionstatus === 'Closed') { stopClock(); }
		else { startClock(); }
		// Finished actions do not auto-refresh: once this action is Closed
		// (whether on the first load or mid-session) this section's poller
		// stops - the other sections' pollers are unaffected, and the
		// manual refresh below keeps working.
		if (action && action.actionstatus === 'Closed' && poller) { poller.stop(); }
	}

	// --- the manual refresh button ---------------------------------------------
	// A plain fetch (not the poller's refresh): a finished action's poller is
	// stopped, and the icon must still reload its section.
	function refresh() {
		var btn = byId('airefresh');
		if (btn.className === 'refresh') { return; }
		btn.className = 'refresh';
		btn.style.cursor = 'progress';
		tableEl.style.cursor = 'progress';
		var done = function () { btn.className = ''; btn.style.cursor = 'pointer'; tableEl.style.cursor = ''; };
		fetch('/api/actionhistory.php?action=' + encodeURIComponent(actionId), { credentials: 'same-origin', headers: { 'Accept': 'application/json' } })
			.then(function (r) {
				if (!r.ok) { throw new Error('HTTP ' + r.status); }
				return r.json();
			})
			.then(render, function (err) { console.error('Action info poll failed:', err); })
			.then(done, done);
	}

	// --- render the static header (contains the select-all checkbox) ----------
	// Must run before the event wiring below, which attaches to the select-all
	// checkbox the header creates.
	document.getElementById('aitable-head-' + idx).innerHTML = LuminumTable.headerHTML(config);

	// --- event wiring ----------------------------------------------------------
	tableBody.addEventListener('change', function (e) {
		if (e.target.classList.contains('airow')) {
			state.selected[e.target.dataset.id] = e.target.checked;
			// Re-render immediately: the selection highlight is painted by the
			// render (the ROW_SELECTED background), so without the apply it
			// only shows up on the next poll (a second away while the action
			// runs). apply also updates the button.
			apply();
		}
	});
	byId('aiselectall').addEventListener('change', function (e) {
		LuminumTable.filterRows(rows(), config, state).forEach(function (row) { state.selected[row.id] = e.target.checked; });
		apply();
	});
	byId('aifilter').addEventListener('input', function (e) {
		state.text = e.target.value;
		apply();
	});

	// --- polling ------------------------------------------------------------------
	// One second while the action is not closed (the rows and bars move as
	// the progress reports land); a closed action's poller stops after its
	// first data (see render).
	poller = LuminumTable.poll('/api/actionhistory.php?action=' + encodeURIComponent(actionId), {
		interval: 1000,
		onData: render,
		onError: function (err) { console.error('Action info poll failed:', err); }
	});
	refresh();

	return { refresh: refresh };
}

AI_ACTIONS.forEach(function (actionId, idx) {
	AI_PAGES[idx] = aiCreate(idx, actionId);
});
</script>
<?php endif; ?>
