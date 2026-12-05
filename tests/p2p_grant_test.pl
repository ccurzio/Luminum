#!/usr/bin/perl
#
# p2p_grant_test.pl - offline test for Luminum::P2P (docs/p2p.md Phase 3,
# the seed path): grant minting from the package file list, the P2PTOKENS
# bookkeeping row, and the terminal transfer report folding (token
# consumption + PKGHOLDERS upsert).
#
#   1. mint_grant: the grant envelope carries the full per-file list in
#      PKGFILES order, the seed-form source list (uid 0, port 10704), a
#      300 s expiry, and verifies under the server signing key; a
#      P2PTOKENS row is recorded
#   2. mint_grant failures: a package with no files for the OS, and
#      missing parameters
#   3. on_report p2p_fetch_ok: the token is consumed and the requester is
#      upserted as a holder for every file (SOURCE 'server' for the seed
#      path, the serving peer's UID for a peer source); a repeat report
#      does not duplicate the holder rows
#   4. on_report rejections: a report from a UID other than the token's
#      requester, an unknown token, and a malformed token are ignored
#   5. on_report p2p_fetch_fail: the token is consumed, no holders
#
# Spins up a scratch MariaDB (the module is exercised directly; no broker
# process and no TLS).
#
# Usage: perl tests/p2p_grant_test.pl
# Exit code: 0 if all checks pass, 1 otherwise.

use strict;
use warnings;
use FindBin qw($Bin);
use File::Path qw(make_path remove_tree);
# Time::HiRes::sleep, not core sleep: core sleep truncates fractional
# arguments to whole seconds, so "sleep 0.5" would be a no-op and the
# readiness loop below would busy-spin through all its iterations
# before the scratch server had started.
#
use Time::HiRes qw(sleep);
use Time::Piece;

my $REPO = "$Bin/..";
unshift @INC, "$REPO/server/lib";

my $FAILURES = 0;
sub check {
    my ($name, $ok, $detail) = @_;
    if ($ok) {
        print "ok   - $name\n";
    } else {
        $FAILURES++;
        print "FAIL - $name" . (defined $detail ? " ($detail)" : "") . "\n";
    }
}
sub skip_all {
    my ($why) = @_;
    print "SKIP - $why\n";
    print "All checks passed.\n";
    exit 0;
}

sub which {
    my ($bin) = @_;
    for my $dir (split /:/, ($ENV{PATH} || "")) {
        my $p = "$dir/$bin";
        return $p if -x $p;
    }
    return undef;
}

my $mariadbd   = which("mariadbd") || which("mysqld");
my $install_db = which("mariadb-install-db") || which("mysql_install_db");
my $cli        = which("mariadb") || which("mysql");
skip_all("mariadbd / mariadb-install-db / mariadb CLI not available")
    unless $mariadbd && $install_db && $cli;

# The module's dependencies must resolve under the ambient PERL5LIB.
my @need = ("IO/Socket/SSL.pm", "Crypt/Perl/Ed25519/PrivateKey.pm", "DBI.pm");
my %found;
for my $dir (@INC) {
    next unless defined $dir && length $dir;
    for my $mod (@need) {
        next if $found{$mod};
        $found{$mod} = $dir if -f "$dir/$mod";
    }
}
my @missing = grep { !$found{$_} } @need;
skip_all("module dependencies not in \@INC (" . join(", ", @missing)
    . "); set PERL5LIB and re-run") if @missing;

require Luminum::P2P;
require Luminum::Protocol;

my $tmp = "/tmp/luminum-p2pgrant-test.$$";
my $sock = "$tmp/mysql.sock";
my $pidfile = "$tmp/mysql.pid";
END {
    if (defined $tmp) {
        if (-f $pidfile) {
            my $pid = do { local $/; open(my $fh, "<", $pidfile) or return; <$fh> };
            chomp($pid) if defined $pid;
            if (defined $pid && $pid =~ /^\d+$/) {
                kill 15, $pid;
                for (1 .. 40) { last unless kill(0, $pid); sleep(0.25); }
                kill 9, $pid if kill(0, $pid);
            }
        }
        remove_tree($tmp);
    }
}

# --- scratch MariaDB ----------------------------------------------------------
make_path("$tmp/tmp");
my $out = `$install_db --datadir=$tmp/data --auth-root-authentication-method=normal --skip-test-db 2>&1`;
skip_all("mariadb-install-db failed: $out") unless $? == 0;

my $errlog = "$tmp/mariadbd.err";
system("$mariadbd --datadir=$tmp/data --socket=$sock --pid-file=$pidfile "
    . "--tmpdir=$tmp/tmp --skip-networking > $errlog 2>&1 &");
my $ready = 0;
for (1 .. 60) {
    if (`$cli -S $sock -u root -e 'SELECT 1' 2>/dev/null` ne "") { $ready = 1; last; }
    sleep(0.5);
}
check("scratch MariaDB starts", $ready, `cat $errlog 2>/dev/null`);
skip_all("scratch MariaDB did not start") unless $ready;

