<?php
require_once __DIR__ . '/csetmap.php';

//
// Content set create/edit form POST handler. The form (view=csets&action=new
// or action=edit) posts directly to /admin/csets.php, so this branch
// bootstraps the session and DB on its own (the index.php include path is
// GET only) and validates the payload (admin/csetmap.php). Create inserts
// the set into CONTENT.SETS with its CATEGORIES rows; edit (a hidden
// csetid) updates the row and replaces the categories - the kept
// categories post their row ids so the PACKAGES/SENSORS rows that
// reference them are untouched. Both redirect back to the list (PRG).
// Validation failures redirect to the form with ?err=<code>, which shows
// the error in the overlay popup (LuminumOverlay in layout/session.js).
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
		header('Location: /index.php?view=csets');
		exit;
	}
	// Edit mode: the form posts a hidden csetid when it was opened from
	// the list's Edit Selected button. The same validator applies, and
	// failure redirects go back to the edit form for that set.
	$editid = (isset($_POST['csetid']) && is_string($_POST['csetid']) && preg_match('/^[1-9][0-9]*$/', $_POST['csetid'])) ? (int)$_POST['csetid'] : null;
	$back = $editid !== null ? 'edit&id=' . $editid : 'new';
	// CSRF gate: the form posts the session's token in a hidden field; a
	// POST without it is a forged cross-site submission.
	if (!luminum_csrf_valid()) {
		header('Location: /index.php?view=csets&action=' . $back . '&err=csrf');
		exit;
	}
	$v = luminum_validate_cset_create($_POST);
	if (!$v['ok']) {
		header('Location: /index.php?view=csets&action=' . $back . '&err=' . $v['err']);
		exit;
	}
	$c = $v['cset'];
	mysqli_select_db($db, "CONTENT") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");
	$eg = function ($x) use ($db) { return mysqli_real_escape_string($db, $x); };
	if ($editid !== null) {
		// The set must exist (a stale edit form for a deleted set bounces
		// to the list), not be required (REQUIRED sets - the installer's
		// "Luminum Default" set is seeded REQUIRED = 1 - cannot be
		// modified), and not be locked (LOCKED sets cannot be modified).
		$xq = mysqli_query($db, "select ID,REQUIRED,LOCKED from SETS where ID = $editid");
		$xrow = ($xq && mysqli_num_rows($xq) > 0) ? $xq->fetch_assoc() : null;
		if ($xrow === null) {
			header('Location: /index.php?view=csets');
			exit;
		}
		if ((int)$xrow['REQUIRED'] === 1) {
			header('Location: /index.php?view=csets&action=' . $back . '&err=required');
			exit;
		}
		if ((int)$xrow['LOCKED'] === 1) {
			header('Location: /index.php?view=csets&action=' . $back . '&err=locked');
			exit;
		}
		// The kept categories must belong to this set (a forged id would
		// otherwise pin another set's row against deletion).
		if (count($c['CATIDS']) > 0) {
			$ids = implode(',', $c['CATIDS']);
			$kq = mysqli_query($db, "select ID from CATEGORIES where CSID = $editid and ID in ($ids)");
			if (!$kq || mysqli_num_rows($kq) !== count($c['CATIDS'])) {
				header('Location: /index.php?view=csets&action=' . $back . '&err=cat');
				exit;
			}
		}
	}
	// The restricted group (when given) must exist.
	if ($c['GROUPID'] !== null) {
		$gq = mysqli_query($db, "select ID from AUTH.GROUPS where ID = " . (int)$c['GROUPID']);
		if (!$gq || mysqli_num_rows($gq) === 0) {
			header('Location: /index.php?view=csets&action=' . $back . '&err=groupmissing');
			exit;
		}
	}
	// A duplicate name is rejected (an edit is not a duplicate of its own
	// current name).
	$nq = mysqli_query($db, "select ID from SETS where NAME = '" . $eg($c['NAME']) . "'" . ($editid !== null ? " and ID != $editid" : ""));
	if ($nq && mysqli_num_rows($nq) > 0) {
		header('Location: /index.php?view=csets&action=' . $back . '&err=dupname');
		exit;
	}
	if ($editid !== null) {
		$upd = "update SETS set NAME = '" . $eg($c['NAME']) . "',DESCRIPTION = '" . $eg($c['DESCRIPTION']) . "',MINROLE = " . (int)$c['MINROLE'] . ",GROUPID = "
			. ($c['GROUPID'] === null ? 'null' : (int)$c['GROUPID']) . ",MODIFIED = now(),EDITOR = " . (int)$urow['ID'] . " where ID = $editid";
		if (!mysqli_query($db, $upd)) {
			header('Location: /index.php?view=csets&action=' . $back . '&err=save');
			exit;
		}
		// Replace the categories: drop the rows not kept (their ids were
		// not posted), insert the new ones. Kept rows keep their ids, so
		// the PACKAGES/SENSORS CATEGORY references stay valid.
		if (count($c['CATIDS']) > 0) {
			$keep = "delete from CATEGORIES where CSID = $editid and ID not in (" . implode(',', $c['CATIDS']) . ")";
		} else {
			$keep = "delete from CATEGORIES where CSID = $editid";
		}
		if (!mysqli_query($db, $keep)) {
			header('Location: /index.php?view=csets&action=' . $back . '&err=save');
			exit;
		}
		foreach ($c['CATS'] as $cname) {
			$ins = "insert into CATEGORIES (CSID,NAME) values ($editid,'" . $eg($cname) . "')";
			if (!mysqli_query($db, $ins)) {
				header('Location: /index.php?view=csets&action=' . $back . '&err=save');
				exit;
			}
		}
		header('Location: /index.php?view=csets');
		exit;
	}
	$ins = "insert into SETS (NAME,DESCRIPTION,REQUIRED,LOCKED,MINROLE,GROUPID,OWNER,CREATED) values ("
		. "'" . $eg($c['NAME']) . "','" . $eg($c['DESCRIPTION']) . "',0,0,"
		. (int)$c['MINROLE'] . "," . ($c['GROUPID'] === null ? 'null' : (int)$c['GROUPID']) . ","
		. (int)$urow['ID'] . ",now())";
	if (!mysqli_query($db, $ins)) {
		header('Location: /index.php?view=csets&action=new&err=save');
		exit;
	}
	$csid = (int)mysqli_insert_id($db);
	foreach ($c['CATS'] as $cname) {
		$insc = "insert into CATEGORIES (CSID,NAME) values ($csid,'" . $eg($cname) . "')";
		if (!mysqli_query($db, $insc)) {
			header('Location: /index.php?view=csets&action=new&err=save');
			exit;
		}
	}
	header('Location: /index.php?view=csets');
	exit;
}

