<?php
//
// Pure validation/mapping helpers for the content set create/edit form
// (admin/csets.php). Kept separate from the page so they can be
// unit-tested without a DB connection or session
// (tests/console_cset_test.php).
//

// Validate the create/edit content set POST (the form in admin/csets.php).
// Returns ['ok' => true, 'cset' => <normalized fields>] on success or
// ['ok' => false, 'err' => <code>] on the first failure. The codes are:
//   name, desc, role, group, cat
// Database-backed checks (duplicate name, the group exists, the kept
// category ids belong to the set) are the caller's job - they need a
// connection.
//
// The normalized cset array carries the exact values for the SETS
// insert/update: NAME, DESCRIPTION, MINROLE (1-3, 1 = unrestricted),
// GROUPID (int|null), CATIDS (the CATEGORIES row ids kept from the set's
// existing categories - posted by the edit form so the ids, and the
// PACKAGES/SENSORS rows that reference them, survive the save), and CATS
// (the names of the categories added during this session, to be inserted
// as new CATEGORIES rows).
//
// The form posts its category list as repeated cat[] values: an existing
// category posts its CATEGORIES row id (a numeric string), and a category
// added during the session posts "n:" + its name.
function luminum_validate_cset_create($post) {
	$name = is_string($post['csname'] ?? null) ? trim($post['csname']) : '';
	if ($name === '' || strlen($name) > 128 || !preg_match('/^[A-Za-z0-9][A-Za-z0-9 _.\-]*$/', $name)) {
		return ['ok' => false, 'err' => 'name'];
	}
	$desc = is_string($post['csdesc'] ?? null) ? trim($post['csdesc']) : '';
	if ($desc === '' || strlen($desc) > 128 || !preg_match('/^[\x20-\x7e]+$/', $desc)) {
		return ['ok' => false, 'err' => 'desc'];
	}
	// Role restriction: the checkbox posts "on" when checked; the level
	// select is 1 (Administrators) through 3 (Standard Users) and above.
	$minrole = 1;
	if (isset($post['roleres'])) {
		$level = is_string($post['minlevel'] ?? null) ? $post['minlevel'] : '';
		if (!in_array($level, ['1', '2', '3'], true)) {
			return ['ok' => false, 'err' => 'role'];
		}
		$minrole = (int)$level;
	}
	// Group restriction: the checkbox posts "on" when checked; the group
	// select carries the AUTH.GROUPS row id (the caller verifies it).
	$groupid = null;
	if (isset($post['groupres'])) {
		$gid = is_string($post['groupsel'] ?? null) ? $post['groupsel'] : '';
		if (!preg_match('/^[1-9][0-9]*$/', $gid)) {
			return ['ok' => false, 'err' => 'group'];
		}
		$groupid = (int)$gid;
	}
	// Categories: existing rows post their id, new ones post "n:<name>"
	// (the name follows the set name's charset). Duplicates collapse (the
	// form prevents adding the same name twice).
	$raw = $post['cat'] ?? null;
	$list = is_array($raw) ? $raw : (is_string($raw) && $raw !== '' ? [$raw] : []);
	$catids = [];
	$cats = [];
	foreach ($list as $val) {
		$val = is_string($val) ? trim($val) : '';
		if ($val === '') {
			continue;
		}
		if (preg_match('/^[1-9][0-9]*$/', $val)) {
			$cid = (int)$val;
			if (!in_array($cid, $catids, true)) {
				$catids[] = $cid;
			}
			continue;
		}
		if (strpos($val, 'n:') === 0) {
			$cname = substr($val, 2);
			if ($cname === '' || strlen($cname) > 128 || !preg_match('/^[A-Za-z0-9][A-Za-z0-9 _.\-]*$/', $cname)) {
				return ['ok' => false, 'err' => 'cat'];
			}
			if (!in_array($cname, $cats, true)) {
				$cats[] = $cname;
			}
			continue;
		}
		return ['ok' => false, 'err' => 'cat'];
	}
	return ['ok' => true, 'cset' => [
		'NAME' => $name,
		'DESCRIPTION' => $desc,
		'MINROLE' => $minrole,
		'GROUPID' => $groupid,
		'CATIDS' => $catids,
		'CATS' => $cats,
	]];
}

// The human-readable message for a validation error code (the ?err= value
// the POST handler redirects back to the form with; shown in the overlay
// popup on the form).
function luminum_cset_error_message($code) {
	$msgs = [
		'name' => 'The content set name is invalid: it must be 1-128 characters, begin with a letter or number, and contain only letters, numbers, spaces, underscores, dashes, and dots.',
		'desc' => 'The description is required and must be 1-128 characters.',
		'role' => 'The restricted role level is invalid.',
		'group' => 'A user group is required when restricting access by user group.',
		'cat' => 'A category name is invalid: it must be 1-128 characters, begin with a letter or number, and contain only letters, numbers, spaces, underscores, dashes, and dots.',
		'dupname' => 'A content set with that name already exists.',
		'groupmissing' => 'The selected user group no longer exists.',
		'required' => 'This content set is required by the system and cannot be modified.',
		'locked' => 'This content set is locked and cannot be modified.',
		'save' => 'Saving the content set failed.',
		'csrf' => 'The form submission was rejected (missing security token). Please try again.',
	];
	return $msgs[$code] ?? 'The content set could not be saved.';
}