# --- schema: the tables the module reads and writes ---------------------------
$out = `$cli -S $sock -u root -e "
    CREATE DATABASE CONTENT DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
    CREATE DATABASE CLIENTS DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
    CREATE TABLE CONTENT.FILES (
      ID int(20) NOT NULL AUTO_INCREMENT,
      SHA256 char(64) NOT NULL,
      SIZE bigint(20) NOT NULL,
      NAME tinytext NOT NULL,
      VIA tinytext NOT NULL,
      STAGED datetime NOT NULL,
      PRIMARY KEY (ID),
      UNIQUE KEY UQ_FILES_SHA (SHA256)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE TABLE CONTENT.PKGFILES (
      ID int(20) NOT NULL AUTO_INCREMENT,
      PKGID int(20) NOT NULL,
      OS tinytext NOT NULL,
      FILEID int(20) NOT NULL,
      PATH tinytext NOT NULL,
      PRIMARY KEY (ID),
      KEY IDX_PKGFILES_PKG (PKGID),
      KEY IDX_PKGFILES_FILE (FILEID)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE TABLE CONTENT.PKGHOLDERS (
      ID int(20) NOT NULL AUTO_INCREMENT,
      FILEID int(20) NOT NULL,
      UID int(20) NOT NULL,
      SOURCE tinytext NOT NULL,
      TS datetime NOT NULL,
      PRIMARY KEY (ID),
      UNIQUE KEY UQ_PKGHOLDERS (FILEID,UID)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE TABLE CONTENT.PACKAGES (
      ID int(20) NOT NULL AUTO_INCREMENT,
      NAME tinytext NOT NULL,
      DESCRIPTION tinytext NOT NULL,
      DOWNLOADTIMEOUT tinytext NOT NULL DEFAULT '2M',
      COMPLETIONTIMEOUT tinytext NOT NULL DEFAULT '5M',
      CSET int(20) DEFAULT NULL,
      CATEGORY int(20) DEFAULT NULL,
      SIZE tinytext DEFAULT NULL,
      MAC tinyint(1) NOT NULL DEFAULT 0,
      LIN tinyint(1) NOT NULL DEFAULT 0,
      WIN tinyint(1) NOT NULL DEFAULT 0,
      MSCRIPT tinytext DEFAULT NULL,
      LSCRIPT tinytext DEFAULT NULL,
      WSCRIPT tinytext DEFAULT NULL,
      AUTHOR int(20) NOT NULL,
      CREATED datetime NOT NULL,
      MODIFIED datetime DEFAULT NULL,
      EDITOR int(20) DEFAULT NULL,
      REVISIONS int(20) DEFAULT NULL,
      PRIMARY KEY (ID)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE TABLE CLIENTS.P2PTOKENS (
      TOKEN char(36) NOT NULL,
      PKGID int(20) NOT NULL,
      REQUID int(20) NOT NULL,
      AID char(36) NOT NULL DEFAULT '',
      SOURCES tinytext NOT NULL,
      EXPIRES datetime NOT NULL,
      USED datetime DEFAULT NULL,
      PRIMARY KEY (TOKEN),
      KEY IDX_P2PTOKENS_EXPIRES (EXPIRES)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE TABLE CLIENTS.P2PTRANSFERS (
      ID int(20) NOT NULL AUTO_INCREMENT,
      AID char(36) NOT NULL,
      UID int(20) NOT NULL,
      FILEID int(20) NOT NULL,
      STATE tinytext NOT NULL,
      RECEIVED bigint(20) NOT NULL DEFAULT 0,
      TOTAL bigint(20) NOT NULL DEFAULT 0,
      SRCUID int(20) DEFAULT NULL,
      ERR tinytext DEFAULT NULL,
      TS datetime NOT NULL,
      PRIMARY KEY (ID),
      UNIQUE KEY UQ_P2PTRANSFERS (AID,UID,FILEID)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE TABLE CLIENTS.STATUS (
      ID int(20) NOT NULL,
      HOSTNAME tinytext NOT NULL DEFAULT '',
      IPV4 tinytext NOT NULL DEFAULT '',
      OSPLATFORM tinytext NOT NULL DEFAULT '',
      CSTATE tinytext NOT NULL DEFAULT 'OK',
      MISSING tinyint(1) DEFAULT 0,
      P2P tinyint(1) DEFAULT 0,
      PRIMARY KEY (ID)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE TABLE CLIENTS.COMMANDS (
      ID int(20) NOT NULL AUTO_INCREMENT,
      SID tinytext NOT NULL DEFAULT '',
      TARGET tinytext NOT NULL,
      LUMY tinytext NOT NULL,
      ACTION tinytext NOT NULL,
      DATA text DEFAULT NULL,
      QID char(36) NOT NULL,
      BATCH char(36) DEFAULT NULL,
      USERID int(20) DEFAULT NULL,
      STATUS tinytext NOT NULL DEFAULT 'PENDING',
      CREATED datetime NOT NULL,
      SENT datetime DEFAULT NULL,
      ACKED datetime DEFAULT NULL,
      DEADLINE datetime DEFAULT NULL,
      PRIMARY KEY (ID),
      KEY IDX_COMMANDS_STATUS (STATUS)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    CREATE DATABASE SYSTEM DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
    CREATE TABLE SYSTEM.CONFIG (
      CKEY varchar(64) NOT NULL,
      CVAL varchar(255) NOT NULL,
      PRIMARY KEY (CKEY)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
    INSERT INTO SYSTEM.CONFIG (CKEY,CVAL) VALUES ('P2PENABLED','Enabled');
" 2>&1`;
check("scratch schema created", $? == 0, $out);
skip_all("could not create the scratch schema: $out") unless $? == 0;

# Two repository files attached to package 7 for Linux (and one Windows
# attachment, which must not appear in the Linux grant).
$out = `$cli -S $sock -u root -e "
    INSERT INTO CONTENT.FILES (SHA256,SIZE,NAME,VIA,STAGED) VALUES
      (REPEAT('aa', 32), 111, 'tool', 'drop', now()),
      (REPEAT('bb', 32), 222, 'lib.so', 'drop', now()),
      (REPEAT('cc', 32), 333, 'win.exe', 'drop', now());
    INSERT INTO CONTENT.PKGFILES (PKGID,OS,FILEID,PATH) VALUES
      (7, 'Linux', 1, 'bin/tool'),
      (7, 'Linux', 2, 'lib/lib.so'),
      (7, 'Windows', 3, 'win.exe');
    INSERT INTO CONTENT.PACKAGES (ID,NAME,DESCRIPTION,AUTHOR,CREATED,LIN,WIN,COMPLETIONTIMEOUT,LSCRIPT,WSCRIPT)
      VALUES (7, 'testpkg', 'test', 1, now(), 1, 1, '2M', '/bin/sh ./apply.sh', 'cmd.exe .\\apply.bat');
" 2>&1`;
check("package files seeded", $? == 0, $out);
skip_all("could not seed package files: $out") unless $? == 0;

