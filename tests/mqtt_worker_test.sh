#!/usr/bin/env bash
# MQTT worker (server side) integration test (protocol 4, 9): runs the real
# Luminum::MQTT::worker (a forked Perl process) against a scratch Mosquitto
# broker and a scratch MySQL CLIENTS database, with the Rust client as the
# endpoint. Verifies end to end:
#   - ACL file generation from the DB (regen_acl: OS values + group names)
#   - password_file maintenance (on_register adds, on_deactivate removes)
#   - check-in on the per-UID status topic updates CLIENTS.STATUS
#   - an outbox command (PENDING) is published by the worker, verified by the
#     client, and marked ACKED on the client's response
#   - an OS-targeted command is published to the lowercased OS topic and acked
#   - a group-targeted command is delivered to the group topic and acked
#   - a query round trip: the config row (sensor definitions) and the query
#     row are published in ID order, both are ACKED (the answer by data.qid),
#     and the per-sensor result is stored in QUERYRESULTS
#   - every client->server MQTT message is signature-verified against the
#     stored PUBKEY (protocol 3.3): an answer signed with another client's
#     key, an unsigned answer, and a tampered answer are all dropped (and
#     logged), while a correctly signed answer is stored
#   - an unanswered query is marked TIMEDOUT at its deadline (not republished)
#   - a console-queued deregistration (DEREGS PENDING row) is processed by
#     the worker: the AUTH and STATUS rows are deleted, the client's secret
#     leaves the password_file, the row is marked DONE, and other clients
#     are untouched
#   - the offline LWT on client death flips STATUS.CSTATE to OFFLINE
#   - a restarted client whose credentials were revoked (console
#     deregistration) probes the bootstrap channel, logs the deregistration
#     verdict, and stops the MQTT retry loop instead of flapping every 30s
#   - the startup missing-client sweep (protocol 7.5) marks a stale offline
#     client MISSING per MISSINGAFTER, skips deactivated and recently-seen
#     clients, and a live check-in clears the flag again
#
# Unlike tests/mqtt_client_test.sh (which stands in for the server with
# mosquitto_pub), this test exercises the actual worker: it signs commands
# with the server key, publishes them from the DB outbox, and correlates the
# client's responses back to the outbox rows.
#
# Usage: bash tests/mqtt_worker_test.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
CLIENT_BIN="$REPO/client/target/debug/LuminumClient"
[ -x "$CLIENT_BIN" ] || { echo "SKIP - client binary not built at $CLIENT_BIN"; exit 0; }
[ -x "$(command -v openssl)" ]        || { echo "SKIP - openssl not available"; exit 0; }
[ -x "$(command -v mosquitto)" ]      || { echo "SKIP - mosquitto not available"; exit 0; }
[ -x "$(command -v mosquitto_passwd)" ] || { echo "SKIP - mosquitto_passwd not available"; exit 0; }
[ -x "$(command -v mosquitto_pub)" ]  || { echo "SKIP - mosquitto_pub not available"; exit 0; }
[ -x "$(command -v mysql)" ]          || { echo "SKIP - mysql client not available"; exit 0; }
[ -S /tmp/mysqld.sock ]               || { echo "SKIP - MariaDB not running at /tmp/mysqld.sock"; exit 0; }
# Luminum::MQTT + Luminum::Protocol live in the repo; the broker's non-core
# modules (Crypt::Perl::Ed25519, Net::MQTT::Simple, IO::Socket::SSL, DBD::mysql)
# come from the ambient PERL5LIB.
PERL_LIBS="$REPO/server/lib${PERL5LIB:+:$PERL5LIB}"
PERL5LIB="$PERL_LIBS" perl -e \
    'use Crypt::Perl::Ed25519::PrivateKey; use Crypt::Perl::Ed25519::PublicKey;
     use DBI; use DBD::mysql; use Net::MQTT::Simple::SSL; use Luminum::MQTT;' 2>/dev/null \
    || { echo "SKIP - Perl dependencies for the MQTT worker are missing"; exit 0; }

PORT=18884
SID=1
UID_TEST=42
CLIENT_SECRET="testsecret123"
SERVER_USER="luminum-server"
SERVER_SECRET="serversecret123"
GROUP="testgrp"
DBSOCK=/tmp/mysqld.sock
DBNAME="LUMWORKERTEST_$$"

SCRATCH="$HOME/.lumworker-mqtt-test.$$"
CERTDIR="$SCRATCH/certs"
HOME_TEST="$SCRATCH/home"
FAILURES=0
MOSQ_PID=""; CLIENT_PID=""; WORKER_PID=""; FAKE_PID=""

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
    [ -n "$CLIENT_PID" ] && kill -9 "$CLIENT_PID" 2>/dev/null
    [ -n "$WORKER_PID" ] && kill "$WORKER_PID" 2>/dev/null
    [ -n "$MOSQ_PID" ] && kill "$MOSQ_PID" 2>/dev/null
    [ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null
    mysql --socket="$DBSOCK" -u root -e "drop database if exists \`$DBNAME\`;" 2>/dev/null
    # Leave the scratch dir (worker.log, mosquitto.log, client.log) behind on
    # failure so the run can be inspected; remove it on success.
    if [ "$FAILURES" -gt 0 ]; then
        echo "Artifacts left in $SCRATCH for inspection."
    else
        rm -rf "$SCRATCH"
    fi
}
trap cleanup EXIT

dbq() {
    mysql --socket="$DBSOCK" -u root -N -e "$1" "$DBNAME" 2>/dev/null
}

