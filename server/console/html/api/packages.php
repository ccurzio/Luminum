<?php
//
// Package endpoint. GET returns the package catalog (CONTENT.PACKAGES) as
// JSON for the console's deploy dialog, with the OS each package has files
// for (CONTENT.PKGFILES, distinct OS) - the authoritative deployable-OS
// list (the PACKAGES MAC/LIN/WIN flags are not consulted: a package is
// deployable to an OS exactly when it carries files for it, which is what
// the deploy API and the broker's grant minting check).
//
// POST ?action=delete (the Packages page's Delete Selected button) removes
// the named packages: their PKGFILES attachments and PACKAGES row, plus -
// for every file no surviving package references any more - the FILES
// catalog row, the file's P2P holder rows, and the blob in the
// content-addressed store. A package assigned to a running deploy action
// (a COMMANDS deploy row for it that has not reached a terminal state) is
// refused and reported back, not deleted.
//
require_once __DIR__ . '/_init.php';

if ($_SERVER['REQUEST_METHOD'] === 'POST') {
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

	// Role gate: deleting packages is a content-management action
	// (ROLE <= 2, matching package creation).
	$result = api_query($db, "select u.ROLE from USERS u join SESSION s on s.ID = u.ID where s.SID = '$sid' and u.ENABLED = 1");
	$role = mysqli_fetch_assoc($result);
	if ($role === null || (int)$role['ROLE'] > 2) {
		json_error('Insufficient role for package deletion', 403);
	}

	// The package ids: positive integers, deduplicated, capped.
	$body = json_decode(file_get_contents('php://input'), true);
	$ids = [];
	foreach ((array)($body['ids'] ?? []) as $i) {
		$i = is_int($i) ? (string)$i : $i;
		if (is_string($i) && preg_match('/^[1-9][0-9]{0,9}$/', $i) && !in_array((int)$i, $ids, true)) {
			$ids[] = (int)$i;
		}
	}
	if (count($ids) === 0) {
		json_error('No valid package ids', 400);
	}
	if (count($ids) > 100) {
		json_error('Too many packages: at most 100 per request', 400);
	}

	// Which of the named packages still exist (an id that vanished between
	// the page render and the click is reported, not an error).
	$in = implode(',', $ids);
	$result = api_query($db, "select ID,NAME from PACKAGES where ID in ($in)", 'CONTENT');
	$existing = [];
	while ($row = mysqli_fetch_assoc($result)) {
		$existing[(int)$row['ID']] = $row['NAME'];
	}
	$notfound = array_values(array_diff($ids, array_keys($existing)));

	// The running-action gate, per package: a deploy command (ACTION =
	// 'deploy', DATA.pkgid = the package) keeps the package in use while it
	// has not reached a terminal state. PENDING (queued) and SENT
	// (published, awaiting the client's ack - republished past its
	// deadline) are in flight by definition. ACKED (the client took the
	// command) is in flight until every one of the command's P2PTRANSFERS
	// rows is terminal (DONE/FAILED/TIMEDOUT) - and while no report has
	// landed at all, since the client acked a deploy whose transfer has
	// not finished. TIMEDOUT/EXPIRED commands are terminal and never
	// block. (Scheduled actions derive from the repeat schedule when that
	// feature lands; today every action is an outbox command.)
	$blocked = [];
	$deletable = [];
	foreach ($existing as $id => $name) {
		$result = api_query($db, "select QID,STATUS from COMMANDS where ACTION = 'deploy' and cast(JSON_EXTRACT(DATA, '$.pkgid') as signed) = $id and STATUS in ('PENDING','SENT','ACKED')", 'CLIENTS');
		$inflight = false;
		while ($cmd = mysqli_fetch_assoc($result)) {
			if ($cmd['STATUS'] !== 'ACKED') {
				$inflight = true;
				break;
			}
			$eg_qid = mysqli_real_escape_string($db, $cmd['QID']);
			$result2 = api_query($db, "select STATE from P2PTRANSFERS where AID = '$eg_qid'", 'CLIENTS');
			$states = [];
			while ($t = mysqli_fetch_assoc($result2)) {
				$states[] = $t['STATE'];
			}
			if (count($states) === 0 || count(array_diff($states, ['DONE', 'FAILED', 'TIMEDOUT'])) > 0) {
				$inflight = true;
				break;
			}
		}
		if ($inflight) {
			$blocked[] = ['id' => $id, 'name' => $name, 'reason' => 'assigned to a running action'];
		} else {
			$deletable[] = $id;
		}
	}

	// Delete the unblocked packages in one transaction: the attachments and
	// the package row, then - for every file the deleted packages carried -
	// the catalog row when no surviving PKGFILES reference remains (the
	// re-check in the delete keeps a file shared with a package that was
	// not selected), the file's P2P holder rows (the file is gone from the
	// catalog, so no endpoint holding it is a source candidate any more),
	// and the blob after the commit (the SHA256 is the blob's only name).
	$deleted = [];
	$blobs = [];
	if (count($deletable) > 0) {
		mysqli_select_db($db, 'CONTENT') or json_error('Unable to access database.', 500);
		mysqli_begin_transaction($db);
		try {
			$fileids = [];
			foreach ($deletable as $id) {
				$result = mysqli_query($db, "select distinct FILEID from PKGFILES where PKGID = $id");
				while ($f = mysqli_fetch_assoc($result)) {
					$fileids[(int)$f['FILEID']] = true;
				}
				mysqli_query($db, "delete from PKGFILES where PKGID = $id");
				mysqli_query($db, "delete from PACKAGES where ID = $id");
				$deleted[] = ['id' => $id, 'name' => $existing[$id]];
			}
			foreach (array_keys($fileids) as $fid) {
				$result = mysqli_query($db, "select SHA256 from FILES where ID = $fid");
				$frow = $result ? mysqli_fetch_assoc($result) : null;
				if ($frow === null) {
					continue;
				}
				mysqli_query($db, "delete from FILES where ID = $fid and not exists (select 1 from PKGFILES where FILEID = $fid)");
				if (mysqli_affected_rows($db) === 1) {
					mysqli_query($db, "delete from PKGHOLDERS where FILEID = $fid");
					$blobs[] = $frow['SHA256'];
				}
			}
			mysqli_commit($db);
		} catch (mysqli_sql_exception $e) {
			mysqli_rollback($db);
			json_error('Query failed: ' . mysqli_error($db), 500);
		}
	}

	// The content root is the install root's content/ directory (the
	// console serves from <install root>/console/html). LUMINUM_CONTENT_ROOT
	// overrides it for tests.
	$contentRoot = getenv('LUMINUM_CONTENT_ROOT');
	if ($contentRoot === false || $contentRoot === '') {
		$contentRoot = __DIR__ . '/../../../content';
	}
	$filesDeleted = 0;
	foreach ($blobs as $sha) {
		$blob = "$contentRoot/files/" . substr($sha, 0, 2) . "/" . substr($sha, 2, 2) . "/" . $sha;
		if (@unlink($blob)) {
			$filesDeleted++;
		}
	}

	json_out([
		'ok' => true,
		'deleted' => $deleted,
		'blocked' => $blocked,
		'notfound' => $notfound,
		'files' => $filesDeleted,
	]);
}

