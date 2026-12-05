#!/usr/bin/env bash
# Deployment proof (protocol 4, 7, 9): runs the real installer into a fresh
# root against an isolated MariaDB, starts mosquitto + the broker (which forks
# the MQTT worker), and drives a freshly-registered client end to end:
#   - register over the direct channel (10465)
#   - consume the MQTT creds (uid/sid/mqtthost/mqttport/mqttsecret/serverpubkey)
#     from the signed registration response -- no pre-seeded config
#   - connect to mosquitto (8883) over TLS
#   - check-ins update CLIENTS.STATUS via the worker
#   - a COMMANDS outbox row is published by the worker, verified by the client,
#     and marked ACKED on the client's response
#   - the web console (nginx + php-fpm) serves the logged-in admin: the
#     unauthenticated API is rejected (401), the login issues a session, and
#     /api/clients.php + the Endpoint Status page show the registered client
#
# This proves the whole installer -> broker -> mosquitto -> client -> console
# path, which the isolated scratch tests (mqtt_client_test.sh,
# mqtt_worker_test.sh) do not cover because they pre-seed the client config
# and stand in for the broker.
#
# The installer uses fixed database names (SYSTEM/CLIENTS/...), so this test
# runs it against a throwaway MariaDB to avoid clobbering the dev install.
#
# Usage: bash tests/deploy_test.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
CLIENT_BIN="$REPO/client/target/debug/LuminumClient"
SETUP="$REPO/server/setup.pl"
PERL_LIBS="$REPO/server/lib${PERL5LIB:+:$PERL5LIB}"
# The installer requires root; this test drives it as an unprivileged
# user, so use the test escape hatch.
export LUMINUM_SETUP_ALLOW_NONROOT=1

# --- prerequisites -----------------------------------------------------------
[ -x "$CLIENT_BIN" ] || { echo "SKIP - client binary not built at $CLIENT_BIN"; exit 0; }
[ -x "$(command -v mosquitto)" ]          || { echo "SKIP - mosquitto not available"; exit 0; }
[ -x "$(command -v mariadbd)" ]           || { echo "SKIP - mariadbd not available"; exit 0; }
[ -x "$(command -v mariadb-install-db)" ] || { echo "SKIP - mariadb-install-db not available"; exit 0; }
[ -x "$(command -v openssl)" ]            || { echo "SKIP - openssl not available"; exit 0; }
PERL5LIB="$PERL_LIBS" perl -e 'use Luminum::Setup; use Luminum::MQTT;' 2>/dev/null \
    || { echo "SKIP - Perl dependencies for the installer/worker are missing"; exit 0; }

# --- scratch layout (all under one dir, removed on clean exit) ---------------
RUN="$HOME/.lumdeploy-test.$$"
DBDIR="$RUN/mariadb"
DBSOCK="$RUN/mysqld.sock"
DBPORT=33071
ROOT="$RUN/install"
HOME_TEST="$RUN/clienthome"
LPORT=10465
WPORT=8443
MPORT=8883
SHOST=127.0.0.1
LADDR=127.0.0.1
ADMINPASS="consolepass123"
BLOG="$ROOT/log/broker.log"
FAILURES=0
MARIADB_PID=""; MOSQ_PID=""; BROKER_PID=""; CLIENT_PID=""

check() {
    local name="$1" ok="$2" detail="${3:-}"
    if [ "$ok" -eq 0 ]; then
        echo "ok   - $name"
    else
        FAILURES=$((FAILURES + 1))
        echo "FAIL - $name${detail:+ ($detail)}"
    fi
}

dbq() {
    mysql --socket="$DBSOCK" -u root -N -e "$1" 2>/dev/null
}

cfgval() {
    python3 - "$1" "$HOME_TEST" <<'EOF'
import sqlite3, sys
try:
    conn = sqlite3.connect(sys.argv[2] + "/config/client.conf.db")
    row = conn.execute("select VALUE from CONFIG where KEY=?", (sys.argv[1],)).fetchone()
    print(row[0] if row else "")
except Exception:
    print("")
EOF
}

cleanup() {
    [ -n "$CLIENT_PID" ] && kill -9 "$CLIENT_PID" 2>/dev/null
    # Web console first (nginx, then php-fpm via the generated stop script).
    [ -x "$ROOT/bin/stop-web" ] && "$ROOT/bin/stop-web" >/dev/null 2>&1
    if [ -n "$BROKER_PID" ]; then "$ROOT/bin/stop-broker" 2>/dev/null; kill "$BROKER_PID" 2>/dev/null; fi
    if [ -n "$MOSQ_PID" ]; then "$ROOT/bin/stop-mosquitto" 2>/dev/null; kill "$MOSQ_PID" 2>/dev/null; fi
    if [ -n "$MARIADB_PID" ]; then
        mysqladmin --socket="$DBSOCK" -u root shutdown 2>/dev/null
        kill "$MARIADB_PID" 2>/dev/null
    fi
    if [ "$FAILURES" -gt 0 ]; then
        echo "Artifacts left in $RUN for inspection."
    else
        rm -rf "$RUN"
    fi
}
trap cleanup EXIT

mkdir -p "$RUN" || exit 1

# --- isolated MariaDB (fresh datadir; keeps the proof off the dev install) ---
mariadb-install-db --datadir="$DBDIR" --auth-root-authentication-method=normal \
    > "$RUN/mariadb-init.log" 2>&1 \
    || { echo "SKIP - could not initialize the isolated MariaDB"; exit 0; }
mariadbd --datadir="$DBDIR" --socket="$DBSOCK" --port=$DBPORT \
    --pid-file="$RUN/mariadb.pid" > "$RUN/mariadb.log" 2>&1 &
MARIADB_PID=$!
ready=1
for i in $(seq 1 60); do [ -S "$DBSOCK" ] && { ready=0; break; }; sleep 0.25; done
check "isolated MariaDB is up" "$ready" "see $RUN/mariadb.log"
[ "$ready" -eq 0 ] || exit 1

# --- run the installer (provision only; services are started manually) -------
PERL5LIB="$PERL_LIBS" perl "$SETUP" --noninteractive --yes --no-start \
    --install-root "$ROOT" \
    --shost "$SHOST" --laddr "$LADDR" --lport $LPORT --wport $WPORT \
    --dbsocket "$DBSOCK" --dbadmin root \
    --adminpass "$ADMINPASS" \
    --perl5lib "$PERL_LIBS" \
    --srcdir "$REPO/server" \
    > "$RUN/setup.log" 2>&1
check "installer completed (provisioning)" $([ $? -eq 0 ]; echo $?) "see $RUN/setup.log"

# --- content store permissions (shared between the broker and the web user) --
# The HTTP upload's finish action (php-fpm, the web user) moves files into
# the content-addressed store, and the broker (root) does the same from the
# staging scan: content/files must be setgid + group-writable, and the
# {aa}/{bb} subdirectories either side creates must stay writable by both.
# A store dir that is only root-writable is exactly the "Unable to create
# the repository store directory" upload failure. The installer only sets
# this layout when it runs as root (it cannot know the web user otherwise),
# so these checks apply to root-driven installs only - an unprivileged test
# install is single-user and the store is trivially writable.
if [ "$(id -u)" = 0 ] && id www-data >/dev/null 2>&1; then
    check "content store: content/files is setgid + group-writable (2770)" \
        $([ "$(stat -c %a "$ROOT/content/files")" = "2770" ]; echo $?) \
        "mode=$(stat -c %a "$ROOT/content/files" 2>/dev/null)"
    su -s /bin/sh www-data -c "mkdir -p '$ROOT/content/files/be/ef'" 2>/dev/null
    check "content store: the web user can create {aa}/{bb} store dirs" \
        $([ -d "$ROOT/content/files/be/ef" ]; echo $?)
    check "content store: a web-created store dir inherits the web group" \
        $([ "$(stat -c %G "$ROOT/content/files/be/ef" 2>/dev/null)" = "www-data" ]; echo $?) \
        "group=$(stat -c %G "$ROOT/content/files/be/ef" 2>/dev/null)"
    # The broker's shape: root creates the dirs, setgid + group-writable
    # (Repo.pm's make_path + chmod 02770).
    mkdir -p "$ROOT/content/files/ca" && chmod 02770 "$ROOT/content/files/ca" && mkdir -m 02770 "$ROOT/content/files/ca/fe"
    su -s /bin/sh www-data -c "touch '$ROOT/content/files/ca/fe/blob'" 2>/dev/null
    check "content store: the web user can add to a broker-created dir" \
        $([ -f "$ROOT/content/files/ca/fe/blob" ]; echo $?)
else
    check "content store: cross-user checks skipped (installer not run as root, or no www-data)" 0
fi

# --- verify the installer's mosquitto provisioning ---------------------------
check "mosquitto.conf was generated" $([ -s "$ROOT/config/mosquitto/mosquitto.conf" ]; echo $?)
check "mosquitto TLS leaf was generated" $([ -s "$ROOT/config/ssl/mosquitto.crt" ]; echo $?)
openssl verify -CAfile "$ROOT/config/ssl/luminum-ca.crt" "$ROOT/config/ssl/mosquitto.crt" >/dev/null 2>&1
check "mosquitto leaf chains to the server CA" "$?"
openssl x509 -in "$ROOT/config/ssl/mosquitto.crt" -noout -ext subjectAltName 2>/dev/null | grep -q "DNS:127.0.0.1"
check "mosquitto leaf has a DNS SAN for the IP host" "$?"
check "start-mosquitto script was generated" $([ -x "$ROOT/bin/start-mosquitto" ]; echo $?)
check "start-broker script was generated" $([ -x "$ROOT/bin/start-broker" ]; echo $?)

# --- start mosquitto, then the broker (which forks the worker) ---------------
# Fail fast if something else already holds the MQTT port: a stale mosquitto
# from a previous run would otherwise serve its (old) certificates and the test
# would pass/fail against the wrong broker.
if (exec 3<>/dev/tcp/127.0.0.1/$MPORT) 2>/dev/null; then
    exec 3>&- 3<&- 2>/dev/null
    echo "FAIL - port $MPORT is already in use; stop the stale mosquitto and re-run"
    exit 1
fi
"$ROOT/bin/start-mosquitto" > "$RUN/start-mosq.log" 2>&1
mosq_up=1
for i in $(seq 1 20); do
    if (exec 3<>/dev/tcp/127.0.0.1/$MPORT) 2>/dev/null; then exec 3>&- 3<&- 2>/dev/null; mosq_up=0; break; fi
    sleep 0.5
done
# The pid_file and log live in the system-standard locations on root
# installs and in the install tree otherwise; take both from the
# generated mosquitto.conf.
MOSQ_PIDFILE=$(awk '/^pid_file/ {print $2}' "$ROOT/config/mosquitto/mosquitto.conf")
MOSQ_LOG=$(awk '/^log_dest/ {print $3}' "$ROOT/config/mosquitto/mosquitto.conf")
check "mosquitto is listening on $MPORT" "$mosq_up" "see $MOSQ_LOG"
[ "$mosq_up" -eq 0 ] || exit 1
# Track the mosquitto PID (from its pid_file) so cleanup can stop it
# even if the install tree is later removed.
MOSQ_PID=$(cat "$MOSQ_PIDFILE" 2>/dev/null)

"$ROOT/bin/start-broker" > "$RUN/start-broker.log" 2>&1
broker_up=1
for i in $(seq 1 30); do
    if (exec 3<>/dev/tcp/127.0.0.1/$LPORT) 2>/dev/null; then exec 3>&- 3<&- 2>/dev/null; broker_up=0; break; fi
    sleep 0.5
done
check "broker is listening on $LPORT" "$broker_up" "see $BLOG"
[ "$broker_up" -eq 0 ] || exit 1
BROKER_PID=$(cat "$ROOT/run/broker.pid" 2>/dev/null)

# The worker is forked by the broker (startmqtt); the parent logs its PID.
WORKER_PID=""
for i in $(seq 1 20); do
    WORKER_PID=$(grep -o 'MQTT worker started (PID [0-9]*)' "$BLOG" 2>/dev/null | grep -o '[0-9]*' | head -n1)
    [ -n "$WORKER_PID" ] && break
    sleep 0.5
done
check "broker forked the MQTT worker" $([ -n "$WORKER_PID" ]; echo $?) "see $BLOG"
worker_alive=1
[ -n "$WORKER_PID" ] && kill -0 "$WORKER_PID" 2>/dev/null && worker_alive=0
check "MQTT worker process is alive" "$worker_alive"
wp_parent=$(ps -o ppid= -p "${WORKER_PID:-0}" 2>/dev/null | tr -d ' ')
check "MQTT worker is a child of the broker" $([ "$wp_parent" = "$BROKER_PID" ]; echo $?)

# --- fresh client home, provisioned out of band (as on a real endpoint): the
# --- server generates config.ini from its own installed state (mkprovision.pl)
# --- and the client imports it. NO pre-seeded UID/MQTT* (so registration must
# --- supply them); the SKEY + trust anchors come from the generated file.
SKEY=$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='SKEY';")
check "installer generated an SKEY" $([ -n "$SKEY" ]; echo $?)
# The client's inbound ports (docs/p2p.md 2) are fixed protocol values the
# installer seeds into SYSTEM.CONFIG; the broker and worker read them from
# there (no hard-coded fallback), so a fresh install must carry both rows.
check "installer seeded the client inbound ports (IPORT/PPORT)" \
    $([ "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='IPORT';")" = "10704" ] && [ "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='PPORT';")" = "10464" ]; echo $?)
PERL5LIB="$PERL_LIBS" perl "$ROOT/mkprovision.pl" --out "$RUN/config.ini" > "$RUN/mkprov.log" 2>&1
check "mkprovision.pl generated config.ini" $([ -s "$RUN/config.ini" ]; echo $?) "see $RUN/mkprov.log"
# The CLI configuration tool is installed alongside the other operator tools
# and works against the real install's SYSTEM.CONFIG: it reads a seeded value
# (MISSINGAFTER, default 90) and an unseeded, flow-irrelevant key (USERLOGGING)
# can be set and is persisted.
check "luminum-config.pl is installed and executable" $([ -x "$ROOT/luminum-config.pl" ]; echo $?)
PERL5LIB="$PERL_LIBS" perl "$ROOT/luminum-config.pl" get MISSINGAFTER > "$RUN/lumcfg.log" 2>&1
check "luminum-config.pl reads the installed config" $([ "$(cat "$RUN/lumcfg.log")" = "MISSINGAFTER = 90" ]; echo $?) "see $RUN/lumcfg.log"
PERL5LIB="$PERL_LIBS" perl "$ROOT/luminum-config.pl" set USERLOGGING=Enabled > "$RUN/lumcfg2.log" 2>&1
check "luminum-config.pl set persists to SYSTEM.CONFIG" $([ "$(cat "$RUN/lumcfg2.log")" = "set USERLOGGING = Enabled" ] && [ "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='USERLOGGING';")" = "Enabled" ]; echo $?) "see $RUN/lumcfg2.log"
# The generated file must carry the server's full port map (protocol 2) and
# the check-in interval (protocol 7.2) exactly as installed.
python3 - "$RUN/config.ini" "$SKEY" "$LPORT" \
    "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='MPORT';")" \
    "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='IPORT';")" \
    "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='PPORT';")" \
    "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='DCPORT';")" \
    "$(( $(dbq "select CVAL from SYSTEM.CONFIG where CKEY='CHECKININT';") * 60 ))" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["server"]["key"] == sys.argv[2], "SKEY mismatch in generated file"
assert d["server"]["port"] == int(sys.argv[3]), "port mismatch in generated file"
p = d["ports"]
assert p["mport"] == int(sys.argv[4]), "mport mismatch in generated file"
assert p["lport"] == int(sys.argv[3]), "lport mismatch in generated file"
assert p["iport"] == int(sys.argv[5]), "iport mismatch in generated file"
assert p["pport"] == int(sys.argv[6]), "pport mismatch in generated file"
assert p["dcport"] == int(sys.argv[7]), "dcport mismatch in generated file"
assert d["checkin_secs"] == int(sys.argv[8]), "checkin_secs mismatch in generated file"
assert "BEGIN CERTIFICATE" in d["certificates"]["server"], "server cert missing"
assert "BEGIN CERTIFICATE" in d["certificates"]["signing"], "signing cert missing"
EOF
check "config.ini carries the SKEY, port map, check-in interval, and both certificates" $?
LUMINUM_HOME="$HOME_TEST" "$CLIENT_BIN" --import "$RUN/config.ini" > "$RUN/import.log" 2>&1
check "client imported config.ini" $([ $? -eq 0 ]; echo $?) "see $RUN/import.log"
check "imported SHOST matches the server" $([ "$(cfgval SHOST)" = "$SHOST" ]; echo $?)
check "imported SVRKEY matches the SKEY" $([ "$(cfgval SVRKEY)" = "$SKEY" ]; echo $?)
check "imported MPORT matches the server" $([ "$(cfgval MPORT)" = "$MPORT" ]; echo $?)
check "imported IPORT matches the server" $([ "$(cfgval IPORT)" = "10704" ]; echo $?)
check "imported PPORT matches the server" $([ "$(cfgval PPORT)" = "10464" ]; echo $?)
check "imported DCPORT matches the server" $([ "$(cfgval DCPORT)" = "10550" ]; echo $?)
check "imported CHECKIN_SECS is CHECKININT in seconds" $([ "$(cfgval CHECKIN_SECS)" = "300" ]; echo $?) "got: $(cfgval CHECKIN_SECS)"
check "imported server.crt present" $([ -f "$HOME_TEST/config/server.crt" ]; echo $?)
check "imported server-signing.crt present" $([ -f "$HOME_TEST/config/server-signing.crt" ]; echo $?)

