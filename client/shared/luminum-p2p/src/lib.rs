// luminum-p2p: the Luminum P2P file-distribution client logic (docs/p2p.md).
//
// Shared by the Linux, macOS, and Windows clients. This crate owns the
// platform-independent P2P machinery:
//   - the local file manifest (config/p2p.db) - the endpoint's record of what
//     it holds and can serve (docs/p2p.md 8.1, 8.2);
//   - the used-token ring (docs/p2p.md 5.3 item 5);
//   - the rustls acceptor (10704 seed + 10464 peer serving) and dial-out
//     (10464 fetcher) configurations, with the chain-to-root peer verification
//     and certificate-UID identity binding (docs/p2p.md 4.2, 4.4);
//   - grant validation (docs/p2p.md 5.3);
//   - the serve and fetch session handlers (docs/p2p.md 6);
//   - the in-session source walk (docs/p2p.md 6.1);
//   - the p2p/have startup sync (docs/p2p.md 8.1);
//   - the progress and terminal report building (docs/p2p.md 6.2, 10).
//
// The platform clients supply the OS-specific glue - the install-root path,
// the OS name, the logger, and the client-certificate/CSR generation - by
// constructing a `P2P` context and calling into it. It builds on luminum-core
// for the envelope, framing, and Ed25519 signing.

use chrono::Local;
use luminum_core::{
	Envelope, frame_read, frame_write, is_uuid4, new_envelope, sign_envelope, verify_envelope,
};
use rusqlite::{params, Connection};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::collections::VecDeque;
use std::thread;
use std::time::{Duration, Instant};
use tokio::runtime::Handle;

// --- Tunables (docs/p2p.md 6) ------------------------------------------------

const P2P_IO_TIMEOUT: Duration = Duration::from_secs(60);
const P2P_CHUNK_MAX: usize = 16 * 1024 * 1024;
const P2P_PROGRESS_EVERY_SECS: u64 = 5;
const P2P_PROGRESS_EVERY_PCT: u64 = 10;
// The 10464 dial-out connect timeout (the fetcher); the peer port default.
const P2P_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);
const P2P_PEER_PORT: u16 = 10464;

// In-memory bounded ring of consumed grant tokens (docs/p2p.md 5.3 item 5):
// a token completed (or failed) on this endpoint is never accepted again here.
pub type TokenRing = Arc<Mutex<VecDeque<String>>>;

pub fn token_ring_new() -> TokenRing {
	Arc::new(Mutex::new(VecDeque::with_capacity(1000)))
}

fn token_seen(ring: &TokenRing, token: &str) -> bool {
	ring.lock().unwrap().contains(&token.to_string())
}

fn token_consume(ring: &TokenRing, token: &str) {
	let mut q = ring.lock().unwrap();
	q.push_back(token.to_string());
	while q.len() > 1000 {
		q.pop_front();
	}
}

// --- The P2P context ---------------------------------------------------------

// The shared P2P state, supplied by the platform client. It is `Clone` so a
// per-connection handler thread can own its own copy; the `Arc` fields
// (connected flag, token ring, MQTT client, logger, runtime handle) are shared
// by reference across all copies, so a token consumed on any path is refused
// on the others and the control-channel client is visible to every session.
#[derive(Clone)]
pub struct P2P {
	// The install root (the client's base_path): config/ and Packages/ and
	// Downloads/ live under it.
	pub base: String,
	// The endpoint's OS name for the manifest OS column ("Linux"/"macOS"/"Windows").
	pub osplat: &'static str,
	// This endpoint's UID (the requester identity).
	pub uid: String,
	// This endpoint's Ed25519 signing seed (signs the handshake / per-file
	// envelopes and the reports).
	pub seed: [u8; 32],
	// The server signing public key (verifies the server-signed grant).
	pub srvpub: [u8; 32],
	// The MQTT client for transfer reports, shared across all P2P copies. The
	// platform client populates it once the control channel is up (the Linux
	// client builds it before the context; the Windows/macOS clients build it
	// inside mqtt_run, after the context exists). None while the control
	// channel is unavailable (reports then fall back to the out-queue for
	// terminal events).
	pub mqtt: Arc<Mutex<Option<rumqttc::AsyncClient>>>,
	// The control-channel connection flag (gates the loss-tolerant progress
	// reports; terminal reports fall back to the out-queue when down).
	pub connected: Arc<AtomicBool>,
	// The per-UID resp and events topics (protocol 4.2).
	pub resp_topic: String,
	pub events_topic: String,
	// The shared used-token ring.
	pub ring: TokenRing,
	// The client's logger: (level, message). The client adapts its own dbout,
	// which reads the client's global debug flag, so debug-level P2P logging
	// follows the same -d / server-setdebug toggle as the rest of the client.
	pub log: Arc<dyn Fn(i32, &str) + Send + Sync>,
	// The tokio runtime handle (the blocking session threads publish reports
	// through it).
	pub handle: Handle,
}

impl P2P {
	fn db(&self, lvl: i32, msg: &str) {
		(self.log)(lvl, msg);
	}
}

// --- Certificate CN (docs/p2p.md 4.2) ----------------------------------------

// The Common Name OID (2.5.4.3).
const CN_OID: &[u8] = &[0x55, 0x04, 0x03];

// Read one DER TLV from the start of `data`. Returns (tag, value, rest).
fn der_tlv(data: &[u8]) -> Option<(u8, &[u8], &[u8])> {
	if data.is_empty() {
		return None;
	}
	let tag = data[0];
	let (len, hdr) = der_len(&data[1..])?;
	let start = 1 + hdr;
	if data.len() < start + len {
		return None;
	}
	Some((tag, &data[start..start + len], &data[start + len..]))
}

// Parse a DER length field. Returns (length, bytes_consumed).
fn der_len(data: &[u8]) -> Option<(usize, usize)> {
	if data.is_empty() {
		return None;
	}
	let first = data[0];
	if first < 0x80 {
		return Some((first as usize, 1));
	}
	let n = (first & 0x7f) as usize;
	if n == 0 || n > 4 || data.len() < 1 + n {
		return None;
	}
	let mut len = 0usize;
	for i in 1..=n {
		len = (len << 8) | (data[i] as usize);
	}
	Some((len, 1 + n))
}

// Decode a DER string (UTF8 / Printable / IA5 / Teletex) to a String. The
// client-certificate CN is ASCII ("luminum-client-{UID}"), so these encodings
// are all byte-compatible with UTF-8.
fn der_string(tag: u8, bytes: &[u8]) -> Option<String> {
	match tag {
		0x0c | 0x13 | 0x14 | 0x16 => Some(String::from_utf8(bytes.to_vec()).ok()?),
		_ => None,
	}
}

// The UID bound to a peer's channel certificate (CN = luminum-client-{UID},
// docs/p2p.md 4.2). A cross-platform replacement for the openssl-based
// extraction: peers are addressed by IP and the client certificate carries no
// IP SAN, so the P2P channel binds identity by the certificate CN. Returns the
// UID (the digits after the "luminum-client-" prefix), or None when the chain
// is absent or carries no well-formed luminum-client- CN.
pub fn peer_cert_uid(peer_certs: Option<&[rustls::pki_types::CertificateDer<'_>]>) -> Option<String> {
	let ee = peer_certs?.first()?;
	let cn = cert_cn(ee.as_ref())?;
	let uid = cn.strip_prefix("luminum-client-")?;
	if !uid.is_empty() && uid.chars().all(|c| c.is_ascii_digit()) {
		return Some(uid.to_string());
	}
	None
}

// Extract the Subject Common Name from an X.509 certificate (DER). Walks
// Certificate -> tbsCertificate -> [version] -> serialNumber -> signature ->
// issuer -> validity -> subject, then scans the subject's RDNs for the CN.
fn cert_cn(cert_der: &[u8]) -> Option<String> {
	let (_, cert, _) = der_tlv(cert_der)?; // Certificate SEQUENCE
	let (_, tbs, _) = der_tlv(cert)?; // tbsCertificate SEQUENCE
	let mut rest = tbs;
	if !rest.is_empty() && rest[0] == 0xa0 {
		// version [0] EXPLICIT (v2+); v1 omits it
		let (_, _, r) = der_tlv(rest)?;
		rest = r;
	}
	let (_, _, r) = der_tlv(rest)?; rest = r; // serialNumber (INTEGER)
	let (_, _, r) = der_tlv(rest)?; rest = r; // signature (AlgorithmIdentifier)
	let (_, _, r) = der_tlv(rest)?; rest = r; // issuer (Name)
	let (_, _, r) = der_tlv(rest)?; rest = r; // validity
	let (subj_tag, subject, _) = der_tlv(rest)?; // subject (Name)
	if subj_tag != 0x30 {
		return None;
	}
	// subject = SEQUENCE OF RDN; each RDN = SET OF AttributeTypeAndValue, each
	// ATAV = SEQUENCE { OID, value }. Scan for the CN OID.
	let mut rdn = subject;
	while let Some((set_tag, set, r)) = der_tlv(rdn) {
		rdn = r;
		if set_tag != 0x31 {
			continue;
		}
		let mut atav = set;
		while let Some((seq_tag, seq, r2)) = der_tlv(atav) {
			atav = r2;
			if seq_tag != 0x30 {
				continue;
			}
			let (oid_tag, oid, after_oid) = der_tlv(seq)?;
			if oid_tag != 0x06 || oid != CN_OID {
				continue;
			}
			let (val_tag, val, _) = der_tlv(after_oid)?;
			return der_string(val_tag, val);
		}
	}
	None
}

// --- Local file manifest (docs/p2p.md 8.1) -----------------------------------

// Open the manifest database (config/p2p.db, 0600 on Unix), creating the table
// when absent. The manifest is the endpoint's record of what it holds.
fn manifest_conn(base: &str) -> Option<Connection> {
	let path = format!("{}/config/p2p.db", base);
	if let Some(parent) = Path::new(&path).parent() {
		fs::create_dir_all(parent).ok();
	}
	let conn = Connection::open(&path).ok()?;
	conn.execute_batch(
		"create table if not exists MANIFEST ( FILEID integer primary key, PKGID integer not null, OS text not null, PATH text not null, SIZE integer not null, SHA256 text not null, TS integer not null )",
	).ok()?;
	// The manifest names servable content; keep it owner-only like the
	// configuration database (a Unix permission; a no-op elsewhere).
	#[cfg(unix)]
	{
		use std::os::unix::fs::PermissionsExt;
		if let Ok(md) = fs::metadata(&path) {
			if md.permissions().mode() & 0o777 != 0o600 {
				fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).ok();
			}
		}
	}
	Some(conn)
}

