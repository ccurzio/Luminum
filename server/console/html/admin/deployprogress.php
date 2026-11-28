<?php
//
// Deploy Status. The live view for in-flight package deploys (docs/p2p.md 6,
// 7.5): the table is rendered client-side by LuminumTable from the JSON
// served by /api/deployprogress.php and kept live via AJAX polling (one
// second while a deploy is in flight, five seconds once they are all done).
// Each row is one (deploy, file) transfer - the per-endpoint/file progress
// the broker folds into CLIENTS.P2PTRANSFERS from the client's throttled
// p2p_progress reports - with its STATE, a RECEIVED/TOTAL progress bar, the
// current source (SRCUID, 0 = the server), and ERR. A deploy with no progress
// rows yet (not published, or published but no report landed) renders a
// single "(waiting)" row. The PHP here is only the page shell; all data
// flows through the API.
//
?>

<div class="content">
	<h1>Deploy Status</h1>

	<div class="module-content" style="display: block; width: 100%;">
		<table id="dptable" style="margin-top: 10px; text-align: left;">
		<tr class="luminum-bar"><td colspan="8"><div style="position: absolute; padding-top: 5px; padding-left: 5px;"><img id="dprefresh" src="icons/refresh.png" style="cursor: pointer; width: 15px; height: 15px; vertical-align: top;" onclick="dpRefresh()">&nbsp;&nbsp;<span id="dpviscount">0</span> of <span id="dptotcount">0</span> Items <span id="dpselcount"></span></div><div style="float: right; text-align: right; padding-right: 5px;">Filter: <input type="text" id="dpfilter" style="font-size: 15px; padding: 3px; margin-top: 0;" maxlength="64"></div></td></tr>
		<tbody id="dptable-head"></tbody>
		<tbody data-luminum-body id="dptable-body"></tbody>
		<tr class="luminum-bar" style="height: 35px;"><td colspan="8"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i><span id="dpfootprefix">Processing Deploys...</span> <span id="dpqueryms">0.00</span> Seconds</i></div></td></tr>
		</table>
	</div>
</div>

<script src="layout/table.js"></script>
<script>
'use strict';

var dpConfig = {
	emptyMessage: 'No deploys',
	searchKeys: ['endpoint', 'package', 'file', 'state', 'source', 'err'],
	columns: [
		{ type: 'checkbox', width: '15px', inputClass: 'dprow', idPrefix: 'ID',
		  header: '<input id="dpselectall" type="checkbox">' },
		{ key: 'endpoint', label: 'Endpoint' },
		{ key: 'package', label: 'Package' },
		{ key: 'file', label: 'File' },
		{ key: 'state', label: 'Status', width: '100px', align: 'center',
		  render: function (row) { return dpStateCell(row); } },
		{ key: 'progress', label: 'Progress', width: '200px',
		  render: function (row) { return dpProgressCell(row); } },
		{ key: 'source', label: 'Source', width: '100px', align: 'center',
		  render: function (row) { return dpSourceCell(row); } },
		{ key: 'err', label: 'Error' }
	]
};

var dpState = { selected: {}, text: '', sort: null };
var dpData = null;
var dpPoll = null;
var dpTableEl = document.getElementById('dptable');
var dpTableBody = dpTableEl.querySelector('tbody[data-luminum-body]');

function dpFormatBytes(n) {
	if (!n) { return '0 B'; }
	var k = 1024, sizes = ['B', 'KB', 'MB', 'GB', 'TB'];
	var i = Math.floor(Math.log(n) / Math.log(k));
	return parseFloat((n / Math.pow(k, i)).toFixed(1)) + ' ' + sizes[i];
}

function dpStateCell(row) {
	var color = { DONE: '#0ec940', FAILED: '#cf1104', TIMEDOUT: '#cf1104', FETCHING: '#f0ad4e', VERIFYING: '#f0ad4e', PENDING: '#ccc', SENT: '#ccc', ACKED: '#ccc' }[row.state] || '#ccc';
	return '<span style="color: ' + color + '; font-weight: bold;">' + LuminumTable.escapeHTML(row.state) + '</span>';
}

function dpProgressCell(row) {
	if (!row.total || row.total <= 0) { return ''; }
	var pct = Math.min(100, Math.round((row.received / row.total) * 100));
	var color = row.state === 'DONE' ? '#0ec940' : (row.state === 'FAILED' || row.state === 'TIMEDOUT' ? '#cf1104' : '#4a90d9');
	return '<div style="position: relative; width: 100%; height: 18px; background-color: #333; border-radius: 3px; overflow: hidden;">' +
		'<div style="position: absolute; left: 0; top: 0; height: 100%; width: ' + pct + '%; background-color: ' + color + ';"></div>' +
		'<span style="position: relative; z-index: 1; font-size: 11px; line-height: 18px; padding-left: 5px; color: #fff;">' +
		dpFormatBytes(row.received) + ' / ' + dpFormatBytes(row.total) + '</span></div>';
}

function dpSourceCell(row) {
	if (row.srcuid === null || row.srcuid === undefined) { return ''; }
	return row.srcuid === 0 ? 'server' : ('peer ' + row.srcuid);
}

