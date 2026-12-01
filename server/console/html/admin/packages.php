<?php
require_once __DIR__ . '/packagemap.php';

//
// Package create form POST handler. The form (view=packages&action=new)
// posts directly to /admin/packages.php, so this branch bootstraps the
// session and DB on its own (the index.php include path is GET only),
// validates the payload (admin/packagemap.php), inserts the package into
// CONTENT.PACKAGES with its PKGFILES attachments, and redirects back to
// the list (PRG). Validation failures redirect to the form with
// ?err=<code>, which shows the error in the overlay popup (LuminumOverlay
// in layout/session.js).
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
	// CSRF gate: the form posts the session's token in a hidden field; a
	// POST without it is a forged cross-site submission.
	if (!luminum_csrf_valid()) {
		header('Location: /index.php?view=packages&action=new&err=csrf');
		exit;
	}
	$v = luminum_validate_package_create($_POST);
	if (!$v['ok']) {
		header('Location: /index.php?view=packages&action=new&err=' . $v['err']);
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
		header('Location: /index.php?view=packages&action=new&err=cset');
		exit;
	}
	if ($p['CATEGORY'] !== null) {
		$qq = mysqli_query($db, "select ID from CATEGORIES where ID = " . (int)$p['CATEGORY'] . " and CSID = " . (int)$p['CSET']);
		if (!$qq || mysqli_num_rows($qq) === 0) {
			header('Location: /index.php?view=packages&action=new&err=category');
			exit;
		}
	}
	$nq = mysqli_query($db, "select ID from PACKAGES where NAME = '" . $eg($p['NAME']) . "'");
	if ($nq && mysqli_num_rows($nq) > 0) {
		header('Location: /index.php?view=packages&action=new&err=dupname');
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
		header('Location: /index.php?view=packages&action=new&err=file');
		exit;
	}
	$size = 0;
	foreach ($filemap as $frow) {
		$size += (int)$frow['SIZE'];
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
                        print "<button class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Edit Selected</button>\n";
                        print "<button class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Delete Selected</button>\n";
                        }
                print "<button class=\"formgo\" style=\"margin-top: 5px; margin-right: 0;\" disabled=\"disabled\">Get Info</button>\n";
                print "</div>\n";
                ?>
		<table style="margin-top: 10px; table-layout: fixed;">
		<colgroup><col style="width: 32px;"><col><col><col style="width: 95px;"><col style="width: 75px;"><col style="width: 75px;"><col style="width: 120px;"><col style="width: 150px;"><col style="width: 120px;"></colgroup>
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
				$editor = ($row["EDITORNAME"] !== null && $row["EDITORNAME"] !== '') ? $row["EDITORNAME"] : "Never";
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
	}