fn manifest_upsert(base: &str, osplat: &str, fileid: i64, pkgid: i64, path: &str, size: i64, sha: &str) {
	if let Some(conn) = manifest_conn(base) {
		let _ = conn.execute(
			"insert into MANIFEST (FILEID,PKGID,OS,PATH,SIZE,SHA256,TS) values (?1,?2,?3,?4,?5,?6,?7)
			 on conflict(FILEID) do update set PKGID=excluded.PKGID, OS=excluded.OS, PATH=excluded.PATH, SIZE=excluded.SIZE, SHA256=excluded.SHA256, TS=excluded.TS",
			params![fileid, pkgid, osplat, path, size, sha, Local::now().timestamp()],
		);
		conn.close().ok();
	}
}

// The manifest row for a fileid: (pkgid, os, path, size, sha256). The manifest
// is the single source of truth for what this endpoint can serve; a file on
// disk without a row is not served.
fn manifest_lookup(base: &str, fileid: i64) -> Option<(i64, String, String, i64, String)> {
	let conn = manifest_conn(base)?;
	let row = conn
		.prepare("select PKGID, OS, PATH, SIZE, SHA256 from MANIFEST where FILEID = ?1")
		.ok()
		.and_then(|mut sth| sth.query_row(params![fileid], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))).ok())?;
	conn.close().ok();
	Some(row)
}

// --- rustls acceptor (docs/p2p.md 4.4) ----------------------------------------

// Client-certificate verifier for the 10704/10464 acceptor: the connecting
// peer (the server, on 10704, or another Luminum client, on 10464) is verified
// chain-to-root + validity against the stored anchor (config/server.crt) - the
// same trust anchor as the bootstrap channel (docs/p2p.md 4.4). Hostname
// verification is replaced by this anchor check: peers are addressed by IP, and
// the identity binding is the certificate CN (checked by the caller).
#[derive(Debug)]
struct ServerChainVerifier {
	roots: rustls::RootCertStore,
	algs: rustls::crypto::WebPkiSupportedAlgorithms,
}

impl rustls::server::danger::ClientCertVerifier for ServerChainVerifier {
	fn root_hint_subjects(&self) -> &[rustls::DistinguishedName] {
		&[]
	}
	fn verify_client_cert(
		&self,
		end_entity: &rustls::pki_types::CertificateDer<'_>,
		intermediates: &[rustls::pki_types::CertificateDer<'_>],
		now: rustls::pki_types::UnixTime,
	) -> Result<rustls::server::danger::ClientCertVerified, rustls::Error> {
		let parsed = rustls::server::ParsedCertificate::try_from(end_entity)?;
		rustls::client::verify_server_cert_signed_by_trust_anchor(
			&parsed, &self.roots, intermediates, now, &self.algs.all,
		)?;
		Ok(rustls::server::danger::ClientCertVerified::assertion())
	}
	fn verify_tls12_signature(
		&self,
		message: &[u8],
		cert: &rustls::pki_types::CertificateDer<'_>,
		dss: &rustls::DigitallySignedStruct,
	) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
		rustls::crypto::verify_tls12_signature(message, cert, dss, &self.algs)
	}
	fn verify_tls13_signature(
		&self,
		message: &[u8],
		cert: &rustls::pki_types::CertificateDer<'_>,
		dss: &rustls::DigitallySignedStruct,
	) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
		rustls::crypto::verify_tls13_signature(message, cert, dss, &self.algs)
	}
	fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
		self.algs.supported_schemes()
	}
}

// Server-certificate verifier for the 10464 dial-out (the fetcher): the peer is
// another Luminum client, verified chain-to-root + validity against the stored
// anchor (config/server.crt) (docs/p2p.md 4.4). Hostname verification is
// replaced by this anchor check; the identity binding is the peer certificate
// CN == the source entry's UID (checked by the caller, docs/p2p.md 4.2).
#[derive(Debug)]
struct PeerChainVerifier {
	roots: rustls::RootCertStore,
	algs: rustls::crypto::WebPkiSupportedAlgorithms,
}

impl rustls::client::danger::ServerCertVerifier for PeerChainVerifier {
	fn verify_server_cert(
		&self,
		end_entity: &rustls::pki_types::CertificateDer<'_>,
		intermediates: &[rustls::pki_types::CertificateDer<'_>],
		_server_name: &rustls::pki_types::ServerName<'_>,
		_ocsp: &[u8],
		now: rustls::pki_types::UnixTime,
	) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
		let parsed = rustls::server::ParsedCertificate::try_from(end_entity)?;
		rustls::client::verify_server_cert_signed_by_trust_anchor(
			&parsed, &self.roots, intermediates, now, &self.algs.all,
		)?;
		Ok(rustls::client::danger::ServerCertVerified::assertion())
	}
	fn verify_tls12_signature(
		&self,
		message: &[u8],
		cert: &rustls::pki_types::CertificateDer<'_>,
		dss: &rustls::DigitallySignedStruct,
	) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
		rustls::crypto::verify_tls12_signature(message, cert, dss, &self.algs)
	}
	fn verify_tls13_signature(
		&self,
		message: &[u8],
		cert: &rustls::pki_types::CertificateDer<'_>,
		dss: &rustls::DigitallySignedStruct,
	) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
		rustls::crypto::verify_tls13_signature(message, cert, dss, &self.algs)
	}
	fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
		self.algs.supported_schemes()
	}
}

// Load the client certificate + key + trust anchor and build a rustls config.
// Returns (certs, key, roots, algs) or None (with a logged reason) when the
// endpoint is not yet certificated or the material is invalid.
fn load_tls_material(p: &P2P, what: &str) -> Option<(Vec<rustls::pki_types::CertificateDer<'static>>, rustls::pki_types::PrivatePkcs8KeyDer<'static>, rustls::RootCertStore, rustls::crypto::WebPkiSupportedAlgorithms)> {
	// The default crypto provider (aws-lc-rs, matching rumqttc's tokio-rustls)
	// must be installed before any rustls object is built.
	let _ = rustls::crypto::CryptoProvider::install_default(rustls::crypto::aws_lc_rs::default_provider());

	let crt_pem = match fs::read(format!("{}/config/client.crt", p.base)) {
		Ok(x) => x,
		Err(_) => {
			p.db(2, &format!("No client TLS certificate on file (config/client.crt); the {} is unavailable until the endpoint can generate a client certificate.", what));
			return None;
		}
	};
	let key_pem = match fs::read(format!("{}/config/client.key", p.base)) {
		Ok(x) => x,
		Err(err) => { p.db(1, &format!("Client TLS key unreadable (config/client.key): {}", err)); return None; }
	};
	let mut rd = std::io::Cursor::new(crt_pem);
	let certs: Vec<rustls::pki_types::CertificateDer<'static>> = rustls_pemfile::certs(&mut rd).filter_map(|c| c.ok()).collect();
	if certs.is_empty() {
		p.db(1, &format!("Client TLS certificate is not a valid PEM certificate (config/client.crt); the {} is unavailable.", what));
		return None;
	}
	let mut rd = std::io::Cursor::new(key_pem);
	let key = match rustls_pemfile::pkcs8_private_keys(&mut rd).next() {
		Some(Ok(k)) => k,
		_ => { p.db(1, &format!("Client TLS key is not a valid PKCS#8 PEM (config/client.key); the {} is unavailable.", what)); return None; }
	};
	let anchor_pem = match fs::read(format!("{}/config/server.crt", p.base)) {
		Ok(x) => x,
		Err(_) => { p.db(1, &format!("Server certificate not found (config/server.crt); the {} is unavailable.", what)); return None; }
	};
	let mut rd = std::io::Cursor::new(anchor_pem);
	let anchor = match rustls_pemfile::certs(&mut rd).next() {
		Some(Ok(a)) => a,
		_ => { p.db(1, &format!("Server certificate is not a valid PEM certificate (config/server.crt); the {} is unavailable.", what)); return None; }
	};
	let mut roots = rustls::RootCertStore::empty();
	if roots.add(anchor).is_err() {
		p.db(1, &format!("Server certificate is not a usable trust anchor (config/server.crt); the {} is unavailable.", what));
		return None;
	}
	let provider = match rustls::crypto::CryptoProvider::get_default() {
		Some(x) => x,
		None => { p.db(1, &format!("No default rustls crypto provider; the {} is unavailable.", what)); return None; }
	};
	let algs = provider.signature_verification_algorithms;
	Some((certs, key, roots, algs))
}

// Build the acceptor configuration (10704 seed + 10464 peer serving): the
// server-issued client certificate plus the anchor verifier. None when the
// endpoint is not yet certificated (the listener stays bound; sessions are
// refused until the certificate exists).
pub fn acceptor_config(p: &P2P) -> Option<Arc<rustls::ServerConfig>> {
	let (certs, key, roots, algs) = load_tls_material(p, "data channel")?;
	let config = rustls::ServerConfig::builder()
		.with_client_cert_verifier(Arc::new(ServerChainVerifier { roots, algs }))
		.with_single_cert(certs, key.into())
		.ok()?;
	Some(Arc::new(config))
}

// Build the 10464 dial-out configuration (the fetcher): the server-issued
// client certificate plus the anchor verifier. None when the endpoint is not
// yet certificated (the fetcher is unavailable until then; the 10704 seed path
// is unaffected).
pub fn client_config(p: &P2P) -> Option<Arc<rustls::ClientConfig>> {
	let (certs, key, roots, algs) = load_tls_material(p, "P2P dial-out")?;
	let config = rustls::ClientConfig::builder()
		.dangerous()
		.with_custom_certificate_verifier(Arc::new(PeerChainVerifier { roots, algs }))
		.with_client_auth_cert(certs, key.into())
		.ok()?;
	Some(Arc::new(config))
}