mysqli_select_db($db, "CONTENT") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");

$starttime = microtime(true);
$csquery = mysqli_query($db, "select cs.ID,cs.NAME,cs.DESCRIPTION,(select USERNAME from AUTH.USERS where ID = cs.OWNER) as OWNER,cs.CREATED,cs.MODIFIED,(select USERNAME from AUTH.USERS where ID = cs.EDITOR) as EDITOR,count(distinct p.ID) as PACKAGES, count(distinct s.ID) as SENSORS from SETS cs left join PACKAGES p on p.CSET = cs.ID left join SENSORS s on s.CSET = cs.ID group by cs.ID");
$endtime = microtime(true);
$duration = number_format((float)$endtime - $starttime, 2, '.', '');
$cscount = mysqli_num_rows($csquery);
?>

<div class="content">

<?php if ($_GET["view"] == "csets"): ?>
	<?php if (!isset($_GET["action"])): ?>

	<h1>Content Sets</h1>

	<div class="module-content">
                <?php
                print "<div class=\"pageactions\">\n";
                if (isset($acctrole) && $acctrole <= 2) {
                        print "<a href=\"/index.php?view=csets&action=new\"><button class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\">Create New</button></a>\n";
                        print "<button id=\"modify\" class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Edit Selected</button>\n";
                        print "<button id=\"delete\" class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Delete Selected</button>\n";
                        }
                print "<button id=\"getinfo\" class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Get Info</button>\n";
                print "</div>\n";
                ?>
		<table style="margin-top: 10px;">
		<tr class="luminum-bar"><td colspan="10"><div style="position: absolute; padding-top: 7px; padding-left: 5px;"><span id="viscount"><?php print $cscount; ?></span> of <span id="totcount"><?php print $cscount; ?></span> items <span id="selcount"></span></div>
		<div style="float: right; text-align: right; padding-right: 5px;">Filter: <input type="text" id="csetsfilter" style="font-size: 15px; padding: 3px; margin-top: 0;" <?php if ($cscount == 0) { print "disabled=\"disabled\""; } ?> maxlength="64"></div></td></tr>
		<tr class="luminum-head"><td style="width: 15px;">
		<?php
			if ($cscount == 0) { print "<input type=\"checkbox\" disabled=\"disabled\">"; }
			else { print "<input id=\"selectall\" type=\"checkbox\" onclick=\"allToggle()\">"; }
		?>
		</td><td style="width: 200px;">Name</td><td style="width: 450px;">Description</td><td style="width: 50px;">Packages</td><td style="width: 75px;">Sensors</td><td>Owner</td><td style="width: 175px;">Create Date</td><td style="width: 175px;">Last Modification</td><td style="width: 100px;">Modified By</tr>
		<?php

		if ($cscount == 0) {
			print "<tr><td colspan=\"10\" style=\"text-align: center; background-color: #494a69; font-weight: normal; font-style: italic;\">No Results</td></tr>\n";
			}
		else {
			while($row = mysqli_fetch_assoc($csquery)) { // (!isset($row["LASTSEEN"]) ? "Never" : $row["LASTSEEN"])
				print "<tr class=\"luminum-row\"><td id=\"" . $row["ID"] . "A\" style=\"width: 15px; background-color: #494a69;\"><input id=\"ID" . $row["ID"] . "\" class=\"contentset\" type=\"checkbox\" onclick=\"rowHighlight(" . $row["ID"] . "); allCheck();\"></td><td id=\"" . $row["ID"] . "B\" style=\"width: 50px; background-color: #494a69; font-weight: normal;\">" . $row["NAME"] . "</td><td id=\"" . $row["ID"] . "C\" style=\"width: 75px; background-color: #494a69; font-weight: normal;\">" . $row["DESCRIPTION"] . "</td><td id=\"" . $row["ID"] . "D\" style=\"background-color: #494a69; font-weight: normal;\">" . $row["PACKAGES"] . "</td><td id=\"" . $row["ID"] . "E\" style=\"background-color: #494a69; font-weight: normal;\">" . $row["SENSORS"] . "</td><td id=\"" . $row["ID"] . "F\" style=\"width: 120px; background-color: #494a69; font-weight: normal;\">" . $row["OWNER"] . "</td><td id=\"" . $row["ID"] . "G\" style=\"width: 90px; background-color: #494a69; font-weight: normal;\">" . $row["CREATED"] . "</td><td id=\"" . $row["ID"] . "H\" style=\"width: 90px; background-color: #494a69; font-weight: normal;\">" . (!isset($row["MODIFIED"]) ? "Never" : $row["MODIFIED"]) . "</td>" . "<td id=\"" . $row["ID"] . "I\" style=\"width: 90px; background-color: #494a69; font-weight: normal;\">" . $row["EDITOR"] . "</td></tr>\n";
				}
			}
		?>
		<tr class="luminum-bar" style="height: 35px;"><td colspan="10"><div style="position: absolute; padding-top: 5px;"></div><div style="float: right; text-align: right; padding-bottom: 2px; padding-right: 5px; font-weight: normal;"><i>Query Completed in <?php print $duration; ?> Seconds</i></div></td></tr>
		</table>
	</div>

