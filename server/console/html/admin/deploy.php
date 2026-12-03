<?php
//
// Deploy Action. The deploy form that replaces the Endpoint Status page's
// deploy overlay: the operator selects one or more endpoints there, and
// the page's Deploy Action button navigates here with the selected UIDs
// as one comma-separated targets= parameter (PHP collapses repeated keys,
// so a list travels in a single value). The form collects the action's
// name (required), its description, the package to deploy (a text field
// with a package-name autocomplete in the query builder's sensor popup
// style), and the schedule row (the schedule type dropdown, plus the
// start time and distribute over fields - checkbox-gated stubs until the
// repeat schedule lands).
//
// Deploy queues one deploy command per target UID (the shared batch id
// groups the fan-out as one action in the history) carrying the name and
// description in the command's DATA, then redirects to the action's
// Action Info page. The minimum action target confirmation (the
// TARGETCONF / TCONFTHRESHOLD server options) gates a confirmation popup
// naming the endpoint count before the queueing starts.
//
$raw = isset($_GET['targets']) && is_string($_GET['targets']) ? $_GET['targets'] : '';
$targets = array();
foreach (explode(',', $raw) as $t) {
	$t = trim($t);
	if (preg_match('/^[1-9][0-9]{0,9}$/', $t) && !in_array($t, $targets, true)) {
		$targets[] = $t;
	}
}

