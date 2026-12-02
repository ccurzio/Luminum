<?php
//
// Pure validation/mapping helpers for the package create form
// (admin/packages.php). Kept separate from the page so they can be
// unit-tested without a DB connection or session
// (tests/console_package_test.php).
//

// Maximum package command length in bytes (the LSCRIPT/MSCRIPT/
// WSCRIPT tinytext columns). A command is a single line run on the
// endpoint after the package files are in place.
const LUMINUM_PACKAGE_CMD_MAX = 255;

// Format a byte count for the list table's Size column (the same
// binary-unit style the form's per-OS size readouts use).
function luminum_format_bytes($bytes, $decimals = 1) {
	$bytes = (int)$bytes;
	if ($bytes <= 0) { return '0 B'; }
	$k = 1024;
	$dm = $decimals < 0 ? 0 : $decimals;
	$sizes = ['B', 'KB', 'MB', 'GB', 'TB'];
	$i = (int)floor(log($bytes) / log($k));
	return rtrim(rtrim(number_format($bytes / pow($k, $i), $dm), '0'), '.') . ' ' . $sizes[$i];
}

// Split a stored timeout value ("30S"/"2M") back into the form's timeout
// number + unit select values (the validator joins them the same way).
// Returns null for anything that does not match the stored format.
function luminum_package_timeout_parts($timeout) {
	if (!is_string($timeout) || !preg_match('/^([1-9][0-9]{0,2})([SM])$/', $timeout, $m)) {
		return null;
	}
	return ['num' => $m[1], 'unit' => $m[2] === 'M' ? 'min' : 'sec'];
}

