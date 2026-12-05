<?php
require_once __DIR__ . '/packagemap.php';

//
// Package create/edit form POST handler. The form (view=packages&action=new
// or action=edit) posts directly to /admin/packages.php, so this branch
// bootstraps the session and DB on its own (the index.php include path is
// GET only) and validates the payload (admin/packagemap.php). Create
// inserts the package into CONTENT.PACKAGES with its PKGFILES attachments;
// edit (a hidden packageid) snapshots the pre-edit state into
// CONTENT.PACKAGEHISTORY (+PACKAGEHISTORYFILES), enforces the PKGREVS
// retention count, updates the row, and replaces the attachments. Both
// redirect back to the list (PRG). Validation failures redirect to the
// form with ?err=<code>, which shows the error in the overlay popup
// (LuminumOverlay in layout/session.js).
//
if ($_SERVER['REQUEST_METHOD'] === 'POST') {
	require_once __DIR__ . '/../layout/db.php';
	require_once __DIR__ . '/../layout/session.php';
	require_once __DIR__ . '/../layout/csrf.php';
	if (!isset($_SESSION)) { session_start(); }
	$db = luminum_db();
	// Bounce unauthenticated/expired sessions to the login page; a POST is
	// user activity, so a live session's deadline is refreshed.
	luminum_session_gate($db);
	$psid = (isset($_SESSION['SID']) && ctype_alnum($_SESSION['SID'])) ? mysqli_real_escape_string($db, $_SESSION['SID']) : '';
	$urow = null;
	if ($psid !== '') {
		$uq = mysqli_query($db, "select s.ID, u.ROLE from AUTH.SESSION s join AUTH.USERS u on u.ID = s.ID where s.SID = '$psid' and s.EXPIRES > now() and u.ENABLED = 1");
		$urow = $uq ? $uq->fetch_assoc() : null;
	}
	if ($urow === null || (int)$urow['ROLE'] > 2) {
		header('Location: /index.php?view=packages');
		exit;
	}
	// Edit mode: the form posts a hidden packageid when it was opened from
	// the list's Edit Selected button. The same validator applies, and
	// failure redirects go back to the edit form for that package.
	$editid = (isset($_POST['packageid']) && is_string($_POST['packageid']) && preg_match('/^[1-9][0-9]*$/', $_POST['packageid'])) ? (int)$_POST['packageid'] : null;
	$back = $editid !== null ? 'edit&id=' . $editid : 'new';
	// CSRF gate: the form posts the session's token in a hidden field; a
	// POST without it is a forged cross-site submission.
	if (!luminum_csrf_valid()) {
		header('Location: /index.php?view=packages&action=' . $back . '&err=csrf');
		exit;
	}
	$v = luminum_validate_package_create($_POST);
	if (!$v['ok']) {
		header('Location: /index.php?view=packages&action=' . $back . '&err=' . $v['err']);
		exit;
	}
	$p = $v['package'];
	mysqli_select_db($db, "CONTENT") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");
	$eg = function ($x) use ($db) { return mysqli_real_escape_string($db, $x); };
	// DB-backed checks the pure validator cannot do: the content set must
	// exist, the category (when given) must belong to it, the name must be
	// unique, and every attached file must exist in the repository catalog.
	$cq = mysqli_query($db, "select ID from SETS where ID = " . (int)$p['CSET']);
	if (!$cq || mysqli_num_rows($cq) === 0) {
		header('Location: /index.php?view=packages&action=' . $back . '&err=cset');
		exit;
	}
	if ($p['CATEGORY'] !== null) {
		$qq = mysqli_query($db, "select ID from CATEGORIES where ID = " . (int)$p['CATEGORY'] . " and CSID = " . (int)$p['CSET']);
		if (!$qq || mysqli_num_rows($qq) === 0) {
			header('Location: /index.php?view=packages&action=' . $back . '&err=category');
			exit;
		}
	}
	// A duplicate name is rejected (an edit is not a duplicate of its own
	// current name).
	$nq = mysqli_query($db, "select ID from PACKAGES where NAME = '" . $eg($p['NAME']) . "'" . ($editid !== null ? " and ID != $editid" : ""));
	if ($nq && mysqli_num_rows($nq) > 0) {
		header('Location: /index.php?view=packages&action=' . $back . '&err=dupname');
		exit;
	}
	// The attached files (all OSes): their names are the PKGFILES install
	// paths and their sizes sum to the package's SIZE.
	$allfiles = [];
	foreach (['LFILES', 'MFILES', 'WFILES'] as $k) {
		foreach ($p[$k] as $fid) {
			$allfiles[$fid] = true;
		}
	}
	$ids = implode(',', array_map('intval', array_keys($allfiles)));
	$fq = mysqli_query($db, "select ID,NAME,SIZE from FILES where ID in ($ids)");
	$filemap = [];
	while ($frow = mysqli_fetch_assoc($fq)) {
		$filemap[(int)$frow['ID']] = $frow;
	}
	if (count($filemap) !== count($allfiles)) {
		header('Location: /index.php?view=packages&action=' . $back . '&err=file');
		exit;
	}
	$size = 0;
	foreach ($filemap as $frow) {
		$size += (int)$frow['SIZE'];
	}
	if ($editid !== null) {
		// The package must exist (a stale edit form for a deleted package
		// bounces to the list).
		$xq = mysqli_query($db, "select ID from PACKAGES where ID = $editid");
		if (!$xq || mysqli_num_rows($xq) === 0) {
			header('Location: /index.php?view=packages');
			exit;
		}
		$sv = function ($x) use ($eg) { return $x === null ? 'null' : "'" . $eg($x) . "'"; };
		// The retention count (SYSTEM.CONFIG PKGREVS): 0/absent disables
		// history (no snapshot is taken), > 0 keeps the newest N revisions.
		$keep = 0;
		$kq = mysqli_query($db, "select CVAL from SYSTEM.CONFIG where CKEY = 'PKGREVS'");
		if ($kq && ($krow = $kq->fetch_assoc()) !== null && ctype_digit($krow['CVAL'])) { $keep = (int)$krow['CVAL']; }
		if ($keep > 0) {
			// Revision history: snapshot the pre-edit state into
			// PACKAGEHISTORY (REV = the next number for this package) and its
			// file attachments into PACKAGEHISTORYFILES before the UPDATE
			// applies the new values, so the edit form's Revisions select can
			// roll the package back to any prior version.
			$nextrev = 1;
			$revq = mysqli_query($db, "select COALESCE(MAX(REV), 0) from PACKAGEHISTORY where ID = $editid");
			if ($revq && ($rrow = $revq->fetch_row()) !== null) { $nextrev = (int)$rrow[0] + 1; }
			$curq = mysqli_query($db, "select NAME,DESCRIPTION,DOWNLOADTIMEOUT,COMPLETIONTIMEOUT,CSET,CATEGORY,SIZE,MAC,LIN,WIN,MSCRIPT,LSCRIPT,WSCRIPT from PACKAGES where ID = $editid");
			if ($curq && ($crow = $curq->fetch_assoc()) !== null) {
				$revins = "insert into PACKAGEHISTORY (ID,REV,NAME,DESCRIPTION,DOWNLOADTIMEOUT,COMPLETIONTIMEOUT,CSET,CATEGORY,SIZE,MAC,LIN,WIN,MSCRIPT,LSCRIPT,WSCRIPT,TIMESTAMP,EDITOR) values ("
					. $editid . "," . $nextrev . ",'" . $eg($crow['NAME']) . "','" . $eg($crow['DESCRIPTION']) . "','" . $eg($crow['DOWNLOADTIMEOUT']) . "','" . $eg($crow['COMPLETIONTIMEOUT']) . "',"
					. (int)$crow['CSET'] . "," . ($crow['CATEGORY'] === null ? 'null' : (int)$crow['CATEGORY']) . ",'" . $eg($crow['SIZE']) . "',"
					. (int)$crow['MAC'] . "," . (int)$crow['LIN'] . "," . (int)$crow['WIN'] . ","
					. $sv($crow['MSCRIPT']) . "," . $sv($crow['LSCRIPT']) . "," . $sv($crow['WSCRIPT']) . ",now()," . (int)$urow['ID'] . ")";
				if (!mysqli_query($db, $revins)) {
					header('Location: /index.php?view=packages&action=' . $back . '&err=save');
					exit;
				}
				$pfq = mysqli_query($db, "select OS,FILEID,PATH from PKGFILES where PKGID = $editid");
				while ($pfrow = mysqli_fetch_assoc($pfq)) {
					$pfins = "insert into PACKAGEHISTORYFILES (ID,REV,OS,FILEID,PATH) values (" . $editid . "," . $nextrev . ",'" . $eg($pfrow['OS']) . "'," . (int)$pfrow['FILEID'] . ",'" . $eg($pfrow['PATH']) . "')";
					if (!mysqli_query($db, $pfins)) {
						header('Location: /index.php?view=packages&action=' . $back . '&err=save');
						exit;
					}
				}
			}
			// Enforce the retention: keep only the newest N revisions,
			// deleting the oldest beyond the count (and their file
			// attachments).
			$keeprevs = "select REV from (select REV from PACKAGEHISTORY where ID = $editid order by REV desc limit $keep) t";
			$prune = "delete from PACKAGEHISTORY where ID = $editid and REV not in ($keeprevs)";
			if (!mysqli_query($db, $prune)) {
				header('Location: /index.php?view=packages&action=' . $back . '&err=save');
				exit;
			}
			$prunef = "delete from PACKAGEHISTORYFILES where ID = $editid and REV not in ($keeprevs)";
			if (!mysqli_query($db, $prunef)) {
				header('Location: /index.php?view=packages&action=' . $back . '&err=save');
				exit;
			}
		}
		// Apply the posted fields to the package row.
		$upd = "update PACKAGES set NAME = '" . $eg($p['NAME']) . "',DESCRIPTION = '" . $eg($p['DESCRIPTION']) . "',DOWNLOADTIMEOUT = '" . $eg($p['DOWNLOADTIMEOUT']) . "',COMPLETIONTIMEOUT = '" . $eg($p['COMPLETIONTIMEOUT']) . "',CSET = " . (int)$p['CSET'] . ",CATEGORY = "
			. ($p['CATEGORY'] === null ? 'null' : (int)$p['CATEGORY']) . ",SIZE = '" . $size . "',MAC = " . (int)$p['MAC'] . ",LIN = " . (int)$p['LIN'] . ",WIN = " . (int)$p['WIN'] . ",MSCRIPT = " . $sv($p['MSCRIPT'])
			. ",LSCRIPT = " . $sv($p['LSCRIPT']) . ",WSCRIPT = " . $sv($p['WSCRIPT']) . ",MODIFIED = now(),EDITOR = " . (int)$urow['ID'] . " where ID = $editid";
		if (!mysqli_query($db, $upd)) {
			header('Location: /index.php?view=packages&action=' . $back . '&err=save');
			exit;
		}
		// Replace the PKGFILES attachments: drop the old rows, insert the new
		// (the file's catalog name as its install path). Files no longer
		// referenced by any package are swept by the broker's orphan pass.
		if (!mysqli_query($db, "delete from PKGFILES where PKGID = $editid")) {
			header('Location: /index.php?view=packages&action=' . $back . '&err=save');
			exit;
		}
		$osnames = ['LFILES' => 'Linux', 'MFILES' => 'macOS', 'WFILES' => 'Windows'];
		foreach ($osnames as $key => $osname) {
			foreach ($p[$key] as $fid) {
				$frow = $filemap[$fid];
				$insf = "insert into PKGFILES (PKGID,OS,FILEID,PATH) values (" . $editid . ",'" . $osname . "'," . $fid . ",'" . $eg($frow['NAME']) . "')";
				if (!mysqli_query($db, $insf)) {
					header('Location: /index.php?view=packages&action=' . $back . '&err=save');
					exit;
				}
			}
		}
		header('Location: /index.php?view=packages');
		exit;
	}
	$ins = "insert into PACKAGES (NAME,DESCRIPTION,DOWNLOADTIMEOUT,COMPLETIONTIMEOUT,CSET,CATEGORY,SIZE,MAC,LIN,WIN,MSCRIPT,LSCRIPT,WSCRIPT,AUTHOR,CREATED) values ("
		. "'" . $eg($p['NAME']) . "','" . $eg($p['DESCRIPTION']) . "','" . $eg($p['DOWNLOADTIMEOUT']) . "','" . $eg($p['COMPLETIONTIMEOUT']) . "',"
		. (int)$p['CSET'] . "," . ($p['CATEGORY'] === null ? 'null' : (int)$p['CATEGORY']) . ",'" . $size . "',"
		. (int)$p['MAC'] . "," . (int)$p['LIN'] . "," . (int)$p['WIN'] . ","
		. ($p['MSCRIPT'] === null ? 'null' : "'" . $eg($p['MSCRIPT']) . "'") . ","
		. ($p['LSCRIPT'] === null ? 'null' : "'" . $eg($p['LSCRIPT']) . "'") . ","
		. ($p['WSCRIPT'] === null ? 'null' : "'" . $eg($p['WSCRIPT']) . "'") . ","
		. (int)$urow['ID'] . ",now())";
	if (!mysqli_query($db, $ins)) {
		header('Location: /index.php?view=packages&action=new&err=save');
		exit;
	}
	$pkgid = (int)mysqli_insert_id($db);
	// The PKGFILES attachments: one row per (package, OS, file), the file's
	// catalog name as its install path inside the package.
	$osnames = ['LFILES' => 'Linux', 'MFILES' => 'macOS', 'WFILES' => 'Windows'];
	foreach ($osnames as $key => $osname) {
		foreach ($p[$key] as $fid) {
			$frow = $filemap[$fid];
			$insf = "insert into PKGFILES (PKGID,OS,FILEID,PATH) values (" . $pkgid . ",'" . $osname . "'," . $fid . ",'" . $eg($frow['NAME']) . "')";
			if (!mysqli_query($db, $insf)) {
				header('Location: /index.php?view=packages&action=new&err=save');
				exit;
			}
		}
	}
	header('Location: /index.php?view=packages');
	exit;
}

