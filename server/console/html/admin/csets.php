<?php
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

<?php elseif ($_GET["action"] == "new"): ?>
	<h1>Create New Content Set</h1>

	<form id="ncsform" action="/admin/csets.php" method="POST">
	<?php luminum_csrf_field(); ?>
	<div class="pagecol">
	<div class="pageactions">
		<a href="/index.php?view=csets"><button type="button" class="formgo" style="margin-right: 0px;">Cancel</button></a>
		<button id="save" class="formgo" disabled="disabled" style="margin-right: 0;">Save Content Set</button>
	</div>

	<div class="module-content" style="overflow: auto; min-width: 1000px;">
			<div style="float: left; margin-bottom: 10px;">
				<table style="margin-top: 10px; margin-bottom: 20px; border: 0;">
				<tr><td style="background-color: transparent; border: 0; color: #444;">Name: <span style="color: red;">*</span></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="csname" style="width: 400px;" maxlength="128"></td><td style="background-color: transparent; border: 0; color: #444;"></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;">Description: <span style="color: red;">*</span></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444;"><input type="text" name="csdesc" style="width: 400px;" maxlength="128"></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;"><input id="roleres" type="checkbox" onclick="rrestrictToggle();"><span onclick="rrltoggle();" style="cursor: normal; user-select: none;"> Restrict Access by Account Role</span> <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"> <span class="tooltiptext">Prevents the content set and its assigned content from being accessed by users with an access level lower than the specified value</span></div></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444; font-weight: normal; padding-left: 30px;"><span id="rolereslabel" style="color: #777;">Restricted to: </span><select id="minlevel" style="margin-left: 2px; margin-right: 5px; margin-top: 2px; width: 170px; height: 28px;" onchange="restrictLabel();" disabled="disabled"><option value="1">Administrators</option><option value="2">Power Users</option><option value="3">Standard Users</option></select> <span id="reslevellabel" style="color: #444; font-weight: normal; visibility: hidden;">and above</span></td></tr>
				<tr><td style="padding-top: 30px; background-color: transparent; border: 0; color: #444;"><input id="groupres" type="checkbox" onclick="grestrictToggle();"><span id="rglabel" onclick="rgltoggle();" style="cursor: normal; user-select: none;"> Restrict Access by User Group</span> <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"><span class="tooltiptext">Prevents the content set and its assigned content from being accessed by users assigned to a user group other than the specified group</span></td></tr>
				<tr><td style="background-color: transparent; border: 0; color: #444; font-weight: normal; padding-left: 30px;"><span id="groupreslabel" style="color: #777;">Restricted to: </span><select id="groupsel" style="margin-left: 2px; margin-right: 5px; margin-top: 2px; width: 170px; height: 28px;" onchange="restrictLabel();" disabled="disabled">
				</select> <span id="reslevellabel" style="color: #444; font-weight: normal; visibility: hidden;">and above</span></td></tr>
				</table>
			</div>

			<div style="float: left; margin-top: 15px; margin-bottom: 10px; margin-left: 10px; font-weight: bold; color: #444;">
				<div style="margin-left: 60px;">
					Content Categories <div class="tooltip"><img src="/icons/tooltip.png" style="width: 15px; height: 15px; opacity: 0.33; vertical-align: top;"> <span class="tooltiptext">Allows for the creation of categories specific to this content set, allowing linked content to be assigned to a category</span></div>
					<br>
					<div style="font-weight: normal; color: #444; margin-top: 10px;">
						New Category: <input id="newcat" type="text" style="width: 350px;" maxlength="128"> <button id="addcat" class="formgo" style="height: 33px; vertical-align: middle; padding-left: 10px; padding-right: 10px; padding-bottom: 0; padding-top: 0; margin-bottom: 3px; margin-left: 5px;">Add</button>
					</div>
					<select id="cscats" size="12" style="width: 550px; border-radius: 8px; margin-top: 10px;"></select>
					<div style="width: 550px; text-align: right; margin-top: 10px; font-weight: normal; color: #444;">
						<button id="rmselcat" class="formgo" style="margin-right: 5px;" disabled="disabled">Remove Selected</button> <button id="rmallcat" class="formgo" style="margin-right: 0;" disabled="disabled">Remove All</button>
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
	}

function rrltoggle() {
	document.getElementById('roleres').checked = !document.getElementById('roleres').checked;
	rrestrictToggle();
	}

function rgltoggle() {
	document.getElementById('groupres').checked = !document.getElementById('groupres').checked;
	grestrictToggle();
	}


</script>
<?php endif; ?>
<?php endif; ?>
