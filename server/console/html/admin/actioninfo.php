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
// Status) with one row per endpoint - the same data the bars count - and a
// "Get Action Logs" button in the standard button position, enabled once
// one or more endpoints are selected. The PHP here is only the page shell;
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

	<p style="font-weight: normal; margin-top: 0;"><a href="/index.php?view=actionhistory">&laquo; Action History</a></p>

	<div class="module-content" style="display: block; width: 100%;">
		<!-- The upper half: the endpoint status bars (left) and the action
		     details (right), split by a narrow vertical divider. -->
		<div style="display: flex; align-items: stretch; margin-top: 10px;">
			<div style="flex: 1; min-width: 0; display: flex; flex-direction: column; justify-content: center; gap: 10px; padding-right: 15px;">
				<?php
				// The six endpoint statuses, in bar order, with their fill
				// colors (the table's status cells use the same palette).
				$ai_bars = [
					['waiting', 'Waiting', '#555'],
					['downloading', 'Downloading', '#1f4e79'],
					['running', 'Running', '#4a90d9'],
					['completed', 'Completed', '#0ec940'],
					['expired', 'Expired', '#f0ad4e'],
					['failed', 'Failed', '#cf1104'],
				];
				foreach ($ai_bars as $bar):
					list($key, $label, $color) = $bar;
					?>
				<div style="display: flex; align-items: center; gap: 8px;">
					<span style="width: 90px; text-align: right; font-weight: normal;"><?php print $label; ?></span>
					<div style="flex: 1; height: 18px; background-color: #333; border-radius: 3px; overflow: hidden;">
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
					['aiactionid', 'Action ID'],
					['aistatus', 'Status'],
					['aiissuer', 'Issuer'],
					['aiinterval', 'Interval'],
					['aidistribute', 'Distribute Over'],
					['aistart', 'Start Time'],
					['aidescription', 'Description'],
					['aipackage', 'Package Name'],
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
		<tr class="luminum-bar"><td colspan="3"><div style="position: absolute; padding-top: 5px; padding-left: 5px;"><img id="airefresh" src="icons/refresh.png" style="cursor: pointer; width: 15px; height: 15px; vertical-align: top;" onclick="aiRefresh()">&nbsp;&nbsp;<span id="aitotcount">0</span> Items</div></td></tr>
		<tbody id="aitable-head"></tbody>
		<tbody data-luminum-body id="aitable-body"></tbody>
		<tr class="luminum-bar" style="height: 35px;"><td colspan="3"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i>Query Completed in <span id="aiqueryms">0.00</span> Seconds</i></div></td></tr>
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
// suffix), the API status string, and the status cell's color (the same
// palette as the bars).
var AI_STATUSES = [
	{ key: 'waiting', label: 'Waiting', color: '#555' },
	{ key: 'downloading', label: 'Downloading', color: '#1f4e79' },
	{ key: 'running', label: 'Running', color: '#4a90d9' },
	{ key: 'completed', label: 'Completed', color: '#0ec940' },
	{ key: 'expired', label: 'Expired', color: '#f0ad4e' },
	{ key: 'failed', label: 'Failed', color: '#cf1104' }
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

function aiStatusColor(status) {
	for (var i = 0; i < AI_STATUSES.length; i++) {
		if (AI_STATUSES[i].label === status) { return AI_STATUSES[i].color; }
	}
	return '#555';
}

function aiStatusCell(row) {
	return '<span style="color: ' + aiStatusColor(row.status) + '; font-weight: bold;">' + LuminumTable.escapeHTML(row.status) + '</span>';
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

// The action details list. The placeholder fields (Interval, Distribute
// Over, Description) have no backing data yet and show an em dash.
function aiDetails(a) {
	document.getElementById('aiactionid').textContent = a.action || '—';
	var st = document.getElementById('aistatus');
	st.textContent = a.actionstatus || '—';
	st.style.color = a.actionstatus === 'Complete' ? '#0ec940' : (a.actionstatus === 'Open' ? '#f0ad4e' : '#555');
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

function aiApply() {
	var rows = aiRows();
	LuminumTable.render(aiTableEl, aiConfig, { rows: rows }, aiState);
	document.getElementById('aitotcount').textContent = rows.length;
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
		aiUpdateButtons();
	}
});
document.getElementById('aiselectall').addEventListener('change', function (e) {
	aiRows().forEach(function (row) { aiState.selected[row.id] = e.target.checked; });
	aiApply();
});

function aiRender(data) {
	aiAction = (data.actions && data.actions.length > 0) ? data.actions[0] : null;
	if (aiAction) {
		aiDetails(aiAction);
		aiBars(aiAction);
	}
	if (data.query_ms) { document.getElementById('aiqueryms').textContent = data.query_ms; }
	aiApply();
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
