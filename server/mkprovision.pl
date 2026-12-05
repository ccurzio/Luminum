#!/usr/bin/perl -w
#
# Luminum Client Provisioning File Generator
# by Christopher R. Curzio (ccurzio@luminum.net)
#
# Emits the out-of-band provisioning file (config.ini) that ships with a
# client distribution: a single self-contained JSON document carrying
# everything a fresh endpoint needs to register and talk to this server -
# the server host/port, the server key (SKEY), the server's full port map
# (MPORT/LPORT/IPORT/PPORT/DCPORT, protocol 2), the check-in interval
# (CHECKININT, protocol 7.2), and the two trust-anchor certificates (the
# TLS server certificate and the Ed25519 signing certificate, protocol 7.1).
#
# The values are read from this server's own installed state, so the file
# always matches the running server:
#   - config/broker.conf  -> database credentials (DBUSER/DBPASS/DBSOCKET/DBHOST)
#   - SYSTEM.CONFIG       -> SHOST, LPORT, SKEY, SSLCERT, MPORT, IPORT, PPORT,
#                            DCPORT, CHECKININT
#   - <ssldir>/luminum-ca.crt        (the TLS trust anchor; generate mode)
#   - <ssldir>/server.crt            (the anchor in import mode, where no
#                                     in-tree CA exists)
#   - <ssldir>/server-signing.crt    (dirname of SSLCERT)
#
# The port map tells the client how to talk to the server (MPORT MQTT, LPORT
# bootstrap/data, DCPORT direct connect) and what to open on the endpoint
# (IPORT inbound data, PPORT P2P peer); the client stores every value in its
# config and uses them (the heartbeat runs at checkin_secs). The client's
# UID/SID/MQTT credentials and the server signing public key are NOT in this
# file: they are issued in the signed registration response (protocol 7.1),
# so a single provisioning file can be shared by every endpoint that
# registers with this server.
#
# Usage:
#   perl mkprovision.pl            # write config.ini to stdout
#   perl mkprovision.pl --out F    # write to F (0600)
#   perl mkprovision.pl --help
#
# Run as the user that can read the install's config/ and ssl/ (the DB
# credentials and the certificates are 0600/0644 under the install root).

use strict;
use Cwd qw(abs_path);
use FindBin qw($Bin);
use DBI;
use JSON::PP;

# --- arguments ---------------------------------------------------------------
my $out;
my $help = 0;
my @args = @ARGV;
while (@args) {
	my $a = shift @args;
	if ($a eq "--help" || $a eq "-h") { $help = 1; }
	elsif ($a eq "--out") { $out = shift @args; die "ERROR: --out requires a path\n" unless defined $out; }
	elsif ($a =~ /^--out=(.+)$/) { $out = $1; }
	else { die "Unknown option: $a (see --help)\n"; }
}
if ($help) {
	print <<'USAGE';
Luminum Client Provisioning File Generator

Usage: perl mkprovision.pl [--out FILE]

  --out FILE   write the provisioning file to FILE (mode 0600) instead of stdout
  -h, --help   show this help

Reads SHOST/LPORT/SKEY/SSLCERT, the port map (MPORT/LPORT/IPORT/PPORT/
DCPORT), and the check-in interval (CHECKININT) from this server's
SYSTEM.CONFIG, plus the server + signing certificates from the install's
ssl/ directory, and emits a self-contained config.ini (JSON) for client
out-of-band provisioning.
USAGE
	exit 0;
}

# --- install root (same resolution as broker.pl) -----------------------------
my $mgrpath = abs_path($0);
my $mgrname = $mgrpath;
$mgrname =~ s{^(\/.*\/)}{};
$mgrpath =~ s{\/$mgrname}{};

# --- database credentials from broker.conf -----------------------------------
my $brokerconf = "$mgrpath/config/broker.conf";
open(my $bc, "<", $brokerconf) or die "FATAL: cannot read broker configuration: $brokerconf ($!)\n";
my ($dbuser, $dbpass, $dbhost, $dbsock);
while (my $line = <$bc>) {
	next if $line =~ /^#/;
	if ($line =~ /^DBUSER[\s|\t]?+\=[\s|\t]?+(\S+)$/) { $dbuser = $1; }
	elsif ($line =~ /^DBPASS[\s|\t]?+\=[\s|\t]?+(.*)$/) { $dbpass = $1; }
	elsif ($line =~ /^DBHOST[\s|\t]?+\=[\s|\t]?+(\S+)$/) { $dbhost = $1; }
	elsif ($line =~ /^DBSOCKET[\s|\t]?+\=[\s|\t]?+(\S+)$/) { $dbsock = $1; }
}
close($bc);
die "FATAL: no database user in $brokerconf\n" unless defined $dbuser && $dbuser ne "";

my %attr = ( PrintError => 0, RaiseError => 1 );
$attr{mysql_socket} = $dbsock if $dbsock;
$attr{mysql_host}   = $dbhost if $dbhost;

