#!/usr/bin/env bash
# Console package delete endpoint test (the Packages page's Delete Selected
# button): serves the real server/console/html/api/packages.php (the POST
# ?action=delete branch) and admin/packages.php (the create form's POST
# handler, for the cumulative-size check) through PHP's built-in web server
# against a scratch MariaDB (the same /tmp/mysqld.sock test database the
# other DB-backed tests use) and verifies the delete producer's behavior:
#   - an unauthenticated request is a 401 (the _init.php session gate)
#   - a POST without the session's CSRF token is a 403 (CSRF gate)
#   - a ROLE > 2 session is a 403 (the role gate, matching package creation)
#   - an unknown action is a 400, a non-GET/non-POST a 405, and an empty or
#     malformed id list a 400
#   - a package assigned to a running deploy action is refused, not
#     deleted: a PENDING command (queued), a SENT command (published,
#     awaiting the client's ack), an ACKED command whose P2PTRANSFERS rows
#     are not all terminal (a FETCHING row), and an ACKED command with no
#     transfer report yet all block; a terminal command (EXPIRED) and an
#     ACKED command whose transfer rows are all DONE do not
#   - an unblocked package is deleted: the PACKAGES row, its PKGFILES
#     attachments, and - for every file no surviving package references -
#     the FILES catalog row, the file's PKGHOLDERS rows, and the blob in
#     the content-addressed store (a file shared with a surviving package
#     keeps its row, holders, and blob)
#   - an id that no longer exists is reported (notfound), not an error
#   - the create form's SIZE is the cumulative size of the package's files
#     across all OSes (a file attached to two OSes counts once)
#
# The AUTH.USERS / AUTH.SESSION / CLIENTS.COMMANDS / CLIENTS.P2PTRANSFERS /
# CONTENT.* rows are seeded with high IDs and PID-qualified session ids so
# a shared test database is left exactly as found (only this test's rows
# are removed on cleanup).
#
# Usage: bash tests/console_package_delete_test.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
[ -x "$(command -v php)" ]   || { echo "SKIP - php not available"; exit 0; }
php -m 2>/dev/null | grep -q '^mysqli$' || { echo "SKIP - PHP mysqli extension not available"; exit 0; }
[ -x "$(command -v curl)" ]  || { echo "SKIP - curl not available"; exit 0; }
[ -x "$(command -v mysql)" ] || { echo "SKIP - mysql client not available"; exit 0; }
[ -S /tmp/mysqld.sock ]      || { echo "SKIP - MariaDB not running at /tmp/mysqld.sock"; exit 0; }

PORT=14669
DBSOCK=/tmp/mysqld.sock
# High IDs keep the seeded rows clear of any real data in a shared test DB.
UID_ADMIN=980701
UID_OP=980702
SID_ADMIN="pdelad${UID_ADMIN}a"
SID_OP="pdelop${UID_OP}a"
PKG_A=980601
PKG_B=980602
PKG_C=980603
PKG_D=980604
PKG_E=980605
PKG_F=980606
PKG_G=980607
PKG_H=980608
PKG_I=980609
PKG_CUM=980610
FILE_1=980301
FILE_2=980302
FILE_3=980303
FILE_4=980304
FILE_5=980305
FILE_6=980306
FILE_7=980307
FILE_8=980308
FILE_9=980309
FILE_10=980310
FILE_11=980311
FILE_12=980312
CSET_ID=980801
UID_CLIENT=980410
QID_C="33333333-4444-4555-8666-777777777777"
QID_D="33333333-4444-4555-8666-777777777778"
QID_E="33333333-4444-4555-8666-777777777779"
QID_F="33333333-4444-4555-8666-77777777777a"
QID_G="33333333-4444-4555-8666-77777777777b"
QID_I="33333333-4444-4555-8666-77777777777c"