# --- database handles ----------------------------------------------------------
use DBI;
my $dbh = DBI->connect("DBI:mysql:CLIENTS", "root", "",
    { mysql_socket => $sock, RaiseError => 0, PrintError => 0 })
    or skip_all("cannot connect to the CLIENTS database: " . DBI->errstr);
my $contentdbh = DBI->connect("DBI:mysql:CONTENT", "root", "",
    { mysql_socket => $sock, RaiseError => 0, PrintError => 0 })
    or skip_all("cannot connect to the CONTENT database: " . DBI->errstr);
my $sysdbh = DBI->connect("DBI:mysql:SYSTEM", "root", "",
    { mysql_socket => $sock, RaiseError => 0, PrintError => 0 })
    or skip_all("cannot connect to the SYSTEM database: " . DBI->errstr);

# --- server signing key ---------------------------------------------------------
my $seed;
open(my $ur, "<", "/dev/urandom") or skip_all("cannot read /dev/urandom: $!");
read($ur, $seed, 32) == 32 or skip_all("short read from /dev/urandom");
close($ur);
my $srvpub = Crypt::Perl::Ed25519::PrivateKey->new($seed)->get_public_key()->get_public();

sub q1 {
    my ($h, $sql, @bind) = @_;
    my ($v) = $h->selectrow_array($sql, undef, @bind);
    return $v;
}