my $dbh = eval { DBI->connect("DBI:mysql:SYSTEM", $dbuser, $dbpass, \%attr) };
die "FATAL: cannot connect to the SYSTEM database: $@\n" unless $dbh;

# --- SYSTEM.CONFIG -----------------------------------------------------------
my %cfg;
my $sth = eval { $dbh->prepare("select CKEY, CVAL from CONFIG") };
die "FATAL: cannot read SYSTEM.CONFIG: $@\n" unless $sth;
$sth->execute();
while (my @row = $sth->fetchrow_array()) { $cfg{$row[0]} = $row[1]; }
$sth->finish();
$dbh->disconnect();

my $shost = $cfg{SHOST};
my $lport = $cfg{LPORT};
my $skey  = $cfg{SKEY};
my $cert  = $cfg{SSLCERT};

die "FATAL: SYSTEM.CONFIG is missing SHOST (run the installer)\n" unless defined $shost && $shost ne "";
die "FATAL: SYSTEM.CONFIG is missing LPORT (run the installer)\n" unless defined $lport && $lport =~ /^\d+$/;
die "FATAL: SYSTEM.CONFIG is missing SKEY (run the installer)\n" unless defined $skey && $skey ne "";
die "FATAL: SYSTEM.CONFIG is missing SSLCERT (run the installer)\n" unless defined $cert && $cert ne "";

# The client's port map (protocol 2): the server listeners the client dials
# (MPORT MQTT, DCPORT direct connect) and the endpoint's inbound listeners
# (IPORT inbound data, PPORT P2P peer). LPORT above is the bootstrap/data
# listener. All five are seeded by the installer; a missing or invalid row
# means an incomplete install, so fail loudly rather than emit a file that
# leaves a client with a wrong port.
for my $k (qw(MPORT IPORT PPORT DCPORT)) {
	my $v = $cfg{$k};
	die "FATAL: SYSTEM.CONFIG is missing $k (run the installer)\n"
		unless defined $v && $v =~ /^([1-9][0-9]{0,3}|[1-5][0-9]{4}|6[0-4][0-9]{3}|65[0-4][0-9]{2}|655[0-2][0-9]|6553[0-5])$/;
}
# The check-in interval (protocol 7.2): CHECKININT is minutes; the client
# heartbeats at this cadence. Default 5 minutes (the installer seed).
my $checkinint = $cfg{CHECKININT};
$checkinint = 5 unless defined $checkinint && $checkinint =~ /^[0-9]+$/ && $checkinint > 0;

# --- certificates ------------------------------------------------------------
my $ssldir = $cert;
$ssldir =~ s{/[^/]+$}{};   # dirname of SSLCERT
my $signcert = "$ssldir/server-signing.crt";
# The client's TLS trust anchor is the server CA (generate mode); import
# mode has no in-tree CA, so the imported certificate is the anchor.
my $anchor = -e "$ssldir/luminum-ca.crt" ? "$ssldir/luminum-ca.crt" : $cert;

sub slurp {
	my ($path) = @_;
	open(my $fh, "<:raw", $path) or die "FATAL: cannot read certificate: $path ($!)\n";
	local $/;
	my $data = <$fh>;
	close($fh);
	return $data;
}

my $server_pem = slurp($anchor);
my $signing_pem = slurp($signcert);
die "FATAL: server certificate is empty: $anchor\n" unless $server_pem =~ /BEGIN CERTIFICATE/;
die "FATAL: server signing certificate is empty: $signcert\n" unless $signing_pem =~ /BEGIN CERTIFICATE/;

# --- emit --------------------------------------------------------------------
my $doc = {
	v => "1.0",
	server => {
		host => $shost,
		port => 0 + $lport,
		key  => $skey,
	},
	# The full port map (protocol 2): how the client talks to the server
	# (mport/lport/dcport) and what it opens on the endpoint (iport/pport).
	# lport duplicates server.port (the bootstrap/data listener) so the map
	# is complete in one place.
	ports => {
		mport  => 0 + $cfg{MPORT},
		lport  => 0 + $lport,
		iport  => 0 + $cfg{IPORT},
		pport  => 0 + $cfg{PPORT},
		dcport => 0 + $cfg{DCPORT},
	},
	# The heartbeat cadence (protocol 7.2): CHECKININT minutes -> seconds.
	checkin_secs => 0 + ($checkinint * 60),
	certificates => {
		server  => $server_pem,
		signing => $signing_pem,
	},
};
my $json = JSON::PP->new->canonical->pretty->allow_nonref->encode($doc);

if (defined $out) {
	open(my $ofh, ">", $out) or die "FATAL: cannot write $out ($!)\n";
	print $ofh $json;
	close($ofh);
	chmod(0600, $out);
	print "Provisioning file written to $out\n";
} else {
	print $json;
}
exit 0;