// The minimum action target confirmation (SYSTEM.CONFIG): TARGETCONF
// (Enabled/Disabled, default Enabled) and TCONFTHRESHOLD (the endpoint
// count that triggers the confirmation, default 250).
mysqli_select_db($db, "SYSTEM") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");
$tcquery = mysqli_query($db, "select CKEY,CVAL from CONFIG where CKEY in ('TARGETCONF','TCONFTHRESHOLD')");
$confirenabled = 'Enabled';
$confthreshold = 250;
while ($tcrow = mysqli_fetch_assoc($tcquery)) {
	if ($tcrow["CKEY"] == "TARGETCONF") { $confirenabled = $tcrow["CVAL"]; }
	else { $confthreshold = (int)$tcrow["CVAL"]; }
}
?>
<div class="content">
	<h1>Deploy Action</h1>

	<?php if (count($targets) === 0): ?>
	<p style="font-weight: normal;">No endpoints were selected. <a href="/index.php?view=endpointstatus">Back to Endpoint Status</a></p>
	<?php else: ?>

	<div class="pagecol">
		<!-- The Cancel/Deploy row: right-aligned to the box's right edge
		     (the pagecol shares the box's width). -->
		<div class="pageactions">
			<button id="cancel" class="formgo" style="margin-right: 0;">Cancel</button>
			<button id="deploy" class="formgo" disabled="disabled" style="margin-right: 0;">Deploy</button>
		</div>
		<div class="module-content">
			<form id="deployform">
				<div style="font-weight: bold; color: #444;">Action Name: <span style="color: red;">*</span></div>
				<br>
				<input id="actionname" type="text" style="width: 40%;" maxlength="128">
				<div style="font-weight: bold; color: #444; margin-top: 20px;">Description:</div>
				<br>
				<textarea id="actiondesc" style="width: 40%;" rows="4" maxlength="1024"></textarea>
				<hr style="margin-top: 20px;">
				<div style="font-weight: bold; color: #444;">Deployment Package:</div>
				<br>
				<input id="actionpkg" type="text" placeholder="Package" style="width: 40%;" maxlength="128" autocomplete="off">
				<hr style="margin-top: 20px;">
				<div style="display: flex; gap: 40px; margin-top: 10px;">
					<div>
						<div style="font-weight: bold; color: #444;">Schedule Type:</div>
						<br>
						<select id="schedtype" style="font-size: 15px; height: 30px;">
							<option value="once" selected="selected">One Time Deployment</option>
							<option value="recurring">Recurring Deployment</option>
						</select>
					</div>
					<div>
						<input type="checkbox" id="starttimechk"> <span style="font-weight: bold; color: #444;">Start Time:</span>
						<br>
						<input id="starttime" type="text" value="ASAP" disabled="disabled">
					</div>
					<div>
						<input type="checkbox" id="distributechk"> <span style="font-weight: bold; color: #444;">Distribute Over:</span>
						<br>
						<input id="distnum" type="text" style="width: 60px;" maxlength="5" disabled="disabled">
						<select id="distunit" disabled="disabled">
							<option value="minutes">Minutes</option>
							<option value="hours">Hours</option>
							<option value="days">Days</option>
						</select>
					</div>
				</div>
			</form>
		</div>
	</div>
	<?php endif; ?>
</div>

<?php if (count($targets) > 0): ?>
<script>
'use strict';

var DP_TARGETS = <?php print json_encode($targets); ?>;
var DP_CONFIRM = <?php print $confirenabled === 'Enabled' ? 'true' : 'false'; ?>;
var DP_THRESHOLD = <?php print (int)$confthreshold; ?>;

// --- the package catalog -----------------------------------------------------
// The autocomplete's source: the package catalog from /api/packages.php
// (id, name, description, os). Loaded asynchronously; the Deploy button's
// state re-checks once it lands.
var dpPkgs = [];

function dpFindPkg(text) {
	var t = String(text === null || text === undefined ? '' : text).trim().toLowerCase();
	if (t === '') { return null; }
	for (var i = 0; i < dpPkgs.length; i++) {
		if (String(dpPkgs[i].name).toLowerCase() === t) { return dpPkgs[i]; }
	}
	return null;
}

// The packages whose name starts with the typed text (case-insensitive) -
// the autocomplete dropdown's matches (an empty text matches nothing: the
// dropdown only opens while the operator types).
function dpFilterPkgs(text) {
	var t = String(text === null || text === undefined ? '' : text).trim().toLowerCase();
	if (t === '') { return []; }
	var out = [];
	for (var i = 0; i < dpPkgs.length; i++) {
		if (String(dpPkgs[i].name).toLowerCase().indexOf(t) === 0) { out.push(dpPkgs[i]); }
	}
	return out;
}

// --- the package autocomplete --------------------------------------------------
// The same floating dropdown the query builder uses for its sensor fields:
// repositioned under the package field, narrowing as the operator types,
// with the arrow-key/Enter/Escape handling and the hover highlight.
var dpDropdown = null;
var dpItems = [];
var dpHighlight = -1;
var dpHideTimer = null;

function dpPkgInput() { return document.getElementById('actionpkg'); }

function dpEnsureDropdown() {
	if (dpDropdown) { return dpDropdown; }
	dpDropdown = document.createElement('div');
	dpDropdown.style.position = 'absolute';
	dpDropdown.style.zIndex = '1100';
	dpDropdown.style.maxHeight = '240px';
	dpDropdown.style.overflowY = 'auto';
	dpDropdown.style.background = '#fff';
	dpDropdown.style.border = '1px solid #888';
	dpDropdown.style.boxShadow = '0 2px 6px rgba(0,0,0,0.25)';
	dpDropdown.style.fontFamily = 'inherit';
	dpDropdown.style.display = 'none';
	document.body.appendChild(dpDropdown);
	return dpDropdown;
}

function dpPaint() {
	for (var i = 0; i < dpDropdown.children.length; i++) {
		dpDropdown.children[i].style.background = (i === dpHighlight) ? '#cfe3ff' : '#fff';
	}
}

function dpPositionUnder(input) {
	var rect = input.getBoundingClientRect();
	dpDropdown.style.top = (rect.bottom + window.scrollY) + 'px';
	dpDropdown.style.left = (rect.left + window.scrollX) + 'px';
	dpDropdown.style.width = Math.max(rect.width, 160) + 'px';
}

function dpScrollHighlight() {
	var el = dpDropdown.children[dpHighlight];
	if (el && typeof el.scrollIntoView === 'function') { el.scrollIntoView({ block: 'nearest' }); }
}

function dpHide() {
	if (dpHideTimer) { clearTimeout(dpHideTimer); dpHideTimer = null; }
	if (dpDropdown) { dpDropdown.style.display = 'none'; }
	dpHighlight = -1;
}

function dpSelectItem(idx) {
	var p = dpItems[idx];
	if (!p) { return; }
	var input = dpPkgInput();
	input.value = p.name;
	dpHide();
	// A programmatic value set does not fire the input event the form
	// check waits for, so run it directly.
	formCheck();
}

function dpShow() {
	var input = dpPkgInput();
	var text = String(input.value === null || input.value === undefined ? '' : input.value).trim();
	if (text === '') { dpHide(); return; }
	dpItems = dpFilterPkgs(text);
	if (dpItems.length === 0) { dpHide(); return; }
	var dd = dpEnsureDropdown();
	while (dd.children.length) { dd.children[0].remove(); }
	for (var i = 0; i < dpItems.length; i++) {
		var it = document.createElement('div');
		it.textContent = dpItems[i].name;
		it.style.padding = '6px 8px';
		it.style.cursor = 'pointer';
		it.style.fontSize = '14px';
		it.style.whiteSpace = 'nowrap';
		it.style.overflow = 'hidden';
		it.style.textOverflow = 'ellipsis';
		(function (idx) {
			it.addEventListener('mousedown', function (e) {
				e.preventDefault(); // keep focus on the input
				dpSelectItem(idx);
			});
			it.addEventListener('mouseover', function () {
				if (dpHighlight !== idx) { dpHighlight = idx; dpPaint(); }
			});
		})(i);
		dd.appendChild(it);
	}
	// No row is highlighted until the operator picks one (mouseover or an
	// arrow key), so the list reads as a plain white dropdown.
	dpHighlight = -1;
	dpPaint();
	dpPositionUnder(input);
	dd.style.display = 'block';
}

// --- the form state -----------------------------------------------------------
// The Deploy button is enabled only while the required fields are complete:
// the action name is set and the typed package text resolves to a package
// (a name that matches no package keeps the button disabled).
function formCheck() {
	var name = document.getElementById('actionname').value.trim();
	var pkg = dpFindPkg(document.getElementById('actionpkg').value);
	document.getElementById('deploy').disabled = !(name !== '' && pkg !== null);
}

// The form is "dirty" once the user changes anything after page load; the
// Cancel button warns about the discarded action while it is. formReady is
// set after the init at the bottom of this script, so the programmatic
// loads on page load do not count as user changes.
var formDirty = false;
var formReady = false;
function markDirty() { if (formReady) { formDirty = true; } }

// Cancel: a pristine form goes straight back to Endpoint Status; a dirty
// one warns through the forced-focus overlay (Go Back stays, Confirm
// leaves).
document.getElementById('cancel').addEventListener('click', function () {
	if (!formDirty) { window.location.href = '/index.php?view=endpointstatus'; return; }
	LuminumOverlay.show({
		title: 'Cancel Action Deployment?',
		message: 'Are you sure you want to cancel this action?',
		buttons: [
			{ label: 'Go Back', onclick: function () { LuminumOverlay.hide(); } },
			{ label: 'Confirm', onclick: function () {
				LuminumOverlay.hide();
				window.location.href = '/index.php?view=endpointstatus';
			} }
		]
	});
});

// The schedule row's checkbox-gated stubs: checking the box enables the
// adjacent field(s), unchecking disables them again and resets them.
document.getElementById('starttimechk').addEventListener('change', function (e) {
	var inp = document.getElementById('starttime');
	if (e.target.checked) { inp.disabled = false; }
	else { inp.disabled = true; inp.value = 'ASAP'; }
});
document.getElementById('distributechk').addEventListener('change', function (e) {
	var num = document.getElementById('distnum');
	var unit = document.getElementById('distunit');
	if (e.target.checked) { num.disabled = false; unit.disabled = false; }
	else { num.disabled = true; unit.disabled = true; num.value = ''; }
});

// --- the deploy ----------------------------------------------------------------
// A UUIDv4 for the deploy's shared action id (crypto.randomUUID on a secure
// origin, with a RFC 4122 v4 fallback for anything older).
function dpUuid4() {
	if (window.crypto && crypto.randomUUID) { return crypto.randomUUID(); }
	return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function (c) {
		var r = Math.random() * 16 | 0;
		return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16);
	});
}