// --- Grant validation (docs/p2p.md 5.3, client side) ---------------------------

#[derive(Debug)]
struct GrantFile {
	fileid: u64,
	path: String,
	size: u64,
	sha256: String,
}

#[derive(Debug)]
struct ValidGrant {
	token: String,
	pkgid: u64,
	aid: String,
	files: Vec<GrantFile>,
	// The per-OS package command line (the grant's `pkgcmd` field) and its
	// completion timeout in seconds (`pkgcmd_secs`): the requester runs the
	// command in the package's install directory after the files land
	// (docs/p2p.md 5.1). None when the package carries no package command for
	// the OS (the files are installed but nothing is executed).
	pkgcmd: Option<String>,
	pkgcmd_secs: u64,
}

// The grant's install paths are server-assigned and sanitized at upload; this
// is the client-side re-validation (docs/p2p.md 11): relative, no ".."
// components, no absolute paths.
fn is_safe_rel_path(p: &str) -> bool {
	if p.is_empty() || p.starts_with('/') {
		return false;
	}
	!p.split('/').any(|c| c == "..")
}

// Parse the grant's data member into the file list (shared by the requester-
// and source-side validation).
fn parse_grant_files(data: &serde_json::Value) -> Result<Vec<GrantFile>, String> {
	let files_arr = match data.get("files").and_then(|v| v.as_array()) {
		Some(a) if !a.is_empty() => a,
		_ => return Err(String::from("BAD_GRANT")),
	};
	let mut files = Vec::new();
	for f in files_arr {
		let fileid = match f.get("fileid").and_then(|v| v.as_u64()) {
			Some(id) => id,
			None => return Err(String::from("BAD_GRANT")),
		};
		let path = f.get("path").and_then(|v| v.as_str()).unwrap_or("").to_string();
		if !is_safe_rel_path(&path) {
			return Err(String::from("BAD_GRANT"));
		}
		let size = match f.get("size").and_then(|v| v.as_u64()) {
			Some(s) => s,
			None => return Err(String::from("BAD_GRANT")),
		};
		let sha = f.get("sha256").and_then(|v| v.as_str()).unwrap_or("").to_string();
		if sha.len() != 64 || !sha.chars().all(|c| c.is_ascii_hexdigit()) {
			return Err(String::from("BAD_GRANT"));
		}
		files.push(GrantFile { fileid, path, size, sha256: sha.to_ascii_lowercase() });
	}
	Ok(files)
}

// Validate a received transfer grant on the requester side (docs/p2p.md 5.3):
// server-signed, uid matches this endpoint, unexpired, token unused, file set
// well-formed. Returns the parsed grant or a machine-readable error code.
fn validate_grant(p: &P2P, env: &Envelope, now: i64) -> Result<ValidGrant, String> {
	if env.src != "server" || env.lumy != "core" || env.action != "p2pgrant" || env.status != "OK" {
		return Err(String::from("BAD_GRANT"));
	}
	if !verify_envelope(env, &p.srvpub) {
		return Err(String::from("BAD_GRANT"));
	}
	if env.uid != p.uid {
		return Err(String::from("UID_MISMATCH"));
	}
	let data = match &env.data {
		Some(d) => d,
		None => return Err(String::from("BAD_GRANT")),
	};
	let token = data.get("token").and_then(|v| v.as_str()).unwrap_or("").to_string();
	if !is_uuid4(&token) {
		return Err(String::from("BAD_GRANT"));
	}
	if token_seen(&p.ring, &token) {
		return Err(String::from("GRANT_USED"));
	}
	let exp = data.get("exp").and_then(|v| v.as_u64()).unwrap_or(0) as i64;
	if exp <= now {
		return Err(String::from("GRANT_EXPIRED"));
	}
	let pkgid = match data.get("pkgid").and_then(|v| v.as_u64()) {
		Some(x) if x > 0 => x,
		_ => return Err(String::from("BAD_GRANT")),
	};
	let aid = data.get("aid").and_then(|v| v.as_str()).unwrap_or("").to_string();
	let files = parse_grant_files(data)?;
	let pkgcmd = data.get("pkgcmd").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(|s| s.to_string());
	let pkgcmd_secs = data.get("pkgcmd_secs").and_then(|v| v.as_u64()).unwrap_or(300);
	Ok(ValidGrant { token, pkgid, aid, files, pkgcmd, pkgcmd_secs })
}

// Validate a transfer grant on the serving side (docs/p2p.md 5.3, items 3-5):
// server-signed, unexpired, token unused on this endpoint. Unlike the
// requester-side validate_grant, the grant's uid is the REQUESTER's (not this
// endpoint's), so the uid==local check is omitted; the channel-identity check
// (peer cert UID == grant uid) is done by the caller.
fn validate_grant_for_serving(p: &P2P, env: &Envelope, now: i64) -> Result<ValidGrant, String> {
	if env.src != "server" || env.lumy != "core" || env.action != "p2pgrant" || env.status != "OK" {
		return Err(String::from("BAD_GRANT"));
	}
	if !verify_envelope(env, &p.srvpub) {
		return Err(String::from("BAD_GRANT"));
	}
	let data = match &env.data {
		Some(d) => d,
		None => return Err(String::from("BAD_GRANT")),
	};
	let token = data.get("token").and_then(|v| v.as_str()).unwrap_or("").to_string();
	if !is_uuid4(&token) {
		return Err(String::from("BAD_GRANT"));
	}
	if token_seen(&p.ring, &token) {
		return Err(String::from("GRANT_USED"));
	}
	let exp = data.get("exp").and_then(|v| v.as_u64()).unwrap_or(0) as i64;
	if exp <= now {
		return Err(String::from("GRANT_EXPIRED"));
	}
	let pkgid = match data.get("pkgid").and_then(|v| v.as_u64()) {
		Some(x) if x > 0 => x,
		_ => return Err(String::from("BAD_GRANT")),
	};
	let aid = data.get("aid").and_then(|v| v.as_str()).unwrap_or("").to_string();
	let files = parse_grant_files(data)?;
	// The serving side never runs the package command; the fields are parsed
	// for struct consistency but unused here.
	let pkgcmd = data.get("pkgcmd").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(|s| s.to_string());
	let pkgcmd_secs = data.get("pkgcmd_secs").and_then(|v| v.as_u64()).unwrap_or(300);
	Ok(ValidGrant { token, pkgid, aid, files, pkgcmd, pkgcmd_secs })
}

// --- Reports (docs/p2p.md 6.2, 10) ---------------------------------------------

// Publish a core/report envelope on the per-UID resp topic. Terminal reports
// (qos1) fall back to the out-queue when the control channel is down
// (protocol 9.1); progress reports are loss-tolerant and dropped.
pub fn publish_report(p: &P2P, data: serde_json::Value, qos1: bool) {
	let mut env = new_envelope("client", &p.uid, "core", "report", "OK", Some(data));
	sign_envelope(&mut env, &p.seed);
	let bytes = match serde_json::to_vec(&env) {
		Ok(b) => b,
		Err(err) => { p.db(1, &format!("Unable to serialize report: {}", err)); return; }
	};
	let client = p.mqtt.lock().unwrap().clone();
	if let Some(client) = client {
		if p.connected.load(Ordering::SeqCst) {
			let qos = if qos1 { rumqttc::QoS::AtLeastOnce } else { rumqttc::QoS::AtMostOnce };
			let topic = p.resp_topic.clone();
			if p.handle.block_on(client.publish(topic, qos, false, bytes)).is_ok() {
				return;
			}
		}
	}
	if qos1 {
		// Terminal report with the control channel down: hand it to the
		// client's out-queue (the platform client provides this via the
		// logger-adjacent hook). The report is signed and serialized here; the
		// client's queue_alert re-publishes it on reconnect.
		queue_terminal_report(&env);
	}
}

// The out-queue hook: the platform client registers a function that enqueues a
// signed terminal report for re-publish on reconnect (protocol 9.1). When no
// hook is registered (e.g. in a unit test) the report is dropped - the terminal
// event is best-effort when the control channel is down.
static QUEUE_REPORT: std::sync::OnceLock<std::sync::Mutex<Box<dyn Fn(&Envelope) + Send + Sync>>> = std::sync::OnceLock::new();

pub fn set_queue_report_hook(f: Box<dyn Fn(&Envelope) + Send + Sync>) {
	let _ = QUEUE_REPORT.set(std::sync::Mutex::new(f));
}

fn queue_terminal_report(env: &Envelope) {
	if let Some(q) = QUEUE_REPORT.get() {
		q.lock().unwrap()(env);
	}
}

// --- The session ----------------------------------------------------------------

// Read one raw data frame: 4-byte big-endian length + bytes. A zero-length
// frame terminates the file's stream (docs/p2p.md 6). Returns Ok(None) at EOF,
// Ok(Some(bytes)) for a chunk, Err on failure.
fn raw_frame_read<R: Read>(r: &mut R) -> io::Result<Option<Vec<u8>>> {
	let mut lenbuf = [0u8; 4];
	r.read_exact(&mut lenbuf)?;
	let len = u32::from_be_bytes(lenbuf) as usize;
	if len == 0 {
		return Ok(None);
	}
	if len > P2P_CHUNK_MAX {
		return Err(io::Error::new(io::ErrorKind::InvalidData, "raw frame exceeds the maximum size"));
	}
	let mut buf = vec![0u8; len];
	r.read_exact(&mut buf)?;
	Ok(Some(buf))
}

// Write one raw data frame: 4-byte big-endian length + bytes. A zero-length
// frame terminates the file's stream (docs/p2p.md 6).
fn raw_frame_write<W: Write>(w: &mut W, bytes: &[u8]) -> io::Result<()> {
	let len = (bytes.len() as u32).to_be_bytes();
	w.write_all(&len)?;
	if !bytes.is_empty() {
		w.write_all(bytes)?;
	}
	w.flush()?;
	Ok(())
}

