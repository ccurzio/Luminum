<?php
//
// Action history endpoint. Returns the recent deploy actions (COMMANDS where
// ACTION = 'deploy') for the console's Action History page, with the rows of
// one action grouped together: a console deploy to several endpoints fans
// out to one COMMANDS row per endpoint, all stamped with the same BATCH
// (the shared action id; a deploy without one is its own action, keyed by
// its QID), and the broker's P2P re-route (docs/p2p.md 7.2) enqueues a
// replacement deploy under a fresh QID that names the original in
// DATA.parent and inherits the parent's BATCH - so an action is every
// command sharing its action id, and each re-route chain within it is one
// endpoint's attempts.
//
// Each action carries its target endpoints (UID, hostname - one per
// re-route chain), package (pkgid, name), the issuing operator (the
// enqueuing console user, COMMANDS.USERID resolved through AUTH.USERS),
// the type (Ad-Hoc - Scheduled and Recurring light up with the repeat
// schedule), the start (the first enqueued command's CREATED) and end
// (the last terminal transfer) dates, the last modification (the newest
// transfer report), the serving source of the final transfer (SRCUID - 0
// is the server), and the re-route count.
//
// Every endpoint carries its derived status, folded from the per-file
// P2PTRANSFERS rows (the rows the broker folds from the client's
// p2p_progress reports and closes to DONE/FAILED/TIMEDOUT on the terminal
// reports and the sweep; for each file the most recent attempt in the
// endpoint's chain wins): no rows yet is Waiting, any FAILED is Failed,
// any TIMEDOUT is Expired, any FETCHING is Downloading, any VERIFYING is
// Running, all DONE is Completed. The action's own status is derived from
// the endpoint statuses: New (every command still PENDING - nothing
// published), Closed (every endpoint terminal), Open otherwise. The
// history list additionally carries the legacy five-state status (DONE /
// FAILED / TIMEDOUT / IN PROGRESS / PENDING) for the Action History table.
//
// With an optional ?action= parameter (an action id - the BATCH, or any
// member command's QID) the response carries only that action. The Action
// History page's "Get Info" button opens the action info details page on
// this narrowed response.
//
require_once __DIR__ . '/_init.php';

if ($_SERVER['REQUEST_METHOD'] !== 'GET') {
	json_error('Method not allowed', 405);
}

$only = (isset($_GET['action']) && is_string($_GET['action']) && $_GET['action'] !== '') ? $_GET['action'] : '';
if ($only !== '' && !preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i', $only)) {
	$only = ''; // a malformed id is treated as no filter (the full list)
}

$start = microtime(true);
// The latest deploy commands, newest first. The limit is generous so an
// action (every endpoint + every re-route) stays together; the actions are
// capped below.
$result = api_query($db, "select ID,QID,BATCH,USERID,TARGET,DATA,STATUS,CREATED,UNIX_TIMESTAMP(CREATED) as CREATED_TS from COMMANDS where ACTION = 'deploy' order by ID desc limit 200", 'CLIENTS');

$commands = [];
$by_qid = [];
while ($row = mysqli_fetch_assoc($result)) {
	$row['ID'] = (int)$row['ID'];
	$row['batch'] = (is_string($row['BATCH']) && $row['BATCH'] !== '') ? $row['BATCH'] : null;
	$row['userid'] = ($row['USERID'] !== null && $row['USERID'] !== '') ? (int)$row['USERID'] : null;
	$dd = json_decode(is_string($row['DATA']) ? $row['DATA'] : '', true);
	$dd = is_array($dd) ? $dd : [];
	$row['pkgid'] = (isset($dd['pkgid']) && is_numeric($dd['pkgid'])) ? (int)$dd['pkgid'] : null;
	$row['parent'] = (isset($dd['parent']) && is_string($dd['parent']) && $dd['parent'] !== '') ? $dd['parent'] : null;
	// The action's own name and description (the Deploy Action screen's
	// fields, carried in the command's DATA): null for deploys enqueued
	// without them (the legacy shape).
	$row['name'] = (isset($dd['name']) && is_string($dd['name']) && $dd['name'] !== '') ? $dd['name'] : null;
	$row['description'] = (isset($dd['description']) && is_string($dd['description']) && $dd['description'] !== '') ? $dd['description'] : null;
	$commands[] = $row;
	$by_qid[$row['QID']] = $row;
}

