#
# Luminum::P2P
#
# Server-side P2P file distribution (docs/p2p.md). Phase 3 is the seed
# path: the broker mints a server-only transfer grant for a deploy
# command, pushes the package files to the target over the client's
# inbound data channel (10704, protocol 8.3/8.4), and folds the
# terminal transfer reports back into the token and holder tables.
#
# The grant is a signed envelope (protocol 5) and is self-authenticating:
# the requester verifies it under the server signing key it already holds,
# so no out-of-band channel is needed to validate a transfer.
#
# Peer-channel session (protocol 8.4), server as source:
#   S -- grant frame (the minted p2pgrant envelope, verbatim) -->
#   S <-- core/p2pfetch resp {token, status, files} -----------
#   for each file in grant order:
#   S <-- core/p2pfetch req {token, fileid} -------------------
#   S --> core/p2pfetch resp {token, fileid, status, size} ----
#   S --> raw chunks (4B big-endian length + bytes, <= 1 MiB) --
#   S --> zero-length frame (EOF) -----------------------------
#
# Envelopes are signed by their sender: the grant by the server (the
# requester's key anchor), the p2pfetch req/resp by the client (verified
# here against the stored AUTH.PUBKEY) or the server (verified by the
# client against its SRVPUB).
#

package Luminum::P2P;

use strict;
use warnings;

use JSON::PP;
use IO::Socket::INET;
use IO::Socket::SSL qw(SSL_VERIFY_PEER);
use Net::SSLeay;
use Luminum::Protocol;
use Luminum::Repo;
use Luminum::Cert;

our $VERSION = "0.0.1";

# Grant lifetime floor (protocol 9.3 v1.1, docs/p2p.md 13): 300 s. The grant
# exp is max(GRANT_SECS, the package's download timeout) so a large package
# on a slow link does not outlive the grant and re-mint until deadline.
use constant GRANT_SECS => 300;
# Maximum raw chunk on the data channel (docs/p2p.md 6): 1 MiB.
use constant CHUNK_SIZE => 1024 * 1024;
# Connect/handshake and per-frame I/O bounds for the push session.
use constant CONNECT_TIMEOUT_SECS => 30;
use constant IO_TIMEOUT_SECS => 60;

# Parse the package download timeout (docs/p2p.md 13) - a "NNN"+"S"/"M"
# string in the same form the sensor timeout uses (e.g. "2M" = 120 s,
# "30S" = 30 s). Returns the value in seconds, or undef when the string is
# not a valid timeout (the caller falls back to GRANT_SECS).
sub timeout_secs {
	my ($s) = @_;
	return undef unless defined $s && $s =~ /^([1-9][0-9]{0,2})([SM])$/;
	my ($n, $unit) = ($1, $2);
	return $unit eq "M" ? $n * 60 : $n;
}

# --- Grant minting ------------------------------------------------------------