// Lowercase hex of a digest.
fn hex_of(bytes: &[u8]) -> String {
	let mut s = String::with_capacity(bytes.len() * 2);
	for b in bytes {
		s.push_str(&format!("{:02x}", b));
	}
	s
}

// Receive one file: read the source's p2pfetch response, stream the raw frames
// into the staging path, verify size + SHA-256, and move the file to its final
// path under Packages/. Returns Ok(()) on success, Err(code) otherwise; the
// staged file is deleted on a hash mismatch. Generic over the stream so both
// the 10704 seed path (ServerConnection) and the 10464 peer path
// (ClientConnection) share it. $verify_resp is Some(pubkey) when the source's
// response must be signature-verified (the 10704 server), None when the
// response is authenticated by the mutual-TLS channel identity instead (a
// 10464 peer, whose key this endpoint does not hold - docs/p2p.md 4.2, 5.3).
// $srcuid is the source's UID for the progress reports (0 = server). $srcip is
// the source's IP address, logged (debug level only, via p.log) so an operator
// running with -d / server-setdebug can see which peer is feeding each file and
// how the download is progressing.
fn receive_file<R: Read + Write>(
	p: &P2P,
	tls: &mut R,
	token: &str,
	pkgid: u64,
	file: &GrantFile,
	verify_resp: Option<&[u8; 32]>,
	srcuid: u64,
	srcip: &str,
	aid: &str,
) -> Result<(), String> {
	// Per-file handshake: the source's p2pfetch response.
	let resp = match frame_read(tls) {
		Ok(e) => e,
		Err(err) => return Err(format!("STREAM_ERROR: {}", err)),
	};
	let sig_ok = match verify_resp {
		Some(pk) => verify_envelope(&resp, pk),
		None => true,
	};
	if resp.lumy != "core" || resp.action != "p2pfetch" || resp.status != "OK"
		|| !sig_ok
		|| resp.data.as_ref().and_then(|d| d.get("token")).and_then(|v| v.as_str()) != Some(token)
		|| resp.data.as_ref().and_then(|d| d.get("fileid")).and_then(|v| v.as_u64()) != Some(file.fileid)
	{
		return Err(String::from("BAD_GRANT"));
	}

	// Debug: which peer is feeding this file (the source IP, logged so an
	// operator running with -d / server-setdebug can track the transfer).
	p.db(0, &format!("P2P: fetching file {} ({} bytes) from {} (source uid {})", file.fileid, file.size, srcip, srcuid));

	// Stage under Downloads/{token}/{path}.
	let stage_dir = format!("{}/Downloads/{}", p.base, token);
	let stage_path = format!("{}/{}", stage_dir, file.path);
	if let Some(parent) = Path::new(&stage_path).parent() {
		fs::create_dir_all(parent).map_err(|e| format!("STAGING_ERROR: {}", e))?;
	}
	let mut out = fs::File::create(&stage_path).map_err(|e| format!("STAGING_ERROR: {}", e))?;
	let mut hasher = Sha256::new();
	let mut received: u64 = 0;
	let mut last_report = Instant::now();
	let mut last_report_pct: u64 = 0;
	loop {
		match raw_frame_read(tls) {
			Ok(Some(chunk)) => {
				out.write_all(&chunk).map_err(|e| format!("STAGING_ERROR: {}", e))?;
				hasher.update(&chunk);
				received += chunk.len() as u64;
				let pct = if file.size > 0 { received * 100 / file.size } else { 100 };
				let due = last_report.elapsed() >= Duration::from_secs(P2P_PROGRESS_EVERY_SECS)
					|| pct.saturating_sub(last_report_pct) >= P2P_PROGRESS_EVERY_PCT;
				if due {
					last_report = Instant::now();
					last_report_pct = pct;
					// Debug: per-file download progress, with the source IP, at
					// the same cadence as the MQTT progress report.
					p.db(0, &format!("P2P: file {} from {}: {}% ({} / {} bytes)", file.fileid, srcip, pct, received, file.size));
					publish_report(
						p,
						serde_json::json!({
							"event": "p2p_progress",
							"aid": aid,
							"fileid": file.fileid,
							"state": "FETCHING",
							"received": received,
							"total": file.size,
							"srcuid": srcuid,
						}),
						false,
					);
				}
			}
			Ok(None) => break, // zero-length frame: EOF
			Err(err) => return Err(format!("STREAM_ERROR: {}", err)),
		}
	}
	out.flush().ok();
	drop(out);

	// Verify total size and SHA-256 (docs/p2p.md 6). A mismatch aborts the
	// session: the staged file is deleted, nothing is installed.
	let digest = hex_of(&hasher.finalize());
	if received != file.size || digest != file.sha256 {
		let _ = fs::remove_file(&stage_path);
		return Err(String::from("HASH_MISMATCH"));
	}

	// Install under Packages/{pkgid}/{path} and record the manifest row.
	let final_dir = format!("{}/Packages/{}", p.base, pkgid);
	let final_path = format!("{}/{}", final_dir, file.path);
	if let Some(parent) = Path::new(&final_path).parent() {
		fs::create_dir_all(parent).map_err(|e| format!("INSTALL_ERROR: {}", e))?;
	}
	fs::rename(&stage_path, &final_path).map_err(|e| format!("INSTALL_ERROR: {}", e))?;
	manifest_upsert(&p.base, p.osplat, file.fileid as i64, pkgid as i64, &file.path, file.size as i64, &file.sha256);
	Ok(())
}

// --- Package command + action log (docs/p2p.md 5.1) ----------------------------

// Run the package's package command line (the grant's `pkgcmd` field) in the
// package's install directory (Packages/{pkgid}/). The command line is run
// through the platform shell (sh -c on Linux/macOS, cmd.exe /c on Windows) so
// the full command line (pipes, redirects, ...) is honored, with the package
// directory as the working directory (the command references its installed
// files by relative path). Bounded by the completion timeout (pkgcmd_secs).
// Returns (exit_code, stdout, stderr, timed_out, spawn_err): spawn_err is
// non-empty when the command could not be started (the other fields are then
// empty/zero), and timed_out is set when the completion timeout elapsed.
fn run_package_command(p: &P2P, pkgid: u64, command: &str, pkgcmd_secs: u64) -> (i32, String, String, bool, String) {
	let cwd = format!("{}/Packages/{}", p.base, pkgid);
	if !Path::new(&cwd).is_dir() {
		return (-1, String::new(), String::new(), false, format!("install directory missing: {}", cwd));
	}
	let osplat = p.osplat;
	// The session handlers run on their own (non-tokio) threads, so block_on
	// is safe here (the same pattern publish_report uses for the MQTT client).
	let result = p.handle.block_on(async move {
		use std::process::Stdio;
		use tokio::process::Command;
		let mut cmd = if osplat == "Windows" {
			Command::new("cmd.exe")
		} else {
			Command::new("sh")
		};
		cmd.arg(if osplat == "Windows" { "/c" } else { "-c" }).arg(command);
		cmd.current_dir(&cwd);
		cmd.stdin(Stdio::null());
		cmd.stdout(Stdio::piped());
		cmd.stderr(Stdio::piped());
		cmd.kill_on_drop(true);
		let fut = async {
			let child = cmd.spawn()?;
			child.wait_with_output().await
		};
		match tokio::time::timeout(Duration::from_secs(pkgcmd_secs), fut).await {
			Ok(Ok(out)) => Some(Ok(out)),
			Ok(Err(e)) => Some(Err(e)),
			Err(_) => None,   // the completion timeout elapsed
		}
	});
	match result {
		Some(Ok(out)) => {
			let code = out.status.code().unwrap_or(-1);
			let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
			let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
			(code, stdout, stderr, false, String::new())
		}
		Some(Err(e)) => (-1, String::new(), String::new(), false, format!("could not start the package command: {}", e)),
		None => (-1, String::new(), String::new(), true, String::new()),
	}
}

// Write the per-action log to Actions/{aid}.log: the command executed, its
// output, and any errors during the process. The Actions directory is created
// on demand (the installer also creates it alongside Packages/ and
// Downloads/). The log is the endpoint's record of the action for the
// operator; the console does not read it.
fn write_action_log(p: &P2P, valid: &ValidGrant, srcuid: u64, command: &str, code: i32, stdout: &str, stderr: &str, timed_out: bool, spawn_err: &str) {
	let actions_dir = format!("{}/Actions", p.base);
	if fs::create_dir_all(&actions_dir).is_err() {
		p.db(1, &format!("Unable to create the Actions directory (action {}, {})", valid.aid, actions_dir));
		return;
	}
	let path = format!("{}/{}.log", actions_dir, valid.aid);
	let src = if srcuid == 0 { "server".to_string() } else { format!("peer UID {}", srcuid) };
	let mut s = String::new();
	s.push_str("=== Luminum Action Log ===\n");
	s.push_str(&format!("Action ID: {}\n", valid.aid));
	s.push_str(&format!("Package ID: {}\n", valid.pkgid));
	s.push_str(&format!("OS: {}\n", p.osplat));
	s.push_str(&format!("Timestamp: {}\n", Local::now().format("%Y-%m-%dT%H:%M:%S%z")));
	s.push_str(&format!("Source: {}\n", src));
	s.push_str("Files:\n");
	for f in &valid.files {
		s.push_str(&format!("  - {} ({} bytes, sha256 {})\n", f.path, f.size, f.sha256));
	}
	s.push_str("--- Package Command ---\n");
	s.push_str(&format!("{}\n", command));
	if !spawn_err.is_empty() {
		s.push_str("--- Error ---\n");
		s.push_str(&format!("{}\n", spawn_err));
	} else {
		s.push_str("--- Output (stdout) ---\n");
		s.push_str(&format!("{}\n", stdout));
		s.push_str("--- Errors (stderr) ---\n");
		s.push_str(&format!("{}\n", stderr));
		s.push_str("--- Result ---\n");
		if timed_out {
			s.push_str(&format!("TIMED OUT after {}s\n", valid.pkgcmd_secs));
		} else {
			s.push_str(&format!("Exit code: {}\n", code));
		}
	}
	if fs::write(&path, s).is_err() {
		p.db(1, &format!("Unable to write the action log (action {}, {})", valid.aid, path));
	} else {
		p.db(0, &format!("Action log written (action {}, {})", valid.aid, path));
	}
}