</script>

	<?php elseif ($_GET["action"] == "new"): ?>

		<?php
		if (isset($acctrole) && $acctrole <= 2): ?>
		<h1>Create New Package</h1>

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
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="pkgname" style="width: 400px;" maxlength="128"></td><td style="background-color: transparent; border: 0; color: #444;"><input id="timeout" name="timeout" type="text" style="width: 30px;" value="2" maxlength="3"><select id="tint" name="tint" style="width: 100px; margin-left: 10px; height: 33px;"><option value="sec">Second(s)</option><option value="min" selected="selected">Minute(s)</option></select></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Description: <span style="color: red;">*</span></td><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Completion Timeout: <span style="color: red;">*</span> <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"> <span class="tooltiptext">Specifies how long the client should wait for the specified command to finish<br><br>Default: 5 Minutes</span></div></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="pkgdesc" style="width: 400px;" maxlength="128"></td><td style="background-color: transparent; border: 0; color: #444;"><input id="dtimeout" name="dtimeout" type="text" style="width: 30px;" value="5" maxlength="3"><select id="ctint" name="ctint" style="width: 100px; margin-left: 10px; height: 33px;"><option value="sec">Second(s)</option><option value="min" selected="selected">Minute(s)</option></select></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Content Set: <span style="color: red;">*</span></td><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Category:</td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><select id="contentset" name="contentset" style="font-size: 15px; height: 33px; width: 430px; margin-left: 2px; margin-right: 30px;">
				<?php
				while ($csrow = mysqli_fetch_assoc($csets)) {
					if ($csrow["NAME"] != "Luminum Core") {
						print "<option value=\"" . $csrow["ID"] . "\">" . $csrow["NAME"] . "</option>\n";
						}
					}
				?>
				</select></td><td style="background-color: transparent; border: 0; color: #444;"><select id="category" name="category" style="font-size: 15px; height: 33px; width: 430px; margin-left: 2px; margin-right: 30px;">
				<option value="none">(None)</option>
				</select></td></tr>
				</table>

			</div>

		<hr style="width: 99%;">

		<div style="float: left; margin-left: 10px;">
			<table style="width: 250px; margin-left: auto; margin-right: auto; margin-top: 20px;">
			<tr><td style="width: 80px;">OS</td><td>Enabled</td><td style="text-align: center; width: 80px;">Size</td></tr>
			<tr><td style="background-color: #494a69; font-weight: normal;">Linux</td><td id="len" style="text-align: center; background-color: #494a69; font-size: 13px;"><span style="font-weight: bold; font-size: 13px; color: #cf1104;">&#10060;</span></td><td id="lsize" style="background-color: #494a69; font-weight: normal;"></td></tr>
			<tr><td style="background-color: #494a69; font-weight: normal;">Mac</td><td id="men" style="text-align: center; background-color: #494a69; font-size: 13px;"><span style="font-weight: bold; font-size: 13px; color: #cf1104;">&#10060;</span></td><td id="msize" style="background-color: #494a69; font-weight: normal;"></tr>
			<tr><td style="background-color: #494a69; font-weight: normal;">Windows</td><td id="wen" style="text-align: center; background-color: #494a69; font-size: 13px;"><span style="font-weight: bold; font-size: 13px; color: #cf1104;">&#10060;</span></td><td id="wsize" style="background-color: #494a69; font-weight: normal;"></tr>
			</table>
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
					<div style="width: 90%; margin-left: 125px; padding-top: 20px;">
					Command: <input type="text" id="lpkgcmd" name="lscript" style="width: 400px;" value="/bin/sh ./" disabled="disabled">
					</div>
					<div style="width: 90%; margin-left: 150px; padding-top: 20px; margin-bottom: 20px;">
						<div style="float: left; margin-right: 50px;">
						Files:<br>
						<select id="lfiles" size="8" style="width: 225px; border-radius: 6px;" disabled="disabled" onchange="pkgFileSelected('Linux')"></select>
						</div>

						<div>
						<br>
						Selected File Size: <span id="lfsel">—</span><br>
						<br>
						<button type="button" class="formgo" id="lremove" disabled="disabled" onclick="pkgFileRemove('Linux')">Remove</button>
						<br>
						</div>
					</div>
					<div style="width: 90%; padding-top: 10px; margin-left: 170px; padding-bottom: 40px;">
						<button type="button" class="formgo" id="lfadd" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileAdd('Linux')">Add File</button> <button type="button" class="formgo" id="lremoveall" disabled="disabled" onclick="pkgFileRemoveAll('Linux')">Remove All</button>
					</div>
				</div>
			</div>

			<div style="margin: 8px 0 0 0; width: 100%; display: none;" id="macOS" class="configtab">
				<div style="text-align: left; color: #444;">
					<input id="mpselect" name="meselect" type="checkbox" style="margin-left: 8px;" onclick="pkosToggle('Mac');"> <span style="cursor: normal; user-select: none;" onclick="labelToggle('Mac');">Enabled</span>
				</div>
                                <div id="mfeditor" style="background-color: #eee; margin-top: 7px; color: #444; width: 100%; opacity: 0.5; user-select: none;">
					<div style="width: 90%; margin-left: 125px; padding-top: 20px;">
					Command: <input type="text" id="mpkgcmd" name="mscript" style="width: 400px;" value="/bin/sh ./" disabled="disabled">
					</div>
					<div style="width: 90%; margin-left: 150px; padding-top: 20px; margin-bottom: 20px;">
						<div style="float: left; margin-right: 50px;">
						Files:<br>
						<select id="mfiles" size="8" style="width: 225px; border-radius: 6px;" disabled="disabled" onchange="pkgFileSelected('Mac')"></select>
						</div>

						<div>
						<br>
						Selected File Size: <span id="mfsel">—</span><br>
						<br>
						<button type="button" class="formgo" id="mremove" disabled="disabled" onclick="pkgFileRemove('Mac')">Remove</button>
						<br>
						</div>
					</div>
					<div style="width: 90%; padding-top: 10px; margin-left: 170px; padding-bottom: 40px;">
						<button type="button" class="formgo" id="mfadd" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileAdd('Mac')">Add File</button> <button type="button" class="formgo" id="mremoveall" disabled="disabled" onclick="pkgFileRemoveAll('Mac')">Remove All</button>
					</div>
				</div>
			</div>

			<div style="margin: 8px 0 0 0; width: 100%; display: none;" id="Windows" class="configtab">
				<div style="text-align: left; color: #444;">
					<input id="wpselect" name="weselect" type="checkbox" style="margin-left: 8px;" onclick="pkosToggle('Windows');"> <span style="cursor: normal; user-select: none;" onclick="labelToggle('Windows');">Enabled</span>
				</div>
                                <div id="wfeditor" style="background-color: #eee; margin-top: 7px; color: #444; width: 100%; opacity: 0.5; user-select: none;">
					<div style="width: 90%; margin-left: 125px; padding-top: 20px;">
					Command: <input type="text" id="wpkgcmd" name="wscript" style="width: 400px;" value="cmd.exe .\" disabled="disabled">
					</div>
					<div style="width: 90%; margin-left: 150px; padding-top: 20px; margin-bottom: 20px;">
						<div style="float: left; margin-right: 50px;">
						Files:<br>
						<select id="wfiles" size="8" style="width: 225px; border-radius: 6px;" disabled="disabled" onchange="pkgFileSelected('Windows')"></select>
						</div>

						<div>
						<br>
						Selected File Size: <span id="wfsel">—</span><br>
						<br>
						<button type="button" class="formgo" id="wremove" disabled="disabled" onclick="pkgFileRemove('Windows')">Remove</button>
						<br>
						</div>
					</div>
					<div style="width: 90%; padding-top: 10px; margin-left: 170px; padding-bottom: 40px;">
						<button type="button" class="formgo" id="wfadd" style="margin-right: 5px;" disabled="disabled" onclick="pkgFileAdd('Windows')">Add File</button> <button type="button" class="formgo" id="wremoveall" disabled="disabled" onclick="pkgFileRemoveAll('Windows')">Remove All</button>
					</div>
				</div>
			</div>
		</div>
	</div>
		</div>

