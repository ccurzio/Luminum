<?php
//
// console_cset_test.php - offline test harness for the content set
// create/edit form helpers in server/console/html/admin/csetmap.php.
//
// Usage: php tests/console_cset_test.php
// Exit code: 0 if all checks pass, 1 otherwise.

require_once __DIR__ . '/../server/console/html/admin/csetmap.php';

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

// A minimal valid POST: no restrictions, two new categories.
function base_post() {
    return [
        'csname' => 'Test Set',
        'csdesc' => 'A content set created by the offline test',
        'cat' => ['n:Alpha', 'n:Beta'],
    ];
}

// --- happy path -------------------------------------------------------------
$v = luminum_validate_cset_create(base_post());
ok('valid POST accepted', $v['ok'] === true, json_encode($v));
$c = $v['cset'] ?? [];
ok('name normalized', ($c['NAME'] ?? '') === 'Test Set');
ok('description normalized', ($c['DESCRIPTION'] ?? '') === 'A content set created by the offline test');
ok('minrole defaults to 1 (unrestricted)', ($c['MINROLE'] ?? null) === 1);
ok('groupid defaults to null', array_key_exists('GROUPID', $c) && $c['GROUPID'] === null);
ok('no existing category ids', ($c['CATIDS'] ?? null) === []);
ok('new categories are the posted names', ($c['CATS'] ?? null) === ['Alpha', 'Beta']);

// --- name -------------------------------------------------------------------
foreach (['', '   ', '-leading', str_repeat('a', 129), 'bad/name', 'bad name?'] as $bad) {
    $p2 = base_post(); $p2['csname'] = $bad;
    $v = luminum_validate_cset_create($p2);
    ok("name " . var_export($bad, true) . " rejected", $v['ok'] === false && $v['err'] === 'name');
}
$p2 = base_post(); $p2['csname'] = '  Ok Set_1.0 -x  ';
$v = luminum_validate_cset_create($p2);
ok('name with letters numbers space underscore dash dot accepted (trimmed)',
    $v['ok'] === true && ($v['cset']['NAME'] ?? '') === 'Ok Set_1.0 -x');

// --- description ------------------------------------------------------------
foreach (['', str_repeat('a', 129)] as $bad) {
    $p2 = base_post(); $p2['csdesc'] = $bad;
    $v = luminum_validate_cset_create($p2);
    ok("desc " . var_export($bad, true) . " rejected", $v['ok'] === false && $v['err'] === 'desc');
}
$p2 = base_post(); $p2['csdesc'] = '  padded desc  ';
$v = luminum_validate_cset_create($p2);
ok('description trimmed', $v['ok'] === true && ($v['cset']['DESCRIPTION'] ?? '') === 'padded desc');

// --- role restriction ---------------------------------------------------------
$p2 = base_post(); $p2['roleres'] = 'on'; $p2['minlevel'] = '2';
$v = luminum_validate_cset_create($p2);
ok('role restriction at level 2 accepted', $v['ok'] === true && ($v['cset']['MINROLE'] ?? null) === 2);
$p2 = base_post(); $p2['roleres'] = 'on'; $p2['minlevel'] = '1';
$v = luminum_validate_cset_create($p2);
ok('role restriction at level 1 accepted', $v['ok'] === true && ($v['cset']['MINROLE'] ?? null) === 1);
$p2 = base_post(); $p2['roleres'] = 'on'; $p2['minlevel'] = '3';
$v = luminum_validate_cset_create($p2);
ok('role restriction at level 3 accepted', $v['ok'] === true && ($v['cset']['MINROLE'] ?? null) === 3);
foreach (['0', '4', 'abc', ''] as $bad) {
    $p2 = base_post(); $p2['roleres'] = 'on'; $p2['minlevel'] = $bad;
    $v = luminum_validate_cset_create($p2);
    ok("minlevel '$bad' rejected", $v['ok'] === false && $v['err'] === 'role');
}
$p2 = base_post(); $p2['roleres'] = 'on';
$v = luminum_validate_cset_create($p2);
ok('roleres without a level rejected', $v['ok'] === false && $v['err'] === 'role');

// --- group restriction --------------------------------------------------------
$p2 = base_post(); $p2['groupres'] = 'on'; $p2['groupsel'] = '7';
$v = luminum_validate_cset_create($p2);
ok('group restriction accepted', $v['ok'] === true && ($v['cset']['GROUPID'] ?? null) === 7);
foreach (['0', '-1', 'abc', ''] as $bad) {
    $p2 = base_post(); $p2['groupres'] = 'on'; $p2['groupsel'] = $bad;
    $v = luminum_validate_cset_create($p2);
    ok("groupsel '$bad' rejected", $v['ok'] === false && $v['err'] === 'group');
}
$p2 = base_post(); $p2['groupres'] = 'on';
$v = luminum_validate_cset_create($p2);
ok('groupres without a group rejected', $v['ok'] === false && $v['err'] === 'group');
$p2 = base_post(); $p2['groupsel'] = '7';
$v = luminum_validate_cset_create($p2);
ok('groupsel without groupres ignored', $v['ok'] === true && ($v['cset']['GROUPID'] ?? null) === null);

// --- categories ---------------------------------------------------------------
$p2 = base_post(); $p2['cat'] = ['3', 'n:Gamma', '3', 'n:Gamma'];
$v = luminum_validate_cset_create($p2);
ok('existing ids and new names accepted, duplicates collapsed',
    $v['ok'] === true && ($v['cset']['CATIDS'] ?? null) === [3] && ($v['cset']['CATS'] ?? null) === ['Gamma']);
$p2 = base_post(); $p2['cat'] = [];
$v = luminum_validate_cset_create($p2);
ok('no categories accepted', $v['ok'] === true && ($v['cset']['CATIDS'] ?? null) === [] && ($v['cset']['CATS'] ?? null) === []);
$p2 = base_post(); $p2['cat'] = 'n:Single';
$v = luminum_validate_cset_create($p2);
ok('a single (non-array) category value tolerated', $v['ok'] === true && ($v['cset']['CATS'] ?? null) === ['Single']);
$p2 = base_post(); $p2['cat'] = [''];
$v = luminum_validate_cset_create($p2);
ok('an empty category value is skipped', $v['ok'] === true && ($v['cset']['CATS'] ?? null) === []);
foreach (['n:', 'n:' . str_repeat('a', 129), 'n:-lead', 'n:bad/name', 'bare name', '0', '-5', '1.5'] as $bad) {
    $p2 = base_post(); $p2['cat'] = [$bad];
    $v = luminum_validate_cset_create($p2);
    ok("cat " . var_export($bad, true) . " rejected", $v['ok'] === false && $v['err'] === 'cat');
}

// --- error messages -----------------------------------------------------------
foreach (['name', 'desc', 'role', 'group', 'cat', 'dupname', 'groupmissing', 'required', 'locked', 'save', 'csrf'] as $code) {
    $msg = luminum_cset_error_message($code);
    ok("error message for '$code' is non-empty", is_string($msg) && $msg !== '');
}
ok('unknown error code falls back to a generic message',
    luminum_cset_error_message('nope') === 'The content set could not be saved.');

// ---------------------------------------------------------------------------
echo str_repeat('-', 60), "\n";
if ($failures) {
    echo "FAILED: $failures check(s) failed\n";
    exit(1);
}
echo "All checks passed.\n";
exit(0);