// Run the package's package command (if any) and write the per-action log.
// Called after all files are installed (the seed and peer paths). When the
// package carries no package command for the OS, the log records that (the
// files are installed but nothing is executed). Returns a short outcome string
// for the client log.
fn run_action(p: &P2P, valid: &ValidGrant, srcuid: u64) -> String {
	match &valid.pkgcmd {
		None => {
			write_action_log(p, valid, srcuid, "(none - the package carries no package command for this OS)", 0, "", "", false, "");
			String::from("no package command (files installed only)")
		}
		Some(command) => {
			p.db(0, &format!("Running the package command (action {}, {}s timeout): {}", valid.aid, valid.pkgcmd_secs, command));
			let (code, stdout, stderr, timed_out, spawn_err) = run_package_command(p, valid.pkgid, command, valid.pkgcmd_secs);
			write_action_log(p, valid, srcuid, command, code, &stdout, &stderr, timed_out, &spawn_err);
			if !spawn_err.is_empty() {
				return format!("package command failed to start: {}", spawn_err);
			}
			if timed_out {
				return format!("package command timed out after {}s", valid.pkgcmd_secs);
			}
			if code == 0 {
				String::from("package command completed (exit 0)")
			} else {
				format!("package command exited with code {}", code)
			}
		}
	}
}

// --- The 10704 seed session (this endpoint is the requester) ------------------

// The 10704 inbound data session (docs/p2p.md 3, 6; protocol 8.3, 8.4). Runs on
// its own thread per connection; the caller owns a `P2P` clone for the thread.
pub fn handle_data_session(p: &P2P, stream: TcpStream, config: Arc<rustls::ServerConfig>) {
	stream.set_read_timeout(Some(P2P_IO_TIMEOUT)).ok();
	stream.set_write_timeout(Some(P2P_IO_TIMEOUT)).ok();
	// The source's IP (the server, for the seed path), captured before the
	// stream is moved into the TLS layer; logged (debug only) per file.
	let srcip = stream.peer_addr().map(|a| a.ip().to_string()).unwrap_or_else(|_| String::from("unknown"));
	// The TLS handshake (1.2 or 1.3) completes transparently on the first
	// read/write through the StreamOwned (rustls 0.23 has no blocking acceptor
	// helper).
	let conn = match rustls::ServerConnection::new(config) {
		Ok(c) => c,
		Err(err) => { p.db(2, &format!("Data channel: unable to start the TLS session: {}", err)); return; }
	};
	let mut tls = rustls::StreamOwned::new(conn, stream);

	// The grant: server-signed, presented verbatim as the first frame.
	let grant = match frame_read(&mut tls) {
		Ok(e) => e,
		Err(err) => { p.db(2, &format!("Data channel: unable to read the grant frame: {}", err)); return; }
	};
	let valid = match validate_grant(p, &grant, Local::now().timestamp()) {
		Ok(g) => g,
		Err(code) => {
			p.db(1, &format!("Data channel: grant rejected ({}); closing the session", code));
			let token = grant.data.as_ref().and_then(|d| d.get("token")).and_then(|v| v.as_str()).unwrap_or("");
			let mut resp = new_envelope("client", &p.uid, "core", "p2pfetch", "ERR", Some(serde_json::json!({ "token": token })));
			resp.err = Some(code.clone());
			sign_envelope(&mut resp, &p.seed);
			frame_write(&mut tls, &resp).ok();
			return;
		}
	};
	p.db(3, &format!("Data channel: grant {} accepted (action {}, {} file(s), package {})", valid.token, valid.aid, valid.files.len(), valid.pkgid));

	// Handshake response: the file sizes, signed by this endpoint.
	let sizes: Vec<u64> = valid.files.iter().map(|f| f.size).collect();
	let mut resp = new_envelope("client", &p.uid, "core", "p2pfetch", "OK", Some(serde_json::json!({ "token": valid.token, "files": sizes })));
	sign_envelope(&mut resp, &p.seed);
	if frame_write(&mut tls, &resp).is_err() {
		p.db(2, "Data channel: unable to write the handshake response");
		return;
	}

	// Receive the files in grant order.
	for file in &valid.files {
		// Per-file request: signed by this endpoint (the requester).
		let mut req = new_envelope("client", &p.uid, "core", "p2pfetch", "OK", Some(serde_json::json!({ "token": valid.token, "fileid": file.fileid })));
		sign_envelope(&mut req, &p.seed);
		if frame_write(&mut tls, &req).is_err() {
			fail_session(p, &mut tls, &valid.token, valid.pkgid, &valid.aid, "STREAM_ERROR");
			return;
		}
		if let Err(code) = receive_file(p, &mut tls, &valid.token, valid.pkgid, file, Some(&p.srvpub), 0, &srcip, &valid.aid) {
			fail_session(p, &mut tls, &valid.token, valid.pkgid, &valid.aid, &code);
			return;
		}
	}

	// Session complete: report the outcome and consume the token.
	let fileids: Vec<u64> = valid.files.iter().map(|f| f.fileid).collect();
	publish_report(p, serde_json::json!({
		"event": "p2p_fetch_ok",
		"token": valid.token,
		"pkgid": valid.pkgid,
		"srcuid": 0,
		"files": fileids,
	}), true);
	token_consume(&p.ring, &valid.token);
	// The staging tree is per token; the files are installed now, remove it.
	let stage_dir = format!("{}/Downloads/{}", p.base, &valid.token);
	fs::remove_dir_all(&stage_dir).ok();
	p.db(0, &format!("Data channel: package {} received (action {}, {} file(s), grant {})", valid.pkgid, valid.aid, valid.files.len(), valid.token));
	// Run the package's package command (if any) and write the per-action log
	// (docs/p2p.md 5.1). The transfer is already reported complete (the files
	// are installed and the requester is now a holder); the package command is
	// a separate step bounded by the completion timeout.
	let outcome = run_action(p, &valid, 0);
	p.db(0, &format!("Data channel: package {} install (action {}): {}", valid.pkgid, valid.aid, outcome));
}

// Fail the session: answer the source's ERR, clean the per-token staging tree,
// report p2p_fetch_fail (terminal, out-queue backed), and consume the token (a
// failed walk consumes the grant, docs/p2p.md 7.2; a re-pushed grant with the
// same token is refused on this endpoint).
fn fail_session(p: &P2P, tls: &mut rustls::StreamOwned<rustls::ServerConnection, TcpStream>, token: &str, pkgid: u64, aid: &str, err: &str) {
	p.db(1, &format!("Data channel: session failed (action {}, {}); reporting p2p_fetch_fail", aid, err));
	let mut resp = new_envelope("client", &p.uid, "core", "p2pfetch", "ERR", Some(serde_json::json!({ "token": token })));
	resp.err = Some(err.to_string());
	sign_envelope(&mut resp, &p.seed);
	frame_write(tls, &resp).ok();
	// The staging tree is per token; remove it whole.
	let stage_dir = format!("{}/Downloads/{}", p.base, token);
	fs::remove_dir_all(&stage_dir).ok();
	publish_report(p, serde_json::json!({
		"event": "p2p_fetch_fail",
		"token": token,
		"pkgid": pkgid,
		"srcuid": 0,
		"err": err,
	}), true);
	token_consume(&p.ring, token);
}

// ---------------------------------------------------------------------------
// P2P peer channel (10464) - the serving and fetching paths (docs/p2p.md 6,
// 8.1; protocol 8.4). The 10704 handler above is the seed path (this endpoint
// is the requester, the server is the source). On 10464 both roles exist:
// this endpoint serves a peer's grant (handle_peer_session) and fetches from
// a peer source (fetch_from_source / p2p_fetch_walk). Identity is bound by
// mutual TLS: the peer's certificate CN must equal the grant's requester UID
// (serving) or the source entry's UID (fetching) - docs/p2p.md 4.2.
// ---------------------------------------------------------------------------

// Answer a source-side refusal on 10464: a p2pfetch ERR envelope carrying the
// machine-readable code, then close.
fn peer_refuse(p: &P2P, tls: &mut rustls::StreamOwned<rustls::ServerConnection, TcpStream>, token: &str, code: &str) {
	let mut resp = new_envelope("client", &p.uid, "core", "p2pfetch", "ERR", Some(serde_json::json!({ "token": token })));
	resp.err = Some(code.to_string());
	sign_envelope(&mut resp, &p.seed);
	frame_write(tls, &resp).ok();
}

