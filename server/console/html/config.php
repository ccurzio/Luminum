<?php include ("layout/header.php");

if ($acctrole > 1) {
	print "<div class=\"content\">\n";
	print "<h1 style=\"color: red\">Access Denied</h1>\n";
	}
else {
	mysqli_select_db($db, "SYSTEM") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");
	$hostquery = mysqli_query($db, "select CVAL from CONFIG where CKEY = 'SHOST'");
	$hostinfo = $hostquery->fetch_assoc();
	$hostname = $hostinfo["CVAL"];
	$wcport = $_SERVER['SERVER_PORT'];

	if (!isset($_GET['view']) || $_GET['view'] == "options"): ?>
	<?php include ("system/serveropts.php"); ?>

	<?php elseif ($_GET['view'] == "clients"): ?>
	<div class="content">
	<h1>Client Management</h1>

	<?php elseif ($_GET['view'] == "network"): ?>
	<?php
		$netifaces = array("", "");
		$ipinfo = trim((string) shell_exec("/usr/bin/ip -4 -o addr show scope global 2>/dev/null | /usr/bin/head -n 1 | /usr/bin/awk '{print \$4}'"));
		if ($ipinfo !== "" && strpos($ipinfo, "/") !== false) {
			list($ipaddr, $prefixlen) = explode("/", $ipinfo);
			$netifaces[0] = $ipaddr;
			$netifaces[1] = long2ip((~((1 << (32 - (int) $prefixlen)) - 1)) & 0xFFFFFFFF);
		}
		$gateway = rtrim((string) shell_exec("/usr/bin/ip route 2>/dev/null | /usr/bin/grep '^default' | /usr/bin/awk '{print \$3}' | /usr/bin/head -n 1"));
		$gwhostname = preg_replace("/.*pointer /","",shell_exec("/usr/bin/host $gateway"));
		$gwhostname = rtrim(preg_replace("/\.$/","",$gwhostname));
		$dnscfg = array("", "", "");
		if (($dnslines = file("/etc/resolv.conf", FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES)) !== false) {
			foreach ($dnslines as $dnsline) {
				$dnsline = trim($dnsline);
				if ($dnsline === "" || $dnsline[0] === "#") { continue; }
				if (preg_match('/^[Nn]ameserver[ \t]*=?[ \t]*(\S+)/', $dnsline, $m)) {
					if ($dnscfg[1] === "") { $dnscfg[1] = $m[1]; }
					elseif ($dnscfg[2] === "") { $dnscfg[2] = $m[1]; }
				}
				elseif (preg_match('/^(?:search|domain)[ \t]+(\S+)/', $dnsline, $m)) {
					$dnscfg[0] = $m[1];
				}
			}
		}
		// Ports tab values. Every port is a SYSTEM.CONFIG row seeded by the
		// installer: LPORT/MPORT/DCPORT are settable options, IPORT/PPORT
		// are the fixed client inbound ports (docs/p2p.md 2). There is no
		// fallback - a missing row renders as a red marker so an incomplete
		// install is visible.
		$portvals = array("MPORT" => "", "LPORT" => "", "IPORT" => "", "PPORT" => "", "DCPORT" => "");
		$pvquery = mysqli_query($db, "select CKEY, CVAL from CONFIG where CKEY in ('MPORT','LPORT','IPORT','PPORT','DCPORT')");
		while ($pvrow = mysqli_fetch_assoc($pvquery)) {
			if ($pvrow["CVAL"] != "") { $portvals[$pvrow["CKEY"]] = $pvrow["CVAL"]; }
		}
		foreach ($portvals as $pkey => $pval) {
			if ($pval == "") { $portvals[$pkey] = "<span style=\"color: red;\">Not configured</span>"; }
		}
	?>

	<div class="content">
	<h1>Network Configuration</h1>

	<div class="pagecol" style="width: 65%; margin: 0 auto;">
	<div class="pageactions">
		<input type="reset" id="reset" style="margin-right: 0;" value="Reset Values" class="formgo" onclick="return resetForm();">
		<button id="save" class="formgo" disabled="disabled" style="margin-right: 0;">Save Changes</button>
	</div>

	<div class="module-content" style="padding: 0;">
		<div class="tabbar tabbarback">
			<button type="button" class="tabbaritem tabbutton tablink tabbarsel" style="border-right: 1px solid #07f;" data-tab="General" onclick="switchTab(event, 'General')">General</button>
			<button type="button" class="tabbaritem tabbutton tablink" style="border-right: 1px solid #07f;" data-tab="Ports" onclick="switchTab(event, 'Ports')">Ports</button>
			<button type="button" class="tabbaritem tabbutton tablink" style="border-right: 1px solid #07f;" data-tab="Proxies" onclick="switchTab(event, 'Proxies')">Proxies</button>
			<button type="button" class="tabbaritem tabbutton tablink" style="border-right: 1px solid #07f;" data-tab="Subnets" onclick="switchTab(event, 'Subnets')">Subnets</button>
			<button type="button" class="tabbaritem tabbutton tablink" style="border-right: 1px solid #07f;" data-tab="Bandwidth" onclick="switchTab(event, 'Bandwidth')">Bandwidth</button>
		</div>
		<div id="General" class="configtab" style="width: 75%; margin-left: auto; margin-right: auto; text-align: center;">
			<table style="border: 0; margin-top: 20px;">
				<?php
					$netcheck = array("nl-ams-as3333-3.anchors.atlas.ripe.net", "de-fra-as203329.anchors.atlas.ripe.net");
					$ncquery = mysqli_query($db, "select CKEY,CVAL from CONFIG where CKEY in ('PNETCHECK','SNETCHECK')");
					while ($ncrow = mysqli_fetch_assoc($ncquery)) {
						if ($ncrow["CKEY"] == "PNETCHECK" && $ncrow["CVAL"] != "") { $netcheck[0] = $ncrow["CVAL"]; }
						elseif ($ncrow["CKEY"] == "SNETCHECK" && $ncrow["CVAL"] != "") { $netcheck[1] = $ncrow["CVAL"]; }
						}
					// The TCP 443 test is commented out for now: the default
					// check hosts (Ripe Atlas anchors) do not listen on 443.
					// The test is an ICMP ping of the primary, falling back
					// to the secondary.
					// $testsock = @fsockopen($netcheck[0], 443, $connerr, $connerrno, 3);
					// if (!$testsock && $netcheck[1] != "") { $testsock = @fsockopen($netcheck[1], 443, $connerr, $connerrno, 3); }
					// $connected = false;
					// if ($testsock) { $connected = true; fclose($testsock); }
					$connected = false;
					if (shell_exec("/usr/bin/ping -c1 $netcheck[0] -W3 | /usr/bin/grep ttl") != "") { $connected = true; }
					if (!$connected && $netcheck[1] != "" && shell_exec("/usr/bin/ping -c1 $netcheck[1] -W3 | /usr/bin/grep ttl") != "") { $connected = true; }
					print "\t\t\t<tr style=\"pointer-events: none; user-select: none;\"><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\"><img src=\"/icons/server.png\" style=\"width: 125px; height: 125px;\"><br>$hostname<br>" . $netifaces[0] . "</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal;\">";
					if (shell_exec("/usr/bin/ping -c1 $gateway -W1 | /usr/bin/grep ttl") != "") {
						print "<img src=\"/icons/greenlink.png\"></td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\"><img src=\"/icons/firewall.png\" style=\"width: 125px; height: 125px;\">";
						print "<br>$gwhostname<br>$gateway</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\">";
						if ($connected) { print "<img src=\"/icons/greenlink.png\"></td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\"><img src=\"/icons/internet.png\" style=\"width: 125px; height: 125px;\"><br>Internet<br>Connected</td></tr>\n"; }
						else { print "<img src=\"/icons/redlink.png\"></td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\"><img src=\"/icons/internet.png\" style=\"width: 125px; height: 125px; opacity: 0.25;\"><br>Internet<br>Unreachable</td></tr>\n"; }
						}
					else {
						print "<img src=\"/icons/redlink.png\"></td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\"><img src=\"/icons/firewall.png\" style=\"width: 125px; height: 125px; opacity: 0.25\"><br>$gwhostname<br>$gateway</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\"><img src=\"/icons/redlink.png\"></td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: normal; font-size: 10px;\"><img src=\"/icons/internet.png\" style=\"width: 125px; height: 125px; opacity: 0.25;\"><br>Internet<br>Unreachable</td></tr>\n";
						}
				?>
			</table>
			<br>
			<hr />
			<br>
			<table style="text-align: left; border: 0; margin-left: auto; margin-right: auto;">
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Primary IP Address:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"ipaddr\">$netifaces[0]</td></tr>\n"; ?>
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Subnet Mask:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"subnetmask\">$netifaces[1]</td></tr>\n"; ?>
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Default Gateway:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"dgateway\">$gateway</td></tr>\n"; ?>
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Primary DNS Server:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"dnsserver\">$dnscfg[1]</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Connectivity Test (Primary):</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\"><input id=\"connchk\" type=\"text\" style=\"width: 150px; font-size: 15px; padding: 3px; margin-top: 0; margin-right: 20px;\" maxlength=\"128\" value=\"$netcheck[0]\" onchange=\"formCheck();\" tabindex=\"9\"></td></tr>\n"; ?>
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Secondary DNS Server:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"dns2server\">$dnscfg[2]</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Connectivity Test (Secondary):</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\"><input id=\"sconnchk\" type=\"text\" style=\"width: 150px; font-size: 15px; padding: 3px; margin-top: 0; margin-right: 20px;\" maxlength=\"128\" value=\"$netcheck[1]\" onchange=\"formCheck();\" tabindex=\"10\"></td></tr>\n"; ?>
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">DNS Search Suffix:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"suffix\">$dnscfg[0]</td></tr>\n"; ?>
			</table>
			<br>
		</div>
		<div id="Ports" class="configtab" style="display: none; width: 75%; margin-left: auto; margin-right: auto; text-align: center;">
			<table style="text-align: left; border: 0; margin-left: auto; margin-right: auto; margin-top: 20px;">
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Web Console Port:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"wcport\">$wcport</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Control Port:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"mport\">" . $portvals["MPORT"] . "</td></tr>\n"; ?>
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Luminum Port:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"lport\">" . $portvals["LPORT"] . "</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Client Data Port:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"iport\">" . $portvals["IPORT"] . "</td></tr>\n"; ?>
				<?php print "<tr><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">File Transfers Port:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"pport\">" . $portvals["PPORT"] . "</td><td style=\"color: #444; background-color: transparent; border: 0; font-weight: bold;\">Direct Connect Port:</td><td style=\"color: #444; background-color: transparent; border: 0;\" id=\"dcport\">" . $portvals["DCPORT"] . "</td></tr>\n"; ?>
			</table>
			<br>
		</div>
		<div id="Proxies" class="configtab" style="display: none;">
			<p>
			</p>
		</div>
		<div id="Subnets" class="configtab" style="display: none;">
			<p>
			</p>
		</div>
		<div id="Bandwidth" class="configtab" style="display: none;">
			<p>
			</p>
		</div>
	</div>
	</div>

		<?php elseif ($_GET['view'] == "auth"): ?>
		<div class="content">
		<h1>Authentication</h1>

		<?php elseif ($_GET['view'] == "certs"): ?>
		<div class="content">
		<h1>Certificates</h1>

		<?php endif; 
		} ?>

