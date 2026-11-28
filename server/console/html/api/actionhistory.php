<?php
//
// Action history endpoint. Returns the recent deploy actions (COMMANDS where
// ACTION = 'deploy') for the console's Action History page, with each
// re-route chain grouped under the original deploy: the broker's P2P re-route
// (docs/p2p.md 7.2) enqueues a replacement deploy under a fresh QID and
// records the root deploy's QID in the replacement's DATA.parent, so a chain
// is the root command plus every command whose DATA.parent names it. The
// per-endpoint transfer status comes from CLIENTS.P2PTRANSFERS (the rows the
// broker folds from the client's p2p_progress reports and closes to
// DONE/FAILED/TIMEDOUT on the terminal reports and the sweep): for each file
// the most recent attempt in the chain wins, and the action's overall status
// is derived from those.
//
// Each action carries its target (UID, hostname), package (pkgid, name), the
// issuing operator (the command's SID resolved through AUTH.SESSION/USERS),
// the start (CREATED) and end (the last terminal transfer) dates, the last
// modification (the newest transfer report), the serving source of the final
// transfer (SRCUID - 0 is the server), the re-route count, and the per-file
// transfer status (STATE, RECEIVED/TOTAL, the current source, and ERR).
//
require_once __DIR__ . '/_init.php';

if ($_SERVER['REQUEST_METHOD'] !== 'GET') {
	json_error('Method not allowed', 405);
}

$start = microtime(true);
// The latest deploy commands, newest first. The limit is generous so a
// re-route chain (root + replacements) stays together; the roots are capped
// below.
$result = api_query($db, "select ID,QID,SID,TARGET,DATA,STATUS,CREATED,UNIX_TIMESTAMP(CREATED) as CREATED_TS from COMMANDS where ACTION = 'deploy' order by ID desc limit 200", 'CLIENTS');

$commands = [];
$by_qid = [];
while ($row = mysqli_fetch_assoc($result)) {
	$row['ID'] = (int)$row['ID'];
	$dd = json_decode(is_string($row['DATA']) ? $row['DATA'] : '', true);
	$dd = is_array($dd) ? $dd : [];
	$row['pkgid'] = (isset($dd['pkgid']) && is_numeric($dd['pkgid'])) ? (int)$dd['pkgid'] : null;
	$row['parent'] = (isset($dd['parent']) && is_string($dd['parent']) && $dd['parent'] !== '') ? $dd['parent'] : null;
	$commands[] = $row;
	$by_qid[$row['QID']] = $row;
}

// Group the commands into re-route chains keyed by the root deploy's QID. A
// command's root is its DATA.parent when that QID is in the window (the
// broker propagates the root through the chain); otherwise the command is its
// own root.
$roots = [];
foreach ($commands as $row) {
	$root = ($row['parent'] !== null && isset($by_qid[$row['parent']])) ? $row['parent'] : $row['QID'];
	$roots[$root][] = $row;
}

// The root actions, newest first, capped at 50.
$root_qids = array_keys($roots);
usort($root_qids, function ($a, $b) use ($by_qid, $roots) {
	$ia = isset($by_qid[$a]) ? $by_qid[$a]['ID'] : (min(array_map('intval', array_column($roots[$a], 'ID'))));
	$ib = isset($by_qid[$b]) ? $by_qid[$b]['ID'] : (min(array_map('intval', array_column($roots[$b], 'ID'))));
	return $ib <=> $ia;
});
$root_qids = array_slice($root_qids, 0, 50);

// Collect the lookups: the target UIDs, the package ids, and every QID in the
// shown chains (the P2PTRANSFERS aids).
$uids = [];
$pkgids = [];
$aids = [];
foreach ($root_qids as $rqid) {
	foreach ($roots[$rqid] as $row) {
		$uids[] = (int)$row['TARGET'];
		if ($row['pkgid'] !== null) { $pkgids[] = $row['pkgid']; }
		$aids[] = $row['QID'];
	}
}
$uids = array_values(array_unique(array_filter($uids, function ($u) { return $u > 0; })));
$pkgids = array_values(array_unique(array_filter($pkgids, function ($p) { return $p > 0; })));
$aids = array_values(array_unique($aids));

// Hostnames and package names (batched lookups).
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

