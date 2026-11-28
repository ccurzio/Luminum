<?php
//
// Package listing endpoint. Returns the package catalog (CONTENT.PACKAGES)
// as JSON for the console's deploy dialog, with the OS each package has
// files for (CONTENT.PKGFILES, distinct OS) - the authoritative
// deployable-OS list (the PACKAGES MAC/LIN/WIN flags are not consulted: a
// package is deployable to an OS exactly when it carries files for it, which
// is what the deploy API and the broker's grant minting check).
//
require_once __DIR__ . '/_init.php';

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