mysqli_select_db($db, "CONTENT") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");

$starttime = microtime(true);
$pkgquery = mysqli_query($db, "select p.ID,p.NAME,p.DESCRIPTION,p.SIZE,u.USERNAME as AUTHOR,p.CREATED,p.MODIFIED,e.USERNAME as EDITORNAME from PACKAGES p left join AUTH.USERS u on p.AUTHOR = u.ID left join AUTH.USERS e on p.EDITOR = e.ID order by p.ID");
$csets = mysqli_query($db, "select ID,NAME from SETS order by NAME");
// The server options' "Default Content Set for new Packages" (SYSTEM.CONFIG
// DEFPKGSET): preselected in the create form's content set dropdown (the
// first set stays selected when the key is unset or names a set the form
// does not offer).
$defpkgset = "";
$defq = mysqli_query($db, "select CVAL from SYSTEM.CONFIG where CKEY = 'DEFPKGSET'");
if ($defrow = mysqli_fetch_assoc($defq)) { $defpkgset = $defrow["CVAL"]; }
// The OS each package has files for (PKGFILES, distinct OS per package) -
// the authoritative deployable-OS list (the PACKAGES MAC/LIN/WIN flags are
// not consulted, matching the deploy API and api/packages.php).
$pkgos = [];
if (mysqli_num_rows($pkgquery) > 0) {
	$osq = mysqli_query($db, "select PKGID,OS from PKGFILES group by PKGID,OS order by OS");
	while ($osrow = mysqli_fetch_assoc($osq)) {
		$pkgos[(int)$osrow['PKGID']][] = $osrow['OS'];
	}
}
$endtime = microtime(true);

$duration = number_format((float)$endtime - $starttime, 2, '.', '');
$pkgcount = mysqli_num_rows($pkgquery);
?>

<div class="content">