SCRATCH="$HOME/.lumconsole-pkgdel-test.$$"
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
         delete from CLIENTS.COMMANDS where TARGET = '$UID_CLIENT' and ACTION = 'deploy';
         delete from CLIENTS.P2PTRANSFERS where UID = $UID_CLIENT;
         delete from CONTENT.PKGFILES where PKGID in ($PKG_A,$PKG_B,$PKG_C,$PKG_D,$PKG_E,$PKG_F,$PKG_G,$PKG_H,$PKG_I,$PKG_CUM);
         delete from CONTENT.PACKAGES where ID in ($PKG_A,$PKG_B,$PKG_C,$PKG_D,$PKG_E,$PKG_F,$PKG_G,$PKG_H,$PKG_I,$PKG_CUM);
         delete from CONTENT.FILES where ID in ($FILE_1,$FILE_2,$FILE_3,$FILE_4,$FILE_5,$FILE_6,$FILE_7,$FILE_8,$FILE_9,$FILE_10,$FILE_11,$FILE_12);
         delete from CONTENT.PKGHOLDERS where FILEID in ($FILE_1,$FILE_3);
         delete from CONTENT.SETS where ID = $CSET_ID;
         drop user if exists '${DBUSER:-pkgdelst}'@'localhost';" 2>/dev/null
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
# --- blob per seeded FILES row, at files/{aa}/{bb}/{sha256}.
SHA_1=1111111111111111111111111111111111111111111111111111111111111111
SHA_2=2222222222222222222222222222222222222222222222222222222222222222
SHA_3=3333333333333333333333333333333333333333333333333333333333333333
SHA_4=4444444444444444444444444444444444444444444444444444444444444444
SHA_5=5555555555555555555555555555555555555555555555555555555555555555
SHA_6=6666666666666666666666666666666666666666666666666666666666666666
SHA_7=7777777777777777777777777777777777777777777777777777777777777777
SHA_8=8888888888888888888888888888888888888888888888888888888888888888
SHA_9=9999999999999999999999999999999999999999999999999999999999999999
SHA_10=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
SHA_11=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
SHA_12=c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3
for sha in "$SHA_1" "$SHA_2" "$SHA_3" "$SHA_4" "$SHA_5" "$SHA_6" "$SHA_7" "$SHA_8" "$SHA_9" "$SHA_10" "$SHA_11" "$SHA_12"; do
    mkdir -p "$SCRATCH/content/files/${sha:0:2}/${sha:2:2}"
    printf 'blob' > "$SCRATCH/content/files/${sha:0:2}/${sha:2:2}/$sha"
done

