<?php
//
// File repository chunked upload endpoint (docs/p2p.md, Phase 0, the
// HTTP ingestion vector). A single multipart POST cannot carry GB-scale
// files (PHP post_max_size / nginx client_max_body_size), so the upload
// is chunked: the client (the console package UI, a later phase) splits
// the file into raw binary chunks and POSTs them one at a time.
//
// Actions (POST only, ?action=...):
//
//   init    JSON { "name": "...", "size": <bytes> }
//           Opens an upload session: a UUID, a CONTENT.UPLOADS row, and a
//           hidden temp file content/staging/http/.up-{id}.part.
//
//   chunk   raw binary body, ?id={uuid}
//           Appends the body to the temp file and advances RECEIVED.
//           Rejects chunks that would push RECEIVED past the declared
//           SIZE.
//
//   finish  JSON { "id": "{uuid}" }
//           Requires RECEIVED == SIZE, renames the temp file into the
//           staging directory as {id}-{name}, marks the session DONE,
//           and registers the file in CONTENT.FILES immediately (hash,
//           dedupe, move into the content-addressed store) so the
//           console can attach it to a package without waiting for the
//           broker's discovery scan. The response carries the catalog
//           id (fileid) and the file's SHA-256. If registration fails
//           the staged file is left in place: the discovery scan picks
//           it up on a later tick (the DONE row lets the scan resolve
//           the original name), and a re-upload dedupes onto the same
//           FILES row.
//
//   discard JSON { "ids": [ <fileid>, ... ] }
//           The create form's Cancel/Leave cleanup: deletes the FILES
//           rows (and their blobs) for files the form registered but
//           will not save. A row is only deleted when nothing references
//           it (no PKGFILES rows) - a re-upload of content already
//           attached to a saved package dedupes to that row and survives.
//           Exits that never reach this action (back button, closed tab)
//           are covered by the broker's orphan sweep (Luminum::Repo).
//
// Role gate: ROLE <= 2 (the same gate as package creation in
// admin/packages.php). The REPOHTTP vector must be Enabled in
// SYSTEM.CONFIG (checked at init; an in-flight upload may still finish
// if the vector is disabled mid-upload).
//
require_once __DIR__ . '/_init.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
	json_error('Method not allowed', 405);
}

// CSRF gate: the console JS sends the session's token in the X-CSRF-Token
// header (read from the page's <meta name="csrf-token"> tag); a POST
// without it is a forged cross-site submission.
if (!luminum_csrf_valid()) {
	json_error('Invalid or missing CSRF token', 403);
}

// Role gate: uploading repository content is a content-management action
// (ROLE <= 2, matching package creation).
$result = api_query($db, "select u.ROLE from USERS u join SESSION s on s.ID = u.ID where s.SID = '$sid' and u.ENABLED = 1");
$role = mysqli_fetch_assoc($result);
if ($role === null || (int)$role['ROLE'] > 2) {
	json_error('Insufficient role for repository uploads', 403);
}

// The content root is the install root's content/ directory (the console
// serves from <install root>/console/html). LUMINUM_CONTENT_ROOT overrides
// it for tests.
$contentRoot = getenv('LUMINUM_CONTENT_ROOT');
if ($contentRoot === false || $contentRoot === '') {
	$contentRoot = __DIR__ . '/../../../content';
}
$staging = "$contentRoot/staging/http";

// The HTTP vector must be enabled (SYSTEM.CONFIG REPOHTTP, read live).
$result = api_query($db, "select CVAL from CONFIG where CKEY = 'REPOHTTP'", 'SYSTEM');
$cfg = mysqli_fetch_assoc($result);
if ($cfg === null || strtolower($cfg['CVAL']) !== 'enabled') {
	json_error('The HTTP repository vector is disabled', 403);
}

// UUIDv4 from random_bytes (no extension dependency).
function upload_uuid() {
	$b = random_bytes(16);
	$b[6] = chr((ord($b[6]) & 0x0f) | 0x40);
	$b[8] = chr((ord($b[8]) & 0x3f) | 0x80);
	$h = bin2hex($b);
	return substr($h, 0, 8) . '-' . substr($h, 8, 4) . '-' . substr($h, 12, 4) . '-' . substr($h, 16, 4) . '-' . substr($h, 20, 12);
}

// A valid session ID is a lowercase UUIDv4 as returned by init.
function upload_valid_id($id) {
	return is_string($id) && preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/', $id) === 1;
}

