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
// reports and the sweep), and reports the re-route count. The Status column
// renders the action's status as an icon (clock = Pending, play = Running,
// pause = Paused, failed = Failed, timeout = Timed Out - the two terminal
// failure states) sized to the row's height; a completed action (DONE)
// shows an em dash in the table's data text color instead. The "Get Info"
// button (enabled for
// one or more selected actions) opens the Action Information page
// (admin/actioninfo.php) with the selected action ids as one
// comma-separated action= parameter - the page stacks one details section
// per action.
// The PHP here is only the page shell; all data flows through the API.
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
			<button id="stopselected" class="formgo" style="margin-top: 5px; margin-right: 0;" disabled="disabled">Stop Selected</button>
			<button id="getinfo" class="formgo" style="margin-top: 5px; margin-right: 0;" disabled="disabled">Get Info</button>
		</div>
		<table id="ahtable" style="margin-top: 10px; table-layout: fixed;">
		<colgroup><col style="width: 32px;"><col style="width: 75px;"><col><col><col style="width: 120px;"><col style="width: 75px;"><col style="width: 150px;"><col style="width: 150px;"></colgroup>
		<tr class="luminum-bar"><td colspan="8"><div style="position: absolute; padding-top: 5px; padding-left: 5px;"><img id="refresh" src="icons/refresh.png" style="cursor: pointer; width: 15px; height: 15px; vertical-align: top;" onclick="ahRefresh()">&nbsp;&nbsp;<span id="viscount"><?php print $actioncount; ?></span> of <span id="totcount"><?php print $actioncount; ?></span> Items <span id="selcount"></span></div><div style="float: right; text-align: right; padding-right: 5px;">Filter: <input type="text" id="actionhistoryfilter" style="font-size: 15px; padding: 3px; margin-top: 0;" <?php if ($actioncount == 0) { print "disabled=\"disabled\""; } ?> maxlength="64"></div></td></tr>
		<tbody id="ahtable-head"></tbody>
		<tbody data-luminum-body id="ahtable-body"></tbody>
		<tr class="luminum-bar" style="height: 35px;"><td colspan="8"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i>Query Completed in <span id="queryms"><?php print $duration; ?></span> Seconds</i></div></td></tr>
		</table>
	</div>

<script src="layout/table.js"></script>
<script>
'use strict';

var ahConfig = {
	emptyMessage: 'No Results',
	searchKeys: ['name', 'package', 'issuer', 'status', 'type', 'start', 'end'],
	columns: [
		{ type: 'checkbox', width: '15px', inputClass: 'ahrow', idPrefix: 'ID',
		  header: '<input id="ahselectall" type="checkbox">' },
		{ key: 'status', label: 'Status', width: '75px', align: 'center',
		  render: function (row) { return ahStatusCell(row); } },
		// Name is the action's own name (the Deploy Action screen's field,
		// carried in the enqueuing command's DATA); deploys enqueued
		// without a name serve null, so the cell shows an em dash like
		// the other no-data cells.
		{ key: 'name', label: 'Name',
		  render: function (row) { return row.name ? LuminumTable.escapeHTML(row.name) : '&mdash;'; } },
		{ key: 'package', label: 'Package' },
		{ key: 'issuer', label: 'Issuer', width: '120px' },
		{ key: 'type', label: 'Type', width: '75px' },
		{ key: 'start', label: 'Start Date', width: '150px' },
		{ key: 'end', label: 'End Date', width: '150px' }
	]
};

var ahState = { selected: {}, text: '', sort: null };
var ahData = null;
var ahTableEl = document.getElementById('ahtable');
var ahTableBody = ahTableEl.querySelector('tbody[data-luminum-body]');

// The status icon: clock (Pending), play (Running), pause (Paused),
// failed (Failed), timeout (Timed Out - the two terminal failure states).
// A completed action (DONE) renders an em dash in the table's data text
// color instead of an icon. The icons are sized to the row's height after
// the render (ahSizeStatusIcons).
var ahStatusIcons = {
	PENDING: { icon: 'clock.png', alt: 'Pending' },
	'IN PROGRESS': { icon: 'play.png', alt: 'Running' },
	PAUSED: { icon: 'pause.png', alt: 'Paused' },
	FAILED: { icon: 'failed.png', alt: 'Failed' },
	TIMEDOUT: { icon: 'timeout.png', alt: 'Timed Out' }
};

function ahStatusCell(row) {
	if (row.status === 'DONE') {
		// Completed: an em dash, plain cell text so it takes the table
		// data text color.
		return '&mdash;';
	}
	var s = ahStatusIcons[row.status] || ahStatusIcons.PENDING;
	// The icons are large (200x200 or 350x350): left unsized they would
	// scale to the column's width and grow the row to fit them. The 1px
	// placeholder keeps the row at its text-driven height until
	// ahSizeStatusIcons sets the final size. Block-level (centered with
	// margin auto) so the icon's height is the cell's content height
	// exactly - an inline image would add the font's descent to its line
	// box and grow the row past the measured height.
	return '<img class="ahstatus" src="icons/' + s.icon + '" alt="' + s.alt + '" title="' + LuminumTable.escapeHTML(row.status) + '" style="display: block; margin: 0 auto; height: 1px;">';
}

// Map an API action to a table row. The dates come pre-formatted from the
// API (the console's timezone). The action id (the shared BATCH, or the
// command's QID for a single-endpoint deploy) is the Action Info details
// page's key.
function ahMapAction(a) {
	return {
		id: a.command,
		aid: a.action,
		status: a.status,
		name: a.name,
		package: a.package,
		pkgid: a.pkgid,
		issuer: a.issuer,
		type: a.type || 'Ad-Hoc',
		start: a.created || '',
		end: a.ended || ''
	};
}

// Size the status icons to their row's height: the row's size is set by the
// text cells (the 14px row font plus the cell's padding and border), so the
// icon's height is the row's inner height - its offsetHeight minus the
// cell's 5px top/bottom padding and 1px top/bottom border - and the icon
// fills the row vertically. Measured right after the render, while the
// icons are still at their 1px placeholder size, so the measurement is the
// text-driven height and setting the icons does not grow the rows.
function ahSizeStatusIcons() {
	Array.prototype.forEach.call(ahTableBody.querySelectorAll('tr.luminum-row'), function (tr) {
		var img = tr.querySelector('img.ahstatus');
		if (img) { img.style.height = (tr.offsetHeight - 12) + 'px'; }
	});
}

function ahApply() {
	if (!ahData) { return; }
	var rows = ahData.actions.map(ahMapAction);
	LuminumTable.render(ahTableEl, ahConfig, { rows: rows }, ahState);
	ahSizeStatusIcons();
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

// The page buttons track the selection: "Get Info" opens the Action
// Information page for the selected actions (one stacked section per
// action, in table order).
function ahUpdateButtons() {
	var aids = [];
	if (ahData) {
		ahData.actions.forEach(function (a) {
			if (ahState.selected[a.command]) { aids.push(a.action); }
		});
	}
	var btn = document.getElementById('getinfo');
	btn.disabled = aids.length === 0;
	btn.dataset.aids = aids.join(',');
}
document.getElementById('getinfo').addEventListener('click', function () {
	var aids = (this.dataset.aids || '').split(',');
	if (aids.length > 0) {
		// One comma-separated action= parameter: PHP collapses repeated
		// keys, so the list travels in a single value.
		window.location.href = '/index.php?view=actioninfo&action=' + encodeURIComponent(aids.join(','));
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
