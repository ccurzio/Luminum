<?php
//
// Action Info. The details view for one Action History row (the "Get Info"
// target): the per-endpoint transfer progress of the action, rendered
// client-side by LuminumTable from the JSON served by
// /api/actionhistory.php?action=... and kept live via AJAX polling (one
// second while the action is not complete, five seconds once it is).
//
// The upper half is split in two by a narrow vertical divider: the left
// side carries one horizontal progress bar per endpoint status - Waiting
// (dark gray), Downloading (dark blue), Running (medium blue), Completed
// (green), Expired (yellow), Failed (red) - each scaled from 0 to the
// total number of endpoints targeted by the action; the right side carries
// the action details in a vertical list (Action ID, Status, Issuer,
// Interval, Distribute Over, Start Time, Description, Package Name - the
// last four have no backing data yet and show a placeholder). The lower
// half is a standard Luminum table (checkbox, Computer Name, Action
// Status) with one row per endpoint - the same data the bars count - the
// standard top row (refresh, displayed-of-total Items, text filter) and a
// "Get Action Logs" button in the standard button position, enabled once
// one or more endpoints are selected. The footer carries the action's
// completion clock: it ticks from the action's start (the first enqueued
// command's server timestamp, skew-corrected against the server clock each
// poll, so it stays accurate across page navigations) until every
// endpoint is terminal, then reads the action's total duration (the last
// terminal transfer minus the start). The PHP here is only the page shell;
// all data flows through the API.
//
$action = (isset($_GET['action']) && is_string($_GET['action'])) ? $_GET['action'] : '';
if (!preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i', $action)) {
	$action = '';
}
?>
<div class="content">
	<h1>Action Info</h1>

	<?php if ($action === ''): ?>
	<p style="font-weight: normal;">No action was specified. <a href="/index.php?view=actionhistory">Back to Action History</a></p>
	<?php else: ?>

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
						<div id="aibar-<?php print $key; ?>" style="height: 100%; width: 0%; background-color: <?php print $color; ?>;"></div>
					</div>
					<span id="aicount-<?php print $key; ?>" style="width: 24px; font-weight: normal;">0</span>
				</div>
				<?php endforeach; ?>
			</div>
			<div style="width: 2px; background-color: #8aa8c8; margin: 5px 0;"></div>
			<div style="flex: 1; min-width: 0; display: flex; flex-direction: column; justify-content: center; gap: 8px; padding-left: 15px;">
				<?php
				// The action details, in list order. The placeholder rows
				// (Interval, Distribute Over, Description) carry no backing
				// data yet; the API serves null and the JS shows an em dash.
				$ai_details = [
					['aiactionid', 'Action ID:'],
					['aistatus', 'Status:'],
					['aiissuer', 'Issuer:'],
					['aiinterval', 'Interval:'],
					['aidistribute', 'Distribute Over:'],
					['aistart', 'Start Time:'],
					['aidescription', 'Description:'],
					['aipackage', 'Package Name:'],
				];
				foreach ($ai_details as $det):
					list($id, $label) = $det;
					?>
				<div style="display: flex; align-items: baseline; gap: 8px;">
					<span style="width: 130px; text-align: right; font-weight: bold; font-size: 14px;"><?php print $label; ?></span>
					<span id="<?php print $id; ?>" style="font-weight: normal; word-break: break-all;">&mdash;</span>
				</div>
				<?php endforeach; ?>
			</div>
		</div>

		<!-- The lower half: the standard endpoint table and its button. -->
		<div class="pageactions">
			<button id="getlogs" class="formgo" style="margin-top: 5px; margin-right: 0;" disabled="disabled">Get Action Logs</button>
		</div>
		<table id="aitable" style="margin-top: 10px; table-layout: fixed;">
		<colgroup><col style="width: 32px;"><col><col style="width: 150px;"></colgroup>
		<tr class="luminum-bar"><td colspan="3"><div style="position: absolute; padding-top: 5px; padding-left: 5px;"><img id="airefresh" src="icons/refresh.png" style="cursor: pointer; width: 15px; height: 15px; vertical-align: top;" onclick="aiRefresh()">&nbsp;&nbsp;<span id="aiviscount">0</span> of <span id="aitotcount">0</span> Items <span id="aiselcount"></span></div><div style="float: right; text-align: right; padding-right: 5px;">Filter: <input type="text" id="aifilter" style="font-size: 15px; padding: 3px; margin-top: 0;" maxlength="64"></div></td></tr>
		<tbody id="aitable-head"></tbody>
		<tbody data-luminum-body id="aitable-body"></tbody>
		<tr class="luminum-bar" style="height: 35px;"><td colspan="3"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i><span id="aifootprefix">Action Running...</span> <span id="aiqueryms">0.00</span> Seconds</i></div></td></tr>
		</table>
	</div>
	<?php endif; ?>
