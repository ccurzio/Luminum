#!/usr/bin/env bash
# Console file download endpoint test (the package create form's Download
# button): serves the real server/console/html/api/file.php through PHP's
# built-in web server against a scratch MariaDB (the same /tmp/mysqld.sock
# test database the other DB-backed tests use) and verifies the download
# producer's behavior:
#   - an unauthenticated request is a 401 (the _init.php session gate)
#   - a ROLE > 2 session is a 403 (the role gate, matching repository
#     uploads in api/upload.php)
#   - a missing or malformed id is a 400, an unknown id and a catalog row
#     whose blob is missing from the store are 404s, and a non-GET request
#     is a 405
#   - a valid id streams the blob byte-for-byte as an attachment under the
#     file's catalog name (Content-Disposition: attachment, the catalog
#     NAME as filename, application/octet-stream, the blob's size as
#     Content-Length)
#
# The AUTH.USERS / AUTH.SESSION / CONTENT.FILES rows are seeded with high
# IDs and PID-qualified session ids so a shared test database is left
# exactly as found (only this test's rows are removed on cleanup).
#
# Usage: bash tests/console_file_download_test.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
[ -x "$(command -v php)" ]   || { echo "SKIP - php not available"; exit 0; }
php -m 2>/dev/null | grep -q '^mysqli$' || { echo "SKIP - PHP mysqli extension not available"; exit 0; }
[ -x "$(command -v curl)" ]  || { echo "SKIP - curl not available"; exit 0; }
[ -x "$(command -v mysql)" ] || { echo "SKIP - mysql client not available"; exit 0; }
[ -S /tmp/mysqld.sock ]      || { echo "SKIP - MariaDB not running at /tmp/mysqld.sock"; exit 0; }

PORT=14670
DBSOCK=/tmp/mysqld.sock
# High IDs keep the seeded rows clear of any real data in a shared test DB.
UID_ADMIN=981701
UID_OP=981702
SID_ADMIN="pfdlad${UID_ADMIN}a"
SID_OP="pfdlop${UID_OP}a"
FILE_OK=981301
FILE_NOBLOB=981302
UID_CLIENT=981410

SCRATCH="$HOME/.lumconsole-filedl-test.$$"
FAILURES=0
PHP_PID=""

check() {
    local name="$1" ok="$2" detail="${3:-}"
    if [ "$ok" -eq 0 ]; then
        echo "ok   - $name"
    else
        FAILURES=$((FAILURES + 1))
        echo "FAIL - $name${detail:+ ($detail)}"
    fi
}

cleanup() {
    [ -n "$PHP_PID" ] && kill "$PHP_PID" 2>/dev/null
    mysql --socket="$DBSOCK" -u root -e \
        "delete from AUTH.SESSION where SID in ('$SID_ADMIN','$SID_OP');
         delete from AUTH.USERS where ID in ($UID_ADMIN,$UID_OP);
         delete from CONTENT.FILES where ID in ($FILE_OK,$FILE_NOBLOB);
         drop user if exists '${DBUSER:-filedlst}'@'localhost';" 2>/dev/null
    if [ "$FAILURES" -gt 0 ]; then
        echo "Artifacts left in $SCRATCH for inspection."
    else
        rm -rf "$SCRATCH"
    fi
}
trap cleanup EXIT

dbq() {
    mysql --socket="$DBSOCK" -u root -N -e "$1" 2>/dev/null
}

mkdir -p "$SCRATCH" || exit 1

# --- the content-addressed store (LUMINUM_CONTENT_ROOT points here): one
# --- blob for the good FILES row, at files/{aa}/{bb}/{sha256}. The NOBLOB
# --- row deliberately has no blob (the store file was lost).
SHA_OK=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
SHA_NOBLOB=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
printf 'luminum download blob content\n' > "$SCRATCH/blob-src"
mkdir -p "$SCRATCH/content/files/${SHA_OK:0:2}/${SHA_OK:2:2}"
cp "$SCRATCH/blob-src" "$SCRATCH/content/files/${SHA_OK:0:2}/${SHA_OK:2:2}/$SHA_OK"