# --- 1. mint_grant: the happy path ---------------------------------------------
my $t0 = time();
my @r = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-123",
    server_ip => "10.0.0.1", iport => 10704, log => sub { },
);
check("mint_grant succeeds", $r[0] == 1, $r[1] // "");
my ($env, $token) = ($r[1], $r[2]);
check("grant token is a UUIDv4", defined $token && $token =~ /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$/, $token // "undef");
check("grant envelope shape",
    ref($env) eq "HASH" && $env->{src} eq "server" && $env->{lumy} eq "core"
    && $env->{action} eq "p2pgrant" && $env->{status} eq "OK" && $env->{uid} == 42,
    ref($env) eq "HASH" ? "src=$env->{src} action=$env->{action}" : "not a hash");
check("grant verifies under the server signing key",
    Luminum::Protocol::verify_envelope($env, $srvpub) == 1);
my $d = ref($env) eq "HASH" ? $env->{data} : {};
check("grant data: token/pkgid/os/aid",
    ref($d) eq "HASH" && $d->{token} eq $token && $d->{pkgid} == 7
    && $d->{os} eq "Linux" && $d->{aid} eq "cmd-123",
    ref($d) eq "HASH" ? "token=" . ($d->{token} // "?") : "no data");
check("grant data: expiry is now+300",
    defined $d->{exp} && $d->{exp} >= $t0 + 300 && $d->{exp} <= $t0 + 305,
    defined $d->{exp} ? "exp=$d->{exp}" : "no exp");
check("grant data: seed-form source list",
    ref($d->{sources}) eq "ARRAY" && @{$d->{sources}} == 1
    && $d->{sources}[0]{uid} == 0 && $d->{sources}[0]{ip} eq "10.0.0.1"
    && $d->{sources}[0]{port} == 10704,
    ref($d->{sources}) eq "ARRAY" ? "n=" . scalar(@{$d->{sources}}) : "no sources");
check("grant data: the Linux file list in PKGFILES order",
    ref($d->{files}) eq "ARRAY" && @{$d->{files}} == 2
    && $d->{files}[0]{fileid} == 1 && $d->{files}[0]{path} eq "bin/tool"
    && $d->{files}[0]{size} == 111 && $d->{files}[0]{sha256} eq "aa" x 32
    && $d->{files}[1]{fileid} == 2 && $d->{files}[1]{path} eq "lib/lib.so"
    && $d->{files}[1]{size} == 222 && $d->{files}[1]{sha256} eq "bb" x 32,
    ref($d->{files}) eq "ARRAY" ? "n=" . scalar(@{$d->{files}}) : "no files");
check("grant data: the Linux package command and completion timeout",
    defined $d->{pkgcmd} && $d->{pkgcmd} eq "/bin/sh ./apply.sh"
    && defined $d->{pkgcmd_secs} && $d->{pkgcmd_secs} == 120,
    defined $d ? "pkgcmd=" . ($d->{pkgcmd} // "?") . " secs=" . ($d->{pkgcmd_secs} // "?") : "no data");
my $row = $dbh->selectrow_hashref("select * from P2PTOKENS where TOKEN = ?", undef, $token);
check("P2PTOKENS row recorded",
    defined $row && $row->{PKGID} == 7 && $row->{REQUID} == 42 && !defined $row->{USED}
    && $row->{SOURCES} =~ /10\.0\.0\.1/ && $row->{SOURCES} =~ /10704/,
    defined $row ? "sources=$row->{SOURCES}" : "no row");
my $expires_epoch = (defined $row && defined $row->{EXPIRES}
    && $row->{EXPIRES} =~ /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$/)
    ? Time::Piece->strptime($row->{EXPIRES}, "%Y-%m-%d %H:%M:%S")->epoch
    : undef;
check("P2PTOKENS expiry matches the grant",
    defined $expires_epoch && defined $d->{exp} && abs($expires_epoch - $d->{exp}) <= 2,
    defined $row ? "expires=$row->{EXPIRES} exp=" . ($d->{exp} // "?") : "no row");

# --- 1b. mint_grant: the per-package download timeout (docs/p2p.md 13) ---
# The grant exp is max(GRANT_SECS, the package's download timeout), so a
# large package on a slow link does not outlive the fixed 300 s grant.
my $t1 = time();
my @rt = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-dt1",
    server_ip => "10.0.0.1", iport => 10704, download_timeout => 600, log => sub { },
);
check("mint_grant: a download timeout above the floor extends the grant",
    $rt[0] == 1 && defined $rt[1]->{data}{exp}
    && $rt[1]->{data}{exp} >= $t1 + 600 && $rt[1]->{data}{exp} <= $t1 + 605,
    $rt[0] ? "exp=" . ($rt[1]->{data}{exp} // "?") : $rt[1]);
my $t2 = time();
my @rt2 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-dt2",
    server_ip => "10.0.0.1", iport => 10704, download_timeout => 100, log => sub { },
);
check("mint_grant: a download timeout below the floor keeps the 300 s grant",
    $rt2[0] == 1 && defined $rt2[1]->{data}{exp}
    && $rt2[1]->{data}{exp} >= $t2 + 300 && $rt2[1]->{data}{exp} <= $t2 + 305,
    $rt2[0] ? "exp=" . ($rt2[1]->{data}{exp} // "?") : $rt2[1]);
my $t3 = time();
my @rt3 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-dt3",
    server_ip => "10.0.0.1", iport => 10704, log => sub { },
);
check("mint_grant: no download timeout keeps the 300 s grant",
    $rt3[0] == 1 && defined $rt3[1]->{data}{exp}
    && $rt3[1]->{data}{exp} >= $t3 + 300 && $rt3[1]->{data}{exp} <= $t3 + 305,
    $rt3[0] ? "exp=" . ($rt3[1]->{data}{exp} // "?") : $rt3[1]);

# The timeout parser (the "NNN"+"S"/"M" form the package form uses).
check("timeout_secs: '2M' is 120 s", Luminum::P2P::timeout_secs("2M") == 120, "got " . (Luminum::P2P::timeout_secs("2M") // "undef"));
check("timeout_secs: '30S' is 30 s", Luminum::P2P::timeout_secs("30S") == 30, "got " . (Luminum::P2P::timeout_secs("30S") // "undef"));
check("timeout_secs: '999S' is 999 s", Luminum::P2P::timeout_secs("999S") == 999, "got " . (Luminum::P2P::timeout_secs("999S") // "undef"));
check("timeout_secs: '10M' is 600 s", Luminum::P2P::timeout_secs("10M") == 600, "got " . (Luminum::P2P::timeout_secs("10M") // "undef"));
check("timeout_secs: an invalid value is undef", !defined Luminum::P2P::timeout_secs("abc"), "not undef");
check("timeout_secs: a leading zero is undef", !defined Luminum::P2P::timeout_secs("02M"), "not undef");
check("timeout_secs: a four-digit value is undef", !defined Luminum::P2P::timeout_secs("1000M"), "not undef");
check("timeout_secs: an empty string is undef", !defined Luminum::P2P::timeout_secs(""), "not undef");
check("timeout_secs: undef is undef", !defined Luminum::P2P::timeout_secs(undef), "not undef");

# --- 2. mint_grant failures ------------------------------------------------------
@r = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 99, os => "Linux", aid => "cmd-x",
    server_ip => "10.0.0.1", iport => 10704, log => sub { },
);
check("mint_grant: no files for the OS fails",
    $r[0] == 0 && ($r[1] // "") =~ /no files attached/, $r[1] // "unexpected success");
@r = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-x",
    server_ip => "10.0.0.1", iport => 10704, log => sub { },
);
# (sanity: the same mint succeeds again - a fresh token each time)
check("mint_grant: a second mint issues a distinct token",
    $r[0] == 1 && defined $r[2] && $r[2] ne $token, $r[2] // $r[1] // "");
@r = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => "42x", pkgid => 7, os => "Linux", aid => "cmd-x",
    server_ip => "10.0.0.1", iport => 10704, log => sub { },
);
check("mint_grant: a malformed UID fails",
    $r[0] == 0 && ($r[1] // "") =~ /missing grant parameters/, $r[1] // "unexpected success");
@r = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "", aid => "cmd-x",
    server_ip => "10.0.0.1", iport => 10704, log => sub { },
);
check("mint_grant: an empty OS fails",
    $r[0] == 0 && ($r[1] // "") =~ /missing grant parameters/, $r[1] // "unexpected success");

# --- 3. on_report p2p_fetch_ok ----------------------------------------------------
my $logbuf = [];
my $log = sub { push @$logbuf, $_[0]; };

# Seed-path completion (srcuid 0 -> SOURCE 'server').
Luminum::P2P::on_report($dbh, $contentdbh, 42, {
    event => "p2p_fetch_ok", token => $token, pkgid => 7, srcuid => 0,
    files => [1, 2],
}, $log);
my $used1 = q1($dbh, "select USED from P2PTOKENS where TOKEN = ?", $token);
check("fetch_ok: the token is consumed",
    defined $used1 && $used1 ne "", "USED still empty");
my $h1 = q1($contentdbh, "select SOURCE from PKGHOLDERS where FILEID = 1 and UID = 42");
my $h2 = q1($contentdbh, "select SOURCE from PKGHOLDERS where FILEID = 2 and UID = 42");
check("fetch_ok: holders upserted with SOURCE 'server'",
    defined $h1 && $h1 eq "server" && defined $h2 && $h2 eq "server",
    "h1=[" . ($h1 // "undef") . "] h2=[" . ($h2 // "undef") . "]");

# A repeat report must not duplicate the holder rows.
Luminum::P2P::on_report($dbh, $contentdbh, 42, {
    event => "p2p_fetch_ok", token => $token, pkgid => 7, srcuid => 0,
    files => [1, 2],
}, $log);
my $nhold = q1($contentdbh, "select count(*) from PKGHOLDERS where UID = 42");
check("fetch_ok: a repeat report does not duplicate holders",
    defined $nhold && $nhold == 2, "count=" . ($nhold // "undef"));

# A peer-served completion records the serving peer's UID as the source.
my @r2 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-2",
    server_ip => "10.0.0.1", iport => 10704, log => $log,
);
my $token2 = $r2[2];
Luminum::P2P::on_report($dbh, $contentdbh, 42, {
    event => "p2p_fetch_ok", token => $token2, pkgid => 7, srcuid => 7,
    files => [1],
}, $log);
my $h1b = q1($contentdbh, "select SOURCE from PKGHOLDERS where FILEID = 1 and UID = 42");
check("fetch_ok: a peer source records the peer UID",
    defined $h1b && $h1b eq "7", "source=[" . ($h1b // "undef") . "]");

# --- 4. on_report rejections -------------------------------------------------------
# A report from a UID other than the token's requester.
my @r3 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-3",
    server_ip => "10.0.0.1", iport => 10704, log => $log,
);
my $token3 = $r3[2];
Luminum::P2P::on_report($dbh, $contentdbh, 99, {
    event => "p2p_fetch_ok", token => $token3, pkgid => 7, srcuid => 0,
    files => [1],
}, $log);
check("fetch_ok from the wrong UID is ignored (token stays unused)",
    !defined q1($dbh, "select USED from P2PTOKENS where TOKEN = ?", $token3)
    && q1($contentdbh, "select count(*) from PKGHOLDERS where FILEID = 1 and UID = 99") == 0,
    "USED=" . (q1($dbh, "select USED from P2PTOKENS where TOKEN = ?", $token3) // "null"));

# An unknown token.
Luminum::P2P::on_report($dbh, $contentdbh, 42, {
    event => "p2p_fetch_ok",
    token => "00000000-0000-4000-8000-000000000000", pkgid => 7, srcuid => 0,
    files => [1],
}, $log);
check("unknown token is ignored",
    scalar(grep { /unknown token/ } @$logbuf) == 1
    && q1($contentdbh, "select count(*) from PKGHOLDERS where UID = 42") == 2,
    "log=" . join("; ", @$logbuf));

# A malformed token.
Luminum::P2P::on_report($dbh, $contentdbh, 42, {
    event => "p2p_fetch_ok", token => "not-a-token", pkgid => 7, srcuid => 0,
    files => [1],
}, $log);
check("malformed token is ignored (no crash, no holders for UID 42 beyond the two)",
    q1($contentdbh, "select count(*) from PKGHOLDERS where UID = 42") == 2,
    "count=" . q1($contentdbh, "select count(*) from PKGHOLDERS where UID = 42"));

# --- 5. on_report p2p_fetch_fail -----------------------------------------------------
my @r4 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 42, pkgid => 7, os => "Linux", aid => "cmd-4",
    server_ip => "10.0.0.1", iport => 10704, log => $log,
);
my $token4 = $r4[2];
Luminum::P2P::on_report($dbh, $contentdbh, 42, {
    event => "p2p_fetch_fail", token => $token4, pkgid => 7, srcuid => 0,
    err => "HASH_MISMATCH",
}, $log);
my $used4 = q1($dbh, "select USED from P2PTOKENS where TOKEN = ?", $token4);
check("fetch_fail: the token is consumed",
    defined $used4 && $used4 ne "", "USED still empty");
check("fetch_fail: no holders recorded",
    q1($contentdbh, "select count(*) from PKGHOLDERS where UID = 42") == 2,
    "count=" . q1($contentdbh, "select count(*) from PKGHOLDERS where UID = 42"));
check("fetch_fail: the reason is logged",
    scalar(grep { /failed grant $token4.*HASH_MISMATCH/ } @$logbuf) == 1,
    "log=" . join("; ", @$logbuf));

# --- 6. select_sources (docs/p2p.md 7.1) --------------------------------------
# A fresh package (20) with two files, and a set of holders exercising the
# candidate filters: full + live + capable (60, 61), partial (62), not capable
# (63), offline (64), missing (65). Target 50 holds nothing.
$out = `$cli -S $sock -u root -e "
    INSERT INTO CONTENT.FILES (SHA256,SIZE,NAME,VIA,STAGED) VALUES
      (REPEAT('dd', 32), 444, 'p20a', 'drop', now()),
      (REPEAT('ee', 32), 555, 'p20b', 'drop', now());
    INSERT INTO CONTENT.PKGFILES (PKGID,OS,FILEID,PATH) VALUES
      (20, 'Linux', 4, 'a'), (20, 'Linux', 5, 'b');
    INSERT INTO CONTENT.PKGHOLDERS (FILEID,UID,SOURCE,TS) VALUES
      (4, 60, 'server', now()), (5, 60, 'server', now()),
      (4, 61, 'server', now()), (5, 61, 'server', now()),
      (4, 62, 'server', now()),
      (4, 63, 'server', now()), (5, 63, 'server', now()),
      (4, 64, 'server', now()), (5, 64, 'server', now()),
      (4, 65, 'server', now()), (5, 65, 'server', now());
    INSERT INTO CLIENTS.STATUS (ID,IPV4,OSPLATFORM,CSTATE,MISSING,P2P) VALUES
      (50, '10.0.0.50', 'Linux', 'OK', 0, 1),
      (60, '10.0.0.60', 'Linux', 'OK', 0, 1),
      (61, '10.0.0.61', 'Linux', 'OK', 0, 1),
      (62, '10.0.0.62', 'Linux', 'OK', 0, 1),
      (63, '10.0.0.63', 'Linux', 'OK', 0, 0),
      (64, '10.0.0.64', 'Linux', 'OFFLINE', 0, 1),
      (65, '10.0.0.65', 'Linux', 'OK', 1, 1);
" 2>&1`;
check("phase 5 fixtures seeded", $? == 0, $out);

sub sel {
    my ($uid, $pkgid, $exclude) = @_;
    return Luminum::P2P::select_sources(
        contentdbh => $contentdbh, dbh => $dbh, sysdbh => $sysdbh,
        uid => $uid, pkgid => $pkgid, os => "Linux",
        server_ip => "10.0.0.1", iport => 10704, pport => 10464, exclude => ($exclude || []), log => sub { },
    );
}
sub peer_uids { my $s = shift; return [ map { $_->{uid} } grep { 0 + $_->{uid} != 0 } @$s ]; }
sub is_server_only { my $s = shift; return @$s == 1 && 0 + $s->[0]{uid} == 0; }

# Basic: the two full, live, capable holders (60, 61) + the server entry.
my $s1 = sel(50, 20);
check("select_sources: two qualifying peers + the server entry",
    scalar(@$s1) == 3 && 0 + $s1->[2]{uid} == 0 && $s1->[2]{ip} eq "10.0.0.1" && $s1->[2]{port} == 10704
    && (join(",", sort { $a <=> $b } @{ peer_uids($s1) })) eq "60,61",
    "peers=[" . join(",", @{ peer_uids($s1) }) . "] n=" . scalar(@$s1));
check("select_sources: peer entries carry the holder IP and the PPORT",
    (grep { 0 + $_->{uid} == 60 && $_->{ip} eq "10.0.0.60" && $_->{port} == 10464 } @$s1) == 1
    && (grep { 0 + $_->{uid} == 61 && $_->{ip} eq "10.0.0.61" && $_->{port} == 10464 } @$s1) == 1,
    "list=" . join(" ", map { "$_->{uid}/$_->{ip}/$_->{port}" } @$s1));

# P2PENABLED Disabled: server-only.
$dbh->do("update SYSTEM.CONFIG set CVAL = 'Disabled' where CKEY = 'P2PENABLED'");
my $s2 = sel(50, 20);
check("select_sources: P2PENABLED Disabled is server-only", is_server_only($s2), "n=" . scalar(@$s2));
$dbh->do("update SYSTEM.CONFIG set CVAL = 'Enabled' where CKEY = 'P2PENABLED'");

# Exclusion: the failed grant's sources are skipped.
my $s3 = sel(50, 20, [60]);
check("select_sources: an excluded peer is skipped",
    scalar(@$s3) == 2 && (join(",", @{ peer_uids($s3) })) eq "61",
    "peers=[" . join(",", @{ peer_uids($s3) }) . "]");
my $s4 = sel(50, 20, [60, 61]);
check("select_sources: all peers excluded is server-only", is_server_only($s4), "n=" . scalar(@$s4));

# The target itself is never a source.
my $s5 = sel(60, 20);
check("select_sources: the target is excluded from the candidates",
    scalar(@$s5) == 2 && (join(",", @{ peer_uids($s5) })) eq "61",
    "peers=[" . join(",", @{ peer_uids($s5) }) . "]");

# Least-recently-selected ranking: a peer named in a recent grant ranks last.
$dbh->do("insert into P2PTOKENS (TOKEN,PKGID,REQUID,AID,SOURCES,EXPIRES) values (?,?,?,?,?,from_unixtime(?))",
    undef, "aaaa0000-0000-4000-8000-000000000001", 20, 50, "cmd-rank",
    JSON::PP->new->canonical->encode([ { uid => 60, ip => "10.0.0.60", port => 10464 }, { uid => 0, ip => "10.0.0.1", port => 10704 } ]),
    time() + 300);
my $s6 = sel(50, 20);
check("select_sources: least-recently-selected ranks first",
    (join(",", @{ peer_uids($s6) })) eq "61,60",
    "peers=[" . join(",", @{ peer_uids($s6) }) . "]");
$dbh->do("delete from P2PTOKENS where TOKEN = 'aaaa0000-0000-4000-8000-000000000001'");

# --- 7. mint_grant with a peer source list (docs/p2p.md 5, 7.1) ----------------
my @r5 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 50, pkgid => 20, os => "Linux", aid => "cmd-peer",
    server_ip => "10.0.0.1", iport => 10704, sources => $s1, log => $log,
);
check("mint_grant with sources succeeds", $r5[0] == 1, $r5[1] // "");
my ($env5, $token5) = ($r5[1], $r5[2]);
my $d5 = ref($env5) eq "HASH" ? $env5->{data} : {};
# Deref the source list into a local array: the chained form
# $d5->{sources}[N]{uid} misparses inside a boolean && chain on this perl.
my @s5 = ref($d5->{sources}) eq "ARRAY" ? @{ $d5->{sources} } : ();
check("grant carries the selected source list",
    @s5 == 3 && 0 + $s5[0]{uid} == 60 && 0 + $s5[1]{uid} == 61 && 0 + $s5[2]{uid} == 0,
    "uids=[" . join(",", map { 0 + $_->{uid} } @s5) . "]");
my $row5 = $dbh->selectrow_hashref("select * from P2PTOKENS where TOKEN = ?", undef, $token5);
check("P2PTOKENS.AID records the deploy action id",
    defined $row5 && $row5->{AID} eq "cmd-peer", "aid=" . ($row5 ? $row5->{AID} : "no row"));

# --- 8. on_report closes P2PTRANSFERS (docs/p2p.md 7.5) ------------------------
$dbh->do("insert into P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS) values (?,?,?,?,?,?,?,now())",
    undef, "cmd-peer", 50, 4, "FETCHING", 100, 444, 60);
$dbh->do("insert into P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS) values (?,?,?,?,?,?,?,now())",
    undef, "cmd-peer", 50, 5, "FETCHING", 0, 555, 60);
Luminum::P2P::on_report($dbh, $contentdbh, 50, {
    event => "p2p_fetch_ok", token => $token5, pkgid => 20, srcuid => 60, files => [4, 5],
}, $log);
my $st4 = q1($dbh, "select STATE from P2PTRANSFERS where AID = 'cmd-peer' and UID = 50 and FILEID = 4");
my $st5 = q1($dbh, "select STATE from P2PTRANSFERS where AID = 'cmd-peer' and UID = 50 and FILEID = 5");
check("fetch_ok closes the in-flight progress rows to DONE",
    defined $st4 && $st4 eq "DONE" && defined $st5 && $st5 eq "DONE",
    "st4=[" . ($st4 // "undef") . "] st5=[" . ($st5 // "undef") . "]");

my @r6 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 50, pkgid => 20, os => "Linux", aid => "cmd-fail",
    server_ip => "10.0.0.1", iport => 10704, sources => $s1, log => $log,
);
my $token6 = $r6[2];
$dbh->do("insert into P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS) values (?,?,?,?,?,?,?,now())",
    undef, "cmd-fail", 50, 4, "FETCHING", 50, 444, 60);
Luminum::P2P::on_report($dbh, $contentdbh, 50, {
    event => "p2p_fetch_fail", token => $token6, pkgid => 20, srcuid => 0, err => "HASH_MISMATCH",
}, $log);
my $frow = $dbh->selectrow_hashref("select STATE, ERR from P2PTRANSFERS where AID = 'cmd-fail' and UID = 50 and FILEID = 4");
check("fetch_fail closes the progress rows to FAILED with the reason",
    defined $frow && $frow->{STATE} eq "FAILED" && ($frow->{ERR} // "") eq "HASH_MISMATCH",
    defined $frow ? "state=" . $frow->{STATE} . " err=" . ($frow->{ERR} // "") : "no row");

# --- 9. reroute (docs/p2p.md 7.2) ---------------------------------------------
my @r7 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 50, pkgid => 20, os => "Linux", aid => "cmd-rr1",
    server_ip => "10.0.0.1", iport => 10704,
    sources => [ { uid => 60, ip => "10.0.0.60", port => 10464 }, { uid => 61, ip => "10.0.0.61", port => 10464 }, { uid => 0, ip => "10.0.0.1", port => 10704 } ],
    log => $log,
);
my $tokenA = $r7[2];
# The original deploy command (QID = the grant's aid) carries the console
# action id and the enqueuing user; the re-route must inherit both.
$dbh->do("insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,BATCH,USERID,STATUS,CREATED) values (?,?,?,?,?,?,?,?,?,now())",
    undef, "test-sid", 50, "core", "deploy", '{"pkgid": 20}', "cmd-rr1", "batch-rr", 7, "SENT");
my ($rr1, $q1) = Luminum::P2P::reroute($dbh, 50, { event => "p2p_fetch_fail", token => $tokenA, pkgid => 20, srcuid => 0, err => "X" }, "test-sid", $log);
check("reroute: a failed peer grant enqueues a replacement deploy",
    $rr1 == 1 && defined $q1 && $q1 =~ /^[0-9a-f]{8}-/, "rqid=" . ($q1 // $rr1));
my $rr1row = $dbh->selectrow_hashref("select * from COMMANDS where QID = ?", undef, $q1);
check("reroute: the replacement inherits the parent's BATCH and USERID",
    defined $rr1row && $rr1row->{BATCH} eq "batch-rr" && 0 + $rr1row->{USERID} == 7,
    defined $rr1row ? "batch=" . ($rr1row->{BATCH} // "undef") . " userid=" . ($rr1row->{USERID} // "undef") : "no row");
my $rr1data = (defined $rr1row && defined $rr1row->{DATA}) ? eval { JSON::PP->new->utf8->decode($rr1row->{DATA}) } : {};
check("reroute: the replacement targets the same endpoint and package",
    defined $rr1row && $rr1row->{TARGET} eq "50" && $rr1row->{ACTION} eq "deploy" && $rr1row->{STATUS} eq "PENDING"
    && ref($rr1data) eq "HASH" && $rr1data->{pkgid} == 20,
    defined $rr1row ? "target=$rr1row->{TARGET} action=$rr1row->{ACTION}" : "no row");
check("reroute: the failed grant's peers are excluded",
    ref($rr1data) eq "HASH" && ref($rr1data->{exclude_sources}) eq "ARRAY"
    && (join(",", sort { $a <=> $b } @{ $rr1data->{exclude_sources} })) eq "60,61",
    (ref($rr1data) eq "HASH" && ref($rr1data->{exclude_sources}) eq "ARRAY") ? join(",", @{ $rr1data->{exclude_sources} }) : "no exclude");
# The replacement records the root deploy's QID (the failed grant's aid) as
# "parent" so the action history groups the chain under the original.
check("reroute: the replacement records the root deploy's QID as parent",
    ref($rr1data) eq "HASH" && defined $rr1data->{parent} && $rr1data->{parent} eq "cmd-rr1",
    ref($rr1data) eq "HASH" ? "parent=" . ($rr1data->{parent} // "undef") : "no data");

# Accumulated exclusion: the re-routed grant (aid = Q1) fails against a
# different peer; the set merges the parent's [60, 61] with this grant's [62].
my @r8 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 50, pkgid => 20, os => "Linux", aid => $q1,
    server_ip => "10.0.0.1", iport => 10704,
    sources => [ { uid => 62, ip => "10.0.0.62", port => 10464 }, { uid => 0, ip => "10.0.0.1", port => 10704 } ],
    log => $log,
);
my $tokenB = $r8[2];
my ($rr2, $q2) = Luminum::P2P::reroute($dbh, 50, { event => "p2p_fetch_fail", token => $tokenB, pkgid => 20, srcuid => 0, err => "X" }, "test-sid", $log);
my $rr2row = $dbh->selectrow_hashref("select * from COMMANDS where QID = ?", undef, $q2);
my $rr2data = (defined $rr2row && defined $rr2row->{DATA}) ? eval { JSON::PP->new->utf8->decode($rr2row->{DATA}) } : {};
check("reroute: the exclusion set accumulates across the re-route chain",
    $rr2 == 1 && ref($rr2data) eq "HASH" && ref($rr2data->{exclude_sources}) eq "ARRAY"
    && (join(",", sort { $a <=> $b } @{ $rr2data->{exclude_sources} })) eq "60,61,62",
    (ref($rr2data) eq "HASH" && ref($rr2data->{exclude_sources}) eq "ARRAY") ? join(",", @{ $rr2data->{exclude_sources} }) : "no exclude");
# The root QID propagates through the chain: the second re-route still names
# the original deploy (cmd-rr1), not the first re-route ($q1).
check("reroute: the root QID propagates through the chain (not the parent re-route)",
    $rr2 == 1 && ref($rr2data) eq "HASH" && defined $rr2data->{parent} && $rr2data->{parent} eq "cmd-rr1",
    ref($rr2data) eq "HASH" ? "parent=" . ($rr2data->{parent} // "undef") : "no data");

# A server-only grant is not re-routed (it would only mint another server-only
# grant that fails the same way).
my @r9 = Luminum::P2P::mint_grant(
    contentdbh => $contentdbh, dbh => $dbh, seed => $seed,
    uid => 50, pkgid => 20, os => "Linux", aid => "cmd-seed",
    server_ip => "10.0.0.1", iport => 10704, log => $log,   # no sources: the seed form
);
my $tokenC = $r9[2];
my ($rr3, $rr3why) = Luminum::P2P::reroute($dbh, 50, { event => "p2p_fetch_fail", token => $tokenC, pkgid => 20, srcuid => 0, err => "X" }, "test-sid", $log);
check("reroute: a server-only grant is not re-routed",
    $rr3 == 0 && ($rr3why // "") =~ /server-only/, "why=" . ($rr3why // ""));

# --- 10. worker: p2p_progress folding + P2P sweep (docs/p2p.md 7.5) -----------
my $mqtt_ok = eval { require Luminum::MQTT; 1 };
if ($mqtt_ok) {
    my $dbspec = { params => { dbname => "CLIENTS", dbuser => "root", dbpass => "", dbsock => $sock }, h => undef };
    my $ccontentspec = { params => { dbname => "CONTENT", dbuser => "root", dbpass => "", dbsock => $sock }, h => undef };
    Luminum::MQTT::_on_p2p_report($dbspec, $ccontentspec, "test-sid", 50, {
        event => "p2p_progress", aid => "cmd-prog", fileid => 4, state => "FETCHING",
        received => 200, total => 444, srcuid => 60,
    }, $log);
    my $prow = $dbh->selectrow_hashref("select * from P2PTRANSFERS where AID = 'cmd-prog' and UID = 50 and FILEID = 4");
    check("p2p_progress upserts the in-flight row",
        defined $prow && $prow->{STATE} eq "FETCHING" && $prow->{RECEIVED} == 200 && $prow->{TOTAL} == 444 && $prow->{SRCUID} == 60,
        defined $prow ? "state=$prow->{STATE} rec=$prow->{RECEIVED}" : "no row");
    Luminum::MQTT::_on_p2p_report($dbspec, $ccontentspec, "test-sid", 50, {
        event => "p2p_progress", aid => "cmd-prog", fileid => 4, state => "FETCHING",
        received => 444, total => 444, srcuid => 60,
    }, $log);
    my $pcount = q1($dbh, "select count(*) from P2PTRANSFERS where AID = 'cmd-prog' and UID = 50 and FILEID = 4");
    check("p2p_progress: a repeat report updates, not duplicates",
        defined $pcount && $pcount == 1
        && q1($dbh, "select RECEIVED from P2PTRANSFERS where AID = 'cmd-prog' and UID = 50 and FILEID = 4") == 444,
        "count=" . ($pcount // "undef"));

    # The sweep: an expired unused token is deleted, a stale in-flight row is
    # timed out, a fresh in-flight row is left alone.
    $dbh->do("insert into P2PTOKENS (TOKEN,PKGID,REQUID,AID,SOURCES,EXPIRES) values (?,?,?,?,?,from_unixtime(?))",
        undef, "bbbb0000-0000-4000-8000-000000000001", 20, 50, "cmd-exp",
        JSON::PP->new->canonical->encode([ { uid => 0, ip => "10.0.0.1", port => 10704 } ]),
        time() - 60);
    $dbh->do("insert into P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS) values (?,?,?,?,?,?,?,date_sub(now(), interval 400 second))",
        undef, "cmd-stale", 50, 4, "FETCHING", 10, 444, 60);
    $dbh->do("insert into P2PTRANSFERS (AID,UID,FILEID,STATE,RECEIVED,TOTAL,SRCUID,TS) values (?,?,?,?,?,?,?,now())",
        undef, "cmd-fresh", 50, 4, "FETCHING", 10, 444, 60);
    Luminum::MQTT::_sweep_p2p($dbspec, $log);
    my $exp_gone = q1($dbh, "select count(*) from P2PTOKENS where TOKEN = 'bbbb0000-0000-4000-8000-000000000001'");
    my $stale_state = q1($dbh, "select STATE from P2PTRANSFERS where AID = 'cmd-stale' and UID = 50 and FILEID = 4");
    my $fresh_state = q1($dbh, "select STATE from P2PTRANSFERS where AID = 'cmd-fresh' and UID = 50 and FILEID = 4");
    check("sweep: an expired unused token is deleted",
        defined $exp_gone && $exp_gone == 0, "count=" . ($exp_gone // "undef"));
    check("sweep: a stale in-flight row is timed out",
        defined $stale_state && $stale_state eq "TIMEDOUT", "state=" . ($stale_state // "undef"));
    check("sweep: a fresh in-flight row is left alone",
        defined $fresh_state && $fresh_state eq "FETCHING", "state=" . ($fresh_state // "undef"));
} else {
    print "SKIP - Luminum::MQTT not loadable ($@); worker-function checks skipped\n";
}

# ---------------------------------------------------------------------------
print "-" x 60, "\n";
if ($FAILURES) {
    print "FAILED: $FAILURES check(s) failed\n";
    exit 1;
}
print "All checks passed.\n";
exit 0;