# The client binds IPC (10461) and the data channel (10704); both must be free.
port_busy=0
for p in 10461 10704; do
    if (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null; then exec 3>&- 3<&- 2>/dev/null; port_busy=1; fi
done
check "client IPC/data ports are free" "$port_busy" "port 10461 or 10704 in use"

# Pre-seed the client's out-queue with an event that was "queued while
# offline" (protocol §9.1). On its first MQTT connect the client must flush it
# to the per-UID events topic and mark the row SENT. The UID is filled in by
# the client at drain time, so only the module/action/payload are pre-set.
python3 - "$HOME_TEST" <<'EOF'
import os, sqlite3, sys, time
home = sys.argv[1]
os.makedirs(home + "/config", exist_ok=True)
conn = sqlite3.connect(home + "/config/outqueue.db")
conn.execute("create table if not exists OUTQUEUE ( ID integer primary key autoincrement, TS integer not null, LUMY text not null, ACTION text not null, PAYLOAD text not null, SENT integer not null default 0 )")
conn.execute("insert into OUTQUEUE (TS, LUMY, ACTION, PAYLOAD) values (?,?,?,?)",
    (int(time.time()), "integrity", "alert", '{"file":"/etc/passwd","change":"modified"}'))
conn.commit(); conn.close()
EOF

# --- run the client (registers, then opens the MQTT control channel) ---------
# The import persisted the provisioned interval (CHECKIN_SECS=300), so the
# client's check-ins report 300s. Set the server to a different interval
# (1 min = 60s) BEFORE the first check-in so the interval-sync phase below
# sees a mismatch on the very first check-in (the client's cadence is now
# 300s, not a fast test override).
dbq "update SYSTEM.CONFIG set CVAL='1' where CKEY='CHECKININT';"
LUMINUM_HOME="$HOME_TEST" "$CLIENT_BIN" -d > "$RUN/client.log" 2>&1 &
CLIENT_PID=$!

# --- registration: a UID is assigned and the client stores the MQTT creds ----
SID=$(dbq "select CVAL from SYSTEM.CONFIG where CKEY='SID';")
check "installer generated a SID" $([ -n "$SID" ]; echo $?)
UID_C=""
for i in $(seq 1 40); do
    UID_C=$(dbq "select ID from CLIENTS.STATUS order by ID desc limit 1;")
    [ -n "$UID_C" ] && break
    sleep 0.5
done
check "client registered (a UID was assigned)" $([ -n "$UID_C" ]; echo $?) "see $RUN/client.log"

# The client was NOT pre-seeded with these; they must come from the signed
# registration response.
check "client stored UID from the registration response" $([ "$(cfgval UID)" = "$UID_C" ]; echo $?) "see $RUN/client.log"
check "client stored SID from the registration response" $([ "$(cfgval SID)" = "$SID" ]; echo $?)
check "client stored MQTTSECRET from the registration response" $([ -n "$(cfgval MQTTSECRET)" ]; echo $?)
check "client stored MQTTHOST from the registration response" $([ "$(cfgval MQTTHOST)" = "$LADDR" ]; echo $?)
check "client stored MQTTPORT from the registration response" $([ "$(cfgval MQTTPORT)" = "$MPORT" ]; echo $?)
check "client stored SRVPUB from the registration response" $([ -n "$(cfgval SRVPUB)" ]; echo $?)
# Client TLS certificate (protocol 7.1 v1.1): the client presents a P-256
# CSR at registration and the broker signs it into the channel certificate
# (CN = luminum-client-{UID}) inside the signed response. Issuance runs in
# the bootstrap handler's forked child - where the inherited SIGCHLD=IGNORE
# used to break the openssl $? checks and every issuance failed with
# ISSUANCE_FAILED (2026-12-01 incident); the handler child now resets the
# disposition before doing work.
check "client stored the issued TLS certificate (config/client.crt)" \
    $([ -s "$HOME_TEST/config/client.crt" ]; echo $?) "see $RUN/client.log"
check "issued certificate carries CN=luminum-client-$UID_C" \
    $(openssl x509 -in "$HOME_TEST/config/client.crt" -noout -subject 2>/dev/null | grep -q "luminum-client-$UID_C"; echo $?)

# Install UUID: the client generates CLUUID on first start and presents it
# at registration; the broker must store it in AUTH.UUID (protocol 3.1).
CLUUID_C=$(cfgval CLUUID)
check "client generated and stored CLUUID (UUIDv4)" \
    $([[ -n "$CLUUID_C" && "$CLUUID_C" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]]; echo $?) "cluuid=[$CLUUID_C]"
AUTH_UUID=$(dbq "select UUID from CLIENTS.AUTH where ID=$UID_C;")
check "broker stored the client UUID in AUTH.UUID" $([ "$AUTH_UUID" = "$CLUUID_C" ]; echo $?) "got: [$AUTH_UUID]"

# --- MQTT: the client connects and its check-in updates STATUS via the worker
conn_ok=1
for i in $(seq 1 40); do
    grep -q "MQTT connected" "$RUN/client.log" 2>/dev/null && { conn_ok=0; break; }
    sleep 0.5
done
check "client connected to mosquitto over TLS" "$conn_ok" "see $RUN/client.log"

# --- out-queue drain: the event queued while offline is flushed on connect ----
# The client drained its out-queue on the first ConnAck (protocol §9.1); the
# worker logged the event, and the row is now marked SENT.
ev_ok=1
for i in $(seq 1 40); do
    grep -q "events: UID $UID_C alert OK" "$BLOG" 2>/dev/null && { ev_ok=0; break; }
    sleep 0.5
done
check "out-queue: queued event flushed to the events topic" "$ev_ok" "see $BLOG"
SENT=$(python3 - "$HOME_TEST" <<'EOF'
import sqlite3, sys
try:
    c = sqlite3.connect(sys.argv[1] + "/config/outqueue.db")
    print(c.execute("select count(*) from OUTQUEUE where SENT = 1").fetchone()[0])
except Exception:
    print(0)
EOF
)
check "out-queue: flushed event marked SENT" $([ "$SENT" -ge 1 ]; echo $?) "sent=$SENT"

checkin_ok=1
for i in $(seq 1 40); do
    grep -q "\[mqtt\] status: UID $UID_C OK" "$BLOG" 2>/dev/null && { checkin_ok=0; break; }
    sleep 0.5
done
check "worker processed the client's MQTT check-in" "$checkin_ok" "see $BLOG"
cstate=$(dbq "select CSTATE from CLIENTS.STATUS where ID=$UID_C;")
check "STATUS.CSTATE is OK" $([ "$cstate" = "OK" ]; echo $?) "got: $cstate"

# --- check-in interval sync (protocol 7.2) -----------------------------------
# The client's check-ins report the provisioned 300s against the server's
# CHECKININT=1 (60s, set before the client started); the worker must push
# core/setcheckinint and the client must persist and apply it.
push_ok=1
for i in $(seq 1 40); do
    grep -q "pushed setcheckinint" "$BLOG" 2>/dev/null && { push_ok=0; break; }
    sleep 0.5
done
check "worker pushed the server check-in interval (setcheckinint)" "$push_ok" "see $BLOG"
check "client persisted the pushed interval (CHECKIN_SECS=60)" $([ "$(cfgval CHECKIN_SECS)" = "60" ]; echo $?) "got: $(cfgval CHECKIN_SECS)"
intack_ok=1
for i in $(seq 1 40); do
    grep -q "resp: UID $UID_C response (core/setcheckinint)" "$BLOG" 2>/dev/null && { intack_ok=0; break; }
    sleep 0.5
done
check "client acked the interval push" "$intack_ok" "see $BLOG"

# Admin changes the interval back: the worker reads CHECKININT live, so no
# broker restart is needed. Restart the client - it must start from the
# persisted 60s and its next check-in must trigger a push of the new value
# (5 min = 300s).
dbq "update SYSTEM.CONFIG set CVAL='5' where CKEY='CHECKININT';"
kill "$CLIENT_PID" 2>/dev/null
wait "$CLIENT_PID" 2>/dev/null
LUMINUM_HOME="$HOME_TEST" "$CLIENT_BIN" -d >> "$RUN/client.log" 2>&1 &
CLIENT_PID=$!
push2_ok=1
for i in $(seq 1 60); do
    grep -q "client 60s, server 300s" "$BLOG" 2>/dev/null && { push2_ok=0; break; }
    sleep 0.5
done
check "admin change propagated on the client's next check-in (60s -> 300s)" "$push2_ok" "see $BLOG"
check "client persisted the changed interval (CHECKIN_SECS=300)" $([ "$(cfgval CHECKIN_SECS)" = "300" ]; echo $?) "got: $(cfgval CHECKIN_SECS)"

# --- command round trip: outbox -> worker publish -> client -> resp -> ACKED
QID=$(python3 -c 'import uuid;print(uuid.uuid4())')
dbq "insert into CLIENTS.COMMANDS (SID,TARGET,LUMY,ACTION,QID,STATUS,CREATED) values ('$SID','$UID_C','core','deploytest','$QID','PENDING',now());"
ack_ok=1
for i in $(seq 1 60); do
    st=$(dbq "select STATUS from CLIENTS.COMMANDS where QID='$QID';")
    [ "$st" = "ACKED" ] && { ack_ok=0; break; }
    sleep 0.5
done
check "outbox command round-tripped to ACKED" "$ack_ok" "final status: $(dbq "select STATUS from CLIENTS.COMMANDS where QID='$QID';")"

# --- web console: nginx + php-fpm serve the logged-in admin -------------------
# The generated start-web script brings up php-fpm (socket) then nginx (TLS on
# WPORT) with the installer's console configuration.
"$ROOT/bin/start-web" > "$RUN/start-web.log" 2>&1
web_up=1
for i in $(seq 1 20); do
    if (exec 3<>/dev/tcp/127.0.0.1/$WPORT) 2>/dev/null; then exec 3>&- 3<&- 2>/dev/null; web_up=0; break; fi
    sleep 0.5
done
check "web console is listening on $WPORT" "$web_up" "see $RUN/start-web.log"
[ "$web_up" -eq 0 ] || exit 1

# The API auth gate requires a live console session: anonymous access is a 401.
code=$(curl -k -s -o "$RUN/api-anon.json" -w '%{http_code}' "https://127.0.0.1:$WPORT/api/clients.php")
check "api: unauthenticated request rejected (401)" $([ "$code" = "401" ]; echo $?) "got: $code"

# --- CSRF: the login form carries the session's token in a hidden field,
# --- and the login POST must echo it back.
code=$(curl -k -s -o "$RUN/login-form.html" -w '%{http_code}' -c "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php")
check "console: login page renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
CSRF=$(grep -o 'name="csrf" value="[0-9a-f]\{64\}"' "$RUN/login-form.html" 2>/dev/null | grep -o '[0-9a-f]\{64\}' | head -n1)
check "console: login form carries the CSRF token field" $([ -n "$CSRF" ]; echo $?) "csrf=[$CSRF]"

# A login POST without the token is a forged cross-site submission: it is
# rejected before the credentials are checked (no session row) and the
# login page re-renders with the rejection message shown.
code=$(curl -k -s -o "$RUN/login-notoken.html" -w '%{http_code}' -c "$RUN/cookies-notoken" \
    --data "username=lumadmin&password=$ADMINPASS" "https://127.0.0.1:$WPORT/index.php")
check "login: POST without the CSRF token created no session" \
    $([ "$(dbq "select count(*) from AUTH.SESSION;")" = "0" ]; echo $?)
check "login: the rejection re-renders the login page with the message shown" \
    $(grep -q 'id="loginform"' "$RUN/login-notoken.html" 2>/dev/null \
        && grep -q 'opacity: 1;">The sign-in request was invalid.' "$RUN/login-notoken.html" 2>/dev/null; echo $?)

# Log in as the console admin (lumadmin / the --adminpass value) over the real
# login flow; the PHP session cookie is what the API auth gate validates, and
# the CSRF token field is what the CSRF gate validates. The jar is read AND
# written (-b -c): the form's GET created the session that owns the token, so
# the POST must resume that same session.
code=$(curl -k -s -o "$RUN/login.html" -w '%{http_code}' -b "$RUN/cookies" -c "$RUN/cookies" \
    --data "username=lumadmin&password=$ADMINPASS&csrf=$CSRF" "https://127.0.0.1:$WPORT/index.php")
check "login: POST to index.php succeeds (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "login: PHP session cookie issued" \
    $(grep -q "PHPSESSID" "$RUN/cookies" 2>/dev/null; echo $?)
check "login: session row recorded in AUTH.SESSION" \
    $([ "$(dbq "select count(*) from AUTH.SESSION;")" -ge 1 ]; echo $?)

# The Endpoint Status API must show the client that registered and checked in
# above, with the hostname and state the worker wrote to CLIENTS.STATUS.
HOST_DB=$(dbq "select HOSTNAME from CLIENTS.STATUS where ID=$UID_C;")
code=$(curl -k -s -o "$RUN/api-clients.json" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/clients.php")
check "api: authenticated clients.php returns 200" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$RUN/api-clients.json" "$UID_C" "$HOST_DB" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
uid, host = int(sys.argv[2]), sys.argv[3]
row = next((r for r in data["rows"] if r["id"] == uid), None)
assert row is not None, "client row missing from API response"
assert row["hostname"] == host, "hostname mismatch: %r != %r" % (row["hostname"], host)
assert row["state"] == "OK", "state: %r" % row["state"]
assert isinstance(data["checkinint"], int) and data["checkinint"] > 0, "checkinint: %r" % data["checkinint"]
assert isinstance(data["server_ts"], int) and data["server_ts"] > 0, "server_ts: %r" % data["server_ts"]
assert isinstance(row["lastseen_ts"], int) and row["lastseen_ts"] > 0, "lastseen_ts: %r" % row["lastseen_ts"]
assert row["lastseen_ts"] <= data["server_ts"], "lastseen_ts after server clock"
EOF
check "api: registered client listed with hostname and OK state" $? "see $RUN/api-clients.json"

# The Endpoint Status page itself renders for the logged-in session.
code=$(curl -k -s -o "$RUN/cstatus.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=endpointstatus")
check "console: Endpoint Status page renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: Endpoint Status table markup present" \
    $(grep -q 'id="cstable"' "$RUN/cstatus.html" 2>/dev/null; echo $?)
# The page head carries the CSRF meta tag (the console JS reads it for the
# X-CSRF-Token header on /api/touch.php and /api/commands.php); the token is
# stable per session, so it is the same value the login form posted.
check "console: the page head carries the CSRF meta tag with the session token" \
    $(grep -q "name=\"csrf-token\" content=\"$CSRF\"" "$RUN/cstatus.html" 2>/dev/null; echo $?)
# The submenu parent links lay out label + arrow with flex: the arrow is
# pinned to the right edge by margin-left: auto in default.css, so no
# per-label inline margin hacks may remain on the arrow spans.
check "console: submenu arrows carry no inline margin hacks" \
    $(grep -q 'class="arrow"' "$RUN/cstatus.html" 2>/dev/null \
        && ! grep -q 'arrow" style="margin-left' "$RUN/cstatus.html" 2>/dev/null; echo $?)
code=$(curl -k -s -o "$RUN/default.css" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/layout/default.css")
# The flex rule must be qualified (.dropdown-content .submenu-link) - the
# unqualified selector loses to .dropdown-content a's display: block and
# the arrow collapses back onto the label.
check "console: default.css flex-lays-out the submenu link and pins the arrow" \
    $([ "$code" = "200" ] \
        && grep -q '.dropdown-content .submenu-link' "$RUN/default.css" 2>/dev/null \
        && grep -q 'margin-left: auto' "$RUN/default.css" 2>/dev/null; echo $?)
# Data rows (marked with the luminum-row class) render their text smaller
# than the header/summary/filter rows.
check "console: default.css shrinks the table data row text" \
    $(grep -qF 'tr.luminum-row' "$RUN/default.css" 2>/dev/null \
        && grep -q 'font-size: 14px' "$RUN/default.css" 2>/dev/null; echo $?)
# The top row is the standard format: refresh button, displayed of
# total Items, and the (N Selected) suffix span.
check "console: Endpoint Status top row is refresh + displayed of total Items" \
    $(grep -q 'id="refresh"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'id="viscount"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'id="totcount"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'id="selcount"' "$RUN/cstatus.html" 2>/dev/null; echo $?)
# The footer clock starts as "Processing Query... 0.00 Seconds" (the page
# script flips the prefix to "Query Completed in" when the first poll's
# database query completes).
check "console: Endpoint Status footer carries the processing clock" \
    $(grep -q 'id="cstatusfootprefix"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'Processing Query...' "$RUN/cstatus.html" 2>/dev/null; echo $?)
check "console: check-in filter offers Check-in Interval(s)" \
    $(grep -q 'Check-in Interval(s)' "$RUN/cstatus.html" 2>/dev/null; echo $?)
check "console: status filter checkboxes present" \
    $(grep -q 'id="filtergreen"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'id="filteryellow"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'id="filterred"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'id="filteroffline"' "$RUN/cstatus.html" 2>/dev/null; echo $?)
# The breakdown JS must reference the count spans by their exact markup ids
# (single-quoted here so only the JS string literals match, not id="..."):
# a mismatch leaves the count stuck at 0 while the percentage updates.
check "console: status breakdown wiring references the count spans" \
    $(grep -q "'greencount'" "$RUN/cstatus.html" 2>/dev/null \
        && grep -q "'yellowcount'" "$RUN/cstatus.html" 2>/dev/null \
        && grep -q "'redcount'" "$RUN/cstatus.html" 2>/dev/null \
        && grep -q "'offcount'" "$RUN/cstatus.html" 2>/dev/null; echo $?)
check "console: client version filter table present" \
    $(grep -q 'id="vertable"' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'id="verrows"' "$RUN/cstatus.html" 2>/dev/null; echo $?)
check "console: version breakdown wiring references the row container" \
    $(grep -q "'verrows'" "$RUN/cstatus.html" 2>/dev/null; echo $?)
# The inactivity client must be initialized on the page (footer.php injects
# the deadline/timeout/warn config from the live session): timeout is the
# seeded UTIMEOUT in seconds and the 2-minute warning is seeded Enabled.
check "console: inactivity client initialized with the UTIMEOUT config" \
    $(grep -q 'LuminumSession.init' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'timeout: 900' "$RUN/cstatus.html" 2>/dev/null \
        && grep -q 'warn: true' "$RUN/cstatus.html" 2>/dev/null; echo $?)

# --- table column sort (LuminumTable.attachHeaderSort) -----------------------
# Every console list table is sortable by clicking a column header: the
# header click wiring and the sort logic live in table.js, the direction
# arrow marker and the header row's pointer cursor in default.css, and each
# page attaches the wiring to its list table (found through the filter
# input's table). The query results page's split-sensor sub-columns are the
# sort targets (the physical column index addresses the sub-column).
code=$(curl -k -s -o "$RUN/table.js" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/layout/table.js")
check "console: table.js serves the sort wiring" \
    $([ "$code" = "200" ] \
        && grep -q 'attachHeaderSort' "$RUN/table.js" 2>/dev/null \
        && grep -q 'sortRows' "$RUN/table.js" 2>/dev/null \
        && grep -q 'luminum-sort' "$RUN/table.js" 2>/dev/null; echo $?)
check "console: default.css styles the sort marker and header cursor" \
    $(grep -qF '.luminum-sort' "$RUN/default.css" 2>/dev/null \
        && grep -qF 'tr.luminum-head td' "$RUN/default.css" 2>/dev/null \
        && grep -q 'cursor: pointer' "$RUN/default.css" 2>/dev/null; echo $?)
check "console: Endpoint Status header is sortable" \
    $(grep -q 'attachHeaderSort' "$RUN/cstatus.html" 2>/dev/null; echo $?)
# Each static list table page attaches the sort wiring next to its text
# filter wiring.
for sortpage in sensors packages csets actions actionhistory ugroups cgroups users; do
    code=$(curl -k -s -o "$RUN/sort-$sortpage.html" -w '%{http_code}' -b "$RUN/cookies" \
        "https://127.0.0.1:$WPORT/index.php?view=$sortpage")
    check "console: $sortpage list header is sortable" \
        $([ "$code" = "200" ] \
            && grep -q 'attachHeaderSort' "$RUN/sort-$sortpage.html" 2>/dev/null; echo $?)
done
code=$(curl -k -s -o "$RUN/sort-query.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/modules.php?view=query")
check "console: the query page's saved-queries header is sortable" \
    $([ "$code" = "200" ] \
        && grep -q 'attachHeaderSort' "$RUN/sort-query.html" 2>/dev/null; echo $?)
# The results tab's table (one column per sensor, the split sensors'
# sub-columns as the sort targets) is wired in layout/queryresults.js.
code=$(curl -k -s -o "$RUN/queryresults.js" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/layout/queryresults.js")
check "console: the query results table sorts by its columns" \
    $([ "$code" = "200" ] \
        && grep -q 'attachHeaderSort' "$RUN/queryresults.js" 2>/dev/null; echo $?)

# --- sensor create form (admin/sensors.php POST handler) ---------------------
# The create form posts directly to /admin/sensors.php; a valid POST inserts
# into CONTENT.SENSORS and redirects to the list. The installer's seeded
# "Luminum Default" set is the content set the form offers.
CSET_ID=$(dbq "select ID from CONTENT.SETS where NAME='Luminum Default';")
check "a content set exists for the sensor form" $([ -n "$CSET_ID" ]; echo $?)
AUTHOR_ID=$(dbq "select ID from AUTH.USERS where USERNAME='lumadmin';")

code=$(curl -k -s -o "$RUN/sensor-new.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=new")
check "console: sensor create form renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: the sensor form carries the CSRF token field" \
    $(grep -q "name=\"csrf\" value=\"$CSRF\"" "$RUN/sensor-new.html" 2>/dev/null; echo $?)
# The "Split Results into Columns" checkbox reveals the output column name
# fields on the line below: two "Column Name" textfields (splitting needs
# at least two columns), each with the query builder's add button (and a
# remove button), hidden until the checkbox is checked (toggleSplit shows
# #colrow and restores a second field after a remove-down-to-one).
check "console: the split checkbox reveals two column name fields" \
    $(grep -q 'id="colrow" style="display: none;"' "$RUN/sensor-new.html" 2>/dev/null \
        && grep -q 'placeholder="Column Name"' "$RUN/sensor-new.html" 2>/dev/null \
        && [ "$(grep -o 'name="outcol\[\]" class="outcol"' "$RUN/sensor-new.html" 2>/dev/null | wc -l)" = "2" ]; echo $?)
check "console: the column fields carry the query builder's add button and a remove button" \
    $(grep -q 'src="/icons/add.png" class="add"' "$RUN/sensor-new.html" 2>/dev/null \
        && grep -q 'src="/icons/remove.png" class="remove"' "$RUN/sensor-new.html" 2>/dev/null; echo $?)
check "console: toggleSplit shows the column field row and restores two fields" \
    $(grep -q 'document.getElementById("colrow").style.display = checkbox.checked ? "" : "none"' "$RUN/sensor-new.html" 2>/dev/null \
        && grep -q 'while (container.children.length < 2)' "$RUN/sensor-new.html" 2>/dev/null; echo $?)
# The result type select offers only Text, Number, and Boolean (the IP
# Address and Date/Time Stamp options are gone), and changing it drives
# the bool case/split disable (rtypeToggle).
# (the select's closing tag is implied by the following </td> in the markup)
rtline=$(grep -o '<select id="rtype".*</td>' "$RUN/sensor-new.html" 2>/dev/null)
rtflag=0
[ "$(printf '%s' "$rtline" | grep -o '<option' | wc -l)" = "3" ] || rtflag=1
printf '%s' "$rtline" | grep -q 'ipaddress' && rtflag=1
printf '%s' "$rtline" | grep -q 'datetime' && rtflag=1
check "console: the result type select offers only Text, Number, and Boolean" "$rtflag" "got: $rtline"
check "console: the result type select is wired to rtypeToggle" \
    $(grep -q 'id="rtype" name="rtype" tabindex="5" onchange="rtypeToggle()"' "$RUN/sensor-new.html" 2>/dev/null; echo $?)
# The two-column layout puts Timeout/Result Type right of Name/Description,
# so the top fields carry explicit tabindex values for the label order
# (Name, Description, Timeout number+unit, Result Type, Content Set,
# Category); every later control keeps its document order.
tabflag=0
grep -q 'name="pkgname" tabindex="1"' "$RUN/sensor-new.html" 2>/dev/null || tabflag=1
grep -q 'name="pkgdesc" tabindex="2"' "$RUN/sensor-new.html" 2>/dev/null || tabflag=1
grep -q 'id="timeout" name="timeout" tabindex="3"' "$RUN/sensor-new.html" 2>/dev/null || tabflag=1
grep -q 'id="tint" name="tint" tabindex="4"' "$RUN/sensor-new.html" 2>/dev/null || tabflag=1
grep -q 'id="rtype" name="rtype" tabindex="5"' "$RUN/sensor-new.html" 2>/dev/null || tabflag=1
grep -q 'id="contentset" name="contentset" tabindex="6"' "$RUN/sensor-new.html" 2>/dev/null || tabflag=1
grep -q 'id="category" name="category" tabindex="7"' "$RUN/sensor-new.html" 2>/dev/null || tabflag=1
check "console: the sensor form's top fields tab in label order (tabindex 1-7)" "$tabflag"
# The Cancel button's unsaved-changes overlay (both sensor and package
# forms) asks "You have made changes to this <sensor|package> that have
# not been saved. Are you sure you want to cancel?" with Go Back / Confirm.
check "console: the sensor form's cancel overlay asks to confirm with Go Back and Confirm" \
    $(grep -q "message: 'You have made changes to this sensor that have not been saved. Are you sure you want to cancel?'" "$RUN/sensor-new.html" 2>/dev/null \
        && grep -q "label: 'Go Back'" "$RUN/sensor-new.html" 2>/dev/null \
        && grep -q "label: 'Confirm'" "$RUN/sensor-new.html" 2>/dev/null \
        && ! grep -q "Leave without saving them?" "$RUN/sensor-new.html" 2>/dev/null \
        && ! grep -q "label: 'Leave'" "$RUN/sensor-new.html" 2>/dev/null; echo $?)
# The Server Options "Default Content Set for new Sensors" (SYSTEM.CONFIG
# DEFSENSORSET) preselects the create form's content set; the installer
# does not seed the key, so with it unset no option is preselected.
csetline=$(sed -n '/<select id="contentset"/,/<\/select>/p' "$RUN/sensor-new.html" 2>/dev/null)
check "console: with no default content set configured, no set is preselected" \
    $([ -n "$csetline" ] && ! printf '%s\n' "$csetline" | grep -q 'selected="selected"'; echo $?) "got: $csetline"
dbq "delete from SYSTEM.CONFIG where CKEY='DEFSENSORSET'; insert into SYSTEM.CONFIG (CKEY,CVAL) values ('DEFSENSORSET','$CSET_ID');"
code=$(curl -k -s -o "$RUN/sensor-new-def.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=new")
csetline=$(sed -n '/<select id="contentset"/,/<\/select>/p' "$RUN/sensor-new-def.html" 2>/dev/null)
check "console: the create form preselects the default content set from the server options" \
    $([ "$code" = "200" ] && printf '%s\n' "$csetline" | grep -q "value=\"$CSET_ID\" selected=\"selected\""; echo $?) "got: $csetline"
# The category select is populated client-side from an embedded per-set
# catalog (set id -> [[row id, name], ...]): the form's JS repopulates the
# select from it on load and on every content set change (resetting to
# (None), since the prior category belongs to the other set). The catalog
# must carry the default set's installer-seeded starter categories.
check "console: the sensor form embeds the per-set category catalog with the default set's categories" \
    $(grep -qF "var csetCats = {" "$RUN/sensor-new-def.html" 2>/dev/null \
        && grep -qF "\"$CSET_ID\":[" "$RUN/sensor-new-def.html" 2>/dev/null \
        && grep -qF '"General"' "$RUN/sensor-new-def.html" 2>/dev/null \
        && grep -qF '"Operating System"' "$RUN/sensor-new-def.html" 2>/dev/null \
        && grep -qF '"Network"' "$RUN/sensor-new-def.html" 2>/dev/null; echo $?)
check "console: the sensor form repopulates the category select on a content set change" \
    $(grep -qF 'function renderCsetCats' "$RUN/sensor-new-def.html" 2>/dev/null \
        && grep -qF "renderCsetCats(this.value, 'none')" "$RUN/sensor-new-def.html" 2>/dev/null \
        && grep -qF 'renderCsetCats(document.getElementById('"'"'contentset'"'"').value)' "$RUN/sensor-new-def.html" 2>/dev/null; echo $?)
# A bool sensor: the form disables Case Sensitive and Split Results, and
# the validator ignores posted values for both (USECASE/CSPLIT store 0).
code=$(curl -k -s -D "$RUN/sensor-bool-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Bool Sensor" \
    --data-urlencode "pkgdesc=Boolean-output sensor created by the deploy test" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=bool" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo true" \
    --data-urlencode "case=on" \
    --data-urlencode "split=on" \
    --data-urlencode "delimeter=|" \
    --data-urlencode "outcol[]=Name" \
    --data-urlencode "outcol[]=Value" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: bool sensor POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
srow=$(dbq "select concat(RTYPE,'|',USECASE,'|',CSPLIT,'|',ifnull(DELIMITER,'NULL'),'|',ifnull(OUTCOLS,'NULL')) from CONTENT.SENSORS where NAME='Deploy Bool Sensor';")
check "bool sensor stores USECASE=0 and CSPLIT=0 despite posted checkboxes" \
    $([ "$srow" = "bool|0|0|NULL|NULL" ]; echo $?) "got: $srow"
BOOL_ID=$(dbq "select ID from CONTENT.SENSORS where NAME='Deploy Bool Sensor';")
code=$(curl -k -s -o "$RUN/sensor-bool-edit.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=edit&id=$BOOL_ID")
check "console: the bool sensor's edit form renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: the bool sensor's edit form disables the case and split options" \
    $(grep -q 'id="case" name="case" disabled="disabled"' "$RUN/sensor-bool-edit.html" 2>/dev/null \
        && grep -q 'id="split" name="split" onclick="toggleSplit()" disabled="disabled"' "$RUN/sensor-bool-edit.html" 2>/dev/null; echo $?)

# A POST without the CSRF token is a forged cross-site submission: it is
# rejected (err=csrf back to the form) and inserts nothing.
code=$(curl -k -s -D "$RUN/sensor-notoken.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "pkgname=Deploy CSRF Sensor" \
    --data-urlencode "pkgdesc=Tokenless sensor created by the deploy test" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo csrf-probe" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: tokenless sensor POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: the tokenless POST points back to the form with err=csrf" \
    $(grep -qi "Location:.*action=new&err=csrf" "$RUN/sensor-notoken.hdr" 2>/dev/null; echo $?)
check "the tokenless POST inserted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.SENSORS where NAME='Deploy CSRF Sensor';")" = "0" ]; echo $?)

code=$(curl -k -s -D "$RUN/sensor-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Test Sensor" \
    --data-urlencode "pkgdesc=End-to-end sensor created by the deploy test" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo probe-output-42" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: valid sensor POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: POST redirected to the plain list (no saved flag)" \
    $(grep -qi "Location:.*view=sensors" "$RUN/sensor-post.hdr" 2>/dev/null \
        && ! grep -qi "saved=1" "$RUN/sensor-post.hdr" 2>/dev/null; echo $?)

srow=$(dbq "select concat(NAME,'|',DESCRIPTION,'|',CSET,'|',TIMEOUT,'|',RTYPE,'|',LSTYPE,'|',LSCRIPT,'|',ifnull(MSCRIPT,'NULL'),'|',ifnull(WSCRIPT,'NULL'),'|',USECASE,'|',CSPLIT,'|',ifnull(OUTCOLS,'NULL'),'|',WITHPARAMS,'|',AUTHOR) from CONTENT.SENSORS where NAME='Deploy Test Sensor';")
check "sensor row stored with the posted fields" \
    $([ "$srow" = "Deploy Test Sensor|End-to-end sensor created by the deploy test|$CSET_ID|30S|text|shell|echo probe-output-42|NULL|NULL|0|0|NULL|0|$AUTHOR_ID" ]; echo $?) \
    "got: $srow"

# A CSPLIT sensor: the column names post as repeated outcol fields and are
# stored joined by the delimiter in OUTCOLS.
code=$(curl -k -s -D "$RUN/sensor-split-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Split Sensor" \
    --data-urlencode "pkgdesc=Split-output sensor created by the deploy test" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=printf 'app-one|1.0.1\napp-two|2.0\n'; for i in \$(seq 1 300); do printf 'filler-%03d|1.0\n' \$i; done" \
    --data-urlencode "split=on" \
    --data-urlencode "delimeter=|" \
    --data-urlencode "outcol[]=Name" \
    --data-urlencode "outcol[]=Version" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: split sensor POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
srow=$(dbq "select concat(CSPLIT,'|',ifnull(DELIMITER,'NULL'),'|',ifnull(OUTCOLS,'NULL'),'|',if(LSCRIPT like 'printf%app-one|1.0.1%app-two|2.0%','yes','no')) from CONTENT.SENSORS where NAME='Deploy Split Sensor';")
check "split sensor stored with CSPLIT, DELIMITER, and the joined OUTCOLS" \
    $([ "$srow" = "1|||Name|Version|yes" ]; echo $?) "got: $srow"
# Splitting with fewer than two column names is rejected (no row stored).
code=$(curl -k -s -D "$RUN/sensor-split-bad.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Split Bad Sensor" \
    --data-urlencode "pkgdesc=Split sensor with one column name" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo one" \
    --data-urlencode "split=on" \
    --data-urlencode "delimeter=|" \
    --data-urlencode "outcol[]=Only" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: split sensor with one column name redirects to the form (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "the rejection points back to the form with err=outcols" \
    $(grep -qi "Location:.*action=new&err=outcols" "$RUN/sensor-split-bad.hdr" 2>/dev/null; echo $?)
check "the rejected split sensor inserted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.SENSORS where NAME='Deploy Split Bad Sensor';")" = "0" ]; echo $?)

code=$(curl -k -s -o "$RUN/sensors.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors")
check "console: sensor list renders after save (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: created sensor appears in the list" \
    $(grep -q "Deploy Test Sensor" "$RUN/sensors.html" 2>/dev/null; echo $?)
check "console: no success message on the list" \
    $(! grep -q "Sensor created." "$RUN/sensors.html" 2>/dev/null; echo $?)
# The rendered data row carries the luminum-row class so the smaller data-row
# font-size rule applies (the :has()-only rule was dropped by some browsers).
check "console: sensor data row is marked luminum-row" \
    $(grep -qF '<tr class="luminum-row">' "$RUN/sensors.html" 2>/dev/null; echo $?)

# --- package create form (admin/packages.php POST handler) + repo upload ----
# The create form posts directly to /admin/packages.php. Its files are first
# uploaded to the file repository through the chunked upload API
# (init/chunk/finish); finish registers the file in CONTENT.FILES
# immediately (hash, dedupe, move into the content-addressed store) and
# returns the catalog id the form attaches per OS.
code=$(curl -k -s -o "$RUN/package-new.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages&action=new")
check "console: package create form renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: the package form carries the CSRF token field" \
    $(grep -q "name=\"csrf\" value=\"$CSRF\"" "$RUN/package-new.html" 2>/dev/null; echo $?)
check "console: the package form's cancel overlay asks to confirm with Go Back and Confirm" \
    $(grep -q "message: 'You have made changes to this package that have not been saved. Are you sure you want to cancel?'" "$RUN/package-new.html" 2>/dev/null \
        && grep -q "label: 'Go Back'" "$RUN/package-new.html" 2>/dev/null \
        && grep -q "label: 'Confirm'" "$RUN/package-new.html" 2>/dev/null \
        && ! grep -q "Leave without saving them?" "$RUN/package-new.html" 2>/dev/null \
        && ! grep -q "label: 'Leave'" "$RUN/package-new.html" 2>/dev/null; echo $?)
check "console: the Add File buttons drive the shared file picker" \
    $(grep -q 'id="pkgfileinput" type="file"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "onclick=\"pkgFileAdd('Linux')\"" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "onclick=\"pkgFileAdd('Mac')\"" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "onclick=\"pkgFileAdd('Windows')\"" "$RUN/package-new.html" 2>/dev/null; echo $?)
# A <button> inside the form defaults to type="submit": without
# type="button" every Add File / Remove / Remove All click also submits
# the form (empty of files -> ?err=os -> the page reloads behind the
# file dialog).
check "console: the per-OS file buttons carry type=button (no accidental submit)" \
    $(grep -qF 'type="button" class="formgo" id="lfadd"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="lremove"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="ldownload"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="lremoveall"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="mfadd"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="mremove"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="mdownload"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="mremoveall"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="wfadd"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="wremove"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="wdownload"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'type="button" class="formgo" id="wremoveall"' "$RUN/package-new.html" 2>/dev/null; echo $?)
# The top form fields tab in label order (Name, Description, Download
# Timeout, Completion Timeout, Content Set, Category): the two-column
# table's DOM order is Name, Download Timeout, Description, Completion
# Timeout, Content Set, Category, so the fields carry explicit tabindex
# values 1-8 (the sensor form's pattern); the rest of the form follows
# its on-page order.
tabflag=0
grep -q 'name="pkgname" tabindex="1"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
grep -q 'name="pkgdesc" tabindex="2"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
grep -q 'id="timeout" name="timeout" tabindex="3"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
grep -q 'id="tint" name="tint" tabindex="4"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
grep -q 'id="dtimeout" name="dtimeout" tabindex="5"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
grep -q 'id="ctint" name="ctint" tabindex="6"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
grep -q 'id="contentset" name="contentset" tabindex="7"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
grep -q 'id="category" name="category" tabindex="8"' "$RUN/package-new.html" 2>/dev/null || tabflag=1
check "console: the package form's top fields tab in label order (tabindex 1-8)" "$tabflag"
# The category select is populated client-side from the same embedded
# per-set catalog the sensor form carries (the form's JS repopulates the
# select on load and on every content set change); the catalog must carry
# the default set's installer-seeded starter categories.
check "console: the package form embeds the per-set category catalog with the default set's categories" \
    $(grep -qF "var csetCats = {" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "\"$CSET_ID\":[" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF '"General"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF '"Operating System"' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF '"Network"' "$RUN/package-new.html" 2>/dev/null; echo $?)
check "console: the package form repopulates the category select on a content set change" \
    $(grep -qF 'function renderCsetCats' "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "renderCsetCats(this.value, 'none')" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF 'renderCsetCats(document.getElementById('"'"'contentset'"'"').value)' "$RUN/package-new.html" 2>/dev/null; echo $?)
# The Add File / Remove All buttons sit under the Files select (the
# select's own column), not in a row of their own below the panel: in
# document order each OS's select precedes its Add File button, which
# precedes that OS's Remove button (the old layout had Remove first).
check "console: the Add File / Remove All buttons sit under the Files select" \
    $(python3 - "$RUN/package-new.html" <<'EOF'
import sys
html = open(sys.argv[1]).read()
ok = True
for sel, add, rem in (('lfiles', 'lfadd', 'lremove'),
                      ('mfiles', 'mfadd', 'mremove'),
                      ('wfiles', 'wfadd', 'wremove')):
    i_sel = html.find('id="%s"' % sel)
    i_add = html.find('id="%s"' % add)
    i_rem = html.find('id="%s"' % rem)
    if not (0 <= i_sel < i_add < i_rem):
        ok = False
sys.exit(0 if ok else 1)
EOF
    echo $?)
# The Download button (next to Remove) fetches the selected file's blob
# from the repository download endpoint (api/file.php), which streams it
# back as an attachment under the file's catalog name.
check "console: the per-OS Download buttons fetch the blob from the download endpoint" \
    $(grep -qF "onclick=\"pkgFileDownload('Linux')\"" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "onclick=\"pkgFileDownload('Mac')\"" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "onclick=\"pkgFileDownload('Windows')\"" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "/api/file.php?id=" "$RUN/package-new.html" 2>/dev/null; echo $?)
check "console: the upload JS posts raw 4 MiB chunks to the upload API" \
    $(grep -qF "var CHUNK = 4 * 1024 * 1024" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "action=chunk&id=" "$RUN/package-new.html" 2>/dev/null; echo $?)
check "console: the per-OS file lists post as repeated hidden inputs" \
    $(grep -qF "hidden: 'lfiles[]'" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "hidden: 'mfiles[]'" "$RUN/package-new.html" 2>/dev/null \
        && grep -qF "hidden: 'wfiles[]'" "$RUN/package-new.html" 2>/dev/null; echo $?)
check "console: the selected-file panel shows the size, no hash readout" \
    $(grep -qF 'Selected File Size:' "$RUN/package-new.html" 2>/dev/null \
        && ! grep -qF 'SHA-256 Hash:' "$RUN/package-new.html" 2>/dev/null \
        && ! grep -qF 'MD5 Hash:' "$RUN/package-new.html" 2>/dev/null; echo $?)
check "console: the Cancel/Leave button fires the upload discard cleanup" \
    $(grep -qF "action=discard" "$RUN/package-new.html" 2>/dev/null; echo $?)

head -c 65537 /dev/urandom > "$RUN/pkgfile.bin"
UPINIT=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d '{"name":"pkgfile.bin","size":65537}' "https://127.0.0.1:$WPORT/api/upload.php?action=init")
UPID=$(echo "$UPINIT" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')
check "upload: init returns a session id" $([ -n "$UPID" ]; echo $?) "got: $UPINIT"
curl -k -s -b "$RUN/cookies" -H "Content-Type: application/octet-stream" -H "X-CSRF-Token: $CSRF" \
    --data-binary @"$RUN/pkgfile.bin" "https://127.0.0.1:$WPORT/api/upload.php?action=chunk&id=$UPID" > "$RUN/upchunk.json"
check "upload: the chunk accepted all bytes" \
    $(grep -q '"received":65537' "$RUN/upchunk.json" 2>/dev/null; echo $?) "got: $(cat "$RUN/upchunk.json" 2>/dev/null)"
UPFIN=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d "{\"id\":\"$UPID\"}" "https://127.0.0.1:$WPORT/api/upload.php?action=finish")
UPFILEID=$(echo "$UPFIN" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("fileid",""))')
UPSHA=$(echo "$UPFIN" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("sha256",""))')
check "upload: finish registers the file and returns the catalog id" \
    $([ -n "$UPFILEID" ] && [ -n "$UPSHA" ]; echo $?) "got: $UPFIN"
check "upload: the catalog row matches the uploaded file" \
    $([ "$(dbq "select concat(SHA256,'|',SIZE,'|',NAME,'|',VIA) from CONTENT.FILES where ID='$UPFILEID';")" = "$UPSHA|65537|pkgfile.bin|http" ]; echo $?)
check "upload: the blob lives in the content-addressed store" \
    $([ -f "$ROOT/content/files/${UPSHA:0:2}/${UPSHA:2:2}/$UPSHA" ]; echo $?)
# The create form's Download button: the repository download endpoint
# (api/file.php) streams the blob back through nginx + php-fpm as an
# attachment under the file's catalog name.
code=$(curl -k -s -D "$RUN/filedl.hdr" -o "$RUN/filedl.bin" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/file.php?id=$UPFILEID")
check "download: the endpoint streams the uploaded file (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "download: the body is the uploaded file byte-for-byte" \
    $(cmp -s "$RUN/pkgfile.bin" "$RUN/filedl.bin"; echo $?)
check "download: the disposition is an attachment under the catalog name" \
    $(grep -qi '^content-disposition: attachment; filename="pkgfile.bin"' "$RUN/filedl.hdr" 2>/dev/null; echo $?)
# Re-uploading identical content dedupes onto the existing catalog row.
UPINIT2=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d '{"name":"pkgfile-copy.bin","size":65537}' "https://127.0.0.1:$WPORT/api/upload.php?action=init")
UPID2=$(echo "$UPINIT2" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')
curl -k -s -b "$RUN/cookies" -H "Content-Type: application/octet-stream" -H "X-CSRF-Token: $CSRF" \
    --data-binary @"$RUN/pkgfile.bin" "https://127.0.0.1:$WPORT/api/upload.php?action=chunk&id=$UPID2" > /dev/null
UPFIN2=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d "{\"id\":\"$UPID2\"}" "https://127.0.0.1:$WPORT/api/upload.php?action=finish")
UPFILEID2=$(echo "$UPFIN2" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("fileid",""))')
check "upload: identical content dedupes to the same catalog id" \
    $([ "$UPFILEID2" = "$UPFILEID" ] && [ "$(dbq "select count(*) from CONTENT.FILES;")" = "1" ]; echo $?) \
    "first: $UPFILEID, second: $UPFILEID2"
# The create form's Cancel/Leave cleanup: a file the form registered but
# will not save is discarded (row + blob) when nothing references it.
head -c 4096 /dev/urandom > "$RUN/pkgdiscard.bin"
UPINITD=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d '{"name":"pkgdiscard.bin","size":4096}' "https://127.0.0.1:$WPORT/api/upload.php?action=init")
UPIDD=$(echo "$UPINITD" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')
curl -k -s -b "$RUN/cookies" -H "Content-Type: application/octet-stream" -H "X-CSRF-Token: $CSRF" \
    --data-binary @"$RUN/pkgdiscard.bin" "https://127.0.0.1:$WPORT/api/upload.php?action=chunk&id=$UPIDD" > /dev/null
UPFIND=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d "{\"id\":\"$UPIDD\"}" "https://127.0.0.1:$WPORT/api/upload.php?action=finish")
UPDISCID=$(echo "$UPFIND" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("fileid",""))')
UPDISCSHA=$(echo "$UPFIND" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("sha256",""))')
UPDISC=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d "{\"ids\":[\"$UPDISCID\"]}" "https://127.0.0.1:$WPORT/api/upload.php?action=discard")
check "upload: discard of an unreferenced file deletes the row and blob" \
    $(echo "$UPDISC" | grep -q '"deleted":1' \
        && [ "$(dbq "select count(*) from CONTENT.FILES where ID='$UPDISCID';")" = "0" ] \
        && [ ! -f "$ROOT/content/files/${UPDISCSHA:0:2}/${UPDISCSHA:2:2}/$UPDISCSHA" ]; echo $?) \
    "got: $UPDISC"

# A POST without the CSRF token is a forged cross-site submission: it is
# rejected (err=csrf back to the form) and inserts nothing.
code=$(curl -k -s -D "$RUN/pkg-notoken.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "pkgname=Deploy CSRF Package" \
    --data-urlencode "pkgdesc=Tokenless package created by the deploy test" \
    --data-urlencode "timeout=2" \
    --data-urlencode "tint=min" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lscript=/bin/sh ./" \
    --data-urlencode "lfiles[]=$UPFILEID" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "console: tokenless package POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: the tokenless POST points back to the form with err=csrf" \
    $(grep -qi "Location:.*action=new&err=csrf" "$RUN/pkg-notoken.hdr" 2>/dev/null; echo $?)
check "the tokenless POST inserted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where NAME='Deploy CSRF Package';")" = "0" ]; echo $?)

code=$(curl -k -s -D "$RUN/pkg-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Test Package" \
    --data-urlencode "pkgdesc=End-to-end package created by the deploy test" \
    --data-urlencode "timeout=2" \
    --data-urlencode "tint=min" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lscript=/bin/sh ./" \
    --data-urlencode "lfiles[]=$UPFILEID" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "console: valid package POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: POST redirected to the plain list" \
    $(grep -qi "Location:.*view=packages" "$RUN/pkg-post.hdr" 2>/dev/null \
        && ! grep -qi "err=" "$RUN/pkg-post.hdr" 2>/dev/null; echo $?)
prow=$(dbq "select concat(NAME,'|',DOWNLOADTIMEOUT,'|',COMPLETIONTIMEOUT,'|',CSET,'|',SIZE,'|',MAC,'|',LIN,'|',WIN,'|',ifnull(MSCRIPT,'NULL'),'|',LSCRIPT,'|',ifnull(WSCRIPT,'NULL'),'|',AUTHOR) from CONTENT.PACKAGES where NAME='Deploy Test Package';")
check "package row stored with the posted fields" \
    $([ "$prow" = "Deploy Test Package|2M|5M|$CSET_ID|65537|0|1|0|NULL|/bin/sh ./|NULL|$AUTHOR_ID" ]; echo $?) \
    "got: $prow"
check "package file attached as a PKGFILES row with the catalog name as path" \
    $([ "$(dbq "select concat(OS,'|',FILEID,'|',PATH) from CONTENT.PKGFILES where PKGID=(select ID from CONTENT.PACKAGES where NAME='Deploy Test Package');")" = "Linux|$UPFILEID|pkgfile.bin" ]; echo $?)
# A file already attached to a saved package survives a discard (the delete
# is reference-checked): a Leave click cannot strip a file from a package
# saved between the click and the request.
UPDISC2=$(curl -k -s -b "$RUN/cookies" -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    -d "{\"ids\":[\"$UPFILEID\"]}" "https://127.0.0.1:$WPORT/api/upload.php?action=discard")
check "upload: discard of a package-attached file deletes nothing" \
    $(echo "$UPDISC2" | grep -q '"deleted":0' \
        && [ "$(dbq "select count(*) from CONTENT.FILES where ID='$UPFILEID';")" = "1" ] \
        && [ -f "$ROOT/content/files/${UPSHA:0:2}/${UPSHA:2:2}/$UPSHA" ]; echo $?) \
    "got: $UPDISC2"
code=$(curl -k -s -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" \
    -d "{\"ids\":[\"$UPFILEID\"]}" "https://127.0.0.1:$WPORT/api/upload.php?action=discard")
check "upload: tokenless discard rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code"

# An enabled OS without files is rejected (the deploy API can never deploy a
# fileless package), and a duplicate name is rejected.
code=$(curl -k -s -D "$RUN/pkg-nofiles.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy No Files Package" \
    --data-urlencode "pkgdesc=Package with an enabled OS but no files" \
    --data-urlencode "timeout=2" \
    --data-urlencode "tint=min" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "console: enabled OS without files redirects to the form (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "the rejection points back to the form with err=os" \
    $(grep -qi "Location:.*action=new&err=os" "$RUN/pkg-nofiles.hdr" 2>/dev/null; echo $?)
check "the rejected package inserted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where NAME='Deploy No Files Package';")" = "0" ]; echo $?)
code=$(curl -k -s -D "$RUN/pkg-dup.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Test Package" \
    --data-urlencode "pkgdesc=Duplicate name package" \
    --data-urlencode "timeout=2" \
    --data-urlencode "tint=min" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lscript=/bin/sh ./" \
    --data-urlencode "lfiles[]=$UPFILEID" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "the duplicate-name rejection points back to the form with err=dupname" \
    $(grep -qi "Location:.*action=new&err=dupname" "$RUN/pkg-dup.hdr" 2>/dev/null; echo $?)

code=$(curl -k -s -o "$RUN/packages.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages")
check "console: package list renders after save (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: created package appears in the list" \
    $(grep -q "Deploy Test Package" "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: the list row shows the OS icons from the package's files" \
    $(grep -qF 'images/linux.png' "$RUN/packages.html" 2>/dev/null \
        && ! grep -qF 'images/macos.png' "$RUN/packages.html" 2>/dev/null \
        && ! grep -qF 'images/windows.png' "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: the list row shows the package size" \
    $(grep -qF '64 KB' "$RUN/packages.html" 2>/dev/null; echo $?)

# The list header mirrors the Endpoint Status table: displayed of total items,
# with an empty selection span that allCheck() fills with "(N Selected)".
check "console: sensor list top row is displayed of total items with an empty selection span" \
    $(grep -q 'id="viscount"' "$RUN/sensors.html" 2>/dev/null \
        && grep -q 'id="totcount"' "$RUN/sensors.html" 2>/dev/null \
        && grep -qF 'items <span id="selcount"></span>' "$RUN/sensors.html" 2>/dev/null; echo $?)
check "console: sensor list selection span renders (N Selected) when rows are checked" \
    $(grep -qF "textContent = checkTrigger > 0 ? '(' + checkTrigger + ' Selected)' : ''" "$RUN/sensors.html" 2>/dev/null; echo $?)
check "console: sensor list displayed count tracks the text filter" \
    $(grep -qF "attachTextFilter('sensorsfilter', function (visible)" "$RUN/sensors.html" 2>/dev/null \
        && grep -qF "document.getElementById('viscount').textContent = visible" "$RUN/sensors.html" 2>/dev/null; echo $?)

# The Packages list header carries the same displayed-of-total + selection
# counters as the Sensors and Endpoint Status tables. The row-wiring check
# needs a rendered row with no files (the create-form package above carries
# one), so seed a fileless package directly in the database.
dbq "insert into CONTENT.PACKAGES (NAME,DESCRIPTION,CSET,AUTHOR,CREATED) values ('Deploy Pkg Wiring','Package for the row-wiring checks',$CSET_ID,$AUTHOR_ID,now());"
code=$(curl -k -s -o "$RUN/packages.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages")
check "console: packages list renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: packages list top row is displayed of total items with an empty selection span" \
    $(grep -q 'id="viscount"' "$RUN/packages.html" 2>/dev/null \
        && grep -q 'id="totcount"' "$RUN/packages.html" 2>/dev/null \
        && grep -qF 'items <span id="selcount"></span>' "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages list displayed count tracks the text filter" \
    $(grep -qF "attachTextFilter('packagesfilter', function (visible)" "$RUN/packages.html" 2>/dev/null \
        && grep -qF "document.getElementById('viscount').textContent = visible" "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages list selection span renders (N Selected) when rows are checked" \
    $(grep -qF "n > 0 ? '(' + n + ' Selected)' : ''" "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages rows wire the checkbox to row highlight + selection count" \
    $(grep -qF 'function rowHighlight(idnum)' "$RUN/packages.html" 2>/dev/null \
        && grep -qF 'onclick="rowHighlight(' "$RUN/packages.html" 2>/dev/null \
        && grep -qF '); pkgAllCheck();"' "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages Delete Selected confirms via the overlay and posts to the delete endpoint" \
    $(grep -qF 'id="delete"' "$RUN/packages.html" 2>/dev/null \
        && grep -qF "pkgDeleteBtn.addEventListener('click'" "$RUN/packages.html" 2>/dev/null \
        && grep -qF '/api/packages.php?action=delete' "$RUN/packages.html" 2>/dev/null \
        && grep -qF "LuminumOverlay.show" "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages Delete Selected enables with the selection" \
    $(grep -qF "del.disabled = n > 0 ? false : 'disabled'" "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages Create Date column is wide enough for the date (165px)" \
    $(grep -qF '<col style="width: 32px;"><col><col><col style="width: 95px;"><col style="width: 75px;"><col style="width: 75px;"><col style="width: 165px;"><col style="width: 150px;"><col style="width: 120px;"></colgroup>' "$RUN/packages.html" 2>/dev/null; echo $?)
# The wiring package was never modified: Last Modification reads "Never"
# and the Modified By cell is blank (not a second "Never").
check "console: packages Modified By is blank when Last Modification is Never" \
    $(grep -qE '>Never</td><td id="[0-9]+I" style="background-color: #494a69; font-weight: normal;"></td>' "$RUN/packages.html" 2>/dev/null; echo $?)

# Delete Selected end to end (api/packages.php POST ?action=delete): the
# fileless wiring package is unassigned to any action, so the delete
# removes the row and reports it.
PKG_WIRING_ID=$(dbq "select ID from CONTENT.PACKAGES where NAME='Deploy Pkg Wiring';")
code=$(curl -k -s -o "$RUN/pkgdel.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    --data "{\"ids\": [$PKG_WIRING_ID]}" "https://127.0.0.1:$WPORT/api/packages.php?action=delete")
check "console: package delete endpoint accepts the admin session (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$RUN/pkgdel.json" 2>/dev/null)"
check "console: the delete response reports the package deleted and nothing blocked" \
    $(python3 -c "
import json, sys
d = json.load(open('$RUN/pkgdel.json'))
sys.exit(0 if d['ok'] and [x['id'] for x in d['deleted']] == [$PKG_WIRING_ID] and d['blocked'] == [] and d['notfound'] == [] else 1)
" 2>/dev/null; echo $?)
check "console: the deleted package row is gone" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where ID = $PKG_WIRING_ID;")" = "0" ]; echo $?)

# --- package edit form (admin/packages.php action=edit) + revisions ----------
# The Edit Selected button opens the create form pre-filled with the selected
# package's stored values (the "Deploy Test Package" created above). A valid
# edit updates the row, stamps MODIFIED/EDITOR, and snapshots the pre-edit
# state into PACKAGEHISTORY (+PACKAGEHISTORYFILES); the Revisions select
# lists the prior revisions and the retention count (PKGREVS) prunes the
# oldest beyond the cap.
PKG_EDIT_ID=$(dbq "select ID from CONTENT.PACKAGES where NAME='Deploy Test Package';")
code=$(curl -k -s -o "$RUN/package-edit.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages&action=edit&id=$PKG_EDIT_ID")
check "console: package edit form renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: edit form title is Edit Package" \
    $(grep -qF '<h1>Edit Package</h1>' "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: edit form carries the hidden packageid" \
    $(grep -qF "name=\"packageid\" value=\"$PKG_EDIT_ID\"" "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-fills the name" \
    $(grep -qF 'name="pkgname" tabindex="1" style="width: 400px;" maxlength="128" value="Deploy Test Package"' "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-fills the description" \
    $(grep -qF 'name="pkgdesc" tabindex="2" style="width: 400px;" maxlength="128" value="End-to-end package created by the deploy test"' "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-fills the download timeout (2 min)" \
    $(grep -qF 'id="timeout" name="timeout" tabindex="3" type="text" style="width: 30px;" value="2"' "$RUN/package-edit.html" 2>/dev/null \
        && grep -q '<option value="min" selected="selected">' "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-fills the completion timeout (5 min)" \
    $(grep -qF 'id="dtimeout" name="dtimeout" tabindex="5" type="text" style="width: 30px;" value="5"' "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-selects the package's content set" \
    $(grep -qF "value=\"$CSET_ID\" selected=\"selected\"" "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: edit form payload carries the stored per-OS state and file" \
    $(grep -qF 'var editData = ' "$RUN/package-edit.html" 2>/dev/null \
        && grep -qF 'pkgfile.bin' "$RUN/package-edit.html" 2>/dev/null; echo $?)
check "console: create form has no Revisions select" \
    $(! grep -q 'id="revisions"' "$RUN/package-new.html" 2>/dev/null; echo $?)

# A valid edit updates the row, stamps MODIFIED/EDITOR, and snapshots the
# pre-edit state as revision 1 (with its file attachment).
code=$(curl -k -s -D "$RUN/pkg-edit-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "packageid=$PKG_EDIT_ID" \
    --data-urlencode "pkgname=Deploy Test Package" \
    --data-urlencode "pkgdesc=Edited by the deploy test" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lscript=echo edit-probe-42" \
    --data-urlencode "lfiles[]=$UPFILEID" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "console: valid package edit POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: edit POST redirected to the plain list" \
    $(grep -qi "Location:.*view=packages" "$RUN/pkg-edit-post.hdr" 2>/dev/null \
        && ! grep -qi "action=edit" "$RUN/pkg-edit-post.hdr" 2>/dev/null; echo $?)
check "package row updated with the posted fields" \
    $([ "$(dbq "select if(DESCRIPTION='Edited by the deploy test' and DOWNLOADTIMEOUT='45S' and COMPLETIONTIMEOUT='5M' and LSCRIPT='echo edit-probe-42' and MODIFIED is not null and EDITOR='$AUTHOR_ID','yes','no') from CONTENT.PACKAGES where ID='$PKG_EDIT_ID';")" = "yes" ]; echo $?)
check "edit did not add a second row" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGES where NAME='Deploy Test Package';")" = "1" ]; echo $?)
check "edit snapshotted the pre-edit state as revision 1" \
    $([ "$(dbq "select if(NAME='Deploy Test Package' and DESCRIPTION='End-to-end package created by the deploy test' and DOWNLOADTIMEOUT='2M' and LSCRIPT='/bin/sh ./' and TIMESTAMP is not null and EDITOR='$AUTHOR_ID','yes','no') from CONTENT.PACKAGEHISTORY where ID='$PKG_EDIT_ID' and REV=1;")" = "yes" ]; echo $?)
check "revision 1 carries the pre-edit file attachment" \
    $([ "$(dbq "select if(OS='Linux' and FILEID='$UPFILEID' and PATH='pkgfile.bin','yes','no') from CONTENT.PACKAGEHISTORYFILES where ID='$PKG_EDIT_ID' and REV=1;")" = "yes" ]; echo $?)
check "PACKAGEHISTORY carries the PACKAGE_REV unique key" \
    $([ "$(dbq "select count(*) from information_schema.STATISTICS where TABLE_SCHEMA='CONTENT' and TABLE_NAME='PACKAGEHISTORY' and INDEX_NAME='PACKAGE_REV' and NON_UNIQUE=0;")" = "2" ]; echo $?)

# A second edit snapshots the intermediate state as revision 2.
code=$(curl -k -s -D "$RUN/pkg-edit2-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "packageid=$PKG_EDIT_ID" \
    --data-urlencode "pkgname=Deploy Test Package" \
    --data-urlencode "pkgdesc=Edited twice by the deploy test" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lscript=echo edit-probe-43" \
    --data-urlencode "lfiles[]=$UPFILEID" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "console: second edit POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "second edit snapshotted the intermediate state as revision 2" \
    $([ "$(dbq "select if(DESCRIPTION='Edited by the deploy test' and LSCRIPT='echo edit-probe-42','yes','no') from CONTENT.PACKAGEHISTORY where ID='$PKG_EDIT_ID' and REV=2;")" = "yes" ]; echo $?)

# The edit form now offers the prior revisions: the multi-line Revisions
# select lists each snapshot's datetime (newest first) and the embedded
# payload carries the old commands so a selection loads them without a
# round trip.
code=$(curl -k -s -o "$RUN/package-edit-rev.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages&action=edit&id=$PKG_EDIT_ID")
check "console: edit form with history renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: Revisions label is bold with a line break" \
    $(grep -qF '<span style="color: #444; font-weight: bold;">Revisions:</span><br>' "$RUN/package-edit-rev.html" 2>/dev/null; echo $?)
check "console: Revisions select lists both prior revisions' datetimes" \
    $(grep -q 'id="revisions"' "$RUN/package-edit-rev.html" 2>/dev/null \
        && grep -q 'size="5"' "$RUN/package-edit-rev.html" 2>/dev/null \
        && grep -qE 'value="2">[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}<' "$RUN/package-edit-rev.html" 2>/dev/null \
        && grep -qE 'value="1">[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}<' "$RUN/package-edit-rev.html" 2>/dev/null; echo $?)
check "console: Revisions select leads with the Current option" \
    $(grep -A1 'value="Current"' "$RUN/package-edit-rev.html" 2>/dev/null | grep -q 'value="2">'; echo $?)
modts=$(dbq "select MODIFIED from CONTENT.PACKAGES where ID='$PKG_EDIT_ID';")
check "console: Current option is selected by default and shows the current datetime" \
    $(grep -qF "value=\"Current\" selected=\"selected\">Current ($modts)</option>" "$RUN/package-edit-rev.html" 2>/dev/null; echo $?) "modts=[$modts]"
check "console: revision payload carries the pre-edit command" \
    $(grep -q 'revisionData' "$RUN/package-edit-rev.html" 2>/dev/null \
        && grep -q 'echo edit-probe-42' "$RUN/package-edit-rev.html" 2>/dev/null; echo $?)

# Enforce the retention count: set PKGREVS to 2, do a third edit, and verify
# only the two newest revisions survive (the oldest is pruned, with its file
# attachments).
dbq "update SYSTEM.CONFIG set CVAL='2' where CKEY='PKGREVS';"
code=$(curl -k -s -D "$RUN/pkg-edit3-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "packageid=$PKG_EDIT_ID" \
    --data-urlencode "pkgname=Deploy Test Package" \
    --data-urlencode "pkgdesc=Edited three times by the deploy test" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lscript=echo edit-probe-44" \
    --data-urlencode "lfiles[]=$UPFILEID" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "console: third edit POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "retention: only the two newest revisions survive (PKGREVS=2)" \
    $([ "$(dbq "select group_concat(REV order by REV) from CONTENT.PACKAGEHISTORY where ID='$PKG_EDIT_ID';")" = "2,3" ]; echo $?)
check "retention: the pruned revision's file attachments are removed" \
    $([ "$(dbq "select count(*) from CONTENT.PACKAGEHISTORYFILES where ID='$PKG_EDIT_ID' and REV=1;")" = "0" ]; echo $?)
# History disabled (PKGREVS=0): the edit still applies, but no revision is
# snapshotted.
dbq "update SYSTEM.CONFIG set CVAL='0' where CKEY='PKGREVS';"
code=$(curl -k -s -D "$RUN/pkg-edit4-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "packageid=$PKG_EDIT_ID" \
    --data-urlencode "pkgname=Deploy Test Package" \
    --data-urlencode "pkgdesc=Edited with history disabled" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "dtimeout=5" \
    --data-urlencode "ctint=min" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lscript=echo edit-probe-45" \
    --data-urlencode "lfiles[]=$UPFILEID" \
    "https://127.0.0.1:$WPORT/admin/packages.php")
check "console: fourth edit (history disabled) POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "history disabled: the edit applies but no revision is snapshotted (PKGREVS=0)" \
    $([ "$(dbq "select if(DESCRIPTION='Edited with history disabled' and LSCRIPT='echo edit-probe-45','yes','no') from CONTENT.PACKAGES where ID='$PKG_EDIT_ID';")" = "yes" ] \
        && [ "$(dbq "select count(*) from CONTENT.PACKAGEHISTORY where ID='$PKG_EDIT_ID';")" = "2" ]; echo $?)
# With history disabled the edit form renders no Revisions select, even
# though prior revisions still exist in PACKAGEHISTORY.
code=$(curl -k -s -o "$RUN/package-edit-nohist.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages&action=edit&id=$PKG_EDIT_ID")
check "history disabled: the edit form renders no Revisions select (PKGREVS=0)" \
    $([ "$code" = "200" ] && ! grep -q 'id="revisions"' "$RUN/package-edit-nohist.html" 2>/dev/null; echo $?) "got: $code"
dbq "update SYSTEM.CONFIG set CVAL='5' where CKEY='PKGREVS';"

# The list's Edit Selected button: enabled only for a single selection, and
# opens the edit form for the selected package.
code=$(curl -k -s -o "$RUN/packages.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages")
check "console: packages Edit Selected button is present" \
    $(grep -qF 'id="modify"' "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages Edit Selected enables only for a single selection" \
    $(grep -qF "mod.disabled = (n === 1) ? false : 'disabled'" "$RUN/packages.html" 2>/dev/null; echo $?)
check "console: packages Edit Selected opens the edit form for the selected package" \
    $(grep -qF "pkgModifyBtn.addEventListener('click'" "$RUN/packages.html" 2>/dev/null \
        && grep -qF "view=packages&action=edit&id=" "$RUN/packages.html" 2>/dev/null; echo $?)

# The Content Sets list carries the same displayed-of-total + selection
# counters, and its Sensors/Packages columns must count the set's content
# via the CSET foreign key (the old join on the child tables' primary keys
# only matched rows whose own ID equaled the set's ID).
csensors=$(dbq "select count(*) from CONTENT.SENSORS where CSET='$CSET_ID';")
code=$(curl -k -s -o "$RUN/csets.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=csets")
check "console: content sets list renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: content sets top row is displayed of total items with an empty selection span" \
    $(grep -q 'id="viscount"' "$RUN/csets.html" 2>/dev/null \
        && grep -q 'id="totcount"' "$RUN/csets.html" 2>/dev/null \
        && grep -qF 'items <span id="selcount"></span>' "$RUN/csets.html" 2>/dev/null; echo $?)
check "console: content sets displayed count tracks the text filter" \
    $(grep -qF "attachTextFilter('csetsfilter', function (visible)" "$RUN/csets.html" 2>/dev/null \
        && grep -qF "document.getElementById('viscount').textContent = visible" "$RUN/csets.html" 2>/dev/null; echo $?)
check "console: content sets selection span renders (N Selected) when rows are checked" \
    $(grep -qF "textContent = checkTrigger > 0 ? '(' + checkTrigger + ' Selected)' : ''" "$RUN/csets.html" 2>/dev/null; echo $?)
check "console: content sets Sensors column counts the set's sensors via CSET" \
    $(grep -qF "\"${CSET_ID}E\" style=\"background-color: #494a69; font-weight: normal;\">$csensors</td>" "$RUN/csets.html" 2>/dev/null; echo $?) \
    "expected: $csensors"

# --- content set create form (admin/csets.php POST handler) ------------------
# The create form posts directly to /admin/csets.php. Its category list is
# JS state (the cscats select is not a form field): the form's JS copies it
# into repeated cat[] hidden inputs on submit - an existing category posts
# its CATEGORIES row id, a newly added one posts "n:<name>".
# A user group for the group-restriction select (the console's User Groups
# page is not wired yet, so the test seeds the row directly) - inserted
# before the form is fetched so the select offers it.
dbq "insert into AUTH.GROUPS (NAME,AUTHOR,CREATED) values ('Deploy Test Group','$AUTHOR_ID',now());"
CSGROUP_ID=$(dbq "select ID from AUTH.GROUPS where NAME='Deploy Test Group';")
code=$(curl -k -s -o "$RUN/cset-new.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=csets&action=new")
check "console: content set create form renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: the content set form carries the CSRF token field" \
    $(grep -q "name=\"csrf\" value=\"$CSRF\"" "$RUN/cset-new.html" 2>/dev/null; echo $?)
check "console: the content set form's cancel overlay asks to confirm with Go Back and Confirm" \
    $(grep -q "message: 'You have made changes to this content set that have not been saved. Are you sure you want to cancel?'" "$RUN/cset-new.html" 2>/dev/null \
        && grep -q "label: 'Go Back'" "$RUN/cset-new.html" 2>/dev/null \
        && grep -q "label: 'Confirm'" "$RUN/cset-new.html" 2>/dev/null; echo $?)
# A <button> inside the form defaults to type="submit": without
# type="button" every Add / Remove click also submits the form.
check "console: the category buttons carry type=button (no accidental submit)" \
    $(grep -qF 'type="button" id="addcat"' "$RUN/cset-new.html" 2>/dev/null \
        && grep -qF 'type="button" id="rmselcat"' "$RUN/cset-new.html" 2>/dev/null \
        && grep -qF 'type="button" id="rmallcat"' "$RUN/cset-new.html" 2>/dev/null; echo $?)
check "console: the category list posts as repeated hidden inputs" \
    $(grep -qF "inp.name = 'cat[]'" "$RUN/cset-new.html" 2>/dev/null; echo $?)
check "console: the group restriction select lists the user groups" \
    $(grep -qF "value=\"$CSGROUP_ID\">Deploy Test Group</option>" "$RUN/cset-new.html" 2>/dev/null; echo $?)

# A valid create with both restrictions and two categories.
code=$(curl -k -s -D "$RUN/cset-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csname=Deploy Test Set" \
    --data-urlencode "csdesc=End-to-end content set created by the deploy test" \
    --data-urlencode "roleres=on" \
    --data-urlencode "minlevel=2" \
    --data-urlencode "groupres=on" \
    --data-urlencode "groupsel=$CSGROUP_ID" \
    --data-urlencode "cat[]=n:Alpha" \
    --data-urlencode "cat[]=n:Beta" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: valid content set create POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: create POST redirected to the plain list" \
    $(grep -qi "Location:.*view=csets" "$RUN/cset-post.hdr" 2>/dev/null \
        && ! grep -qi "action=" "$RUN/cset-post.hdr" 2>/dev/null; echo $?)
CSET2_ID=$(dbq "select ID from CONTENT.SETS where NAME='Deploy Test Set';")
check "content set row stored with the posted fields" \
    $([ "$(dbq "select if(DESCRIPTION='End-to-end content set created by the deploy test' and MINROLE=2 and GROUPID='$CSGROUP_ID' and REQUIRED=0 and LOCKED=0 and OWNER='$AUTHOR_ID' and CREATED is not null,'yes','no') from CONTENT.SETS where ID='$CSET2_ID';")" = "yes" ]; echo $?)
check "the posted categories are stored as CATEGORIES rows" \
    $([ "$(dbq "select group_concat(NAME order by NAME separator ',') from CONTENT.CATEGORIES where CSID='$CSET2_ID';")" = "Alpha,Beta" ]; echo $?)

# A duplicate name is rejected (case-insensitive collation) and adds no row.
code=$(curl -k -s -D "$RUN/cset-dup.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csname=deploy test set" \
    --data-urlencode "csdesc=Duplicate attempt" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: duplicate content set name redirects to the form with err=dupname" \
    $(grep -qi "Location:.*action=new&err=dupname" "$RUN/cset-dup.hdr" 2>/dev/null; echo $?)
# The collation is case-insensitive, so the lowercase probe matches the
# original row: exactly one row may carry the name.
check "console: the duplicate create added no row" \
    $([ "$(dbq "select count(*) from CONTENT.SETS where NAME='deploy test set';")" = "1" ]; echo $?)
# An invalid name is rejected before any DB check.
code=$(curl -k -s -D "$RUN/cset-bad.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csname=-bad name" \
    --data-urlencode "csdesc=Invalid name attempt" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: invalid content set name redirects to the form with err=name" \
    $(grep -qi "Location:.*action=new&err=name" "$RUN/cset-bad.hdr" 2>/dev/null; echo $?)
# A POST without the CSRF token is a forged cross-site submission.
code=$(curl -k -s -D "$RUN/cset-notoken.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csname=Deploy CSRF Set" \
    --data-urlencode "csdesc=No token" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: content set POST without a CSRF token redirects with err=csrf" \
    $(grep -qi "Location:.*action=new&err=csrf" "$RUN/cset-notoken.hdr" 2>/dev/null; echo $?)

# --- content set edit form (admin/csets.php action=edit) ---------------------
# The Edit Selected button opens the create form pre-filled with the selected
# set's stored values (the "Deploy Test Set" created above). A valid edit
# updates the row, stamps MODIFIED/EDITOR, and replaces the categories -
# the kept categories post their row ids, so the ids (and any PACKAGES/
# SENSORS rows referencing them) survive the save.
code=$(curl -k -s -o "$RUN/cset-edit.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=csets&action=edit&id=$CSET2_ID")
check "console: content set edit form renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: edit form title is Edit Content Set" \
    $(grep -qF '<h1>Edit Content Set</h1>' "$RUN/cset-edit.html" 2>/dev/null; echo $?)
check "console: edit form carries the hidden csetid" \
    $(grep -qF "name=\"csetid\" value=\"$CSET2_ID\"" "$RUN/cset-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-fills the name" \
    $(grep -qF 'name="csname" style="width: 400px;" maxlength="128" value="Deploy Test Set"' "$RUN/cset-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-fills the description" \
    $(grep -qF 'name="csdesc" style="width: 400px;" maxlength="128" value="End-to-end content set created by the deploy test"' "$RUN/cset-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-checks the role restriction at the stored level" \
    $(grep -qF 'id="roleres" type="checkbox" onclick="rrestrictToggle();" checked="checked"' "$RUN/cset-edit.html" 2>/dev/null \
        && grep -qF '<option value="2" selected="selected">Power Users</option>' "$RUN/cset-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-checks the group restriction at the stored group" \
    $(grep -qF 'id="groupres" type="checkbox" onclick="grestrictToggle();" checked="checked"' "$RUN/cset-edit.html" 2>/dev/null \
        && grep -qF "value=\"$CSGROUP_ID\" selected=\"selected\">Deploy Test Group</option>" "$RUN/cset-edit.html" 2>/dev/null; echo $?)
ALPHA_ID=$(dbq "select ID from CONTENT.CATEGORIES where CSID='$CSET2_ID' and NAME='Alpha';")
BETA_ID=$(dbq "select ID from CONTENT.CATEGORIES where CSID='$CSET2_ID' and NAME='Beta';")
check "console: edit form pre-fills the category options with their row ids" \
    $(grep -qF "<option value=\"$ALPHA_ID\">Alpha</option>" "$RUN/cset-edit.html" 2>/dev/null \
        && grep -qF "<option value=\"$BETA_ID\">Beta</option>" "$RUN/cset-edit.html" 2>/dev/null; echo $?)

# A valid edit: new description, the role level raised, Alpha kept by id,
# Beta removed, Gamma added.
code=$(curl -k -s -D "$RUN/cset-edit-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csetid=$CSET2_ID" \
    --data-urlencode "csname=Deploy Test Set" \
    --data-urlencode "csdesc=Edited by the deploy test" \
    --data-urlencode "roleres=on" \
    --data-urlencode "minlevel=3" \
    --data-urlencode "groupres=on" \
    --data-urlencode "groupsel=$CSGROUP_ID" \
    --data-urlencode "cat[]=$ALPHA_ID" \
    --data-urlencode "cat[]=n:Gamma" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: valid content set edit POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: edit POST redirected to the plain list" \
    $(grep -qi "Location:.*view=csets" "$RUN/cset-edit-post.hdr" 2>/dev/null \
        && ! grep -qi "action=edit" "$RUN/cset-edit-post.hdr" 2>/dev/null; echo $?)
check "content set row updated with the posted fields" \
    $([ "$(dbq "select if(DESCRIPTION='Edited by the deploy test' and MINROLE=3 and MODIFIED is not null and EDITOR='$AUTHOR_ID','yes','no') from CONTENT.SETS where ID='$CSET2_ID';")" = "yes" ]; echo $?)
check "edit did not add a second row" \
    $([ "$(dbq "select count(*) from CONTENT.SETS where NAME='Deploy Test Set';")" = "1" ]; echo $?)
check "the kept category kept its row id; the removed one is gone; the new one was inserted" \
    $([ "$(dbq "select group_concat(NAME order by NAME separator ',') from CONTENT.CATEGORIES where CSID='$CSET2_ID';")" = "Alpha,Gamma" ] \
        && [ "$(dbq "select count(*) from CONTENT.CATEGORIES where ID='$ALPHA_ID' and CSID='$CSET2_ID';")" = "1" ] \
        && [ "$(dbq "select count(*) from CONTENT.CATEGORIES where ID='$BETA_ID';")" = "0" ]; echo $?)

# A locked set cannot be modified: the POST is refused and the edit form
# renders the locked notice in place.
dbq "update CONTENT.SETS set LOCKED=1 where ID='$CSET2_ID';"
code=$(curl -k -s -D "$RUN/cset-locked.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csetid=$CSET2_ID" \
    --data-urlencode "csname=Deploy Test Set" \
    --data-urlencode "csdesc=Locked edit attempt" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: edit POST for a locked set redirects with err=locked" \
    $(grep -qi "Location:.*action=edit&id=$CSET2_ID&err=locked" "$RUN/cset-locked.hdr" 2>/dev/null; echo $?)
check "console: the locked edit refused the change" \
    $([ "$(dbq "select if(DESCRIPTION='Edited by the deploy test' and MODIFIED is not null,'yes','no') from CONTENT.SETS where ID='$CSET2_ID';")" = "yes" ]; echo $?)
code=$(curl -k -s -o "$RUN/cset-locked.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=csets&action=edit&id=$CSET2_ID")
check "console: the edit form of a locked set renders the locked notice" \
    $([ "$code" = "200" ] \
        && grep -qF '<h1 style="color: red">Content Set Locked</h1>' "$RUN/cset-locked.html" 2>/dev/null; echo $?) "got: $code"
dbq "update CONTENT.SETS set LOCKED=0 where ID='$CSET2_ID';"
# A missing/unknown id renders the not-found notice in place.
code=$(curl -k -s -o "$RUN/cset-ghost.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=csets&action=edit&id=999999")
check "console: content set edit with an unknown id renders not found" \
    $([ "$code" = "200" ] \
        && grep -qF '<h1 style="color: red">Content Set Not Found</h1>' "$RUN/cset-ghost.html" 2>/dev/null; echo $?) "got: $code"

# The list's Edit Selected button: opens the edit form for the selected set
# (rowHighlight() only enables it for a single selection), and the created
# set appears in the list.
code=$(curl -k -s -o "$RUN/csets.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=csets")
check "console: the created content set appears in the list" \
    $(grep -qF "Deploy Test Set" "$RUN/csets.html" 2>/dev/null; echo $?)
check "console: content sets Edit Selected opens the edit form for the selected set" \
    $(grep -qF "csModifyBtn.addEventListener('click'" "$RUN/csets.html" 2>/dev/null \
        && grep -qF "view=csets&action=edit&id=" "$RUN/csets.html" 2>/dev/null; echo $?)

# --- content set delete (api/csets.php POST ?action=delete) ------------------
# The Delete Selected button posts the checked ids to the delete endpoint.
# A deleted set's packages/sensors move to the default content sets
# (SYSTEM.CONFIG DEFPKGSET/DEFSENSORSET, the server options' "Default
# Content Set" dropdowns; the installer's "Luminum Default" set when the
# stored value is missing or stale), the moved rows' category references
# (the set's own CATEGORIES rows) are nulled, and the set's CATEGORIES
# rows and SETS row are removed. Required ("Luminum Default"), locked, and
# default sets are refused and reported back.
check "console: content sets Delete Selected confirms via the overlay and posts to the delete endpoint" \
    $(grep -qF "csDeleteBtn.addEventListener('click'" "$RUN/csets.html" 2>/dev/null \
        && grep -qF '/api/csets.php?action=delete' "$RUN/csets.html" 2>/dev/null \
        && grep -qF "LuminumOverlay.show" "$RUN/csets.html" 2>/dev/null; echo $?)

# A fresh set with one package and one sensor, each in the set's category.
code=$(curl -k -s -D "$RUN/cset3-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csname=Deploy Delete Set" \
    --data-urlencode "csdesc=End-to-end content set delete by the deploy test" \
    --data-urlencode "cat[]=n:Delta" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: content set for the delete test created (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
CSET3_ID=$(dbq "select ID from CONTENT.SETS where NAME='Deploy Delete Set';")
DELTA_ID=$(dbq "select ID from CONTENT.CATEGORIES where CSID='$CSET3_ID' and NAME='Delta';")
dbq "insert into CONTENT.PACKAGES (NAME,DESCRIPTION,CSET,CATEGORY,AUTHOR,CREATED) values ('Deploy Delete Pkg','Moved by the content set delete',$CSET3_ID,$DELTA_ID,$AUTHOR_ID,now());"
PKG_DEL_ID=$(dbq "select ID from CONTENT.PACKAGES where NAME='Deploy Delete Pkg';")
dbq "insert into CONTENT.SENSORS (NAME,DESCRIPTION,CSET,CATEGORY,AUTHOR,CREATED) values ('Deploy Delete Sensor','Moved by the content set delete',$CSET3_ID,$DELTA_ID,$AUTHOR_ID,now());"
SEN_DEL_ID=$(dbq "select ID from CONTENT.SENSORS where NAME='Deploy Delete Sensor';")

# A set that is the default for packages or sensors cannot be deleted -
# its content would have nowhere to move. (SYSTEM.CONFIG has no unique
# key, so the rows are replaced, not appended.)
dbq "delete from SYSTEM.CONFIG where CKEY in ('DEFPKGSET','DEFSENSORSET'); insert into SYSTEM.CONFIG (CKEY,CVAL) values ('DEFPKGSET','$CSET3_ID'),('DEFSENSORSET','$CSET3_ID');"
code=$(curl -k -s -o "$RUN/csetdel-def.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    --data "{\"ids\": [$CSET3_ID]}" "https://127.0.0.1:$WPORT/api/csets.php?action=delete")
check "console: content set delete endpoint accepts the admin session (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$RUN/csetdel-def.json" 2>/dev/null)"
check "console: deleting the default content set is refused and reported" \
    $(python3 -c "
import json, sys
d = json.load(open('$RUN/csetdel-def.json'))
sys.exit(0 if d['ok'] and d['deleted'] == [] and d['notfound'] == [] and len(d['blocked']) == 1 and d['blocked'][0]['id'] == $CSET3_ID and d['blocked'][0]['name'] == 'Deploy Delete Set' and d['blocked'][0]['reason'] == 'default content set' else 1)
" 2>/dev/null; echo $?)
check "console: the refused default set still exists with its content" \
    $([ "$(dbq "select count(*) from CONTENT.SETS where ID='$CSET3_ID';")" = "1" ] \
        && [ "$(dbq "select count(*) from CONTENT.PACKAGES where ID='$PKG_DEL_ID' and CSET='$CSET3_ID' and CATEGORY='$DELTA_ID';")" = "1" ] \
        && [ "$(dbq "select count(*) from CONTENT.SENSORS where ID='$SEN_DEL_ID' and CSET='$CSET3_ID' and CATEGORY='$DELTA_ID';")" = "1" ]; echo $?)

# The required "Luminum Default" set (seeded REQUIRED = 1) cannot be
# deleted.
code=$(curl -k -s -o "$RUN/csetdel-req.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    --data "{\"ids\": [$CSET_ID]}" "https://127.0.0.1:$WPORT/api/csets.php?action=delete")
check "console: deleting the required 'Luminum Default' set is refused and reported" \
    $(python3 -c "
import json, sys
d = json.load(open('$RUN/csetdel-req.json'))
sys.exit(0 if d['ok'] and d['deleted'] == [] and d['notfound'] == [] and len(d['blocked']) == 1 and d['blocked'][0]['id'] == $CSET_ID and d['blocked'][0]['name'] == 'Luminum Default' and d['blocked'][0]['reason'] == 'required content set' else 1)
" 2>/dev/null; echo $?)
check "console: the required set still exists" \
    $([ "$(dbq "select count(*) from CONTENT.SETS where ID='$CSET_ID' and NAME='Luminum Default';")" = "1" ]; echo $?)

# A locked set cannot be deleted.
code=$(curl -k -s -D "$RUN/cset4-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csname=Deploy Locked Set" \
    --data-urlencode "csdesc=Locked content set for the delete test" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: locked content set for the delete test created (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
CSET4_ID=$(dbq "select ID from CONTENT.SETS where NAME='Deploy Locked Set';")
dbq "update CONTENT.SETS set LOCKED=1 where ID='$CSET4_ID';"
code=$(curl -k -s -o "$RUN/csetdel-locked.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    --data "{\"ids\": [$CSET4_ID]}" "https://127.0.0.1:$WPORT/api/csets.php?action=delete")
check "console: deleting a locked content set is refused and reported" \
    $(python3 -c "
import json, sys
d = json.load(open('$RUN/csetdel-locked.json'))
sys.exit(0 if d['ok'] and d['deleted'] == [] and d['notfound'] == [] and len(d['blocked']) == 1 and d['blocked'][0]['id'] == $CSET4_ID and d['blocked'][0]['name'] == 'Deploy Locked Set' and d['blocked'][0]['reason'] == 'locked' else 1)
" 2>/dev/null; echo $?)
dbq "update CONTENT.SETS set LOCKED=0 where ID='$CSET4_ID';"

# A POST without the CSRF token is a forged cross-site submission.
code=$(curl -k -s -o "$RUN/csetdel-notoken.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" \
    --data "{\"ids\": [$CSET4_ID]}" "https://127.0.0.1:$WPORT/api/csets.php?action=delete")
check "console: content set delete POST without a CSRF token is rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code"

# The default-set config is cleared: with no stored value the content
# moves to the installer's "Luminum Default" set (the fallback).
dbq "delete from SYSTEM.CONFIG where CKEY in ('DEFPKGSET','DEFSENSORSET');"
code=$(curl -k -s -o "$RUN/csetdel.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    --data "{\"ids\": [$CSET3_ID, $CSET4_ID]}" "https://127.0.0.1:$WPORT/api/csets.php?action=delete")
check "console: content set delete of two sets succeeds (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$RUN/csetdel.json" 2>/dev/null)"
check "console: the delete response reports both sets deleted with their moved content counts" \
    $(python3 -c "
import json, sys
d = json.load(open('$RUN/csetdel.json'))
byid = {x['id']: x for x in d['deleted']}
sys.exit(0 if d['ok'] and sorted(byid) == sorted([$CSET3_ID, $CSET4_ID]) and d['blocked'] == [] and d['notfound'] == []
    and byid[$CSET3_ID]['packages'] == 1 and byid[$CSET3_ID]['sensors'] == 1
    and byid[$CSET4_ID]['packages'] == 0 and byid[$CSET4_ID]['sensors'] == 0 else 1)
" 2>/dev/null; echo $?)
check "the deleted sets' rows and categories are gone" \
    $([ "$(dbq "select count(*) from CONTENT.SETS where ID in ('$CSET3_ID','$CSET4_ID');")" = "0" ] \
        && [ "$(dbq "select count(*) from CONTENT.CATEGORIES where CSID in ('$CSET3_ID','$CSET4_ID');")" = "0" ]; echo $?)
check "the deleted set's package moved to the default set with its category reference nulled" \
    $([ "$(dbq "select if(CSET='$CSET_ID' and CATEGORY is null,'yes','no') from CONTENT.PACKAGES where ID='$PKG_DEL_ID';")" = "yes" ]; echo $?)
check "the deleted set's sensor moved to the default set with its category reference nulled" \
    $([ "$(dbq "select if(CSET='$CSET_ID' and CATEGORY is null,'yes','no') from CONTENT.SENSORS where ID='$SEN_DEL_ID';")" = "yes" ]; echo $?)
check "an unknown id is reported notfound" \
    $(curl -k -s -o "$RUN/csetdel-ghost.json" -b "$RUN/cookies" \
        -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
        --data '{"ids": [999999]}' "https://127.0.0.1:$WPORT/api/csets.php?action=delete" \
        && python3 -c "
import json, sys
d = json.load(open('$RUN/csetdel-ghost.json'))
sys.exit(0 if d['ok'] and d['deleted'] == [] and d['blocked'] == [] and d['notfound'] == [999999] else 1)
" 2>/dev/null; echo $?)
# Restore the config state this section started from: the sensor default
# the earlier sensor section stored (the package default did not exist).
dbq "insert into SYSTEM.CONFIG (CKEY,CVAL) values ('DEFSENSORSET','$CSET_ID');"

# The required "Luminum Default" set cannot be edited either: the edit
# form renders the required notice in place, and the POST is refused.
code=$(curl -k -s -o "$RUN/cset-req.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=csets&action=edit&id=$CSET_ID")
check "console: the edit form of the required set renders the required notice" \
    $([ "$code" = "200" ] \
        && grep -qF '<h1 style="color: red">Content Set Required</h1>' "$RUN/cset-req.html" 2>/dev/null; echo $?) "got: $code"
code=$(curl -k -s -D "$RUN/cset-req-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "csetid=$CSET_ID" \
    --data-urlencode "csname=Luminum Default" \
    --data-urlencode "csdesc=Required edit attempt" \
    "https://127.0.0.1:$WPORT/admin/csets.php")
check "console: edit POST for the required set redirects with err=required" \
    $(grep -qi "Location:.*action=edit&id=$CSET_ID&err=required" "$RUN/cset-req-post.hdr" 2>/dev/null; echo $?)
check "console: the required edit refused the change" \
    $([ "$(dbq "select if(DESCRIPTION='Default content set created by the Luminum installer' and MODIFIED is null,'yes','no') from CONTENT.SETS where ID='$CSET_ID';")" = "yes" ]; echo $?)

# The Scheduled Actions table is still a row-less stub, but its header carries
# the same displayed-of-total + selection structure so no markup change is
# needed when the rows land.
code=$(curl -k -s -o "$RUN/actions.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=actions")
check "console: scheduled actions list renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: scheduled actions top row is displayed of total Items with an empty selection span" \
    $(grep -q 'id="viscount"' "$RUN/actions.html" 2>/dev/null \
        && grep -q 'id="totcount"' "$RUN/actions.html" 2>/dev/null \
        && grep -qF 'Items <span id="selcount"></span>' "$RUN/actions.html" 2>/dev/null; echo $?)
check "console: scheduled actions displayed count tracks the text filter" \
    $(grep -qF "attachTextFilter('actionsfilter', function (visible)" "$RUN/actions.html" 2>/dev/null \
        && grep -qF "document.getElementById('viscount').textContent = visible" "$RUN/actions.html" 2>/dev/null; echo $?)
code=$(curl -k -s -o "$RUN/actionhistory.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=actionhistory")
check "console: action history list renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: action history top row is displayed of total Items with an empty selection span" \
    $(grep -q 'id="viscount"' "$RUN/actionhistory.html" 2>/dev/null \
        && grep -q 'id="totcount"' "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF 'Items <span id="selcount"></span>' "$RUN/actionhistory.html" 2>/dev/null; echo $?)
# The Action History table is wired to /api/actionhistory.php (docs/p2p.md 6):
# the rows are rendered client-side by LuminumTable from the polled JSON, and
# the text filter drives the displayed-of-total counter through the page's
# apply (filterRows + the viscount update), not the stub's attachTextFilter.
check "console: action history displayed count tracks the text filter" \
    $(grep -qF "document.getElementById('actionhistoryfilter').addEventListener('input'" "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF "document.getElementById('viscount').textContent = visible.length" "$RUN/actionhistory.html" 2>/dev/null; echo $?)
check "console: action history renders its header and body via LuminumTable" \
    $(grep -qF "LuminumTable.headerHTML(ahConfig)" "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF "LuminumTable.render(ahTableEl, ahConfig" "$RUN/actionhistory.html" 2>/dev/null; echo $?)
# The table's columns: Status, Name, Package, Issuer, Type, Start Date,
# End Date - Name is the action's own name (the API serves it reserved,
# null until the Deploy Action screen lands), Package is the deployed
# package's name, the Issuer column sits between Package and Type, the
# Targeted column is gone (the API still serves the hostname for the
# details page), and the Last Modification / Modified By columns are gone
# (the API still serves those fields for the details page).
python3 - "$RUN/actionhistory.html" <<'EOF'
import re, sys
html = open(sys.argv[1]).read()
m = re.search(r"var ahConfig = \{(.*?)\n\};", html, re.S)
assert m, "ahConfig not found"
labels = re.findall(r"label: '([^']+)'", m.group(1))
assert labels == ['Status', 'Name', 'Package', 'Issuer', 'Type', 'Start Date', 'End Date'], labels
EOF
check "console: action history columns are Status, Name, Package, Issuer, Type, Start Date, End Date" $?
check "console: action history drops the Last Modification and Modified By columns" \
    $(! grep -qF "'Last Modification'" "$RUN/actionhistory.html" 2>/dev/null \
        && ! grep -qF "'Modified By'" "$RUN/actionhistory.html" 2>/dev/null; echo $?)
python3 - "$RUN/actionhistory.html" <<'EOF'
import sys
html = open(sys.argv[1]).read()
i1 = html.find('>Reissue Selected</button>')
i2 = html.find('>Stop Selected</button>')
i3 = html.find('>Get Info</button>')
assert 0 <= i1 < i2 < i3, (i1, i2, i3)
EOF
check "console: action history carries the Stop Selected button between Reissue and Get Info" $?
check "console: action history renders the status as a row-height icon (clock/play/pause/failed/timeout)" \
    $(grep -qF "'clock.png'" "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF "'play.png'" "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF "'pause.png'" "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF "'failed.png'" "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF "'timeout.png'" "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF 'ahSizeStatusIcons' "$RUN/actionhistory.html" 2>/dev/null; echo $?)

# The Action Information details page (the "Get Info" target): without an
# action id it renders the back link, and with a well-formed one it renders
# the section shell (the data is polled client-side, so an unknown id still
# renders). The row checkbox handler must re-render the table (apply) on
# every change: the selection highlight is painted by the render, so
# without the immediate apply it only appears on the next poll (a second
# away while the action runs).
code=$(curl -k -s -o "$RUN/actioninfo-empty.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=actioninfo")
check "console: action info without an action renders the back link (200)" \
    $([ "$code" = "200" ] \
        && grep -qF 'No action was specified' "$RUN/actioninfo-empty.html" 2>/dev/null; echo $?) "got: $code"
AIACTION=$(python3 -c 'import uuid;print(uuid.uuid4())')
AIACTION2=$(python3 -c 'import uuid;print(uuid.uuid4())')
code=$(curl -k -s -o "$RUN/actioninfo.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=actioninfo&action=$AIACTION")
check "console: action info page renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: action info header is Action Information" \
    $(grep -qF '<h1>Action Information</h1>' "$RUN/actioninfo.html" 2>/dev/null; echo $?)
python3 - "$RUN/actioninfo.html" <<'EOF'
import re, sys
html = open(sys.argv[1]).read()
# The details list, in order: Action Name above Action ID, Description just
# below Action Name, Package (renamed from Package Name) just below Status,
# and End Time below Start Time.
labels = re.findall(r'width: 130px; text-align: right; font-weight: bold; font-size: 14px;">([^<]+)</span>', html)
assert labels == ['Action Name:', 'Action ID:', 'Status:', 'Package:', 'Issuer:',
                  'Interval:', 'Distribute Over:', 'Start Time:', 'End Time:', 'Description:'], labels
EOF
check "console: action info details list is Name, ID, Status, Package, Issuer, Interval, Distribute Over, Start, End, Description" $?
check "console: action info package row carries the openlink to the package Get Info page" \
    $(grep -qF 'id="aipkglink-0"' "$RUN/actioninfo.html" 2>/dev/null \
        && grep -qF 'icons/openlink.png' "$RUN/actioninfo.html" 2>/dev/null \
        && grep -qF 'view=packages&action=info&id=' "$RUN/actioninfo.html" 2>/dev/null; echo $?)
python3 - "$RUN/actioninfo.html" <<'EOF'
import sys
html = open(sys.argv[1]).read()
# The Pause/Stop stub row sits above the content box, Pause first.
i1 = html.find('>Pause Action</button>')
i2 = html.find('>Stop Action</button>')
i3 = html.find('class="module-content"')
assert 0 <= i1 < i2 < i3, (i1, i2, i3)
assert 'disabled="disabled"' in html[i1 - 200:i1], "pause button is not a disabled stub"
assert 'disabled="disabled"' in html[i2 - 200:i2], "stop button is not a disabled stub"
EOF
check "console: action info carries the disabled Pause/Stop stub row above the content box" $?
check "console: action info table columns are equal width and left-justified" \
    $(grep -qF "{ key: 'hostname', label: 'Computer Name' }" "$RUN/actioninfo.html" 2>/dev/null \
        && grep -qF "{ key: 'status', label: 'Action Status'," "$RUN/actioninfo.html" 2>/dev/null \
        && ! grep -qF "align: 'center'" "$RUN/actioninfo.html" 2>/dev/null; echo $?)
check "console: action info stops the auto-refresh for a finished action" \
    $(grep -qF "action.actionstatus === 'Closed' && poller" "$RUN/actioninfo.html" 2>/dev/null \
        && grep -qF 'poller.stop()' "$RUN/actioninfo.html" 2>/dev/null; echo $?)
python3 - "$RUN/actioninfo.html" <<'EOF'
import sys
html = open(sys.argv[1]).read()
i = html.find("tableBody.addEventListener('change'")
assert i != -1, "row change handler not found"
handler = html[i:html.find('});', i)]
assert 'state.selected[e.target.dataset.id] = e.target.checked' in handler, handler
assert 'apply()' in handler, "row change handler does not re-render (highlight waits for the next poll)"
EOF
check "console: action info re-renders the table on a row selection change" $?
# Multiple selected actions stack one section per action (one content box,
# button row, and endpoint table each), in the requested order. The ids
# travel as one comma-separated action= parameter (PHP collapses repeated
# keys, so a list cannot ride on repeated parameters).
code=$(curl -k -s -o "$RUN/actioninfo-multi.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=actioninfo&action=$AIACTION,$AIACTION2")
check "console: action info page with two actions renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$RUN/actioninfo-multi.html" "$AIACTION" "$AIACTION2" <<'EOF'
import sys
html = open(sys.argv[1]).read()
a1, a2 = sys.argv[2], sys.argv[3]
assert html.count('class="module-content"') == 2, "expected two content boxes"
for i in (0, 1):
    for prefix in ('aitable-', 'aipause-', 'aistop-', 'getlogs-', 'aifilter-', 'aipkglink-'):
        assert ('id="%s%d"' % (prefix, i)) in html, (prefix, i)
m = html.find('var AI_ACTIONS = [')
assert m != -1, "AI_ACTIONS not found"
arr = html[m:html.find('];', m)]
assert a1 in arr and a2 in arr and arr.index(a1) < arr.index(a2), arr
EOF
check "console: action info stacks one section per selected action" $?
check "console: action history Get Info supports multiple selected actions" \
    $(grep -qF 'aids.push(a.action)' "$RUN/actionhistory.html" 2>/dev/null \
        && grep -qF "encodeURIComponent(aids.join(','))" "$RUN/actionhistory.html" 2>/dev/null; echo $?)

# The Deploy Action page (the Endpoint Status page's deploy overlay, now a
# full page): the selected endpoints ride one comma-separated targets=
# parameter, and the form collects the action's name (required), its
# description, the package (a text field with a package-name autocomplete
# in the query builder's sensor popup style), and the schedule row. Deploy
# queues one deploy command per target UID (the shared batch id groups the
# fan-out as one action) and redirects to the action's Action Info page;
# the minimum action target confirmation (TARGETCONF / TCONFTHRESHOLD)
# gates a confirmation popup naming the endpoint count.
code=$(curl -k -s -o "$RUN/deploy.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=deploy&targets=$UID_C")
check "console: deploy action page renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: deploy action header is Deploy Action" \
    $(grep -qF '<h1>Deploy Action</h1>' "$RUN/deploy.html" 2>/dev/null; echo $?)
python3 - "$RUN/deploy.html" "$UID_C" <<'EOF'
import sys
html = open(sys.argv[1]).read()
uid = sys.argv[2]
# The Cancel/Deploy row sits above the content box, Cancel first, Deploy
# disabled until the required fields are complete.
i1 = html.find('>Cancel</button>')
i2 = html.find('>Deploy</button>')
i3 = html.find('class="module-content"')
assert 0 <= i1 < i2 < i3, (i1, i2, i3)
assert 'disabled="disabled"' in html[i2 - 200:i2], "deploy button is not disabled initially"
# The form fields, in order: the required Action Name (red asterisk) and
# its 40% input, the Description textarea, a divider, the Deployment
# Package 40% input, a divider, and the schedule row.
j1 = html.find('Action Name: <span style="color: red;">*</span>')
j2 = html.find('id="actionname"')
j3 = html.find('Description:')
j4 = html.find('id="actiondesc"')
j5 = html.find('Deployment Package:')
j6 = html.find('id="actionpkg"')
j7 = html.find('Schedule Type:')
assert -1 not in (j1, j2, j3, j4, j5, j6, j7), (j1, j2, j3, j4, j5, j6, j7)
assert j1 < j2 < j3 < j4 < j5 < j6 < j7, (j1, j2, j3, j4, j5, j6, j7)
assert html.count('<hr') == 2, "expected the two form dividers"
assert 'style="width: 40%;"' in html[j2 - 200:j2 + 200], "action name input is not 40% wide"
assert 'style="width: 40%;"' in html[j6 - 200:j6 + 200], "package input is not 40% wide"
# The schedule row: the type dropdown (One Time first), the checkbox-gated
# Start Time (disabled, pre-filled ASAP), and the checkbox-gated Distribute
# Over (disabled number + disabled Minutes/Hours/Days dropdown).
s1 = html.find('id="schedtype"')
s2 = html.find('id="starttimechk"')
s3 = html.find('id="starttime"')
s4 = html.find('id="distributechk"')
s5 = html.find('id="distnum"')
s6 = html.find('id="distunit"')
assert -1 not in (s1, s2, s3, s4, s5, s6), (s1, s2, s3, s4, s5, s6)
assert s1 < s2 < s3 < s4 < s5 < s6, (s1, s2, s3, s4, s5, s6)
seg = html[s1:s1 + 500]
assert 'One Time Deployment' in seg and 'Recurring Deployment' in seg, seg
assert 'value="ASAP"' in html[s3 - 100:s3 + 200] and 'disabled="disabled"' in html[s3 - 100:s3 + 200]
assert 'disabled="disabled"' in html[s5 - 100:s5 + 200]
assert 'disabled="disabled"' in html[s6 - 100:s6 + 100]
assert 'Minutes' in html[s6:s6 + 300] and 'Hours' in html[s6:s6 + 300] and 'Days' in html[s6:s6 + 300]
# The targets and the confirmation gate ride the page's JS state (the
# fresh install seeds TARGETCONF = Enabled, TCONFTHRESHOLD = 250).
m = html.find('var DP_TARGETS = [')
assert m != -1, "DP_TARGETS not found"
arr = html[m:html.find('];', m)]
assert uid in arr, arr
assert 'var DP_CONFIRM = true;' in html, "TARGETCONF defaults to Enabled"
assert 'var DP_THRESHOLD = 250;' in html, "TCONFTHRESHOLD defaults to 250"
EOF
check "console: deploy action form carries the fields, the schedule row, and the targets" $?
check "console: deploy action carries the package autocomplete wiring" \
    $(grep -qF "/api/packages.php" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "dpShow()" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "dpFilterPkgs" "$RUN/deploy.html" 2>/dev/null; echo $?)
check "console: deploy action cancel warns through the overlay with Go Back and Confirm" \
    $(grep -qF "title: 'Cancel Action Deployment?'" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "message: 'Are you sure you want to cancel this action?'" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "label: 'Go Back'" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "label: 'Confirm'" "$RUN/deploy.html" 2>/dev/null; echo $?)
check "console: deploy action gates the confirmation on the minimum action target confirmation" \
    $(grep -qF "DP_CONFIRM && DP_TARGETS.length >= DP_THRESHOLD" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "will target ' + DP_TARGETS.length + ' endpoints" "$RUN/deploy.html" 2>/dev/null; echo $?)
check "console: deploy action queues one command per target with the shared batch and the name" \
    $(grep -qF "action: 'deploy'" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "batch: batch" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "name: name" "$RUN/deploy.html" 2>/dev/null \
        && grep -qF "view=actioninfo&action=" "$RUN/deploy.html" 2>/dev/null; echo $?)
code=$(curl -k -s -o "$RUN/deploy-empty.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=deploy")
check "console: deploy action without targets renders the back link (200)" \
    $([ "$code" = "200" ] \
        && grep -qF 'No endpoints were selected' "$RUN/deploy-empty.html" 2>/dev/null \
        && grep -qF 'view=endpointstatus' "$RUN/deploy-empty.html" 2>/dev/null; echo $?) "got: $code"
# The Endpoint Status page's Deploy Action button navigates to the page
# with the selected UIDs (the old package-select overlay is gone).
check "console: endpoint status deploy button opens the deploy action page" \
    $(grep -qF "view=deploy&targets=" "$RUN/cstatus.html" 2>/dev/null; echo $?)
check "console: endpoint status carries no deploy overlay wiring" \
    $(! grep -qF 'cstatusDeploy' "$RUN/cstatus.html" 2>/dev/null \
        && ! grep -qF 'deploypkg' "$RUN/cstatus.html" 2>/dev/null; echo $?)
# A deploy enqueued the way the page's JS does (name and description in
# the body) serves them through the action history API: the table's Name
# column and the Action Info page's details.
DPBATCH=$(python3 -c 'import uuid;print(uuid.uuid4())')
DPKG_ID=$(dbq "select ID from CONTENT.PACKAGES where NAME='Deploy Test Package';")
code=$(curl -k -s -o "$RUN/deploy-post.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "Content-Type: application/json" -H "X-CSRF-Token: $CSRF" \
    --data "{\"target\": \"$UID_C\", \"action\": \"deploy\", \"pkgid\": $DPKG_ID, \"batch\": \"$DPBATCH\", \"name\": \"E2E Deploy\", \"description\": \"Deployed by the deploy test\"}" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "console: a named deploy is accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code $(cat "$RUN/deploy-post.json")"
code=$(curl -k -s -o "$RUN/deploy-ah.json" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/actionhistory.php?action=$DPBATCH")
check "console: action history API renders after the named deploy (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
python3 - "$RUN/deploy-ah.json" "$DPBATCH" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
a = next((x for x in data["actions"] if x["action"] == sys.argv[2]), None)
assert a is not None, "named deploy missing from action history"
assert a["name"] == "E2E Deploy", a
assert a["description"] == "Deployed by the deploy test", a
assert a["package"] == "Deploy Test Package", a
EOF
check "console: the action history serves the named deploy's name, description, and package" $? "$(cat "$RUN/deploy-ah.json")"

# The User Accounts list carries the same displayed-of-total + selection
# counters as the other console tables.
code=$(curl -k -s -o "$RUN/users.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=users")
check "console: user accounts list renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: user accounts top row is displayed of total items with an empty selection span" \
    $(grep -q 'id="viscount"' "$RUN/users.html" 2>/dev/null \
        && grep -q 'id="totcount"' "$RUN/users.html" 2>/dev/null \
        && grep -qF 'items <span id="selcount"></span>' "$RUN/users.html" 2>/dev/null; echo $?)
check "console: user accounts displayed count tracks the text filter" \
    $(grep -qF "attachTextFilter('usersfilter', function (visible)" "$RUN/users.html" 2>/dev/null \
        && grep -qF "document.getElementById('viscount').textContent = visible" "$RUN/users.html" 2>/dev/null; echo $?)
check "console: user accounts selection span renders (N Selected) when rows are checked" \
    $(grep -qF "textContent = checkTrigger > 0 ? '(' + checkTrigger + ' Selected)' : ''" "$RUN/users.html" 2>/dev/null; echo $?)

# A duplicate name is rejected (case-insensitive collation) and adds no row.
code=$(curl -k -s -D "$RUN/sensor-dup.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=deploy test sensor" \
    --data-urlencode "pkgdesc=Duplicate attempt" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo dup" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: duplicate-name POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: duplicate name redirected with err=dupname" \
    $(grep -qi "Location:.*err=dupname" "$RUN/sensor-dup.hdr" 2>/dev/null; echo $?)
check "duplicate POST did not add a second row" \
    $([ "$(dbq "select count(*) from CONTENT.SENSORS where NAME='Deploy Test Sensor';")" = "1" ]; echo $?)

# The save failure is shown in the overlay popup on the create form.
code=$(curl -k -s -o "$RUN/sensor-dup-form.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=new&err=dupname")
check "console: create form renders with err=dupname (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: save failure shown via the overlay popup" \
    $(grep -q "LuminumOverlay.show" "$RUN/sensor-dup-form.html" 2>/dev/null \
        && grep -q "A sensor with that name already exists." "$RUN/sensor-dup-form.html" 2>/dev/null; echo $?)

# A POST with no platform enabled fails validation (err=os) and inserts nothing.
code=$(curl -k -s -D "$RUN/sensor-bad.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Bad Sensor" \
    --data-urlencode "pkgdesc=No script provided" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: scriptless POST redirected with err=os" \
    $(grep -qi "Location:.*err=os" "$RUN/sensor-bad.hdr" 2>/dev/null; echo $?)
check "scriptless POST inserted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.SENSORS where NAME='Bad Sensor';")" = "0" ]; echo $?)

# An anonymous POST is bounced and inserts nothing.
code=$(curl -k -s -o /dev/null -w '%{http_code}' \
    --data-urlencode "pkgname=Anon Sensor" \
    --data-urlencode "pkgdesc=No session" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo anon" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: anonymous sensor POST rejected (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "anonymous POST inserted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.SENSORS where NAME='Anon Sensor';")" = "0" ]; echo $?)

# --- sensor edit form (Edit Selected -> action=edit) -------------------------
# The list's Edit Selected button opens the create form pre-filled with the
# selected sensor's stored values; saving posts the same fields plus a hidden
# sensorid, which switches the handler to an UPDATE (MODIFIED/EDITOR stamped).
check "console: create form carries a null editor payload" \
    $(grep -qF 'var editData = null;' "$RUN/sensor-new.html" 2>/dev/null; echo $?)
SENSOR_E=$(dbq "select ID from CONTENT.SENSORS where NAME='Deploy Test Sensor';")
code=$(curl -k -s -o "$RUN/sensor-edit.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=edit&id=$SENSOR_E")
check "console: sensor edit form renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: edit form is titled Edit Sensor" \
    $(grep -q "<h1>Edit Sensor</h1>" "$RUN/sensor-edit.html" 2>/dev/null; echo $?)
check "console: edit form pre-fills the stored name and description" \
    $(grep -qF 'value="Deploy Test Sensor"' "$RUN/sensor-edit.html" 2>/dev/null \
        && grep -qF 'value="End-to-end sensor created by the deploy test"' "$RUN/sensor-edit.html" 2>/dev/null; echo $?)
check "console: edit form carries the hidden sensor id and the stored script" \
    $(grep -qF "name=\"sensorid\" value=\"$SENSOR_E\"" "$RUN/sensor-edit.html" 2>/dev/null \
        && grep -q "echo probe-output-42" "$RUN/sensor-edit.html" 2>/dev/null; echo $?)
check "console: list wires Edit Selected to the edit form" \
    $(grep -q 'action=edit&id=' "$RUN/sensors.html" 2>/dev/null; echo $?)
# Edit Selected enables on any single selection (the create form stamps the
# logged-in user as AUTHOR, so the old lumadmin-author guard disabled the
# button for every sensor a lumadmin session created); only the still-stub
# Delete button keeps an author guard.
check "console: Edit Selected is no longer gated on the lumadmin author" \
    $([ "$(grep -c 'innerText != "lumadmin"' "$RUN/sensors.html" 2>/dev/null)" = "1" ]; echo $?)

# An unknown id renders an in-view error (the console header is already
# printed by index.php, so the view cannot redirect).
code=$(curl -k -s -o "$RUN/sensor-edit-bad.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=edit&id=999999")
check "console: edit form with unknown id renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: unknown id shows Sensor Not Found and no form" \
    $(grep -q "<h1 style=\"color: red\">Sensor Not Found</h1>" "$RUN/sensor-edit-bad.html" 2>/dev/null \
        && ! grep -q 'id="nsform"' "$RUN/sensor-edit-bad.html" 2>/dev/null; echo $?)

# A dedicated sensor for the save-path checks (the query section below relies
# on Deploy Test Sensor's script, so that one is only used for render checks).
code=$(curl -k -s -D "$RUN/sensor-editc-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Edit Sensor" \
    --data-urlencode "pkgdesc=Sensor created for the edit-form checks" \
    --data-urlencode "timeout=2" \
    --data-urlencode "tint=min" \
    --data-urlencode "rtype=number" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo edit-probe-42" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: edit-test sensor POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
SENSOR_X=$(dbq "select ID from CONTENT.SENSORS where NAME='Deploy Edit Sensor';")
check "edit-test sensor stored" $([ -n "$SENSOR_X" ]; echo $?)

# The edit form pre-fills the minute timeout, the number result type, and the
# stored script in the editor payload.
code=$(curl -k -s -o "$RUN/sensor-edit-x.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=edit&id=$SENSOR_X")
check "console: edit form for the edit-test sensor renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: edit form pre-fills the minute timeout and number rtype" \
    $(grep -qF 'id="timeout" name="timeout" tabindex="3" type="text" style="width: 30px;" value="2"' "$RUN/sensor-edit-x.html" 2>/dev/null \
        && grep -q '<option value="min" selected="selected">' "$RUN/sensor-edit-x.html" 2>/dev/null \
        && grep -q '<option value="number" selected="selected">' "$RUN/sensor-edit-x.html" 2>/dev/null; echo $?)
check "console: edit form editor payload carries the stored script" \
    $(grep -q "echo edit-probe-42" "$RUN/sensor-edit-x.html" 2>/dev/null; echo $?)

# A valid edit updates the row, stamps MODIFIED/EDITOR, and snapshots the
# pre-edit state into SENSORHISTORY (revision 1).
code=$(curl -k -s -D "$RUN/sensor-edit-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "sensorid=$SENSOR_X" \
    --data-urlencode "pkgname=Deploy Edit Sensor" \
    --data-urlencode "pkgdesc=Edited by the deploy test" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo edit-probe-43" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: valid sensor edit POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: edit POST redirected to the plain list" \
    $(grep -qi "Location:.*view=sensors" "$RUN/sensor-edit-post.hdr" 2>/dev/null \
        && ! grep -qi "action=edit" "$RUN/sensor-edit-post.hdr" 2>/dev/null; echo $?)
erow=$(dbq "select concat(DESCRIPTION,'|',TIMEOUT,'|',RTYPE,'|',ifnull(MODIFIED,'NULL'),'|',ifnull(EDITOR,'NULL')) from CONTENT.SENSORS where ID='$SENSOR_X';")
check "sensor row updated with the posted fields" \
    $([ "$(dbq "select if(DESCRIPTION='Edited by the deploy test' and TIMEOUT='45S' and RTYPE='text' and MODIFIED is not null and EDITOR='$AUTHOR_ID','yes','no') from CONTENT.SENSORS where ID='$SENSOR_X';")" = "yes" ]; echo $?) \
    "got: $erow"
check "edit did not add a second row" \
    $([ "$(dbq "select count(*) from CONTENT.SENSORS where NAME='Deploy Edit Sensor';")" = "1" ]; echo $?)

# The pre-edit state is snapshotted as revision 1 (the sensor's original
# values), stamped with the editor and a timestamp.
hrow=$(dbq "select concat(REV,'|',DESCRIPTION,'|',TIMEOUT,'|',LSCRIPT,'|',ifnull(TIMESTAMP,'NULL'),'|',EDITOR) from CONTENT.SENSORHISTORY where ID='$SENSOR_X' order by REV;")
check "edit snapshotted the pre-edit state as revision 1" \
    $([ "$(dbq "select if(DESCRIPTION='Sensor created for the edit-form checks' and TIMEOUT='2M' and LSCRIPT='echo edit-probe-42' and TIMESTAMP is not null and EDITOR='$AUTHOR_ID','yes','no') from CONTENT.SENSORHISTORY where ID='$SENSOR_X' and REV=1;")" = "yes" ]; echo $?) \
    "got: $hrow"
check "SENSORHISTORY carries the SENSOR_REV unique key" \
    $([ "$(dbq "select count(*) from information_schema.STATISTICS where TABLE_SCHEMA='CONTENT' and TABLE_NAME='SENSORHISTORY' and INDEX_NAME='SENSOR_REV' and NON_UNIQUE=0;")" = "2" ]; echo $?)

# A second edit snapshots the intermediate state as revision 2.
code=$(curl -k -s -D "$RUN/sensor-edit2-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "sensorid=$SENSOR_X" \
    --data-urlencode "pkgname=Deploy Edit Sensor" \
    --data-urlencode "pkgdesc=Edited twice by the deploy test" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo edit-probe-43" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: second edit POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
hrow2=$(dbq "select concat(REV,'|',DESCRIPTION,'|',LSCRIPT) from CONTENT.SENSORHISTORY where ID='$SENSOR_X' and REV=2;")
check "second edit snapshotted the intermediate state as revision 2" \
    $([ "$(dbq "select if(DESCRIPTION='Edited by the deploy test' and LSCRIPT='echo edit-probe-43','yes','no') from CONTENT.SENSORHISTORY where ID='$SENSOR_X' and REV=2;")" = "yes" ]; echo $?) \
    "got: $hrow2"

# The edit form now offers the prior revisions: the multi-line Revisions
# select lists each snapshot's datetime (newest first) and the embedded
# payload carries the old scripts so a selection loads them into the
# editors without a round trip.
code=$(curl -k -s -o "$RUN/sensor-edit-rev.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=edit&id=$SENSOR_X")
check "console: edit form with history renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: Revisions label is bold with a line break" \
    $(grep -qF '<span style="color: #444; font-weight: bold;">Revisions:</span><br>' "$RUN/sensor-edit-rev.html" 2>/dev/null; echo $?)
check "console: Revisions select lists both prior revisions' datetimes" \
    $(grep -q 'id="revisions"' "$RUN/sensor-edit-rev.html" 2>/dev/null \
        && grep -q 'size="5"' "$RUN/sensor-edit-rev.html" 2>/dev/null \
        && grep -qE 'value="2">[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}<' "$RUN/sensor-edit-rev.html" 2>/dev/null \
        && grep -qE 'value="1">[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}<' "$RUN/sensor-edit-rev.html" 2>/dev/null; echo $?)
check "console: Revisions select leads with the Current option" \
    $(grep -A1 'value="Current"' "$RUN/sensor-edit-rev.html" 2>/dev/null | grep -q 'value="2">'; echo $?)
modts=$(dbq "select MODIFIED from CONTENT.SENSORS where ID='$SENSOR_X';")
check "console: Current option is selected by default and shows the current datetime" \
    $(grep -qF "value=\"Current\" selected=\"selected\">Current ($modts)</option>" "$RUN/sensor-edit-rev.html" 2>/dev/null; echo $?) "modts=[$modts]"
check "console: revision payload carries the pre-edit script" \
    $(grep -q 'revisionData' "$RUN/sensor-edit-rev.html" 2>/dev/null \
        && grep -q 'echo edit-probe-42' "$RUN/sensor-edit-rev.html" 2>/dev/null; echo $?)
check "console: create form has no Revisions select" \
    $(! grep -q 'id="revisions"' "$RUN/sensor-new.html" 2>/dev/null; echo $?)

# The list's "Modified By" column must show the editor's username, not the
# raw user ID (the row's EDITOR column is an AUTH.USERS foreign key).
code=$(curl -k -s -o "$RUN/sensor-list-editor.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors")
check "console: sensor list renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: Modified By column shows the editor's username" \
    $(grep -qF "\"${SENSOR_X}H\" style=\"background-color: #494a69; font-weight: normal;\">lumadmin</td>" "$RUN/sensor-list-editor.html" 2>/dev/null; echo $?)
check "console: Modified By column does not show the raw editor ID" \
    $(! grep -qF "\"${SENSOR_X}H\" style=\"background-color: #494a69; font-weight: normal;\">$AUTHOR_ID</td>" "$RUN/sensor-list-editor.html" 2>/dev/null; echo $?)

# Renaming to another sensor's name is rejected; the failure redirect keeps
# the edit form's id so the overlay popup shows on it.
code=$(curl -k -s -D "$RUN/sensor-edit-dup.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "sensorid=$SENSOR_X" \
    --data-urlencode "pkgname=Deploy Test Sensor" \
    --data-urlencode "pkgdesc=Steal the other name" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo edit-probe-42" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: rename to an existing name redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: rename redirected with err=dupname on the edit form" \
    $(grep -qi "Location:.*action=edit&id=$SENSOR_X&err=dupname" "$RUN/sensor-edit-dup.hdr" 2>/dev/null; echo $?)
check "rename did not change the sensor name" \
    $([ "$(dbq "select NAME from CONTENT.SENSORS where ID='$SENSOR_X';")" = "Deploy Edit Sensor" ]; echo $?)

# An edit that disables every platform fails validation (err=os) and changes
# nothing.
code=$(curl -k -s -D "$RUN/sensor-edit-os.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "sensorid=$SENSOR_X" \
    --data-urlencode "pkgname=Deploy Edit Sensor" \
    --data-urlencode "pkgdesc=No platforms left" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: platform-less edit redirected with err=os" \
    $(grep -qi "Location:.*action=edit&id=$SENSOR_X&err=os" "$RUN/sensor-edit-os.hdr" 2>/dev/null; echo $?)
check "platform-less edit changed nothing" \
    $([ "$(dbq "select if(DESCRIPTION='Edited twice by the deploy test' and LSCRIPT='echo edit-probe-43','yes','no') from CONTENT.SENSORS where ID='$SENSOR_X';")" = "yes" ]; echo $?)

# Enforce the retention count: set SENREVS to 2, do a third edit, and verify
# only the two newest revisions survive (the oldest is pruned).
dbq "update SYSTEM.CONFIG set CVAL='2' where CKEY='SENREVS';"
code=$(curl -k -s -D "$RUN/sensor-edit3-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "sensorid=$SENSOR_X" \
    --data-urlencode "pkgname=Deploy Edit Sensor" \
    --data-urlencode "pkgdesc=Edited three times by the deploy test" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo edit-probe-44" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: third edit (retention) POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "retention: only the two newest revisions survive (SENREVS=2)" \
    $([ "$(dbq "select group_concat(REV order by REV) from CONTENT.SENSORHISTORY where ID='$SENSOR_X';")" = "2,3" ]; echo $?)
# History disabled (SENREVS=0): the edit still applies, no revision is
# snapshotted, and the edit form renders no Revisions select.
dbq "update SYSTEM.CONFIG set CVAL='0' where CKEY='SENREVS';"
code=$(curl -k -s -D "$RUN/sensor-edit4-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "sensorid=$SENSOR_X" \
    --data-urlencode "pkgname=Deploy Edit Sensor" \
    --data-urlencode "pkgdesc=Edited with history disabled" \
    --data-urlencode "timeout=45" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo edit-probe-45" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: fourth edit (history disabled) POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "history disabled: the edit applies but no revision is snapshotted (SENREVS=0)" \
    $([ "$(dbq "select if(DESCRIPTION='Edited with history disabled' and LSCRIPT='echo edit-probe-45','yes','no') from CONTENT.SENSORS where ID='$SENSOR_X';")" = "yes" ] \
        && [ "$(dbq "select count(*) from CONTENT.SENSORHISTORY where ID='$SENSOR_X';")" = "2" ]; echo $?)
code=$(curl -k -s -o "$RUN/sensor-edit-nohist.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sensors&action=edit&id=$SENSOR_X")
check "history disabled: the edit form renders no Revisions select (SENREVS=0)" \
    $([ "$code" = "200" ] && ! grep -q 'id="revisions"' "$RUN/sensor-edit-nohist.html" 2>/dev/null; echo $?) "got: $code"
dbq "update SYSTEM.CONFIG set CVAL='5' where CKEY='SENREVS';"

# An edit POST for a nonexistent sensor bounces to the list and inserts nothing.
code=$(curl -k -s -D "$RUN/sensor-edit-ghost.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "sensorid=999999" \
    --data-urlencode "pkgname=Ghost Edit Sensor" \
    --data-urlencode "pkgdesc=Editing a sensor that does not exist" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "leselect=on" \
    --data-urlencode "lstype=shell" \
    --data-urlencode "lscript=echo ghost" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: edit POST for a missing sensor redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: missing-sensor redirect goes to the plain list" \
    $(grep -qi "Location:.*view=sensors" "$RUN/sensor-edit-ghost.hdr" 2>/dev/null \
        && ! grep -qi "action=edit" "$RUN/sensor-edit-ghost.hdr" 2>/dev/null; echo $?)
check "missing-sensor edit inserted nothing" \
    $([ "$(dbq "select count(*) from CONTENT.SENSORS where NAME='Ghost Edit Sensor';")" = "0" ]; echo $?)

# --- query builder + results (protocol 7.3 condition filtering) --------------
# The query UI posts to /api/commands.php: a broadcast (target "all") query
# whose condition tree the live client evaluates itself - it answers only
# when the conditions match, and QUERYRESULTS is filled by the worker.
code=$(curl -k -s -o "$RUN/query.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/modules.php?view=query")
check "console: query page renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: query page offers the sensor fields and catalog" \
    $(grep -q 'placeholder="Sensor"' "$RUN/query.html" 2>/dev/null \
        && grep -q "Deploy Test Sensor" "$RUN/query.html" 2>/dev/null; echo $?)
# The left form button follows the active tab: Reset Form on the Query
# Builder tab, Copy to Builder on the Saved Queries tab.
check "console: the builder tab's form button is Reset Form" \
    $(grep -q '>Reset Form<' "$RUN/query.html" 2>/dev/null; echo $?)
# The header menu's "Saved Queries" link opens the query page on its Saved
# Queries tab (?tab=saved) - the old standalone Saved Queries page is gone.
code=$(curl -k -s -o "$RUN/query-saved.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/modules.php?view=query&tab=saved")
check "console: query page with tab=saved renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: tab=saved opens the page on the Saved Queries tab" \
    $(grep -q 'tablink tabbarsel" style="border-right: 1px solid #07f;" onclick="switchTab(event, .Saved.)"' "$RUN/query-saved.html" 2>/dev/null; echo $?)
check "console: the Saved tab's form button is Copy to Builder" \
    $(grep -q '>Copy to Builder<' "$RUN/query-saved.html" 2>/dev/null; echo $?)
# Copy to Builder starts disabled on the Saved tab (no saved query is
# selected yet); the module enables it when a row's radio is checked.
check "console: the Saved tab's form button starts disabled" \
    $(grep -q 'disabled="disabled">Copy to Builder<' "$RUN/query-saved.html" 2>/dev/null; echo $?)
# Delete Selected sits to the left of the form button: a Saved-tab-only
# button (hidden on the Query Builder tab) that starts disabled and the
# module enables it when a row's radio is checked.
check "console: the Saved tab carries the Delete Selected button, starting disabled" \
    $(grep -q 'disabled="disabled">Delete Selected</button> <button id="resetform"' "$RUN/query-saved.html" 2>/dev/null; echo $?)
check "console: the builder tab hides the Delete Selected button" \
    $(grep -q 'style="display: none;margin-right: 0;" disabled="disabled">Delete Selected<' "$RUN/query.html" 2>/dev/null; echo $?)
# The Saved Queries tab carries the console's standard table (the old
# "No saved queries yet." placeholder is gone): the displayed-of-total
# count, the right-hand filter box, and the checkbox / Name /
# Structure / Author / Create Date columns - saved queries have no storage
# yet, so the table renders its empty state. The Structure column renders
# the query's full text-based interpretation.
check "console: the Saved Queries tab carries the standard table" \
    $(grep -q 'id="savedqueriesfilter"' "$RUN/query-saved.html" 2>/dev/null \
        && grep -q '>Name<' "$RUN/query-saved.html" 2>/dev/null \
        && grep -q '>Structure<' "$RUN/query-saved.html" 2>/dev/null \
        && grep -q '>Author<' "$RUN/query-saved.html" 2>/dev/null \
        && grep -q '>Create Date<' "$RUN/query-saved.html" 2>/dev/null; echo $?)
# The selection column's header checkbox is a permanently disabled dummy:
# the rows are radio buttons (one selection), so there is no select-all.
check "console: the Saved tab's header selection is a disabled dummy checkbox" \
    $(grep -q '<td><input type="checkbox" disabled="disabled"></td><td>Name</td>' "$RUN/query-saved.html" 2>/dev/null; echo $?)
# The table sits inside the blue content box with the standard module
# padding, and the checkbox column is pinned to a fixed 32px in the
# colgroup (table-layout: fixed) so it does not stretch with the table;
# the Name and Structure columns are the flexible (width-less) columns.
check "console: the Saved Queries table carries the standard module inset" \
    $(grep -q '<div style="padding: 5px 20px 20px 20px;">' "$RUN/query-saved.html" 2>/dev/null; echo $?)
check "console: the Saved Queries table pins its checkbox column in a colgroup" \
    $(grep -q 'table-layout: fixed;' "$RUN/query-saved.html" 2>/dev/null \
        && grep -q '<colgroup><col style="width: 32px;"><col><col>' "$RUN/query-saved.html" 2>/dev/null; echo $?)
check "console: the Saved Queries table's Name column is a flexible column" \
    $(grep -q '<td>Name</td>' "$RUN/query-saved.html" 2>/dev/null; echo $?)
check "console: the Saved Queries table's Structure column is a flexible column" \
    $(grep -q '<td>Structure</td>' "$RUN/query-saved.html" 2>/dev/null; echo $?)
check "console: the Saved Queries tab shows the displayed-of-total count" \
    $(grep -q '<span id="sqviscount">0</span> of <span id="sqtotcount">0</span> items <span id="sqselcount"></span>' "$RUN/query-saved.html" 2>/dev/null; echo $?)
check "console: the Saved Queries placeholder text is gone" \
    $(! grep -q 'No saved queries yet.' "$RUN/query-saved.html" 2>/dev/null; echo $?)
code=$(curl -k -s -o "$RUN/savedqueries.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=savedqueries")
# (the header menu still carries the "Saved Queries" nav link, so match the
# old page's <h1> specifically)
check "console: the standalone savedqueries view no longer renders" \
    $([ "$code" = "200" ] && ! grep -q '<h1>Saved Queries</h1>' "$RUN/savedqueries.html" 2>/dev/null; echo $?)

SENSOR_Q=$(dbq "select ID from CONTENT.SENSORS where NAME='Deploy Test Sensor';")
# A query POST without the X-CSRF-Token header is a forged cross-site
# submission: it is rejected (403) and enqueues nothing.
N_BEFORE=$(dbq "select count(*) from CLIENTS.COMMANDS;")
body=$(python3 -c 'import json,sys;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":int(sys.argv[1])}]}))' "$SENSOR_Q")
code=$(curl -k -s -o "$RUN/query-notoken.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: query POST without the CSRF header rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code"
check "api: the 403 names the missing token" \
    $(grep -q "CSRF" "$RUN/query-notoken.json" 2>/dev/null; echo $?)
check "the tokenless query enqueued nothing" \
    $([ "$(dbq "select count(*) from CLIENTS.COMMANDS;")" = "$N_BEFORE" ]; echo $?)

body=$(python3 -c 'import json,sys;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":int(sys.argv[1])}],"conditions":{"sid":int(sys.argv[1]),"op":"==","value":"probe-output-42"}}))' "$SENSOR_Q")
code=$(curl -k -s -o "$RUN/query-post.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: matching broadcast query accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
QID_Q=$(python3 -c "import json;print(json.load(open('$RUN/query-post.json'))['qid'])")
CMD_Q=$(python3 -c "import json;print(json.load(open('$RUN/query-post.json'))['command'])")
CFG_Q=$(python3 -c "import json;print(json.load(open('$RUN/query-post.json'))['config_command'])")
check "query row enqueued for the broadcast target" \
    $([ "$(dbq "select concat(ACTION,'|',TARGET) from CLIENTS.COMMANDS where ID='$CMD_Q';")" = "query|all" ]; echo $?)
check "config row enqueued for the broadcast target" \
    $([ "$(dbq "select TARGET from CLIENTS.COMMANDS where ID='$CFG_Q';")" = "all" ]; echo $?)
check "query DATA carries the condition tree" \
    $([ "$(dbq "select if(DATA like '%conditions%','yes','no') from CLIENTS.COMMANDS where ID='$CMD_Q';")" = "yes" ]; echo $?)
check "config DATA carries the sensor definition" \
    $([ "$(dbq "select if(DATA like '%Deploy Test Sensor%','yes','no') from CLIENTS.COMMANDS where ID='$CFG_Q';")" = "yes" ]; echo $?)

res_ok=1
for i in $(seq 1 60); do
    r=$(dbq "select concat(UID,'|',SENSORID,'|',STATUS) from CLIENTS.QUERYRESULTS where QID='$QID_Q';")
    [ -n "$r" ] && { res_ok=0; break; }
    sleep 0.5
done
check "matching query answered by the live client" "$res_ok" "no QUERYRESULTS row for $QID_Q"
check "result row is from the live client with OK status" \
    $([ "$r" = "$UID_C|$SENSOR_Q|OK" ]; echo $?) "got: $r"
check "result row carries the sensor output" \
    $([ "$(dbq "select if(OUTPUT like '%probe-output-42%','yes','no') from CLIENTS.QUERYRESULTS where QID='$QID_Q';")" = "yes" ]; echo $?)

# A query whose condition the client cannot match must get NO answer: the
# client evaluates the tree, finds it false, and answers NO_MATCH (protocol
# 7.3) - no sensor results, but the worker records the no-match in
# QUERYNOMATCH so the console's query clock knows the endpoint processed the
# query.
body=$(python3 -c 'import json,sys;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":int(sys.argv[1])}],"conditions":{"sid":int(sys.argv[1]),"op":"==","value":"does-not-match"}}))' "$SENSOR_Q")
code=$(curl -k -s -o "$RUN/query-nomatch.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: non-matching broadcast query accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
QID_N=$(python3 -c "import json;print(json.load(open('$RUN/query-nomatch.json'))['qid'])")
CMD_N=$(python3 -c "import json;print(json.load(open('$RUN/query-nomatch.json'))['command'])")
sent_ok=1
for i in $(seq 1 60); do
    st=$(dbq "select STATUS from CLIENTS.COMMANDS where QID='$QID_N';")
    [ "$st" = "SENT" ] && { sent_ok=0; break; }
    sleep 0.5
done
check "non-matching query reached the client (SENT)" "$sent_ok" "final status: $(dbq "select STATUS from CLIENTS.COMMANDS where QID='$QID_N';")"
sleep 5
check "non-matching query got no answer (no sensor results)" \
    $([ "$(dbq "select count(*) from CLIENTS.QUERYRESULTS where QID='$QID_N';")" = "0" ]; echo $?)
# The client answered NO_MATCH instead of staying silent: the worker
# recorded it (one row per QID+UID), and the results API carries the count
# (the clock's stop condition: every online target endpoint answered or
# no-matched).
nm_ok=1
for i in $(seq 1 60); do
    [ "$(dbq "select count(*) from CLIENTS.QUERYNOMATCH where QID='$QID_N';")" = "1" ] && { nm_ok=0; break; }
    sleep 0.5
done
check "non-matching query: the client's NO_MATCH was recorded in QUERYNOMATCH" "$nm_ok" \
    "rows: $(dbq "select count(*) from CLIENTS.QUERYNOMATCH where QID='$QID_N';")"
code=$(curl -k -s -o "$RUN/queryresults-nomatch.json" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/queryresults.php?id=$CMD_N")
check "api: queryresults?id for the non-matching query renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "api: the non-matching query carries no_match:1 and answered:0" \
    $(grep -q '"no_match":1' "$RUN/queryresults-nomatch.json" 2>/dev/null \
        && grep -q '"answered":0' "$RUN/queryresults-nomatch.json" 2>/dev/null; echo $?)

# Invalid sensors are rejected server-side: a query naming a nonexistent
# sensor ID is never processed (no outbox rows) and the error names every
# missing ID, not just the first.
N_BEFORE=$(dbq "select count(*) from CLIENTS.COMMANDS;")
body=$(python3 -c 'import json;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":999999}]}))')
code=$(curl -k -s -o "$RUN/query-badsid.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: query with a nonexistent sensor rejected (404)" $([ "$code" = "404" ]; echo $?) "got: $code"
check "api: the error names the missing sensor" \
    $(grep -q "No such sensor: 999999" "$RUN/query-badsid.json" 2>/dev/null; echo $?)
body=$(python3 -c 'import json;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":999999},{"sid":888888}],"conditions":{"sid":777777,"op":"==","value":"x"}}))')
code=$(curl -k -s -o "$RUN/query-badsids.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: every missing sensor ID is reported at once" \
    $([ "$code" = "404" ] && grep -q "No such sensor: 999999, 888888, 777777" "$RUN/query-badsids.json" 2>/dev/null; echo $?) "got: $code"
check "rejected queries enqueued nothing" \
    $([ "$(dbq "select count(*) from CLIENTS.COMMANDS;")" = "$N_BEFORE" ]; echo $?)
# A valid retrieve sensor with a nonexistent condition sensor is rejected too.
body=$(python3 -c 'import json,sys;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":int(sys.argv[1])}],"conditions":{"sid":777777,"op":"==","value":"x"}}))' "$SENSOR_Q")
code=$(curl -k -s -o "$RUN/query-badcond.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: a query with a nonexistent condition sensor rejected (404)" \
    $([ "$code" = "404" ] && grep -q "No such sensor: 777777" "$RUN/query-badcond.json" 2>/dev/null; echo $?) "got: $code"
check "rejected condition query enqueued nothing" \
    $([ "$(dbq "select count(*) from CLIENTS.COMMANDS;")" = "$N_BEFORE" ]; echo $?)
# The builder's client-side validation: the submit button is disabled while
# any typed sensor fails to resolve, and a force-submitted form gets the
# overlay warning naming every invalid sensor with an OK button (every other
# query error carries one too).
code=$(curl -k -s -o "$RUN/querybuilder.js" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/layout/querybuilder.js")
check "console: query builder disables submit on invalid sensors" \
    $([ "$code" = "200" ] && grep -q "submitEnabled" "$RUN/querybuilder.js" 2>/dev/null \
        && grep -q "invalidSensorNames" "$RUN/querybuilder.js" 2>/dev/null; echo $?)
check "console: query errors show the overlay with an OK button" \
    $(grep -q "Invalid Sensor(s)" "$RUN/querybuilder.js" 2>/dev/null \
        && grep -q "label: 'OK'" "$RUN/querybuilder.js" 2>/dev/null; echo $?)
# Copy to Builder (the Saved Queries tab's form button): the page boots the
# sensor catalog the module reads, and the served module carries the copy
# wiring (the selected row's checkbox payload in data-payload).
check "console: the Copy to Builder wiring is served" \
    $(grep -q "luminumSensorCatalog" "$RUN/query.html" 2>/dev/null \
        && grep -q "function copyToBuilder" "$RUN/querybuilder.js" 2>/dev/null \
        && grep -q "data-payload" "$RUN/querybuilder.js" 2>/dev/null; echo $?)
# Run Query processes only the visible tab: the served module carries the
# tab-aware submit wiring (the active tab's validity drives the button, and
# the Saved tab submits the selected row's data-payload).
check "console: the Run Query tab wiring is served" \
    $(grep -q "function activeTab" "$RUN/querybuilder.js" 2>/dev/null \
        && grep -q "function savedSelection" "$RUN/querybuilder.js" 2>/dev/null \
        && grep -q "function submitPayload" "$RUN/querybuilder.js" 2>/dev/null; echo $?)

# --- per-OS sensor pairs (protocol 7.3): a client runs only its own pair ---
# The config command carries all six type/script fields per sensor; the
# client stores only the pair for its own OS and skips sensors the server
# did not define for it. A Mac-only sensor must not break the Linux
# client's config, must come back UNKNOWN_SENSOR when retrieved, and must
# evaluate false when used as a condition.
code=$(curl -k -s -D "$RUN/sensor-mac-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "pkgname=Deploy Test Mac Sensor" \
    --data-urlencode "pkgdesc=Mac-only sensor created by the deploy test" \
    --data-urlencode "timeout=30" \
    --data-urlencode "tint=sec" \
    --data-urlencode "rtype=text" \
    --data-urlencode "contentset=$CSET_ID" \
    --data-urlencode "category=none" \
    --data-urlencode "meselect=on" \
    --data-urlencode "mstype=shell" \
    --data-urlencode "mscript=echo mac-only-output-43" \
    "https://127.0.0.1:$WPORT/admin/sensors.php")
check "console: Mac-only sensor POST redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
SENSOR_M=$(dbq "select ID from CONTENT.SENSORS where NAME='Deploy Test Mac Sensor';")
check "Mac-only sensor stored with a NULL Linux pair" \
    $([ "$(dbq "select if(LSTYPE is null and MSTYPE='shell' and MSCRIPT='echo mac-only-output-43','yes','no') from CONTENT.SENSORS where ID='$SENSOR_M';")" = "yes" ]; echo $?)

# A broadcast query retrieving both sensors: the Linux client applies its
# own definition, skips the Mac-only one, and answers OK for its own sensor
# and UNKNOWN_SENSOR for the other.
body=$(python3 -c 'import json,sys;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":int(sys.argv[1])},{"sid":int(sys.argv[2])}],"conditions":{"sid":int(sys.argv[1]),"op":"==","value":"probe-output-42"}}))' "$SENSOR_Q" "$SENSOR_M")
code=$(curl -k -s -o "$RUN/query-mixed.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: mixed-platform broadcast query accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
QID_M=$(python3 -c "import json;print(json.load(open('$RUN/query-mixed.json'))['qid'])")
res_ok=1
for i in $(seq 1 60); do
    n=$(dbq "select count(*) from CLIENTS.QUERYRESULTS where QID='$QID_M';")
    [ "$n" = "2" ] && { res_ok=0; break; }
    sleep 0.5
done
check "mixed query answered with both per-sensor rows" "$res_ok" "rows: $(dbq "select count(*) from CLIENTS.QUERYRESULTS where QID='$QID_M';")"
check "Linux sensor row is OK with its output" \
    $([ "$(dbq "select concat(STATUS,'|',if(OUTPUT like '%probe-output-42%','yes','no')) from CLIENTS.QUERYRESULTS where QID='$QID_M' and SENSORID='$SENSOR_Q';")" = "OK|yes" ]; echo $?)
check "Mac-only sensor row is ERR UNKNOWN_SENSOR (skipped by the Linux client)" \
    $([ "$(dbq "select concat(STATUS,'|',ifnull(ERR,'NULL')) from CLIENTS.QUERYRESULTS where QID='$QID_M' and SENSORID='$SENSOR_M';")" = "ERR|UNKNOWN_SENSOR" ]; echo $?)

# A query retrieving the CSPLIT sensor: the client answers with the full
# multi-line output, and the results API carries the sensor's split
# metadata (csplit/delimiter/outcols) the results page uses to expand the
# output into named sub-columns.
SENSOR_S=$(dbq "select ID from CONTENT.SENSORS where NAME='Deploy Split Sensor';")
body=$(python3 -c 'import json,sys;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":int(sys.argv[1])}],"conditions":{"sid":int(sys.argv[2]),"op":"==","value":"probe-output-42"}}))' "$SENSOR_S" "$SENSOR_Q")
code=$(curl -k -s -o "$RUN/query-split.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: split-sensor broadcast query accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
QID_S=$(python3 -c "import json;print(json.load(open('$RUN/query-split.json'))['qid'])")
CMD_S=$(python3 -c "import json;print(json.load(open('$RUN/query-split.json'))['command'])")
res_ok=1
for i in $(seq 1 60); do
    r=$(dbq "select concat(UID,'|',SENSORID,'|',STATUS) from CLIENTS.QUERYRESULTS where QID='$QID_S';")
    [ -n "$r" ] && { res_ok=0; break; }
    sleep 0.5
done
check "split-sensor query answered by the live client" "$res_ok" "no QUERYRESULTS row for $QID_S"
check "the split sensor's answer carries both output lines" \
    $([ "$(dbq "select if(OUTPUT like '%app-one|1.0.1%' and OUTPUT like '%app-two|2.0%','yes','no') from CLIENTS.QUERYRESULTS where QID='$QID_S';")" = "yes" ]; echo $?)
# The answer is well past the old 4096-byte API preview cap (the two named
# lines + 300 filler lines ~ 4.5 KB): the full output, last line included,
# is stored.
check "the split sensor's full output is stored past the old preview cap" \
    $([ "$(dbq "select if(OUTPUT like '%filler-300|1.0%' and length(OUTPUT) > 4096,'yes','no') from CLIENTS.QUERYRESULTS where QID='$QID_S';")" = "yes" ]; echo $?)

# A condition on a sensor that is not defined for this OS evaluates false:
# the Linux client cannot run the Mac-only condition sensor, so it stays
# silent even though the value would match on a Mac.
body=$(python3 -c 'import json,sys;print(json.dumps({"target":"all","action":"query","sensors":[{"sid":int(sys.argv[1])}],"conditions":{"sid":int(sys.argv[2]),"op":"==","value":"mac-only-output-43"}}))' "$SENSOR_Q" "$SENSOR_M")
code=$(curl -k -s -o "$RUN/query-maccond.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H 'Content-Type: application/json' -H "X-CSRF-Token: $CSRF" -d "$body" \
    "https://127.0.0.1:$WPORT/api/commands.php")
check "api: Mac-condition broadcast query accepted (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
QID_C=$(python3 -c "import json;print(json.load(open('$RUN/query-maccond.json'))['qid'])")
sent_ok=1
for i in $(seq 1 60); do
    st=$(dbq "select STATUS from CLIENTS.COMMANDS where QID='$QID_C';")
    [ "$st" = "SENT" ] && { sent_ok=0; break; }
    sleep 0.5
done
check "Mac-condition query reached the client (SENT)" "$sent_ok" "final status: $(dbq "select STATUS from CLIENTS.COMMANDS where QID='$QID_C';")"
sleep 5
check "Mac-condition query got no answer (condition sensor unknown on Linux)" \
    $([ "$(dbq "select count(*) from CLIENTS.QUERYRESULTS where QID='$QID_C';")" = "0" ]; echo $?)

code=$(curl -k -s -o "$RUN/queryresults.json" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/queryresults.php")
check "api: queryresults renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "api: queryresults carries the answered query and its output" \
    $(grep -q "$QID_Q" "$RUN/queryresults.json" 2>/dev/null \
        && grep -q "probe-output-42" "$RUN/queryresults.json" 2>/dev/null; echo $?)

# The results are consolidated into the query page: the ?id= filter narrows
# the API to a single query (the query command's COMMANDS.ID), and the page
# passed that ID opens on the Results tab polling for it.
code=$(curl -k -s -o "$RUN/queryresults-id.json" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/queryresults.php?id=$CMD_Q")
check "api: queryresults?id renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "api: queryresults?id carries only the named query and its output" \
    $(grep -q '"count":1' "$RUN/queryresults-id.json" 2>/dev/null \
        && grep -q "$QID_Q" "$RUN/queryresults-id.json" 2>/dev/null \
        && grep -q "probe-output-42" "$RUN/queryresults-id.json" 2>/dev/null; echo $?)
# The footer clock's inputs: the command's deadline (set when the worker
# published it), the online endpoints in the target, and the unique
# endpoints that answered or reported no match.
check "api: queryresults carries the clock fields (deadline/online/answered/no_match)" \
    $(grep -q '"deadline_ts"' "$RUN/queryresults-id.json" 2>/dev/null \
        && grep -q '"target_online"' "$RUN/queryresults-id.json" 2>/dev/null \
        && grep -q '"answered"' "$RUN/queryresults-id.json" 2>/dev/null \
        && grep -q '"no_match"' "$RUN/queryresults-id.json" 2>/dev/null \
        && grep -q '"last_answer_ts"' "$RUN/queryresults-id.json" 2>/dev/null; echo $?)
# The matching client answered (not no-matched): the count is 0.
check "api: the matching query carries no_match:0" \
    $(grep -q '"no_match":0' "$RUN/queryresults-id.json" 2>/dev/null; echo $?)
# The CSPLIT sensor's retrieve entry carries the split metadata the results
# page expands the output with (the unsplit sensor's entry does not).
code=$(curl -k -s -o "$RUN/queryresults-split.json" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/queryresults.php?id=$CMD_S")
check "api: queryresults?id for the split query renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "api: the split sensor carries csplit/delimiter/outcols" \
    $(grep -q '"csplit":1' "$RUN/queryresults-split.json" 2>/dev/null \
        && grep -q '"delimiter":"|"' "$RUN/queryresults-split.json" 2>/dev/null \
        && grep -q '"outcols":\["Name","Version"\]' "$RUN/queryresults-split.json" 2>/dev/null; echo $?)
# The API serves the output whole: the last filler line (past the old
# 4096-byte preview cap) is present in the JSON.
check "api: the split sensor's output is served whole (no preview cap)" \
    $(grep -q "filler-300|1.0" "$RUN/queryresults-split.json" 2>/dev/null; echo $?)
check "api: the unsplit sensor's retrieve entry carries no split metadata" \
    $(grep -q '"csplit":0' "$RUN/queryresults-id.json" 2>/dev/null \
        && grep -q '"outcols":null' "$RUN/queryresults-id.json" 2>/dev/null; echo $?)

code=$(curl -k -s -o "$RUN/query-results.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/modules.php?view=query&id=$CMD_Q")
check "console: query page with a query ID renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
# The page boots the results wiring (layout/queryresults.js) with the query
# ID; the module polls /api/queryresults.php?id=<that ID>.
check "console: query page with a query ID boots the results wiring for that query" \
    $(grep -q "LuminumQueryResults.init($CMD_Q)" "$RUN/query-results.html" 2>/dev/null; echo $?)
check "console: results table shell (count/filter row) present" \
    $(grep -q 'id="qrcount"' "$RUN/query-results.html" 2>/dev/null \
        && grep -q 'id="qrfilter"' "$RUN/query-results.html" 2>/dev/null \
        && grep -q 'id="qrtable-body"' "$RUN/query-results.html" 2>/dev/null; echo $?)
# The footer clock starts as "Processing Query... 0.00 Seconds" (the
# module flips the prefix to "Query Completed in" when the query finishes).
check "console: the results footer carries the processing clock" \
    $(grep -q 'id="qrfootprefix"' "$RUN/query-results.html" 2>/dev/null \
        && grep -q 'Processing Query...' "$RUN/query-results.html" 2>/dev/null; echo $?)
# The top row is the standard format: refresh button, displayed of
# total Items, and the (N Selected) suffix span.
check "console: results top row is refresh + displayed of total Items" \
    $(grep -q 'id="qrrefresh"' "$RUN/query-results.html" 2>/dev/null \
        && grep -q 'id="qrselcount"' "$RUN/query-results.html" 2>/dev/null; echo $?)
# Sensor output is often multi-line formatted text: the results table's
# sensor cells must render their newlines (white-space: pre-wrap), which
# needs the cellStyle support in table.js plus the flag in queryresults.js.
code=$(curl -k -s -o "$RUN/queryresults.js" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/layout/queryresults.js")
curl -k -s -o "$RUN/table.js" -b "$RUN/cookies" "https://127.0.0.1:$WPORT/layout/table.js"
check "console: query results pre-wrap the multi-line sensor output" \
    $([ "$code" = "200" ] && grep -q "whiteSpace: 'pre-wrap'" "$RUN/queryresults.js" 2>/dev/null \
        && grep -q 'col.whiteSpace' "$RUN/table.js" 2>/dev/null; echo $?)
# A CSPLIT sensor's output expands into named sub-columns: the module
# splits each output line on the sensor's delimiter (expandRow) and the
# table renderer carries the two-tier header + the spanning rows.
check "console: the results module expands CSPLIT output into sub-columns" \
    $(grep -q "function expandRow" "$RUN/queryresults.js" 2>/dev/null \
        && grep -q "sub: sub" "$RUN/queryresults.js" 2>/dev/null \
        && grep -q "physicalColumns" "$RUN/table.js" 2>/dev/null; echo $?)
# A query whose only sensor is a CSPLIT sensor pivots on the sensor's output
# lines (one row per unique line, the Count the endpoints carrying it)
# instead of on the endpoints' full answers.
check "console: a single split sensor pivots on its output lines" \
    $(grep -q "function singleSplitSensor" "$RUN/queryresults.js" 2>/dev/null \
        && grep -q "function pivotSplitLines" "$RUN/queryresults.js" 2>/dev/null; echo $?)

# --- system information (Memory tab) -----------------------------------------
# The Memory tab reads /proc/meminfo for the totals and dmidecode for the
# per-slot module details, and its usage graph reads SYSTEM.MEMHIST
# (populated by the not-yet-built memory health check, like CPUHIST).
check "database: SYSTEM.MEMHIST table exists" \
    $([ "$(dbq "select count(*) from information_schema.tables where table_schema='SYSTEM' and table_name='MEMHIST';")" = "1" ]; echo $?)
code=$(curl -k -s -o "$RUN/sysinfo.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sysinfo")
check "console: System Information page renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
# The Luminum tab's server version comes from the VERSION file at the server
# tree root (the single definition the installer syncs to the install root),
# not a hardcoded string in the page.
SV=$(cat "$REPO/server/VERSION")
SVGOT=$(grep -o 'Luminum Server Version:</td><td[^>]*>[^<]*' "$RUN/sysinfo.html" 2>/dev/null | sed 's/.*>//')
check "console: sysinfo shows the server version from the VERSION file" \
    $([ "$SVGOT" = "$SV" ]; echo $?) "got: $SVGOT want: $SV"
check "console: Memory tab markup present" \
    $(grep -q 'id="Memory"' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q '/images/ram.png' "$RUN/sysinfo.html" 2>/dev/null; echo $?)
# The Total Memory and Swap Total values must match the live /proc/meminfo
# within the page's one-decimal rounding.
python3 - "$RUN/sysinfo.html" <<'EOF'
import re, sys
html = open(sys.argv[1]).read()
def row(label):
    m = re.search(label + r':</td><td[^>]*>([^<]*)</td>', html)
    assert m, "row missing: " + label
    return m.group(1).strip()
def to_kb(val):
    num, unit = val.split()
    return float(num) * {'KB': 1, 'MB': 1024, 'GB': 1024**2, 'TB': 1024**3}[unit]
meminfo = {}
for line in open('/proc/meminfo'):
    parts = line.split()
    if len(parts) >= 2 and parts[1].isdigit():
        meminfo[parts[0].rstrip(':')] = int(parts[1])
for label, key in (('Total Memory', 'MemTotal'), ('Swap Total', 'SwapTotal')):
    got, want = to_kb(row(label)), meminfo[key]
    assert abs(got - want) / want < 0.01, "%s: %s vs %d kB" % (label, got, want)
EOF
check "console: Memory totals match /proc/meminfo" $? "see $RUN/sysinfo.html"
check "console: Memory used/free/available/swap rows present" \
    $(grep -q '>Used:</td>' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q '>Free:</td>' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q '>Available:</td>' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q '>Swap Total:</td>' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q '>Swap Used:</td>' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q '>Swap Free:</td>' "$RUN/sysinfo.html" 2>/dev/null; echo $?)
# The module section renders the per-slot details when dmidecode can read
# the SMBIOS data, and the not-available row otherwise (this test container
# exposes no DMI data, so the fallback is what renders here).
flag=0
grep -q 'Slot 1' "$RUN/sysinfo.html" 2>/dev/null || grep -q 'Not available' "$RUN/sysinfo.html" 2>/dev/null || flag=1
check "console: Memory module section renders (slots or fallback)" "$flag"
# The usage graph is wired like the CPU chart: a canvas, a title, and the
# JS payload built from the MEMHIST rows.
check "console: Memory usage graph wired to MEMHIST" \
    $(grep -q 'id="memchart"' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q 'Memory Usage History' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q 'const memXValues' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q 'const memYValues' "$RUN/sysinfo.html" 2>/dev/null; echo $?)
# Both usage charts draw their line with a solid border color (the CPU
# chart originally had the colors swapped, leaving a 0.1-alpha line
# invisible against the white canvas).
check "console: CPU chart draws its line with a solid border color" \
    $(grep -qF 'borderColor: "rgba(200,100,100,1.0)"' "$RUN/sysinfo.html" 2>/dev/null; echo $?)
check "console: Memory chart draws its line with a solid border color" \
    $(grep -qF 'borderColor: "rgba(100,150,220,1.0)"' "$RUN/sysinfo.html" 2>/dev/null; echo $?)
# Seed two history samples: they must reach the chart payload in
# oldest-first order, like the CPU chart's rows.
dbq "insert into SYSTEM.MEMHIST (TIMESTAMP,PCT) values (now() - interval 30 minute, '42'), (now() - interval 15 minute, '57');"
code=$(curl -k -s -o "$RUN/sysinfo2.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=sysinfo")
check "console: System Information re-renders with history (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: MEMHIST samples reach the chart payload oldest first" \
    $(grep -q 'const memYValues = \[42,57\];' "$RUN/sysinfo2.html" 2>/dev/null; echo $?)

# --- devices tab ---------------------------------------------------------------
# The Devices tab enumerates the PCI and USB buses directly from sysfs (no
# lspci/lsusb dependency) and groups them into Device Manager-style
# categories; the rendered count must match what sysfs actually exposes.
check "console: Devices tab markup present" \
    $(grep -q 'id="Devices"' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q '/images/devices.png' "$RUN/sysinfo.html" 2>/dev/null; echo $?)
pci_n=0
for d in /sys/bus/pci/devices/*; do
    [ -d "$d" ] || continue
    a=$(basename "$d")
    if [[ "$a" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{1,2}\.[0-9a-f]$ ]]; then pci_n=$((pci_n + 1)); fi
done
usb_n=0
for d in /sys/bus/usb/devices/*; do
    n=$(basename "$d")
    case "$n" in *:*) continue;; esac
    case "$n" in *-*) ;; *) continue;; esac
    [ -f "$d/idVendor" ] && usb_n=$((usb_n + 1))
done
cpu_n=0
grep -q 'model name' /proc/cpuinfo && cpu_n=1
dev_expect=$((pci_n + usb_n + cpu_n))
dev_got=$(sed -n 's/.*Devices found:<\/b> &nbsp;&nbsp; \([0-9][0-9]*\).*/\1/p' "$RUN/sysinfo.html" 2>/dev/null | head -n1)
check "console: Devices found count matches sysfs" \
    $([ "$dev_got" = "$dev_expect" ]; echo $?) "got: ${dev_got:-<none>} expected: $dev_expect"
check "console: device categories render with the toggle wiring" \
    $(grep -q 'onclick="toggleDeviceCat(' "$RUN/sysinfo.html" 2>/dev/null \
        && grep -q 'function toggleDeviceCat' "$RUN/sysinfo.html" 2>/dev/null; echo $?)
usb_prod=""
for d in /sys/bus/usb/devices/*; do
    n=$(basename "$d")
    case "$n" in *:*) continue;; esac
    case "$n" in *-*) ;; *) continue;; esac
    if [ -f "$d/product" ]; then usb_prod=$(cat "$d/product"); break; fi
done
if [ -n "$usb_prod" ]; then
    check "console: USB device product from sysfs is rendered" \
        $(grep -qF "$usb_prod" "$RUN/sysinfo.html" 2>/dev/null; echo $?) "product: $usb_prod"
fi

# --- server options -----------------------------------------------------------
# The Server Options form (config.php?view=options) posts to
# /system/serveropts.php and must persist every presented option to
# SYSTEM.CONFIG (and the administrator email to AUTH.USERS).
code=$(curl -k -s -o "$RUN/serveropts.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/config.php?view=options")
check "console: Server Options page renders (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: Server Options form posts to serveropts.php" \
    $(grep -q 'action="/system/serveropts.php"' "$RUN/serveropts.html" 2>/dev/null; echo $?)
CSET_ID=$(dbq "select ID from CONTENT.SETS where NAME = 'Luminum Default';")
check "database: Luminum Default content set exists" $([ -n "$CSET_ID" ]; echo $?)
# A full valid save: every tab's options in one POST.
code=$(curl -k -s -D "$RUN/serveropts-post.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "adminemail=ops@example.com" \
    --data-urlencode "minactconf=enabled" \
    --data-urlencode "actconfclients=100" \
    --data-urlencode "commproto=hybrid" \
    --data-urlencode "checkinint=10" \
    --data-urlencode "missingafter=45" \
    --data-urlencode "sensorset=$CSET_ID" \
    --data-urlencode "packageset=$CSET_ID" \
    --data-urlencode "sensorhist=Enabled" \
    --data-urlencode "srevcnt=7" \
    --data-urlencode "packagehist=Disabled" \
    --data-urlencode "passlen=12" \
    --data-urlencode "complexpass=enabled" \
    --data-urlencode "pwdcase=on" \
    --data-urlencode "pwdspec=on" \
    --data-urlencode "passkeys=Enabled" \
    --data-urlencode "2fa=Required" \
    --data-urlencode "inactiveint=30" \
    --data-urlencode "inttype=hour" \
    --data-urlencode "2minwarn=disabled" \
    "https://127.0.0.1:$WPORT/system/serveropts.php")
check "console: Server Options save redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: save redirects to the plain options URL (no saved flag)" \
    $(grep -qi 'location:.*config.php?view=options' "$RUN/serveropts-post.hdr" 2>/dev/null \
        && ! grep -qi 'saved=' "$RUN/serveropts-post.hdr" 2>/dev/null; echo $?)
# Every value must land in SYSTEM.CONFIG.
for pair in "TARGETCONF:Enabled" "TCONFTHRESHOLD:100" "ENDPOINTCOMM:hybrid" "CHECKININT:10" \
            "MISSINGAFTER:45" "DEFSENSORSET:$CSET_ID" "DEFPKGSET:$CSET_ID" "SENREVS:7" "PKGREVS:0" \
            "MINPASS:12" "COMPLEXPASS:Enabled" "PCUPPERLOWER:Enabled" "PCLETNUM:Disabled" \
            "PCSPECIAL:Enabled" "PASSKEYS:Enabled" "2FA:Required" "UTIMEOUT:30H" "UTIMEOUTWARN:Disabled"; do
    key=${pair%%:*}; val=${pair#*:}
    check "database: $key saved to $val" \
        $([ "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY = '$key';")" = "$val" ]; echo $?)
done
check "database: admin email saved" \
    $([ "$(dbq "select EMAIL from AUTH.USERS where USERNAME = 'lumadmin';")" = "ops@example.com" ]; echo $?)
# The save must re-stamp the CURRENT session's deadline from the NEW UTIMEOUT
# before the redirect: the handler's own gate had refreshed it with the old
# seeded 15M (and the per-request UTIMEOUT cache would keep a plain touch
# stale), so without the re-stamp the delta would still be ~15 minutes.
delta=$(dbq "select timestampdiff(second, now(), EXPIRES) from AUTH.SESSION;")
check "session: save re-stamps the deadline from the new UTIMEOUT (30H)" \
    $([ "$delta" -gt 107000 ] && [ "$delta" -lt 109000 ]; echo $?) "delta: ${delta}s"
# ...and the page must re-render with the saved values (following the
# redirect target the browser lands on after the save).
code=$(curl -k -s -o "$RUN/serveropts2.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/config.php?view=options")
check "console: Server Options re-renders after save (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
# The save confirmation is the forced-focus overlay with an OK button - not
# the old green banner. It is triggered by the one-shot session flag the
# POST handler set before the redirect (not a URL parameter): the first
# load after the save carries it...
check "console: saved confirmation shows the overlay with an OK button" \
    $(grep -q "var SOPTS_SAVED = true;" "$RUN/serveropts2.html" 2>/dev/null \
        && grep -q "'Configuration saved.'" "$RUN/serveropts2.html" 2>/dev/null \
        && grep -q "label: 'OK'" "$RUN/serveropts2.html" 2>/dev/null; echo $?)
# ...and a refresh (second load, flag consumed) no longer does.
code=$(curl -k -s -o "$RUN/serveropts3.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/config.php?view=options")
check "console: a refresh after save no longer carries the saved flag" \
    $([ "$code" = "200" ] && grep -q "var SOPTS_SAVED = false;" "$RUN/serveropts3.html" 2>/dev/null; echo $?) "got: $code"
# The active tab is remembered in sessionStorage so the save reload (and a
# plain refresh) lands back on the tab the operator was working in.
check "console: the active config tab is remembered across reloads" \
    $(grep -q "sessionStorage.setItem('configTab'" "$RUN/serveropts2.html" 2>/dev/null \
        && grep -q 'data-tab="Endpoints"' "$RUN/serveropts2.html" 2>/dev/null; echo $?)
check "console: the old saved banner is gone" \
    $(! grep -q 'background-color: #e6f4e6' "$RUN/serveropts2.html" 2>/dev/null; echo $?)
check "console: saved values re-render (email, threshold, check-in)" \
    $(grep -qF 'value="ops@example.com"' "$RUN/serveropts2.html" 2>/dev/null \
        && grep -qF 'value="100"' "$RUN/serveropts2.html" 2>/dev/null \
        && grep -qF 'value="10"' "$RUN/serveropts2.html" 2>/dev/null; echo $?)
check "console: saved choices re-render selected (hybrid, Required, 30 hour)" \
    $(grep -q 'value="hybrid" selected="selected"' "$RUN/serveropts2.html" 2>/dev/null \
        && grep -q 'value="Required" selected="selected"' "$RUN/serveropts2.html" 2>/dev/null \
        && grep -qF 'value="30"' "$RUN/serveropts2.html" 2>/dev/null \
        && grep -q 'value="hour" selected="selected"' "$RUN/serveropts2.html" 2>/dev/null; echo $?)
check "console: saved content sets re-render selected" \
    $(grep -q "value=\"$CSET_ID\" selected=\"selected\"" "$RUN/serveropts2.html" 2>/dev/null; echo $?)
# The saved "Default Content Set for new Packages" (DEFPKGSET) is
# preselected in the package create form's content set dropdown.
code=$(curl -k -s -o "$RUN/package-new-defset.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=packages&action=new")
check "console: package create form re-renders after the default set save (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "console: the package form preselects the default content set (DEFPKGSET)" \
    $(grep -q "value=\"$CSET_ID\" selected=\"selected\"" "$RUN/package-new-defset.html" 2>/dev/null; echo $?)
check "console: complexity checkboxes re-render checked" \
    $(grep -q 'id="pwdcase" name="pwdcase" type="checkbox" checked="checked"' "$RUN/serveropts2.html" 2>/dev/null \
        && grep -q 'id="pwdspec" name="pwdspec" type="checkbox" checked="checked"' "$RUN/serveropts2.html" 2>/dev/null; echo $?)
# An invalid save must redirect with the offending fields and write nothing.
before=$(dbq "select CVAL from SYSTEM.CONFIG where CKEY = 'CHECKININT';")
code=$(curl -k -s -D "$RUN/serveropts-bad.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "adminemail=not-an-email" \
    --data-urlencode "minactconf=enabled" \
    --data-urlencode "actconfclients=100" \
    --data-urlencode "commproto=mqtt" \
    --data-urlencode "checkinint=0" \
    --data-urlencode "missingafter=45" \
    --data-urlencode "sensorset=$CSET_ID" \
    --data-urlencode "packageset=$CSET_ID" \
    --data-urlencode "sensorhist=Enabled" \
    --data-urlencode "srevcnt=7" \
    --data-urlencode "packagehist=Disabled" \
    --data-urlencode "passlen=12" \
    --data-urlencode "complexpass=enabled" \
    --data-urlencode "pwdcase=on" \
    --data-urlencode "passkeys=Enabled" \
    --data-urlencode "2fa=Required" \
    --data-urlencode "inactiveint=30" \
    --data-urlencode "inttype=hour" \
    --data-urlencode "2minwarn=disabled" \
    "https://127.0.0.1:$WPORT/system/serveropts.php")
check "console: invalid save redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: invalid save reports the offending fields" \
    $(grep -qi 'location:.*err=adminemail,checkinint' "$RUN/serveropts-bad.hdr" 2>/dev/null; echo $?)
check "database: invalid save wrote nothing" \
    $([ "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY = 'CHECKININT';")" = "$before" ]; echo $?)
# A nonexistent content set is rejected (the dropdowns only list real sets).
code=$(curl -k -s -D "$RUN/serveropts-ghost.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "adminemail=ops@example.com" \
    --data-urlencode "minactconf=enabled" \
    --data-urlencode "actconfclients=100" \
    --data-urlencode "commproto=mqtt" \
    --data-urlencode "checkinint=10" \
    --data-urlencode "missingafter=45" \
    --data-urlencode "sensorset=9999" \
    --data-urlencode "packageset=$CSET_ID" \
    --data-urlencode "sensorhist=Enabled" \
    --data-urlencode "srevcnt=7" \
    --data-urlencode "packagehist=Disabled" \
    --data-urlencode "passlen=12" \
    --data-urlencode "complexpass=enabled" \
    --data-urlencode "pwdcase=on" \
    --data-urlencode "passkeys=Enabled" \
    --data-urlencode "2fa=Required" \
    --data-urlencode "inactiveint=30" \
    --data-urlencode "inttype=hour" \
    --data-urlencode "2minwarn=disabled" \
    "https://127.0.0.1:$WPORT/system/serveropts.php")
check "console: nonexistent content set rejected" \
    $(grep -qi 'location:.*err=sensorset' "$RUN/serveropts-ghost.hdr" 2>/dev/null; echo $?)
# A markup-breaking email (attribute-breakout payload) must be rejected by
# the backend validator and must not reach AUTH.USERS.
before=$(dbq "select EMAIL from AUTH.USERS where USERNAME = 'lumadmin';")
code=$(curl -k -s -D "$RUN/serveropts-xss.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode 'adminemail=a"onfocus=alert(1)@x.com' \
    --data-urlencode "minactconf=enabled" \
    --data-urlencode "actconfclients=100" \
    --data-urlencode "commproto=mqtt" \
    --data-urlencode "checkinint=10" \
    --data-urlencode "missingafter=45" \
    --data-urlencode "sensorset=$CSET_ID" \
    --data-urlencode "packageset=$CSET_ID" \
    --data-urlencode "sensorhist=Enabled" \
    --data-urlencode "srevcnt=7" \
    --data-urlencode "packagehist=Disabled" \
    --data-urlencode "passlen=12" \
    --data-urlencode "complexpass=enabled" \
    --data-urlencode "pwdcase=on" \
    --data-urlencode "passkeys=Enabled" \
    --data-urlencode "2fa=Required" \
    --data-urlencode "inactiveint=30" \
    --data-urlencode "inttype=hour" \
    --data-urlencode "2minwarn=disabled" \
    "https://127.0.0.1:$WPORT/system/serveropts.php")
check "console: markup-breaking email rejected" \
    $(grep -qi 'location:.*err=adminemail' "$RUN/serveropts-xss.hdr" 2>/dev/null; echo $?)
check "database: markup-breaking email not stored" \
    $([ "$(dbq "select EMAIL from AUTH.USERS where USERNAME = 'lumadmin';")" = "$before" ]; echo $?)
# Disabling the minimum action target confirmation: the disabled threshold
# field is not submitted, so the stored threshold must stay untouched, and
# the reloaded page renders the threshold row grayed (#777), cleared, and
# disabled - the same state the JS applies on toggle.
code=$(curl -k -s -D "$RUN/serveropts-dis.hdr" -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    --data-urlencode "csrf=$CSRF" \
    --data-urlencode "adminemail=ops@example.com" \
    --data-urlencode "minactconf=disabled" \
    --data-urlencode "commproto=mqtt" \
    --data-urlencode "checkinint=10" \
    --data-urlencode "missingafter=45" \
    --data-urlencode "sensorset=$CSET_ID" \
    --data-urlencode "packageset=$CSET_ID" \
    --data-urlencode "sensorhist=Enabled" \
    --data-urlencode "srevcnt=7" \
    --data-urlencode "packagehist=Disabled" \
    --data-urlencode "passlen=12" \
    --data-urlencode "complexpass=enabled" \
    --data-urlencode "pwdcase=on" \
    --data-urlencode "passkeys=Enabled" \
    --data-urlencode "2fa=Required" \
    --data-urlencode "inactiveint=30" \
    --data-urlencode "inttype=hour" \
    --data-urlencode "2minwarn=disabled" \
    "https://127.0.0.1:$WPORT/system/serveropts.php")
check "console: save with confirmation disabled redirects (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "database: disabling confirmation leaves the stored threshold untouched" \
    $([ "$(dbq "select CVAL from SYSTEM.CONFIG where CKEY = 'TCONFTHRESHOLD';")" = "100" ]; echo $?)
code=$(curl -k -s -o "$RUN/serveropts-dis2.html" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/config.php?view=options")
check "console: the disabled threshold row renders grayed, cleared, and disabled" \
    $([ "$code" = "200" ] \
        && grep -q 'id="ctlabel" style="color: #777;"' "$RUN/serveropts-dis2.html" 2>/dev/null \
        && grep -q 'id="eplabel" style="color: #777;"' "$RUN/serveropts-dis2.html" 2>/dev/null \
        && grep -q 'id="actconfclients" name="actconfclients" type="text" style="width: 60px; font-size: 15px; padding: 3px; margin-top: 0;" maxlength="5" value="" disabled="disabled"' "$RUN/serveropts-dis2.html" 2>/dev/null; echo $?) "got: $code"
# Restore the seeded UTIMEOUT: the inactivity section below verifies the 15M
# deadline stamping, and a page load re-stamps the deadline from the value.
dbq "update SYSTEM.CONFIG set CVAL = '15M' where CKEY = 'UTIMEOUT';"
curl -k -s -o /dev/null -b "$RUN/cookies" "https://127.0.0.1:$WPORT/index.php?view=endpointstatus"

# --- inactivity session timeout ----------------------------------------------
# Login must stamp the deadline from the UTIMEOUT server option (seeded 15M),
# not the old hardcoded 60 minutes.
delta=$(dbq "select timestampdiff(second, now(), EXPIRES) from AUTH.SESSION;")
check "session: EXPIRES stamped from UTIMEOUT (15M)" \
    $([ "$delta" -gt 870 ] && [ "$delta" -lt 930 ]; echo $?) "delta: ${delta}s"

# A touch without the X-CSRF-Token header is a forged cross-site submission:
# it is rejected (403) and must not be able to extend the deadline.
before=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
code=$(curl -k -s -o "$RUN/touch-notoken.json" -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/touch.php")
after=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
check "api: touch without the CSRF header rejected (403)" $([ "$code" = "403" ]; echo $?) "got: $code"
check "api: the tokenless touch did not move the deadline" \
    $([ "$before" -eq "$after" ]; echo $?) "before=$before after=$after"

# The extend endpoint refreshes the deadline and reports it to the client.
before=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
sleep 2
code=$(curl -k -s -o "$RUN/touch.json" -w '%{http_code}' -b "$RUN/cookies" \
    -H "X-CSRF-Token: $CSRF" \
    "https://127.0.0.1:$WPORT/api/touch.php")
after=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
check "api: touch.php refreshes the deadline (200)" $([ "$code" = "200" ]; echo $?) "got: $code"
check "api: touch.php moved EXPIRES forward" $([ "$after" -gt "$before" ]; echo $?) \
    "before=$before after=$after"
python3 - "$RUN/touch.json" <<'EOF'
import json, sys
data = json.load(open(sys.argv[1]))
assert data.get("ok") is True, "ok flag missing"
assert isinstance(data.get("expires"), int) and data["expires"] > 0, "expires missing"
assert isinstance(data.get("now"), int) and data["now"] > 0, "now missing"
EOF
check "api: touch.php reports ok/expires/now" $? "see $RUN/touch.json"

# Background API polling must NOT refresh the deadline: the Endpoint Status
# table polls /api/clients.php every 5 seconds, and that is what used to
# hold idle sessions alive.
before=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
curl -k -s -o /dev/null -b "$RUN/cookies" "https://127.0.0.1:$WPORT/api/clients.php"
curl -k -s -o /dev/null -b "$RUN/cookies" "https://127.0.0.1:$WPORT/api/clients.php"
after=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
check "api: polling clients.php does not extend the deadline" \
    $([ "$before" -eq "$after" ]; echo $?) "before=$before after=$after"

# A page load IS activity and refreshes the deadline.
before=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
sleep 2
curl -k -s -o /dev/null -b "$RUN/cookies" "https://127.0.0.1:$WPORT/index.php?view=endpointstatus"
after=$(dbq "select unix_timestamp(EXPIRES) from AUTH.SESSION;")
check "console: page load refreshes the deadline" $([ "$after" -gt "$before" ]; echo $?) \
    "before=$before after=$after"

# An expired session is rejected by the API gate and bounced from pages, and
# the server-side session row is removed.
dbq "update AUTH.SESSION set EXPIRES = now() - interval 1 minute;"
code=$(curl -k -s -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/api/clients.php")
check "api: expired session rejected (401)" $([ "$code" = "401" ]; echo $?) "got: $code"
code=$(curl -k -s -o /dev/null -w '%{http_code}' -b "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=endpointstatus")
check "console: expired session bounced to login (302)" $([ "$code" = "302" ]; echo $?) "got: $code"
check "console: expired session row removed" \
    $([ "$(dbq "select count(*) from AUTH.SESSION;")" -eq 0 ]; echo $?)

# The user can log back in after a timeout: the login page the bounce lands
# on carries a CSRF token that the login POST must verify. The token is
# generated into the anonymous session at render time, so that session must
# be live when the page is served - the timeout/logout paths clear the
# session (session_unset) without destroying or rotating it: a destroyed
# session never saves $_SESSION data on shutdown (the first login POST after
# the bounce would fail the CSRF gate), and rotating the id let a racing
# in-flight request with the old cookie render the login page into the
# deleted old session, so the sign-in POST carried a token the new session
# never stored.
curl -k -s -o "$RUN/relogin-form.html" -b "$RUN/cookies" -c "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?err=badsession"
RECSRF=$(grep -o 'name="csrf" value="[0-9a-f]\{64\}"' "$RUN/relogin-form.html" 2>/dev/null | grep -o '[0-9a-f]\{64\}' | head -n1)
check "console: post-timeout login page carries a CSRF token" $([ -n "$RECSRF" ]; echo $?)
code=$(curl -k -s -o "$RUN/relogin.html" -w '%{http_code}' -b "$RUN/cookies" -c "$RUN/cookies" \
    --data "username=lumadmin&password=$ADMINPASS&csrf=$RECSRF" \
    "https://127.0.0.1:$WPORT/index.php")
check "console: re-login after timeout succeeds" \
    $([ "$code" = "200" ] && [ "$(dbq "select count(*) from AUTH.SESSION;")" -ge 1 ] \
       && ! grep -q "sign-in request was invalid" "$RUN/relogin.html"; echo $?) "code: $code"

# The timeout re-login RACE: at the deadline there are often two in-flight
# requests carrying the pre-timeout cookie (the inactivity client's ?logout=1
# navigation racing a nav-link click, or the same across two tabs). The
# browser captures the cookie the bounce response sets, but the other request
# - already en route with the old cookie - is what renders the login page the
# user ends up seeing. The sign-in POST must therefore succeed when it carries
# the BOUNCE's cookie plus the token from a login page rendered with the OLD
# cookie. This is the case that "The sign-in request was invalid" used to hit:
# when the bounce rotated the session id, the old-cookie login page stored its
# token in the deleted old session, so the POST (new cookie) carried a token
# the new session never had. The timeout/logout paths must clear the session
# (session_unset) WITHOUT rotating the id, so the old and bounce cookies are
# the same session and the token always matches.
dbq "update AUTH.SESSION set EXPIRES = now() - interval 1 minute;"
OLDCOOKIE=$(grep PHPSESSID "$RUN/cookies" | awk '{print $NF}' | tail -n1)
curl -k -s -o /dev/null -b "$RUN/cookies" -c "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?view=endpointstatus"   # the bounce (302)
NEWCOOKIE=$(grep PHPSESSID "$RUN/cookies" | awk '{print $NF}' | tail -n1)
curl -k -s -o "$RUN/race-form.html" -b "PHPSESSID=$OLDCOOKIE" \
    "https://127.0.0.1:$WPORT/index.php?err=badsession"        # in-flight old-cookie render
RACECSRF=$(grep -o 'name="csrf" value="[0-9a-f]\{64\}"' "$RUN/race-form.html" 2>/dev/null | grep -o '[0-9a-f]\{64\}' | head -n1)
check "console: race login page (old cookie) carries a CSRF token" $([ -n "$RACECSRF" ]; echo $?)
code=$(curl -k -s -o "$RUN/race-relogin.html" -w '%{http_code}' \
    -b "PHPSESSID=$NEWCOOKIE" -c "$RUN/cookies" \
    --data "username=lumadmin&password=$ADMINPASS&csrf=$RACECSRF" \
    "https://127.0.0.1:$WPORT/index.php")
check "console: re-login succeeds when the login page came from the pre-timeout cookie" \
    $([ "$code" = "200" ] && [ "$(dbq "select count(*) from AUTH.SESSION;")" -ge 1 ] \
       && ! grep -q "sign-in request was invalid" "$RUN/race-relogin.html"; echo $?) \
    "code: $code old=$OLDCOOKIE new=$NEWCOOKIE"

# The same for the inactivity client's auto-logout path (?logout=1, what
# layout/session.js navigates to at the deadline): the first login POST
# after the logout must pass the CSRF gate.
curl -k -s -o "$RUN/logout-form.html" -b "$RUN/cookies" -c "$RUN/cookies" \
    "https://127.0.0.1:$WPORT/index.php?logout=1"
LOCSRF=$(grep -o 'name="csrf" value="[0-9a-f]\{64\}"' "$RUN/logout-form.html" 2>/dev/null | grep -o '[0-9a-f]\{64\}' | head -n1)
check "console: post-logout login page carries a CSRF token" $([ -n "$LOCSRF" ]; echo $?)
code=$(curl -k -s -o "$RUN/logout-relogin.html" -w '%{http_code}' -b "$RUN/cookies" -c "$RUN/cookies" \
    --data "username=lumadmin&password=$ADMINPASS&csrf=$LOCSRF" \
    "https://127.0.0.1:$WPORT/index.php")
check "console: re-login after logout succeeds" \
    $([ "$code" = "200" ] && [ "$(dbq "select count(*) from AUTH.SESSION;")" -ge 1 ] \
       && ! grep -q "sign-in request was invalid" "$RUN/logout-relogin.html"; echo $?) "code: $code"

echo "------------------------------------------------------------"
if [ "$FAILURES" -gt 0 ]; then
    echo "FAILED: $FAILURES check(s) failed"
    echo "Artifacts left in $RUN for inspection (setup.log, client.log, broker.log; mosquitto log: $MOSQ_LOG)"
    exit 1
fi
echo "All checks passed."
exit 0