// The 10464 peer session: this endpoint is the SOURCE. A peer (requester)
// dials in over mutual TLS and presents the server-signed grant; this endpoint
// runs the source-side checklist (docs/p2p.md 5.3) and serves the grant's
// files from the local Packages/ tree. Runs on its own thread per connection.
// $serving is the shared 1-concurrent-session gate.
pub fn handle_peer_session(p: &P2P, stream: TcpStream, config: Arc<rustls::ServerConfig>, serving: Arc<AtomicUsize>) {
	stream.set_read_timeout(Some(P2P_IO_TIMEOUT)).ok();
	stream.set_write_timeout(Some(P2P_IO_TIMEOUT)).ok();
	let conn = match rustls::ServerConnection::new(config) {
		Ok(c) => c,
		Err(err) => { p.db(2, &format!("P2P: unable to start the TLS session: {}", err)); return; }
	};
	let mut tls = rustls::StreamOwned::new(conn, stream);

	// One concurrent serving session (docs/p2p.md 8.1): excess connections are
	// refused with ERR BUSY. The slot is held for the whole session.
	if serving.fetch_add(1, Ordering::SeqCst) >= 1 {
		p.db(3, "P2P: a serving session is already in progress; refusing the connection (BUSY)");
		peer_refuse(p, &mut tls, "", "BUSY");
		serving.fetch_sub(1, Ordering::SeqCst);
		return;
	}

	// The grant: server-signed, presented by the requester as the first frame.
	let grant = match frame_read(&mut tls) {
		Ok(e) => e,
		Err(err) => { p.db(2, &format!("P2P: unable to read the grant frame: {}", err)); serving.fetch_sub(1, Ordering::SeqCst); return; }
	};
	let grant_token = grant.data.as_ref().and_then(|d| d.get("token")).and_then(|v| v.as_str()).unwrap_or("").to_string();

	// Item 2: the channel identity is bound to the grant - the peer's
	// certificate CN must equal the grant's requester UID (docs/p2p.md 4.2).
	let peer_uid = peer_cert_uid(tls.conn.peer_certificates());
	if peer_uid.as_deref() != Some(grant.uid.as_str()) {
		p.db(1, &format!("P2P: peer certificate UID {:?} != grant requester UID {}; refusing", peer_uid, grant.uid));
		peer_refuse(p, &mut tls, &grant_token, "UID_MISMATCH");
		serving.fetch_sub(1, Ordering::SeqCst);
		return;
	}

	// Items 3-5: the grant is server-signed, unexpired, and the token is
	// unused on this endpoint.
	let valid = match validate_grant_for_serving(p, &grant, Local::now().timestamp()) {
		Ok(g) => g,
		Err(code) => {
			p.db(1, &format!("P2P: grant rejected ({})", code));
			peer_refuse(p, &mut tls, &grant_token, &code);
			serving.fetch_sub(1, Ordering::SeqCst);
			return;
		}
	};

	// Item 6: every fileid in the grant is in the local manifest with matching
	// size + sha256 (a holder whose copy was modified locally cannot serve it).
	// Resolve each file to its on-disk path (Packages/{pkgid}/{path}).
	let mut resolved: Vec<(u64, String)> = Vec::new();   // (fileid, on-disk path)
	for file in &valid.files {
		match manifest_lookup(&p.base, file.fileid as i64) {
			Some((mpkgid, _mos, mpath, msize, msha)) => {
				if msize as u64 != file.size || msha != file.sha256 {
					p.db(1, &format!("P2P: manifest mismatch for fileid {} (size {} vs {}, sha {} vs {}); refusing", file.fileid, file.size, msize, file.sha256, msha));
					peer_refuse(p, &mut tls, &valid.token, "FILE_MISMATCH");
					serving.fetch_sub(1, Ordering::SeqCst);
					return;
				}
				let full = format!("{}/Packages/{}/{}", p.base, mpkgid, mpath);
				if !Path::new(&full).is_file() {
					p.db(1, &format!("P2P: manifest row for fileid {} but no file at {}; refusing", file.fileid, full));
					peer_refuse(p, &mut tls, &valid.token, "FILE_MISSING");
					serving.fetch_sub(1, Ordering::SeqCst);
					return;
				}
				resolved.push((file.fileid, full));
			}
			None => {
				p.db(1, &format!("P2P: fileid {} not in the local manifest; refusing", file.fileid));
				peer_refuse(p, &mut tls, &valid.token, "FILE_MISSING");
				serving.fetch_sub(1, Ordering::SeqCst);
				return;
			}
		}
	}
	p.db(3, &format!("P2P: grant {} accepted as source ({} file(s), package {})", valid.token, valid.files.len(), valid.pkgid));

	// Handshake response: the file sizes, signed by this endpoint.
	let sizes: Vec<u64> = valid.files.iter().map(|f| f.size).collect();
	let mut resp = new_envelope("client", &p.uid, "core", "p2pfetch", "OK", Some(serde_json::json!({ "token": valid.token, "files": sizes })));
	sign_envelope(&mut resp, &p.seed);
	if frame_write(&mut tls, &resp).is_err() {
		p.db(2, "P2P: unable to write the handshake response");
		serving.fetch_sub(1, Ordering::SeqCst);
		return;
	}

	// Serve the files in grant order.
	let mut served = 0;
	for (fileid, full) in &resolved {
		// Per-file request from the requester: {token, fileid}. The requester's
		// identity is already bound by the mutual-TLS channel (item 2), so the
		// request's signature is not re-verified here (docs/p2p.md 5.3).
		let req = match frame_read(&mut tls) {
			Ok(e) => e,
			Err(err) => { p.db(2, &format!("P2P: unable to read the per-file request: {}", err)); break; }
		};
		if req.lumy != "core" || req.action != "p2pfetch"
			|| req.data.as_ref().and_then(|d| d.get("token")).and_then(|v| v.as_str()) != Some(valid.token.as_str())
			|| req.data.as_ref().and_then(|d| d.get("fileid")).and_then(|v| v.as_u64()) != Some(*fileid)
		{
			p.db(1, "P2P: per-file request out of sequence or malformed; closing");
			break;
		}
		// Per-file response: {token, fileid, status, size}.
		let size = fs::metadata(full).map(|m| m.len()).unwrap_or(0);
		let mut okresp = new_envelope("client", &p.uid, "core", "p2pfetch", "OK", Some(serde_json::json!({ "token": valid.token, "fileid": fileid, "size": size })));
		sign_envelope(&mut okresp, &p.seed);
		if frame_write(&mut tls, &okresp).is_err() {
			p.db(2, "P2P: unable to write the per-file response");
			break;
		}
		// Stream the file in raw chunks (<= 1 MiB), then the zero-length EOF.
		let mut fh = match fs::File::open(full) {
			Ok(f) => f,
			Err(err) => { p.db(1, &format!("P2P: unable to open {} for serving: {}", full, err)); break; }
		};
		let mut buf = vec![0u8; 1024 * 1024];
		let mut stream_ok = true;
		loop {
			match fh.read(&mut buf) {
				Ok(0) => break,   // EOF
				Ok(n) => {
					if raw_frame_write(&mut tls, &buf[..n]).is_err() {
						p.db(2, "P2P: chunk write failed (requester disconnected?)");
						stream_ok = false;
						break;
					}
				}
				Err(err) => { p.db(1, &format!("P2P: read error serving {}: {}", full, err)); stream_ok = false; break; }
			}
		}
		if !stream_ok { break; }
		if raw_frame_write(&mut tls, &[]).is_err() {
			p.db(2, "P2P: EOF frame write failed");
			break;
		}
		served += 1;
	}

	// Consume the token (a completed serving session uses the grant) and
	// release the session slot.
	token_consume(&p.ring, &valid.token);
	serving.fetch_sub(1, Ordering::SeqCst);
	p.db(0, &format!("P2P: served package {} to requester {} ({} file(s), grant {})", valid.pkgid, grant.uid, served, valid.token));
}

// Dial out to a peer source's 10464 and run the grant session (this endpoint
// is the REQUESTER, docs/p2p.md 6, 8.1; protocol 8.4): present the grant,
// receive the files, verify, and install. Returns Ok(()) on success,
// Err(code) otherwise; the per-token staging tree is removed by the caller on
// failure.
fn fetch_from_source(
	p: &P2P,
	config: &Arc<rustls::ClientConfig>,
	src_ip: &str,
	src_port: u16,
	expected_uid: &str,
	grant: &Envelope,
	valid: &ValidGrant,
) -> Result<(), String> {
	let addr: SocketAddr = match format!("{}:{}", src_ip, src_port).parse() {
		Ok(a) => a,
		Err(err) => return Err(format!("BAD_SOURCE: {}", err)),
	};
	let stream = match TcpStream::connect_timeout(&addr, P2P_CONNECT_TIMEOUT) {
		Ok(s) => s,
		Err(err) => return Err(format!("CONNECT_REFUSED: {}", err)),
	};
	stream.set_read_timeout(Some(P2P_IO_TIMEOUT)).ok();
	stream.set_write_timeout(Some(P2P_IO_TIMEOUT)).ok();

	let server_name = match rustls::pki_types::ServerName::try_from(src_ip.to_string()) {
		Ok(n) => n,
		Err(err) => return Err(format!("BAD_SOURCE: {}", err)),
	};
	let conn = match rustls::ClientConnection::new(config.clone(), server_name) {
		Ok(c) => c,
		Err(err) => return Err(format!("TLS_ERROR: {}", err)),
	};
	let mut tls = rustls::StreamOwned::new(conn, stream);

	// Present the grant (server-signed, forwarded verbatim).
	if frame_write(&mut tls, grant).is_err() {
		return Err(String::from("STREAM_ERROR"));
	}

	// The source's handshake response: {token, status, files: [sizes]}. A
	// source-side refusal carries the machine-readable code in err.
	let resp = match frame_read(&mut tls) {
		Ok(e) => e,
		Err(err) => return Err(format!("STREAM_ERROR: {}", err)),
	};
	if resp.lumy != "core" || resp.action != "p2pfetch" || resp.status != "OK"
		|| resp.data.as_ref().and_then(|d| d.get("token")).and_then(|v| v.as_str()) != Some(valid.token.as_str())
	{
		return Err(resp.err.clone().unwrap_or_else(|| String::from("BAD_GRANT")));
	}

	// The channel identity is bound to the source: the peer's certificate CN
	// must equal the source entry's UID (docs/p2p.md 4.2).
	let peer_uid = peer_cert_uid(tls.conn.peer_certificates());
	if peer_uid.as_deref() != Some(expected_uid) {
		return Err(String::from("UID_MISMATCH"));
	}

	// Receive the files in grant order.
	for file in &valid.files {
		// Per-file request: {token, fileid}, signed by this endpoint.
		let mut req = new_envelope("client", &p.uid, "core", "p2pfetch", "OK", Some(serde_json::json!({ "token": valid.token, "fileid": file.fileid })));
		sign_envelope(&mut req, &p.seed);
		if frame_write(&mut tls, &req).is_err() {
			return Err(String::from("STREAM_ERROR"));
		}
		if let Err(code) = receive_file(p, &mut tls, &valid.token, valid.pkgid, file, None, expected_uid.parse::<u64>().unwrap_or(0), src_ip, &valid.aid) {
			return Err(code);
		}
	}
	Ok(())
}