<?php if ($_GET["view"] == "packages"): ?>
        <?php if (!isset($_GET["action"])): ?>

	<h1>Packages</h1>

	<div class="module-content">
                <?php
                print "<div class=\"pageactions\">\n";
                if (isset($acctrole) && $acctrole <= 2) {
                        print "<a href=\"/index.php?view=packages&action=new\"><button class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\">Create New</button></a>\n";
                        print "<button id=\"modify\" class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Edit Selected</button>\n";
                        print "<button id=\"delete\" class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Delete Selected</button>\n";
                        }
                print "<button class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Get Info</button>\n";
                print "</div>\n";
                ?>
		<table style="margin-top: 10px; table-layout: fixed;">
		<colgroup><col style="width: 32px;"><col><col><col style="width: 95px;"><col style="width: 75px;"><col style="width: 75px;"><col style="width: 165px;"><col style="width: 150px;"><col style="width: 120px;"></colgroup>
		<tr class="luminum-bar"><td colspan="9"><div style="position: absolute; padding-top: 7px; padding-left: 5px;"><span id="viscount"><?php print $pkgcount; ?></span> of <span id="totcount"><?php print $pkgcount; ?></span> items <span id="selcount"></span></div>
		<div style="float: right; text-align: right; padding-right: 5px;">Content Set: <select id="contentset" name="contentset" style="margin-left: 2px; margin-right: 30px; margin-top: 2px; width: 170px; height: 28px;" <?php if ($pkgcount == 0) { print "disabled=\"disabled\""; } ?>>
			<option value="all">All</option>
			<?php
			while ($csrow = mysqli_fetch_assoc($csets)) {
				print "<option value=\"" . $csrow["ID"] . "\">" . $csrow["NAME"] . "</option>\n";
				}
			?>
		</select> Filter: <input type="text" id="packagesfilter" style="font-size: 15px; padding: 3px; margin-top: 0;" <?php if ($pkgcount == 0) { print "disabled=\"disabled\""; } ?> maxlength="64"></div></td></tr>
		<tr class="luminum-head"><td>
		<?php
			if ($pkgcount == 0) { print "<input type=\"checkbox\" disabled=\"disabled\">"; }
			else { print "<input type=\"checkbox\">"; }
		?>
		</td><td>Name</td><td>Description</td><td style="text-align: center;">Supports</td><td>Size</td><td>Author</td><td>Create Date</td><td>Last Modification</td><td>Modified By</td></tr>
		<?php

		if ($pkgcount == 0) {
			print "<tr><td colspan=\"9\" style=\"text-align: center; background-color: #494a69; font-weight: normal; font-style: italic;\">No Results</td></tr>\n";
			}
		else {
			while($row = mysqli_fetch_assoc($pkgquery)) {
				$compat = "";
				$modified = ($row["MODIFIED"] !== null && $row["MODIFIED"] !== '') ? $row["MODIFIED"] : "Never";
				// A package that has never been modified has no modifier:
				// the Modified By cell is blank when Last Modification is
				// "Never" (not a second "Never").
				$editor = ($row["MODIFIED"] !== null && $row["MODIFIED"] !== '' && $row["EDITORNAME"] !== null && $row["EDITORNAME"] !== '') ? $row["EDITORNAME"] : "";
				foreach ((isset($pkgos[$row["ID"]]) ? $pkgos[$row["ID"]] : []) as $os) {
					if ($os == "macOS") { $compat .= "<img src=\"/images/macos.png\" alt=\"macOS\" style=\"width: 24px; height: 24px;\">"; }
					elseif ($os == "Linux") { $compat .= "<img src=\"/images/linux.png\" alt=\"Linux\" style=\"width: 24px; height: 24px;\">"; }
					elseif ($os == "Windows") { $compat .= "<img src=\"/images/windows.png\" alt=\"Windows\" style=\"width: 24px; height: 24px;\">"; }
					}
				print "<tr class=\"luminum-row\"><td id=\"" . $row["ID"] . "A\" style=\"background-color: #494a69;\"><input id=\"ID" . $row["ID"] . "\" type=\"checkbox\" onclick=\"rowHighlight(" . $row["ID"] . "); pkgAllCheck();\"></td><td id=\"" . $row["ID"] . "B\" style=\"background-color: #494a69; font-weight: normal;\">" . $row["NAME"] . "</td><td id=\"" . $row["ID"] . "C\" style=\"background-color: #494a69; font-weight: normal;\">" . $row["DESCRIPTION"] . "</td><td id=\"" . $row["ID"] . "D\" style=\"background-color: #494a69; font-weight: normal; text-align: center;\">" . $compat . "</td><td id=\"" . $row["ID"] . "E\" style=\"background-color: #494a69; font-weight: normal;\">" . luminum_format_bytes($row["SIZE"]) . "</td><td id=\"" . $row["ID"] . "F\" style=\"background-color: #494a69; font-weight: normal;\">" . $row["AUTHOR"] . "</td><td id=\"" . $row["ID"] . "G\" style=\"background-color: #494a69; font-weight: normal;\">" . $row["CREATED"] . "</td>" . "<td id=\"" . $row["ID"] . "H\" style=\"background-color: #494a69; font-weight: normal;\">" . $modified . "</td><td id=\"" . $row["ID"] . "I\" style=\"background-color: #494a69; font-weight: normal;\">" . $editor . "</td></tr>\n";
				}
			}
		?>
		<tr class="luminum-bar" style="height: 35px;"><td colspan="9"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i>Query Completed in <?php print $duration; ?> Seconds</i></div></td></tr>
		</table>
	</div>

<script src="layout/table.js"></script>
<script>
// Header counters, matching the Sensors and Client Status tables: the
// displayed count tracks the text filter, and "(N Selected)" appears next
// to the counts while any rows are checked.
LuminumTable.attachTextFilter('packagesfilter', function (visible) {
	document.getElementById('viscount').textContent = visible;
	});

// Column sort: a header click sorts the table by that column (ascending
// first, descending on the second click, cleared on the third); the arrow
// marker in the header shows the active column and direction.
var packagesSortTable = document.getElementById('packagesfilter');
if (packagesSortTable) { LuminumTable.attachHeaderSort(packagesSortTable.closest('table')); }

function rowHighlight(idnum) {
	var checkBox = document.getElementById("ID" + idnum);
	var bgcolor = (checkBox.checked == true) ? "#686993" : "#494a69";
	document.getElementById(idnum + "A").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "B").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "C").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "D").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "E").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "F").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "G").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "H").style.backgroundColor = bgcolor;
	document.getElementById(idnum + "I").style.backgroundColor = bgcolor;
	}

function pkgAllCheck() {
	var n = 0;
	document.querySelectorAll('input[id^="ID"]').forEach(function (cb) { if (cb.checked) { n++; } });
	document.getElementById('selcount').textContent = n > 0 ? '(' + n + ' Selected)' : '';
	var del = document.getElementById('delete');
	if (del) { del.disabled = n > 0 ? false : 'disabled'; }
	// Edit Selected is enabled only for a single selection (0 or >1 disables
	// it); Delete Selected works for any non-empty selection.
	var mod = document.getElementById('modify');
	if (mod) { mod.disabled = (n === 1) ? false : 'disabled'; }
	}

// Edit Selected: opens the create form pre-filled with the selected
// package's stored values (pkgAllCheck() only enables the button for a
// single selection).
var pkgModifyBtn = document.getElementById('modify');
if (pkgModifyBtn) {
	pkgModifyBtn.addEventListener('click', function () {
		var sel = null;
		document.querySelectorAll('input[id^="ID"]').forEach(function (cb) { if (cb.checked) { sel = cb.id.slice(2); } });
		if (sel !== null) { window.location.href = '/index.php?view=packages&action=edit&id=' + sel; }
	});
}

// Delete Selected: confirm via the message overlay, then POST the checked
// ids to the delete endpoint. The endpoint refuses packages assigned to
// running actions and reports them back; the rest are deleted (package row,
// attachments, and any file no surviving package references - catalog row
// and blob).
var pkgDeleteBtn = document.getElementById('delete');
if (pkgDeleteBtn) {
	pkgDeleteBtn.addEventListener('click', function () {
		var ids = [];
		document.querySelectorAll('input[id^="ID"]').forEach(function (cb) { if (cb.checked) { ids.push(cb.id.slice(2)); } });
		if (ids.length === 0) { return; }
		var plural = ids.length > 1 ? 's' : '';
		LuminumOverlay.show({
			title: 'Delete Package' + plural,
			message: 'Delete ' + ids.length + ' package' + plural + '? Any files not attached to other packages will be removed from the server. Packages assigned to running actions will not be deleted.',
			buttons: [
				{ label: 'Cancel', onclick: function () { LuminumOverlay.hide(); } },
				{ label: 'Delete', onclick: function () {
					LuminumOverlay.hide();
					fetch('/api/packages.php?action=delete', {
						method: 'POST',
						headers: { 'Content-Type': 'application/json', 'X-CSRF-Token': document.querySelector('meta[name="csrf-token"]').content },
						body: JSON.stringify({ ids: ids })
					})
					.then(function (r) { return r.json().then(function (d) { return { ok: r.ok, d: d }; }); })
					.then(function (res) {
						if (!res.ok) {
							LuminumOverlay.show({
								title: 'Delete Failed',
								message: res.d.error || 'The packages could not be deleted.',
								buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
							});
							return;
						}
						var blocked = res.d.blocked || [];
						if (blocked.length > 0) {
							var names = blocked.map(function (b) { return b.name + ' (' + b.reason + ')'; }).join('; ');
							LuminumOverlay.show({
								title: 'Some Packages Were Not Deleted',
								message: 'The following packages are assigned to running actions and were not deleted: ' + names + '. The rest were deleted.',
								buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); window.location.href = '/index.php?view=packages'; } }]
							});
							return;
						}
						window.location.href = '/index.php?view=packages';
					})
					.catch(function () {
						LuminumOverlay.show({
							title: 'Delete Failed',
							message: 'The delete request could not be completed.',
							buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
						});
					});
				} }
			]
		});
		});
	}