// Queue one deploy command per target UID (the fan-out the single-endpoint
// grant requires): the shared batch id groups the rows as one action, and
// the name and description ride each command's DATA (the action history's
// Name and the Action Info page's details). Once the queueing settles, the
// page redirects to the Action Info details page for the deploy; only when
// every UID failed (no action exists) does the page stay and report the
// failure.
function dpDeploy(name, description, pkg) {
	var btn = document.getElementById('deploy');
	btn.disabled = true;
	btn.textContent = 'Deploying...';
	var meta = document.querySelector('meta[name="csrf-token"]');
	var batch = dpUuid4();
	var pending = DP_TARGETS.length;
	var failed = 0;
	DP_TARGETS.forEach(function (uid) {
		fetch('/api/commands.php', {
			method: 'POST',
			headers: {
				'Content-Type': 'application/json',
				'X-CSRF-Token': meta ? meta.content : ''
			},
			body: JSON.stringify({
				target: uid,
				action: 'deploy',
				pkgid: pkg.id,
				batch: batch,
				name: name,
				description: description === '' ? null : description
			})
		}).then(function (resp) {
			return resp.json().then(function (data) {
				if (!resp.ok || !data.ok) { failed++; }
			});
		}).catch(function () { failed++; }).then(function () {
			pending--;
			if (pending > 0) { return; }
			if (failed === DP_TARGETS.length) {
				// Nothing queued: no action exists to watch, so stay here
				// and report the failure.
				btn.disabled = false;
				btn.textContent = 'Deploy';
				LuminumOverlay.show({
					title: 'Deploy',
					message: failed + ' of ' + DP_TARGETS.length + ' endpoint(s) could not be queued for deploy.',
					buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
				});
				return;
			}
			// At least one endpoint queued: the deploy is one action (the
			// shared batch id) - go straight to its Action Info page.
			window.location.href = '/index.php?view=actioninfo&action=' + encodeURIComponent(batch);
		});
	});
}