# --- scratch database: the endpoints hardcode the AUTH, CLIENTS, CONTENT, and
# --- SYSTEM database names, so the tables must live there. create-if-not-
# --- exists + unique seed IDs keep a shared test database usable. The PHP
# --- side connects as a dedicated user (layout/db.php's conf parser cannot
# --- express an empty password, so root's blank one would not work).
DBUSER="pkgdelst"
DBPASS="pkgdelstpw"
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
     delete from SESSION where SID in ('$SID_ADMIN','$SID_OP');
     delete from USERS where ID in ($UID_ADMIN,$UID_OP);
     insert into USERS (ID,USERNAME,FULLNAME,PASSWORD,PHONE,TYPE,ROLE,REGDATE,ENABLED)
       values ($UID_ADMIN,'pkgdeladmin','Pkg Del Admin','x','','console',1,now(),1),
              ($UID_OP,'pkgdelop','Pkg Del Operator','x','','console',3,now(),1);
     insert into SESSION (ID,SID,START,EXPIRES)
       values ($UID_ADMIN,'$SID_ADMIN',now(),date_add(now(),interval 1 hour)),
              ($UID_OP,'$SID_OP',now(),date_add(now(),interval 1 hour));
     use CLIENTS;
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
     delete from COMMANDS where TARGET = '$UID_CLIENT' and ACTION = 'deploy';
     delete from P2PTRANSFERS where UID = $UID_CLIENT;
     insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,BATCH,USERID,STATUS,CREATED)
       values ('$SID_ADMIN','$UID_CLIENT','core','deploy','{\"pkgid\": $PKG_C}','$QID_C','$QID_C',$UID_ADMIN,'PENDING',now()),
              ('$SID_ADMIN','$UID_CLIENT','core','deploy','{\"pkgid\": $PKG_D}','$QID_D','$QID_D',$UID_ADMIN,'SENT',now()),
              ('$SID_ADMIN','$UID_CLIENT','core','deploy','{\"pkgid\": $PKG_E}','$QID_E','$QID_E',$UID_ADMIN,'ACKED',now()),
              ('$SID_ADMIN','$UID_CLIENT','core','deploy','{\"pkgid\": $PKG_F}','$QID_F','$QID_F',$UID_ADMIN,'ACKED',now()),
              ('$SID_ADMIN','$UID_CLIENT','core','deploy','{\"pkgid\": $PKG_G}','$QID_G','$QID_G',$UID_ADMIN,'EXPIRED',now()),
              ('$SID_ADMIN','$UID_CLIENT','core','deploy','{\"pkgid\": $PKG_I}','$QID_I','$QID_I',$UID_ADMIN,'ACKED',now());
     insert into P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS)
       values ('$QID_E',$UID_CLIENT,$FILE_6,'FETCHING',1024,4000,0,now()),
              ('$QID_F',$UID_CLIENT,$FILE_7,'DONE',7000,7000,0,now());
     use CONTENT;
     create table if not exists SETS (
       ID int(20) not null auto_increment,
       NAME tinytext not null,
       primary key (ID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     create table if not exists PACKAGES (
       ID int(20) not null auto_increment,
       NAME tinytext not null,
       DESCRIPTION tinytext not null,
       DOWNLOADTIMEOUT tinytext not null default '2M',
       COMPLETIONTIMEOUT tinytext not null default '5M',
       CSET int(20) default null,
       CATEGORY int(20) default null,
       SIZE tinytext default null,
       MAC tinyint(1) not null default 0,
       LIN tinyint(1) not null default 0,
       WIN tinyint(1) not null default 0,
       MSCRIPT tinytext default null,
       LSCRIPT tinytext default null,
       WSCRIPT tinytext default null,
       AUTHOR int(20) not null,
       CREATED datetime not null,
       MODIFIED datetime default null,
       EDITOR int(20) default null,
       REVISIONS int(20) default null,
       primary key (ID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     -- A PACKAGES table left by an earlier test may lack the create-form
     -- columns; add the missing ones (the create handler inserts them all).
     set @pkg_mig = (
       select coalesce(group_concat(stmt order by ord), 'select 1')
       from (
         select 1 as ord, 'add column DOWNLOADTIMEOUT tinytext not null default ''2M'' after DESCRIPTION' as stmt
           where not exists (select 1 from information_schema.COLUMNS where TABLE_SCHEMA = 'CONTENT' and TABLE_NAME = 'PACKAGES' and COLUMN_NAME = 'DOWNLOADTIMEOUT')
         union all
         select 2, 'add column COMPLETIONTIMEOUT tinytext not null default ''5M'' after DOWNLOADTIMEOUT'
           where not exists (select 1 from information_schema.COLUMNS where TABLE_SCHEMA = 'CONTENT' and TABLE_NAME = 'PACKAGES' and COLUMN_NAME = 'COMPLETIONTIMEOUT')
         union all
         select 3, 'add column CATEGORY int(20) default null after CSET'
           where not exists (select 1 from information_schema.COLUMNS where TABLE_SCHEMA = 'CONTENT' and TABLE_NAME = 'PACKAGES' and COLUMN_NAME = 'CATEGORY')
         union all
         select 4, 'add column MSCRIPT tinytext default null after WIN'
           where not exists (select 1 from information_schema.COLUMNS where TABLE_SCHEMA = 'CONTENT' and TABLE_NAME = 'PACKAGES' and COLUMN_NAME = 'MSCRIPT')
         union all
         select 5, 'add column LSCRIPT tinytext default null after MSCRIPT'
           where not exists (select 1 from information_schema.COLUMNS where TABLE_SCHEMA = 'CONTENT' and TABLE_NAME = 'PACKAGES' and COLUMN_NAME = 'LSCRIPT')
         union all
         select 6, 'add column WSCRIPT tinytext default null after LSCRIPT'
           where not exists (select 1 from information_schema.COLUMNS where TABLE_SCHEMA = 'CONTENT' and TABLE_NAME = 'PACKAGES' and COLUMN_NAME = 'WSCRIPT')
       ) m
     );
     set @pkg_sql = if(@pkg_mig = 'select 1', 'select 1', concat('alter table PACKAGES ', @pkg_mig));
     prepare pkg_ps from @pkg_sql; execute pkg_ps; deallocate prepare pkg_ps;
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
     create table if not exists PKGHOLDERS (
       ID int(20) not null auto_increment,
       FILEID int(20) not null,
       UID int(20) not null,
       SOURCE tinytext not null,
       TS datetime not null,
       primary key (ID),
       unique key UQ_PKGHOLDERS (FILEID,UID)
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     delete from SETS where ID = $CSET_ID;
     delete from PKGFILES where PKGID in ($PKG_A,$PKG_B,$PKG_C,$PKG_D,$PKG_E,$PKG_F,$PKG_G,$PKG_H,$PKG_I,$PKG_CUM);
     delete from PACKAGES where ID in ($PKG_A,$PKG_B,$PKG_C,$PKG_D,$PKG_E,$PKG_F,$PKG_G,$PKG_H,$PKG_I,$PKG_CUM);
     delete from FILES where ID in ($FILE_1,$FILE_2,$FILE_3,$FILE_4,$FILE_5,$FILE_6,$FILE_7,$FILE_8,$FILE_9,$FILE_10,$FILE_11,$FILE_12);
     delete from PKGHOLDERS where FILEID in ($FILE_1,$FILE_3);
     insert into SETS (ID,NAME) values ($CSET_ID,'Pkg Del Set');
     insert into PACKAGES (ID,NAME,DESCRIPTION,CSET,AUTHOR,CREATED)
       values ($PKG_A,'Del A','Exclusive plus shared file',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_B,'Del B','Shared with the survivor',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_C,'Block Pending','PENDING deploy command',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_D,'Block Sent','SENT deploy command',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_E,'Block Fetching','ACKED deploy, transfer in flight',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_F,'Done Ack','ACKED deploy, transfer complete',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_G,'Expired Cmd','EXPIRED deploy command',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_H,'Survivor','Keeps the shared file alive',$CSET_ID,$UID_ADMIN,now()),
              ($PKG_I,'Block NoReport','ACKED deploy, no transfer report yet',$CSET_ID,$UID_ADMIN,now());
     insert into FILES (ID,SHA256,SIZE,NAME,VIA,STAGED)
       values ($FILE_1,'$SHA_1',1000,'f1.bin','http',now()),
              ($FILE_2,'$SHA_2',2000,'f2.bin','http',now()),
              ($FILE_3,'$SHA_3',3000,'f3.bin','http',now()),
              ($FILE_4,'$SHA_4',4000,'f4.bin','http',now()),
              ($FILE_5,'$SHA_5',5000,'f5.bin','http',now()),
              ($FILE_6,'$SHA_6',6000,'f6.bin','http',now()),
              ($FILE_7,'$SHA_7',7000,'f7.bin','http',now()),
              ($FILE_8,'$SHA_8',8000,'f8.bin','http',now()),
              ($FILE_9,'$SHA_9',9000,'f9.bin','http',now()),
              ($FILE_10,'$SHA_10',1000,'f10.bin','http',now()),
              ($FILE_11,'$SHA_11',2000,'f11.bin','http',now()),
              ($FILE_12,'$SHA_12',3000,'f12.bin','http',now());
     insert into PKGFILES (PKGID,OS,FILEID,PATH)
       values ($PKG_A,'Linux',$FILE_1,'f1.bin'),
              ($PKG_A,'Linux',$FILE_2,'f2.bin'),
              ($PKG_B,'macOS',$FILE_2,'f2.bin'),
              ($PKG_B,'macOS',$FILE_3,'f3.bin'),
              ($PKG_C,'Linux',$FILE_4,'f4.bin'),
              ($PKG_D,'Linux',$FILE_5,'f5.bin'),
              ($PKG_E,'Linux',$FILE_6,'f6.bin'),
              ($PKG_F,'Linux',$FILE_7,'f7.bin'),
              ($PKG_G,'Linux',$FILE_8,'f8.bin'),
              ($PKG_H,'Windows',$FILE_3,'f3.bin'),
              ($PKG_I,'Linux',$FILE_9,'f9.bin');
     insert into PKGHOLDERS (FILEID,UID,SOURCE,TS)
       values ($FILE_1,$UID_CLIENT,'server',now()),
              ($FILE_3,$UID_CLIENT,'server',now());
     use SYSTEM;
     create table if not exists CONFIG (
       CKEY tinytext not null,
       CVAL tinytext not null
     ) engine=InnoDB default charset=utf8mb4 collate=utf8mb4_general_ci;
     delete from CONFIG where CKEY = 'SID';
     insert into CONFIG (CKEY,CVAL) values ('SID','$SID_ADMIN');" \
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
ADMIN_JSON=$(curl -s -c "$JAR_ADMIN" "$BASE/__test_session?sid=$SID_ADMIN")
ADMIN_CSRF=$(printf '%s' "$ADMIN_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["csrf"])' 2>/dev/null)
check "admin PHP session seeded with a CSRF token" $([ -n "$ADMIN_CSRF" ]; echo $?) "got: $ADMIN_JSON"
OP_JSON=$(curl -s -c "$JAR_OP" "$BASE/__test_session?sid=$SID_OP")
OP_CSRF=$(printf '%s' "$OP_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["csrf"])' 2>/dev/null)
check "operator PHP session seeded with a CSRF token" $([ -n "$OP_CSRF" ]; echo $?) "got: $OP_JSON"

post() {
    # $1 = cookie jar, $2 = csrf header value (may be empty), $3 = JSON body
    curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$1" \
        -H "Content-Type: application/json" \
        ${2:+-H "X-CSRF-Token: $2"} \
        --data "$3" "$BASE/api/packages.php?action=delete"
}

# --- gate 1: the session gate (no PHP session cookie at all) ---------------
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' \
    -H "Content-Type: application/json" \
    --data "{\"ids\": [$PKG_A]}" \
    "$BASE/api/packages.php?action=delete")
check "unauthenticated POST rejected (401)" $([ "$code" = "401" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"

# --- gate 2: the CSRF gate ---------------------------------------------------
code=$(post "$JAR_ADMIN" "" "{\"ids\": [$PKG_A]}")
check "POST without the CSRF token rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the CSRF rejection names the token" $(grep -q 'Invalid or missing CSRF token' "$SCRATCH/last.json"; echo $?)
code=$(post "$JAR_ADMIN" "deadbeef" "{\"ids\": [$PKG_A]}")
check "POST with a foreign CSRF token rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"

# --- gate 3: the role gate (ROLE 3 cannot delete) ----------------------------
code=$(post "$JAR_OP" "$OP_CSRF" "{\"ids\": [$PKG_A]}")
check "ROLE 3 session rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the role rejection names the role" $(grep -q 'Insufficient role' "$SCRATCH/last.json"; echo $?)

# --- action / body gates ------------------------------------------------------
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_ADMIN" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $ADMIN_CSRF" \
    --data "{\"ids\": [$PKG_A]}" "$BASE/api/packages.php?action=bogus")
check "unknown action rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the unknown-action rejection names the action" $(grep -q 'Unknown action: bogus' "$SCRATCH/last.json"; echo $?)
code=$(curl -s -o "$SCRATCH/last.json" -w '%{http_code}' -b "$JAR_ADMIN" \
    -X PUT -H "Content-Type: application/json" -H "X-CSRF-Token: $ADMIN_CSRF" \
    --data "{\"ids\": [$PKG_A]}" "$BASE/api/packages.php?action=delete")
check "non-POST request rejected (405)" $([ "$code" = "405" ]; echo $?) "got: $code"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"ids\": []}")
check "empty id list rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"ids\": [\"abc\", 0, -3]}")
check "malformed id list rejected (400)" $([ "$code" = "400" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the rejected requests deleted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where ID in ($PKG_A,$PKG_B,$PKG_C,$PKG_D,$PKG_E,$PKG_F,$PKG_G,$PKG_H,$PKG_I);")" = "9" ]; echo $?)

# --- the mixed delete: unblocked packages go, running-action packages stay ---
# A and B are free (their files F1/F2 are exclusive to the pair, F3 is shared
# with the surviving package H); F (ACKED, transfer DONE) and G (EXPIRED
# command) are terminal and go; C (PENDING), D (SENT), E (ACKED + FETCHING),
# and I (ACKED, no report) are running and must be refused; 980999 is gone.
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"ids\": [$PKG_A, $PKG_B, $PKG_F, $PKG_G, 980999]}")
check "mixed delete accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
python3 - "$SCRATCH/last.json" "$PKG_A" "$PKG_B" "$PKG_F" "$PKG_G" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
a, b, f, g = (int(x) for x in sys.argv[2:6])
assert data["ok"] is True, data
got = sorted(x["id"] for x in data["deleted"])
assert got == sorted([a, b, f, g]), data
assert sorted(x["name"] for x in data["deleted"]) == sorted(["Del A", "Del B", "Done Ack", "Expired Cmd"]), data
assert data["blocked"] == [], data
assert data["notfound"] == [980999], data
assert data["files"] == 4, data  # F1, F2 (both owners deleted), F7, F8
EOF
check "response reports the deleted ids/names, no blocked, the unknown id, and 4 files" $? "$(cat "$SCRATCH/last.json")"
check "the four unblocked package rows are gone" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where ID in ($PKG_A,$PKG_B,$PKG_F,$PKG_G);")" = "0" ]; echo $?)
check "the four running/terminal-blocked-or-surviving rows remain" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where ID in ($PKG_C,$PKG_D,$PKG_E,$PKG_H,$PKG_I);")" = "5" ]; echo $?)
check "the deleted packages' PKGFILES rows are gone" \
    $([ "$(dbq "select count(*) from CONTENT.PKGFILES where PKGID in ($PKG_A,$PKG_B,$PKG_F,$PKG_G);")" = "0" ]; echo $?)
check "the exclusive FILES rows (F1, F2, F7, F8) are deleted" \
    $([ "$(dbq "select count(*) from CONTENT.FILES where ID in ($FILE_1,$FILE_2,$FILE_7,$FILE_8);")" = "0" ]; echo $?)
check "the shared file F3 (still referenced by the survivor) keeps its row" \
    $([ "$(dbq "select count(*) from CONTENT.FILES where ID = $FILE_3;")" = "1" ]; echo $?)
check "the deleted file F1's PKGHOLDERS row is gone" \
    $([ "$(dbq "select count(*) from CONTENT.PKGHOLDERS where FILEID = $FILE_1;")" = "0" ]; echo $?)
check "the surviving file F3's PKGHOLDERS row remains" \
    $([ "$(dbq "select count(*) from CONTENT.PKGHOLDERS where FILEID = $FILE_3;")" = "1" ]; echo $?)
check "the deleted files' blobs are unlinked from the store" \
    $([ ! -e "$SCRATCH/content/files/${SHA_1:0:2}/${SHA_1:2:2}/$SHA_1" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_2:0:2}/${SHA_2:2:2}/$SHA_2" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_7:0:2}/${SHA_7:2:2}/$SHA_7" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_8:0:2}/${SHA_8:2:2}/$SHA_8" ]; echo $?)
check "the surviving file F3's blob remains in the store" \
    $([ -e "$SCRATCH/content/files/${SHA_3:0:2}/${SHA_3:2:2}/$SHA_3" ]; echo $?)

# --- the blocked packages: a delete naming only them deletes nothing ---------
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"ids\": [$PKG_C, $PKG_D, $PKG_E, $PKG_I]}")
check "blocked-only delete accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
python3 - "$SCRATCH/last.json" "$PKG_C" "$PKG_D" "$PKG_E" "$PKG_I" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
c, d, e, i = (int(x) for x in sys.argv[2:6])
assert data["ok"] is True, data
assert data["deleted"] == [], data
assert sorted(x["id"] for x in data["blocked"]) == sorted([c, d, e, i]), data
assert all(x["reason"] == "assigned to a running action" for x in data["blocked"]), data
assert data["notfound"] == [], data
assert data["files"] == 0, data
EOF
check "response reports all four blocked with the running-action reason" $? "$(cat "$SCRATCH/last.json")"
check "the blocked packages were not deleted" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where ID in ($PKG_C,$PKG_D,$PKG_E,$PKG_I);")" = "4" ]; echo $?)
check "the blocked packages' files were not touched" \
    $([ "$(dbq "select count(*) from CONTENT.FILES where ID in ($FILE_4,$FILE_5,$FILE_6,$FILE_9);")" = "4" ]; echo $?)