</script>

	<?php elseif ($_GET["action"] == "new" || $_GET["action"] == "edit"): ?>

		<?php
		// Edit mode (the list's Edit Selected button) loads the selected
		// package's stored values, its per-OS file attachments, and its
		// prior revisions so the form renders exactly like the create form
		// with the fields pre-filled and a Revisions select. A
		// missing/unknown id renders an error in place - the console header
		// is already printed by index.php, so a header() redirect is no
		// longer possible here.
		$pkg = null;
		if ($_GET["action"] == "edit") {
			$pid = (isset($_GET["id"]) && preg_match('/^[1-9][0-9]*$/', $_GET["id"])) ? (int)$_GET["id"] : 0;
			if ($pid !== 0) {
				$pq = mysqli_query($db, "select ID,NAME,DESCRIPTION,DOWNLOADTIMEOUT,COMPLETIONTIMEOUT,CSET,CATEGORY,SIZE,MAC,LIN,WIN,MSCRIPT,LSCRIPT,WSCRIPT,MODIFIED from PACKAGES where ID = $pid");
				$pkg = ($pq && mysqli_num_rows($pq) > 0) ? $pq->fetch_assoc() : null;
			}
		}
		// The package's current per-OS file attachments (the edit form's
		// pre-fill); the create form has none.
		$pkgfiles = ['Linux' => [], 'Mac' => [], 'Windows' => []];
		if ($pkg !== null) {
			$pfq = mysqli_query($db, "select pf.OS, pf.FILEID, f.NAME, f.SIZE from PKGFILES pf join FILES f on f.ID = pf.FILEID where pf.PKGID = " . (int)$pkg['ID']);
			while ($pfrow = mysqli_fetch_assoc($pfq)) {
				$oskey = ($pfrow['OS'] == 'macOS') ? 'Mac' : ($pfrow['OS'] == 'Linux' ? 'Linux' : 'Windows');
				$pkgfiles[$oskey][] = ['fileid' => (int)$pfrow['FILEID'], 'name' => $pfrow['NAME'], 'size' => (int)$pfrow['SIZE']];
			}
		}
		// The retention count (SYSTEM.CONFIG PKGREVS): 0/absent disables
		// history, and the Revisions select is not rendered.
		$pkgrevs = 0;
		$kq = mysqli_query($db, "select CVAL from SYSTEM.CONFIG where CKEY = 'PKGREVS'");
		if ($kq && ($krow = $kq->fetch_assoc()) !== null && ctype_digit($krow['CVAL'])) { $pkgrevs = (int)$krow['CVAL']; }
		// The package's prior revisions (newest first): each snapshot's
		// datetime labels a Revisions select option, and the embedded
		// payload carries the per-OS command + file list so selecting a
		// revision loads its state instantly, without a round trip.
		$revisions = [];
		if ($pkg !== null) {
			$rq = mysqli_query($db, "select REV,TIMESTAMP,MAC,LIN,WIN,MSCRIPT,LSCRIPT,WSCRIPT from PACKAGEHISTORY where ID = " . (int)$pkg['ID'] . " order by REV desc");
			if ($rq) {
				while ($rrow = mysqli_fetch_assoc($rq)) {
					$rev = (int)$rrow['REV'];
					$revfiles = ['Linux' => [], 'Mac' => [], 'Windows' => []];
					$rfq = mysqli_query($db, "select pf.OS, pf.FILEID, f.NAME, f.SIZE from PACKAGEHISTORYFILES pf join FILES f on f.ID = pf.FILEID where pf.ID = " . (int)$pkg['ID'] . " and pf.REV = $rev");
					while ($frow = mysqli_fetch_assoc($rfq)) {
						$oskey = ($frow['OS'] == 'macOS') ? 'Mac' : ($frow['OS'] == 'Linux' ? 'Linux' : 'Windows');
						$revfiles[$oskey][] = ['fileid' => (int)$frow['FILEID'], 'name' => $frow['NAME'], 'size' => (int)$frow['SIZE']];
					}
					$revisions[] = [
						'rev' => $rev,
						'ts' => $rrow['TIMESTAMP'],
						'len' => (int)$rrow['LIN'], 'men' => (int)$rrow['MAC'], 'wen' => (int)$rrow['WIN'],
						'lcmd' => $rrow['LSCRIPT'], 'mcmd' => $rrow['MSCRIPT'], 'wcmd' => $rrow['WSCRIPT'],
						'lfiles' => $revfiles['Linux'], 'mfiles' => $revfiles['Mac'], 'wfiles' => $revfiles['Windows'],
					];
				}
			}
		}
		// The stored timeouts split back into the form's number + unit
		// selects (null on the create form, which keeps its defaults).
		$dtparts = ($pkg !== null) ? luminum_package_timeout_parts($pkg['DOWNLOADTIMEOUT']) : null;
		$ctparts = ($pkg !== null) ? luminum_package_timeout_parts($pkg['COMPLETIONTIMEOUT']) : null;
		// The package's category/set names, for the pre-selected options (the
		// set may be one the form's list does not offer, e.g. "Luminum Core").
		$catname = null;
		if ($pkg !== null && $pkg['CATEGORY'] !== null) {
			$qc = mysqli_query($db, "select NAME from CATEGORIES where ID = " . (int)$pkg['CATEGORY']);
			$cr = $qc ? $qc->fetch_assoc() : null;
			if ($cr !== null) { $catname = $cr['NAME']; }
		}
		$csetname = null;
		if ($pkg !== null) {
			$qs = mysqli_query($db, "select NAME from SETS where ID = " . (int)$pkg['CSET']);
			$sr = $qs ? $qs->fetch_assoc() : null;
			if ($sr !== null) { $csetname = $sr['NAME']; }
		}
		// The per-set category catalog for the form's category select:
		// every CATEGORIES row grouped by its set, embedded in the page so
		// the select can be repopulated when the content set changes
		// without a round trip. Covers sets the select does not offer too
		// (the edit form's current set, e.g. "Luminum Core").
		$csetcats = [];
		$catq = mysqli_query($db, "select CSID,ID,NAME from CATEGORIES order by NAME");
		while ($ccrow = mysqli_fetch_assoc($catq)) {
			$csetcats[(int)$ccrow['CSID']][] = [(int)$ccrow['ID'], $ccrow['NAME']];
		}
		// The edit form's JS payload (null on the create form): the package's
		// current per-OS state, loaded into the form on page load.
		$editdata = null;
		if ($pkg !== null) {
			$editdata = [
				'len' => (int)$pkg['LIN'], 'men' => (int)$pkg['MAC'], 'wen' => (int)$pkg['WIN'],
				'lcmd' => $pkg['LSCRIPT'], 'mcmd' => $pkg['MSCRIPT'], 'wcmd' => $pkg['WSCRIPT'],
				'lfiles' => $pkgfiles['Linux'], 'mfiles' => $pkgfiles['Mac'], 'wfiles' => $pkgfiles['Windows'],
			];
		}
		?>
		<?php
		if ($_GET["action"] == "edit" && $pkg === null): ?>
		<h1 style="color: red">Package Not Found</h1>

		<?php
		elseif (isset($acctrole) && $acctrole <= 2): ?>
		<h1><?php print $pkg !== null ? 'Edit Package' : 'Create New Package'; ?></h1>

		<?php if (isset($_GET["err"])): ?>
		<script>
		// layout/session.js (LuminumOverlay) is loaded in the footer, so the
		// error popup is shown once the page has finished loading.
		window.addEventListener('DOMContentLoaded', function () {
			LuminumOverlay.show({
				title: 'Save Error',
				message: <?php print json_encode(luminum_package_error_message($_GET["err"]), JSON_HEX_TAG | JSON_HEX_AMP | JSON_HEX_APOS | JSON_HEX_QUOT); ?>,
				buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
			});
		});
		</script>
		<?php endif; ?>

		<form id="npform" action="/admin/packages.php" method="POST">
		<?php luminum_csrf_field(); ?>
		<!-- Set on the edit form (the list's Edit Selected button); empty on
		     the create form. The POST handler uses it to switch to the
		     update + revision-snapshot path. -->
		<input type="hidden" name="packageid" value="<?php print $pkg !== null ? (int)$pkg['ID'] : ''; ?>">
		<!-- The per-OS file lists are not form fields; their file ids are
		     copied into these repeated hidden inputs by formCheck(). -->
		<!-- The Add File buttons drive this shared picker. -->
		<input id="pkgfileinput" type="file" style="display: none;">
		<div class="pagecol">
		<div class="pageactions">
			<a href="/index.php?view=packages" id="cancel"><button type="button" class="formgo" style="margin-right: 0px;">Cancel</button></a>
			<button id="save" class="formgo" disabled="disabled" style="margin-right: 0;">Save Package</button>
		</div>

		<div class="module-content" style="overflow: auto; min-width: 1000px;">
			<div style="float: left; margin-bottom: 10px;">
				<table style="margin-top: 10px; margin-bottom: 20px; border: 0;">
				<tr><td style="background-color: transparent; border: 0; color: #444;">Name: <span style="color: red;">*</span></td><td style="background-color: transparent; border: 0; color: #444;">Download Timeout: <span style="color: red;">*</span> <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"> <span class="tooltiptext">Specifies how long the client should wait to fully download the package files before aborting the operation<br><br>Default: 2 Minutes</span></div></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="pkgname" tabindex="1" style="width: 400px;" maxlength="128" value="<?php print $pkg !== null ? htmlspecialchars($pkg['NAME'], ENT_QUOTES) : ''; ?>"></td><td style="background-color: transparent; border: 0; color: #444;"><input id="timeout" name="timeout" tabindex="3" type="text" style="width: 30px;" value="<?php print $dtparts !== null ? $dtparts['num'] : '2'; ?>" maxlength="3"><select id="tint" name="tint" tabindex="4" style="width: 100px; margin-left: 10px; height: 33px;"><option value="sec"<?php print ($dtparts !== null && $dtparts['unit'] === 'sec') ? ' selected="selected"' : ''; ?>>Second(s)</option><option value="min"<?php print ($dtparts === null || $dtparts['unit'] === 'min') ? ' selected="selected"' : ''; ?>>Minute(s)</option></select></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Description: <span style="color: red;">*</span></td><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Completion Timeout: <span style="color: red;">*</span> <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"> <span class="tooltiptext">Specifies how long the client should wait for the specified command to finish<br><br>Default: 5 Minutes</span></div></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="pkgdesc" tabindex="2" style="width: 400px;" maxlength="128" value="<?php print $pkg !== null ? htmlspecialchars($pkg['DESCRIPTION'], ENT_QUOTES) : ''; ?>"></td><td style="background-color: transparent; border: 0; color: #444;"><input id="dtimeout" name="dtimeout" tabindex="5" type="text" style="width: 30px;" value="<?php print $ctparts !== null ? $ctparts['num'] : '5'; ?>" maxlength="3"><select id="ctint" name="ctint" tabindex="6" style="width: 100px; margin-left: 10px; height: 33px;"><option value="sec"<?php print ($ctparts !== null && $ctparts['unit'] === 'sec') ? ' selected="selected"' : ''; ?>>Second(s)</option><option value="min"<?php print ($ctparts === null || $ctparts['unit'] === 'min') ? ' selected="selected"' : ''; ?>>Minute(s)</option></select></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Content Set: <span style="color: red;">*</span></td><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Category:</td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><select id="contentset" name="contentset" tabindex="7" style="font-size: 15px; height: 33px; width: 430px; margin-left: 2px; margin-right: 30px;">
				<?php
				// The create form preselects the Server Options "Default
				// Content Set for new Packages"; the edit form preselects the
				// package's own set (added as an option when it is one the
				// list does not offer, e.g. "Luminum Core").
				$csetlisted = false;
				while ($csrow = mysqli_fetch_assoc($csets)) {
					if ($csrow["NAME"] == "Luminum Core") { continue; }
					$iscur = ($pkg !== null && (int)$csrow["ID"] === (int)$pkg['CSET']);
					$isdef = ($pkg === null && $csrow["ID"] == $defpkgset);
					if ($iscur) { $csetlisted = true; }
					print "<option value=\"" . $csrow["ID"] . "\"" . (($iscur || $isdef) ? ' selected="selected"' : '') . ">" . $csrow["NAME"] . "</option>\n";
					}
				if ($pkg !== null && !$csetlisted && $csetname !== null) {
					print "<option value=\"" . (int)$pkg['CSET'] . "\" selected=\"selected\">" . htmlspecialchars($csetname, ENT_QUOTES) . "</option>\n";
					}
				?>
				</select></td><td style="background-color: transparent; border: 0; color: #444;"><select id="category" name="category" tabindex="8" style="font-size: 15px; height: 33px; width: 430px; margin-left: 2px; margin-right: 30px;">
				<option value="none">(None)</option>
				<?php
				if ($pkg !== null && $pkg['CATEGORY'] !== null && $catname !== null) {
					print "<option value=\"" . (int)$pkg['CATEGORY'] . "\" selected=\"selected\">" . htmlspecialchars($catname, ENT_QUOTES) . "</option>\n";
					}
				?>
				</select></td></tr>
				</table>

			</div>

		<hr style="width: 99%;">

		<div style="float: left; margin-left: 10px;">
			<table style="width: 250px; margin-left: auto; margin-right: auto; margin-top: 20px;">
			<tr><td style="width: 80px;">OS</td><td>Enabled</td><td style="text-align: center; width: 80px;">Size</td></tr>
			<tr><td style="background-color: #494a69; font-weight: normal;">Linux</td><td id="len" style="text-align: center; background-color: #494a69; font-weight: normal;"><span style="font-weight: bold; font-size: 13px; color: #cf1104;">&#10060;</span></td><td id="lsize" style="background-color: #494a69; font-weight: normal;"></td></tr>
			<tr><td style="background-color: #494a69; font-weight: normal;">Mac</td><td id="men" style="text-align: center; background-color: #494a69; font-weight: normal;"><span style="font-weight: bold; font-size: 13px; color: #cf1104;">&#10060;</span></td><td id="msize" style="background-color: #494a69; font-weight: normal;"></tr>
			<tr><td style="background-color: #494a69; font-weight: normal;">Windows</td><td id="wen" style="text-align: center; background-color: #494a69; font-weight: normal;"><span style="font-weight: bold; font-size: 13px; color: #cf1104;">&#10060;</span></td><td id="wsize" style="background-color: #494a69; font-weight: normal;"></tr>
			</table>
			<?php if ($pkg !== null && $pkgrevs > 0 && count($revisions) > 0): ?>
			<div style="margin-top: 20px;">
				<span style="color: #444; font-weight: bold;">Revisions:</span><br>
				<select id="revisions" size="5" style="width: 250px; font-size: 15px; margin-top: 5px;">
				<option value="Current" selected="selected">Current (<?php print htmlspecialchars($pkg['MODIFIED'], ENT_QUOTES); ?>)</option>
				<?php foreach ($revisions as $r): ?>
				<option value="<?php print $r['rev']; ?>"><?php print htmlspecialchars($r['ts'], ENT_QUOTES); ?></option>
				<?php endforeach; ?>
				</select>
			</div>
			<?php endif; ?>
		</div>

		<div class="module-content" style="padding: 0 1px 1px 0; width: 700px; margin-left: auto; margin-right: auto; margin-top: 30px;">
			<div class="tabbar tabbarback">
				<button type="button" class="tabbaritem tabbutton tablink tabbarsel" style="border-right: 1px solid #07f;" onclick="switchTab(event, 'Linux')">Linux</button>
				<button type="button" class="tabbaritem tabbutton tablink" style="border-right: 1px solid #07f;" onclick="switchTab(event, 'macOS')">macOS</button>
				<button type="button" class="tabbaritem tabbutton tablink" style="border-right: 1px solid #07f;" onclick="switchTab(event, 'Windows')">Windows</button>
			</div>

			<div style="margin: 8px 0 0 0; width: 100%;" id="Linux" class="configtab">
				<div style="text-align: left; color: #444;">
					<input id="lpselect" name="leselect" type="checkbox" style="margin-left: 8px;" onclick="pkosToggle('Linux');"> <span style="cursor: normal; user-select: none;" onclick="labelToggle('Linux')">Enabled</span>
                                </div>
                                <div id="lfeditor" style="background-color: #eee; margin-top: 7px; color: #444; width: 100%; opacity: 0.5; user-select: none;">
					<div style="width: 500px; margin: 0 auto; padding-top: 20px;">
					Command: <input type="text" id="lpkgcmd" name="lscript" style="width: 400px;" value="/bin/sh ./" disabled="disabled">
					</div>
					<div style="width: 500px; margin: 0 auto; padding-top: 20px; padding-bottom: 40px; overflow: hidden;">
						<div style="float: left; margin-right: 50px;">
						Files:<br>
						<select id="lfiles" size="8" style="width: 225px; height: 138px; box-sizing: border-box; border-radius: 6px;" disabled="disabled" onchange="pkgFileSelected('Linux')"></select>
						<div style="margin-top: 10px; width: 225px; text-align: center;">
						<button type="button" class="formgo" id="lfadd" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileAdd('Linux')">Add File</button> <button type="button" class="formgo" id="lremoveall" disabled="disabled" onclick="pkgFileRemoveAll('Linux')">Remove All</button>
						</div>
						</div>

						<div>
						<br>
						Selected File Size: <span id="lfsel">—</span><br>
						<br>
						<button type="button" class="formgo" id="lremove" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileRemove('Linux')">Remove</button> <button type="button" class="formgo" id="ldownload" disabled="disabled" onclick="pkgFileDownload('Linux')">Download</button>
						<br>
						</div>
					</div>
				</div>
			</div>

			<div style="margin: 8px 0 0 0; width: 100%; display: none;" id="macOS" class="configtab">
				<div style="text-align: left; color: #444;">
					<input id="mpselect" name="meselect" type="checkbox" style="margin-left: 8px;" onclick="pkosToggle('Mac');"> <span style="cursor: normal; user-select: none;" onclick="labelToggle('Mac');">Enabled</span>
				</div>
                                <div id="mfeditor" style="background-color: #eee; margin-top: 7px; color: #444; width: 100%; opacity: 0.5; user-select: none;">
					<div style="width: 500px; margin: 0 auto; padding-top: 20px;">
					Command: <input type="text" id="mpkgcmd" name="mscript" style="width: 400px;" value="/bin/sh ./" disabled="disabled">
					</div>
					<div style="width: 500px; margin: 0 auto; padding-top: 20px; padding-bottom: 40px; overflow: hidden;">
						<div style="float: left; margin-right: 50px;">
						Files:<br>
						<select id="mfiles" size="8" style="width: 225px; height: 138px; box-sizing: border-box; border-radius: 6px;" disabled="disabled" onchange="pkgFileSelected('Mac')"></select>
						<div style="margin-top: 10px; width: 225px; text-align: center;">
						<button type="button" class="formgo" id="mfadd" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileAdd('Mac')">Add File</button> <button type="button" class="formgo" id="mremoveall" disabled="disabled" onclick="pkgFileRemoveAll('Mac')">Remove All</button>
						</div>
						</div>

						<div>
						<br>
						Selected File Size: <span id="mfsel">—</span><br>
						<br>
						<button type="button" class="formgo" id="mremove" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileRemove('Mac')">Remove</button> <button type="button" class="formgo" id="mdownload" disabled="disabled" onclick="pkgFileDownload('Mac')">Download</button>
						<br>
						</div>
					</div>
				</div>
			</div>

			<div style="margin: 8px 0 0 0; width: 100%; display: none;" id="Windows" class="configtab">
				<div style="text-align: left; color: #444;">
					<input id="wpselect" name="weselect" type="checkbox" style="margin-left: 8px;" onclick="pkosToggle('Windows');"> <span style="cursor: normal; user-select: none;" onclick="labelToggle('Windows');">Enabled</span>
				</div>
                                <div id="wfeditor" style="background-color: #eee; margin-top: 7px; color: #444; width: 100%; opacity: 0.5; user-select: none;">
					<div style="width: 500px; margin: 0 auto; padding-top: 20px;">
					Command: <input type="text" id="wpkgcmd" name="wscript" style="width: 400px;" value="cmd.exe .\" disabled="disabled">
					</div>
					<div style="width: 500px; margin: 0 auto; padding-top: 20px; padding-bottom: 40px; overflow: hidden;">
						<div style="float: left; margin-right: 50px;">
						Files:<br>
						<select id="wfiles" size="8" style="width: 225px; height: 138px; box-sizing: border-box; border-radius: 6px;" disabled="disabled" onchange="pkgFileSelected('Windows')"></select>
						<div style="margin-top: 10px; width: 225px; text-align: center;">
						<button type="button" class="formgo" id="wfadd" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileAdd('Windows')">Add File</button> <button type="button" class="formgo" id="wremoveall" disabled="disabled" onclick="pkgFileRemoveAll('Windows')">Remove All</button>
						</div>
						</div>

						<div>
						<br>
						Selected File Size: <span id="wfsel">—</span><br>
						<br>
						<button type="button" class="formgo" id="wremove" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileRemove('Windows')">Remove</button> <button type="button" class="formgo" id="wdownload" disabled="disabled" onclick="pkgFileDownload('Windows')">Download</button>
						<br>
						</div>
					</div>
				</div>
			</div>
		</div>
	</div>
		</div>

<script>
// The selected package's current per-OS state (null on the create form);
// the init block at the bottom of this script loads it into the form.
var editData = <?php print $editdata === null ? 'null' : json_encode($editdata, JSON_HEX_TAG | JSON_HEX_AMP | JSON_HEX_APOS | JSON_HEX_QUOT); ?>;

// The per-set category catalog (set id -> [[CATEGORIES row id, name], ...]);
// the category select is repopulated from it when the content set changes.
var csetCats = <?php print json_encode($csetcats, JSON_HEX_TAG | JSON_HEX_AMP | JSON_HEX_APOS | JSON_HEX_QUOT); ?>;

// The package's prior revisions (null/empty on the create form and for a
// package with no history); each entry carries the per-OS command + file
// list so the Revisions select can load a snapshot without a round trip.
var revisionData = <?php print json_encode($revisions, JSON_HEX_TAG | JSON_HEX_AMP | JSON_HEX_APOS | JSON_HEX_QUOT); ?>;

const dtElement = document.getElementById('timeout');
const ctElement = document.getElementById('dtimeout');

dtElement.addEventListener('input', function(event) {
	document.getElementById('timeout').value = numbersOnly(document.getElementById('timeout').value);
	formCheck();
	});

ctElement.addEventListener('input', function(event) {
	document.getElementById('dtimeout').value = numbersOnly(document.getElementById('dtimeout').value);
	formCheck();
	});

function switchTab(evt, configSect) {
	var i, x, tablinks;
	x = document.getElementsByClassName("configtab");

	for (i = 0; i < x.length; i++) {
		x[i].style.display = "none";
		}

	tablinks = document.getElementsByClassName("tablink");
	for (i = 0; i < x.length; i++) {
		tablinks[i].className = tablinks[i].className.replace(" tabbarsel", "");
		}

	document.getElementById(configSect).style.display = "block";
	evt.currentTarget.className += " tabbarsel";
	}

function labelToggle(osel) {
	if (osel == 'Linux') { var cbSelect = 'lpselect'; }
	else if (osel == 'Mac') { var cbSelect = 'mpselect'; }
	else if (osel == 'Windows') { var cbSelect = 'wpselect'; }
	const checkBox = document.getElementById(cbSelect);

	if (checkBox.checked == true) { checkBox.checked = false; }
	else { checkBox.checked = true; }
	pkosToggle(osel);
	}

function pkosToggle(psel) {
	if (psel == "Linux") {
		const checkBox = document.getElementById('lpselect');
		if (checkBox.checked == true) { enableOS('Linux'); }
		else { disableOS('Linux'); }
		}
	else if (psel == "Mac") {
		const checkBox = document.getElementById('mpselect');
		if (checkBox.checked == true) { enableOS('Mac'); }
		else { disableOS('Mac'); }
		}
	else if (psel == "Windows") {
		const checkBox = document.getElementById('wpselect');
		if (checkBox.checked == true) { enableOS('Windows'); }
		else { disableOS('Windows'); }
		}
	}

function enableOS(osel) {
	if (osel == "Linux") {
		lfeditor.style.opacity = 1;
		document.getElementById('lfiles').disabled = false;
		document.getElementById('lpkgcmd').disabled = false;
		document.getElementById('lfadd').disabled = false;
		document.getElementById('lremove').disabled = true;
		document.getElementById('ldownload').disabled = true;
		document.getElementById('lremoveall').disabled = true;
		document.getElementById('len').innerHTML = '<span style=\"font-weight: bold; font-size: 16px; color: #0ec940;\">✓</span>';
		renderPackageFiles('Linux');
		}
	else if (osel == "Mac") {
		mfeditor.style.opacity = 1;
		document.getElementById('mfiles').disabled = false;
		document.getElementById('mpkgcmd').disabled = false;
		document.getElementById('mfadd').disabled = false;
		document.getElementById('mremove').disabled = true;
		document.getElementById('mdownload').disabled = true;
		document.getElementById('mremoveall').disabled = true;
		document.getElementById('men').innerHTML = '<span style=\"font-weight: bold; font-size: 16px; color: #0ec940;\">✓</span>';
		renderPackageFiles('Mac');
		}
	else if (osel == "Windows") {
		wfeditor.style.opacity = 1;
		document.getElementById('wfiles').disabled = false;
		document.getElementById('wpkgcmd').disabled = false;
		document.getElementById('wfadd').disabled = false;
		document.getElementById('wremove').disabled = true;
		document.getElementById('wdownload').disabled = true;
		document.getElementById('wremoveall').disabled = true;
		document.getElementById('wen').innerHTML = '<span style=\"font-weight: bold; font-size: 16px; color: #0ec940;\">✓</span>';
		renderPackageFiles('Windows');
		}
	}

function disableOS(osel) {
	if (osel == "Linux") {
		lfeditor.style.opacity = 0.5;
		document.getElementById('lfiles').disabled = true;
		document.getElementById('lpkgcmd').disabled = true;
		document.getElementById('lfadd').disabled = true;
		document.getElementById('lremove').disabled = true;
		document.getElementById('ldownload').disabled = true;
		document.getElementById('lremoveall').disabled = true;
		document.getElementById('len').innerHTML = '<span style=\"font-weight: bold; font-size: 13px; color: #cf1104;\">&#10060;</span>';
		document.getElementById('lsize').innerHTML = '';
		}
	else if (osel == "Mac") {
		mfeditor.style.opacity = 0.5;
		document.getElementById('mfiles').disabled = true;
		document.getElementById('mpkgcmd').disabled = true;
		document.getElementById('mfadd').disabled = true;
		document.getElementById('mremove').disabled = true;
		document.getElementById('mdownload').disabled = true;
		document.getElementById('mremoveall').disabled = true;
		document.getElementById('men').innerHTML = '<span style=\"font-weight: bold; font-size: 13px; color: #cf1104;\">&#10060;</span>';
		document.getElementById('msize').innerHTML = '';
		}
	else if (osel == "Windows") {
		wfeditor.style.opacity = 0.5;
		document.getElementById('wfiles').disabled = true;
		document.getElementById('wpkgcmd').disabled = true;
		document.getElementById('wfadd').disabled = true;
		document.getElementById('wremove').disabled = true;
		document.getElementById('wdownload').disabled = true;
		document.getElementById('wremoveall').disabled = true;
		document.getElementById('wen').innerHTML = '<span style=\"font-weight: bold; font-size: 13px; color: #cf1104;\">&#10060;</span>';
		document.getElementById('wsize').innerHTML = '';
		}
	}

function formatBytes(bytes, decimals = 2) {
	if (!+bytes) return '0 B'
	const k = 1024
	const dm = decimals < 0 ? 0 : decimals
	const sizes = ['B', 'KB', 'MB', 'GB', 'TB']
	const i = Math.floor(Math.log(bytes) / Math.log(k))

	return `${parseFloat((bytes / Math.pow(k, i)).toFixed(dm))} ${sizes[i]}`
	}

function numbersOnly(str) { return str.replace(/[^0-9]/g, ''); }

// --- package file upload + per-OS file lists --------------------------------
//
// Add File drives the shared picker; the chosen file is uploaded to the
// file repository (api/upload.php) in raw 4 MiB chunks - init, chunked
// POSTs, finish - and the finish response carries the catalog id (fileid)
// and SHA-256 the file was registered under, so it can be attached to this
// package immediately. The per-OS lists are JS state (pkgFiles); the
// repeated hidden inputs the form posts are rebuilt by formCheck().

var pkgFiles = { Linux: [], Mac: [], Windows: [] };
var pkgUploading = false;
var pkgFileTarget = null;

var osEls = {
	Linux:   { sel: 'lfiles', add: 'lfadd', remove: 'lremove', download: 'ldownload', removeall: 'lremoveall', selinfo: 'lfsel', size: 'lsize', hidden: 'lfiles[]' },
	Mac:     { sel: 'mfiles', add: 'mfadd', remove: 'mremove', download: 'mdownload', removeall: 'mremoveall', selinfo: 'mfsel', size: 'msize', hidden: 'mfiles[]' },
	Windows: { sel: 'wfiles', add: 'wfadd', remove: 'wremove', download: 'wdownload', removeall: 'wremoveall', selinfo: 'wfsel', size: 'wsize', hidden: 'wfiles[]' }
	};

function pkgFileAdd(osel) {
	if (pkgUploading) { return; }
	pkgFileTarget = osel;
	document.getElementById('pkgfileinput').click();
	}

document.getElementById('pkgfileinput').addEventListener('change', function () {
	var file = this.files[0];
	this.value = '';
	if (!file || !pkgFileTarget) { return; }
	uploadPackageFile(pkgFileTarget, file);
	});

// Upload one file to the repository and attach it to the OS's list. The
// chunk size (4 MiB) stays well under the console's 16 MB POST body cap
// (nginx client_max_body_size / php-fpm post_max_size, see setup).
async function uploadPackageFile(osel, file) {
	var els = osEls[osel];
	pkgUploading = true;
	document.getElementById(els.add).disabled = true;
	document.getElementById(els.selinfo).textContent = 'Uploading ' + file.name + ' ... 0%';
	try {
		var csrf = document.querySelector('meta[name="csrf-token"]').content;
		var jsonHeaders = { 'Content-Type': 'application/json', 'X-CSRF-Token': csrf };
		var init = await fetch('/api/upload.php?action=init', { method: 'POST', headers: jsonHeaders, body: JSON.stringify({ name: file.name, size: file.size }) });
		var ir = await init.json();
		if (!init.ok || !ir.ok) { throw new Error(ir.error || 'The upload could not be started.'); }
		var CHUNK = 4 * 1024 * 1024;
		var off = 0;
		while (off < file.size) {
			var slice = file.slice(off, off + CHUNK);
			var chunk = await fetch('/api/upload.php?action=chunk&id=' + ir.id, {
				method: 'POST',
				headers: { 'Content-Type': 'application/octet-stream', 'X-CSRF-Token': csrf },
				body: slice
				});
			var cr = await chunk.json();
			if (!chunk.ok || !cr.ok) { throw new Error(cr.error || 'The upload failed mid-transfer.'); }
			off += slice.size;
			document.getElementById(els.selinfo).textContent = 'Uploading ' + file.name + ' ... ' + Math.floor(off / file.size * 100) + '%';
			}
		var fin = await fetch('/api/upload.php?action=finish', { method: 'POST', headers: jsonHeaders, body: JSON.stringify({ id: ir.id }) });
		var fr = await fin.json();
		if (!fin.ok || !fr.ok || !fr.finished) { throw new Error(fr.error || 'The upload could not be completed.'); }
		addPackageFile(osel, { fileid: fr.fileid, name: file.name, size: fr.size, sha256: fr.sha256 });
		}
	catch (e) {
		document.getElementById(els.selinfo).textContent = '—';
		LuminumOverlay.show({
			title: 'Upload Failed',
			message: e.message,
			buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
			});
		}
	finally {
		pkgUploading = false;
		var osEnabled = document.getElementById(osel === 'Linux' ? 'lpselect' : (osel === 'Mac' ? 'mpselect' : 'wpselect')).checked;
		if (osEnabled) { document.getElementById(els.add).disabled = false; }
		}
	}

function addPackageFile(osel, entry) {
	var els = osEls[osel];
	var existing = null;
	pkgFiles[osel].forEach(function (f) { if (f.fileid === entry.fileid) { existing = f; } });
	if (existing) {
		// Identical content dedupes to the same catalog row: the file is
		// already attached to this OS.
		document.getElementById(els.selinfo).textContent = entry.name + ' is already in the list.';
		return;
		}
	pkgFiles[osel].push(entry);
	renderPackageFiles(osel);
	}

// Rebuild the OS's file select, its size total, and the selected-file
// readout from pkgFiles state.
function renderPackageFiles(osel) {
	var els = osEls[osel];
	var sel = document.getElementById(els.sel);
	var prev = sel.value;
	sel.innerHTML = '';
	var total = 0;
	pkgFiles[osel].forEach(function (f) {
		total += f.size;
		var opt = document.createElement('option');
		opt.value = String(f.fileid);
		opt.textContent = f.name;
		sel.appendChild(opt);
		});
	document.getElementById(els.size).innerHTML = formatBytes(total, 1);
	document.getElementById(els.removeall).disabled = pkgFiles[osel].length === 0;
	// Restore the previous selection when it still exists.
	if (prev !== '' && sel.querySelector('option[value="' + prev + '"]')) { sel.value = prev; }
	pkgFileSelected(osel);
	formCheck();
	}

function pkgFileSelected(osel) {
	var els = osEls[osel];
	var sel = document.getElementById(els.sel);
	var entry = null;
	pkgFiles[osel].forEach(function (f) { if (String(f.fileid) === sel.value) { entry = f; } });
	if (entry) {
		document.getElementById(els.selinfo).textContent = formatBytes(entry.size, 1);
		}
	else {
		document.getElementById(els.selinfo).textContent = '—';
		}
	// Remove and Download act on the selected entry, so they stay
	// disabled until the select actually carries a selection (an
	// empty list or a cleared selection).
	document.getElementById(els.remove).disabled = (sel.value === '');
	document.getElementById(els.download).disabled = (sel.value === '');
	}

function pkgFileRemove(osel) {
	var els = osEls[osel];
	var sel = document.getElementById(els.sel);
	var idx = -1;
	pkgFiles[osel].forEach(function (f, i) { if (String(f.fileid) === sel.value) { idx = i; } });
	if (idx >= 0) {
		pkgFiles[osel].splice(idx, 1);
		renderPackageFiles(osel);
		}
	}

function pkgFileRemoveAll(osel) {
	pkgFiles[osel] = [];
	renderPackageFiles(osel);
	}

// Download: the browser fetches the selected file's blob from the
// repository download endpoint (api/file.php) as an attachment under the
// file's catalog name; the Content-Disposition header makes the browser
// save it without navigating the page away.
function pkgFileDownload(osel) {
	var els = osEls[osel];
	var sel = document.getElementById(els.sel);
	if (sel.value === '') { return; }
	window.location.href = '/api/file.php?id=' + sel.value;
	}

// Copy the per-OS file lists into the repeated hidden inputs the form
// posts (the selects are not form fields).
function syncFileInputs() {
	var form = document.getElementById('npform');
	Object.keys(osEls).forEach(function (osel) {
		var els = osEls[osel];
		form.querySelectorAll('input[name="' + els.hidden + '"]').forEach(function (inp) { inp.remove(); });
		pkgFiles[osel].forEach(function (f) {
			var inp = document.createElement('input');
			inp.type = 'hidden';
			inp.name = els.hidden;
			inp.value = String(f.fileid);
			form.appendChild(inp);
			});
		});
	}

// Enable the Save button only when the form is complete and valid
// (mirrors the server-side validation in admin/packagemap.php): name and
// description set, both timeouts numeric, a content set chosen, at least
// one OS enabled, and at least one file attached to every enabled OS.
function formCheck() {
	const saveBtn = document.getElementById('save');
	const name = document.querySelector('#npform input[name="pkgname"]').value.trim();
	const desc = document.querySelector('#npform input[name="pkgdesc"]').value.trim();
	const tval = document.getElementById('timeout').value;
	const dval = document.getElementById('dtimeout').value;
	const cset = document.getElementById('contentset').value;
	const lEn = document.getElementById('lpselect').checked;
	const mEn = document.getElementById('mpselect').checked;
	const wEn = document.getElementById('wpselect').checked;

	syncFileInputs();

	let ok = true;
	if (name === '' || name.length > 128 || !/^[A-Za-z0-9][A-Za-z0-9 _.\-]*$/.test(name)) { ok = false; }
	if (desc === '' || desc.length > 128) { ok = false; }
	if (!/^[1-9][0-9]{0,2}$/.test(tval)) { ok = false; }
	if (!/^[1-9][0-9]{0,2}$/.test(dval)) { ok = false; }
	if (cset === '') { ok = false; }
	if (!lEn && !mEn && !wEn) { ok = false; }
	if (lEn && pkgFiles.Linux.length === 0) { ok = false; }
	if (mEn && pkgFiles.Mac.length === 0) { ok = false; }
	if (wEn && pkgFiles.Windows.length === 0) { ok = false; }

	if (ok) { saveBtn.disabled = false; }
	else { saveBtn.disabled = true; }
	}

// The form is "dirty" once the user changes anything after page load; the
// Cancel button warns about unsaved changes while it is. formReady is set
// after the init block has loaded the stored values (edit form), so the
// programmatic loads on page load do not count as user changes.
var formDirty = false;
var formReady = false;
function markDirty() { if (formReady) { formDirty = true; } }

// Load a per-OS state (the package's current values, or a prior revision)
// into the form: for every operating system, the enable checkbox, the
// command line, and the attached file list. The non-code fields (name,
// description, timeouts, content set, category) are left as the user has
// them.
function loadRevisionState(state) {
	['Linux', 'Mac', 'Windows'].forEach(function (os) {
		var key = (os === 'Linux') ? 'l' : ((os === 'Mac') ? 'm' : 'w');
		var files = state[key + 'files'] || [];
		pkgFiles[os] = files.map(function (f) { return { fileid: f.fileid, name: f.name, size: f.size }; });
		var cb = document.getElementById(key + 'pselect');
		if (state[key + 'en']) {
			cb.checked = true;
			enableOS(os);
			document.getElementById(key + 'pkgcmd').value = state[key + 'cmd'] || '';
		} else {
			cb.checked = false;
			disableOS(os);
		}
	});
	markDirty();
	formCheck();
}

// Revisions select (edit mode): loading a state replaces the per-OS
// command + file state with it, for every operating system. The "Current"
// option reloads the most recent saved state (editData); every other
// option is a prior revision number.
var revSelect = document.getElementById('revisions');
if (revSelect) {
	revSelect.addEventListener('change', function () {
		if (revSelect.value === 'Current') {
			if (editData) { loadRevisionState(editData); }
			return;
		}
		var r = null;
		(revisionData || []).forEach(function (entry) { if (entry.rev === parseInt(revSelect.value, 10)) { r = entry; } });
		if (r) { loadRevisionState(r); }
	});
}

document.getElementById('cancel').addEventListener('click', function (e) {
	if (!formDirty) { return; } // let the anchor navigate
	e.preventDefault();
	LuminumOverlay.show({
		title: 'Unsaved Changes',
		message: 'You have made changes to this package that have not been saved. Are you sure you want to cancel?',
		buttons: [
			{ label: 'Go Back', onclick: function () { LuminumOverlay.hide(); } },
			{ label: 'Confirm', onclick: function () {
				LuminumOverlay.hide();
				// Best-effort immediate cleanup of the files this form
				// registered but will not save (the server only deletes
				// rows nothing references). Exits that never get here
				// (back button, closed tab) are covered by the broker's
				// periodic orphan sweep.
				var ids = [];
				Object.keys(pkgFiles).forEach(function (os) {
					pkgFiles[os].forEach(function (f) {
						if (ids.indexOf(f.fileid) === -1) { ids.push(f.fileid); }
					});
				});
				if (ids.length > 0) {
					fetch('/api/upload.php?action=discard', {
						method: 'POST',
						headers: { 'Content-Type': 'application/json', 'X-CSRF-Token': document.querySelector('meta[name="csrf-token"]').content },
						body: JSON.stringify({ ids: ids })
					}).catch(function () { });
				}
				window.location.href = '/index.php?view=packages';
			} }
		]
	});
	});

// Save: confirm before submitting (the button is only enabled while the
// form is complete and valid).
document.getElementById('save').addEventListener('click', function (e) {
	e.preventDefault();
	LuminumOverlay.show({
		title: 'Save Package',
		message: 'Save this package?',
		buttons: [
			{ label: 'Cancel', onclick: function () { LuminumOverlay.hide(); } },
			{ label: 'Save', onclick: function () { LuminumOverlay.hide(); document.getElementById('npform').requestSubmit(); } }
		]
	});
	});

// Repopulate the category select from the selected content set's
// categories (the embedded catalog); "(None)" always leads. $force, when
// given, is the option to select - a content set change resets to "none"
// because the prior category belongs to the other set; otherwise the
// current selection is kept when it still exists (the edit form's stored
// category).
function renderCsetCats(csid, $force) {
	var sel = document.getElementById('category');
	var keep = ($force !== undefined) ? $force : sel.value;
	sel.innerHTML = '<option value="none">(None)</option>';
	(csetCats[csid] || []).forEach(function (c) {
		var opt = document.createElement('option');
		opt.value = String(c[0]);
		opt.textContent = c[1];
		sel.appendChild(opt);
		});
	if (keep !== 'none' && sel.querySelector('option[value="' + keep + '"]')) { sel.value = keep; }
	}

document.getElementById('contentset').addEventListener('change', function () {
	renderCsetCats(this.value, 'none');
	});

document.querySelector('#npform input[name="pkgname"]').addEventListener('input', formCheck);
document.querySelector('#npform input[name="pkgdesc"]').addEventListener('input', formCheck);
['tint', 'ctint', 'contentset', 'category'].forEach(id => document.getElementById(id).addEventListener('change', formCheck));
['lpselect', 'mpselect', 'wpselect'].forEach(id => document.getElementById(id).addEventListener('change', formCheck));
['lpkgcmd', 'mpkgcmd', 'wpkgcmd'].forEach(id => document.getElementById(id).addEventListener('input', formCheck));
document.getElementById('npform').addEventListener('submit', formCheck);
// Dirty tracking: capture-phase listeners on the form cover every field's
// input/change events.
document.getElementById('npform').addEventListener('input', markDirty, true);
document.getElementById('npform').addEventListener('change', markDirty, true);
if (editData) {
	// Edit mode: load the package's current per-OS state (the enable
	// checkboxes, command lines, and file lists) into the form; platforms
	// the package does not define stay disabled.
	loadRevisionState(editData);
}
// Populate the category select from the pre-selected content set's
// categories (the edit form's stored category, when one is selected in
// the markup, is kept).
renderCsetCats(document.getElementById('contentset').value);
formCheck();
// The stored values are loaded; from here on, any change is a user change.
formReady = true;

</script>

	<?php else: ?>

		<h1 style="color: red">Access Denied</h1>

	<?php endif; ?>

<?php endif; ?>
<?php endif; ?>