<script>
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
	Linux:   { sel: 'lfiles', add: 'lfadd', remove: 'lremove', removeall: 'lremoveall', selinfo: 'lfsel', size: 'lsize', hidden: 'lfiles[]' },
	Mac:     { sel: 'mfiles', add: 'mfadd', remove: 'mremove', removeall: 'mremoveall', selinfo: 'mfsel', size: 'msize', hidden: 'mfiles[]' },
	Windows: { sel: 'wfiles', add: 'wfadd', remove: 'wremove', removeall: 'wremoveall', selinfo: 'wfsel', size: 'wsize', hidden: 'wfiles[]' }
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
	document.getElementById(els.remove).disabled = pkgFiles[osel].length === 0;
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
// Cancel button warns about unsaved changes while it is.
var formDirty = false;
function markDirty() { formDirty = true; }

document.getElementById('cancel').addEventListener('click', function (e) {
	if (!formDirty) { return; } // let the anchor navigate
	e.preventDefault();
	LuminumOverlay.show({
		title: 'Unsaved Changes',
		message: 'You have made changes to this package that have not been saved. Leave without saving them?',
		buttons: [
			{ label: 'Go Back', onclick: function () { LuminumOverlay.hide(); } },
			{ label: 'Leave', onclick: function () {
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
formCheck();

</script>

	<?php else: ?>

		<h1 style="color: red">Access Denied</h1>

	<?php endif; ?>

<?php endif; ?>
<?php endif; ?>