# --- the actions resolve: the same packages then delete ----------------------
# C's command expires, D's and I's commands get their terminal transfer
# reports, and E's in-flight row completes - every action is terminal now.
dbq "update CLIENTS.COMMANDS set STATUS = 'EXPIRED' where QID = '$QID_C';
     update CLIENTS.COMMANDS set STATUS = 'ACKED' where QID = '$QID_D';
     insert into CLIENTS.P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS)
       values ('$QID_D',$UID_CLIENT,$FILE_5,'DONE',5000,5000,0,now());
     update CLIENTS.P2PTRANSFERS set STATE = 'DONE', RECEIVED = 6000 where AID = '$QID_E' and FILEID = $FILE_6;
     insert into CLIENTS.P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS)
       values ('$QID_I',$UID_CLIENT,$FILE_9,'DONE',9000,9000,0,now());"
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"ids\": [$PKG_C, $PKG_D, $PKG_E, $PKG_I]}")
check "post-resolution delete accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
python3 - "$SCRATCH/last.json" "$PKG_C" "$PKG_D" "$PKG_E" "$PKG_I" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
c, d, e, i = (int(x) for x in sys.argv[2:6])
assert data["ok"] is True, data
assert sorted(x["id"] for x in data["deleted"]) == sorted([c, d, e, i]), data
assert data["blocked"] == [], data
assert data["files"] == 4, data  # F4, F5, F6, F9
EOF
check "response reports all four deleted and 4 files" $? "$(cat "$SCRATCH/last.json")"
check "only the survivor package remains in the catalog" \
    $([ "$(dbq "select ID from CONTENT.PACKAGES where ID in ($PKG_A,$PKG_B,$PKG_C,$PKG_D,$PKG_E,$PKG_F,$PKG_G,$PKG_H,$PKG_I);")" = "$PKG_H" ]; echo $?)
