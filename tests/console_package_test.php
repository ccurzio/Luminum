<?php
//
// console_package_test.php - offline test harness for the package create
// form helpers in server/console/html/admin/packagemap.php.
//
// Usage: php tests/console_package_test.php
// Exit code: 0 if all checks pass, 1 otherwise.

require_once __DIR__ . '/../server/console/html/admin/packagemap.php';

$failures = 0;
function ok($name, $cond, $detail = null) {
    global $failures;
    if ($cond) {
        echo "ok   - $name\n";
    } else {
        $failures++;
        echo "FAIL - $name" . ($detail !== null ? " ($detail)" : "") . "\n";
    }
}

// A minimal valid POST: Linux only, one file, default command.
function base_post() {
    return [
        'pkgname' => 'Test Package',
        'pkgdesc' => 'A package created by the offline test',
        'timeout' => '2',
        'tint' => 'min',
        'dtimeout' => '5',
        'ctint' => 'min',
        'contentset' => '1',
        'category' => 'none',
        'leselect' => 'on',
        'lscript' => '/bin/sh ./',
        'lfiles' => ['7'],
    ];
}

// --- happy path -------------------------------------------------------------
$v = luminum_validate_package_create(base_post());
ok('valid POST accepted', $v['ok'] === true, json_encode($v));
$p = $v['package'] ?? [];
ok('name normalized', ($p['NAME'] ?? '') === 'Test Package');
ok('description normalized', ($p['DESCRIPTION'] ?? '') === 'A package created by the offline test');
ok('download timeout is 2M', ($p['DOWNLOADTIMEOUT'] ?? '') === '2M');
ok('completion timeout is 5M', ($p['COMPLETIONTIMEOUT'] ?? '') === '5M');
ok('cset is int 1', ($p['CSET'] ?? null) === 1);
ok('category none is null', array_key_exists('CATEGORY', $p) && $p['CATEGORY'] === null);
ok('linux enabled', ($p['LIN'] ?? null) === 1);
ok('macos disabled', ($p['MAC'] ?? null) === 0);
ok('windows disabled', ($p['WIN'] ?? null) === 0);
ok('linux command stored', ($p['LSCRIPT'] ?? null) === '/bin/sh ./');
ok('macos command null', array_key_exists('MSCRIPT', $p) && $p['MSCRIPT'] === null);
ok('windows command null', array_key_exists('WSCRIPT', $p) && $p['WSCRIPT'] === null);
ok('linux files are the posted ids', ($p['LFILES'] ?? null) === [7]);
ok('macos files empty', ($p['MFILES'] ?? null) === []);
ok('windows files empty', ($p['WFILES'] ?? null) === []);

// --- name -------------------------------------------------------------------
foreach (['', '   ', '-leading', str_repeat('a', 129), 'bad/name', 'bad name?'] as $bad) {
    $p2 = base_post(); $p2['pkgname'] = $bad;
    $v = luminum_validate_package_create($p2);
    ok("name " . var_export($bad, true) . " rejected", $v['ok'] === false && $v['err'] === 'name');
}
$p2 = base_post(); $p2['pkgname'] = 'Ok Name_1.0 -x';
$v = luminum_validate_package_create($p2);
ok('name with letters numbers space underscore dash dot accepted', $v['ok'] === true);

// --- description ------------------------------------------------------------
foreach (['', str_repeat('a', 129)] as $bad) {
    $p2 = base_post(); $p2['pkgdesc'] = $bad;
    $v = luminum_validate_package_create($p2);
    ok("desc " . var_export($bad, true) . " rejected", $v['ok'] === false && $v['err'] === 'desc');
}

// --- timeouts ---------------------------------------------------------------
foreach (['0', '007', '1000', 'abc', ''] as $bad) {
    $p2 = base_post(); $p2['timeout'] = $bad;
    $v = luminum_validate_package_create($p2);
    ok("download timeout '$bad' rejected", $v['ok'] === false && $v['err'] === 'timeout');
    $p2 = base_post(); $p2['dtimeout'] = $bad;
    $v = luminum_validate_package_create($p2);
    ok("completion timeout '$bad' rejected", $v['ok'] === false && $v['err'] === 'timeout');
}
$p2 = base_post(); $p2['tint'] = 'hour';
$v = luminum_validate_package_create($p2);
ok('unknown download unit rejected', $v['ok'] === false && $v['err'] === 'timeout');
$p2 = base_post(); $p2['ctint'] = 'hour';
$v = luminum_validate_package_create($p2);
ok('unknown completion unit rejected', $v['ok'] === false && $v['err'] === 'timeout');
$p2 = base_post(); $p2['timeout'] = '30'; $p2['tint'] = 'sec';
$v = luminum_validate_package_create($p2);
ok('second unit produces 30S', $v['ok'] && $v['package']['DOWNLOADTIMEOUT'] === '30S');

// --- content set / category -------------------------------------------------
foreach (['', '0', 'abc'] as $bad) {
    $p2 = base_post(); $p2['contentset'] = $bad;
    $v = luminum_validate_package_create($p2);
    ok("cset '$bad' rejected", $v['ok'] === false && $v['err'] === 'cset');
}
$p2 = base_post(); $p2['category'] = 'abc';
$v = luminum_validate_package_create($p2);
ok('non-numeric category rejected', $v['ok'] === false && $v['err'] === 'category');
$p2 = base_post(); $p2['category'] = '12';
$v = luminum_validate_package_create($p2);
ok('numeric category stored as int', $v['ok'] && $v['package']['CATEGORY'] === 12);