</div>

<?php if ($action !== ''): ?>
<script src="layout/table.js"></script>
<script>
'use strict';

var AI_ACTION = <?php print json_encode($action); ?>;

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

var aiConfig = {
	emptyMessage: 'No endpoints',
	searchKeys: ['hostname', 'status'],
	columns: [
		{ type: 'checkbox', width: '15px', inputClass: 'airow', idPrefix: 'ID',
		  header: '<input id="aiselectall" type="checkbox">' },
		{ key: 'hostname', label: 'Computer Name' },
		{ key: 'status', label: 'Action Status', width: '150px', align: 'center',
		  render: function (row) { return aiStatusCell(row); } }
	]
};

var aiState = { selected: {}, text: '', sort: null };
var aiAction = null;
var aiPoll = null;
var aiTableEl = document.getElementById('aitable');
var aiTableBody = aiTableEl.querySelector('tbody[data-luminum-body]');

// The status cells are plain table data (the same uncolored text as every
// other cell); the endpoint statuses are carried by the bars above.
function aiStatusCell(row) {
	return LuminumTable.escapeHTML(row.status);
}

// The endpoint status bars: each bar's track spans 0..total endpoints, so
// the fill is the status's share of the action's endpoints.
function aiBars(a) {
	var counts = {};
	AI_STATUSES.forEach(function (s) { counts[s.label] = 0; });
	var list = a.endpointlist || [];
	list.forEach(function (e) {
		if (counts.hasOwnProperty(e.status)) { counts[e.status]++; }
	});
	var total = list.length;
	AI_STATUSES.forEach(function (s) {
		var fill = document.getElementById('aibar-' + s.key);
		var count = document.getElementById('aicount-' + s.key);
		if (fill) { fill.style.width = (total > 0 ? Math.round((counts[s.label] / total) * 10000) / 100 : 0) + '%'; }
		if (count) { count.textContent = counts[s.label]; }
	});
}

// The action details list. The values are plain text (no status coloring);
// the placeholder fields (Interval, Distribute Over, Description) have no
// backing data yet and show an em dash.
function aiDetails(a) {
	document.getElementById('aiactionid').textContent = a.action || '—';
	document.getElementById('aistatus').textContent = a.actionstatus || '—';
	document.getElementById('aiissuer').textContent = a.issuer || '—';
	document.getElementById('aiinterval').textContent = a.interval || '—';
	document.getElementById('aidistribute').textContent = a.distribute || '—';
	document.getElementById('aistart').textContent = a.created || '—';
	document.getElementById('aidescription').textContent = a.description || '—';
	document.getElementById('aipackage').textContent = a.package || '—';
}

// The action's endpoint rows (LuminumTable keys the checkbox on row.id, so
// the endpoint's UID is carried as the row id).
function aiRows() {
	if (!aiAction) { return []; }
	return (aiAction.endpointlist || []).map(function (e) {
		return { id: e.uid, hostname: e.hostname, status: e.status };
	});
}

// Re-render the table and the top row's counters (displayed of total,
// selected) from the current data + state - the same pattern as the Action
// History page.
function aiApply() {
	var rows = aiRows();
	LuminumTable.render(aiTableEl, aiConfig, { rows: rows }, aiState);
	var visible = LuminumTable.filterRows(rows, aiConfig, aiState);
	var sel = 0;
	rows.forEach(function (r) { if (aiState.selected[r.id]) { sel++; } });
	document.getElementById('aiviscount').textContent = visible.length;
	document.getElementById('aitotcount').textContent = rows.length;
	document.getElementById('aiselcount').textContent = sel > 0 ? '(' + sel + ' Selected)' : '';
	var all = document.getElementById('aiselectall');
	if (all) { all.checked = visible.length > 0 && visible.every(function (r) { return aiState.selected[r.id]; }); }
	aiUpdateButtons();
}