<script src="layout/table.js"></script>
<script>
LuminumTable.attachTextFilter('csetsfilter', function (visible) {
	document.getElementById('viscount').textContent = visible;
	});

// Column sort: a header click sorts the table by that column (ascending
// first, descending on the second click, cleared on the third); the arrow
// marker in the header shows the active column and direction.
var csetsSortTable = document.getElementById('csetsfilter');
if (csetsSortTable) { LuminumTable.attachHeaderSort(csetsSortTable.closest('table')); }

// Edit Selected: opens the create form pre-filled with the selected set's
// stored values (rowHighlight() only enables the button for a single
// selection).
var csModifyBtn = document.getElementById('modify');
if (csModifyBtn) {
	csModifyBtn.addEventListener('click', function () {
		var sel = null;
		document.querySelectorAll('input[class="contentset"]').forEach(function (cb) { if (cb.checked) { sel = cb.id.slice(2); } });
		if (sel !== null) { window.location.href = '/index.php?view=csets&action=edit&id=' + sel; }
	});
}

// Delete Selected: confirm via the message overlay, then POST the checked
// ids to the delete endpoint. The endpoint moves each deleted set's
// packages/sensors to the default content sets and refuses required,
// locked, and default sets, reporting them back; the rest are deleted.
var csDeleteBtn = document.getElementById('delete');
if (csDeleteBtn) {
	csDeleteBtn.addEventListener('click', function () {
		var ids = [];
		document.querySelectorAll('input[class="contentset"]').forEach(function (cb) { if (cb.checked) { ids.push(cb.id.slice(2)); } });
		if (ids.length === 0) { return; }
		var plural = ids.length > 1 ? 's' : '';
		LuminumOverlay.show({
			title: 'Delete Content Set' + plural,
			message: 'Delete ' + ids.length + ' content set' + plural + '? Packages and sensors in the deleted set' + plural + ' will be moved to the default content set' + plural + '.',
			buttons: [
				{ label: 'Cancel', onclick: function () { LuminumOverlay.hide(); } },
				{ label: 'Delete', onclick: function () {
					LuminumOverlay.hide();
					fetch('/api/csets.php?action=delete', {
						method: 'POST',
						headers: { 'Content-Type': 'application/json', 'X-CSRF-Token': document.querySelector('meta[name="csrf-token"]').content },
						body: JSON.stringify({ ids: ids })
					})
					.then(function (r) { return r.json().then(function (d) { return { ok: r.ok, d: d }; }); })
					.then(function (res) {
						if (!res.ok) {
							LuminumOverlay.show({
								title: 'Delete Failed',
								message: res.d.error || 'The content sets could not be deleted.',
								buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
							});
							return;
						}
						var blocked = res.d.blocked || [];
						if (blocked.length > 0) {
							var names = blocked.map(function (b) { return b.name + ' (' + b.reason + ')'; }).join('; ');
							LuminumOverlay.show({
								title: 'Some Content Sets Were Not Deleted',
								message: 'The following content sets could not be deleted: ' + names + '. The rest were deleted.',
								buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); window.location.href = '/index.php?view=csets'; } }]
							});
							return;
						}
						window.location.href = '/index.php?view=csets';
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

function rowHighlight(idnum) {
	var checkBox = document.getElementById("ID" + idnum);
	const checkboxes = document.querySelectorAll('input[class="contentset"]');
	var checkTrigger = 0;

	checkboxes.forEach(checkbox => {
		if (checkbox.checked == true) { checkTrigger++; }
		});

	if (checkBox.checked == true) {
		var bgcolor = "#686993";
		buttontoggle = false;
		}
	else {
		var bgcolor = "#494a69";
		buttontoggle = true;
		}

	document.getElementById("modify").disabled = buttontoggle;
	document.getElementById("delete").disabled = buttontoggle;
	document.getElementById("getinfo").disabled = buttontoggle;

	if (document.getElementById("ID1").checked == true) {
		if (checkTrigger > 1) {
			document.getElementById("modify").disabled = "disabled";
			document.getElementById("delete").disabled = "disabled";
			document.getElementById("getinfo").disabled = "disabled";
			}
		else if (checkTrigger == 1) {
			document.getElementById("modify").disabled = "disabled";
			document.getElementById("delete").disabled = "disabled";
			document.getElementById("getinfo").disabled = false;
			}
		}
	else {
		if (checkTrigger > 1) {
			document.getElementById("modify").disabled = "disabled";
			document.getElementById("delete").disabled = false;
			document.getElementById("getinfo").disabled = "disabled";
			}
		else if (checkTrigger == 1) {
			document.getElementById("modify").disabled = false;
			document.getElementById("delete").disabled = false;
			document.getElementById("getinfo").disabled = false;
			}
	else { document.getElementById("selectall").checked = false; }
		}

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

function allToggle() {
	const allCheckbox = document.getElementById("selectall");
	const checkboxes = document.querySelectorAll('input[class="contentset"]');

	checkboxes.forEach(checkbox => {
		checkbox.checked = allCheckbox.checked;
		var rowId = removeLetters(checkbox.id);
		rowHighlight(rowId);
		});
	allCheck();
	}

function allCheck() {
	const checkboxes = document.querySelectorAll('input[class="contentset"]');
	var checkTrigger = 0;

	checkboxes.forEach(checkbox => {
		if (checkbox.checked == true) { checkTrigger++; }
		});

	document.getElementById("selcount").textContent = checkTrigger > 0 ? '(' + checkTrigger + ' Selected)' : '';

	if (checkTrigger == checkboxes.length) {
		document.getElementById("selectall").checked = "checked";
		}
	else { document.getElementById("selectall").checked = false; }
	}

function removeLetters(str) {
	return str.replace(/[a-zA-Z]/g, '');
	}
</script>

<?php elseif ($_GET["action"] == "new" || $_GET["action"] == "edit"): ?>

	<?php
	// Edit mode (the list's Edit Selected button) loads the selected set's
	// stored values and its categories so the form renders exactly like
	// the create form with the fields pre-filled. A missing/unknown id
	// renders an error in place - the console header is already printed
	// by index.php, so a header() redirect is no longer possible here.
	$cs = null;
	if ($_GET["action"] == "edit") {
		$cid = (isset($_GET["id"]) && preg_match('/^[1-9][0-9]*$/', $_GET["id"])) ? (int)$_GET["id"] : 0;
		if ($cid !== 0) {
			$cq = mysqli_query($db, "select ID,NAME,DESCRIPTION,REQUIRED,MINROLE,GROUPID,LOCKED from SETS where ID = $cid");
			$cs = ($cq && mysqli_num_rows($cq) > 0) ? $cq->fetch_assoc() : null;
		}
	}
	// The set's current categories (the edit form's pre-filled select
	// options); the create form has none.
	$csCats = [];
	if ($cs !== null) {
		$catq = mysqli_query($db, "select ID,NAME from CATEGORIES where CSID = " . (int)$cs['ID'] . " order by NAME");
		while ($catrow = mysqli_fetch_assoc($catq)) {
			$csCats[] = ['id' => (int)$catrow['ID'], 'name' => $catrow['NAME']];
		}
	}
	// The user groups for the group-restriction select (AUTH.GROUPS).
	$grouprows = [];
	$gq = mysqli_query($db, "select ID,NAME from AUTH.GROUPS order by NAME");
	while ($grow = mysqli_fetch_assoc($gq)) {
		$grouprows[] = $grow;
	}
	// The stored group's row, for the pre-selected option (null when the
	// set has no group restriction or the group no longer exists - the
	// checkbox stays unchecked then, since the restriction cannot be
	// satisfied without a group).
	$storedgroup = null;
	if ($cs !== null && $cs['GROUPID'] !== null) {
		$sgq = mysqli_query($db, "select ID,NAME from AUTH.GROUPS where ID = " . (int)$cs['GROUPID']);
		$storedgroup = ($sgq && mysqli_num_rows($sgq) > 0) ? $sgq->fetch_assoc() : null;
	}
	?>
	<?php if ($_GET["action"] == "edit" && $cs === null): ?>
	<h1 style="color: red">Content Set Not Found</h1>

	<?php elseif ($_GET["action"] == "edit" && (int)$cs['REQUIRED'] === 1): ?>
	<h1 style="color: red">Content Set Required</h1>
	<p>This content set is required by the system and cannot be modified.</p>

	<?php elseif ($_GET["action"] == "edit" && (int)$cs['LOCKED'] === 1): ?>
	<h1 style="color: red">Content Set Locked</h1>
	<p>This content set is locked and cannot be modified.</p>

	<?php elseif (isset($acctrole) && $acctrole <= 2): ?>
	<h1><?php print $cs !== null ? 'Edit Content Set' : 'Create New Content Set'; ?></h1>

	<?php if (isset($_GET["err"])): ?>
	<script>
	// layout/session.js (LuminumOverlay) is loaded in the footer, so the
	// error popup is shown once the page has finished loading.
	window.addEventListener('DOMContentLoaded', function () {
		LuminumOverlay.show({
			title: 'Save Error',
			message: <?php print json_encode(luminum_cset_error_message($_GET["err"]), JSON_HEX_TAG | JSON_HEX_AMP | JSON_HEX_APOS | JSON_HEX_QUOT); ?>,
			buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
		});
	});
	</script>
	<?php endif; ?>

	<form id="ncsform" action="/admin/csets.php" method="POST">
	<?php luminum_csrf_field(); ?>
	<!-- Set on the edit form (the list's Edit Selected button); empty on
	     the create form. The POST handler uses it to switch to the
	     update path. -->
	<input type="hidden" name="csetid" value="<?php print $cs !== null ? (int)$cs['ID'] : ''; ?>">
	<div class="pagecol">
	<div class="pageactions">
		<a href="/index.php?view=csets" id="cancel"><button type="button" class="formgo" style="margin-right: 0px;">Cancel</button></a>
		<button id="save" class="formgo" disabled="disabled" style="margin-right: 0;">Save Content Set</button>
	</div>

	<div class="module-content" style="overflow: auto; min-width: 1000px;">
			<div style="float: left; margin-bottom: 10px;">
				<table style="margin-top: 10px; margin-bottom: 20px; border: 0;">
				<tr><td style="background-color: transparent; border: 0; color: #444;">Name: <span style="color: red;">*</span></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="csname" style="width: 400px;" maxlength="128" value="<?php print $cs !== null ? htmlspecialchars($cs['NAME'], ENT_QUOTES) : ''; ?>"></td><td style="background-color: transparent; border: 0; color: #444;"></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Description: <span style="color: red;">*</span></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="csdesc" style="width: 400px;" maxlength="128" value="<?php print $cs !== null ? htmlspecialchars($cs['DESCRIPTION'], ENT_QUOTES) : ''; ?>"></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;"><input id="roleres" type="checkbox" onclick="rrestrictToggle();" <?php print ($cs !== null && (int)$cs['MINROLE'] > 1) ? 'checked="checked"' : ''; ?>><span onclick="rrltoggle();" style="cursor: normal; user-select: none;"> Restrict Access by Account Role</span> <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"> <span class="tooltiptext">Prevents the content set and its assigned content from being accessed by users with an access level lower than the specified value</span></div></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444; font-weight: normal; padding-left: 30px;"><span id="rolereslabel" style="color: <?php print ($cs !== null && (int)$cs['MINROLE'] > 1) ? '#444' : '#777'; ?>;">Restricted to: </span><select id="minlevel" style="margin-left: 2px; margin-right: 5px; margin-top: 2px; width: 170px; height: 28px;" onchange="restrictLabel();" <?php print ($cs === null || (int)$cs['MINROLE'] <= 1) ? 'disabled="disabled"' : ''; ?>><option value="1"<?php print ($cs === null || (int)$cs['MINROLE'] === 1) ? ' selected="selected"' : ''; ?>>Administrators</option><option value="2"<?php print ($cs !== null && (int)$cs['MINROLE'] === 2) ? ' selected="selected"' : ''; ?>>Power Users</option><option value="3"<?php print ($cs !== null && (int)$cs['MINROLE'] === 3) ? ' selected="selected"' : ''; ?>>Standard Users</option></select> <span id="reslevellabel" style="color: #444; font-weight: normal; visibility: <?php print ($cs !== null && (int)$cs['MINROLE'] > 1) ? 'visible' : 'hidden'; ?>;">and above</span></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;"><input id="groupres" type="checkbox" onclick="grestrictToggle();" <?php print ($cs !== null && $cs['GROUPID'] !== null && $storedgroup !== null) ? 'checked="checked"' : ''; ?>><span id="rglabel" onclick="rgltoggle();" style="cursor: normal; user-select: none;"> Restrict Access by User Group</span> <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"><span class="tooltiptext">Prevents the content set and its assigned content from being accessed by users assigned to a user group other than the specified group</span></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444; font-weight: normal; padding-left: 30px;"><span id="groupreslabel" style="color: <?php print ($cs !== null && $cs['GROUPID'] !== null && $storedgroup !== null) ? '#444' : '#777'; ?>;">Restricted to: </span><select id="groupsel" style="margin-left: 2px; margin-right: 5px; margin-top: 2px; width: 170px; height: 28px;" onchange="restrictLabel();" <?php print ($cs === null || $cs['GROUPID'] === null || $storedgroup === null) ? 'disabled="disabled"' : ''; ?>
				<?php
				foreach ($grouprows as $grow) {
					print "<option value=\"" . $grow["ID"] . "\"" . ($cs !== null && $cs['GROUPID'] !== null && (int)$grow["ID"] === (int)$cs['GROUPID'] ? ' selected="selected"' : '') . ">" . htmlspecialchars($grow['NAME'], ENT_QUOTES) . "</option>\n";
					}
				?>
				</select></td></tr>
				</table>
			</div>

			<div style="float: left; margin-top: 15px; margin-bottom: 10px; margin-left: 10px; font-weight: bold; color: #444;">
				<div style="margin-left: 60px;">
					Content Categories <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"> <span class="tooltiptext">Allows for the creation of categories specific to this content set, allowing linked content to be assigned to a category</span></div>
					<br>
					<div style="font-weight: normal; color: #444; margin-top: 10px;">
						New Category: <input id="newcat" type="text" style="width: 350px;" maxlength="128"> <button type="button" id="addcat" class="formgo" style="height: 33px; vertical-align: middle; padding-left: 10px; padding-right: 10px; padding-bottom: 0; padding-top: 0; margin-bottom: 3px; margin-left: 5px;">Add</button>
					</div>
					<select id="cscats" size="12" style="width: 550px; border-radius: 8px; margin-top: 10px;">
					<?php
					// The edit form's pre-filled options: the option value is
					// the CATEGORIES row id (the create form has none), and
					// the form's JS reads them into its category list.
					foreach ($csCats as $cat) {
						print "<option value=\"" . $cat['id'] . "\">" . htmlspecialchars($cat['name'], ENT_QUOTES) . "</option>\n";
						}
					?>
					</select>
					<div style="width: 550px; text-align: right; margin-top: 10px; font-weight: normal; color: #444;">
						<button type="button" id="rmselcat" class="formgo" style="margin-right: 5px;" disabled="disabled">Remove Selected</button> <button type="button" id="rmallcat" class="formgo" style="margin-right: 0;" disabled="disabled">Remove All</button>
					</div>
				</div>

			</div>

	</div>
	</div>

<script>
function restrictLabel() {
	const selectedLevel = document.getElementById('minlevel');
	if (selectedLevel.value > 1) { document.getElementById('reslevellabel').style.visibility = "visible"; }
	else { document.getElementById('reslevellabel').style.visibility = "hidden"; }
	}

function rrestrictToggle() {
	const checkBox = document.getElementById('roleres');
	if (checkBox.checked == true) {
		document.getElementById('minlevel').disabled = false;
		document.getElementById('rolereslabel').style.color = '#444';
		}
	else {
		document.getElementById('minlevel').disabled = true;
		document.getElementById('minlevel').value = 1;
                document.getElementById('rolereslabel').style.color = '#777';
		document.getElementById('reslevellabel').style.visibility = "hidden";
		}
	formCheck();
	}

function grestrictToggle() {
	const checkBox = document.getElementById('groupres');
	if (checkBox.checked == true) {
		document.getElementById('groupsel').disabled = false;
		document.getElementById('groupreslabel').style.color = '#444';
		}
	else {
		document.getElementById('groupsel').disabled = true;
                document.getElementById('groupreslabel').style.color = '#777';
		}
	formCheck();
	}

function rrltoggle() {
	document.getElementById('roleres').checked = !document.getElementById('roleres').checked;
	rrestrictToggle();
	}

function rgltoggle() {
	document.getElementById('groupres').checked = !document.getElementById('groupres').checked;
	grestrictToggle();
	}

// --- category list ----------------------------------------------------------
// The set's category list (JS state); the repeated hidden inputs the form
// posts are rebuilt by syncCatInputs(). Existing categories carry their
// CATEGORIES row id (the edit form's pre-filled options); categories added
// during this session carry id null and post as "n:<name>".
var csCats = [];
var csSel = document.getElementById('cscats');
Array.prototype.forEach.call(csSel.options, function (opt) {
	csCats.push({ id: parseInt(opt.value, 10) || null, name: opt.textContent });
	});

function csCatValue(c) { return c.id !== null ? String(c.id) : 'n:' + c.name; }

// Rebuild the category select and the Remove buttons' states from csCats.
function renderCsCats() {
	var prev = csSel.value;
	csSel.innerHTML = '';
	csCats.forEach(function (c) {
		var opt = document.createElement('option');
		opt.value = csCatValue(c);
		opt.textContent = c.name;
		csSel.appendChild(opt);
		});
	document.getElementById('rmallcat').disabled = csCats.length === 0;
	// Restore the previous selection when it still exists.
	if (prev !== '' && csSel.querySelector('option[value="' + prev + '"]')) { csSel.value = prev; }
	csCatSelected();
	formCheck();
	}

function csCatSelected() {
	// Remove Selected acts on the selected entry, so it stays disabled
	// until the select actually carries a selection.
	document.getElementById('rmselcat').disabled = (csSel.value === '');
	}

csSel.addEventListener('change', csCatSelected);

document.getElementById('addcat').addEventListener('click', function () {
	var input = document.getElementById('newcat');
	var name = input.value.trim();
	if (name === '') { return; }
	if (name.length > 128 || !/^[A-Za-z0-9][A-Za-z0-9 _.\-]*$/.test(name)) {
		LuminumOverlay.show({
			title: 'Invalid Category',
			message: 'The category name must be 1-128 characters, begin with a letter or number, and contain only letters, numbers, spaces, underscores, dashes, and dots.',
			buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
			});
		return;
		}
	// The DB collation is case-insensitive: a name that differs only in
	// case is a duplicate.
	var dup = null;
	csCats.forEach(function (c) { if (c.name.toLowerCase() === name.toLowerCase()) { dup = c; } });
	if (dup) {
		LuminumOverlay.show({
			title: 'Category Exists',
			message: name + ' is already in the list.',
			buttons: [{ label: 'OK', onclick: function () { LuminumOverlay.hide(); } }]
			});
		return;
		}
	csCats.push({ id: null, name: name });
	input.value = '';
	renderCsCats();
	});

document.getElementById('rmselcat').addEventListener('click', function () {
	var idx = -1;
	csCats.forEach(function (c, i) { if (csCatValue(c) === csSel.value) { idx = i; } });
	if (idx >= 0) {
		csCats.splice(idx, 1);
		renderCsCats();
		}
	});

document.getElementById('rmallcat').addEventListener('click', function () {
	csCats = [];
	renderCsCats();
	});

// Copy the category list into the repeated hidden inputs the form posts
// (the select is not a form field).
function syncCatInputs() {
	var form = document.getElementById('ncsform');
	form.querySelectorAll('input[name="cat[]"]').forEach(function (inp) { inp.remove(); });
	csCats.forEach(function (c) {
		var inp = document.createElement('input');
		inp.type = 'hidden';
		inp.name = 'cat[]';
		inp.value = csCatValue(c);
		form.appendChild(inp);
		});
	}

// Enable the Save button only when the form is complete and valid
// (mirrors the server-side validation in admin/csetmap.php): name and
// description set, and every checked restriction carries a value.
function formCheck() {
	const saveBtn = document.getElementById('save');
	const name = document.querySelector('#ncsform input[name="csname"]').value.trim();
	const desc = document.querySelector('#ncsform input[name="csdesc"]').value.trim();
	const roleres = document.getElementById('roleres').checked;
	const minlevel = document.getElementById('minlevel').value;
	const groupres = document.getElementById('groupres').checked;
	const group = document.getElementById('groupsel').value;

	syncCatInputs();

	let ok = true;
	if (name === '' || name.length > 128 || !/^[A-Za-z0-9][A-Za-z0-9 _.\-]*$/.test(name)) { ok = false; }
	if (desc === '' || desc.length > 128 || !/^[\x20-\x7e]+$/.test(desc)) { ok = false; }
	if (roleres && !['1', '2', '3'].includes(minlevel)) { ok = false; }
	if (groupres && !/^[1-9][0-9]*$/.test(group)) { ok = false; }

	if (ok) { saveBtn.disabled = false; }
	else { saveBtn.disabled = true; }
	}

// The form is "dirty" once the user changes anything after page load; the
// Cancel button warns about unsaved changes while it is. formReady is set
// after the init at the bottom of this script, so the programmatic loads
// on page load do not count as user changes.
var formDirty = false;
var formReady = false;
function markDirty() { if (formReady) { formDirty = true; } }

document.getElementById('cancel').addEventListener('click', function (e) {
	if (!formDirty) { return; } // let the anchor navigate
	e.preventDefault();
	LuminumOverlay.show({
		title: 'Unsaved Changes',
		message: 'You have made changes to this content set that have not been saved. Are you sure you want to cancel?',
		buttons: [
			{ label: 'Go Back', onclick: function () { LuminumOverlay.hide(); } },
			{ label: 'Confirm', onclick: function () {
				LuminumOverlay.hide();
				window.location.href = '/index.php?view=csets';
			} }
		]
	});
	});

// Save: confirm before submitting (the button is only enabled while the
// form is complete and valid).
document.getElementById('save').addEventListener('click', function (e) {
	e.preventDefault();
	LuminumOverlay.show({
		title: 'Save Content Set',
		message: 'Save this content set?',
		buttons: [
			{ label: 'Cancel', onclick: function () { LuminumOverlay.hide(); } },
			{ label: 'Save', onclick: function () { LuminumOverlay.hide(); document.getElementById('ncsform').requestSubmit(); } }
		]
	});
	});

document.querySelector('#ncsform input[name="csname"]').addEventListener('input', formCheck);
document.querySelector('#ncsform input[name="csdesc"]').addEventListener('input', formCheck);
['minlevel', 'groupsel'].forEach(id => document.getElementById(id).addEventListener('change', formCheck));
['roleres', 'groupres'].forEach(id => document.getElementById(id).addEventListener('change', formCheck));
document.getElementById('ncsform').addEventListener('submit', formCheck);
// Dirty tracking: capture-phase listeners on the form cover every field's
// input/change events.
document.getElementById('ncsform').addEventListener('input', markDirty, true);
document.getElementById('ncsform').addEventListener('change', markDirty, true);
formCheck();
// The stored values are loaded; from here on, any change is a user change.
formReady = true;

</script>

	<?php else: ?>

		<h1 style="color: red">Access Denied</h1>

	<?php endif; ?>

<?php endif; ?>
<?php endif; ?>