// Group the commands into re-route chains keyed by the chain root's QID. A
// command's root is its DATA.parent when that QID is in the window (the
// broker propagates the root through the chain); otherwise the command is
// its own root. Each chain is one endpoint's attempts at the deploy.
$chains = [];
foreach ($commands as $row) {
	$root = ($row['parent'] !== null && isset($by_qid[$row['parent']])) ? $row['parent'] : $row['QID'];
	$chains[$root][] = $row;
}

// Group the chains into actions keyed by the action id: the chain root's
// BATCH when the console stamped one (a fan-out), else the root's QID (a
// single-endpoint deploy, the legacy shape).
$actions = [];
foreach ($chains as $root_qid => $chain) {
	$root_cmd = $by_qid[$root_qid];
	$aid = $root_cmd['batch'] !== null ? $root_cmd['batch'] : $root_qid;
	$actions[$aid][] = $chain;
}

// The actions, newest first (by the newest command in the action), capped
// at 50.
$aid_list = array_keys($actions);
usort($aid_list, function ($a, $b) use ($actions) {
	$ma = max(array_map(function ($c) { return max(array_map('intval', array_column($c, 'ID'))); }, $actions[$a]));
	$mb = max(array_map(function ($c) { return max(array_map('intval', array_column($c, 'ID'))); }, $actions[$b]));
	return $mb <=> $ma;
});
$aid_list = array_slice($aid_list, 0, 50);

// An optional ?action= narrows the response to the single action named: by
// its action id, or by any member command's QID (the action info details
// page). An unknown id yields an empty action list.
if ($only !== '') {
	$found = null;
	foreach ($aid_list as $aid) {
		if ($aid === $only) { $found = $aid; break; }
		foreach ($actions[$aid] as $chain) {
			foreach ($chain as $row) {
				if ($row['QID'] === $only) { $found = $aid; break 3; }
			}
		}
	}
	$aid_list = ($found !== null) ? [$found] : [];
}

// Collect the lookups: the endpoint UIDs, the package ids, the issuer user
// ids, and every QID in the shown actions (the P2PTRANSFERS aids).
$uids = [];
$pkgids = [];
$userids = [];
$aids = [];
foreach ($aid_list as $aid) {
	foreach ($actions[$aid] as $chain) {
		foreach ($chain as $row) {
			$uids[] = (int)$row['TARGET'];
			if ($row['pkgid'] !== null) { $pkgids[] = $row['pkgid']; }
			if ($row['userid'] !== null) { $userids[] = $row['userid']; }
			$aids[] = $row['QID'];
		}
	}
}
$uids = array_values(array_unique(array_filter($uids, function ($u) { return $u > 0; })));
$pkgids = array_values(array_unique(array_filter($pkgids, function ($p) { return $p > 0; })));
$userids = array_values(array_unique(array_filter($userids, function ($u) { return $u > 0; })));
$aids = array_values(array_unique($aids));

// The transfer rows for every aid in the shown actions, grouped by aid. The
// aids come from the COMMANDS query above (trusted), so they are quoted
// directly.
$transfers = [];
if (count($aids) > 0) {
	$in = "'" . implode("','", $aids) . "'";
	$result = api_query($db, "select AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,ERR,UNIX_TIMESTAMP(TS) as TS_EPOCH from P2PTRANSFERS where AID in ($in) order by TS", 'CLIENTS');
	while ($trow = mysqli_fetch_assoc($result)) {
		$transfers[$trow['AID']][] = [
			'uid' => (int)$trow['UID'],
			'fileid' => (int)$trow['FILEID'],
			'state' => $trow['STATE'],
			'received' => (int)$trow['RECEIVED'],
			'total' => (int)$trow['TOTAL'],
			'srcuid' => $trow['SRCUID'] !== null ? (int)$trow['SRCUID'] : null,
			'err' => $trow['ERR'],
			'ts' => (int)$trow['TS_EPOCH'],
		];
	}
}