// Validate the create-package POST (the form in admin/packages.php).
// Returns ['ok' => true, 'package' => <normalized fields>] on success or
// ['ok' => false, 'err' => <code>] on the first failure. The codes are:
//   name, desc, timeout, cset, category, os, file
// Database-backed checks (content set exists, category belongs to the set,
// duplicate name, every fileid exists in CONTENT.FILES) are the caller's
// job - they need a connection.
//
// The normalized package array carries the exact values for the PACKAGES
// insert: NAME, DESCRIPTION, DOWNLOADTIMEOUT ("2M"), COMPLETIONTIMEOUT
// ("5M"), CSET (int), CATEGORY (int|null), LIN/MAC/WIN (0/1),
// LSCRIPT/MSCRIPT/WSCRIPT (null for a disabled OS or an empty command),
// and LFILES/MFILES/WFILES (the deduplicated CONTENT.FILES ids attached
// per OS; the PKGFILES rows and the SIZE total are built by the caller
// from the FILES rows).
function luminum_validate_package_create($post) {
	$name = is_string($post['pkgname'] ?? null) ? trim($post['pkgname']) : '';
	if ($name === '' || strlen($name) > 128 || !preg_match('/^[A-Za-z0-9][A-Za-z0-9 _.\-]*$/', $name)) {
		return ['ok' => false, 'err' => 'name'];
	}
	$desc = is_string($post['pkgdesc'] ?? null) ? trim($post['pkgdesc']) : '';
	if ($desc === '' || strlen($desc) > 128 || !preg_match('/^[\x20-\x7e]+$/', $desc)) {
		return ['ok' => false, 'err' => 'desc'];
	}
	// Download timeout: how long the client waits for the package files.
	$tnum = is_string($post['timeout'] ?? null) ? $post['timeout'] : '';
	$tunit = is_string($post['tint'] ?? null) ? $post['tint'] : '';
	if (!preg_match('/^[1-9][0-9]{0,2}$/', $tnum) || !in_array($tunit, ['sec', 'min'], true)) {
		return ['ok' => false, 'err' => 'timeout'];
	}
	$downloadtimeout = $tnum . ($tunit === 'min' ? 'M' : 'S');
	// Completion timeout: how long the client waits for the install
	// command to finish.
	$cnum = is_string($post['dtimeout'] ?? null) ? $post['dtimeout'] : '';
	$cunit = is_string($post['ctint'] ?? null) ? $post['ctint'] : '';
	if (!preg_match('/^[1-9][0-9]{0,2}$/', $cnum) || !in_array($cunit, ['sec', 'min'], true)) {
		return ['ok' => false, 'err' => 'timeout'];
	}
	$completiontimeout = $cnum . ($cunit === 'min' ? 'M' : 'S');
	$cset = is_string($post['contentset'] ?? null) ? $post['contentset'] : '';
	if (!preg_match('/^[1-9][0-9]*$/', $cset)) {
		return ['ok' => false, 'err' => 'cset'];
	}
	$category = null;
	$cat = is_string($post['category'] ?? null) ? $post['category'] : '';
	if ($cat !== '' && $cat !== 'none') {
		if (!preg_match('/^[1-9][0-9]*$/', $cat)) {
			return ['ok' => false, 'err' => 'category'];
		}
		$category = (int)$cat;
	}

	// Per-OS state: an enabled OS must carry at least one repository file
	// (a fileless package can never deploy - the deploy API rejects a
	// package with no files for the target's OS). The package command is
	// optional and stored as-is (NULL when empty).
	$os = [
		'linux'   => ['enabled' => isset($post['leselect']), 'cmd' => $post['lscript'] ?? null, 'files' => $post['lfiles'] ?? null],
		'macos'   => ['enabled' => isset($post['meselect']), 'cmd' => $post['mscript'] ?? null, 'files' => $post['mfiles'] ?? null],
		'windows' => ['enabled' => isset($post['weselect']), 'cmd' => $post['wscript'] ?? null, 'files' => $post['wfiles'] ?? null],
	];
	$cols = ['MAC', 'MSCRIPT', 'MFILES', 'LIN', 'LSCRIPT', 'LFILES', 'WIN', 'WSCRIPT', 'WFILES'];
	// Disabled OSes keep the defaults: flag 0, no command, no files.
	$values = [0, null, [], 0, null, [], 0, null, []];
	$enabled = 0;
	foreach ($os as $plat => $spec) {
		$files = [];
		$raw = $spec['files'];
		$list = is_array($raw) ? $raw : (is_string($raw) && $raw !== '' ? [$raw] : []);
		foreach ($list as $fid) {
			if (!is_string($fid) || !preg_match('/^[1-9][0-9]{0,9}$/', $fid)) {
				return ['ok' => false, 'err' => 'file'];
			}
			$fid = (int)$fid;
			if (!in_array($fid, $files, true)) {
				$files[] = $fid;
			}
		}
		if (!$spec['enabled']) {
			continue;
		}
		$enabled++;
		if (count($files) === 0) {
			return ['ok' => false, 'err' => 'os'];
		}
		$cmd = is_string($spec['cmd']) ? $spec['cmd'] : '';
		if ($cmd !== '' && (strlen($cmd) > LUMINUM_PACKAGE_CMD_MAX || !preg_match('/^[\x20-\x7e]+$/', $cmd))) {
			return ['ok' => false, 'err' => 'os'];
		}
		$base = array_search($plat === 'linux' ? 'LIN' : ($plat === 'macos' ? 'MAC' : 'WIN'), $cols, true);
		$values[$base] = 1;
		$values[$base + 1] = $cmd === '' ? null : $cmd;
		$values[$base + 2] = $files;
	}
	if ($enabled === 0) {
		return ['ok' => false, 'err' => 'os'];
	}

	$pkg = [
		'NAME' => $name,
		'DESCRIPTION' => $desc,
		'DOWNLOADTIMEOUT' => $downloadtimeout,
		'COMPLETIONTIMEOUT' => $completiontimeout,
		'CSET' => (int)$cset,
		'CATEGORY' => $category,
	];
	foreach ($cols as $i => $col) {
		$pkg[$col] = $values[$i];
	}
	return ['ok' => true, 'package' => $pkg];
}

// The human-readable message for a validation error code (the ?err= value
// the POST handler redirects back to the form with; shown in the overlay
// popup on the create form).
function luminum_package_error_message($code) {
	$msgs = [
		'name' => 'The package name is invalid: it must be 1-128 characters, begin with a letter or number, and contain only letters, numbers, spaces, underscores, dashes, and dots.',
		'desc' => 'The description is required and must be 1-128 characters.',
		'timeout' => 'The timeout must be a number between 1 and 999.',
		'cset' => 'A valid content set is required.',
		'category' => 'The selected category does not exist in the chosen content set.',
		'os' => 'Enable at least one platform, and attach at least one file to every enabled platform.',
		'file' => 'A package file reference is invalid.',
		'dupname' => 'A package with that name already exists.',
		'save' => 'Saving the package failed.',
		'csrf' => 'The form submission was rejected (missing security token). Please try again.',
	];
	return $msgs[$code] ?? 'The package could not be saved.';
}