# --- scratch database: the endpoint hardcodes the AUTH and CONTENT database
# --- names, so the tables must live there. create-if-not-exists + unique
# --- seed IDs keep a shared test database usable. The PHP side connects as
# --- a dedicated user (layout/db.php's conf parser cannot express an empty
# --- password, so root's blank one would not work).
DBUSER="filedlst"
DBPASS="filedlstpw"
dbq "create user if not exists '$DBUSER'@'localhost' identified by '$DBPASS';
     grant all privileges on *.* to '$DBUSER'@'localhost';
     create database if not exists AUTH default character set utf8mb4 collate utf8mb4_general_ci;
     create database if not exists CONTENT default character set utf8mb4 collate utf8mb4_general_ci;"
dbq "use AUTH;
     create table if not exists SESSION (
       ID int(20) not null,
       SID tinytext not null,
       START timestamp not null,
       EXPIRES timestamp null default null
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     create table if not exists USERS (
       ID int(20) not null auto_increment,
       USERNAME tinytext not null,
       FULLNAME tinytext not null,
       PASSWORD tinytext not null,
       EMAIL tinytext default null,
       PHONE tinytext not null,
       TYPE tinytext not null,
       ROLE tinyint(4) default null,
       REGDATE datetime not null,
       LASTSEEN datetime default null,
       ENABLED tinyint(4) not null default 1,
       CHANGEPASS tinyint(1) not null default 0,
       primary key (ID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     delete from SESSION where SID in ('$SID_ADMIN','$SID_OP');
     delete from USERS where ID in ($UID_ADMIN,$UID_OP);
     insert into USERS (ID,USERNAME,FULLNAME,PASSWORD,PHONE,TYPE,ROLE,REGDATE,ENABLED)
       values ($UID_ADMIN,'filedladmin','File DL Admin','x','','console',1,now(),1),
              ($UID_OP,'filedlop','File DL Operator','x','','console',3,now(),1);
     insert into SESSION (ID,SID,START,EXPIRES)
       values ($UID_ADMIN,'$SID_ADMIN',now(),date_add(now(),interval 1 hour)),
              ($UID_OP,'$SID_OP',now(),date_add(now(),interval 1 hour));
     use CONTENT;
     create table if not exists FILES (
       ID int(20) not null auto_increment,
       SHA256 char(64) not null,
       SIZE bigint(20) not null,
       NAME tinytext not null,
       VIA tinytext not null,
       STAGED datetime not null,
       primary key (ID),
       unique key UQ_FILES_SHA (SHA256)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     delete from FILES where ID in ($FILE_OK,$FILE_NOBLOB);
     insert into FILES (ID,SHA256,SIZE,NAME,VIA,STAGED)
       values ($FILE_OK,'$SHA_OK',30,'install.sh','http',now()),
              ($FILE_NOBLOB,'$SHA_NOBLOB',30,'lost.bin','http',now());" \
    || { echo "SKIP - could not seed the scratch database"; exit 0; }

# --- console.conf for the built-in server (layout/db.php reads dbuser/dbpass)
cat > "$SCRATCH/console.conf" <<EOF
dbuser = $DBUSER
dbpass = $DBPASS
EOF

# --- router: a test-only session seeder plus pass-through to the real
# --- console files. /__test_session starts a PHP session carrying the given
# --- AUTH.SESSION SID and answers with the session id.
cat > "$SCRATCH/router.php" <<'PHP'
<?php
$uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
if ($uri === '/__test_session') {
    session_start();
    $_SESSION['SID'] = $_GET['sid'];
    header('Content-Type: application/json');
    echo json_encode(['session' => session_id()]);
    return true;
}
$file = getenv('CONSOLE_HTML') . $uri;
if ($uri !== '/' && is_file($file)) {
    if (substr($file, -4) === '.php') {
        chdir(dirname($file));
        require $file;
        return true;
    }
    return false;
}
http_response_code(404);
echo 'not found';
PHP

LUMINUM_CONSOLE_CONF="$SCRATCH/console.conf" \
LUMINUM_DB_SOCKET="$DBSOCK" \
LUMINUM_CONTENT_ROOT="$SCRATCH/content" \
CONSOLE_HTML="$REPO/server/console/html" \
php -S "127.0.0.1:$PORT" "$SCRATCH/router.php" > "$SCRATCH/php-server.log" 2>&1 &
PHP_PID=$!
web_up=1
for i in $(seq 1 20); do
    if (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null; then exec 3>&- 3<&- 2>/dev/null; web_up=0; break; fi
    sleep 0.25
done
check "built-in server is listening on $PORT" "$web_up" "see $SCRATCH/php-server.log"
[ "$web_up" -eq 0 ] || exit 1

BASE="http://127.0.0.1:$PORT"
JAR_ADMIN="$SCRATCH/cookies-admin"
JAR_OP="$SCRATCH/cookies-op"

# Seed the admin and operator PHP sessions.
curl -s -c "$JAR_ADMIN" "$BASE/__test_session?sid=$SID_ADMIN" > /dev/null
curl -s -c "$JAR_OP" "$BASE/__test_session?sid=$SID_OP" > /dev/null

# --- gate 1: the session gate (no PHP session cookie at all) ---------------
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' \
    "$BASE/api/file.php?id=$FILE_OK")
check "unauthenticated GET rejected (401)" $([ "$code" = "401" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"

# --- gate 2: the role gate (ROLE 3 cannot download) --------------------------
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_OP" \
    "$BASE/api/file.php?id=$FILE_OK")
check "ROLE 3 session rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the role rejection names the role" $(grep -q 'Insufficient role' "$SCRATCH/last.json"; echo $?)

# --- id gates -----------------------------------------------------------------
for bad in "" "abc" "0" "-1" "1.5"; do
    code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_ADMIN" \
        "$BASE/api/file.php?id=$bad")
    check "malformed id '$bad' rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
done
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_ADMIN" \
    "$BASE/api/file.php?id=981999")
check "unknown id rejected (404)" $([ "$code" = "404" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the unknown-id rejection names the file" $(grep -q 'No such file' "$SCRATCH/last.json"; echo $?)
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_ADMIN" \
    "$BASE/api/file.php?id=$FILE_NOBLOB")
check "catalog row with a missing blob rejected (404)" $([ "$code" = "404" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the missing-blob rejection names the store" $(grep -q 'missing from the repository store' "$SCRATCH/last.json"; echo $?)

# --- method gate ----------------------------------------------------------------
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_ADMIN" -X POST \
    "$BASE/api/file.php?id=$FILE_OK")
check "non-GET request rejected (405)" $([ "$code" = "405" ]; echo $?) "got: $code"

# --- the happy path: the blob streams byte-for-byte as an attachment ---------
code=$(curl -s -D "$SCRATCH/dl.hdr" -o "$SCRATCH/dl.bin" -w '%{http_code}' -b "$JAR_ADMIN" \
    "$BASE/api/file.php?id=$FILE_OK")
check "valid id accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "the body is the blob byte-for-byte" \
    $(cmp -s "$SCRATCH/blob-src" "$SCRATCH/dl.bin"; echo $?)
check "the content type is octet-stream" \
    $(grep -qi '^content-type: application/octet-stream' "$SCRATCH/dl.hdr"; echo $?)
check "the disposition is an attachment under the catalog name" \
    $(grep -qi '^content-disposition: attachment; filename="install.sh"' "$SCRATCH/dl.hdr"; echo $?)
check "the content length is the blob size" \
    $([ "$(grep -i '^content-length:' "$SCRATCH/dl.hdr" | tr -d '\r' | awk '{print $2}')" = "$(wc -c < "$SCRATCH/blob-src")" ]; echo $?)

# --- the rejected requests must not have touched the store --------------------
check "the FILES rows are untouched" \
    $([ "$(dbq "select count(*) from CONTENT.FILES where ID in ($FILE_OK,$FILE_NOBLOB);")" = "2" ]; echo $?)

if [ "$FAILURES" -gt 0 ]; then
    echo "console_file_download_test: $FAILURES check(s) FAILED"
    exit 1
fi
echo "console_file_download_test: all checks passed"
exit 0