$action = $_GET['action'] ?? '';

if ($action === 'init') {
	$body = json_decode(file_get_contents('php://input'), true);
	if (!is_array($body)) {
		json_error('Invalid JSON body', 400);
	}
	// The name is the file's original name: no path components (the
	// repository is flat), no leading dot (the discovery scan skips
	// hidden entries), at most 255 characters (filesystem limit).
	$name = is_string($body['name'] ?? null) ? $body['name'] : '';
	$name = str_replace('\\', '/', $name);
	$name = basename($name);
	if ($name === '' || $name === '.' || $name === '/' || $name[0] === '.' || strlen($name) > 255 || strpos($name, "\0") !== false) {
		json_error('Invalid file name', 400);
	}
	$size = $body['size'] ?? null;
	if (!is_numeric($size) || (int)$size < 1 || (int)$size > 10 * 1024 * 1024 * 1024) {
		json_error('Invalid file size (1 byte - 10 GB)', 400);
	}
	$size = (int)$size;

	if (!is_dir($staging)) {
		if (!mkdir($staging, 0750, true)) {
			json_error('Unable to create the repository staging directory', 500);
		}
	}

	$id = upload_uuid();
	$tmp = "$staging/.up-$id.part";
	$fh = fopen($tmp, 'xb');
	if ($fh === false) {
		json_error('Unable to create the upload temp file', 500);
	}
	fclose($fh);
	chmod($tmp, 0600);

	$name = mysqli_real_escape_string($db, $name);
	api_query($db, "insert into UPLOADS (ID,NAME,SIZE,RECEIVED,VIA,CREATED) values ('$id','$name',$size,0,'http',now())", 'CONTENT');
	json_out(['ok' => true, 'id' => $id, 'received' => 0]);
}

if ($action === 'chunk') {
	$id = $_GET['id'] ?? '';
	if (!upload_valid_id($id)) {
		json_error('Invalid upload ID', 400);
	}
	$result = api_query($db, "select ID,SIZE,RECEIVED,DONE from UPLOADS where ID = '$id'", 'CONTENT');
	$up = mysqli_fetch_assoc($result);
	if ($up === null) {
		json_error('No such upload', 404);
	}
	if ($up['DONE'] !== null) {
		json_error('Upload already finished', 400);
	}
	$tmp = "$staging/.up-$id.part";
	if (!is_file($tmp)) {
		json_error('Upload temp file missing', 404);
	}
	$chunk = file_get_contents('php://input');
	$bytes = strlen($chunk);
	if ($bytes < 1) {
		json_error('Empty chunk', 400);
	}
	if ((int)$up['RECEIVED'] + $bytes > (int)$up['SIZE']) {
		json_error('Chunk exceeds the declared file size', 400);
	}
	if (file_put_contents($tmp, $chunk, FILE_APPEND | LOCK_EX) === false) {
		json_error('Unable to append the chunk', 500);
	}
	$received = (int)$up['RECEIVED'] + $bytes;
	api_query($db, "update UPLOADS set RECEIVED = $received where ID = '$id'", 'CONTENT');
	json_out(['ok' => true, 'received' => $received]);
}