// The "Get Action Logs" button tracks the table selection: enabled once one
// or more endpoints are selected. (The logs page it opens is built later;
// the button only enables for now.)
function aiUpdateButtons() {
	var sel = 0;
	aiRows().forEach(function (r) {
		if (aiState.selected[r.id]) { sel++; }
	});
	document.getElementById('getlogs').disabled = sel === 0;
}
// --- render the static header (contains the select-all checkbox) ----------
// Must run before the event wiring below, which attaches to the select-all
// checkbox the header creates.
document.getElementById('aitable-head').innerHTML = LuminumTable.headerHTML(aiConfig);

// --- event wiring ----------------------------------------------------------
aiTableBody.addEventListener('change', function (e) {
	if (e.target.classList.contains('airow')) {
		aiState.selected[e.target.dataset.id] = e.target.checked;
		// Re-render immediately: the selection highlight is painted by the
		// render (the ROW_SELECTED background), so without the apply it only
		// shows up on the next poll (a second away while the action runs,
		// five once it is complete). aiApply also updates the button.
		aiApply();
	}
});
document.getElementById('aiselectall').addEventListener('change', function (e) {
	LuminumTable.filterRows(aiRows(), aiConfig, aiState).forEach(function (row) { aiState.selected[row.id] = e.target.checked; });
	aiApply();
});
document.getElementById('aifilter').addEventListener('input', function (e) {
	aiState.text = e.target.value;
	aiApply();
});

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
var aiClock = { skew: 0, ticker: null };

function aiServerNow() { return Date.now() / 1000 + aiClock.skew; }

function aiSetFooter(prefix, seconds) {
	document.getElementById('aifootprefix').textContent = prefix;
	document.getElementById('aiqueryms').textContent = seconds.toFixed(2);
}

function aiTick() {
	if (aiAction && aiAction.actionstatus !== 'Complete' && aiAction.created_ts) {
		aiSetFooter('Action Running...', Math.max(0, aiServerNow() - aiAction.created_ts));
	}
}

function aiStartClock() {
	if (!aiClock.ticker) { aiClock.ticker = setInterval(aiTick, 100); }
	aiTick();
}

function aiStopClock() {
	if (aiClock.ticker) { clearInterval(aiClock.ticker); aiClock.ticker = null; }
	if (aiAction && aiAction.created_ts) {
		var total = (aiAction.ended_ts > aiAction.created_ts)
			? (aiAction.ended_ts - aiAction.created_ts)
			: Math.max(0, aiServerNow() - aiAction.created_ts);
		aiSetFooter('Action Completed in', total);
	}
}

function aiRender(data) {
	aiAction = (data.actions && data.actions.length > 0) ? data.actions[0] : null;
	if (aiAction) {
		// The server clock offset for this poll (server seconds minus client
		// seconds); the clock reads the server time, not the client's.
		aiClock.skew = data.server_ts ? (data.server_ts - Date.now() / 1000) : 0;
		aiDetails(aiAction);
		aiBars(aiAction);
	}
	aiApply();
	// The clock runs while the action is not complete (every endpoint
	// terminal - including a full timeout - is Complete) and stops with the
	// total duration once it is. An unknown action id (no action served)
	// leaves the clock idle.
	if (!aiAction) { aiStopClock(); }
	else if (aiAction.actionstatus === 'Complete') { aiStopClock(); }
	else { aiStartClock(); }
	// The cadence: one second while the action is not complete (the rows and
	// bars move as the progress reports land), five seconds once it is.
	aiPoll.setInterval(aiAction && aiAction.actionstatus === 'Complete' ? 5000 : 1000);
}

// --- the manual refresh button ---------------------------------------------
function aiRefresh() {
	var btn = document.getElementById('airefresh');
	if (btn.className === 'refresh') { return; }
	btn.className = 'refresh';
	btn.style.cursor = 'progress';
	aiTableEl.style.cursor = 'progress';
	var done = function () { btn.className = ''; btn.style.cursor = 'pointer'; aiTableEl.style.cursor = ''; };
	var p = aiPoll ? aiPoll.refresh() : null;
	if (p && p.then) { p.then(done, done); } else { done(); }
}

// --- polling ------------------------------------------------------------------
aiPoll = LuminumTable.poll('/api/actionhistory.php?action=' + encodeURIComponent(AI_ACTION), {
	interval: 1000,
	onData: aiRender,
	onError: function (err) { console.error('Action info poll failed:', err); }
});
aiPoll.refresh();
</script>
<?php endif; ?>
