<?php
session_start();
date_default_timezone_set("America/New_York");

ini_set('display_errors', 1);
ini_set('display_startup_errors', 1);
error_reporting(E_ALL);

require_once __DIR__ . '/layout/db.php';
require_once __DIR__ . '/layout/session.php';
require_once __DIR__ . '/layout/csrf.php';
$instdir = luminum_console_conf('instdir');
$db = luminum_db();

if ($_SERVER['REQUEST_METHOD'] === 'GET') {
	if (isset($_GET['logout']) && $_GET['logout'] == "1" && isset($_SESSION['SID'])) {
		mysqli_select_db($db, "AUTH") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");
		mysqli_query($db, "delete from SESSION where ID = (select ID from USERS where USERNAME = '" . $_SESSION['USER'] . "')");
		// Clear the logged-in state WITHOUT destroying or rotating the
		// session (session_unset only). The unset keeps the session live so
		// the login form rendered below persists its CSRF token on shutdown -
		// a destroyed session never saves $_SESSION data, and a same-request
		// session_start() after session_destroy() is not reliable across PHP
		// versions, so destroying here left the first login POST after a
		// logout failing the CSRF gate (the form's token was never persisted
		// and a different one is generated at verification).
		//
		// The id is deliberately NOT rotated (no session_regenerate_id): at
		// the timeout moment there are often two in-flight requests carrying
		// the old cookie (this ?logout=1 navigation racing a nav-link click,
		// or the same across two tabs). Rotating deletes the old session's
		// data and sends a new PHPSESSID; the other request, already en route,
		// then starts the now-empty old session, sees no SID, and renders the
		// login page with a FRESH token into that old session. The browser
		// shows that page but its cookie is the new id, so the sign-in POST
		// carries a token the new session never stored and the CSRF gate
		// rejects it ("sign-in request was invalid") until the login page is
		// reloaded. Keeping the id stable means every request lands in the
		// session the browser's cookie points at, so the token is always the
		// one the form posts back. The logged-in session still gets a fresh
		// id: the login-success path rotates via session_create_id(), which
		// preserves this token.
		session_unset();
		}
	if (!isset($_SESSION['SID'])) {
		include ("login.php");
		}
	elseif (!ctype_alnum($_SESSION['SID'])) {
		$_GET["err"] = "badsession";
		include ("login.php");
		}
	}
else {
	if (!isset($_SESSION['SID'])) {
		// CSRF gate: the login form posts the session's token in a hidden
		// field (login.php); a POST without it is a forged cross-site
		// submission and is rejected before the credentials are checked.
		if (!luminum_csrf_valid()) {
			$_GET["err"] = "csrf";
			include ("login.php");
			}
		if ($_POST['username'] == "" || $_POST['password'] == "" || !isset($_POST['username']) || !isset($_POST['password']) || !ctype_alnum($_POST['username'])) {
			$_GET["err"] = "credfail";
			include ("login.php");
			}
		else {
			$username = $_POST['username'];
			$options = [ 'cost' => 13, ];
			$passhash = password_hash($_POST['password'],PASSWORD_BCRYPT, $options);
			mysqli_select_db($db, "AUTH") or die( "<h5>Fatal Error</h5>\n\n<p>Unable to access database.\n</p>");
			$passquery = mysqli_query($db, "select FULLNAME,PASSWORD,ROLE from USERS where USERNAME = '$username' and ENABLED = 1");
			$storedhash = $passquery->fetch_assoc();

			if (!isset($storedhash["PASSWORD"]) || !password_verify($_POST['password'],$storedhash["PASSWORD"])) {
				$_GET["err"] = "credfail";
				include ("login.php");
				}
			else {
				$acctrole = $storedhash["ROLE"];
				$newsession = session_create_id('SID');
				// Deadline from the UTIMEOUT server option (was a hardcoded 60 minutes).
				$utsecs = luminum_utimeout_seconds($db);
				mysqli_query($db, "insert into SESSION (ID,SID,START,EXPIRES) values ((select ID from USERS where USERNAME = '$username'),'$newsession',now(),now()+interval $utsecs second)");
				mysqli_query($db, "update USERS set LASTSEEN = now() where ID = (select ID from USERS where USERNAME = '$username')");
				$_SESSION['SID'] = $newsession;
				$_SESSION['USER'] = $username;
				$_SESSION['START'] = date("Y-m-d H:i:s");
				$_SESSION['NAME'] = $storedhash["FULLNAME"];
				}
			}
		}
	}
?>

<?php include ("layout/header.php"); ?>

<?php if (!isset($_GET['view']) || $_GET['view'] == "home"): ?>

<?php elseif ($_GET['view'] == "endpointstatus"): ?>
<?php include ("admin/cstatus.php"); ?>

<?php elseif ($_GET['view'] == "missing"): ?>
<?php include ("admin/missing.php"); ?>

<?php elseif ($_GET['view'] == "actions"): ?>
<?php include ("admin/actions.php"); ?>

<?php elseif ($_GET['view'] == "actionhistory"): ?>
<?php include ("admin/actionhistory.php"); ?>

<?php elseif ($_GET['view'] == "actioninfo"): ?>
<?php include ("admin/actioninfo.php"); ?>

<?php elseif ($_GET['view'] == "deploy"): ?>
<?php include ("admin/deploy.php"); ?>

<?php elseif ($_GET['view'] == "cgroups"): ?>
<?php include ("admin/cgroups.php"); ?>

<?php elseif ($_GET['view'] == "packages"): ?>
<?php include ("admin/packages.php"); ?>

<?php elseif ($_GET['view'] == "sensors"): ?>
<?php include ("admin/sensors.php"); ?>

<?php elseif ($_GET['view'] == "csets"): ?>
<?php include ("admin/csets.php"); ?>

<?php elseif ($_GET['view'] == "ugroups"): ?>
<?php include ("admin/ugroups.php"); ?>

<?php elseif ($_GET['view'] == "sysinfo"): ?>
<?php include ("system/sysinfo.php"); ?>

<?php elseif ($_GET['view'] == "users"): ?>
<?php include ("system/users.php"); ?>

<?php endif; ?>

</div>

<?php include ("layout/footer.php"); ?>