# signmsg <seedfile> <uid> <fields-json>: build a full client envelope
# (v/id/ts/src/uid/lumy/action/status/data) from the fields, sign it with the
# seed (protocol 3.3), and print the wire JSON. Stands in for a client's
# signed publish on the per-UID resp/status/events topics.
signmsg() {
    PERL5LIB="$PERL_LIBS" perl -e '
        use strict; use warnings;
        use JSON::PP;
        use Crypt::Perl::Ed25519::PrivateKey;
        use Luminum::Protocol;
        my ($seedfile, $uid, $fields) = @ARGV;
        open(my $sf, "<", $seedfile) or die "signmsg: seed: $!\n";
        binmode($sf); read($sf, my $seed, 32); close($sf);
        my $f = JSON::PP->new->utf8->decode($fields);
        my $env = Luminum::Protocol::new_envelope(
            src => "client", uid => $uid,
            lumy => $f->{lumy}, action => $f->{action},
            status => $f->{status} // "OK");
        $env->{data} = $f->{data} if defined $f->{data};
        Luminum::Protocol::sign_envelope($env, $seed);
        print JSON::PP->new->utf8->encode($env);
    ' "$1" "$2" "$3"
}

# --- TLS certificate: a CA (trust anchor) + a server leaf it signs -----------
# webpki (the Rust client's rustls) refuses a CA:TRUE cert as the presented
# leaf, so the broker presents a real leaf signed by a separate CA. The client
# stores the CA as its trust anchor; the leaf SAN covers the hostname the
# client verifies ("127.0.0.1" becomes a DNS name).
mkdir -p "$CERTDIR" || exit 1
openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
    -keyout "$CERTDIR/ca.key" -out "$CERTDIR/ca.pem" \
    -subj "/CN=Luminum Test CA" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
openssl genpkey -algorithm rsa -pkeyopt rsa_keygen_bits:2048 -out "$CERTDIR/tls.key" 2>/dev/null
openssl req -new -key "$CERTDIR/tls.key" -subj "/CN=127.0.0.1" -out "$CERTDIR/tls.csr" 2>/dev/null
cat > "$CERTDIR/tls.ext" <<'EOF'
subjectAltName=DNS:127.0.0.1,IP:127.0.0.1
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
openssl x509 -req -in "$CERTDIR/tls.csr" -CA "$CERTDIR/ca.pem" -CAkey "$CERTDIR/ca.key" \
    -set_serial 0x01 -days 30 -extfile "$CERTDIR/tls.ext" -out "$CERTDIR/tls.crt" 2>/dev/null
[ -s "$CERTDIR/tls.crt" ] || { echo "SKIP - could not issue the TLS server leaf"; exit 0; }

# --- server Ed25519 signing key (the worker signs commands with this) --------
openssl genpkey -algorithm ed25519 -out "$CERTDIR/srv.key" 2>/dev/null
# PKCS#8 Ed25519 DER is a fixed 48-byte prefix + the 32-byte seed.
openssl pkey -in "$CERTDIR/srv.key" -outform DER 2>/dev/null | tail -c 32 > "$CERTDIR/srv.seed"
[ "$(stat -c %s "$CERTDIR/srv.seed")" = "32" ] || { echo "SKIP - could not derive the server signing seed"; exit 0; }
# SRVPUB = base64 of the raw 32-byte public key (what the client stores).
SRVPUB_B64=$(PERL5LIB="$PERL_LIBS" perl -e '
    use Crypt::Perl::Ed25519::PrivateKey; use MIME::Base64;
    open(my $sf, "<", $ARGV[0]) or die "seed: $!"; binmode($sf); read($sf, my $seed, 32); close($sf);
    my $priv = Crypt::Perl::Ed25519::PrivateKey->new($seed);
    print encode_base64($priv->get_public_key()->get_public(), "");
' "$CERTDIR/srv.seed")
[ -n "$SRVPUB_B64" ] || { echo "SKIP - could not derive the server public key"; exit 0; }

# --- client Ed25519 signing keys (protocol 3.3) -------------------------------
# The worker verifies every client->server MQTT message against the stored
# PUBKEY, so the test endpoints carry real keypairs: UID 42 (the live client)
# is seeded with its key in the config DB (CLPPRV/CLPPUB) and its SPKI/DER
# public key in AUTH.PUBKEY; UID 43 (the simulated second endpoint) signs its
# mosquitto_pub messages with its own key.
openssl genpkey -algorithm ed25519 -out "$CERTDIR/c42.key" 2>/dev/null
openssl pkey -in "$CERTDIR/c42.key" -outform DER 2>/dev/null | tail -c 32 > "$CERTDIR/c42.seed"
openssl genpkey -algorithm ed25519 -out "$CERTDIR/c43.key" 2>/dev/null
openssl pkey -in "$CERTDIR/c43.key" -outform DER 2>/dev/null | tail -c 32 > "$CERTDIR/c43.seed"
# Line 1: base64 SPKI/DER (AUTH.PUBKEY); line 2: base64 raw public key (CLPPUB).
derive_pub() {
    PERL5LIB="$PERL_LIBS" perl -e '
        use Crypt::Perl::Ed25519::PrivateKey; use MIME::Base64;
        use Luminum::Protocol;
        open(my $sf, "<", $ARGV[0]) or die "seed: $!"; binmode($sf); read($sf, my $seed, 32); close($sf);
        my $raw = Crypt::Perl::Ed25519::PrivateKey->new($seed)->get_public_key()->get_public();
        print encode_base64(Luminum::Protocol::raw_to_spki($raw), ""), "\n";
        print encode_base64($raw, ""), "\n";
    ' "$1"
}
C42_PUB=$(derive_pub "$CERTDIR/c42.seed"); C42_SPKI=$(echo "$C42_PUB" | sed -n 1p); C42_RAW=$(echo "$C42_PUB" | sed -n 2p)
C43_PUB=$(derive_pub "$CERTDIR/c43.seed"); C43_SPKI=$(echo "$C43_PUB" | sed -n 1p)
C42_SEED_B64=$(base64 -w0 "$CERTDIR/c42.seed")
[ -n "$C42_SPKI" ] && [ -n "$C42_RAW" ] && [ -n "$C43_SPKI" ] && [ -n "$C42_SEED_B64" ] \
    || { echo "SKIP - could not derive the client signing keys"; exit 0; }

# --- scratch MySQL CLIENTS database ------------------------------------------
mysql --socket="$DBSOCK" -u root <<SQL
create database \`$DBNAME\` default character set utf8mb4 collate utf8mb4_general_ci;
use \`$DBNAME\`;
create table AUTH (
  ID int(20) not null auto_increment,
  NAME tinytext not null,
  FINGERPRINT tinytext not null,
  PUBKEY text not null,
  MQTTSECRET char(64) not null,
  primary key (ID)
) engine=InnoDB default charset=utf8mb4;
create table GROUPS (
  ID int(20) not null auto_increment,
  NAME tinytext not null,
  AUTHOR int(20) default null,
  CREATED datetime not null,
  MODIFIED datetime default null,
  EDITOR int(20) default null,
  primary key (ID)
) engine=InnoDB default charset=utf8mb4;
create table STATUS (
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
) engine=InnoDB default charset=utf8mb4;
create table COMMANDS (
  ID int(20) not null auto_increment,
  SID int(20) not null,
  TARGET tinytext not null,
  LUMY tinytext not null,
  ACTION tinytext not null,
  DATA text default null,
  QID char(36) not null,
  STATUS tinytext not null default 'PENDING',
  CREATED datetime not null,
  SENT datetime default null,
  ACKED datetime default null,
  DEADLINE datetime default null,
  primary key (ID),
  key IDX_COMMANDS_STATUS (STATUS)
) engine=InnoDB default charset=utf8mb4;
create table QUERYRESULTS (
  ID int(20) not null auto_increment,
  CMDID int(20) not null,
  QID char(36) not null,
  UID int(20) not null,
  SENSORID int(20) not null,
  STATUS tinytext not null,
  OUTPUT mediumtext default null,
  ERR tinytext default null,
  TS datetime not null,
  primary key (ID),
  key IDX_QUERYRESULTS_QID (QID)
) engine=InnoDB default charset=utf8mb4;
create table CONFIG (
  CKEY tinytext not null,
  CVAL tinytext not null
) engine=InnoDB default charset=utf8mb4;
insert into CONFIG (CKEY,CVAL) values ('MISSINGAFTER','90');
SQL
[ $? -eq 0 ] || { echo "SKIP - could not create the scratch database"; exit 0; }

# Seed a registered client (UID 42) + a group. MQTTSECRET stores the SHA-256
# hash (as the broker does); the client and mosquitto use the raw secret.
# UID 42 is seeded MISSING=1: its first live check-in must clear the flag
# (protocol 7.5). The sweep scenario rows (MISSINGAFTER=90 above): 44 is
# offline and last seen years ago (must be swept), 45 is deactivated and
# stale (must NOT be swept - it left by choice), 46 is offline but seen 10
# days ago (within the window, must NOT be swept).
SECHASH=$(printf '%s' "$CLIENT_SECRET" | sha256sum | cut -d' ' -f1)
# PUBKEY is the CLIENT's Ed25519 SPKI/DER public key (the worker verifies
# client->server signatures against it, protocol 3.3) - not the server key.
dbq "insert into AUTH (ID,NAME,FINGERPRINT,PUBKEY,MQTTSECRET) values ($UID_TEST,'worker-test','deadbeef','$C42_SPKI','$SECHASH');"
dbq "insert into AUTH (ID,NAME,FINGERPRINT,PUBKEY,MQTTSECRET) values (43,'worker-test-43','deadbeef','$C43_SPKI','$(printf '%s' sparesecret43 | sha256sum | cut -d' ' -f1)');"
dbq "insert into GROUPS (ID,NAME,AUTHOR,CREATED) values (1,'$GROUP',1,now());"
dbq "insert into STATUS (ID,HOSTNAME,IPV4,OSPLATFORM,OSRELEASE,CLIENTVER,CSTATE,INGROUPS,REGDATE,LASTSEEN,MISSING) values ($UID_TEST,'sentinel-host','127.0.0.1','Linux','6.1','0.0.1','OK','$GROUP',now(),'1970-01-01 00:00:00',1);"
dbq "insert into STATUS (ID,HOSTNAME,IPV4,OSPLATFORM,OSRELEASE,CLIENTVER,CSTATE,REGDATE,LASTSEEN) values (44,'stale-host','127.0.0.1','Linux','6.1','0.0.1','OFFLINE',now(),'2020-01-01 00:00:00');"
dbq "insert into STATUS (ID,HOSTNAME,IPV4,OSPLATFORM,OSRELEASE,CLIENTVER,CSTATE,REGDATE,LASTSEEN) values (45,'deact-host','127.0.0.1','Linux','6.1','0.0.1','DEACT',now(),'2020-01-01 00:00:00');"
dbq "insert into STATUS (ID,HOSTNAME,IPV4,OSPLATFORM,OSRELEASE,CLIENTVER,CSTATE,REGDATE,LASTSEEN) values (46,'recent-host','127.0.0.1','Linux','6.1','0.0.1','OFFLINE',now(),date_sub(now(), interval 10 day));"

# --- ACL file: generated from the DB by regen_acl ----------------------------
PERL5LIB="$PERL_LIBS" perl -e '
    use strict; use warnings;
    use DBI; use Luminum::MQTT;
    my ($db,$sid,$user,$acl,$pid,$sock) = @ARGV;
    my $dbh = DBI->connect("DBI:mysql:$db","root","", {mysql_socket=>$sock, PrintError=>0, RaiseError=>0}) or die "db: ".DBI->errstr;
    Luminum::MQTT::regen_acl($dbh, sid=>$sid, server_user=>$user, acl_file=>$acl, pid_file=>$pid);
    $dbh->disconnect();
' "$DBNAME" "$SID" "$SERVER_USER" "$SCRATCH/acl" "$SCRATCH/mosquitto.pid" "$DBSOCK"
check "regen_acl generated the ACL file" $([ -s "$SCRATCH/acl" ]; echo $?)
check "ACL grants the per-UID cmd topic (pattern %u)" "$(grep -q "pattern read  luminum/$SID/%u/cmd" "$SCRATCH/acl"; echo $?)"
check "ACL grants the all/cmd topic" "$(grep -q "pattern read  luminum/$SID/all/cmd" "$SCRATCH/acl"; echo $?)"
check "ACL enumerates the lowercased OS topic (os/linux)" "$(grep -q "pattern read  luminum/$SID/os/linux/cmd" "$SCRATCH/acl"; echo $?)"
check "ACL enumerates the group topic (grp/$GROUP)" "$(grep -q "pattern read  luminum/$SID/grp/$GROUP/cmd" "$SCRATCH/acl"; echo $?)"
check "ACL grants the server user readwrite over the tree" "$(grep -q "topic readwrite luminum/$SID/#" "$SCRATCH/acl"; echo $?)"

# --- Mosquitto password_file + config ----------------------------------------
mosquitto_passwd -b -c "$SCRATCH/passwd" "$UID_TEST" "$CLIENT_SECRET"
mosquitto_passwd -b "$SCRATCH/passwd" "$SERVER_USER" "$SERVER_SECRET"

cat > "$SCRATCH/mosquitto.conf" <<EOF
listener $PORT 127.0.0.1
cafile $CERTDIR/ca.pem
certfile $CERTDIR/tls.crt
keyfile $CERTDIR/tls.key
password_file $SCRATCH/passwd
acl_file $SCRATCH/acl
max_packet_size 65536
allow_anonymous false
pid_file $SCRATCH/mosquitto.pid
log_dest file $SCRATCH/mosquitto.log
log_type error
log_type warning
log_type notice
log_type debug
EOF
chmod 600 "$SCRATCH/acl" "$SCRATCH/passwd"

# --- start Mosquitto ----------------------------------------------------------
mosquitto -c "$SCRATCH/mosquitto.conf" &
MOSQ_PID=$!
ready=1
for i in $(seq 1 40); do
    if (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null; then
        exec 3>&- 3<&- 2>/dev/null
        ready=0
        break
    fi
    sleep 0.25
done
check "Mosquitto is listening on port $PORT" "$ready" "see $SCRATCH/mosquitto.log"
[ "$ready" -eq 0 ] || exit 1

# --- client home + pre-seeded config DB --------------------------------------
# UID/SID/MQTT* are pre-seeded so the client skips registration and goes
# straight to the MQTT control channel. SRVPUB is the worker's signing key so
# the client accepts the worker's commands. SHOST/SPORT (the bootstrap
# channel) are seeded like a provisioned install carries them: the
# deregistration probe (protocol §4.1) needs them to ask the server what
# happened to the endpoint.
mkdir -p "$HOME_TEST/config"
# CLPPRV/CLPPUB are seeded so the client signs with the key whose public
# half is in AUTH.PUBKEY (the worker verifies its messages, protocol 3.3);
# without them the client would generate a fresh keypair and every one of
# its check-ins, answers, and the LWT would fail verification.
python3 - "$HOME_TEST" "$PORT" "$SRVPUB_B64" "$C42_SEED_B64" "$C42_RAW" <<'EOF'
import sqlite3, sys
home, port, srvpub, clpprv, clppub = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
conn = sqlite3.connect(home + "/config/client.conf.db")
conn.execute("create table if not exists CONFIG (KEY text not null, VALUE text not null)")
for k, v in [
    ("UID", "42"), ("SID", "1"),
    ("MQTTSECRET", "testsecret123"), ("MQTTHOST", "127.0.0.1"), ("MQTTPORT", port),
    ("SHOST", "127.0.0.1"), ("SPORT", "18885"),
    ("GROUPS", "testgrp"), ("SRVPUB", srvpub),
    ("CLPPRV", clpprv), ("CLPPUB", clppub),
]:
    conn.execute("insert into CONFIG (KEY,VALUE) values (?,?)", (k, v))
conn.commit()
EOF
chmod 600 "$HOME_TEST/config/client.conf.db"
cp "$CERTDIR/ca.pem" "$HOME_TEST/config/server.crt"

# A provisioned install also carries the client TLS certificate pair
# (Phase 2). Seed one (P-256, CA-signed, CN bound to the UID): without
# client.crt the client's startup certrenew path would fire and consume
# the one-shot fake bootstrap's single connection before the
# deregistration probe below can use it.
openssl ecparam -name prime256v1 -genkey -noout -out "$HOME_TEST/config/client.key" 2>/dev/null
openssl req -new -key "$HOME_TEST/config/client.key" \
    -subj "/CN=luminum-client-$UID_TEST" -out "$SCRATCH/cl.csr" 2>/dev/null
openssl x509 -req -in "$SCRATCH/cl.csr" -CA "$CERTDIR/ca.pem" -CAkey "$CERTDIR/ca.key" \
    -set_serial 0x0100 -days 30 -out "$HOME_TEST/config/client.crt" 2>/dev/null
chmod 600 "$HOME_TEST/config/client.key" "$HOME_TEST/config/client.crt"

# --- worker driver (runs Luminum::MQTT::worker against the scratch DB) -------
# cmd_timeout is 5s (vs the 120s production default) so the TIMEDOUT check
# below does not have to wait out CMDTIMEOUT.
cat > "$SCRATCH/worker.pl" <<'EOF'
use strict; use warnings;
# Autoflush: stdout is redirected to worker.log, and the log-based checks
# below grep it while the worker is running (block buffering would hold the
# lines back until the buffer filled or the process exited).
$| = 1;
use Luminum::MQTT;
my ($seedfile, $sid, $host, $port, $ca, $user, $secret, $dbname, $dbsock, $cmdtimeout, $depltimeout, $sysdb, $passwdfile, $pidfile) = @ARGV;
open(my $sf, "<", $seedfile) or die "seed: $!"; binmode($sf); read($sf, my $seed, 32); close($sf);
Luminum::MQTT::worker(
    sid => $sid, host => $host, port => $port, ca => $ca,
    user => $user, secret => $secret, seed => $seed,
    dbname => $dbname, dbuser => "root", dbpass => "", dbsock => $dbsock,
    sysdb_name => $sysdb,
    poll_secs => 1,
    cmd_timeout => $cmdtimeout, depl_timeout => $depltimeout,
    passwd_file => $passwdfile, pid_file => $pidfile,
    # The client's inbound ports (docs/p2p.md 2): production reads them
    # from SYSTEM.CONFIG; the test's scratch DB has no SYSTEM database, so
    # the driver passes the fixed protocol values directly.
    iport => 10704, pport => 10464,
    log => sub { print "[worker] $_[0]\n"; },
);
EOF

PERL5LIB="$PERL_LIBS" perl "$SCRATCH/worker.pl" \
    "$CERTDIR/srv.seed" "$SID" 127.0.0.1 "$PORT" "$CERTDIR/ca.pem" \
    "$SERVER_USER" "$SERVER_SECRET" "$DBNAME" "$DBSOCK" 5 30 "$DBNAME" \
    "$SCRATCH/passwd" "$SCRATCH/mosquitto.pid" \
    > "$SCRATCH/worker.log" 2>&1 &
WORKER_PID=$!
sleep 1
check "worker process is alive after startup" "$(kill -0 "$WORKER_PID" 2>/dev/null; echo $?)" "see $SCRATCH/worker.log"

# --- start the client ---------------------------------------------------------
LUMINUM_HOME="$HOME_TEST" LUMINUM_CHECKIN_SECS=2 "$CLIENT_BIN" > "$SCRATCH/client.log" 2>&1 &
CLIENT_PID=$!
sleep 1
check "client process is alive after startup" "$(kill -0 "$CLIENT_PID" 2>/dev/null; echo $?)" "see $SCRATCH/client.log"

# --- check-in updates CLIENTS.STATUS -----------------------------------------
HOSTNAME_OK=1
for i in $(seq 1 40); do
    hn=$(dbq "select HOSTNAME from STATUS where ID=$UID_TEST;")
    [ -n "$hn" ] && [ "$hn" != "sentinel-host" ] && { HOSTNAME_OK=0; break; }
    sleep 0.5
done
check "check-in updated STATUS.HOSTNAME (no longer sentinel)" "$HOSTNAME_OK" "see $SCRATCH/worker.log"
CSTATE=$(dbq "select CSTATE from STATUS where ID=$UID_TEST;")
check "check-in set STATUS.CSTATE=OK" "$([ "$CSTATE" = "OK" ]; echo $?)" "got: $CSTATE"

# --- missing-client sweep (protocol 7.5) -------------------------------------
# The worker ran the sweep at startup against MISSINGAFTER=90: the stale
# offline client (44) is marked missing, the deactivated client (45) and the
# recently-seen client (46) are not, and the live client's check-in cleared
# the MISSING flag it was seeded with.
SWEEP_OK=1
for i in $(seq 1 20); do
    m44=$(dbq "select MISSING from STATUS where ID=44;")
    [ "$m44" = "1" ] && { SWEEP_OK=0; break; }
    sleep 0.5
done
check "sweep: stale offline client marked MISSING" "$SWEEP_OK" "missing: $(dbq "select MISSING from STATUS where ID=44;")"
check "sweep: deactivated client not marked MISSING" $([ "$(dbq "select MISSING from STATUS where ID=45;")" = "0" ]; echo $?) "missing: $(dbq "select MISSING from STATUS where ID=45;")"
check "sweep: recently-seen client not marked MISSING" $([ "$(dbq "select MISSING from STATUS where ID=46;")" = "0" ]; echo $?) "missing: $(dbq "select MISSING from STATUS where ID=46;")"
check "check-in cleared the seeded MISSING flag on the live client" $([ "$(dbq "select MISSING from STATUS where ID=$UID_TEST;")" = "0" ]; echo $?) "missing: $(dbq "select MISSING from STATUS where ID=$UID_TEST;")"

# --- outbox command round trip (per-UID target) ------------------------------
# Insert a PENDING command; the worker publishes it, the client verifies the
# signature and responds, and the worker marks the row ACKED.
QID1=$(python3 -c 'import uuid;print(uuid.uuid4())')
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,QID,STATUS,CREATED) values ($SID,'$UID_TEST','core','queryall','$QID1','PENDING',now());"
ACK1=1
for i in $(seq 1 60); do
    st=$(dbq "select STATUS from COMMANDS where QID='$QID1';")
    [ "$st" = "ACKED" ] && { ACK1=0; break; }
    sleep 0.5
done
check "per-UID outbox command was published and ACKED" "$ACK1" "final status: $(dbq "select STATUS from COMMANDS where QID='$QID1';")"

# --- OS-targeted command (lowercased topic) ----------------------------------
QID2=$(python3 -c 'import uuid;print(uuid.uuid4())')
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,QID,STATUS,CREATED) values ($SID,'os/Linux','core','queryos','$QID2','PENDING',now());"
ACK2=1
for i in $(seq 1 60); do
    st=$(dbq "select STATUS from COMMANDS where QID='$QID2';")
    [ "$st" = "ACKED" ] && { ACK2=0; break; }
    sleep 0.5
done
check "OS-targeted command (os/Linux -> os/linux) was published and ACKED" "$ACK2" "final status: $(dbq "select STATUS from COMMANDS where QID='$QID2';")"

# --- group-targeted command ---------------------------------------------------
QID3=$(python3 -c 'import uuid;print(uuid.uuid4())')
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,QID,STATUS,CREATED) values ($SID,'grp/$GROUP','core','querygrp','$QID3','PENDING',now());"
ACK3=1
for i in $(seq 1 60); do
    st=$(dbq "select STATUS from COMMANDS where QID='$QID3';")
    [ "$st" = "ACKED" ] && { ACK3=0; break; }
    sleep 0.5
done
check "group-targeted command (grp/$GROUP) was published and ACKED" "$ACK3" "final status: $(dbq "select STATUS from COMMANDS where QID='$QID3';")"

# --- query / answer end to end (protocol 6.1, 7.3) -----------------------------
# Two outbox rows: a core/config row with the sensor definition, then the
# core/query row (its QID is the envelope id and data.qid). The worker
# publishes them in ID order; the client applies the definition, runs the
# sensor, and answers with data.qid; the worker ACKs both and stores the
# per-sensor result in QUERYRESULTS.
QCFG=$(python3 -c 'import uuid;print(uuid.uuid4())')
QQRY=$(python3 -c 'import uuid;print(uuid.uuid4())')
CFGDATA='{"sensors":[{"sid":7,"name":"probe","lstype":"shell","lscript":"echo probe-7"}]}'
QRYDATA="{\"qid\":\"$QQRY\",\"sensors\":[{\"sid\":7}]}"
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,STATUS,CREATED) values ($SID,'$UID_TEST','core','config','$CFGDATA','$QCFG','PENDING',now());"
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,STATUS,CREATED) values ($SID,'$UID_TEST','core','query','$QRYDATA','$QQRY','PENDING',now());"
ACKC=1
ACKQ=1
for i in $(seq 1 60); do
    stc=$(dbq "select STATUS from COMMANDS where QID='$QCFG';")
    [ "$stc" = "ACKED" ] && { ACKC=0; }
    stq=$(dbq "select STATUS from COMMANDS where QID='$QQRY';")
    [ "$stq" = "ACKED" ] && { ACKQ=0; }
    [ "$ACKC" -eq 0 ] && [ "$ACKQ" -eq 0 ] && break
    sleep 0.5
done
check "query config command (sensor definitions) was published and ACKED" "$ACKC" "final status: $(dbq "select STATUS from COMMANDS where QID='$QCFG';")"
check "query command was ACKED via the answer's data.qid" "$ACKQ" "final status: $(dbq "select STATUS from COMMANDS where QID='$QQRY';")"
# The mysql client escapes newlines in batch output, so the trailing newline
# of the sensor output is stripped in SQL before comparing.
qout=$(dbq "select concat(STATUS,'|',ifnull(replace(OUTPUT,char(10),''),''),'|',ifnull(ERR,'')) from QUERYRESULTS where QID='$QQRY';")
check "answer result stored in QUERYRESULTS (sensor 7 output)" $([ "$qout" = "OK|probe-7|" ]; echo $?) "got: $qout"

# --- broadcast query: every answering endpoint is stored (protocol 7.3) ------
# A broadcast (TARGET='all') query is answered by every matching endpoint.
# The worker's answer dedup is per (QID, UID), not per QID: the first answer
# ACKs the command, and the other endpoints' answers must still be stored
# (a dedup keyed on QID alone dropped every answer after the first, so a
# broadcast query only ever showed the first responder's result). The live
# client (UID 42) answers its own sensor; a second endpoint (UID 43) is
# simulated with a mosquitto_pub answer published as the server user
# (readwrite over the topic tree).
QCFG2=$(python3 -c 'import uuid;print(uuid.uuid4())')
QQRY2=$(python3 -c 'import uuid;print(uuid.uuid4())')
CFGDATA2='{"sensors":[{"sid":7,"name":"probe","lstype":"shell","lscript":"echo probe-7"}]}'
QRYDATA2="{\"qid\":\"$QQRY2\",\"sensors\":[{\"sid\":7}]}"
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,STATUS,CREATED) values ($SID,'all','core','config','$CFGDATA2','$QCFG2','PENDING',now());"
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,STATUS,CREATED) values ($SID,'all','core','query','$QRYDATA2','$QQRY2','PENDING',now());"
# Wait for the worker to publish the query before the second endpoint
# answers, so the answer lands on a published command inside the answer
# window (cmd_timeout is 5s in this test). The live client (UID 42) answers
# within a couple of seconds, so by the time we observe the command it is
# often already ACKED - both SENT and ACKED mean "published".
S1=1
for i in $(seq 1 40); do
    st=$(dbq "select STATUS from COMMANDS where QID='$QQRY2';")
    case "$st" in
        SENT|ACKED) S1=0; break ;;
    esac
    sleep 0.5
done
check "broadcast query: the query command was published (SENT or ACKED)" "$S1" "final status: $(dbq "select STATUS from COMMANDS where QID='$QQRY2';")"
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "$(signmsg "$CERTDIR/c43.seed" 43 "{\"lumy\":\"core\",\"action\":\"answer\",\"data\":{\"qid\":\"$QQRY2\",\"results\":[{\"sid\":7,\"output\":\"probe-43\"}]}}")"
B1=1
for i in $(seq 1 60); do
    n=$(dbq "select count(*) from QUERYRESULTS where QID='$QQRY2';")
    [ "$n" = "2" ] && { B1=0; break; }
    sleep 0.5
done
check "broadcast query: both endpoints' answers were stored" "$B1" "rows: $(dbq "select count(*) from QUERYRESULTS where QID='$QQRY2';")"
check "broadcast query: each answer carries its own endpoint's output" \
    $([ "$(dbq "select count(distinct ifnull(replace(OUTPUT,char(10),''),'')) from QUERYRESULTS where QID='$QQRY2';")" = "2" ]; echo $?)
check "broadcast query: the command was ACKED" \
    $([ "$(dbq "select STATUS from COMMANDS where QID='$QQRY2';")" = "ACKED" ]; echo $?)
# A redelivered answer from the same endpoint (QoS 1) is dropped (a fresh
# message id per publish - the dedup is per (QID, UID), not per message id).
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "$(signmsg "$CERTDIR/c43.seed" 43 "{\"lumy\":\"core\",\"action\":\"answer\",\"data\":{\"qid\":\"$QQRY2\",\"results\":[{\"sid\":7,\"output\":\"probe-43\"}]}}")"
sleep 2
check "broadcast query: a redelivered answer from the same endpoint is dropped" \
    $([ "$(dbq "select count(*) from QUERYRESULTS where QID='$QQRY2';")" = "2" ]; echo $?)

# --- no-match report (protocol 7.3) -------------------------------------------
# An endpoint on which the query's condition tree evaluates false publishes a
# NO_MATCH answer (data.qid echoed, no results). The worker records it in
# QUERYNOMATCH - one row per (QID, UID) - without storing results and without
# ACKing the command: a no-match is not an answer, so a query no endpoint
# matches stays SENT and times out at its deadline.
QNM=$(python3 -c 'import uuid;print(uuid.uuid4())')
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,STATUS,CREATED) values ($SID,'43','core','query','{\"qid\":\"$QNM\",\"sensors\":[{\"sid\":7}]}','$QNM','PENDING',now());"
# Wait for the worker to publish the query before the endpoint reports, so
# the report lands on a published command inside the answer window
# (cmd_timeout is 5s in this test).
N1=1
for i in $(seq 1 40); do
    st=$(dbq "select STATUS from COMMANDS where QID='$QNM';")
    [ "$st" = "SENT" ] && { N1=0; break; }
    sleep 0.5
done
check "no-match: the query command was published (SENT)" "$N1" "final status: $(dbq "select STATUS from COMMANDS where QID='$QNM';")"
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "$(signmsg "$CERTDIR/c43.seed" 43 "{\"lumy\":\"core\",\"action\":\"answer\",\"status\":\"NO_MATCH\",\"data\":{\"qid\":\"$QNM\"}}")"
N2=1
for i in $(seq 1 60); do
    n=$(dbq "select count(*) from QUERYNOMATCH where QID='$QNM';")
    [ "$n" = "1" ] && { N2=0; break; }
    sleep 0.5
done
check "no-match: recorded in QUERYNOMATCH (one row per QID+UID)" "$N2" "rows: $(dbq "select count(*) from QUERYNOMATCH where QID='$QNM';")"
check "no-match: stored no results" \
    $([ "$(dbq "select count(*) from QUERYRESULTS where QID='$QNM';")" = "0" ]; echo $?)
# The no-match must not have ACKed the command: it is still SENT (or already
# TIMEDOUT if the 5s deadline passed first) - never ACKED.
nst=$(dbq "select STATUS from COMMANDS where QID='$QNM';")
check "no-match: did not ACK the command (SENT or TIMEDOUT, never ACKED)" \
    $([ "$nst" = "SENT" ] || [ "$nst" = "TIMEDOUT" ]; echo $?) "status: $nst"
# A redelivered no-match from the same endpoint (QoS 1) is dropped by the
# unique key.
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "$(signmsg "$CERTDIR/c43.seed" 43 "{\"lumy\":\"core\",\"action\":\"answer\",\"status\":\"NO_MATCH\",\"data\":{\"qid\":\"$QNM\"}}")"
sleep 2
check "no-match: a redelivered no-match from the same endpoint is dropped" \
    $([ "$(dbq "select count(*) from QUERYNOMATCH where QID='$QNM';")" = "1" ]; echo $?)

# --- forged client messages are dropped (protocol 3.3) -------------------------
# The worker verifies each client->server MQTT message's signature against
# the stored PUBKEY for the topic's UID. Three forgeries against a fresh
# query must all be dropped without storing results: an answer signed with
# another client's key (42's key on 43's topic), an answer with no signature
# at all (the pre-hardening wire format), and a correctly signed answer whose
# payload is tampered with after signing. A correctly signed answer (the
# positive control) is stored. The forgeries go out back-to-back so the
# positive control still lands inside the 5s answer window.
QFORGE=$(python3 -c 'import uuid;print(uuid.uuid4())')
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,STATUS,CREATED) values ($SID,'43','core','query','{\"qid\":\"$QFORGE\",\"sensors\":[{\"sid\":7}]}','$QFORGE','PENDING',now());"
F1=1
for i in $(seq 1 40); do
    st=$(dbq "select STATUS from COMMANDS where QID='$QFORGE';")
    [ "$st" = "SENT" ] && { F1=0; break; }
    sleep 0.5
done
check "forged: the query command was published (SENT)" "$F1" "final status: $(dbq "select STATUS from COMMANDS where QID='$QFORGE';")"
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "$(signmsg "$CERTDIR/c42.seed" 43 "{\"lumy\":\"core\",\"action\":\"answer\",\"data\":{\"qid\":\"$QFORGE\",\"results\":[{\"sid\":7,\"output\":\"forged-key\"}]}}")"
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "{\"lumy\":\"core\",\"action\":\"answer\",\"data\":{\"qid\":\"$QFORGE\",\"results\":[{\"sid\":7,\"output\":\"forged-none\"}]}}"
TAMPERED=$(signmsg "$CERTDIR/c43.seed" 43 "{\"lumy\":\"core\",\"action\":\"answer\",\"data\":{\"qid\":\"$QFORGE\",\"results\":[{\"sid\":7,\"output\":\"forged-tamper\"}]}}")
TAMPERED=${TAMPERED/forged-tamper/forged-tampered}
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "$TAMPERED"
sleep 2
check "forged: none of the three forgeries stored a result" \
    $([ "$(dbq "select count(*) from QUERYRESULTS where QID='$QFORGE';")" = "0" ]; echo $?) "rows: $(dbq "select count(*) from QUERYRESULTS where QID='$QFORGE';")"
check "forged: the bad signatures are logged as MSG_AUTH_FAIL" "$(grep -q 'MSG_AUTH_FAIL' "$SCRATCH/worker.log"; echo $?)" "see $SCRATCH/worker.log"
check "forged: the unsigned message drop is logged" "$(grep -q 'without a signature' "$SCRATCH/worker.log"; echo $?)" "see $SCRATCH/worker.log"
mosquitto_pub -h 127.0.0.1 -p "$PORT" --cafile "$CERTDIR/ca.pem" \
    -u "$SERVER_USER" -P "$SERVER_SECRET" \
    -t "luminum/$SID/43/resp" \
    -m "$(signmsg "$CERTDIR/c43.seed" 43 "{\"lumy\":\"core\",\"action\":\"answer\",\"data\":{\"qid\":\"$QFORGE\",\"results\":[{\"sid\":7,\"output\":\"forged-control\"}]}}")"
F2=1
for i in $(seq 1 20); do
    n=$(dbq "select count(*) from QUERYRESULTS where QID='$QFORGE';")
    [ "$n" = "1" ] && { F2=0; break; }
    sleep 0.5
done
check "forged: a correctly signed answer is stored (positive control)" "$F2" "rows: $(dbq "select count(*) from QUERYRESULTS where QID='$QFORGE';")"

# --- query deadline: no answer by the deadline => TIMEDOUT (protocol 7.3) -----
# The worker runs with cmd_timeout=5s. Target 99 has no client, so the query
# gets no answer and must be marked TIMEDOUT (and not republished).
QTMO=$(python3 -c 'import uuid;print(uuid.uuid4())')
dbq "insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,STATUS,CREATED) values ($SID,'99','core','query','{\"qid\":\"$QTMO\",\"sensors\":[{\"sid\":7}]}','$QTMO','PENDING',now());"
TMO=1
for i in $(seq 1 40); do
    st=$(dbq "select STATUS from COMMANDS where QID='$QTMO';")
    [ "$st" = "TIMEDOUT" ] && { TMO=0; break; }
    sleep 0.5
done
check "unanswered query was marked TIMEDOUT at its deadline" "$TMO" "final status: $(dbq "select STATUS from COMMANDS where QID='$QTMO';")"

# --- password_file maintenance (on a spare UID, not the running client) ------
PERL5LIB="$PERL_LIBS" perl -e '
    use strict; use warnings;
    use Luminum::MQTT;
    my ($uid,$secret,$file,$pid) = @ARGV;
    Luminum::MQTT::on_register($uid,$secret,passwd_file=>$file,pid_file=>$pid);
' 43 "sparesecret43" "$SCRATCH/passwd" "$SCRATCH/mosquitto.pid"
check "on_register added the client to the password_file" "$(grep -q '^43:' "$SCRATCH/passwd"; echo $?)"

PERL5LIB="$PERL_LIBS" perl -e '
    use strict; use warnings;
    use Luminum::MQTT;
    my ($uid,$file,$pid) = @ARGV;
    Luminum::MQTT::on_deactivate($uid,passwd_file=>$file,pid_file=>$pid);
' 43 "$SCRATCH/passwd" "$SCRATCH/mosquitto.pid"
check "on_deactivate removed the client from the password_file" "$(! grep -q '^43:' "$SCRATCH/passwd"; echo $?)"

# --- console-queued deregistration (protocol 6.1) ----------------------------
# The console's Deregister action inserts a PENDING DEREGS row; the worker
# removes the endpoint (AUTH + STATUS row deletes + password_file removal +
# broker reload) and marks the row DONE. The scratch database has no DEREGS
# table, so this also exercises the worker's _ensure_schema. UID 47 is a
# spare endpoint (in the password_file, CSTATE OK); the live client (42)
# must be untouched.
dbq "insert into AUTH (ID,NAME,FINGERPRINT,PUBKEY,MQTTSECRET) values (47,'dereg-host','4747474747474747474747474747474747474747474747474747474747474747','dGVzdA==','4747474747474747474747474747474747474747474747474747474747474747');"
dbq "insert into STATUS (ID,HOSTNAME,IPV4,OSPLATFORM,OSRELEASE,CLIENTVER,CSTATE,REGDATE,LASTSEEN) values (47,'dereg-host','127.0.0.1','Linux','6.1','0.0.1','OK',now(),now());"
mosquitto_passwd -b "$SCRATCH/passwd" 47 "deregsecret47"
dbq "insert into DEREGS (UID,REQUESTED,STATUS) values (47,now(),'PENDING');"
DREG=1
for i in $(seq 1 40); do
    st=$(dbq "select STATUS from DEREGS where UID=47;")
    [ "$st" = "DONE" ] && { DREG=0; break; }
    sleep 0.5
done
check "dereg: queued row processed to DONE" "$DREG" "final status: $(dbq "select STATUS from DEREGS where UID=47;") see $SCRATCH/worker.log"
check "dereg: DONE row carries a DONE timestamp" $([ -n "$(dbq "select DONE from DEREGS where UID=47;")" ]; echo $?)
check "dereg: STATUS row removed" $([ -z "$(dbq "select ID from STATUS where ID=47;")" ]; echo $?) "rows: $(dbq "select ID from STATUS where ID=47;")"
check "dereg: AUTH row removed" $([ -z "$(dbq "select ID from AUTH where ID=47;")" ]; echo $?) "rows: $(dbq "select ID from AUTH where ID=47;")"
check "dereg: client removed from the password_file" "$(! grep -q '^47:' "$SCRATCH/passwd"; echo $?)"
check "dereg: the live client was not touched" $([ "$(dbq "select CSTATE from STATUS where ID=$UID_TEST;")" = "OK" ]; echo $?) "cstate: $(dbq "select CSTATE from STATUS where ID=$UID_TEST;")"

# --- LWT: kill the client, expect STATUS.CSTATE=OFFLINE ----------------------
kill -9 "$CLIENT_PID" 2>/dev/null
CLIENT_PID=""
LWT_OK=1
for i in $(seq 1 40); do
    cstate=$(dbq "select CSTATE from STATUS where ID=$UID_TEST;")
    [ "$cstate" = "OFFLINE" ] && { LWT_OK=0; break; }
    sleep 0.5
done
check "offline LWT flipped STATUS.CSTATE to OFFLINE" "$LWT_OK" "final cstate: $(dbq "select CSTATE from STATUS where ID=$UID_TEST;")"

# --- Deregistration probe (protocol §4.1): a client whose credentials were
# --- revoked stops retrying instead of flapping every 30s ------------------
# Simulates a console deregistration of the live client (UID 42): the AUTH
# and STATUS rows are deleted, the secret leaves the password_file, and
# mosquitto reloads. The restarted client's MQTT CONNECT is refused (bad
# credentials); its bootstrap probe gets BAD_SIGNATURE (no AUTH row to
# verify against), so it logs the deregistration verdict once and breaks the
# retry loop instead of reconnecting every 30s.
#
# The probe's bootstrap endpoint is a one-shot fake broker: it answers the
# probe's check-in the way the real broker would for a deleted AUTH record -
# ERR BAD_SIGNATURE, signed with the server key (the client verifies the
# response signature, protocol §3.3).
cat > "$SCRATCH/fakebootstrap.pl" <<'PERL'
use strict;
use warnings;
use IO::Socket::SSL;
use Luminum::Protocol;

my ($port, $cert, $key, $seedfile, $issued, $ready) = @ARGV;
open(my $sf, "<", $seedfile) or die "fake bootstrap: seed: $!\n";
binmode($sf);
read($sf, my $seed, 32);
close($sf);
my $srv = IO::Socket::SSL->new(
    LocalAddr => "127.0.0.1:$port",
    Proto => 'tcp',
    Listen => 1,
    SSL_cert_file => $cert,
    SSL_key_file => $key,
) or die "fake bootstrap: cannot listen: $SSL_ERROR\n";
open(my $rf, ">", $ready) or die "fake bootstrap: ready: $!\n";
close($rf);
my $cs = $srv->accept();
die "fake bootstrap: accept failed\n" unless $cs;
$cs->timeout(10);
my $lenbuf;
my $n = $cs->sysread($lenbuf, 4);
die "fake bootstrap: no frame length\n" unless $n == 4;
my ($len) = unpack("N", $lenbuf);
my $payload = "";
my $got = 0;
while ($got < $len) {
    my $chunk;
    $n = $cs->sysread($chunk, $len - $got);
    last unless $n;
    $payload .= $chunk;
    $got += $n;
}
my ($ok, $req) = Luminum::Protocol::frame_decode($lenbuf . $payload);
die "fake bootstrap: bad request frame\n" unless $ok;
my $resp = Luminum::Protocol::new_envelope(
    src => "server", uid => $req->{uid}, lumy => $req->{lumy},
    action => $req->{action}, status => "ERR");
$resp->{err} = "BAD_SIGNATURE";
Luminum::Protocol::sign_envelope($resp, $seed);
$cs->syswrite(Luminum::Protocol::frame_encode($resp, 64*1024));
$cs->close();
open(my $out, ">", $issued) or die "fake bootstrap: issued: $!\n";
print $out "ACTION=", ($req->{action} // ""), "\n";
print $out "UID=", ($req->{uid} // ""), "\n";
close($out);
PERL
PERL5LIB="$PERL_LIBS" perl "$SCRATCH/fakebootstrap.pl" 18885 \
    "$CERTDIR/tls.crt" "$CERTDIR/tls.key" "$CERTDIR/srv.seed" \
    "$SCRATCH/probe-issued" "$SCRATCH/probe-ready" &
FAKE_PID=$!
for i in $(seq 1 20); do [ -f "$SCRATCH/probe-ready" ] && break; sleep 0.25; done

dbq "delete from AUTH where ID=$UID_TEST;"
dbq "delete from STATUS where ID=$UID_TEST;"
mosquitto_passwd -D "$SCRATCH/passwd" "$UID_TEST"
kill -HUP "$(cat "$SCRATCH/mosquitto.pid")" 2>/dev/null
LUMINUM_HOME="$HOME_TEST" LUMINUM_CHECKIN_SECS=2 "$CLIENT_BIN" >> "$SCRATCH/client.log" 2>&1 &
CLIENT_PID=$!
PROBE_OK=1
for i in $(seq 1 60); do
    grep -q "it has been deregistered" "$SCRATCH/client.log" && { PROBE_OK=0; break; }
    sleep 0.5
done
check "probe: client logged the deregistration verdict" "$PROBE_OK" "see $SCRATCH/client.log"
check "probe: the probe was a check-in under the client's UID" \
    "$(grep -q "ACTION=checkin" "$SCRATCH/probe-issued" 2>/dev/null && grep -q "UID=$UID_TEST" "$SCRATCH/probe-issued" 2>/dev/null; echo $?)" "see $SCRATCH/probe-issued"
check "probe: no generic 'connection refused' retry log" "$(grep -q 'MQTT connection refused' "$SCRATCH/client.log"; test $? -eq 1; echo $?)"
# The old behavior re-attempted the MQTT connect every 30s; span that
# interval and require the log to stay put (the loop is broken, not just
# quiet).
before=$(wc -l < "$SCRATCH/client.log")
sleep 35
after=$(wc -l < "$SCRATCH/client.log")
check "probe: no retry activity across the old 30s interval" $([ "$before" = "$after" ]; echo $?) "log grew $before -> $after lines"
check "probe: the client process is still running (idle)" "$(kill -0 "$CLIENT_PID" 2>/dev/null; echo $?)"
[ -n "$FAKE_PID" ] && kill "$FAKE_PID" 2>/dev/null

echo "------------------------------------------------------------"
if [ "$FAILURES" -gt 0 ]; then
    echo "FAILED: $FAILURES check(s) failed"
    echo "Artifacts left in $SCRATCH for inspection (worker.log, mosquitto.log, client.log)"
    exit 1
fi
echo "All checks passed."
exit 0
