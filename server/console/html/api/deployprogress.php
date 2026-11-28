<?php
//
// Deploy progress endpoint. Returns the recent deploy commands (COMMANDS
// where ACTION = 'deploy', newest first, latest 50) with their live transfer
// progress - one row per (deploy, endpoint, file) from CLIENTS.P2PTRANSFERS,
// folded in by the broker's MQTT worker from the client's throttled
// p2p_progress reports and closed to DONE/FAILED/TIMEDOUT by the terminal
// reports and the sweep - for the console's Deploy Status page. Each deploy
// carries its target (UID, hostname), package (pkgid, name), status, the
// deadline (the clock's stop condition), the re-route parent (the root
// deploy's QID, so the history groups the chain under the original), and the
// per-file progress (STATE, RECEIVED/TOTAL, the current source SRCUID - 0 is
// the server - and ERR).
//
// With an optional ?aid= parameter (the deploy command's QID - the grant's
// aid, the value /api/commands.php returns when the deploy is submitted) the
// response carries only that deploy.
//
require_once __DIR__ . '/_init.php';

if ($_SERVER['REQUEST_METHOD'] !== 'GET') {
	json_error('Method not allowed', 405);
}

$onlyaid = '';
if (isset($_GET['aid']) && is_string($_GET['aid']) && $_GET['aid'] !== '') {
	$onlyaid = mysqli_real_escape_string($db, $_GET['aid']);
}

$start = microtime(true);
$sql = "select ID,QID,TARGET,DATA,STATUS,CREATED,UNIX_TIMESTAMP(CREATED) as CREATED_TS,UNIX_TIMESTAMP(DEADLINE) as DEADLINE_TS from COMMANDS where ACTION = 'deploy'";
if ($onlyaid !== '') { $sql .= " and QID = '$onlyaid'"; }
$sql .= " order by ID desc limit 50";
$result = api_query($db, $sql, 'CLIENTS');

$deploys = [];
$uids = [];
$pkgids = [];
$ails = [];
while ($row = mysqli_fetch_assoc($result)) {
	$deploys[] = $row;
	$ails[] = $row['QID'];
	$uid = (int)$row['TARGET'];
	if ($uid > 0 && !in_array($uid, $uids, true)) { $uids[] = $uid; }
	$dd = json_decode(is_string($row['DATA']) ? $row['DATA'] : '', true);
	if (is_array($dd) && isset($dd['pkgid']) && is_numeric($dd['pkgid']) && (int)$dd['pkgid'] > 0) {
		$pid = (int)$dd['pkgid'];
		if (!in_array($pid, $pkgids, true)) { $pkgids[] = $pid; }
	}
}

// Hostnames and package names (batched lookups - the 50-deploy listing
// repeats targets and packages).
$hostnames = [];
if (count($uids) > 0) {
	$in = implode(',', $uids);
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

// The per-file progress rows, grouped by aid. The aids come from the COMMANDS
// query above (trusted), so they are quoted directly.
$progress = [];
if (count($ails) > 0) {
	$in = "'" . implode("','", $ails) . "'";
	$result = api_query($db, "select t.AID, t.UID, t.FILEID, t.STATE, t.RECEIVED, t.TOTAL, t.SRCUID, t.ERR, f.NAME as FILENAME from P2PTRANSFERS t left join CONTENT.FILES f on f.ID = t.FILEID where t.AID in ($in) order by t.UID, t.FILEID", 'CLIENTS');
	while ($trow = mysqli_fetch_assoc($result)) {
		$progress[$trow['AID']][] = [
			'fileid' => (int)$trow['FILEID'],
			'name' => $trow['FILENAME'] !== null ? $trow['FILENAME'] : ('File ' . $trow['FILEID']),
			'state' => $trow['STATE'],
			'received' => (int)$trow['RECEIVED'],
			'total' => (int)$trow['TOTAL'],
			'srcuid' => $trow['SRCUID'] !== null ? (int)$trow['SRCUID'] : null,
			'err' => $trow['ERR'],
		];
	}
}

$out = [];
foreach ($deploys as $row) {
	$aid = $row['QID'];
	$uid = (int)$row['TARGET'];
	$dd = json_decode(is_string($row['DATA']) ? $row['DATA'] : '', true);
	$dd = is_array($dd) ? $dd : [];
	$pkgid = (isset($dd['pkgid']) && is_numeric($dd['pkgid'])) ? (int)$dd['pkgid'] : null;
	$out[] = [
		'command' => (int)$row['ID'],
		'aid' => $aid,
		'uid' => $uid,
		'hostname' => isset($hostnames[$uid]) ? $hostnames[$uid] : ('client ' . $uid),
		'pkgid' => $pkgid,
		'package' => ($pkgid !== null && isset($packages[$pkgid])) ? $packages[$pkgid] : ($pkgid !== null ? ('Package ' . $pkgid) : null),
		'status' => $row['STATUS'],
		'created_ts' => (int)$row['CREATED_TS'],
		'deadline_ts' => $row['DEADLINE_TS'] !== null ? (int)$row['DEADLINE_TS'] : null,
		'parent' => (isset($dd['parent']) && is_string($dd['parent']) && $dd['parent'] !== '') ? $dd['parent'] : null,
		'files' => isset($progress[$aid]) ? $progress[$aid] : [],
	];
}
$end = microtime(true);

json_out([
	'count' => count($out),
	'query_ms' => number_format($end - $start, 2, '.', ''),
	'deploys' => $out,
]);