check "the resolved packages' FILES rows and blobs are gone" \
    $([ "$(dbq "select count(*) from CONTENT.FILES where ID in ($FILE_4,$FILE_5,$FILE_6,$FILE_9);")" = "0" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_4:0:2}/${SHA_4:2:2}/$SHA_4" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_9:0:2}/${SHA_9:2:2}/$SHA_9" ]; echo $?)

# --- the create form's SIZE is cumulative across all OSes ---------------------
# A package with F10+F11 for Linux and F11+F12 for macOS (F11 attached to two
# OSes) must store SIZE = 1000 + 2000 + 3000 = 6000: the sum of the package's
# files across every OS, each file counted once.
code=$(curl -s -D "$SCRATCH/create.hdr" -o /dev/null -w '%{http_code}' -b "$JAR_ADMIN" \
    -d "csrf=$ADMIN_CSRF" \
    -d "pkgname=Cum Size Pkg" \
    -d "pkgdesc=Multi-OS cumulative size" \
    -d "timeout=2" -d "tint=min" \
    -d "dtimeout=5" -d "ctint=min" \
    -d "contentset=$CSET_ID" -d "category=none" \
    -d "leselect=1" -d "meselect=1" \
    -d "lfiles[]=$FILE_10" -d "lfiles[]=$FILE_11" \
    -d "mfiles[]=$FILE_11" -d "mfiles[]=$FILE_12" \
    "$BASE/admin/packages.php")