</div>

<script>
function resetForm() {
	setTimeout(function() {
		srevCheck();
		prevCheck();
		formCheck();
		document.getElementById('save').disabled = true;
		}, 25);
	return true;
	}


function switchTab(evt, configSect) {
	showConfigTab(configSect, evt.currentTarget);
	}

// The active tab is remembered in sessionStorage (per browser tab) so the
// page reload after a PRG save - and a plain refresh - lands back on the
// tab the operator was working in instead of the first one.
function showConfigTab(configSect, tabButton) {
	var i, x, tablinks;
	x = document.getElementsByClassName("configtab");

	for (i = 0; i < x.length; i++) {
		x[i].style.display = "none";
		}

	tablinks = document.getElementsByClassName("tablink");
	for (i = 0; i < tablinks.length; i++) {
		tablinks[i].className = tablinks[i].className.replace(" tabbarsel", "");
		}

	document.getElementById(configSect).style.display = "block";
	tabButton.className += " tabbarsel";
	sessionStorage.setItem('configTab', configSect);
	}

window.addEventListener('DOMContentLoaded', function () {
	var savedTab = sessionStorage.getItem('configTab');
	if (savedTab && document.getElementById(savedTab)) {
		var tablinks = document.getElementsByClassName('tablink');
		for (var i = 0; i < tablinks.length; i++) {
			if (tablinks[i].getAttribute('data-tab') === savedTab) {
				showConfigTab(savedTab, tablinks[i]);
				break;
				}
			}
		}
	});
</script>

<?php include ("layout/footer.php"); ?>