// Hostnames, package names, and issuer names (batched lookups).
$hostnames = [];
if (count($uids) > 0) {
	$in = implode(',', array_map('intval', $uids));
	$result = api_query($db, "select ID,HOSTNAME from STATUS where ID in ($in)", 'CLIENTS');
	while ($hrow = mysqli_fetch_assoc($result)) {
		$hostnames[(int)$hrow['ID']] = $hrow['HOSTNAME'];
	}
}
$packages = [];
if (count($pkgids) > 0) {
	$in = implode(',', array_map('intval', $pkgids));
	$result = api_query($db, "select ID,NAME from PACKAGES where ID in ($in)", 'CONTENT');
	while ($prow = mysqli_fetch_assoc($result)) {
		$packages[(int)$prow['ID']] = $prow['NAME'];
	}
}
$users = [];
if (count($userids) > 0) {
	$in = implode(',', array_map('intval', $userids));
	$result = api_query($db, "select ID,USERNAME from USERS where ID in ($in)", 'AUTH');
	while ($urow = mysqli_fetch_assoc($result)) {
		$users[(int)$urow['ID']] = $urow['USERNAME'];
	}
}

// An endpoint's status, folded from its per-file current states (no rows
// yet is Waiting; a terminal failure beats an in-flight stage; all DONE is
// Completed).
function actionhistory_endpoint_status(array $files) {
	if (count($files) === 0) { return 'Waiting'; }
	$states = array_map(function ($t) { return $t['state']; }, $files);
	if (in_array('FAILED', $states, true)) { return 'Failed'; }
	if (in_array('TIMEDOUT', $states, true)) { return 'Expired'; }
	if (in_array('FETCHING', $states, true)) { return 'Downloading'; }
	if (in_array('VERIFYING', $states, true)) { return 'Running'; }
	if (count(array_diff($states, ['DONE'])) === 0) { return 'Completed'; }
	return 'Waiting';
}