// Deploy: the minimum action target confirmation (the TARGETCONF /
// TCONFTHRESHOLD server options) gates a confirmation popup naming the
// endpoint count; below the threshold (or while confirmation is disabled)
// the queueing starts immediately.
document.getElementById('deploy').addEventListener('click', function () {
	var name = document.getElementById('actionname').value.trim();
	var pkg = dpFindPkg(document.getElementById('actionpkg').value);
	if (name === '' || pkg === null) { return; }
	var description = document.getElementById('actiondesc').value.trim();
	if (DP_CONFIRM && DP_TARGETS.length >= DP_THRESHOLD) {
		LuminumOverlay.show({
			title: 'Deploy Action',
			message: 'This action will target ' + DP_TARGETS.length + ' endpoints. Are you sure you want to deploy it?',
			buttons: [
				{ label: 'Cancel', onclick: function () { LuminumOverlay.hide(); } },
				{ label: 'Deploy', onclick: function () {
					LuminumOverlay.hide();
					dpDeploy(name, description, pkg);
				} }
			]
		});
		return;
	}
	dpDeploy(name, description, pkg);
});

// --- event wiring ----------------------------------------------------------
document.getElementById('deployform').addEventListener('submit', function (e) { e.preventDefault(); });
document.getElementById('actionname').addEventListener('input', formCheck);
document.getElementById('actionpkg').addEventListener('input', function () { formCheck(); dpShow(); });
document.getElementById('actionpkg').addEventListener('focus', dpShow);
document.getElementById('actionpkg').addEventListener('blur', function () {
	dpHideTimer = setTimeout(dpHide, 150);
});
document.getElementById('actionpkg').addEventListener('keydown', function (e) {
	if (!dpDropdown || dpDropdown.style.display === 'none') { return; }
	if (e.key === 'ArrowDown') {
		if (dpItems.length) { dpHighlight = dpHighlight < 0 ? 0 : (dpHighlight + 1) % dpItems.length; dpPaint(); dpScrollHighlight(); e.preventDefault(); }
	} else if (e.key === 'ArrowUp') {
		if (dpItems.length) { dpHighlight = dpHighlight < 0 ? dpItems.length - 1 : (dpHighlight - 1 + dpItems.length) % dpItems.length; dpPaint(); dpScrollHighlight(); e.preventDefault(); }
	} else if (e.key === 'Enter') {
		if (dpHighlight >= 0 && dpItems[dpHighlight]) { dpSelectItem(dpHighlight); e.preventDefault(); }
	} else if (e.key === 'Escape') {
		dpHide(); e.preventDefault();
	}
});
document.addEventListener('mousedown', function (e) {
	if (dpDropdown && dpDropdown.style.display === 'block' &&
		!dpDropdown.contains(e.target) && e.target !== dpPkgInput()) {
		dpHide();
	}
});
// Dirty tracking: capture-phase listeners on the form cover every field's
// input/change events.
document.getElementById('deployform').addEventListener('input', markDirty, true);
document.getElementById('deployform').addEventListener('change', markDirty, true);

// The package catalog: loaded once; the form check re-runs when it lands
// (a pre-typed package - none on a fresh page - could then resolve).
fetch('/api/packages.php', { credentials: 'same-origin', headers: { 'Accept': 'application/json' } })
	.then(function (r) { return r.json(); })
	.then(function (data) {
		dpPkgs = data.packages || [];
		formCheck();
	})
	.catch(function (err) { console.error('Deploy page: package list load failed:', err); });

formCheck();
// The fields are pristine; from here on, any change is a user change.
formReady = true;
</script>
<?php endif; ?>
