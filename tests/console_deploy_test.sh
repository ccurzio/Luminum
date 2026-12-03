#!/usr/bin/env bash
# Console deploy enqueue endpoint test (docs/p2p.md 5, 7.1): serves the real
# server/console/html/api/commands.php (the deploy branch) and
# api/packages.php through PHP's built-in web server against a scratch
# MariaDB (the same /tmp/mysqld.sock test database the other DB-backed tests
# use) and verifies the deploy producer's gates end to end:
#   - an unauthenticated request is a 401 (the _init.php session gate)
#   - a POST without the session's CSRF token is a 403 (CSRF gate)
#   - an unknown action is a 400, a non-POST a 405
#   - an invalid target is a 400, an unknown client a 404, a deactivated
#     client a 400 (offline, can never check in again)
#   - an invalid pkgid is a 400, an unknown package a 404, and a package
#     with no files for the target's OS a 400 (an empty grant would be
#     expired by the worker)
#   - a valid request enqueues exactly one PENDING row in CLIENTS.COMMANDS
#     (TARGET = the UID, LUMY = core, ACTION = deploy, DATA = {"pkgid": N},
#     a fresh QID) - the broker's MQTT worker does the rest
#   - the packages API lists the catalog with each package's deployable OSes
#     (the distinct PKGFILES.OS values)
#
# The AUTH.USERS / AUTH.SESSION / CLIENTS.STATUS / CONTENT.PACKAGES /
# CONTENT.PKGFILES rows are seeded with high IDs and a PID-qualified session
# id so a shared test database is left exactly as found (only this test's
# rows are removed on cleanup).
#
# Usage: bash tests/console_deploy_test.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
[ -x "$(command -v php)" ]   || { echo "SKIP - php not available"; exit 0; }
php -m 2>/dev/null | grep -q '^mysqli$' || { echo "SKIP - PHP mysqli extension not available"; exit 0; }
[ -x "$(command -v curl)" ]  || { echo "SKIP - curl not available"; exit 0; }
[ -x "$(command -v mysql)" ] || { echo "SKIP - mysql client not available"; exit 0; }
[ -S /tmp/mysqld.sock ]      || { echo "SKIP - MariaDB not running at /tmp/mysqld.sock"; exit 0; }

PORT=14668
DBSOCK=/tmp/mysqld.sock
# High IDs keep the seeded rows clear of any real data in a shared test DB.
UID_ADMIN=980301
UID_OK=980401
UID_OK2=980403
UID_DEACT=980402
SID_ADMIN="deplo${UID_ADMIN}a"
SID="deplosid"
PKG_OK=980501
PKG_NOOS=980502

SCRATCH="$HOME/.lumconsole-deploy-test.$$"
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
        "delete from AUTH.SESSION where SID = '$SID_ADMIN';
         delete from AUTH.USERS where ID = $UID_ADMIN;
         delete from CLIENTS.STATUS where ID in ($UID_OK,$UID_OK2,$UID_DEACT);
         delete from CLIENTS.COMMANDS where TARGET in ('$UID_OK','$UID_OK2','$UID_DEACT') and ACTION='deploy';
         delete from CONTENT.PKGFILES where PKGID in ($PKG_OK,$PKG_NOOS);
         delete from CONTENT.PACKAGES where ID in ($PKG_OK,$PKG_NOOS);
         drop user if exists '${DBUSER:-deployst}'@'localhost';" 2>/dev/null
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