// Walk the grant's peer sources in order (docs/p2p.md 6.1): the first source
// that completes the session wins; a source that is down, busy, or fails
// mid-transfer is skipped to the next (the per-token staging tree is discarded
// on each failure). The server entry (uid 0, port 10704) is never dialed - it
// is the broker's push, served by the 10704 handler. On success the token is
// consumed and p2p_fetch_ok reported; on exhausting the peer list the token is
// consumed and p2p_fetch_fail reported (the broker re-mints and pushes,
// docs/p2p.md 7.2).
fn p2p_fetch_walk(p: &P2P, grant: &Envelope, valid: &ValidGrant) {
	let client_cfg = match client_config(p) {
		Some(c) => c,
		None => {
			p.db(1, "P2P: the dial-out is unavailable (no client certificate); the peer sources cannot be fetched");
			return;
		}
	};
	// The peer sources are the grant's sources[] entries with uid != 0 (the
	// server entry is the broker's push, not a dial-out target).
	let sources = grant.data.as_ref().and_then(|d| d.get("sources")).and_then(|v| v.as_array()).cloned().unwrap_or_default();
	let peers: Vec<serde_json::Value> = sources.iter().filter(|s| s.get("uid").and_then(|v| v.as_u64()).unwrap_or(0) != 0).cloned().collect();

	let mut last_err = String::from("NO_PEER_SOURCES");
	for src in &peers {
		let src_uid = src.get("uid").and_then(|v| v.as_u64()).unwrap_or(0);
		let src_ip = src.get("ip").and_then(|v| v.as_str()).unwrap_or("").to_string();
		let src_port = src.get("port").and_then(|v| v.as_u64()).unwrap_or(P2P_PEER_PORT as u64) as u16;
		p.db(3, &format!("P2P: fetching (action {}) from peer source UID {} at {}:{}", valid.aid, src_uid, src_ip, src_port));
		match fetch_from_source(p, &client_cfg, &src_ip, src_port, &format!("{}", src_uid), grant, valid) {
			Ok(()) => {
				// Success: report the outcome and consume the token.
				let fileids: Vec<u64> = valid.files.iter().map(|f| f.fileid).collect();
				publish_report(p, serde_json::json!({
					"event": "p2p_fetch_ok",
					"token": valid.token,
					"pkgid": valid.pkgid,
					"srcuid": src_uid,
					"files": fileids,
				}), true);
				token_consume(&p.ring, &valid.token);
				let stage_dir = format!("{}/Downloads/{}", p.base, &valid.token);
				fs::remove_dir_all(&stage_dir).ok();
				p.db(0, &format!("P2P: package {} received from peer UID {} (action {}, {} file(s), grant {})", valid.pkgid, src_uid, valid.aid, valid.files.len(), valid.token));
				// Run the package's package command (if any) and write the
				// per-action log (docs/p2p.md 5.1), as in the seed path.
				let outcome = run_action(p, valid, src_uid);
				p.db(0, &format!("P2P: package {} install (action {}): {}", valid.pkgid, valid.aid, outcome));
				return;
			}
			Err(err) => {
				p.db(1, &format!("P2P: source UID {} failed (action {}, {}); trying the next source", src_uid, valid.aid, err));
				last_err = err;
				// Discard this source's staged data before the next attempt.
				let stage_dir = format!("{}/Downloads/{}", p.base, &valid.token);
				fs::remove_dir_all(&stage_dir).ok();
			}
		}
	}

	// Every peer source failed (or there were none): consume the token and
	// report the failure. The broker re-mints a replacement grant (docs/p2p.md
	// 7.2); when no peer remains its list is the server entry alone, which the
	// broker pushes over 10704.
	publish_report(p, serde_json::json!({
		"event": "p2p_fetch_fail",
		"token": valid.token,
		"pkgid": valid.pkgid,
		"srcuid": 0,
		"err": last_err,
	}), true);
	token_consume(&p.ring, &valid.token);
	let stage_dir = format!("{}/Downloads/{}", p.base, &valid.token);
	fs::remove_dir_all(&stage_dir).ok();
	p.db(1, &format!("P2P: all peer sources failed for grant {} (action {}, {}); reported p2p_fetch_fail", valid.token, valid.aid, last_err));
}

// Trigger the P2P fetcher for a grant-form deploy command (docs/p2p.md 8.1):
// parse the grant embedded in the command's ref, run the requester-side
// validation, and - when the grant carries peer sources (uid != 0) - walk them
// on a blocking thread. A server-only grant (the broker's seed form) has no
// peer sources, so the fetcher does nothing: the broker's 10704 push serves it
// via the inbound data handler.
pub fn spawn_fetch(p: &P2P, cmd: &Envelope) {
	// The grant is embedded in the command's ref (protocol 8.4).
	let grant_val = cmd.data.as_ref().and_then(|d| d.get("ref")).and_then(|r| r.get("grant"));
	let Some(gv) = grant_val else { return; };
	let grant: Envelope = match serde_json::from_value(gv.clone()) {
		Ok(g) => g,
		Err(err) => {
			let aid = gv.get("data").and_then(|d| d.get("aid")).and_then(|v| v.as_str()).unwrap_or("unknown");
			p.db(1, &format!("P2P: unable to parse the deploy grant (action {}): {}", aid, err));
			return;
		}
	};
	// Requester-side validation (docs/p2p.md 5.3): server-signed, uid matches,
	// unexpired, token unused, file set well-formed.
	let valid = match validate_grant(p, &grant, Local::now().timestamp()) {
		Ok(g) => g,
		Err(code) => {
			let aid = grant.data.as_ref().and_then(|d| d.get("aid")).and_then(|v| v.as_str()).unwrap_or("unknown");
			p.db(1, &format!("P2P: deploy grant rejected (action {}, {}); the fetcher will not run", aid, code));
			return;
		}
	};
	// Peer sources only (uid != 0); a server-only grant is the seed path.
	let has_peers = grant.data.as_ref().and_then(|d| d.get("sources")).and_then(|v| v.as_array())
		.map(|s| s.iter().any(|e| e.get("uid").and_then(|v| v.as_u64()).unwrap_or(0) != 0))
		.unwrap_or(false);
	if !has_peers {
		return;   // seed path: the broker's 10704 push serves it
	}
	p.db(3, &format!("P2P: the deploy grant (action {}) carries peer sources; starting the fetcher", valid.aid));
	// The walk is blocking (TCP + file I/O); keep it off the async runtime.
	let p2 = p.clone();
	thread::spawn(move || {
		p2p_fetch_walk(&p2, &grant, &valid);
	});
}

// The one-shot p2p/have startup sync (docs/p2p.md 8.1, 10): after MQTT
// connect, publish the local manifest's fileids on the per-UID events topic so
// the server can rebuild CONTENT.PKGHOLDERS after a client or server restart.
// Loss-tolerant (QoS 0): a missed sync is repaired by the next restart, and the
// server's holder table is advisory (source selection).
pub async fn publish_have(p: &P2P) {
	let Some(client) = p.mqtt.lock().unwrap().clone() else { return; };
	let conn = match manifest_conn(&p.base) {
		Some(c) => c,
		None => return,   // no manifest yet; nothing to sync
	};
	let fileids: Vec<i64> = match conn.prepare("select FILEID from MANIFEST").ok() {
		Some(mut sth) => match sth.query_map([], |r| r.get(0)).ok() {
			Some(it) => it.filter_map(|r| r.ok()).collect(),
			None => return,
		},
		None => return,
	};
	conn.close().ok();
	if fileids.is_empty() {
		return;   // nothing held; no sync to publish
	}
	let mut env = new_envelope("client", &p.uid, "core", "p2p/have", "OK", Some(serde_json::json!({ "files": fileids })));
	sign_envelope(&mut env, &p.seed);
	let bytes = match serde_json::to_vec(&env) {
		Ok(b) => b,
		Err(err) => { p.db(1, &format!("Unable to serialize the p2p/have sync: {}", err)); return; }
	};
	match client.publish(&p.events_topic, rumqttc::QoS::AtMostOnce, false, bytes).await {
		Ok(_) => p.db(3, &format!("Published the p2p/have startup sync ({} file(s))", fileids.len())),
		Err(err) => p.db(2, &format!("p2p/have sync publish failed: {}", err)),
	}
}

// ---------------------------------------------------------------------------
// Unit tests (moved from the Linux client when the P2P logic moved here).
// ---------------------------------------------------------------------------
#[cfg(test)]
mod tests {
	use super::*;
	use ed25519_dalek::SigningKey;
	use luminum_core::uuid4;

	const SEED: [u8; 32] = [7u8; 32];
	const OTHER_SEED: [u8; 32] = [9u8; 32];

	fn pub_of(seed: [u8; 32]) -> [u8; 32] {
		SigningKey::from_bytes(&seed).verifying_key().to_bytes()
	}

	fn valid_files() -> serde_json::Value {
		serde_json::json!([
			{ "fileid": 1, "path": "bin/tool", "size": 100, "sha256": "ab".repeat(32) },
			{ "fileid": 2, "path": "lib/helper.so", "size": 200, "sha256": "cd".repeat(32) },
		])
	}

	// A grant envelope of the seed form (server-only source list), signed by
	// $seed.
	fn grant(uid: &str, token: &str, exp: i64, files: serde_json::Value, seed: &[u8; 32]) -> Envelope {
		let mut env = new_envelope("server", uid, "core", "p2pgrant", "OK", Some(serde_json::json!({
			"token": token,
			"pkgid": 7,
			"os": "Linux",
			"aid": "cmd-123",
			"files": files,
			"sources": [{ "uid": 0, "ip": "10.0.0.1", "port": 10704 }],
			"exp": exp,
		})));
		sign_envelope(&mut env, seed);
		env
	}

	// A P2P context for the requester-side validation tests: a throwaway base
	// path, no MQTT (reports are not exercised here), and the runtime handle
	// (requires a #[tokio::test] context).
	fn p2p(uid: &str, srvpub: [u8; 32], ring: TokenRing) -> P2P {
		p2p_with_base(uid, srvpub, ring, &format!("/tmp/luminum_p2p_test_{}", std::process::id()))
	}

