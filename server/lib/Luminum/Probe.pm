#
# Luminum::Probe
#
# Endpoint connectivity validation (protocol 2, 8.3, 8.4). When an endpoint
# checks in, the server validates that it is set up completely and properly:
# it must be reachable on every inbound port the server dials it on, and it
# must hold the server-issued TLS certificate that makes those channels work.
#
# The server connects to an endpoint on two inbound ports (protocol 2):
#   - IPORT (10704): the inbound data listener (server->client package
#     delivery, the P2P seed path).
#   - PPORT (10464): the P2P peer listener (the server's seed-path source,
#     and any endpoint's peer channel).
# The other channels (MQTT MPORT, the bootstrap LPORT) are listeners the
# endpoint dials out to, and the local IPC port is endpoint-local, so none of
# them are reachable *from* the server and are not probed here.
#
# A probe is a full mutual-TLS handshake to one of those ports: the server
# presents its own certificate and requires the endpoint's (SSL_VERIFY_PEER),
# exactly as the seed-path push does. A completed handshake therefore proves
# both that the port is reachable (NAT/firewall permitting) and that the
# endpoint holds a valid server-issued certificate - the missing-certificate
# case (an endpoint the server could not certify) fails the handshake, because
# such an endpoint has no acceptor and drops the connection. The probe opens
# the channel and closes it immediately; the endpoint's session handler sees
# the close where it expects a grant frame, logs a harmless line, and returns
# without side effects.
#
package Luminum::Probe;

use strict;
use warnings;

use IO::Socket::INET;
use IO::Socket::SSL qw(SSL_VERIFY_PEER);
use Luminum::Cert;

our $VERSION = "0.0.1";

# The endpoint's inbound ports the server dials (protocol 2) are not
# constants here: the caller passes the port to probe_port, reading IPORT
# and PPORT from SYSTEM.CONFIG (the installer seeds the rows), so a probe
# and a push (Luminum::P2P) always address the same ports.
#
# The probe's connect/handshake bound. A reachable endpoint answers in well
# under a second, so a short bound keeps an unreachable or firewalled port
# from stalling the probe (the probe runs in a forked child, but a wedged
# handshake would still hold the child - and its reap slot - open).
use constant PROBE_TIMEOUT_SECS => 5;

# Probe one of the endpoint's inbound ports: open a mutual-TLS connection and
# report whether the handshake completed. Returns 1 when the port is reachable
# and the endpoint presents a valid server-issued certificate, 0 on any
# failure (unreachable, no certificate, a certificate that does not chain to
# the server's anchor, or a TLS error). $log is an optional coderef($msg).
sub probe_port {
	my ($ip, $port, $sslcert, $sslprvkey, $log) = @_;
	$log ||= sub { };
	return 0 unless defined $ip && length $ip;
	return 0 unless defined $sslcert && defined $sslprvkey && -e $sslcert && -e $sslprvkey;

	# Step 1: plain TCP connect. A refused/unreachable port fails here, which
	# is the "port is not listening" case (the endpoint is down or firewalled).
	my $tcp = IO::Socket::INET->new(
		PeerAddr => "$ip:$port",
		Timeout => PROBE_TIMEOUT_SECS,
	) or do {
		$log->("probe: $ip:$port unreachable ($!)");
		return 0;
	};
	# Step 2: upgrade to a mutual-TLS session. The server presents its own
	# certificate and requires the endpoint's (SSL_VERIFY_PEER), exactly as the
	# seed-path push does. A completed handshake proves the endpoint holds a
	# valid server-issued certificate (an endpoint the server could not
	# certify has no acceptor and the handshake fails).
	my $s = IO::Socket::SSL->new($tcp,
		SSL_cert_file => $sslcert,
		SSL_key_file => $sslprvkey,
		SSL_ca_file => (Luminum::Cert::ca_material($sslcert, $sslprvkey))[0],
		SSL_verify_mode => SSL_VERIFY_PEER,
		# The endpoint is addressed by IP and its certificate carries no SAN
		# for that IP; the channel identity is the certificate chain (the
		# endpoint must present the server-issued certificate), so hostname
		# verification is replaced by the chain check - the same scheme the
		# seed-path push uses (docs/p2p.md 4.4).
		SSL_verifycn_scheme => "none",
		Timeout => PROBE_TIMEOUT_SECS,
	);
	unless ($s) {
		my $err = $! || ($IO::Socket::SSL::SSL_ERROR // "unknown TLS error");
		$log->("probe: $ip:$port TLS handshake failed ($err)");
		close($tcp);
		return 0;
	}
	# The handshake completed: the port is reachable and the endpoint holds a
	# valid certificate. Close and report success.
	close($s);
	return 1;
}

1;