if ($_SERVER['REQUEST_METHOD'] !== 'GET') {
	json_error('Method not allowed', 405);
}

$start = microtime(true);
$result = api_query($db, "select ID,NAME,DESCRIPTION from PACKAGES order by NAME", 'CONTENT');
$pkgs = [];
while ($row = mysqli_fetch_assoc($result)) {
	$pkgs[] = ['id' => (int)$row['ID'], 'name' => $row['NAME'], 'description' => $row['DESCRIPTION'], 'os' => []];
}

// The OSes each package has files for (PKGFILES, distinct OS per package).
if (count($pkgs) > 0) {
	$ids = implode(',', array_map('intval', array_column($pkgs, 'id')));
	$result = api_query($db, "select PKGID, OS from PKGFILES where PKGID in ($ids) group by PKGID, OS order by OS", 'CONTENT');
	$osmap = [];
	while ($row = mysqli_fetch_assoc($result)) {
		$osmap[(int)$row['PKGID']][] = $row['OS'];
	}
	foreach ($pkgs as &$p) {
		$p['os'] = isset($osmap[$p['id']]) ? $osmap[$p['id']] : [];
	}
	unset($p);
}
$end = microtime(true);

json_out([
	'count' => count($pkgs),
	'query_ms' => number_format($end - $start, 2, '.', ''),
	'packages' => $pkgs,
]);