// The transfer rows for every aid in the shown chains, grouped by aid then
// file. The aids come from the COMMANDS query above (trusted), so they are
// quoted directly.
$transfers = [];
if (count($aids) > 0) {
	$in = "'" . implode("','", $aids) . "'";
	$result = api_query($db, "select AID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,ERR,UNIX_TIMESTAMP(TS) as TS_EPOCH from P2PTRANSFERS where AID in ($in) order by TS", 'CLIENTS');
	while ($trow = mysqli_fetch_assoc($result)) {
		$transfers[$trow['AID']][] = [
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

// The file names (batched lookup over the file ids that appear in the shown
// chains).
$fileids = [];
foreach ($aids as $aid) {
	foreach ((isset($transfers[$aid]) ? $transfers[$aid] : []) as $t) {
		$fileids[] = $t['fileid'];
	}
}
$fileids = array_values(array_unique(array_filter($fileids, function ($f) { return $f > 0; })));
$filenames = [];
if (count($fileids) > 0) {
	$in = implode(',', array_map('intval', $fileids));
	$result = api_query($db, "select ID,NAME from FILES where ID in ($in)", 'CONTENT');
	while ($frow = mysqli_fetch_assoc($result)) {
		$filenames[(int)$frow['ID']] = $frow['NAME'];
	}
}

// Build the action rows.
$out = [];
foreach ($root_qids as $rqid) {
	$chain = $roots[$rqid];
	// The root command: the chain member whose QID is the root, else the
	// oldest (smallest ID) member.
	$root_cmd = null;
	foreach ($chain as $row) {
		if ($row['QID'] === $rqid) { $root_cmd = $row; break; }
	}
	if ($root_cmd === null) {
		usort($chain, function ($a, $b) { return $a['ID'] <=> $b['ID']; });
		$root_cmd = $chain[0];
	}
	// The chain's commands, oldest first (the re-route order).
	$ordered = $chain;
	usort($ordered, function ($a, $b) { return $a['ID'] <=> $b['ID']; });

	// Per-file current status: for each file, the most recent attempt in the
	// chain (the newest command that has a transfer row for the file).
	$files = [];
	foreach ($ordered as $row) {
		foreach ((isset($transfers[$row['QID']]) ? $transfers[$row['QID']] : []) as $t) {
			$files[$t['fileid']] = $t; // later (newer) commands overwrite
		}
	}
	// The overall status, the end date, the last modification, and the serving
	// source of the final transfer.
	$states = array_map(function ($t) { return $t['state']; }, $files);
	$any_inflight = (bool)array_intersect($states, ['FETCHING', 'VERIFYING']);
	$any_failed = in_array('FAILED', $states, true);
	$any_timedout = in_array('TIMEDOUT', $states, true);
	$all_done = (count($files) > 0) && (count(array_diff($states, ['DONE'])) === 0);
	if (count($files) === 0 && $root_cmd['STATUS'] === 'PENDING') {
		$status = 'PENDING';
	} elseif ($any_inflight) {
		$status = 'IN PROGRESS';
	} elseif ($any_failed) {
		$status = 'FAILED';
	} elseif ($any_timedout) {
		$status = 'TIMEDOUT';
	} elseif ($all_done) {
		$status = 'DONE';
	} else {
		$status = $root_cmd['STATUS'];
	}
	$ended = null;
	$lastmod = null;
	$source = null;
	$latest_terminal_ts = 0;
	foreach ($ordered as $row) {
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
	$uid = (int)$root_cmd['TARGET'];
	$pkgid = $root_cmd['pkgid'];
	$out[] = [
		'command' => $root_cmd['ID'],
		'qid' => $rqid,
		'uid' => $uid,
		'hostname' => isset($hostnames[$uid]) ? $hostnames[$uid] : ('client ' . $uid),
		'pkgid' => $pkgid,
		'package' => ($pkgid !== null && isset($packages[$pkgid])) ? $packages[$pkgid] : ($pkgid !== null ? ('Package ' . $pkgid) : null),
		'status' => $status,
		'created_ts' => (int)$root_cmd['CREATED_TS'],
		'created' => date('Y-m-d H:i', (int)$root_cmd['CREATED_TS']),
		'ended_ts' => $ended,
		'ended' => ($ended !== null) ? date('Y-m-d H:i', $ended) : null,
		'lastmod_ts' => $lastmod,
		'lastmod' => ($lastmod !== null) ? date('Y-m-d H:i', $lastmod) : null,
		'source' => $source,
		'reroutes' => count($chain) - 1,
		'files' => array_values($files),
	];
}
$end = microtime(true);

json_out([
	'count' => count($out),
	'query_ms' => number_format($end - $start, 2, '.', ''),
	'actions' => $out,
]);
