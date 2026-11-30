<?php
//
// Action History. The record of deploy actions (COMMANDS where ACTION =
// 'deploy'), rendered client-side by LuminumTable from the JSON served by
// /api/actionhistory.php. Each row is one action: a console deploy fans out
// to one COMMANDS row per endpoint, all sharing the action's BATCH id, and
// the broker's P2P re-route (a replacement deploy under a fresh QID that
// names the original in DATA.parent) stays in the action - the API folds
// the action's rows into one, shows the target endpoint (or "N endpoints"),
// derives the overall transfer status from the per-endpoint
// CLIENTS.P2PTRANSFERS rows (closed to DONE/FAILED/TIMEDOUT by the terminal
// reports and the sweep), and reports the re-route count. The "Get Info"
// button (enabled for exactly one selected action) opens the Action Info
// details page (admin/actioninfo.php) on the action's per-endpoint
// transfer progress. The PHP here is only the page shell; all data flows
// through the API.
//
$starttime = microtime(true);

$endtime = microtime(true);
$duration = number_format((float)$endtime - $starttime, 2, '.', '');

$actioncount = 0;
?>
<div class="content">
	<h1>Action History</h1>

	<div class="module-content">
		<div class="pageactions">
			<button id="reissue" class="formgo" style="margin-top: 5px; margin-right: 0;" disabled="disabled">Reissue Selected</button>
			<button id="getinfo" class="formgo" style="margin-top: 5px; margin-right: 0;" disabled="disabled">Get Info</button>
		</div>
		<table id="ahtable" style="margin-top: 10px; table-layout: fixed;">
		<colgroup><col style="width: 32px;"><col style="width: 75px;"><col><col style="width: 75px;"><col style="width: 100px;"><col style="width: 150px;"><col style="width: 150px;"><col style="width: 150px;"><col style="width: 120px;"></colgroup>
		<tr class="luminum-bar"><td colspan="9"><div style="position: absolute; padding-top: 5px; padding-left: 5px;"><img id="refresh" src="icons/refresh.png" style="cursor: pointer; width: 15px; height: 15px; vertical-align: top;" onclick="ahRefresh()">&nbsp;&nbsp;<span id="viscount"><?php print $actioncount; ?></span> of <span id="totcount"><?php print $actioncount; ?></span> Items <span id="selcount"></span></div><div style="float: right; text-align: right; padding-right: 5px;">Filter: <input type="text" id="actionhistoryfilter" style="font-size: 15px; padding: 3px; margin-top: 0;" <?php if ($actioncount == 0) { print "disabled=\"disabled\""; } ?> maxlength="64"></div></td></tr>
		<tbody id="ahtable-head"></tbody>
		<tbody data-luminum-body id="ahtable-body"></tbody>
		<tr class="luminum-bar" style="height: 35px;"><td colspan="9"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i>Query Completed in <span id="queryms"><?php print $duration; ?></span> Seconds</i></div></td></tr>
		</table>
	</div>

<script src="layout/table.js"></script>
<script>
'use strict';

var ahConfig = {
	emptyMessage: 'No Results',
	searchKeys: ['hostname', 'package', 'status', 'type', 'start', 'end'],
	columns: [
		{ type: 'checkbox', width: '15px', inputClass: 'ahrow', idPrefix: 'ID',
		  header: '<input id="ahselectall" type="checkbox">' },
		{ key: 'status', label: 'Status', width: '75px', align: 'center',
		  render: function (row) { return ahStatusCell(row); } },
		{ key: 'package', label: 'Name' },
		{ key: 'type', label: 'Type', width: '75px' },
		{ key: 'hostname', label: 'Endpoint', width: '100px' },
		{ key: 'start', label: 'Start Date', width: '150px' },
		{ key: 'end', label: 'End Date', width: '150px' },
		{ key: 'lastmod', label: 'Last Modification', width: '150px' },
		{ key: 'source', label: 'Modified By', width: '120px',
		  render: function (row) { return ahSourceCell(row); } }
	]
};

var ahState = { selected: {}, text: '', sort: null };
var ahData = null;
var ahTableEl = document.getElementById('ahtable');
var ahTableBody = ahTableEl.querySelector('tbody[data-luminum-body]');

function ahStatusCell(row) {
	var color = { DONE: '#0ec940', FAILED: '#cf1104', TIMEDOUT: '#cf1104', 'IN PROGRESS': '#f0ad4e', PENDING: '#ccc' }[row.status] || '#ccc';
	return '<span style="color: ' + color + '; font-weight: bold;">' + LuminumTable.escapeHTML(row.status) + '</span>';
}