# --- scratch database: the endpoints hardcode the AUTH, CLIENTS, CONTENT, and
# --- SYSTEM database names, so the tables must live there. create-if-not-
# --- exists + unique seed IDs keep a shared test database usable. The PHP
# --- side connects as a dedicated user (layout/db.php's conf parser cannot
# --- express an empty password, so root's blank one would not work).
DBUSER="deployst"
DBPASS="deploystpw"
dbq "create user if not exists '$DBUSER'@'localhost' identified by '$DBPASS';
     grant all privileges on *.* to '$DBUSER'@'localhost';
     create database if not exists AUTH default character set utf8mb4 collate utf8mb4_general_ci;
     create database if not exists CLIENTS default character set utf8mb4 collate utf8mb4_general_ci;
     create database if not exists CONTENT default character set utf8mb4 collate utf8mb4_general_ci;
     create database if not exists SYSTEM default character set utf8mb4 collate utf8mb4_general_ci;"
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
     delete from SESSION where SID = '$SID_ADMIN';
     delete from USERS where ID = $UID_ADMIN;
     insert into USERS (ID,USERNAME,FULLNAME,PASSWORD,PHONE,TYPE,ROLE,REGDATE,ENABLED)
       values ($UID_ADMIN,'deployadmin','Deploy Admin','x','','console',1,now(),1);
     insert into SESSION (ID,SID,START,EXPIRES)
       values ($UID_ADMIN,'$SID_ADMIN',now(),date_add(now(),interval 1 hour));
     use CLIENTS;
     create table if not exists STATUS (
       ID int(20) not null,
       HOSTNAME tinytext not null,
       IPV4 tinytext not null,
       IPV6 tinytext default null,
       OSPLATFORM tinytext not null,
       OSRELEASE tinytext not null,
       CLIENTVER tinytext not null,
       CSTATE tinytext not null,
       INGROUPS text default null,
       REGDATE datetime not null,
       LASTSEEN datetime default null,
       MISSING tinyint(1) default 0,
       primary key (ID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     create table if not exists COMMANDS (
       ID int(20) not null auto_increment,
       SID tinytext not null,
       TARGET tinytext not null,
       LUMY tinytext not null,
       ACTION tinytext not null,
       DATA text default null,
       QID char(36) not null,
       BATCH char(36) default null,
       USERID int(20) default null,
       STATUS tinytext not null default 'PENDING',
       CREATED datetime not null,
       SENT datetime default null,
       ACKED datetime default null,
       DEADLINE datetime default null,
       primary key (ID),
       key IDX_COMMANDS_STATUS (STATUS)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     set @cmds_mig = (select if(count(*) = 0,
       'alter table COMMANDS add BATCH char(36) default null after QID, add USERID int(20) default null after BATCH',
       'select 1')
       from information_schema.COLUMNS
       where TABLE_SCHEMA = 'CLIENTS' and TABLE_NAME = 'COMMANDS' and COLUMN_NAME = 'BATCH');
     prepare cmds_ps from @cmds_mig; execute cmds_ps; deallocate prepare cmds_ps;
     create table if not exists P2PTRANSFERS (
       ID int(20) not null auto_increment,
       AID char(36) not null,
       UID int(20) not null,
       FILEID int(20) not null,
       STATE tinytext not null,
       RECEIVED bigint(20) not null default 0,
       TOTAL bigint(20) not null default 0,
       SRCUID int(20) default null,
       ERR tinytext default null,
       TS datetime not null,
       primary key (ID),
       unique key UQ_P2PTRANSFERS (AID,UID,FILEID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     delete from STATUS where ID in ($UID_OK,$UID_OK2,$UID_DEACT);
     delete from COMMANDS where TARGET in ('$UID_OK','$UID_OK2','$UID_DEACT') and ACTION='deploy';
     delete from P2PTRANSFERS where UID in ($UID_OK,$UID_OK2,$UID_DEACT);
     insert into STATUS (ID,HOSTNAME,IPV4,OSPLATFORM,OSRELEASE,CLIENTVER,CSTATE,REGDATE)
       values ($UID_OK,'deploy-ok-host','10.0.0.1','Linux','Debian 12','0.1.0','OK',now()),
              ($UID_OK2,'deploy-ok2-host','10.0.0.3','Linux','Debian 12','0.1.0','OK',now()),
              ($UID_DEACT,'deploy-deact-host','10.0.0.2','Linux','Debian 12','0.1.0','DEACT',now());
     use CONTENT;
     create table if not exists PACKAGES (
       ID int(20) not null auto_increment,
       NAME tinytext not null,
       DESCRIPTION tinytext not null,
       CSET int(20) default null,
       SIZE tinytext default null,
       MAC tinyint(1) not null default 0,
       LIN tinyint(1) not null default 0,
       WIN tinyint(1) not null default 0,
       AUTHOR int(20) not null,
       CREATED datetime not null,
       MODIFIED datetime default null,
       EDITOR int(20) default null,
       REVISIONS int(20) default null,
       primary key (ID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     create table if not exists PKGFILES (
       ID int(20) not null auto_increment,
       PKGID int(20) not null,
       OS tinytext not null,
       FILEID int(20) not null,
       PATH tinytext not null,
       primary key (ID),
       key IDX_PKGFILES_PKG (PKGID),
       key IDX_PKGFILES_FILE (FILEID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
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
     delete from PKGFILES where PKGID in ($PKG_OK,$PKG_NOOS);
     delete from PACKAGES where ID in ($PKG_OK,$PKG_NOOS);
     insert into PACKAGES (ID,NAME,DESCRIPTION,AUTHOR,CREATED)
       values ($PKG_OK,'Deploy OK Pkg','Package with Linux files',1,now()),
              ($PKG_NOOS,'Deploy NoOS Pkg','Package with no Linux files',1,now());
     insert into PKGFILES (PKGID,OS,FILEID,PATH)
       values ($PKG_OK,'Linux',1,'app/bin/run'),
              ($PKG_OK,'Linux',2,'app/lib/lib.so'),
              ($PKG_NOOS,'Windows',3,'app\\bin\\run.exe');
     use SYSTEM;
     create table if not exists CONFIG (
       CKEY tinytext not null,
       CVAL tinytext not null
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     delete from CONFIG where CKEY = 'SID';
     insert into CONFIG (CKEY,CVAL) values ('SID','$SID');" \
    || { echo "SKIP - could not seed the scratch database"; exit 0; }

# --- console.conf for the built-in server (layout/db.php reads dbuser/dbpass)
cat > "$SCRATCH/console.conf" <<EOF
dbuser = $DBUSER
dbpass = $DBPASS
EOF

# --- router: a test-only session seeder plus pass-through to the real
# --- console files. /__test_session starts a PHP session carrying the given
# --- AUTH.SESSION SID (and the CSRF token the endpoint's gate expects) and
# --- answers with the session id and token.
cat > "$SCRATCH/router.php" <<'PHP'
<?php
$uri = parse_url($_SERVER['REQUEST_URI'], PHP_URL_PATH);
if ($uri === '/__test_session') {
    require getenv('CONSOLE_HTML') . '/layout/csrf.php';
    session_start();
    $_SESSION['SID'] = $_GET['sid'];
    luminum_csrf_token();
    header('Content-Type: application/json');
    echo json_encode(['session' => session_id(), 'csrf' => $_SESSION['CSRF']]);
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

# Seed the admin PHP session.
ADMIN_JSON=$(curl -s -c "$JAR_ADMIN" "$BASE/__test_session?sid=$SID_ADMIN")
ADMIN_CSRF=$(printf '%s' "$ADMIN_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["csrf"])' 2>/dev/null)
check "admin PHP session seeded with a CSRF token" $([ -n "$ADMIN_CSRF" ]; echo $?) "got: $ADMIN_JSON"

post() {
    # $1 = cookie jar, $2 = csrf header value (may be empty), $3 = JSON body
    curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$1" \
        -H "Content-Type: application/json" \
        ${2:+-H "X-CSRF-Token: $2"} \
        --data "$3" "$BASE/api/commands.php"
}

# --- gate 1: the session gate (no PHP session cookie at all) ---------------
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' \
    -H "Content-Type: application/json" \
    --data "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}" \
    "$BASE/api/commands.php")
check "unauthenticated POST rejected (401)" $([ "$code" = "401" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"

# --- gate 2: the CSRF gate ---------------------------------------------------
code=$(post "$JAR_ADMIN" "" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}")
check "POST without the CSRF token rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the CSRF rejection names the token" $(grep -q 'Invalid or missing CSRF token' "$SCRATCH/last.json"; echo $?)
code=$(post "$JAR_ADMIN" "deadbeef" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}")
check "POST with a foreign CSRF token rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"

# --- action gate -------------------------------------------------------------
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"bogus\"}")
check "unknown action rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the unknown-action rejection names the action" $(grep -q 'Unknown action: bogus' "$SCRATCH/last.json"; echo $?)

# --- target validation --------------------------------------------------------
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"abc\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}")
check "non-numeric target rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"1; drop table STATUS\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}")
check "injection-style target rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"980999\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}")
check "unknown client rejected (404)" $([ "$code" = "404" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_DEACT\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}")
check "deactivated client rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the deactivated rejection names the client" $(grep -q "Client $UID_DEACT is deactivated" "$SCRATCH/last.json"; echo $?)

# --- package validation -------------------------------------------------------
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": 0}")
check "zero pkgid rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": \"abc\"}")
check "non-numeric pkgid rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": 980999}")
check "unknown package rejected (404)" $([ "$code" = "404" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the unknown-package rejection names the pkgid" $(grep -q "No such package: 980999" "$SCRATCH/last.json"; echo $?)
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_NOOS}")
check "package with no files for the OS rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the no-files rejection names the OS" $(grep -q "has no files for Linux" "$SCRATCH/last.json"; echo $?)
# A rejected deploy enqueues nothing.
check "rejected deploys enqueued nothing" \
    $([ "$(dbq "select count(*) from CLIENTS.COMMANDS where TARGET='$UID_OK' and ACTION='deploy';")" = "0" ]; echo $?)

# --- the happy path: one PENDING row is enqueued ------------------------------
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK}")
check "valid deploy accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
python3 - "$SCRATCH/last.json" "$UID_OK" "$PKG_OK" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
assert data["ok"] is True, data
assert data["target"] == sys.argv[2], data
assert data["action"] == "deploy", data
assert data["pkgid"] == int(sys.argv[3]), data
assert data["package"] == "Deploy OK Pkg", data
assert isinstance(data["command"], int) and data["command"] > 0, data
assert isinstance(data["qid"], str) and len(data["qid"]) == 36, data
EOF
check "response carries ok/command/target/pkgid/qid" $? "$(cat "$SCRATCH/last.json")"
check "a PENDING deploy row was enqueued" \
    $([ "$(dbq "select count(*) from CLIENTS.COMMANDS where TARGET='$UID_OK' and ACTION='deploy' and STATUS='PENDING';")" = "1" ]; echo $?)
check "the row carries LUMY=core and the pkgid DATA" \
    $([ "$(dbq "select if(LUMY='core' and DATA like '%\"pkgid\":$PKG_OK%','yes','no') from CLIENTS.COMMANDS where TARGET='$UID_OK' and ACTION='deploy';")" = "yes" ]; echo $?)
check "the row carries a fresh QID (UUIDv4)" \
    $([ -n "$(dbq "select QID from CLIENTS.COMMANDS where TARGET='$UID_OK' and ACTION='deploy' and QID regexp '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';")" ]; echo $?)
check "a deploy without a batch is its own action (BATCH = its QID)" \
    $([ "$(dbq "select if(BATCH = QID, 'yes', 'no') from CLIENTS.COMMANDS where TARGET='$UID_OK' and ACTION='deploy';")" = "yes" ]; echo $?)
check "the row carries the enqueuing user (USERID = the console user)" \
    $([ "$(dbq "select USERID from CLIENTS.COMMANDS where TARGET='$UID_OK' and ACTION='deploy';")" = "$UID_ADMIN" ]; echo $?)

# --- the action history API (per-endpoint status, ?action= details) --------------
# The enqueued command's QID is the grant's aid; seed a P2PTRANSFERS row for
# it (as the broker's worker would from a p2p_progress report) and verify the
# API serves the action's derived statuses: the endpoint's status folded from
# the transfer rows (FETCHING -> Downloading), the action's New/Open/Complete
# status, the issuer (the enqueuing console user), and the per-endpoint list
# (the Action Info details page's data, served by the same endpoint narrowed
# with ?action=).
DEPLOY_QID=$(dbq "select QID from CLIENTS.COMMANDS where TARGET='$UID_OK' and ACTION='deploy';")
dbq "insert into CLIENTS.P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS) values ('$DEPLOY_QID',$UID_OK,1,'FETCHING',1024,2048,0,now()) on duplicate key update STATE='FETCHING',RECEIVED=1024,TOTAL=2048,SRCUID=0;"
code=$(curl -s -o "$SCRATCH/ah.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/actionhistory.php")
check "action history API renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$SCRATCH/ah.json" "$DEPLOY_QID" "$UID_OK" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
aid, uid = sys.argv[2], int(sys.argv[3])
a = next((x for x in data["actions"] if x["action"] == aid), None)
assert a is not None, "deploy missing from action history"
assert a["uid"] == uid, a
assert a["hostname"] == "deploy-ok-host", a
assert a["endpoints"] == 1, a
assert a["package"] == "Deploy OK Pkg", a
assert a["pkgid"] == int("980501"), a
assert a["status"] == "IN PROGRESS", a
assert a["actionstatus"] == "Open", a
assert a["issuer"] == "deployadmin", a
assert a["type"] == "Ad-Hoc", a
assert a["name"] is None and a["interval"] is None and a["distribute"] is None and a["description"] is None, a
assert a["reroutes"] == 0, a
assert a["source"] is None, a
assert a["created"] and a["created"].count("-") == 2, a
assert len(a["endpointlist"]) == 1, a
e = a["endpointlist"][0]
assert e["uid"] == uid, e
assert e["hostname"] == "deploy-ok-host", e
assert e["status"] == "Downloading", e
EOF
check "action history carries the derived statuses, the issuer, and the per-endpoint list" $? "$(cat "$SCRATCH/ah.json")"
code=$(curl -s -o "$SCRATCH/ah-action.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/actionhistory.php?action=$DEPLOY_QID")
check "action history ?action= renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "action history ?action= narrows to the named action" \
    $([ "$(python3 -c "import json;print(json.load(open('$SCRATCH/ah-action.json'))['count'])")" = "1" ] \
        && grep -q "$DEPLOY_QID" "$SCRATCH/ah-action.json"; echo $?)
code=$(curl -s -o "$SCRATCH/ah-action-unknown.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/actionhistory.php?action=00000000-0000-4000-8000-000000000000")
check "action history ?action= with an unknown id returns no actions" \
    $([ "$code" = "200" ] && [ "$(python3 -c "import json;print(json.load(open('$SCRATCH/ah-action-unknown.json'))['count'])")" = "0" ]; echo $?) "got: $code $(cat "$SCRATCH/ah-action-unknown.json")"

# A re-route (DATA.parent = the root's QID) is folded under the original: it
# is not a separate action, the re-route count is 1, and its (newer) transfer
# row for the file determines the endpoint's status (the most recent attempt
# wins) - here DONE, so the endpoint is Completed, the action is Complete,
# and the end date is set.
REROUTE_QID="11111111-2222-4333-8444-555566667777"
dbq "insert into CLIENTS.COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,BATCH,USERID,STATUS,CREATED) values ('$SID_ADMIN','$UID_OK','core','deploy','{\"pkgid\": $PKG_OK, \"parent\": \"$DEPLOY_QID\"}','$REROUTE_QID','$DEPLOY_QID',$UID_ADMIN,'PENDING',now());"
dbq "insert into CLIENTS.P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS) values ('$REROUTE_QID',$UID_OK,1,'DONE',2048,2048,0,now()) on duplicate key update STATE='DONE',RECEIVED=2048,TOTAL=2048,SRCUID=0;"
code=$(curl -s -o "$SCRATCH/ah2.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/actionhistory.php")
check "action history API re-renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$SCRATCH/ah2.json" "$DEPLOY_QID" "$REROUTE_QID" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
root, rr = sys.argv[2], sys.argv[3]
aids = [x["action"] for x in data["actions"]]
assert root in aids, "root deploy missing"
assert rr not in aids, "re-route must be folded under the original, not a separate action"
a = next(x for x in data["actions"] if x["action"] == root)
assert a["reroutes"] == 1, a
assert a["status"] == "DONE", a
assert a["actionstatus"] == "Closed", a
assert a["source"] == 0, a
assert a["ended"] is not None, a
assert len(a["endpointlist"]) == 1 and a["endpointlist"][0]["status"] == "Completed", a
EOF
check "action history folds the re-route under the original (Complete, reroutes 1)" $? "$(cat "$SCRATCH/ah2.json")"

# A fan-out deploy (the console's multi-select: one POST per endpoint, all
# carrying the same batch UUID) is one action with N endpoints: the API
# groups the rows under the batch, shows "N endpoints", and lists every
# endpoint (both still Waiting - no transfer report has landed).
FANOUT_BATCH="22222222-3333-4444-8555-666677778888"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK, \"batch\": \"$FANOUT_BATCH\"}")
check "fan-out deploy 1 accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK2\", \"action\": \"deploy\", \"pkgid\": $PKG_OK, \"batch\": \"$FANOUT_BATCH\"}")
check "fan-out deploy 2 accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "both fan-out rows carry the shared BATCH" \
    $([ "$(dbq "select count(*) from CLIENTS.COMMANDS where ACTION='deploy' and BATCH='$FANOUT_BATCH';")" = "2" ]; echo $?)
code=$(curl -s -o "$SCRATCH/ah3.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/actionhistory.php")
check "action history API re-renders after the fan-out (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$SCRATCH/ah3.json" "$FANOUT_BATCH" "$UID_OK" "$UID_OK2" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
batch, uid1, uid2 = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
a = next((x for x in data["actions"] if x["action"] == batch), None)
assert a is not None, "fan-out action missing"
assert a["endpoints"] == 2, a
assert a["hostname"] == "2 endpoints", a
assert a["uid"] is None, a
assert a["status"] == "PENDING", a
assert a["actionstatus"] == "New", a
assert a["issuer"] == "deployadmin", a
es = {e["uid"]: e for e in a["endpointlist"]}
assert set(es) == {uid1, uid2}, a
assert es[uid1]["hostname"] == "deploy-ok-host", a
assert es[uid2]["hostname"] == "deploy-ok2-host", a
assert all(e["status"] == "Waiting" for e in es.values()), a
EOF
check "the fan-out is one action with two Waiting endpoints" $? "$(cat "$SCRATCH/ah3.json")"
code=$(curl -s -o "$SCRATCH/ah3-action.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/actionhistory.php?action=$FANOUT_BATCH")
check "action history ?action= narrows to the fan-out action" \
    $([ "$code" = "200" ] && [ "$(python3 -c "import json;print(json.load(open('$SCRATCH/ah3-action.json'))['count'])")" = "1" ] \
        && grep -q "$FANOUT_BATCH" "$SCRATCH/ah3-action.json"; echo $?) "got: $code"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK, \"batch\": \"not-a-uuid\"}")
check "a deploy with an invalid batch is rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"

# --- the Deploy Action screen's name/description --------------------------------
# The deploy's own name and description (the Deploy Action screen's fields)
# are optional: a deploy without them keeps the legacy DATA shape (covered
# above - the history serves null), and a deploy with them carries them in
# the command's DATA, which the action history serves as the action's Name
# and Description.
NAMED_BATCH="33333333-4444-4555-8666-777788889999"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK, \"batch\": \"$NAMED_BATCH\", \"name\": \"Fleet Patch\", \"description\": \"Deploy the July patch set\"}")
check "a deploy with a name and description is accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the named row carries the name and description in its DATA" \
    $([ "$(dbq "select if(DATA like '%\\\"name\\\":\\\"Fleet Patch\\\"%' and DATA like '%\\\"description\\\":\\\"Deploy the July patch set\\\"%','yes','no') from CLIENTS.COMMANDS where BATCH='$NAMED_BATCH';")" = "yes" ]; echo $?)
code=$(curl -s -o "$SCRATCH/ah4.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/actionhistory.php?action=$NAMED_BATCH")
check "action history API re-renders after the named deploy (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$SCRATCH/ah4.json" "$NAMED_BATCH" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
a = next((x for x in data["actions"] if x["action"] == sys.argv[2]), None)
assert a is not None, "named deploy missing from action history"
assert a["name"] == "Fleet Patch", a
assert a["description"] == "Deploy the July patch set", a
assert a["package"] == "Deploy OK Pkg", a
EOF
check "the action history serves the action's name and description" $? "$(cat "$SCRATCH/ah4.json")"
# A name or description that is present but invalid is rejected (400) and
# enqueues nothing.
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK, \"name\": \"   \"}")
check "a blank name is rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the blank-name rejection names the field" $(grep -q 'Invalid name' "$SCRATCH/last.json"; echo $?)
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK, \"name\": \"$(python3 -c 'print("x" * 129)')\"}")
check "an over-long name is rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"target\": \"$UID_OK\", \"action\": \"deploy\", \"pkgid\": $PKG_OK, \"description\": \"$(python3 -c 'print("y" * 1025)')\"}")
check "an over-long description is rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the over-long description rejection names the field" $(grep -q 'Invalid description' "$SCRATCH/last.json"; echo $?)
check "rejected named deploys enqueued nothing" \
    $([ "$(dbq "select count(*) from CLIENTS.COMMANDS where ACTION='deploy' and DATA like '%\\\"name\\\"%';")" = "1" ]; echo $?)
code=$(curl -s -o "$SCRATCH/ah-post.json" -w '%{http_code}' -b "$JAR_ADMIN" -X POST "$BASE/api/actionhistory.php")
check "action history API rejects POST (405)" $([ "$code" = "405" ]; echo $?) "got: $code"

# --- method gate ----------------------------------------------------------------
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_ADMIN" \
    -H "X-CSRF-Token: $ADMIN_CSRF" "$BASE/api/commands.php")
check "GET rejected (405)" $([ "$code" = "405" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"

# --- the packages listing API ---------------------------------------------------
code=$(curl -s -o "$SCRATCH/pkgs.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/packages.php")
check "packages API renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$SCRATCH/pkgs.json" "$PKG_OK" "$PKG_NOOS" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
pkgs = {p["id"]: p for p in data["packages"]}
ok, noos = int(sys.argv[2]), int(sys.argv[3])
assert ok in pkgs and noos in pkgs, "seeded packages missing"
assert pkgs[ok]["name"] == "Deploy OK Pkg", pkgs[ok]
assert pkgs[ok]["os"] == ["Linux"], pkgs[ok]
assert pkgs[noos]["os"] == ["Windows"], pkgs[noos]
assert data["count"] == len(data["packages"]), data["count"]
EOF
check "packages API lists the catalog with per-package OSes" $? "$(cat "$SCRATCH/pkgs.json")"
# The listing is GET-only: a POST (the delete action's endpoint, covered by
# console_package_delete_test.sh) must clear the CSRF gate first.
code=$(curl -s -o "$SCRATCH/pkgs-get.json" -w '%{http_code}' -b "$JAR_ADMIN" -X POST "$BASE/api/packages.php")
check "packages API rejects a POST without the CSRF token (403)" $([ "$code" = "403" ]; echo $?) "got: $code"

echo "------------------------------------------------------------"
if [ "$FAILURES" -gt 0 ]; then
    echo "FAILED: $FAILURES check(s) failed"
    exit 1
fi
echo "All checks passed."
exit 0