// Build the action rows.
$out = [];
foreach ($aid_list as $aid) {
	$chains = $actions[$aid];
	// Every command in the action, oldest first.
	$all = [];
	foreach ($chains as $chain) { $all = array_merge($all, $chain); }
	usort($all, function ($a, $b) { return $a['ID'] <=> $b['ID']; });
	$first = $all[0];

	// Per endpoint (one per chain): the per-file current status (for each
	// file the most recent attempt in the chain wins) and the derived
	// endpoint status.
	$endpointlist = [];
	foreach ($chains as $chain) {
		usort($chain, function ($a, $b) { return $a['ID'] <=> $b['ID']; });
		$root_cmd = $chain[0];
		$files = [];
		foreach ($chain as $row) {
			foreach ((isset($transfers[$row['QID']]) ? $transfers[$row['QID']] : []) as $t) {
				$files[$t['fileid']] = $t; // later (newer) commands overwrite
			}
		}
		$euid = (int)$root_cmd['TARGET'];
		$endpointlist[] = [
			'uid' => $euid,
			'hostname' => isset($hostnames[$euid]) ? $hostnames[$euid] : ('client ' . $euid),
			'status' => actionhistory_endpoint_status(array_values($files)),
		];
	}

	// The action's statuses, derived from the endpoint statuses. New means
	// nothing has happened yet: every command still PENDING and no transfer
	// report landed (a report implies the command was published).
	$estates = array_map(function ($e) { return $e['status']; }, $endpointlist);
	$all_terminal = count(array_diff($estates, ['Completed', 'Failed', 'Expired'])) === 0;
	$all_pending = count(array_filter($all, function ($r) { return $r['STATUS'] !== 'PENDING'; })) === 0;
	$no_reports = count(array_filter($all, function ($r) use ($transfers) { return isset($transfers[$r['QID']]); })) === 0;
	if ($all_terminal) { $actionstatus = 'Closed'; }
	elseif ($all_pending && $no_reports) { $actionstatus = 'New'; }
	else { $actionstatus = 'Open'; }
	if (in_array('Failed', $estates, true)) { $status = 'FAILED'; }
	elseif (in_array('Expired', $estates, true)) { $status = 'TIMEDOUT'; }
	elseif (count(array_intersect($estates, ['Downloading', 'Running'])) > 0) { $status = 'IN PROGRESS'; }
	elseif (count(array_diff($estates, ['Completed'])) === 0) { $status = 'DONE'; }
	elseif (count(array_diff($estates, ['Waiting'])) === 0) { $status = 'PENDING'; }
	else { $status = 'IN PROGRESS'; } // a mix of terminal and not-yet-started endpoints

	// The end date (the last terminal transfer), the last modification (the
	// newest transfer report), and the serving source of the final transfer.
	$lastmod = 0;
	$source = null;
	$latest_terminal_ts = 0;
	foreach ($all as $row) {
		foreach ((isset($transfers[$row['QID']]) ? $transfers[$row['QID']] : []) as $t) {
			if ($t['ts'] > 0 && $t['ts'] > $lastmod) { $lastmod = $t['ts']; }
			if (in_array($t['state'], ['DONE', 'FAILED', 'TIMEDOUT'], true)) {
				if ($t['ts'] > $latest_terminal_ts) {
					$latest_terminal_ts = $t['ts'];
					$source = $t['srcuid'];
				}
			}
		}
	}
	$ended = ($latest_terminal_ts > 0) ? $latest_terminal_ts : null;

	$uid = count($endpointlist) === 1 ? $endpointlist[0]['uid'] : null;
	$hostname = count($endpointlist) === 1 ? $endpointlist[0]['hostname'] : (count($endpointlist) . ' endpoints');
	$pkgid = $first['pkgid'];
	$userid = $first['userid'];
	$out[] = [
		'action' => $aid,
		'command' => $first['ID'],
		'uid' => $uid,
		'hostname' => $hostname,
		'endpoints' => count($endpointlist),
		'pkgid' => $pkgid,
		'package' => ($pkgid !== null && isset($packages[$pkgid])) ? $packages[$pkgid] : ($pkgid !== null ? ('Package ' . $pkgid) : null),
		'status' => $status,
		'actionstatus' => $actionstatus,
		'issuer' => ($userid !== null && isset($users[$userid])) ? $users[$userid] : null,
		// The action's type (the Action History table's Type column): every
		// deploy enqueued from the console is Ad-Hoc; Scheduled and Recurring
		// derive from the repeat schedule (interval) when that feature lands.
		'type' => 'Ad-Hoc',
		// The action's own name and description (the Deploy Action
		// screen's fields, carried in the enqueuing command's DATA): null
		// for deploys enqueued without them. The interval (the action's
		// repeat schedule) and the distribution still have no backing data
		// until the repeat schedule lands.
		'name' => $first['name'],
		'interval' => null,
		'distribute' => null,
		'description' => $first['description'],
		'created_ts' => (int)$first['CREATED_TS'],
		'created' => date('Y-m-d H:i', (int)$first['CREATED_TS']),
		'ended_ts' => $ended,
		'ended' => ($ended !== null) ? date('Y-m-d H:i', $ended) : null,
		'lastmod_ts' => $lastmod,
		'lastmod' => ($lastmod > 0) ? date('Y-m-d H:i', $lastmod) : null,
		'source' => $source,
		'reroutes' => count($all) - count($chains),
		'endpointlist' => $endpointlist,
	];
}
$end = microtime(true);

// server_ts (the server clock, epoch seconds) lets the Action Info page's
// completion clock read the server time instead of the client's - the
// clock's anchors (created_ts, ended_ts) are server timestamps, so the
// client clock's skew would drift the reading.
json_out([
	'count' => count($out),
	'query_ms' => number_format($end - $start, 2, '.', ''),
	'server_ts' => time(),
	'actions' => $out,
]);