	// A P2P context with an explicit base path (the package-command and
	// action-log tests need a real directory tree under it).
	fn p2p_with_base(uid: &str, srvpub: [u8; 32], ring: TokenRing, base: &str) -> P2P {
		P2P {
			base: base.to_string(),
			osplat: "Linux",
			uid: uid.to_string(),
			seed: SEED,
			srvpub,
			mqtt: Arc::new(Mutex::new(None)),
			connected: Arc::new(AtomicBool::new(false)),
			resp_topic: String::new(),
			events_topic: String::new(),
			ring,
			log: Arc::new(|_lvl, _msg| {}),
			handle: tokio::runtime::Handle::current(),
		}
	}

	#[test]
	fn safe_rel_path_cases() {
		assert!(is_safe_rel_path("bin/tool"));
		assert!(is_safe_rel_path("a/b/c"));
		assert!(is_safe_rel_path("a/..b/c"));   // a component that merely starts with ".."
		assert!(!is_safe_rel_path(""));
		assert!(!is_safe_rel_path("/abs"));
		assert!(!is_safe_rel_path("a/../b"));
		assert!(!is_safe_rel_path(".."));
	}

	#[tokio::test]
	async fn grant_valid() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let env = grant("42", &uuid4(), now + 300, valid_files(), &SEED);
		let g = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).expect("valid grant");
		assert_eq!(g.pkgid, 7);
		assert_eq!(g.aid, "cmd-123");
		assert_eq!(g.files.len(), 2);
		assert_eq!(g.files[0].fileid, 1);
		assert_eq!(g.files[1].path, "lib/helper.so");
	}

	#[tokio::test]
	async fn grant_bad_signature() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let env = grant("42", &uuid4(), now + 300, valid_files(), &OTHER_SEED);
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "BAD_GRANT");
	}

	#[tokio::test]
	async fn grant_wrong_uid() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let env = grant("99", &uuid4(), now + 300, valid_files(), &SEED);
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "UID_MISMATCH");
	}

	#[tokio::test]
	async fn grant_expired() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let env = grant("42", &uuid4(), now - 1, valid_files(), &SEED);
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "GRANT_EXPIRED");
	}

	#[tokio::test]
	async fn grant_used() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let token = uuid4();
		token_consume(&ring, &token);
		let env = grant("42", &token, now + 300, valid_files(), &SEED);
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "GRANT_USED");
	}

	#[tokio::test]
	async fn grant_unsafe_path() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let files = serde_json::json!([{ "fileid": 1, "path": "a/../../etc/passwd", "size": 10, "sha256": "ab".repeat(32) }]);
		let env = grant("42", &uuid4(), now + 300, files, &SEED);
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "BAD_GRANT");
	}

	#[tokio::test]
	async fn grant_wrong_action() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let mut env = grant("42", &uuid4(), now + 300, valid_files(), &SEED);
		env.action = String::from("p2pfetch");
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "BAD_GRANT");
	}

	#[tokio::test]
	async fn grant_empty_files() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let env = grant("42", &uuid4(), now + 300, serde_json::json!([]), &SEED);
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "BAD_GRANT");
	}

	#[tokio::test]
	async fn grant_bad_sha() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let files = serde_json::json!([{ "fileid": 1, "path": "bin/tool", "size": 10, "sha256": "zz".repeat(32) }]);
		let env = grant("42", &uuid4(), now + 300, files, &SEED);
		let err = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).unwrap_err();
		assert_eq!(err, "BAD_GRANT");
	}

	#[test]
	fn raw_frame_chunk_and_eof() {
		let mut buf = Vec::new();
		buf.extend_from_slice(&3u32.to_be_bytes());
		buf.extend_from_slice(b"abc");
		buf.extend_from_slice(&0u32.to_be_bytes());   // zero-length frame: EOF
		let mut r = std::io::Cursor::new(buf);
		assert_eq!(raw_frame_read(&mut r).unwrap(), Some(vec![b'a', b'b', b'c']));
		assert_eq!(raw_frame_read(&mut r).unwrap(), None);
	}

	#[test]
	fn raw_frame_oversized() {
		let mut buf = Vec::new();
		buf.extend_from_slice(&u32::MAX.to_be_bytes());
		let mut r = std::io::Cursor::new(buf);
		assert!(raw_frame_read(&mut r).is_err());
	}

	#[test]
	fn token_ring_consume() {
		let ring = token_ring_new();
		assert!(!token_seen(&ring, "t1"));
		token_consume(&ring, "t1");
		assert!(token_seen(&ring, "t1"));
		assert!(!token_seen(&ring, "t2"));
	}

	#[test]
	fn manifest_upsert_roundtrip() {
		let home = format!("/tmp/luminum_p2p_manifest_{}", std::process::id());
		manifest_upsert(&home, "Linux", 11, 7, "bin/tool", 100, &"ab".repeat(32));
		let conn = manifest_conn(&home).expect("manifest db");
		let (pkgid, path, size, sha): (i64, String, i64, String) = conn.query_row(
			"select PKGID, PATH, SIZE, SHA256 from MANIFEST where FILEID = 11",
			[], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
		).expect("row");
		assert_eq!((pkgid, path, size, sha), (7, "bin/tool".to_string(), 100, "ab".repeat(32)));
		// Re-upsert with a different package: the row is updated, not duplicated.
		manifest_upsert(&home, "Linux", 11, 8, "bin/tool2", 101, &"cd".repeat(32));
		let n: i64 = conn.query_row("select count(*) from MANIFEST where FILEID = 11", [], |r| r.get(0)).unwrap();
		assert_eq!(n, 1);
		let pkgid2: i64 = conn.query_row("select PKGID from MANIFEST where FILEID = 11", [], |r| r.get(0)).unwrap();
		assert_eq!(pkgid2, 8);
		conn.close().ok();
		fs::remove_dir_all(&home).ok();
	}

	#[tokio::test]
	async fn grant_with_pkgcmd() {
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let mut env = grant("42", &uuid4(), now + 300, valid_files(), &SEED);
		env.data.as_mut().unwrap()["pkgcmd"] = serde_json::json!("/bin/sh ./install.sh");
		env.data.as_mut().unwrap()["pkgcmd_secs"] = serde_json::json!(120);
		sign_envelope(&mut env, &SEED);   // re-sign (the data changed)
		let g = validate_grant(&p2p("42", pub_of(SEED), ring), &env, now).expect("valid grant");
		assert_eq!(g.pkgcmd.as_deref(), Some("/bin/sh ./install.sh"));
		assert_eq!(g.pkgcmd_secs, 120);
	}

	#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
	async fn run_action_writes_log() {
		let home = format!("/tmp/luminum_p2p_action_{}", std::process::id());
		let _ = fs::remove_dir_all(&home);
		// Create the package directory with a file (the package command runs
		// here and references the file by relative path).
		let pkg_dir = format!("{}/Packages/7", home);
		fs::create_dir_all(&pkg_dir).unwrap();
		fs::write(format!("{}/tool", pkg_dir), b"tool").unwrap();
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let mut env = grant("42", &uuid4(), now + 300, valid_files(), &SEED);
		env.data.as_mut().unwrap()["pkgcmd"] = serde_json::json!("echo hello && ls");
		env.data.as_mut().unwrap()["pkgcmd_secs"] = serde_json::json!(30);
		sign_envelope(&mut env, &SEED);
		let ctx = p2p_with_base("42", pub_of(SEED), ring, &home);
		let g = validate_grant(&ctx, &env, now).expect("valid grant");
		// run_action calls block_on, which cannot run on a tokio worker thread
		// (the session handlers run on their own threads, not the runtime).
		let outcome = std::thread::spawn(move || run_action(&ctx, &g, 0)).join().unwrap();
		assert!(outcome.contains("exit 0"), "outcome: {}", outcome);
		// The action log is written with the command and its output.
		let log_path = format!("{}/Actions/cmd-123.log", home);
		let log = fs::read_to_string(&log_path).expect("action log");
		assert!(log.contains("echo hello && ls"), "log: {}", log);
		assert!(log.contains("hello"), "log: {}", log);
		assert!(log.contains("tool"), "log: {}", log);   // ls output
		let _ = fs::remove_dir_all(&home);
	}

	// The deploy-action events carry the Action ID: the client log must let an
	// operator correlate a line with the specific action (the grant's aid).
	#[tokio::test]
	async fn run_action_logs_action_id() {
		let home = format!("/tmp/luminum_p2p_aid_{}", std::process::id());
		let _ = fs::remove_dir_all(&home);
		let ring = token_ring_new();
		let now = Local::now().timestamp();
		let mut env = grant("42", &uuid4(), now + 300, valid_files(), &SEED);
		env.data.as_mut().unwrap()["pkgcmd"] = serde_json::json!("echo hi");
		env.data.as_mut().unwrap()["pkgcmd_secs"] = serde_json::json!(30);
		sign_envelope(&mut env, &SEED);
		// A capturing logger: record every message the action emits.
		let captured: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
		let cap = captured.clone();
		let ctx = P2P {
			base: home.clone(),
			osplat: "Linux",
			uid: "42".to_string(),
			seed: SEED,
			srvpub: pub_of(SEED),
			mqtt: Arc::new(Mutex::new(None)),
			connected: Arc::new(AtomicBool::new(false)),
			resp_topic: String::new(),
			events_topic: String::new(),
			ring,
			log: Arc::new(move |_lvl, msg| { cap.lock().unwrap().push(msg.to_string()); }),
			handle: tokio::runtime::Handle::current(),
		};
		let g = validate_grant(&ctx, &env, now).expect("valid grant");
		let _ = std::thread::spawn(move || run_action(&ctx, &g, 0)).join().unwrap();
		let lines = captured.lock().unwrap().clone();
		let joined = lines.join("\n");
		assert!(lines.iter().any(|l| l.contains("Running the package command") && l.contains("cmd-123")),
			"no 'Running the package command' line carrying the action id: {}", joined);
		assert!(lines.iter().any(|l| l.contains("Action log written") && l.contains("cmd-123")),
			"no 'Action log written' line carrying the action id: {}", joined);
		let _ = fs::remove_dir_all(&home);
	}
}
