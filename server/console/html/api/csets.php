<?php
//
// Content set endpoint. POST ?action=delete (the Content Sets page's
// Delete Selected button) removes the named sets: each set's packages and
// sensors are moved to the default content sets (SYSTEM.CONFIG
// DEFPKGSET/DEFSENSORSET, the server options' "Default Content Set"
// dropdowns; the installer's "Luminum Default" set when the stored value
// is missing or stale), the moved rows' category references - which point
// at the set's own CATEGORIES rows - are nulled, and the set's CATEGORIES
// rows and SETS row are removed. A set is refused and reported back when
// it is required (the installer's "Luminum Default" set is seeded
// REQUIRED = 1), locked, or the default for packages or sensors - its
// content would have nowhere to move - and the rest are deleted.
//
require_once __DIR__ . '/_init.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
	json_error('Method not allowed', 405);
}

// CSRF gate: the console JS sends the session's token in the
// X-CSRF-Token header (read from the page's <meta name="csrf-token">
// tag); a POST without it is a forged cross-site submission.
if (!luminum_csrf_valid()) {
	json_error('Invalid or missing CSRF token', 403);
}

$action = $_GET['action'] ?? '';
if ($action !== 'delete') {
	json_error('Unknown action: ' . $action, 400);
}

// Role gate: deleting content sets is a content-management action
// (ROLE <= 2, matching set creation).
$result = api_query($db, "select u.ROLE from USERS u join SESSION s on s.ID = u.ID where s.SID = '$sid' and u.ENABLED = 1");
$role = mysqli_fetch_assoc($result);
if ($role === null || (int)$role['ROLE'] > 2) {
	json_error('Insufficient role for content set deletion', 403);
}

// The set ids: positive integers, deduplicated, capped.
$body = json_decode(file_get_contents('php://input'), true);
$ids = [];
foreach ((array)($body['ids'] ?? []) as $i) {
	$i = is_int($i) ? (string)$i : $i;
	if (is_string($i) && preg_match('/^[1-9][0-9]{0,9}$/', $i) && !in_array((int)$i, $ids, true)) {
		$ids[] = (int)$i;
	}
}
if (count($ids) === 0) {
	json_error('No valid content set ids', 400);
}
if (count($ids) > 100) {
	json_error('Too many content sets: at most 100 per request', 400);
}

// The default content set for the given CONFIG key (SYSTEM.CONFIG
// DEFPKGSET/DEFSENSORSET, the server options' "Default Content Set"
// dropdowns); a missing or stale value (no such set any more) falls back
// to the installer's "Luminum Default" set, which is seeded REQUIRED = 1
// and so cannot have been deleted.
function cset_default_target($db, $ckey) {
	$result = api_query($db, "select CVAL from SYSTEM.CONFIG where CKEY = '$ckey'", 'SYSTEM');
	$row = $result ? mysqli_fetch_assoc($result) : null;
	if ($row !== null && preg_match('/^[1-9][0-9]*$/', (string)$row['CVAL'])) {
		$check = api_query($db, "select ID from SETS where ID = " . (int)$row['CVAL'], 'CONTENT');
		if ($check && mysqli_num_rows($check) > 0) {
			return (int)$row['CVAL'];
		}
	}
	$check = api_query($db, "select ID from SETS where NAME = 'Luminum Default'", 'CONTENT');
	$row = $check ? mysqli_fetch_assoc($check) : null;
	return $row !== null ? (int)$row['ID'] : null;
}
$pkgTarget = cset_default_target($db, 'DEFPKGSET');
$senTarget = cset_default_target($db, 'DEFSENSORSET');

// Which of the named sets still exist (an id that vanished between the
// page render and the click is reported, not an error).
$in = implode(',', $ids);
$result = api_query($db, "select ID,NAME,REQUIRED,LOCKED from SETS where ID in ($in)", 'CONTENT');
$existing = [];
while ($row = mysqli_fetch_assoc($result)) {
	$existing[(int)$row['ID']] = $row;
}
$notfound = array_values(array_diff($ids, array_keys($existing)));

// The per-set gates: required sets (the installer's "Luminum Default"
// set) and locked sets cannot be deleted, and neither can a set that is
// the default for packages or sensors. A set whose content has no valid
// target is refused too.
$blocked = [];
$deletable = [];
foreach ($existing as $id => $row) {
	if ((int)$row['REQUIRED'] === 1) {
		$blocked[] = ['id' => $id, 'name' => $row['NAME'], 'reason' => 'required content set'];
		continue;
	}
	if ((int)$row['LOCKED'] === 1) {
		$blocked[] = ['id' => $id, 'name' => $row['NAME'], 'reason' => 'locked'];
		continue;
	}
	if ($id === $pkgTarget || $id === $senTarget) {
		$blocked[] = ['id' => $id, 'name' => $row['NAME'], 'reason' => 'default content set'];
		continue;
	}
	$result = api_query($db, "select count(*) as N from PACKAGES where CSET = $id", 'CONTENT');
	$pkgs = (int)mysqli_fetch_assoc($result)['N'];
	$result = api_query($db, "select count(*) as N from SENSORS where CSET = $id", 'CONTENT');
	$sens = (int)mysqli_fetch_assoc($result)['N'];
	if ($pkgs > 0 && $pkgTarget === null) {
		$blocked[] = ['id' => $id, 'name' => $row['NAME'], 'reason' => 'no default package set'];
		continue;
	}
	if ($sens > 0 && $senTarget === null) {
		$blocked[] = ['id' => $id, 'name' => $row['NAME'], 'reason' => 'no default sensor set'];
		continue;
	}
	$deletable[] = $id;
}

// Delete the unblocked sets in one transaction: the set's content moves
// to the default sets, the moved rows' category references (the set's
// own CATEGORIES rows) are nulled, and the CATEGORIES rows and the SETS
// row are removed.
$deleted = [];
if (count($deletable) > 0) {
	mysqli_select_db($db, 'CONTENT') or json_error('Unable to access database.', 500);
	mysqli_begin_transaction($db);
	try {
		foreach ($deletable as $id) {
			mysqli_query($db, "update PACKAGES set CATEGORY = null where CSET = $id and CATEGORY in (select ID from CATEGORIES where CSID = $id)");
			if ($pkgTarget !== null) {
				mysqli_query($db, "update PACKAGES set CSET = $pkgTarget where CSET = $id");
			}
			$movedPkg = mysqli_affected_rows($db);
			mysqli_query($db, "update SENSORS set CATEGORY = null where CSET = $id and CATEGORY in (select ID from CATEGORIES where CSID = $id)");
			if ($senTarget !== null) {
				mysqli_query($db, "update SENSORS set CSET = $senTarget where CSET = $id");
			}
			$movedSen = mysqli_affected_rows($db);
			mysqli_query($db, "delete from CATEGORIES where CSID = $id");
			mysqli_query($db, "delete from SETS where ID = $id");
			$deleted[] = ['id' => $id, 'name' => $existing[$id]['NAME'], 'packages' => $movedPkg, 'sensors' => $movedSen];
		}
		mysqli_commit($db);
	} catch (mysqli_sql_exception $e) {
		mysqli_rollback($db);
		json_error('Query failed: ' . mysqli_error($db), 500);
	}
}

json_out([
	'ok' => true,
	'deleted' => $deleted,
	'blocked' => $blocked,
	'notfound' => $notfound,
]);
