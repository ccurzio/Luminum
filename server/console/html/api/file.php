<?php
//
// File repository download endpoint (the package create form's Download
// button). GET ?id={fileid}: streams the file's blob from the
// content-addressed store (content/files/{aa}/{bb}/{sha256}) as an
// attachment under the file's catalog name, so the browser saves it to
// the user's computer without navigating the console away.
//
// The session gate comes from _init.php. A GET download needs no CSRF
// token (the browser navigates to the URL directly; the session cookie is
// the credential). Role gate: ROLE <= 2 (content management, matching the
// upload endpoint in api/upload.php).
//
require_once __DIR__ . '/_init.php';

if ($_SERVER['REQUEST_METHOD'] !== 'GET') {
	json_error('Method not allowed', 405);
}

// Role gate: downloading repository content is a content-management action
// (ROLE <= 2, matching repository uploads).
$result = api_query($db, "select u.ROLE from USERS u join SESSION s on s.ID = u.ID where s.SID = '$sid' and u.ENABLED = 1");
$role = mysqli_fetch_assoc($result);
if ($role === null || (int)$role['ROLE'] > 2) {
	json_error('Insufficient role for repository downloads', 403);
}

$id = $_GET['id'] ?? '';
if (!preg_match('/^[1-9][0-9]{0,9}$/', $id)) {
	json_error('Invalid file id', 400);
}
$id = (int)$id;

$result = api_query($db, "select NAME,SIZE,SHA256 from FILES where ID = $id", 'CONTENT');
$row = mysqli_fetch_assoc($result);
if ($row === null) {
	json_error('No such file', 404);
}

// The content root is the install root's content/ directory (the console
// serves from <install root>/console/html). LUMINUM_CONTENT_ROOT overrides
// it for tests.
$contentRoot = getenv('LUMINUM_CONTENT_ROOT');
if ($contentRoot === false || $contentRoot === '') {
	$contentRoot = __DIR__ . '/../../../content';
}
$blob = "$contentRoot/files/" . substr($row['SHA256'], 0, 2) . "/" . substr($row['SHA256'], 2, 2) . "/" . $row['SHA256'];
if (!is_file($blob)) {
	json_error('The file content is missing from the repository store', 404);
}

// Override _init.php's JSON content type: this is a binary attachment.
// Content-Length comes from the blob, not the catalog's SIZE, so a drifted
// row cannot hang or truncate the transfer.
header('Content-Type: application/octet-stream');
header('Content-Length: ' . (int)filesize($blob));
// The catalog name is the install path the user uploaded under: quote it
// for the header (quotes and backslashes stripped) so the browser saves
// the file under its original name.
header('Content-Disposition: attachment; filename="' . str_replace(['\\', '"'], '', $row['NAME']) . '"');

$fh = fopen($blob, 'rb');
if ($fh === false) {
	// The headers are already out; a plain 500 body is all that is left.
	http_response_code(500);
	echo 'Unable to open the file';
	exit;
}
// Stream in 8 KiB reads: repository files go up to 10 GB, so the blob is
// never buffered whole in PHP memory.
while (!feof($fh)) {
	$buf = fread($fh, 8192);
	if ($buf === false) { break; }
	echo $buf;
}
fclose($fh);