function ahSourceCell(row) {
	if (row.source === null || row.source === undefined) { return ''; }
	return row.source === 0 ? 'server' : ('peer ' + row.source);
}

// Map an API action to a table row. The dates come pre-formatted from the
// API (the console's timezone); the re-route count folds into the Type cell.
// The action id (the shared BATCH, or the command's QID for a
// single-endpoint deploy) is the Action Info details page's key.
function ahMapAction(a) {
	var type = 'deploy';
	if (a.reroutes > 0) { type += ' (' + a.reroutes + ' re-route' + (a.reroutes > 1 ? 's' : '') + ')'; }
	return {
		id: a.command,
		aid: a.action,
		status: a.status,
		package: a.package,
		pkgid: a.pkgid,
		hostname: a.hostname,
		type: type,
		start: a.created || '',
		end: a.ended || '',
		lastmod: a.lastmod || '',
		source: a.source
	};
}

function ahApply() {
	if (!ahData) { return; }
	var rows = ahData.actions.map(ahMapAction);
	LuminumTable.render(ahTableEl, ahConfig, { rows: rows }, ahState);
	var visible = LuminumTable.filterRows(rows, ahConfig, ahState);
	var sel = 0;
	rows.forEach(function (r) { if (ahState.selected[r.id]) { sel++; } });
	document.getElementById('viscount').textContent = visible.length;
	document.getElementById('totcount').textContent = rows.length;
	document.getElementById('selcount').textContent = sel > 0 ? '(' + sel + ' Selected)' : '';
	var all = document.getElementById('ahselectall');
	if (all) { all.checked = visible.length > 0 && visible.every(function (r) { return ahState.selected[r.id]; }); }
	ahUpdateButtons();
}

// The page buttons track the selection: "Get Info" opens the Action Info
// details page for the one selected action (its action id).
function ahUpdateButtons() {
	var aid = '';
	if (ahData) {
		var sel = 0;
		ahData.actions.forEach(function (a) {
			if (ahState.selected[a.command]) { sel++; aid = a.action; }
		});
		if (sel !== 1) { aid = ''; }
	}
	var btn = document.getElementById('getinfo');
	btn.disabled = aid === '';
	btn.dataset.aid = aid;
}
document.getElementById('getinfo').addEventListener('click', function () {
	if (this.dataset.aid) {
		window.location.href = '/index.php?view=actioninfo&action=' + encodeURIComponent(this.dataset.aid);
	}
});

function ahRender(data) {
	ahData = data;
	if (data.query_ms) { document.getElementById('queryms').textContent = data.query_ms; }
	ahApply();
}

// --- render the static header (contains the select-all checkbox) ----------
// Must run before the event wiring below, which attaches the column sort to
// the header cells.
document.getElementById('ahtable-head').innerHTML = LuminumTable.headerHTML(ahConfig);

// --- event wiring ----------------------------------------------------------
ahTableBody.addEventListener('change', function (e) {
	if (e.target.classList.contains('ahrow')) {
		ahState.selected[e.target.dataset.id] = e.target.checked;
		ahApply();
	}
});
document.getElementById('ahselectall').addEventListener('change', function (e) {
	var rows = ahData ? ahData.actions.map(ahMapAction) : [];
	LuminumTable.filterRows(rows, ahConfig, ahState).forEach(function (r) { ahState.selected[r.id] = e.target.checked; });
	ahApply();
});
document.getElementById('actionhistoryfilter').addEventListener('input', function (e) {
	ahState.text = e.target.value;
	ahApply();
});
LuminumTable.attachHeaderSort(ahTableEl, function (sort) {
	ahState.sort = sort;
	ahApply();
});

// --- the manual refresh button ---------------------------------------------
function ahRefresh() {
	var btn = document.getElementById('refresh');
	if (btn.className === 'refresh') { return; }
	btn.className = 'refresh';
	btn.style.cursor = 'progress';
	ahTableEl.style.cursor = 'progress';
	var done = function () { btn.className = ''; btn.style.cursor = 'pointer'; ahTableEl.style.cursor = ''; };
	fetch('/api/actionhistory.php', { credentials: 'same-origin', headers: { 'Accept': 'application/json' } })
		.then(function (r) {
			if (!r.ok) { throw new Error('HTTP ' + r.status); }
			return r.json();
		})
		.then(ahRender, function (err) { console.error('Action history load failed:', err); })
		.then(done, done);
}

// --- initial load ------------------------------------------------------------
ahRefresh();
</script>