check "create form POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "the create redirect lands on the package list" \
    $(grep -qi "Location:.*view=packages" "$SCRATCH/create.hdr" 2>/dev/null \
        && ! grep -qi "err=" "$SCRATCH/create.hdr" 2>/dev/null; echo $?)
CUM_ID=$(dbq "select ID from CONTENT.PACKAGES where NAME = 'Cum Size Pkg';")
check "the cumulative-size package was saved" $([ -n "$CUM_ID" ]; echo $?)
check "SIZE is the cumulative size of the files across all OSes (6000)" \
    $([ "$(dbq "select SIZE from CONTENT.PACKAGES where NAME = 'Cum Size Pkg';")" = "6000" ]; echo $?)
check "the PKGFILES rows carry the per-OS attachments (4 rows)" \
    $([ "$(dbq "select count(*) from CONTENT.PKGFILES where PKGID = $CUM_ID;")" = "4" ]; echo $?)
# And the delete endpoint cleans it up: all three files are exclusive to it.
code=$(post "$JAR_ADMIN" "$ADMIN_CSRF" "{\"ids\": [$CUM_ID]}")
check "cumulative-size package delete accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$SCRATCH/last.json")"
check "the cumulative-size package and its three files are gone" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where NAME = 'Cum Size Pkg';")" = "0" ] \
        && [ "$(dbq "select count(*) from CONTENT.FILES where ID in ($FILE_10,$FILE_11,$FILE_12);")" = "0" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_10:0:2}/${SHA_10:2:2}/$SHA_10" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_11:0:2}/${SHA_11:2:2}/$SHA_11" ] \
        && [ ! -e "$SCRATCH/content/files/${SHA_12:0:2}/${SHA_12:2:2}/$SHA_12" ]; echo $?)

# --- the GET listing still works (the delete branch must not shadow it) ------
code=$(curl -s -o "$SCRATCH/list.json" -w '%{http_code}' -b "$JAR_ADMIN" "$BASE/api/packages.php")
check "GET package listing still renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "the listing carries the survivor package" $(grep -q '"Survivor"' "$SCRATCH/list.json"; echo $?)

if [ "$FAILURES" -gt 0 ]; then
    echo "console_package_delete_test: $FAILURES check(s) FAILED"
    exit 1
fi
echo "console_package_delete_test: all checks passed"