# Mint a transfer grant for one deploy target (docs/p2p.md 5, 7.1).
#
#   mint_grant(contentdbh => ..., dbh => ..., seed => ..., uid => ...,
#              pkgid => ..., os => ..., aid => ..., server_ip => ...,
#              iport => ..., sources => \@sources,
#              download_timeout => $secs, log => ...)
#
# $iport is the client's inbound data port (docs/p2p.md 2), read from
# SYSTEM.CONFIG by the caller (the installer seeds the row); it is the
# port of the seed-form server source entry.
#
# $dbh is the CLIENTS database (P2PTOKENS), $contentdbh the CONTENT
# database (PKGFILES, FILES). $sources is the ordered source list (the
# output of select_sources): up to two peer entries followed by the server
# entry (uid 0). When it is absent or empty the seed form is minted - a
# single server entry (uid 0, the server's address, port 10704) - which is
# the Phase 3 behavior and the fallback when no peer qualifies.
# $download_timeout is the package's download timeout in seconds
# (docs/p2p.md 13); the grant exp is max(GRANT_SECS, $download_timeout) so
# a large package on a slow link does not outlive the grant. Returns
# (1, $grant_env, $token) on success or (0, $reason) when the package has
# no files attached for the OS.
sub mint_grant {
	my (%a) = @_;
	my $log = $a{log} || sub { };
	my $uid = $a{uid};
	my $pkgid = $a{pkgid};
	my $os = $a{os};
	return (0, "missing grant parameters")
		unless defined $uid && $uid =~ /^[0-9]+$/ && defined $pkgid && $pkgid =~ /^[0-9]+$/ && defined $os && length $os
			&& defined $a{iport} && "$a{iport}" =~ /^\d+$/;

	# The grant covers one package revision for one OS: the full per-file
	# list, so a multi-file package is one grant and one session.
	my $sth = $a{contentdbh}->prepare(qq{
		select f.ID, pf.PATH, f.SIZE, f.SHA256
		from PKGFILES pf
		join FILES f on f.ID = pf.FILEID
		where pf.PKGID = ? and pf.OS = ?
		order by pf.ID
	});
	$sth->execute($pkgid, $os)
		or return (0, "cannot read the package file list: " . $a{contentdbh}->errstr);
	my @files;
	while (my ($fileid, $path, $size, $sha) = $sth->fetchrow_array()) {
		push @files, { fileid => 0 + $fileid, path => $path, size => 0 + $size, sha256 => $sha };
	}
	return (0, "no files attached to package $pkgid for OS $os") unless @files;

	# The per-OS package command line (PACKAGES.LSCRIPT/MSCRIPT/WSCRIPT) and
	# the completion timeout (COMPLETIONTIMEOUT, the "NNN"+"S"/"M" form): the
	# grant carries both so the requester runs the package command in the
	# package's install directory after the files land, bounded by the
	# completion timeout (docs/p2p.md 5.1). A package with no package command
	# for the OS (NULL) carries neither - the files are installed but nothing
	# is executed. The column name is a fixed lookup (never user input), so it
	# is safe to interpolate.
	my %script_cols = (linux => "LSCRIPT", macos => "MSCRIPT", windows => "WSCRIPT");
	my $pkgcmd;
	my $pkgcmd_secs;
	if (my $col = $script_cols{lc $os}) {
		my @prow = $a{contentdbh}->selectrow_array(
			"select $col, COMPLETIONTIMEOUT from PACKAGES where ID = ?", undef, $pkgid);
		$pkgcmd = (defined $prow[0] && length $prow[0]) ? $prow[0] : undef;
		if (defined $pkgcmd) {
			$pkgcmd_secs = timeout_secs($prow[1]);
			$pkgcmd_secs = 300 unless defined $pkgcmd_secs && $pkgcmd_secs > 0;
		}
	}

	my $ts = time();
	# The grant lifetime is the floor (GRANT_SECS) or the package's download
	# timeout, whichever is longer (docs/p2p.md 13).
	my $lifetime = GRANT_SECS;
	$lifetime = $a{download_timeout}
		if defined $a{download_timeout} && $a{download_timeout} > $lifetime;
	my $exp = $ts + $lifetime;
	my $token = Luminum::Protocol::new_uuid4();
	# The ordered source list: the caller's selection (peers + server) or,
	# when none was supplied, the seed form (the server entry alone).
	my $sources = (ref($a{sources}) eq "ARRAY" && @{$a{sources}})
		? [ map { { uid => 0 + $_->{uid}, ip => $_->{ip} // "", port => 0 + ($_->{port} // $a{iport}) } } @{ $a{sources} } ]
		: [ { uid => 0, ip => $a{server_ip} // "", port => 0 + $a{iport} } ];
	my $npeers = scalar grep { 0 + $_->{uid} != 0 } @$sources;

	my %gdata = (
		token => $token,
		pkgid => 0 + $pkgid,
		os => $os,
		aid => $a{aid},
		files => \@files,
		sources => $sources,
		exp => $exp,
	);
	$gdata{pkgcmd} = $pkgcmd if defined $pkgcmd;
	$gdata{pkgcmd_secs} = $pkgcmd_secs if defined $pkgcmd_secs;
	my $env = Luminum::Protocol::new_envelope(
		src => "server", uid => $uid, lumy => "core", action => "p2pgrant", status => "OK",
		data => \%gdata,
	);
	Luminum::Protocol::sign_envelope($env, $a{seed});

	# Record the single-use grant (protocol 7.3): the token is consumed on
	# completion (p2p_fetch_ok) or a failed walk (p2p_fetch_fail), and the
	# broker sweep prunes expired unused rows. AID is the deploy command's
	# action id (the grant's aid), so the terminal report - which names only
	# the token - can be resolved back to the P2PTRANSFERS rows it closes.
	$a{dbh}->do(
		"insert into P2PTOKENS (TOKEN,PKGID,REQUID,AID,SOURCES,EXPIRES) values (?,?,?,?,?,from_unixtime(?))",
		undef, $token, $pkgid, $uid, $a{aid} // "", JSON::PP->new->canonical->encode($sources), $exp
	)
		or return (0, "P2PTOKENS insert failed: " . $a{dbh}->errstr);
	$log->("p2p: minted grant $token for UID $uid (package $pkgid, " . scalar(@files) . " file(s), $npeers peer source(s)"
		. ($npeers ? "" : ", seed path") . (defined $pkgcmd ? ", package command" : "") . ")");
	return (1, $env, $token);
}

# --- Source selection (docs/p2p.md 7.1) ----------------------------------------

# Select the ordered source list for one deploy target (docs/p2p.md 7.1).
#
#   select_sources(contentdbh => ..., dbh => ..., sysdbh => ..., uid => ...,
#                  pkgid => ..., os => ..., server_ip => ...,
#                  iport => ..., pport => ..., exclude => \@uids, log => ...)
#
# $iport/$pport are the client's inbound ports (docs/p2p.md 2), read from
# SYSTEM.CONFIG by the caller (the installer seeds the rows): the server
# entry carries $iport, the peer entries carry $pport. Both are required;
# the function dies when either is missing.
#
# A candidate is an endpoint that holds EVERY file in the package's list for
# the OS (PKGHOLDERS), is live (CSTATE 'OK', not MISSING), advertises the P2P
# capability (STATUS.P2P), and is not the target itself. Candidates are ranked
# least-recently-selected (the newest P2PTOKENS row naming the candidate in its
# SOURCES is the key; a candidate never selected ranks first) and the top two
# become the peer entries, always terminated by the server entry (uid 0).
#
# The list is the server entry alone (the seed path) when P2PENABLED is
# Disabled, no candidate holds the full file set, every candidate is excluded,
# or no candidate is live and capable. $exclude is the set of UIDs to skip -
# the sources of a failed grant (docs/p2p.md 7.2); the server entry is never
# excluded. Returns the ordered sources arrayref (never empty).
sub select_sources {
	my (%a) = @_;
	my $log = $a{log} || sub { };
	my $uid = $a{uid};
	my $pkgid = $a{pkgid};
	my $os = $a{os};
	die "Luminum::P2P::select_sources: iport and pport are required (the client's inbound ports, docs/p2p.md 2)"
		unless defined $a{iport} && "$a{iport}" =~ /^\d+$/ && defined $a{pport} && "$a{pport}" =~ /^\d+$/;
	my $server = { uid => 0, ip => $a{server_ip} // "", port => 0 + $a{iport} };
	my %excl = map { 0 + $_ => 1 } @{ $a{exclude} || [] };

	# The master switch (docs/p2p.md 10): when Disabled the broker mints only
	# server grants. Read live so a console change takes effect on the next
	# deploy without a restart.
	my $enabled = 1;
	if (defined $a{sysdbh}) {
		my @row = eval { $a{sysdbh}->selectrow_array("select CVAL from CONFIG where CKEY = 'P2PENABLED'") };
		$enabled = 0 if !$@ && defined $row[0] && $row[0] eq "Disabled";
	}
	return [$server] unless $enabled;

	# The package's file list for the OS: a candidate must hold every one.
	my $sth = $a{contentdbh}->prepare(qq{
		select f.ID from PKGFILES pf
		join FILES f on f.ID = pf.FILEID
		where pf.PKGID = ? and pf.OS = ?
		order by pf.ID
	});
	$sth->execute($pkgid, $os) or return [$server];
	my @fileids = map { 0 + $_->[0] } @{ $sth->fetchall_arrayref() || [] };
	return [$server] unless @fileids;

	# Candidates: holders of every file, excluding the target itself.
	my $in = join(",", ("?",) x scalar(@fileids));
	my $csth = $a{contentdbh}->prepare(qq{
		select UID, count(distinct FILEID) as n
		from PKGHOLDERS
		where FILEID in ($in) and UID != ?
		group by UID
		having n = ?
	});
	$csth->execute(@fileids, $uid, scalar(@fileids)) or return [$server];
	my @cands = map { 0 + $_->[0] } @{ $csth->fetchall_arrayref() || [] };
	@cands = grep { !$excl{$_} } @cands;
	return [$server] unless @cands;

	# Keep only live, capable endpoints (docs/p2p.md 7.1, 7.4) and record
	# their IP (the grant's source entry is addressed by IP).
	my $cin = join(",", ("?",) x scalar(@cands));
	my $lsth = $a{dbh}->prepare(qq{
		select ID, IPV4 from STATUS
		where ID in ($cin) and CSTATE = 'OK' and MISSING = 0 and P2P = 1
	});
	$lsth->execute(@cands) or return [$server];
	my %ip;
	while (my ($id, $ipv4) = $lsth->fetchrow_array()) {
		$ip{0 + $id} = $ipv4 if defined $ipv4 && length $ipv4;
	}
	my @live = grep { defined $ip{$_} } @cands;
	return [$server] unless @live;

	# Rank least-recently-selected (docs/p2p.md 7.1): the newest P2PTOKENS row
	# naming the candidate in its SOURCES is its last-selection time; a
	# candidate never selected ranks first. The history is small (one row per
	# deploy target), so scan the recent rows in expiry order.
	my %last;
	my $hsth = $a{dbh}->prepare(qq{
		select SOURCES, UNIX_TIMESTAMP(EXPIRES) from P2PTOKENS order by EXPIRES desc, TOKEN limit 200
	});
	$hsth->execute();
	while (my ($sources_json, $exp_epoch) = $hsth->fetchrow_array()) {
		my $list = eval { JSON::PP->new->decode($sources_json) };
		next unless ref($list) eq "ARRAY";
		for my $s (@$list) {
			my $suid = 0 + ($s->{uid} // 0);
			next if $suid == 0;
			$last{$suid} = $exp_epoch unless defined $last{$suid};   # newest first
		}
	}
	@live = sort { ($last{$a} // 0) <=> ($last{$b} // 0) || $a <=> $b } @live;

	my @peers = map { { uid => $_, ip => $ip{$_}, port => 0 + $a{pport} } }
		@live[0 .. ($#live < 1 ? $#live : 1)];
	$log->("p2p: source selection for UID $uid (package $pkgid): " . scalar(@peers) . " peer(s) ["
		. join(", ", map { $_->{uid} } @peers) . "] + server");
	return [@peers, $server];
}

# --- The push session (server -> client, 10704) --------------------------------

# Read exactly $n bytes from a socket. Returns undef on EOF/error.
sub _read_exact {
	my ($s, $n) = @_;
	my $buf = "";
	while (length($buf) < $n) {
		my $rc = sysread($s, $buf, $n - length($buf), length($buf));
		return undef unless $rc;
	}
	return $buf;
}

# Read one length-prefixed frame and decode its envelope. Returns the
# envelope hashref, or undef on failure (protocol 8.2).
sub _read_frame {
	my ($s) = @_;
	my $lenbuf = _read_exact($s, 4) or return undef;
	my ($len) = unpack("N", $lenbuf);
	return undef if $len == 0 || $len > 16 * 1024 * 1024;
	my $payload = _read_exact($s, $len) or return undef;
	my ($ok, $env) = Luminum::Protocol::frame_decode($lenbuf . $payload);
	return $ok ? $env : undef;
}

# Write $bytes exactly (a full syswrite loop).
sub _write_all {
	my ($s, $bytes) = @_;
	my $off = 0;
	while ($off < length($bytes)) {
		my $rc = syswrite($s, $bytes, length($bytes) - $off, $off);
		return 0 unless $rc;
		$off += $rc;
	}
	return 1;
}

# Write one length-prefixed frame of raw bytes (a data chunk, or the
# zero-length EOF marker). Envelope frames are already framed by
# Luminum::Protocol::frame_encode and go through _write_all directly.
sub _write_frame {
	my ($s, $bytes) = @_;
	return _write_all($s, pack("N", length($bytes)) . $bytes);
}

# The subject CN of the peer certificate (undef on parse failure).
# IO::Socket::SSL's peer_certificate() returns the Net::SSLeay X509
# object (a scalar handle) in current builds and PEM text in older
# ones - handle both. The object form is cached by the socket, so it
# is not freed here.
sub _cert_cn {
	my ($cert) = @_;
	return undef unless defined $cert && length "$cert";
	my $line;
	if ($cert =~ /^-----BEGIN CERTIFICATE-----/) {
		my $bio = Net::SSLeay::BIO_new(Net::SSLeay::BIO_s_mem());
		Net::SSLeay::BIO_write($bio, $cert);
		my $x = Net::SSLeay::PEM_read_bio_X509($bio);
		Net::SSLeay::BIO_free($bio);
		return undef unless $x;
		$line = Net::SSLeay::X509_NAME_oneline(Net::SSLeay::X509_get_subject_name($x));
		Net::SSLeay::X509_free($x);
	} else {
		$line = Net::SSLeay::X509_NAME_oneline(Net::SSLeay::X509_get_subject_name($cert));
	}
	return undef unless defined $line && $line =~ m{(?:^|/)CN=([^/,]+)};
	return $1;
}

# Push a minted grant to its requester over the requester's inbound data
# channel (10704) and serve the session (protocol 8.3, 8.4).
#
#   push_grant(grant => $env, uid => ..., ip => ..., iport => ..., seed => ...,
#              sslcert => ..., sslprvkey => ..., clpubraw => ...,
#              content_root => ..., log => ...)
#
# $iport is the client's inbound data port (docs/p2p.md 2), read from
# SYSTEM.CONFIG by the caller (the installer seeds the row); the session
# dials $ip:$iport.
#
# $seed is the server signing seed (the per-file p2pfetch responses are
# signed with it; the client verifies them against its SRVPUB).
#
# $clpubraw is the requester's raw 32-byte Ed25519 public key
# (CLIENTS.AUTH.PUBKEY, SPKI-decoded); its p2pfetch envelopes are verified
# against it. Returns (1) when the whole session completed, (0, $reason)
# otherwise. Run in a forked child: the session is blocking and can last
# as long as the package download timeout.
sub push_grant {
	my (%a) = @_;
	my $log = $a{log} || sub { };
	my $grant = $a{grant};
	my $uid = $a{uid};
	my $ip = $a{ip};
	my $token = $grant->{data}{token};
	my $files = $grant->{data}{files};
	return (0, "malformed grant") unless ref($files) eq "ARRAY" && @$files;
	return (0, "missing iport")
		unless defined $a{iport} && "$a{iport}" =~ /^\d+$/;

	my $s = IO::Socket::SSL->new(
		PeerAddr => "$ip:" . $a{iport},
		Timeout => CONNECT_TIMEOUT_SECS,
		SSL_cert_file => $a{sslcert},
		SSL_key_file => $a{sslprvkey},
		SSL_ca_file => (Luminum::Cert::ca_material($a{sslcert}, $a{sslprvkey}))[0],
		SSL_verify_mode => SSL_VERIFY_PEER,
		# Hostname verification is replaced by the channel-identity check
		# below (chain-to-root + the certificate CN bound to the grant's
		# UID, docs/p2p.md 4.4): peers are addressed by IP, and the client
		# certificate carries no SAN for that IP.
		SSL_verifycn_scheme => "none",
	);
	unless ($s) {
		my $err = $! || ($IO::Socket::SSL::SSL_ERROR // "unknown TLS error");
		return (0, "cannot reach $ip:" . $a{iport} . " ($err)");
	}
	# Bound the per-frame I/O so a wedged session cannot hang the child.
	{
		use Socket;
		my $tv = pack("l2", IO_TIMEOUT_SECS, 0);
		setsockopt($s, SOL_SOCKET, SO_RCVTIMEO, $tv);
		setsockopt($s, SOL_SOCKET, SO_SNDTIMEO, $tv);
	}

	# The channel identity is bound to the grant: the peer must present the
	# certificate the server issued for this UID (CN = luminum-client-{UID},
	# docs/p2p.md 4.2).
	my $peer_cert = $s->peer_certificate();
	my $cn = defined $peer_cert ? _cert_cn($peer_cert) : undef;
	if (!defined $cn || $cn ne "luminum-client-$uid") {
		$log->("p2p: push to $ip rejected: peer certificate CN " . (defined $cn ? "\"$cn\"" : "missing") . " != luminum-client-$uid");
		close($s);
		return (0, "PEER_CERT_MISMATCH");
	}

	# Present the grant (server-signed, forwarded verbatim). frame_encode
	# returns the complete length-prefixed frame.
	my $frame = Luminum::Protocol::frame_encode($grant);
	unless (defined $frame && _write_all($s, $frame)) {
		close($s);
		return (0, "grant frame write failed");
	}

	# Handshake response: the client's signed p2pfetch envelope.
	my $resp = _read_frame($s);
	unless ($resp && $resp->{action} eq "p2pfetch" && $resp->{status} eq "OK"
		&& (ref($resp->{data}) eq "HASH") && $resp->{data}{token} eq $token) {
		close($s);
		return (0, "client handshake refused or malformed");
	}
	unless (Luminum::Protocol::verify_envelope($resp, $a{clpubraw})) {
		$log->("p2p: push to $ip: handshake signature verification failed");
		close($s);
		return (0, "BAD_SIGNATURE");
	}

	# Serve the files in grant order.
	my $served = 0;
	for my $file (@$files) {
		my $req = _read_frame($s);
		unless ($req && $req->{action} eq "p2pfetch" && (ref($req->{data}) eq "HASH")
			&& $req->{data}{token} eq $token && $req->{data}{fileid} == $file->{fileid}) {
			close($s);
			return (0, "per-file request out of sequence or malformed");
		}
		unless (Luminum::Protocol::verify_envelope($req, $a{clpubraw})) {
			$log->("p2p: push to $ip: per-file request signature verification failed");
			close($s);
			return (0, "BAD_SIGNATURE");
		}
		my $path = Luminum::Repo::store_path($a{content_root}, $file->{sha256});
		my $fh;
		unless (open($fh, "<:raw", $path)) {
			$log->("p2p: push to $ip: repository file missing for fileid $file->{fileid} ($path)");
			close($s);
			return (0, "FILE_MISSING");
		}
		my $okresp = Luminum::Protocol::new_envelope(
			src => "server", uid => $uid, lumy => "core", action => "p2pfetch", status => "OK",
			data => { token => $token, fileid => $file->{fileid}, size => $file->{size} },
		);
		Luminum::Protocol::sign_envelope($okresp, $a{seed});
		my $okframe = Luminum::Protocol::frame_encode($okresp);
		unless (defined $okframe && _write_all($s, $okframe)) {
			close($fh);
			close($s);
			return (0, "per-file response write failed");
		}
		my $buf;
		while (read($fh, $buf, CHUNK_SIZE)) {
			unless (_write_frame($s, $buf)) {
				close($fh);
				close($s);
				return (0, "chunk write failed (client disconnected?)");
			}
		}
		close($fh);
		unless (_write_frame($s, "")) {   # zero-length frame: EOF
			close($s);
			return (0, "EOF frame write failed");
		}
		$served++;
	}
	close($s);
	$log->("p2p: push to $ip completed ($served file(s), grant $token)");
	return (1);
}

# --- Terminal report handling ---------------------------------------------------

# Fold a terminal transfer report (protocol 6.1 v1.1) into the bookkeeping
# tables. $data is the report's data field:
#   p2p_fetch_ok:   {event, token, pkgid, srcuid, files: [fileids]}
#   p2p_fetch_fail: {event, token, pkgid, srcuid, err}
#
# The token is consumed on completion, not on start (docs/p2p.md 5.2): a
# successful walk upserts the requester as a holder for every file in the
# grant; a failed walk (every source exhausted) consumes the grant so the
# replacement mint starts clean.
sub on_report {
	my ($dbh, $contentdbh, $uid, $data, $log) = @_;
	$log = $log || sub { };
	my $event = $data->{event} // "";
	return unless $event eq "p2p_fetch_ok" || $event eq "p2p_fetch_fail";
	my $token = $data->{token};
	return $log->("p2p: $event from UID $uid without a token; ignored")
		unless defined $token && $token =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

	my $sth = $dbh->prepare("select REQUID, USED, AID from P2PTOKENS where TOKEN = ?");
	$sth->execute($token);
	my ($requid, $used, $aid) = $sth->fetchrow_array();
	if (!defined $requid) {
		$log->("p2p: $event from UID $uid for unknown token $token (expired and swept?); ignored");
		return;
	}
	if ($requid != $uid) {
		$log->("p2p: $event from UID $uid for a token minted for UID $requid; ignored");
		return;
	}
	unless ($used) {
		$dbh->do("update P2PTOKENS set USED = now() where TOKEN = ?", undef, $token);
	}

	# Close the in-flight progress rows for this deploy (docs/p2p.md 7.5): the
	# terminal report is the last word on every file in the grant. AID is the
	# deploy command's action id (resolved from the token); a row with an empty
	# aid (a pre-Phase-5 grant) has no progress rows to close.
	if (defined $aid && length $aid) {
		my $rc = eval {
			if ($event eq "p2p_fetch_ok") {
				$dbh->do("update P2PTRANSFERS set STATE = 'DONE', TS = now() where AID = ? and UID = ?", undef, $aid, $uid);
			} else {
				$dbh->do("update P2PTRANSFERS set STATE = 'FAILED', ERR = ?, TS = now() where AID = ? and UID = ?", undef, $data->{err} // "transfer failed", $aid, $uid);
			}
			1;
		};
		$log->("p2p: P2PTRANSFERS close failed for aid $aid UID $uid: $@") unless $rc;
	}

	if ($event eq "p2p_fetch_ok") {
		my $srcuid = $data->{srcuid};
		my $source = (defined $srcuid && "$srcuid" =~ /^[0-9]+$/ && 0 + $srcuid != 0) ? 0 + $srcuid : "server";
		my $files = (ref($data->{files}) eq "ARRAY") ? $data->{files} : [];
		my $ins = $contentdbh->prepare(qq{
			insert into PKGHOLDERS (FILEID,UID,SOURCE,TS) values (?,?,?,now())
			on duplicate key update SOURCE = values(SOURCE), TS = now()
		});
		my $n = 0;
		for my $fileid (@$files) {
			next unless defined $fileid && "$fileid" =~ /^[0-9]+$/;
			$ins->execute(0 + $fileid, $uid, $source) or do {
				$log->("p2p: PKGHOLDERS upsert failed for fileid $fileid: " . $contentdbh->errstr);
				next;
			};
			$n++;
		}
		$log->("p2p: UID $uid completed grant $token ($n file(s) held, source $source)");
	}
	else {
		$log->("p2p: UID $uid failed grant $token: " . ($data->{err} // "no reason given"));
	}
}

# --- Failure re-routing (docs/p2p.md 7.2) ------------------------------------

# Re-route a failed deploy (docs/p2p.md 7.2). Called on p2p_fetch_fail after
# on_report has consumed the token. Resolves the failed grant's sources from
# the token, accumulates them into the exclusion set (the sources of every
# grant in this deploy's re-route chain), and enqueues a fresh PENDING deploy
# command for the same target. The pump re-runs source selection with the
# exclusion set and mints the replacement grant.
#
# The natural cap: when the failed grant carried no peer sources (the
# server-only seed path), re-routing would only mint another server-only
# grant that fails the same way, so it is not attempted - the deploy has
# failed against every source and the command times out at its deadline.
#
#   reroute(dbh, uid, data, sid, log)
#
# $dbh is the CLIENTS database (P2PTOKENS, COMMANDS); $sid is the Luminum
# Server ID (the re-routed command's SID, the worker's own). $data is the
# report's data field (token, pkgid, ...). Returns (1, $new_qid) when a
# re-route was enqueued, (0, $reason) otherwise.
sub reroute {
	my ($dbh, $uid, $data, $sid, $log) = @_;
	$log = $log || sub { };
	my $token = $data->{token};
	return (0, "no token")
		unless defined $token && $token =~ /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

	my $sth = $dbh->prepare("select REQUID, PKGID, AID, SOURCES from P2PTOKENS where TOKEN = ?");
	$sth->execute($token);
	my ($requid, $pkgid, $aid, $sources_json) = $sth->fetchrow_array();
	return (0, "unknown token") unless defined $requid && defined $pkgid;

	my $sources = eval { JSON::PP->new->decode($sources_json // "") };
	$sources = [] unless ref($sources) eq "ARRAY";
	my @peers = grep { 0 + ($_->{uid} // 0) != 0 } @$sources;
	if (!@peers) {
		$log->("p2p: re-route for UID $uid skipped: the failed grant $token was server-only (no peer sources)");
		return (0, "server-only grant");
	}

	# Accumulate the exclusion set: the sources of every grant in this
	# deploy's re-route chain. The parent command (by QID = the failed grant's
	# aid) carries the exclusion set inherited from the previous re-route, if
	# any; the failed grant's own peers are added to it. The parent's "parent"
	# field (the root deploy's QID, set by an earlier re-route) is propagated
	# so the action history groups the whole chain under the original.
	my %excl = map { 0 + ($_->{uid} // 0) => 1 } @peers;
	my $root = (defined $aid && length $aid) ? $aid : undef;
	my ($parent_data, $parent_batch, $parent_userid);
	if (defined $aid && length $aid) {
		my $csth = $dbh->prepare("select DATA,BATCH,USERID from COMMANDS where QID = ?");
		$csth->execute($aid);
		($parent_data, $parent_batch, $parent_userid) = $csth->fetchrow_array();
		if (defined $parent_data && length $parent_data) {
			my $phash = eval { JSON::PP->new->utf8->decode($parent_data) };
			if (ref($phash) eq "HASH") {
				if (ref($phash->{exclude_sources}) eq "ARRAY") {
					%excl = (%excl, map { 0 + $_ => 1 } @{ $phash->{exclude_sources} });
				}
				# Propagate the root: the parent's "parent" is the root when
				# the parent is itself a re-route; otherwise the parent (by
				# QID = the failed grant's aid) is the root.
				if (defined $phash->{parent} && length $phash->{parent}) {
					$root = $phash->{parent};
				}
			}
		}
	}
	my @exclude = sort { $a <=> $b } keys %excl;

	# A fresh deploy command for the same target. A new QID (the client
	# deduplicates by message id, so a re-route must not reuse the failed
	# command's id); the same pkgid; the accumulated exclusion set; and the
	# root deploy's QID (so the action history groups the chain under the
	# original). The parent's BATCH and USERID are inherited, so the
	# replacement stays in the same action under the same issuer. The
	# grant's aid defaults to this QID, so the replacement's progress rows
	# are tracked under their own action id.
	my $new_qid = Luminum::Protocol::new_uuid4();
	my %new_data = (pkgid => 0 + $pkgid, exclude_sources => \@exclude);
	$new_data{parent} = $root if defined $root && length $root;
	my $new_data_json = JSON::PP->new->utf8->canonical->encode(\%new_data);
	unless ($dbh->do(
		"insert into COMMANDS (SID,TARGET,LUMY,ACTION,DATA,QID,BATCH,USERID,STATUS,CREATED) values (?,?,?,?,?,?,?,?,?,now())",
		undef, $sid, $requid, "core", "deploy", $new_data_json, $new_qid, $parent_batch, $parent_userid, "PENDING"
	)) {
		$log->("p2p: re-route for UID $uid failed to enqueue a deploy command: " . $dbh->errstr);
		return (0, "enqueue failed");
	}
	$log->("p2p: re-routed deploy for UID $uid (package $pkgid): excluded source(s) ["
		. join(", ", @exclude) . "]; new command $new_qid" . (defined $root ? " (root $root)" : ""));
	return (1, $new_qid);
}

# --- p2p/have startup sync (docs/p2p.md 8.1, 10) -----------------------------

# Fold a p2p/have startup sync into the holder table: the client re-asserts
# the fileids in its local manifest so the server can rebuild PKGHOLDERS
# after a client or server restart. The source is 'local' (the client is
# re-asserting holdings; the original source is not recorded in the manifest);
# an existing row keeps its source (only the timestamp is refreshed), so a
# sync never downgrades a 'server'/peer-source row.
sub on_have {
	my ($contentdbh, $uid, $data, $log) = @_;
	$log = $log || sub { };
	my $files = (ref($data->{files}) eq "ARRAY") ? $data->{files} : [];
	my $ins = $contentdbh->prepare(qq{
		insert into PKGHOLDERS (FILEID,UID,SOURCE,TS) values (?,?,?,now())
		on duplicate key update TS = now()
	});
	my $n = 0;
	for my $fileid (@$files) {
		next unless defined $fileid && "$fileid" =~ /^[0-9]+$/;
		$ins->execute(0 + $fileid, $uid, "local") or do {
			$log->("p2p: PKGHOLDERS upsert failed for fileid $fileid: " . $contentdbh->errstr);
			next;
		};
		$n++;
	}
	$log->("p2p: UID $uid p2p/have sync ($n file(s) re-asserted)");
}

1;