// --- per-OS state -----------------------------------------------------------
$p2 = base_post(); unset($p2['leselect']);
$v = luminum_validate_package_create($p2);
ok('no OS enabled rejected', $v['ok'] === false && $v['err'] === 'os');
$p2 = base_post(); unset($p2['lfiles']);
$v = luminum_validate_package_create($p2);
ok('enabled OS without files rejected', $v['ok'] === false && $v['err'] === 'os');
$p2 = base_post(); $p2['lfiles'] = ['7', '7', '9'];
$v = luminum_validate_package_create($p2);
ok('duplicate file ids deduplicated', $v['ok'] && $v['package']['LFILES'] === [7, 9]);
foreach (['0', '-1', 'abc', '1.5', str_repeat('9', 11)] as $bad) {
    $p2 = base_post(); $p2['lfiles'] = [$bad];
    $v = luminum_validate_package_create($p2);
    ok("fileid '$bad' rejected", $v['ok'] === false && $v['err'] === 'file');
}
$p2 = base_post(); $p2['lfiles'] = '7'; // single string, not an array
$v = luminum_validate_package_create($p2);
ok('single string file id accepted', $v['ok'] && $v['package']['LFILES'] === [7]);
$p2 = base_post(); $p2['lscript'] = str_repeat('x', LUMINUM_PACKAGE_CMD_MAX + 1);
$v = luminum_validate_package_create($p2);
ok('over-long command rejected', $v['ok'] === false && $v['err'] === 'os');
$p2 = base_post(); $p2['lscript'] = "bad\ncommand";
$v = luminum_validate_package_create($p2);
ok('non-printable command rejected', $v['ok'] === false && $v['err'] === 'os');
$p2 = base_post(); $p2['lscript'] = '';
$v = luminum_validate_package_create($p2);
ok('empty command stored as null', $v['ok'] && $v['package']['LSCRIPT'] === null);

// --- all three OSes ---------------------------------------------------------
$p2 = base_post();
$p2['meselect'] = 'on'; $p2['mscript'] = '/bin/sh ./'; $p2['mfiles'] = ['8'];
$p2['weselect'] = 'on'; $p2['wscript'] = 'cmd.exe .\\'; $p2['wfiles'] = ['9'];
$v = luminum_validate_package_create($p2);
ok('three-OS POST accepted', $v['ok'] === true, json_encode($v));
ok('three-OS flags all set', $v['ok'] && $v['package']['LIN'] === 1 && $v['package']['MAC'] === 1 && $v['package']['WIN'] === 1);
ok('three-OS file lists', $v['ok'] && $v['package']['LFILES'] === [7] && $v['package']['MFILES'] === [8] && $v['package']['WFILES'] === [9]);

// --- luminum_format_bytes ---------------------------------------------------
ok('format_bytes: zero', luminum_format_bytes(0) === '0 B');
ok('format_bytes: bytes', luminum_format_bytes(512) === '512 B');
ok('format_bytes: kb', luminum_format_bytes(54321) === '53 KB');
ok('format_bytes: kb decimal', luminum_format_bytes(1536) === '1.5 KB');
ok('format_bytes: mb', luminum_format_bytes(1048576) === '1 MB');
ok('format_bytes: gb', luminum_format_bytes(1073741824) === '1 GB');

// --- luminum_package_timeout_parts ------------------------------------------
ok('timeout_parts: 2M -> min', luminum_package_timeout_parts('2M') === ['num' => '2', 'unit' => 'min']);
ok('timeout_parts: 30S -> sec', luminum_package_timeout_parts('30S') === ['num' => '30', 'unit' => 'sec']);
ok('timeout_parts: 5M -> min', luminum_package_timeout_parts('5M') === ['num' => '5', 'unit' => 'min']);
ok('timeout_parts: 999M -> min', luminum_package_timeout_parts('999M') === ['num' => '999', 'unit' => 'min']);
ok('timeout_parts: 1S -> sec', luminum_package_timeout_parts('1S') === ['num' => '1', 'unit' => 'sec']);
ok('timeout_parts: 0M rejected', luminum_package_timeout_parts('0M') === null);
ok('timeout_parts: 1000M rejected', luminum_package_timeout_parts('1000M') === null);
ok('timeout_parts: 007M rejected', luminum_package_timeout_parts('007M') === null);
ok('timeout_parts: abc rejected', luminum_package_timeout_parts('abc') === null);
ok('timeout_parts: empty rejected', luminum_package_timeout_parts('') === null);
ok('timeout_parts: null rejected', luminum_package_timeout_parts(null) === null);

// --- error messages ---------------------------------------------------------
foreach (['name', 'desc', 'timeout', 'cset', 'category', 'os', 'file', 'dupname', 'save', 'csrf'] as $code) {
    $msg = luminum_package_error_message($code);
    ok("error message for $code is non-empty", is_string($msg) && $msg !== '');
}
ok('unknown error code falls back', luminum_package_error_message('nope') === 'The package could not be saved.');

exit($failures > 0 ? 1 : 0);