if ($action === 'finish') {
	$body = json_decode(file_get_contents('php://input'), true);
	$id = is_array($body) && is_string($body['id'] ?? null) ? $body['id'] : '';
	if (!upload_valid_id($id)) {
		json_error('Invalid upload ID', 400);
	}
	$result = api_query($db, "select ID,NAME,SIZE,RECEIVED,DONE from UPLOADS where ID = '$id'", 'CONTENT');
	$up = mysqli_fetch_assoc($result);
	if ($up === null) {
		json_error('No such upload', 404);
	}
	if ($up['DONE'] !== null) {
		json_out(['ok' => true, 'finished' => false]);
	}
	if ((int)$up['RECEIVED'] !== (int)$up['SIZE']) {
		json_error('Upload incomplete: ' . $up['RECEIVED'] . ' of ' . $up['SIZE'] . ' bytes received', 400);
	}
	$tmp = "$staging/.up-$id.part";
	// Staged as {id}-{name}: the uuid prefix keeps concurrent same-name
	// uploads from colliding in staging; the discovery scan resolves the
	// original name from this row (Luminum::Repo::scan_vector).
	$final = "$staging/$id-" . $up['NAME'];
	if (!is_file($tmp)) {
		json_error('Upload temp file missing', 404);
	}
	if (file_exists($final) || !rename($tmp, $final)) {
		json_error('Unable to stage the completed upload', 500);
	}
	api_query($db, "update UPLOADS set DONE = now() where ID = '$id'", 'CONTENT');

	// Register the file now (the console attaches it to a package from
	// this response; waiting for the discovery scan's 60 s tick would
	// stall the create form). This mirrors Luminum::Repo::register:
	// streaming SHA-256, dedupe against CONTENT.FILES, move into the
	// content-addressed store. A failure leaves the staged file for the
	// scan's safety net (DONE is set, so the scan resolves the name).
	$sha = hash_file('sha256', $final);
	if ($sha === false) {
		json_error('Unable to hash the uploaded file', 500);
	}
	$result = api_query($db, "select ID from FILES where SHA256 = '$sha'", 'CONTENT');
	$drow = mysqli_fetch_assoc($result);
	if ($drow !== null) {
		// Identical content already in the repository: drop this copy and
		// reuse the existing catalog row.
		unlink($final);
		$fileid = (int)$drow['ID'];
	} else {
		$dest = "$contentRoot/files/" . substr($sha, 0, 2) . "/" . substr($sha, 2, 2) . "/$sha";
		if (!is_dir(dirname($dest))) {
			if (!mkdir(dirname($dest), 0770, true)) {
				json_error('Unable to create the repository store directory', 500);
			}
			// The store is shared with the broker (root): the installer makes
			// content/files setgid + group-writable so the {aa}/{bb} levels
			// inherit the web group. umask strips the group-write bit from
			// the mkdir mode, so enforce it on both levels the broker must
			// be able to add to (keeping setgid so later mkdirs inherit the
			// web group).
			@chmod("$contentRoot/files/" . substr($sha, 0, 2), 02770);
			@chmod(dirname($dest), 02770);
		}
		if (file_exists($dest) || !rename($final, $dest)) {
			// rename(2) fails across devices; the repository and staging
			// share one filesystem in practice, but fall back to
			// copy+unlink so a split layout cannot wedge ingestion.
			if (!copy($final, $dest) || !unlink($final)) {
				json_error('Unable to move the file into the repository store', 500);
			}
		}
		chmod($dest, 0640);
		$fname = mysqli_real_escape_string($db, $up['NAME']);
		api_query($db, "insert into FILES (SHA256,SIZE,NAME,VIA,STAGED) values ('$sha'," . (int)$up['SIZE'] . ",'$fname','http',now())", 'CONTENT');
		$result = api_query($db, "select ID from FILES where SHA256 = '$sha'", 'CONTENT');
		$row = mysqli_fetch_assoc($result);
		if ($row === null) {
			json_error('File catalog row missing after insert', 500);
		}
		$fileid = (int)$row['ID'];
	}
	json_out(['ok' => true, 'finished' => true, 'fileid' => $fileid, 'sha256' => $sha, 'size' => (int)$up['SIZE']]);
}

if ($action === 'discard') {
	$body = json_decode(file_get_contents('php://input'), true);
	$ids = [];
	foreach ((array)($body['ids'] ?? []) as $i) {
		if (is_string($i) && preg_match('/^[1-9][0-9]{0,9}$/', $i) && !in_array((int)$i, $ids, true)) {
			$ids[] = (int)$i;
		}
	}
	$deleted = 0;
	foreach ($ids as $id) {
		$result = api_query($db, "select SHA256 from FILES where ID = $id", 'CONTENT');
		$row = mysqli_fetch_assoc($result);
		if ($row === null) {
			continue;
		}
		// Reference-checked in the delete itself: a package saved between
		// the form's Leave click and this request keeps its file.
		// mysqli_query() returns a boolean (not a result object) for
		// DELETE, so the row count comes from mysqli_affected_rows().
		api_query($db, "delete from FILES where ID = $id and not exists (select 1 from PKGFILES where FILEID = $id)", 'CONTENT');
		if (mysqli_affected_rows($db) === 1) {
			// SHA256 is unique, so the deleted row was the blob's only
			// name. unlink is governed by the store dir's permissions
			// (group-writable, see Setup.pm), not the blob's owner.
			$blob = "$contentRoot/files/" . substr($row['SHA256'], 0, 2) . "/" . substr($row['SHA256'], 2, 2) . "/" . $row['SHA256'];
			@unlink($blob);
			$deleted++;
		}
	}
	json_out(['ok' => true, 'deleted' => $deleted]);
}

json_error('Unknown action', 400);