// Flatten the deploys into one row per (deploy, file); a deploy with no
// progress rows yet (not published, or published but no report landed) gets a
// single "(waiting)" row carrying the command's status.
function dpFlatten(deploys) {
	var rows = [];
	(deploys || []).forEach(function (d) {
		if (!d.files || d.files.length === 0) {
			rows.push({
				id: d.aid, endpoint: d.hostname, package: d.package || '',
				file: '(waiting)', state: d.status, received: 0, total: 0,
				srcuid: null, err: null
			});
		} else {
			d.files.forEach(function (f, i) {
				rows.push({
					id: d.aid + '_' + i, endpoint: d.hostname, package: d.package || '',
					file: f.name, state: f.state, received: f.received, total: f.total,
					srcuid: f.srcuid, err: f.err
				});
			});
		}
	});
	return rows;
}

// Whether a deploy is in flight (the clock's stop condition): the command is
// not terminal (TIMEDOUT/EXPIRED) and either not yet published (PENDING) or
// at least one file is actively transferring (FETCHING/VERIFYING).
function dpInFlight(d) {
	if (d.status === 'TIMEDOUT' || d.status === 'EXPIRED') { return false; }
	if (d.status === 'PENDING') { return true; }
	return (d.files || []).some(function (f) { return f.state === 'FETCHING' || f.state === 'VERIFYING'; });
}

function dpApply() {
	if (!dpData) { return; }
	var rows = dpFlatten(dpData.deploys);
	LuminumTable.render(dpTableEl, dpConfig, { rows: rows }, dpState);
	var visible = LuminumTable.filterRows(rows, dpConfig, dpState);
	var sel = 0;
	rows.forEach(function (r) { if (dpState.selected[r.id]) { sel++; } });
	document.getElementById('dpviscount').textContent = visible.length;
	document.getElementById('dptotcount').textContent = rows.length;
	document.getElementById('dpselcount').textContent = sel > 0 ? '(' + sel + ' Selected)' : '';
	var all = document.getElementById('dpselectall');
	if (all) { all.checked = visible.length > 0 && visible.every(function (r) { return dpState.selected[r.id]; }); }
}

function dpRender(data) {
	dpData = data;
	dpApply();
	// The clock: stop when no deploy is in flight.
	var anyInFlight = (data.deploys || []).some(dpInFlight);
	if (!anyInFlight) { dpStopClock(); }
}

// --- the footer clock --------------------------------------------------------
var dpT0 = Date.now();
var dpClockRunning = true;
var dpTicker = null;
var dpPrefixEl = document.getElementById('dpfootprefix');
var dpMsEl = document.getElementById('dpqueryms');

function dpSetFooter(prefix, seconds) {
	if (dpPrefixEl) { dpPrefixEl.textContent = prefix; }
	if (dpMsEl) { dpMsEl.textContent = seconds.toFixed(2); }
}
function dpTick() {
	if (!dpClockRunning) { return; }
	dpSetFooter('Processing Deploys...', (Date.now() - dpT0) / 1000);
}
function dpStartClock() {
	dpT0 = Date.now();
	if (!dpClockRunning) {
		dpClockRunning = true;
		dpTicker = setInterval(dpTick, 100);
	}
}
function dpStopClock() {
	if (!dpClockRunning) { return; }
	dpClockRunning = false;
	clearInterval(dpTicker);
	dpTicker = null;
	dpSetFooter('Deploy Status Updated in', (Date.now() - dpT0) / 1000);
}
dpStartClock();

// --- render the static header -------------------------------------------------
// Must run before the event wiring below, which attaches the column sort to
// the header cells.
document.getElementById('dptable-head').innerHTML = LuminumTable.headerHTML(dpConfig);

// --- event wiring -------------------------------------------------------------
dpTableBody.addEventListener('change', function (e) {
	if (e.target.classList.contains('dprow')) {
		dpState.selected[e.target.dataset.id] = e.target.checked;
		dpApply();
	}
});
document.getElementById('dpselectall').addEventListener('change', function (e) {
	var rows = dpData ? dpFlatten(dpData.deploys) : [];
	LuminumTable.filterRows(rows, dpConfig, dpState).forEach(function (r) { dpState.selected[r.id] = e.target.checked; });
	dpApply();
});
document.getElementById('dpfilter').addEventListener('input', function (e) {
	dpState.text = e.target.value;
	dpApply();
});
LuminumTable.attachHeaderSort(dpTableEl, function (sort) {
	dpState.sort = sort;
	dpApply();
});

// --- the manual refresh button ------------------------------------------------
function dpRefresh() {
	var btn = document.getElementById('dprefresh');
	if (btn.className === 'refresh') { return; }
	btn.className = 'refresh';
	btn.style.cursor = 'progress';
	dpStartClock();
	var done = function () { btn.className = ''; btn.style.cursor = 'pointer'; };
	var p = dpPoll ? dpPoll.refresh() : null;
	if (p && p.then) { p.then(done, done); } else { done(); }
}

// --- polling ------------------------------------------------------------------
// One second while a deploy is in flight (the rows appear as the progress
// reports land); the poll keeps the table live but the clock stops once every
// deploy is done.
dpPoll = LuminumTable.poll('/api/deployprogress.php', {
	interval: 1000,
	onData: dpRender,
	onError: function (err) { console.error('Deploy progress poll failed:', err); }
});
dpPoll.refresh();
</script>
