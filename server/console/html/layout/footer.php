<div class="footer">
<div style="padding-bottom: 10px;"><b>Session Start:</b> <?php print $_SESSION['START']; ?></div><div class="nav-text-right" style="padding-bottom: 10px; color: white; font-size: 15px;"><b>System Health:</b> <a href="/maintenance.php?view=diagnostics"><img style="vertical-align: text-bottom; width: 18px; height: 18px;" src="icons/sysgreen.png"></a></div>
</div>

<script>
function toggleMenu() {
	const nav = document.getElementById("navbar-links");
	nav.classList.toggle("active");
	}
</script>

<?php
// Inactivity timeout client config: the current deadline (Unix seconds on
// the server clock), the inactivity window, and whether the 2-minute warning
// is enabled. The gate in layout/header.php has already bounced expired
// sessions, so a live deadline exists here.
require_once __DIR__ . '/session.php';
$deadline = 0;
$utsecs = 900;
$warn = true;
if (isset($_SESSION['SID']) && ctype_alnum($_SESSION['SID'])) {
	$sid = mysqli_real_escape_string($db, $_SESSION['SID']);
	$sq = mysqli_query($db, "select unix_timestamp(EXPIRES) as deadline from AUTH.SESSION where SID = '$sid'");
	$srow = $sq ? $sq->fetch_assoc() : null;
	if ($srow && $srow['deadline'] !== null) { $deadline = (int)$srow['deadline']; }
	$utsecs = luminum_utimeout_seconds($db);
	$wq = mysqli_query($db, "select CVAL from SYSTEM.CONFIG where CKEY = 'UTIMEOUTWARN'");
	$wrow = $wq ? $wq->fetch_assoc() : null;
	$warn = ($wrow && $wrow['CVAL'] === 'Enabled');
}
?>
<script src="layout/session.js"></script>
<script>
LuminumSession.init({
	deadline: <?php echo json_encode($deadline); ?>,
	timeout: <?php echo json_encode($utsecs); ?>,
	warn: <?php echo $warn ? 'true' : 'false'; ?>,
	serverNow: <?php echo json_encode(time()); ?>
});
</script>
<script>
// Browser tab title: "<page header> • Luminum (host)". The base <title>
// (layout/header.php) is the plain "Luminum (host)"; when the page renders
// an H1 header, prepend it so the tab names the page. Plain index.php
// (home) renders no H1, so it keeps the base title.
(function () {
	var h1 = document.querySelector("h1");
	if (h1) {
		var header = h1.textContent.replace(/\s+/g, " ").trim();
		if (header !== "") { document.title = header + " • " + document.title; }
		}
	})();
</script>

</body>
</html>
