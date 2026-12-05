// Luminum Client for Windows
// by Christopher R. Curzio <ccurzio@luminum.net>

// Base client process: configuration, registration, check-ins, Lumy
// discovery/launch, and the local IPC channel (port 10461) used by
// Lumy modules to talk to the client.
//
// This is a port of the Linux client (client/linux/src/main.rs) to Windows.
// The protocol logic is identical; the platform-specific differences are:
//  - The install root is resolved from the registry
//    (HKLM\SOFTWARE\Luminum\LuminumClient\InstallRoot) instead of an env
//    var / fixed path, falling back to the executable's own directory.
//  - The server signing certificate (protocol 7.1 trust anchor) is read with
//    a small pure-Rust X.509/DER parser and verified with `ring`, so there is
//    no OpenSSL dependency on Windows.
//  - The process can run as a Windows Service (auto-start on boot, restart on
//    failure) in addition to the foreground mode.
//
// Protocol notes (docs/protocol.md v1.0-draft):
//  - All direct channels use length-prefixed frames: 4-byte big-endian
//    length followed by a JSON envelope (§8.2).
//  - The envelope format is §5.1. The MQTT control channel (Mosquitto) is
//    the home for commands, responses, check-ins, and events (§4); the
//    bootstrap/direct channel to the server listener (LPORT 10465) carries
//    registration and the Lumy newconfig fetch. The bulk data channel
//    (§8.3) and Lumy-namespaced MQTT routing (§6.2) are not implemented yet.
//  - Every outgoing envelope is signed with the client's Ed25519 key
//    over the canonical JSON (§5.3). Server responses are verified
//    against the server signing key extracted from the validated
//    signing certificate (config/server-signing.crt, the bootstrap
//    trust anchor of §7.1); the in-band serverpubkey field is
//    cross-checked against that anchor. Lumy IPC messages are
//    verified against the client's own public key (§3.3, §8.2).

use clap::{Arg, App};
use colored::Colorize;
use chrono::Local;
use chrono::format::strftime::StrftimeItems;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::process;
use std::process::{Command, Stdio};
use std::thread;
use tokio::task::spawn;
use tokio::time;
use gethostname::gethostname;
use local_ip_address::local_ip;
use std::net::{TcpListener, SocketAddr, ToSocketAddrs, TcpStream};
use native_tls::{TlsConnector, TlsStream};
use std::error::Error;
use std::collections::HashMap;
use std::sync::Arc;
use std::fs;
use std::io::{self, Write};
use std::time::{Duration, Instant};
use rusqlite::{params, Connection};
use serde::Deserialize;
use std::path::Path;
use base64ct::Encoding;
use ed25519_dalek::SigningKey;
use luminum_core::{Envelope, new_envelope, uuid4, is_uuid4, frame_read, frame_write, spki_der, spki_to_raw, fingerprint, sign_envelope, verify_envelope};
use std::sync::{LazyLock, Mutex};

const VER: &str = "0.3.0";
const IPORT: u16 = 10704;
// The P2P peer listener (docs/p2p.md 2): client<->client file transfer under a
// server-signed grant. Bound at startup like IPORT; mutual TLS.
const PPORT: u16 = 10464;
const DPORT: u16 = 10465;
const LPORT: u16 = 10461;
const CHECKIN_SECS: u64 = 300;
// Per-sensor execution cap (protocol §7.3): the safety valve for a single
// sensor script; the server's command deadline (CMDTIMEOUT) governs the
// whole query.
const SENSOR_TIMEOUT_SECS: u64 = 30;
// Bootstrap-channel I/O bounds. The registration path runs on a blocking
// socket; without these, a stalled TCP connect, a wedged TLS handshake, or a
// silent server would hang the client forever (which is what made the Windows
// service unstoppable from services.msc). The server's own CONNTIMEOUT (30s)
// bounds the handshake + one request/response, so these match it.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(30);
const IO_TIMEOUT: Duration = Duration::from_secs(30);
// Deregistration probe pacing (protocol §4.1): after the MQTT broker refuses
// the client's credentials, the bootstrap probe may re-ask at most this
// often, and this is the retry interval while the probe reaches no verdict.
const PROBE_EVERY: Duration = Duration::from_secs(900);
const SLOW_RETRY: Duration = Duration::from_secs(900);
// This client's OS platform (protocol §4.2 / §6.1). Used both in the check-in
// payload (osplat) and to build the OS group topic luminum/{SID}/os/{os}/cmd.
#[cfg(target_os = "windows")]
const OSPLAT: &str = "Windows";
#[cfg(not(target_os = "windows"))]
const OSPLAT: &str = "Linux";

// Global stop flag. Set by the Ctrl+C handler in foreground mode and by the
// service control handler in service mode; observed by the client's final
// wait loop so shutdown is graceful in both cases.
static STOP: AtomicBool = AtomicBool::new(false);

// Optional log file for service mode (the service has no console, so stdout
// goes nowhere). When set, dbout() appends each line here as well.
static LOG_FILE: LazyLock<Mutex<Option<String>>> = LazyLock::new(|| Mutex::new(None));

// The single source of truth for debug logging. Set at startup from the
// -d/--debug flag and the persisted DEBUG config value, and at runtime by the
// server's core/setdebug command (which also persists it). dbout() reads this
// at call time, so a server toggle takes effect immediately on every thread.
static DEBUG: AtomicBool = AtomicBool::new(false);

// ---------------------------------------------------------------------------
// Install root / paths
// ---------------------------------------------------------------------------

// Install root; overridable via LUMINUM_HOME for testing. On Windows the
// default is the registry InstallRoot (written by the installer), falling
// back to the executable's own directory.
fn base_path() -> String {
	if let Ok(p) = std::env::var("LUMINUM_HOME") {
		return p;
	}
	#[cfg(target_os = "windows")]
	{
		use windows_sys::Win32::System::Registry::HKEY_LOCAL_MACHINE;
		if let Some(p) = registry_value(HKEY_LOCAL_MACHINE, r"SOFTWARE\Luminum\LuminumClient", "InstallRoot") {
			if !p.is_empty() {
				return p;
			}
		}
		if let Ok(exe) = std::env::current_exe() {
			if let Some(parent) = exe.parent() {
				return parent.to_string_lossy().into_owned();
			}
		}
		return String::from(r"C:\Program Files\Luminum\LuminumClient");
	}
	#[cfg(not(target_os = "windows"))]
	{
		String::from("/opt/Luminum/LuminumClient")
	}
}

fn cfg_path() -> String { format!("{}/config/client.conf.db", base_path()) }
fn crt_path() -> String { format!("{}/config/server.crt", base_path()) }
fn signing_crt_path() -> String { format!("{}/config/server-signing.crt", base_path()) }
fn client_key_path() -> String { format!("{}/config/client.key", base_path()) }
fn client_crt_path() -> String { format!("{}/config/client.crt", base_path()) }
fn mod_path() -> String { format!("{}/modules", base_path()) }
fn outq_path() -> String { format!("{}/config/outqueue.db", base_path()) }

// Read a REG_SZ value from the Windows registry (None if absent).
#[cfg(target_os = "windows")]
fn registry_value(root: windows_sys::Win32::System::Registry::HKEY, subkey: &str, value: &str) -> Option<String> {
	use windows_sys::Win32::System::Registry::*;
	unsafe {
		let subkey_w = to_wide(subkey);
		let value_w = to_wide(value);
		let mut hkey: HKEY = std::ptr::null_mut();
		if RegOpenKeyExW(root, subkey_w.as_ptr(), 0, KEY_READ, &mut hkey) != 0 {
			return None;
		}
		let mut type_: u32 = 0;
		let mut size: u32 = 0;
		let mut result: Option<String> = None;
		if RegQueryValueExW(hkey, value_w.as_ptr(), std::ptr::null(), &mut type_, std::ptr::null_mut(), &mut size) == 0
			&& size > 0
		{
			let mut buf = vec![0u8; size as usize];
			if RegQueryValueExW(hkey, value_w.as_ptr(), std::ptr::null(), &mut type_, buf.as_mut_ptr(), &mut size) == 0 {
				// REG_SZ values are stored as UTF-16LE; decode the byte buffer
				// as u16 units (not UTF-8) and stop at the NUL unit.
				let units: Vec<u16> = buf
					.chunks(2)
					.map(|c| u16::from_le_bytes([c[0], c.get(1).copied().unwrap_or(0)]))
					.collect();
				let end = units.iter().position(|&u| u == 0).unwrap_or(units.len());
				result = Some(String::from_utf16_lossy(&units[..end]));
			}
		}
		RegCloseKey(hkey);
		result
	}
}

// Encode a string as a NUL-terminated UTF-16 buffer (PCWSTR source).
#[cfg(target_os = "windows")]
fn to_wide(s: &str) -> Vec<u16> {
	s.encode_utf16().chain(std::iter::once(0)).collect()
}


// ---------------------------------------------------------------------------
// X.509 / DER parsing (pure Rust; replaces the OpenSSL dependency the Linux
// client used to read the server signing certificate, protocol §7.1)
// ---------------------------------------------------------------------------

// A minimal DER TLV reader. Handles single-byte tags and short/long form
// lengths, which covers every field in an X.509 v3 certificate.
struct DerReader<'a> {
	d: &'a [u8],
	p: usize,
}

impl<'a> DerReader<'a> {
	fn new(d: &'a [u8]) -> Self { Self { d, p: 0 } }
	fn read_u8(&mut self) -> Option<u8> {
		let b = *self.d.get(self.p)?;
		self.p += 1;
		Some(b)
	}
	fn read_len(&mut self) -> Option<usize> {
		let first = self.read_u8()?;
		if first < 0x80 {
			return Some(first as usize);
		}
		let n = (first & 0x7f) as usize;
		if n == 0 || n > 4 {
			return None;
		}
		let mut len = 0usize;
		for _ in 0..n {
			len = (len << 8) | (self.read_u8()? as usize);
		}
		Some(len)
	}
	// Read one TLV, returning (tag, full TLV bytes, value bytes).
	fn read_tlv(&mut self) -> Option<(u8, &'a [u8], &'a [u8])> {
		let start = self.p;
		let tag = self.read_u8()?;
		let len = self.read_len()?;
		if self.p + len > self.d.len() {
			return None;
		}
		let full = &self.d[start..self.p + len];
		let value = &full[full.len() - len..];
		self.p += len;
		Some((tag, full, value))
	}
	fn read_seq(&mut self) -> Option<DerReader<'a>> {
		let (tag, _full, value) = self.read_tlv()?;
		if tag != 0x30 {
			return None;
		}
		Some(DerReader::new(value))
	}
	fn read_oid(&mut self) -> Option<Vec<u8>> {
		let (tag, _full, value) = self.read_tlv()?;
		if tag != 0x06 {
			return None;
		}
		Some(value.to_vec())
	}
	fn peek_tag(&self) -> Option<u8> { self.d.get(self.p).copied() }
}

// The value bytes of a full TLV slice (skip the tag + length header).
fn tlv_value(full: &[u8]) -> Option<&[u8]> {
	if full.len() < 2 {
		return None;
	}
	let first = full[1];
	if first < 0x80 {
		return Some(&full[2..]);
	}
	let n = (first & 0x7f) as usize;
	if n == 0 || n > 4 || full.len() < 2 + n {
		return None;
	}
	Some(&full[2 + n..])
}

// Strip the leading "unused bits" byte of a DER BIT STRING value.
fn bitstring_value(b: &[u8]) -> Option<&[u8]> {
	if b.is_empty() {
		return None;
	}
	Some(&b[1..])
}

// Decode a PEM certificate to its DER bytes.
fn pem_to_der(pem: &[u8]) -> Option<Vec<u8>> {
	let text = std::str::from_utf8(pem).ok()?;
	let mut b64 = String::new();
	for line in text.lines() {
		let line = line.trim();
		if line.is_empty() || line.starts_with("-----") {
			continue;
		}
		b64.push_str(line);
	}
	base64ct::Base64::decode_vec(&b64).ok()
}

// The fields of a certificate needed for trust-anchor validation.
struct CertInfo {
	tbs: Vec<u8>,      // full tbsCertificate TLV (the signed data)
	issuer: Vec<u8>,   // issuer Name (full TLV)
	subject: Vec<u8>,  // subject Name (full TLV)
	spki: Vec<u8>,     // subjectPublicKeyInfo (full TLV)
	sig_alg: Vec<u8>,  // signature algorithm OID (content bytes)
	sig: Vec<u8>,      // signatureValue (raw signature bytes)
}

fn parse_cert(der: &[u8]) -> Option<CertInfo> {
	let mut top = DerReader::new(der);
	let mut cert = top.read_seq()?;
	// Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
	let (tbs_tag, tbs_full, tbs_value) = cert.read_tlv()?;
	if tbs_tag != 0x30 {
		return None;
	}
	let mut sigalg = cert.read_seq()?;
	let sig_alg = sigalg.read_oid()?;
	let (sv_tag, _sv_full, sv_value) = cert.read_tlv()?;
	if sv_tag != 0x03 {
		return None;
	}
	let sig = bitstring_value(sv_value)?.to_vec();

	// TBSCertificate ::= SEQUENCE { [version], serial, sigAlg, issuer, validity,
	// subject, subjectPublicKeyInfo, ... }
	let mut tbs = DerReader::new(tbs_value);
	if tbs.peek_tag() == Some(0xa0) {
		tbs.read_tlv()?; // skip [0] EXPLICIT version
	}
	tbs.read_tlv()?; // serialNumber
	tbs.read_tlv()?; // signature (AlgorithmIdentifier)
	let (_t, issuer_full, _v) = tbs.read_tlv()?; // issuer
	tbs.read_tlv()?; // validity
	let (_t, subject_full, _v) = tbs.read_tlv()?; // subject
	let (_t, spki_full, _v) = tbs.read_tlv()?; // subjectPublicKeyInfo

	Some(CertInfo {
		tbs: tbs_full.to_vec(),
		issuer: issuer_full.to_vec(),
		subject: subject_full.to_vec(),
		spki: spki_full.to_vec(),
		sig_alg,
		sig,
	})
}

// The certificate's validity window (notBefore, notAfter) as Unix seconds.
fn cert_validity(der: &[u8]) -> Option<(i64, i64)> {
	let mut top = DerReader::new(der);
	let mut cert = top.read_seq()?;
	let (_t, _full, tbs_value) = cert.read_tlv()?;
	let mut tbs = DerReader::new(tbs_value);
	if tbs.peek_tag() == Some(0xa0) {
		tbs.read_tlv()?; // skip [0] EXPLICIT version
	}
	tbs.read_tlv()?; // serialNumber
	tbs.read_tlv()?; // signature (AlgorithmIdentifier)
	tbs.read_tlv()?; // issuer
	let (vtag, _vfull, vvalue) = tbs.read_tlv()?; // validity
	if vtag != 0x30 {
		return None;
	}
	let mut v = DerReader::new(vvalue);
	let (t1, _f1, nb) = v.read_tlv()?;
	let (t2, _f2, na) = v.read_tlv()?;
	Some((der_time_to_epoch(t1, nb)?, der_time_to_epoch(t2, na)?))
}

// A UTCTime (0x17, YYMMDDHHMMSSZ) or GeneralizedTime (0x18,
// YYYYMMDDHHMMSSZ) DER value as Unix seconds.
fn der_time_to_epoch(tag: u8, value: &[u8]) -> Option<i64> {
	let text = std::str::from_utf8(value).ok()?;
	let (year, rest) = if tag == 0x17 {
		let yy: i64 = text.get(0..2)?.parse().ok()?;
		(if yy < 50 { 2000 + yy } else { 1900 + yy }, &text[2..])
	} else if tag == 0x18 {
		let year: i64 = text.get(0..4)?.parse().ok()?;
		(year, &text[4..])
	} else {
		return None;
	};
	let month: i64 = rest.get(0..2)?.parse().ok()?;
	let day: i64 = rest.get(2..4)?.parse().ok()?;
	let hour: i64 = rest.get(4..6)?.parse().ok()?;
	let minute: i64 = rest.get(6..8)?.parse().ok()?;
	let second: i64 = rest.get(8..10)?.parse().ok()?;
	// Days from civil (Howard Hinnant's algorithm), then epoch seconds.
	let y = if month <= 2 { year - 1 } else { year };
	let era = if y >= 0 { y } else { y - 399 } / 400;
	let yoe = y - era * 400;
	let doy = (153 * (if month > 2 { month - 3 } else { month + 9 }) + 2) / 5 + day - 1;
	let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
	let days = era * 146097 + doe - 719468;
	Some(days * 86400 + hour * 3600 + minute * 60 + second)
}

// The public key carried in a certificate's subjectPublicKeyInfo, in the
// form each verifier needs.
enum CertPubKey {
	Ed25519([u8; 32]),          // raw 32-byte key
	Rsa { spki: Vec<u8> },      // DER PKCS#1 RSAPublicKey (SEQUENCE{n,e}; ring parses it)
	Ec { point: Vec<u8> },      // raw EC point (0x04 || X || Y)
}

// OID content bytes for the algorithms we accept.
const OID_ED25519: &[u8] = &[0x2b, 0x65, 0x70]; // 1.3.101.112
const OID_RSA_ENCRYPTION: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]; // 1.2.840.113549.1.1.1
const OID_EC_PUBLIC_KEY: &[u8] = &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]; // 1.2.840.10045.2.1
const OID_RSA_SHA1: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x05]; // 1.2.840.113549.1.1.5
const OID_RSA_SHA256: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b]; // 1.2.840.113549.1.1.11
const OID_RSA_SHA384: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0c]; // 1.2.840.113549.1.1.12
const OID_RSA_SHA512: &[u8] = &[0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0d]; // 1.2.840.113549.1.1.13
const OID_ECDSA_SHA256: &[u8] = &[0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]; // 1.2.840.10045.4.3.2

fn spki_pubkey(spki_full: &[u8]) -> Option<CertPubKey> {
	let value = tlv_value(spki_full)?;
	let mut d = DerReader::new(value);
	let mut alg = d.read_seq()?;
	let alg_oid = alg.read_oid()?;
	let (tag, _full, pk) = d.read_tlv()?;
	if tag != 0x03 {
		return None;
	}
	let pk = bitstring_value(pk)?;
	if alg_oid == OID_ED25519 {
		if pk.len() != 32 {
			return None;
		}
		let mut k = [0u8; 32];
		k.copy_from_slice(pk);
		Some(CertPubKey::Ed25519(k))
	} else if alg_oid == OID_RSA_ENCRYPTION {
		// ring's RSA verifier expects the PKCS#1 RSAPublicKey (the DER inside
		// the SPKI's BIT STRING), not the full SubjectPublicKeyInfo.
		Some(CertPubKey::Rsa { spki: pk.to_vec() })
	} else if alg_oid == OID_EC_PUBLIC_KEY {
		Some(CertPubKey::Ec { point: pk.to_vec() })
	} else {
		None
	}
}

// Verify a certificate's signature over its tbsCertificate using the issuer's
// public key. The signature algorithm is taken from the certificate's
// signatureAlgorithm field.
fn verify_cert_sig(tbs: &[u8], sig: &[u8], sig_alg: &[u8], issuer: &CertPubKey) -> bool {
	use ring::signature;
	match issuer {
		CertPubKey::Ed25519(k) => {
			if sig_alg != OID_ED25519 {
				return false;
			}
			let pk = signature::UnparsedPublicKey::new(&signature::ED25519, &k[..]);
			pk.verify(tbs, sig).is_ok()
		}
		CertPubKey::Rsa { spki } => {
			let alg = if sig_alg == OID_RSA_SHA256 {
				&signature::RSA_PKCS1_2048_8192_SHA256
			} else if sig_alg == OID_RSA_SHA384 {
				&signature::RSA_PKCS1_2048_8192_SHA384
			} else if sig_alg == OID_RSA_SHA512 {
				&signature::RSA_PKCS1_2048_8192_SHA512
			} else if sig_alg == OID_RSA_SHA1 {
				&signature::RSA_PKCS1_2048_8192_SHA1_FOR_LEGACY_USE_ONLY
			} else {
				return false;
			};
			let pk = signature::UnparsedPublicKey::new(alg, spki);
			pk.verify(tbs, sig).is_ok()
		}
		CertPubKey::Ec { point } => {
			if sig_alg != OID_ECDSA_SHA256 {
				return false;
			}
			let pk = signature::UnparsedPublicKey::new(&signature::ECDSA_P256_SHA256_ASN1, point);
			pk.verify(tbs, sig).is_ok()
		}
	}
}

// Validate the server signing certificate (protocol §7.1 bootstrap trust
// anchor) and return its Ed25519 public key. The certificate is accepted when
// it chains to the TLS trust root (root_pem - the server certificate issued
// it) or when it is a valid self-signed Ed25519 certificate (servers with
// imported TLS certificates cannot issue from their CA). Returns None when no
// validated anchor exists.
fn validate_signing_anchor(signing_pem: &[u8], root_pem: Option<&[u8]>) -> Option<[u8; 32]> {
	let der = match pem_to_der(signing_pem) {
		Some(d) => d,
		None => { dbout(1, "Server signing certificate is not a valid X.509 certificate."); return None; }
	};
	let sign = match parse_cert(&der) {
		Some(c) => c,
		None => { dbout(1, "Server signing certificate is not a valid X.509 certificate."); return None; }
	};
	let sign_pub = match spki_pubkey(&sign.spki) {
		Some(k) => k,
		None => { dbout(1, "Server signing certificate is not a valid X.509 certificate."); return None; }
	};
	// The signing certificate must be Ed25519.
	let anchor = match &sign_pub {
		CertPubKey::Ed25519(k) => *k,
		_ => { dbout(1, "Server signing certificate is not an Ed25519 certificate."); return None; }
	};
	// Anchor validation: chain against the TLS trust root, else a valid
	// self-signature.
	let mut trusted = false;
	if let Some(rootpem) = root_pem {
		if let Some(rootder) = pem_to_der(rootpem) {
			if let Some(root) = parse_cert(&rootder) {
				if let Some(root_pub) = spki_pubkey(&root.spki) {
					if sign.issuer == root.subject
						&& verify_cert_sig(&sign.tbs, &sign.sig, &sign.sig_alg, &root_pub)
					{
						trusted = true;
					}
				}
			}
		}
	}
	if !trusted {
		if sign.issuer == sign.subject
			&& verify_cert_sig(&sign.tbs, &sign.sig, &sign.sig_alg, &sign_pub)
		{
			trusted = true;
		}
	}
	if trusted {
		dbout(3, "Server signing certificate validated (trust anchor established).");
		Some(anchor)
	} else {
		dbout(1, "Server signing certificate is not trusted: it neither chains to the server certificate nor is it a valid self-signed certificate.");
		None
	}
}

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

fn parse_clientconfig() -> HashMap<String, String> {
	let mut clientconfig: HashMap<String, String> = HashMap::new();

	if fs::metadata(cfg_path()).is_ok() {
		let confconn = match Connection::open(cfg_path()) {
			Ok(confconn) => confconn,
			Err(err) => {
				dbout(1, &format!("Could not open client configuration database: {}", err));
				process::exit(1);
			}
		};
		// CONFIG is keyed by KEY: config_set uses INSERT OR REPLACE, which
		// only replaces when KEY is unique (without the constraint it
		// appends a duplicate row on every write - e.g. each setgroups).
		// Enforce it on open; pre-existing duplicates keep the newest row.
		if confconn.execute("create unique index if not exists IDX_CONFIG_KEY on CONFIG (KEY)", []).is_err() {
			confconn.execute("delete from CONFIG where rowid not in (select max(rowid) from CONFIG group by KEY)", [])
				.expect("Error: Could not deduplicate the CONFIG table.");
			confconn.execute("create unique index if not exists IDX_CONFIG_KEY on CONFIG (KEY)", [])
				.expect("Error: Could not create the unique index on the CONFIG table.");
		}
		let mut stmt = confconn.prepare("select KEY,VALUE from CONFIG").expect("Error: Could not prepare CONFIG query");
		let cfg_iter = stmt.query_map(params![], |row| {
			Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
		}).expect("Error: Unable to parse configuration values");
		for cfg_result in cfg_iter {
			if let Ok((key, value)) = cfg_result {
				clientconfig.insert(key, value);
			}
		}
	} else {
		dbout(1, "Configuration database not found. Run with --setup first.");
		process::exit(1);
	}
	clientconfig
}

fn config_set(key: &str, value: &str) {
	let confconn = Connection::open(cfg_path()).expect("Error: Could not open configuration database.");
	confconn.execute("insert or replace into CONFIG (KEY,VALUE) values (?1, ?2)", params![key, value])
		.expect("Error: Could not save configuration value.");
	confconn.close().unwrap();
}

fn config_delete(key: &str) {
	let confconn = Connection::open(cfg_path()).expect("Error: Could not open configuration database.");
	confconn.execute("delete from CONFIG where KEY = ?1", params![key])
		.expect("Error: Could not delete configuration value.");
	confconn.close().unwrap();
}

// Read the persisted debug flag (the server's last core/setdebug command) from
// the config DB. Returns false when the config DB does not exist yet or carries
// no DEBUG key. Silent: this runs at the very start of main(), before the log
// file is wired up, so it must not log.
fn persisted_debug() -> bool {
	if fs::metadata(cfg_path()).is_err() {
		return false;
	}
	let confconn = match Connection::open(cfg_path()) {
		Ok(c) => c,
		Err(_) => return false,
	};
	let mut stmt = match confconn.prepare("select VALUE from CONFIG where KEY = 'DEBUG'") {
		Ok(s) => s,
		Err(_) => return false,
	};
	let mut rows = match stmt.query_map(params![], |row| row.get::<_, String>(0)) {
		Ok(r) => r,
		Err(_) => return false,
	};
	match rows.next() {
		Some(Ok(v)) => v == "1",
		_ => false,
	}
}

// ---------------------------------------------------------------------------
// Client keypair (protocol §3.1)
// ---------------------------------------------------------------------------

/// Load the client's Ed25519 keypair from the config DB, generating and
/// persisting a new one if absent or corrupt (CLPPRV = base64 32-byte
/// seed, CLPPUB = base64 raw public key, FPNT = fingerprint).
fn client_keypair(ccfg: &HashMap<String, String>) -> ([u8; 32], [u8; 32]) {
	if let (Some(prv), Some(pubk)) = (ccfg.get("CLPPRV"), ccfg.get("CLPPUB")) {
		match (base64ct::Base64::decode_vec(prv), base64ct::Base64::decode_vec(pubk)) {
			(Ok(prv_raw), Ok(pub_raw)) if prv_raw.len() == 32 && pub_raw.len() == 32 => {
				let mut seed = [0u8; 32];
				let mut pubb = [0u8; 32];
				seed.copy_from_slice(&prv_raw);
				pubb.copy_from_slice(&pub_raw);
				return (seed, pubb);
			}
			_ => dbout(1, "Stored client keypair is invalid. Regenerating..."),
		}
	}
	let mut seed = [0u8; 32];
	getrandom::getrandom(&mut seed).expect("Error: unable to obtain randomness for key generation");
	let key = SigningKey::from_bytes(&seed);
	let pubb = *key.verifying_key().as_bytes();
	config_set("CLPPRV", &base64ct::Base64::encode_string(&seed));
	config_set("CLPPUB", &base64ct::Base64::encode_string(&pubb));
	config_set("FPNT", &fingerprint(&pubb));
	dbout(3, "Generated new client signing keypair.");
	(seed, pubb)
}

/// The server's signing public key (raw 32 bytes), if stored in config.
fn server_pubkey(ccfg: &HashMap<String, String>) -> Option<[u8; 32]> {
	let raw = base64ct::Base64::decode_vec(ccfg.get("SRVPUB")?).ok()?;
	if raw.len() != 32 { return None; }
	let mut out = [0u8; 32];
	out.copy_from_slice(&raw);
	Some(out)
}

/// The client's install UUID (CLUUID): a UUIDv4 generated on first start
/// and persisted in the config DB alongside the signing keypair. A
/// reinstalled client gets a fresh keypair and a fresh UUID, so it
/// registers as a new endpoint and never collides with the record its
/// predecessor left behind.
fn client_uuid(ccfg: &HashMap<String, String>) -> String {
	if let Some(u) = ccfg.get("CLUUID") {
		if is_uuid4(u) { return u.clone(); }
	}
	let u = uuid4();
	config_set("CLUUID", &u);
	dbout(3, "Generated new client UUID.");
	u
}

/// The server's Ed25519 signing public key (raw 32 bytes) extracted from
/// the signing certificate distributed out of band (config/server-signing.crt),
/// which is the bootstrap trust anchor (protocol §7.1). Returns None when no
/// validated anchor exists.
fn server_signing_key() -> Option<[u8; 32]> {
	let pem = match fs::read(signing_crt_path()) {
		Ok(p) => p,
		Err(_) => {
			dbout(1, "Server signing certificate not found (config/server-signing.crt); registration requires the trust anchor distributed with the server certificate.");
			return None;
		}
	};
	let rootpem = fs::read(crt_path()).ok();
	validate_signing_anchor(&pem, rootpem.as_deref())
}

// ---------------------------------------------------------------------------
// Client TLS keypair + certificate (protocol §7.1 v1.1, docs/p2p.md 4.1)
// ---------------------------------------------------------------------------

// The P2P peer channel (10464) is mutual TLS: the endpoint presents a
// certificate the server issued, with subject CN = luminum-client-{UID}.
// The P-256 keypair is generated here on first use (the private key never
// leaves the endpoint - config/client.key) and the public key travels to
// the server inside a CSR, which the server signs into the channel
// certificate. The CSR subject is a placeholder: the server overrides it at
// issuance with the UID it assigns (x509 -req -subj).
//
// Windows has no OpenSSL, so the keypair, the SPKI encoding, and the CSR
// signature come from aws-lc-rs (already in the tree via rustls) and the
// CSR's DER is assembled by hand (RFC 2986). File protection is the
// install directory's ACL (set by the installer), as with the config DB.

// Decode the first PEM block with the given label (e.g. "PRIVATE KEY",
// "CERTIFICATE REQUEST") to DER.
fn pem_block_to_der(pem: &[u8], label: &str) -> Result<Vec<u8>, String> {
	let begin = format!("-----BEGIN {}-----", label);
	let end = format!("-----END {}-----", label);
	let text = std::str::from_utf8(pem).map_err(|_| String::from("not UTF-8"))?;
	let start = text.find(&begin).ok_or_else(|| format!("missing {}", begin))?;
	let rest = &text[start + begin.len()..];
	let fin = rest.find(&end).ok_or_else(|| format!("missing {}", end))?;
	let b64: String = rest[..fin].chars().filter(|c| !c.is_whitespace()).collect();
	base64ct::Base64::decode_vec(&b64).map_err(|_| String::from("invalid base64"))
}

// Encode DER as a PEM block with the given label (64-column base64).
fn der_to_pem(der: &[u8], label: &str) -> String {
	let b64 = base64ct::Base64::encode_string(der);
	let mut out = format!("-----BEGIN {}-----\n", label);
	for chunk in b64.as_bytes().chunks(64) {
		out.push_str(std::str::from_utf8(chunk).expect("base64 is ASCII"));
		out.push('\n');
	}
	out.push_str(&format!("-----END {}-----\n", label));
	out
}

// A DER length encoding (short form under 128, long form above).
fn der_len(n: usize) -> Vec<u8> {
	if n < 0x80 {
		return vec![n as u8];
	}
	let mut bytes = Vec::new();
	let mut v = n;
	while v > 0 {
		bytes.insert(0, (v & 0xff) as u8);
		v >>= 8;
	}
	let mut out = vec![0x80 | bytes.len() as u8];
	out.extend(bytes);
	out
}

// A DER TLV: tag, length, content.
fn der_tlv(tag: u8, content: &[u8]) -> Vec<u8> {
	let mut out = vec![tag];
	out.extend(der_len(content.len()));
	out.extend(content);
	out
}

// The CertificationRequestInfo of a v1 CSR (RFC 2986):
//   SEQUENCE { INTEGER 0, subject Name, subjectPublicKeyInfo, [0] {} }
// The subject is the placeholder CN the server overrides at issuance.
fn csr_tbs(spki: &[u8]) -> Vec<u8> {
	let mut attr = vec![0x06u8, 0x03, 0x55, 0x04, 0x03]; // OID 2.5.4.3 (commonName)
	attr.push(0x0C); // UTF8String
	attr.push(b"luminum-client-pending".len() as u8);
	attr.extend_from_slice(b"luminum-client-pending");
	let name = der_tlv(0x30, &der_tlv(0x31, &der_tlv(0x30, &attr)));

	let mut tbs = vec![0x02u8, 0x01, 0x00]; // version v1 = 0
	tbs.extend(name);
	tbs.extend_from_slice(spki);
	tbs.push(0xA0);
	tbs.push(0x00); // attributes [0] IMPLICIT, empty
	der_tlv(0x30, &tbs)
}

fn tls_keypair_csr() -> Result<String, String> {
	use aws_lc_rs::encoding::AsDer;
	use aws_lc_rs::rand::SystemRandom;
	use aws_lc_rs::signature::{EcdsaKeyPair, ECDSA_P256_SHA256_ASN1_SIGNING, KeyPair};

	let rng = SystemRandom::new();
	let stored = fs::read(client_key_path())
		.ok()
		.and_then(|pem| pem_block_to_der(&pem, "PRIVATE KEY").ok())
		.and_then(|der| EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &der).ok());
	let keypair = match stored {
		Some(k) => k,
		None => {
			if Path::new(&client_key_path()).exists() {
				dbout(1, "Stored client TLS key is unreadable; generating a new keypair (the stored certificate, if any, will no longer match it).");
			}
			let doc = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng)
				.map_err(|e| format!("unable to generate the client TLS keypair: {}", e))?;
			let path = client_key_path();
			fs::write(&path, der_to_pem(doc.as_ref(), "PRIVATE KEY").as_bytes())
				.map_err(|e| format!("unable to save the client TLS key: {}", e))?;
			dbout(3, "Generated the client TLS keypair (config/client.key).");
			EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, doc.as_ref())
				.map_err(|e| format!("unable to load the generated client TLS keypair: {}", e))?
		}
	};

	let spki = keypair.public_key().as_der()
		.map_err(|e| format!("unable to encode the client TLS public key: {}", e))?;
	let tbs = csr_tbs(spki.as_ref());
	let sig = keypair.sign(&rng, &tbs)
		.map_err(|e| format!("unable to sign the CSR: {}", e))?;

	// signatureAlgorithm: ecdsa-with-SHA256 (1.2.840.10045.4.3.2), NULL
	// parameters; signatureValue: BIT STRING { 0 unused bits, DER signature }.
	let sigalg = der_tlv(0x30, &[
		0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02, 0x05, 0x00,
	]);
	let mut sigval = vec![0x03u8];
	sigval.extend(der_len(sig.as_ref().len() + 1));
	sigval.push(0x00);
	sigval.extend_from_slice(sig.as_ref());

	let mut req = tbs;
	req.extend(sigalg);
	req.extend(sigval);
	Ok(der_to_pem(&der_tlv(0x30, &req), "CERTIFICATE REQUEST"))
}

// Store the server-issued client TLS certificate (config/client.crt) after
// checking it parses and carries this endpoint's TLS public key - a
// certificate for a different key would be useless on the P2P channel and
// indicates a server/client desync worth surfacing.
fn store_client_cert(cert_pem: &str) -> Result<(), String> {
	use aws_lc_rs::signature::{EcdsaKeyPair, ECDSA_P256_SHA256_ASN1_SIGNING, KeyPair};

	let der = pem_to_der(cert_pem.as_bytes())
		.ok_or_else(|| String::from("the issued certificate is not a valid X.509 certificate"))?;
	let info = parse_cert(&der)
		.ok_or_else(|| String::from("the issued certificate is not a valid X.509 certificate"))?;
	match spki_pubkey(&info.spki) {
		Some(CertPubKey::Ec { point }) => {
			let keypem = fs::read(client_key_path())
				.map_err(|e| format!("client TLS key not found: {}", e))?;
			let keyder = pem_block_to_der(&keypem, "PRIVATE KEY")
				.map_err(|e| format!("client TLS key is unreadable: {}", e))?;
			let keypair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &keyder)
				.map_err(|e| format!("client TLS key is unreadable: {}", e))?;
			if point != keypair.public_key().as_ref() {
				return Err(String::from("the issued certificate does not match the client TLS key"));
			}
		}
		_ => return Err(String::from("the issued certificate does not carry an EC public key")),
	}
	let path = client_crt_path();
	fs::write(&path, cert_pem.as_bytes()).map_err(|e| format!("unable to save the client certificate: {}", e))?;
	dbout(3, "Client TLS certificate stored (config/client.crt).");
	Ok(())
}

// Client TLS certificate re-issue (protocol §7.1 v1.1): the fleet upgrade
// path for endpoints registered before P2P. Sent at startup when the
// endpoint is registered but has no client certificate on file. One-shot:
// a failure is logged and retried on the next start.
fn certrenew_with_server(ccfg: &HashMap<String, String>) {
	let uid = match ccfg.get("UID") { Some(u) => u.clone(), None => return };
	let (seed, pubb) = client_keypair(ccfg);
	let csr = match tls_keypair_csr() {
		Ok(c) => c,
		Err(err) => { dbout(2, &format!("Client TLS certificate re-issue skipped: {}", err)); return; }
	};
	let data = serde_json::json!({
		"fingerprint": fingerprint(&pubb),
		"tls_csr": base64ct::Base64::encode_string(csr.as_bytes())
	});
	let mut msg = new_envelope("client", &uid, "core", "certrenew", "noreg", Some(data));
	sign_envelope(&mut msg, &seed);
	// A registered endpoint without a bootstrap address cannot reach the
	// re-issue path: log and skip (this is a one-shot - the next start
	// retries) instead of panicking on the missing config.
	let (server_host, server_port) = match (ccfg.get("SHOST"), ccfg.get("SPORT")) {
		(Some(h), Some(p)) => (h.as_str(), p.as_str()),
		_ => {
			dbout(1, "Certificate re-issue skipped: no bootstrap address on file (SHOST/SPORT); will retry on the next start.");
			return;
		}
	};

	match server_send_once(server_host, server_port, &crt_path(), &msg) {
		Ok(response) => {
			if response.action != "certrenew" {
				dbout(1, "Unexpected response to certificate re-issue request.");
				return;
			}
			// The response must be signed by the validated server signing
			// key (bootstrap trust anchor, protocol §7.1).
			let anchor = match server_signing_key() {
				Some(k) => k,
				None => return,
			};
			if !verify_envelope(&response, &anchor) {
				dbout(1, "MSG_AUTH_FAIL: certificate re-issue response signature verification failed.");
				return;
			}
			if response.status != "OK" {
				dbout(2, &format!("Client TLS certificate re-issue failed: {} {}", response.status, response.err.unwrap_or_default()));
				return;
			}
			let b64cert = match response.data.as_ref().and_then(|d| d.get("clientcert")).and_then(|v| v.as_str()) {
				Some(b) => b,
				None => { dbout(1, "Certificate re-issue response did not include a certificate."); return; }
			};
			match base64ct::Base64::decode_vec(b64cert) {
				Ok(raw) => {
					let pem = String::from_utf8_lossy(&raw).into_owned();
					if let Err(err) = store_client_cert(&pem) {
						dbout(1, &format!("Client TLS certificate not stored: {}", err));
					}
				}
				Err(_) => dbout(1, "Client TLS certificate in the re-issue response is not valid base64."),
			}
		}
		Err(err) => dbout(2, &format!("Unable to send certificate re-issue to server: {}", err)),
	}
}

// ---------------------------------------------------------------------------
// Server channel (bootstrap/direct, TLS + framed JSON)
// ---------------------------------------------------------------------------

// A hostname may resolve to several addresses (e.g. both IPv6 and IPv4);
// dial each in turn so a family the broker does not listen on cannot wedge
// the connection.
fn connect_any(addrs: &[SocketAddr]) -> Result<TcpStream, Box<dyn Error>> {
	let mut last_err = String::new();
	for addr in addrs {
		match TcpStream::connect_timeout(addr, CONNECT_TIMEOUT) {
			Ok(sconn) => {
				dbout(4, &format!("Connected to Luminum server at {}", addr));
				return Ok(sconn);
			}
			Err(err) => {
				dbout(4, &format!("Connection to Luminum server failed ({}): {}", addr, err));
				last_err = err.to_string();
			}
		}
	}
	Err(last_err.into())
}

fn server_connect(server_host: &str, server_port: &str, cert_path: &str) -> Result<TlsStream<TcpStream>, Box<dyn Error>> {
	let server_addr_str = format!("{}:{}", server_host, server_port);
	let server_addrs: Vec<SocketAddr> = server_addr_str.to_socket_addrs()?.collect();
	if server_addrs.is_empty() {
		return Err("No addresses found for hostname".into());
	}

	let sconn = loop {
		match connect_any(&server_addrs) {
			Ok(sconn) => break sconn,
			Err(err) => {
				dbout(2, &format!("Connection to Luminum server failed: {}", err));
				dbout(4, "Retrying connection in 30 seconds...");
				// Interruptible sleep: poll STOP every second so a service
				// stop (or Ctrl+C) is honored promptly instead of after the
				// full 30s. A stop request aborts the registration attempt.
				for _ in 0..30 {
					if STOP.load(Ordering::SeqCst) {
						return Err("Client is stopping".into());
					}
					thread::sleep(Duration::from_secs(1));
				}
			}
		}
	};

	// Bound the TLS handshake and every subsequent read/write on this
	// connection: a stalled handshake or a silent server cannot hang the
	// registration path. These OS-level socket timeouts apply to the
	// handshake's own reads/writes as well as the framed I/O that follows.
	sconn.set_read_timeout(Some(IO_TIMEOUT))?;
	sconn.set_write_timeout(Some(IO_TIMEOUT))?;

	let cert_buffer = fs::read(cert_path)?;
	let mut builder = TlsConnector::builder();
	builder.add_root_certificate(native_tls::Certificate::from_pem(&cert_buffer)?);
	let connector = builder.build()?;
	let server_stream = connector.connect(server_host, sconn)?;
	Ok(server_stream)
}

fn server_send(server_host: &str, server_port: &str, cert_path: &str, message: &Envelope) -> Result<Envelope, Box<dyn Error>> {
	let mut stream = server_connect(server_host, server_port, cert_path)?;
	frame_write(&mut stream, message)?;
	let response = frame_read(&mut stream)?;
	Ok(response)
}

// ---------------------------------------------------------------------------
// Registration / check-in
// ---------------------------------------------------------------------------

fn register_with_server(ccfg: &HashMap<String, String>) {
	let endpointname = gethostname().to_string_lossy().into_owned();
	let ip_address = local_ip().map(|a| a.to_string()).unwrap_or_default();
	let (seed, pubb) = client_keypair(ccfg);

	// Client TLS CSR (protocol §7.1 v1.1): the server signs it into the
	// endpoint's P2P channel certificate at registration. A failure here
	// does not block registration - the server completes it without a
	// clientcert and the client retries via certrenew on a later start.
	let tls_csr = match tls_keypair_csr() {
		Ok(csr) => Some(base64ct::Base64::encode_string(csr.as_bytes())),
		Err(err) => {
			dbout(2, &format!("Client TLS CSR unavailable ({}); the certificate will be requested via certrenew on a later start.", err));
			None
		}
	};

	let mut data = serde_json::json!({
		"hostname": endpointname,
		"uuid": client_uuid(ccfg),
		"serverkey": ccfg.get("SVRKEY").cloned().unwrap_or_default(),
		"uid": "0",
		"pubkey": base64ct::Base64::encode_string(spki_der(&pubb).as_slice()),
		"fingerprint": fingerprint(&pubb),
		"osplat": OSPLAT,
		"osrel": get_os_release(),
		"clientver": VER,
		"ipv4": ip_address
	});
	if let Some(csr) = tls_csr {
		data["tls_csr"] = serde_json::json!(csr);
	}

	let mut msg = new_envelope("client", "0", "core", "register", "noreg", Some(data));
	sign_envelope(&mut msg, &seed);
	// An unregistered endpoint without a bootstrap address cannot register:
	// log and degrade (the MQTT control channel starts without credentials
	// and logs its own gap) instead of panicking on the missing config.
	let (server_host, server_port) = match (ccfg.get("SHOST"), ccfg.get("SPORT")) {
		(Some(h), Some(p)) => (h.as_str(), p.as_str()),
		_ => {
			dbout(1, "Registration skipped: no bootstrap address on file (SHOST/SPORT); will retry on the next start.");
			return;
		}
	};

	match server_send(server_host, server_port, &crt_path(), &msg) {
		Ok(response) => {
			if response.action == "register" && response.status == "OK" {
				// Bootstrap trust anchor (protocol §7.1): the server
				// signing key must come from the validated signing
				// certificate, not from the response. The in-band
				// serverpubkey field is a convenience and is
				// cross-checked against the anchor; a mismatch is fatal.
				let anchor = match server_signing_key() {
					Some(k) => k,
					None => return,
				};
				if !verify_envelope(&response, &anchor) {
					dbout(1, "MSG_AUTH_FAIL: registration response signature verification failed.");
					return;
				}
				if let Some(b64) = response.data.as_ref()
					.and_then(|d| d.get("serverpubkey"))
					.and_then(|v| v.as_str()) {
					let inband = base64ct::Base64::decode_vec(b64).ok()
						.and_then(|der| spki_to_raw(&der));
					match inband {
						Some(raw) if raw == anchor => {}
						_ => {
							dbout(1, "MSG_AUTH_FAIL: serverpubkey does not match the signing certificate.");
							return;
						}
					}
				}
				config_set("SRVPUB", &base64ct::Base64::encode_string(&anchor));
				let data = response.data.as_ref();
				if let Some(uid) = data.and_then(|d| d.get("uid")).and_then(|v| v.as_str()) {
					config_set("UID", uid);
					dbout(3, &format!("Registration successful. (UID: {})", uid));
				} else {
					dbout(1, "Registration response did not include a UID.");
				}
				// MQTT broker credentials (protocol §7.1): the secret is
				// delivered only in this signed bootstrap response, and the
				// config DB's file permissions are its protection at rest.
				if let Some(secret) = data.and_then(|d| d.get("mqttsecret")).and_then(|v| v.as_str()) {
					config_set("MQTTSECRET", secret);
				} else {
					dbout(1, "Registration response did not include an MQTT secret.");
				}
				if let Some(host) = data.and_then(|d| d.get("mqtthost")).and_then(|v| v.as_str()) {
					config_set("MQTTHOST", host);
				} else {
					dbout(1, "Registration response did not include an MQTT host.");
				}
				if let Some(port) = data.and_then(|d| d.get("mqttport")).and_then(|v| v.as_str()) {
					config_set("MQTTPORT", port);
				} else {
					dbout(1, "Registration response did not include an MQTT port.");
				}
				// Luminum Server ID (protocol §4.2): required to build the
				// MQTT topic tree luminum/{SID}/{UID}/... .
				if let Some(sid) = data.and_then(|d| d.get("sid")).and_then(|v| v.as_str()) {
					config_set("SID", sid);
				} else {
					dbout(1, "Registration response did not include a server ID (SID).");
				}
				// Client TLS certificate (protocol §7.1 v1.1): the server
				// signed the presented CSR into the P2P channel
				// certificate. Absent when the server could not issue one
				// (e.g. no CA material) - certrenew covers that later.
				if let Some(b64cert) = data.and_then(|d| d.get("clientcert")).and_then(|v| v.as_str()) {
					match base64ct::Base64::decode_vec(b64cert) {
						Ok(raw) => {
							let pem = String::from_utf8_lossy(&raw).into_owned();
							if let Err(err) = store_client_cert(&pem) {
								dbout(1, &format!("Client TLS certificate not stored: {}", err));
							}
						}
						Err(_) => dbout(1, "Client TLS certificate in the registration response is not valid base64."),
					}
				}
			} else {
				dbout(1, &format!("Registration failed: {} {}", response.status, response.err.unwrap_or_default()));
			}
		}
		Err(err) => dbout(2, &format!("Unable to send registration to server: {}", err)),
	}
}

// One-shot variant of server_send for CLI flows (deregistration): a single
// connection attempt instead of the startup retry loop - a one-shot command
// reports an unreachable server instead of retrying for 30 seconds at a time
// until interrupted.
fn server_send_once(server_host: &str, server_port: &str, cert_path: &str, message: &Envelope) -> Result<Envelope, Box<dyn Error>> {
	let server_addr_str = format!("{}:{}", server_host, server_port);
	let server_addrs: Vec<SocketAddr> = server_addr_str.to_socket_addrs()?.collect();
	if server_addrs.is_empty() {
		return Err("No addresses found for hostname".into());
	}
	let mut sconn = connect_any(&server_addrs)
		.map_err(|err| format!("Connection to Luminum server failed: {}", err))?;
	// Same I/O bounds as server_connect: a stalled handshake or a silent
	// server must not hang a one-shot command (deregistration) forever.
	sconn.set_read_timeout(Some(IO_TIMEOUT))?;
	sconn.set_write_timeout(Some(IO_TIMEOUT))?;
	let cert_buffer = fs::read(cert_path)?;
	let mut builder = TlsConnector::builder();
	builder.add_root_certificate(native_tls::Certificate::from_pem(&cert_buffer)?);
	let connector = builder.build()?;
	let mut server_stream = connector.connect(server_host, sconn)?;
	frame_write(&mut server_stream, message)?;
	let response = frame_read(&mut server_stream)?;
	Ok(response)
}

// Deregistration probe (protocol §4.1): the MQTT broker's credential
// rejection alone cannot say why the credentials were refused, so ask the
// bootstrap channel - authenticated by per-message signature against the
// stored public key, independent of mosquitto's password_file - whether the
// server still recognizes this endpoint. A signed check-in under the
// client's UID receives:
//   OK                the endpoint is active; the server's MQTT credential
//                     store is out of sync (keep retrying; self-heals)
//   ERR DEACTIVATED   the record was deactivated (client-initiated
//                     unregister)
//   ERR BAD_SIGNATURE the AUTH record is gone (console Deregister)
// A connection that fails, times out, or answers anything else is
// undecidable. As with every server->client message (protocol §3.3), the
// response must verify against the server signing key; an unverifiable
// response is undecidable.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DeregProbe { Active, Gone, Unknown }

fn dereg_probe(shost: &str, sport: &str, uid: &str, seed: &[u8; 32], checkin: u64, srvpub: Option<&[u8; 32]>) -> DeregProbe {
	let probe = build_checkin_envelope(uid, seed, checkin);
	match server_send_once(shost, sport, &crt_path(), &probe) {
		Ok(resp) if srvpub.map_or(false, |k| verify_envelope(&resp, k)) => {
			if resp.status == "OK" {
				DeregProbe::Active
			} else {
				match resp.err.as_deref() {
					Some("DEACTIVATED") | Some("BAD_SIGNATURE") => DeregProbe::Gone,
					_ => DeregProbe::Unknown,
				}
			}
		}
		_ => DeregProbe::Unknown,
	}
}

// Deregistration (protocol §6.1, core/unregister): the sanctioned uninstall
// flow. Sends a signed unregister request over the bootstrap channel; the
// server deactivates the endpoint's record (CSTATE = 'DEACT') and revokes
// its MQTT credentials. On a verified OK - or ERR DEACTIVATED, meaning the
// server has already deregistered this endpoint - the local configuration
// database is removed: the next installation starts fresh (new keypair, new
// UUID, new endpoint record). Any other outcome keeps the configuration so
// the operator can retry. The stored keypair is read, never regenerated: a
// client whose keypair is lost cannot authenticate a deregistration.
fn deregister_with_server() {
	let ccfg = parse_clientconfig();
	let uid = match ccfg.get("UID") {
		Some(u) => u.clone(),
		None => {
			dbout(1, "Endpoint is not registered with the Luminum server. Nothing to deregister.");
			process::exit(1);
		}
	};
	let seed = match ccfg.get("CLPPRV") {
		Some(prv) => match base64ct::Base64::decode_vec(prv) {
			Ok(raw) if raw.len() == 32 => {
				let mut seed = [0u8; 32];
				seed.copy_from_slice(&raw);
				seed
			}
			_ => {
				dbout(1, "Stored client keypair is invalid; cannot authenticate the deregistration.");
				process::exit(1);
			}
		},
		None => {
			dbout(1, "No client signing keypair on file; cannot authenticate the deregistration.");
			process::exit(1);
		}
	};

	let mut msg = new_envelope("client", &uid, "core", "unregister", "noreg", None);
	sign_envelope(&mut msg, &seed);
	// A one-shot command reports a missing bootstrap address like every
	// other failure here (logged exit 1) instead of panicking.
	let (server_host, server_port) = match (ccfg.get("SHOST"), ccfg.get("SPORT")) {
		(Some(h), Some(p)) => (h.as_str(), p.as_str()),
		_ => {
			dbout(1, "No bootstrap address on file (SHOST/SPORT); cannot authenticate the deregistration.");
			process::exit(1);
		}
	};

	match server_send_once(server_host, server_port, &crt_path(), &msg) {
		Ok(response) => {
			if response.action != "unregister" {
				dbout(1, "Unexpected response to deregistration request.");
				process::exit(1);
			}
			// The response must be signed by the validated server signing
			// key (bootstrap trust anchor, protocol §7.1).
			let anchor = match server_signing_key() {
				Some(k) => k,
				None => process::exit(1),
			};
			if !verify_envelope(&response, &anchor) {
				dbout(1, "MSG_AUTH_FAIL: deregistration response signature verification failed.");
				process::exit(1);
			}
			let already = response.status == "ERR" && response.err.as_deref() == Some("DEACTIVATED");
			if response.status != "OK" && !already {
				dbout(1, &format!("Deregistration failed: {} {}", response.status, response.err.unwrap_or_default()));
				process::exit(1);
			}
			// Server-side deactivation confirmed: remove the local
			// configuration (keypair, UUID, registration, credentials).
			if let Err(err) = fs::remove_file(cfg_path()) {
				dbout(1, &format!("Deregistered on the server, but the local configuration could not be removed: {}", err));
				dbout(1, "Remove the configuration database manually to complete the uninstall.");
				process::exit(1);
			}
			dbout(3, "Endpoint deregistered. Local configuration removed.");
			dbout(4, "The next installation will register as a new endpoint.");
		}
		Err(err) => {
			dbout(1, &format!("Unable to send deregistration to server: {}", err));
			process::exit(1);
		}
	}
}

// ---------------------------------------------------------------------------
// Sensors (protocol §6.1, §7.3)
//
// The client-side home for sensor definitions. The server delivers them in a
// core/config command (data.sensors) immediately before the core/query that
// uses them; the client upserts each entry into the SENSORS table of its
// config DB and later executes the named sensors, answering with their
// output.
// ---------------------------------------------------------------------------

// Ensure the SENSORS table exists in the client config DB.
fn ensure_sensors_table() {
	let conn = match Connection::open(cfg_path()) {
		Ok(conn) => conn,
		Err(err) => {
			dbout(1, &format!("Could not open the configuration database for the sensor table: {}", err));
			return;
		}
	};
	conn.execute(
		"create table if not exists SENSORS ( SID integer not null primary key, NAME text not null, LSTYPE text not null, LSCRIPT text not null )",
		[],
	).expect("Error: Could not create the SENSORS table.");
	conn.close().unwrap();
}

// The sensors currently on file: SID -> (script type, script) for this
// platform (the SENSORS table stores this client's own pair).
fn sensor_definitions() -> HashMap<i64, (String, String)> {
	let mut defs: HashMap<i64, (String, String)> = HashMap::new();
	let conn = match Connection::open(cfg_path()) {
		Ok(conn) => conn,
		Err(err) => {
			dbout(1, &format!("Could not open the configuration database for sensors: {}", err));
			return defs;
		}
	};
	let mut stmt = match conn.prepare("select SID, LSTYPE, LSCRIPT from SENSORS") {
		Ok(stmt) => stmt,
		Err(err) => {
			dbout(1, &format!("Could not read the SENSORS table: {}", err));
			return defs;
		}
	};
	let rows = match stmt.query_map(params![], |row| {
		Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?, row.get::<_, String>(2)?))
	}) {
		Ok(rows) => rows,
		Err(err) => {
			dbout(1, &format!("Could not read the SENSORS table: {}", err));
			return defs;
		}
	};
	for row in rows {
		if let Ok((sid, lstype, lscript)) = row {
			defs.insert(sid, (lstype, lscript));
		}
	}
	defs
}

// This client's script pair for one config entry (protocol §7.3): the
// Windows client runs the Windows pair (wstype/wscript) and nothing else.
// Ok(Some(pair)) is a sensor defined for this OS; Ok(None) is a sensor the
// server did not define for this OS (a broadcast config carries the query's
// sensors for every platform, so this is normal and the entry is skipped);
// Err is a pair that is present but malformed (INVALID_DATA).
fn sensor_pair_for_this_os(entry: &serde_json::Value) -> Result<Option<(String, String)>, ()> {
	let wstype = entry.get("wstype").and_then(|v| v.as_str());
	let wscript = entry.get("wscript").and_then(|v| v.as_str());
	match (wstype, wscript) {
		(None, _) | (_, None) => Ok(None),
		(Some(t), Some(s)) => {
			if (t == "powershell" || t == "vbscript" || t == "batch" || t == "python") && !s.is_empty() {
				Ok(Some((t.to_string(), s.to_string())))
			} else {
				Err(())
			}
		}
	}
}

// core/config (protocol §6.1, §7.3): the server pushes the sensor
// definitions this endpoint will be asked to run. data.sensors is an array
// of {sid, name, lstype, lscript, mstype, mscript, wstype, wscript}; this
// client stores only the pair for its own OS and skips sensors the server
// did not define for it. Returns an error string for the response envelope,
// or None when applied.
fn apply_sensor_config(env: &Envelope) -> Option<String> {
	let list = match env.data.as_ref().and_then(|d| d.get("sensors")).and_then(|v| v.as_array()) {
		Some(list) => list,
		None => return Some(String::from("INVALID_DATA")),
	};
	let mut defs: Vec<(i64, String, String, String)> = Vec::new();
	for entry in list {
		let sid = match entry.get("sid").and_then(|v| v.as_i64()) {
			Some(s) if s > 0 && s <= i32::MAX as i64 => s,
			_ => return Some(String::from("INVALID_DATA")),
		};
		let name = match entry.get("name").and_then(|v| v.as_str()) {
			Some(n) if !n.is_empty() => n.to_string(),
			_ => return Some(String::from("INVALID_DATA")),
		};
		let (wstype, wscript) = match sensor_pair_for_this_os(entry) {
			Ok(Some(pair)) => pair,
			Ok(None) => continue,
			Err(()) => return Some(String::from("INVALID_DATA")),
		};
		defs.push((sid, name, wstype, wscript));
	}
	let conn = match Connection::open(cfg_path()) {
		Ok(conn) => conn,
		Err(_) => return Some(String::from("DB_ERROR")),
	};
	let mut stmt = match conn.prepare("insert or replace into SENSORS (SID,NAME,LSTYPE,LSCRIPT) values (?1,?2,?3,?4)") {
		Ok(stmt) => stmt,
		Err(_) => return Some(String::from("DB_ERROR")),
	};
	for (sid, name, lstype, lscript) in &defs {
		if stmt.execute(params![sid, name, lstype, lscript]).is_err() {
			return Some(String::from("DB_ERROR"));
		}
	}
	dbout(3, &format!("sensor definitions applied ({} sensor(s))", defs.len()));
	None
}

// core/setcheckinint (protocol §6.1, §7.2): the server directs the check-in
// interval. data.checkin_secs is the interval in seconds; it is persisted
// (CHECKIN_SECS) so it survives restarts, and applied to the check-in task
// immediately (the next check-in uses the new cadence).
fn apply_checkinint(env: &Envelope, checkin_interval: &Arc<AtomicU64>) -> Option<String> {
	let secs = match env.data.as_ref().and_then(|d| d.get("checkin_secs")).and_then(|v| v.as_u64()) {
		Some(s) if (1..=86400).contains(&s) => s,
		_ => return Some(String::from("INVALID_DATA")),
	};
	config_set("CHECKIN_SECS", &secs.to_string());
	checkin_interval.store(secs, Ordering::SeqCst);
	dbout(3, &format!("check-in interval set to {}s (server config)", secs));
	None
}

// core/setdebug: the server toggles debug logging. data.debug is a bool; it is
// persisted (DEBUG) so it survives restarts and applied to the global DEBUG
// flag immediately.
fn apply_setdebug(env: &Envelope) -> Option<String> {
	let on = match env.data.as_ref().and_then(|d| d.get("debug")).and_then(|v| v.as_bool()) {
		Some(b) => b,
		None => return Some(String::from("INVALID_DATA")),
	};
	config_set("DEBUG", if on { "1" } else { "0" });
	DEBUG.store(on, Ordering::SeqCst);
	dbout(3, &format!("debug mode {} (server config)", if on { "enabled" } else { "disabled" }));
	None
}

// A UUID v4 in the envelope id format (protocol §5.1).
// The interpreter for a stored sensor WSTYPE. The server's Windows type set
// (admin/sensormap.php): powershell, vbscript, batch, python.
fn sensor_prog(wstype: &str) -> Option<&'static str> {
	match wstype {
		"powershell" => Some("powershell.exe"),
		"vbscript" => Some("cscript.exe"),
		"batch" => Some("cmd.exe"),
		"python" => Some("python"),
		_ => None,
	}
}

// Normalize the script's line endings to CRLF before running it. The
// console stores scripts with LF endings, which powershell, python, and
// cscript all accept, but cmd.exe only parses LF-terminated batch lines on
// Windows 10 1809 and later - CRLF works on every version.
fn normalize_newlines(script: &str) -> String {
	script.replace("\r\n", "\n").replace('\r', "\n").replace('\n', "\r\n")
}

// Run one sensor script to completion. powershell, batch, and python all
// read a script from stdin; vbscript cannot, so it is written to a temp
// file that cscript runs and is deleted afterwards.
async fn run_sensor_script(wstype: &str, script: &str) -> Result<String, Box<dyn Error>> {
	use tokio::io::AsyncWriteExt;
	use tokio::process::Command;
	let prog = sensor_prog(wstype).ok_or_else(|| Box::from("unknown sensor type") as Box<dyn Error>)?;
	if wstype == "vbscript" {
		let path = std::env::temp_dir().join(format!("luminum-{}.vbs", uuid4()));
		std::fs::write(&path, script)?;
		let out = Command::new(prog)
			.arg("//nologo")
			.arg(&path)
			.stdout(Stdio::piped())
			.stderr(Stdio::piped())
			.kill_on_drop(true)
			.spawn()?
			.wait_with_output()
			.await?;
		let _ = std::fs::remove_file(&path);
		if !out.status.success() {
			return Err(Box::from(format!("exit status: {}", out.status)));
		}
		return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
	}
	let mut args: Vec<&str> = Vec::new();
	if wstype == "powershell" {
		// -NoProfile/-NonInteractive keep the run deterministic; -Command -
		// reads the script from stdin.
		args.extend(["-NoProfile", "-NonInteractive", "-Command", "-"]);
	}
	let mut child = Command::new(prog)
		.args(args)
		.stdin(Stdio::piped())
		.stdout(Stdio::piped())
		.stderr(Stdio::piped())
		.kill_on_drop(true)
		.spawn()?;
	if let Some(mut stdin) = child.stdin.take() {
		stdin.write_all(script.as_bytes()).await?;
	}
	let out = child.wait_with_output().await?;
	if !out.status.success() {
		return Err(Box::from(format!("exit status: {}", out.status)));
	}
	Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

// Execute one sensor of a query; returns its results entry: {sid, output}
// on success, {sid, err} on failure (protocol §6.1). Parameter injection
// (§7.3): the server resolved the final values (defaults merged); the client
// substitutes each ${name} point in the script.
async fn run_sensor(sid: i64, params: &HashMap<String, String>, defs: &HashMap<i64, (String, String)>) -> serde_json::Value {
	let (wstype, wscript) = match defs.get(&sid) {
		Some(def) => def,
		None => return serde_json::json!({ "sid": sid, "err": "UNKNOWN_SENSOR" }),
	};
	if sensor_prog(wstype).is_none() {
		return serde_json::json!({ "sid": sid, "err": "UNKNOWN_SENSOR" });
	}
	let mut script = wscript.clone();
	for (k, v) in params {
		script = script.replace(&format!("${{{}}}", k), v);
	}
	script = normalize_newlines(&script);
	match tokio::time::timeout(Duration::from_secs(SENSOR_TIMEOUT_SECS), run_sensor_script(wstype, &script)).await {
		Ok(Ok(output)) => serde_json::json!({ "sid": sid, "output": output }),
		Ok(Err(err)) => {
			dbout(1, &format!("sensor {} failed to run: {}", sid, err));
			serde_json::json!({ "sid": sid, "err": "EXEC_ERROR" })
		}
		Err(_) => {
			dbout(1, &format!("sensor {} timed out after {}s", sid, SENSOR_TIMEOUT_SECS));
			serde_json::json!({ "sid": sid, "err": "TIMEOUT" })
		}
	}
}

// Compare a sensor output to a condition value (protocol §7.3): numerically
// when both sides parse as finite numbers, otherwise as case-insensitive
// strings, with =~ / !~ as substring tests.
fn cond_compare(out: &str, op: &str, value: &str) -> bool {
	let a = out.trim();
	let b = value.trim();
	let (na, nb): (Option<f64>, Option<f64>) = (
		a.parse::<f64>().ok().filter(|x| x.is_finite()),
		b.parse::<f64>().ok().filter(|x| x.is_finite()),
	);
	let numeric = na.is_some() && nb.is_some();
	let (la, lb) = (a.to_ascii_lowercase(), b.to_ascii_lowercase());
	match op {
		"==" => { if numeric { na.unwrap() == nb.unwrap() } else { la == lb } }
		"!=" => { if numeric { na.unwrap() != nb.unwrap() } else { la != lb } }
		"=~" => la.contains(&lb),
		"!~" => !la.contains(&lb),
		">" => { if numeric { na.unwrap() > nb.unwrap() } else { la > lb } }
		">=" => { if numeric { na.unwrap() >= nb.unwrap() } else { la >= lb } }
		"<" => { if numeric { na.unwrap() < nb.unwrap() } else { la < lb } }
		"<=" => { if numeric { na.unwrap() <= nb.unwrap() } else { la <= lb } }
		_ => false, // an unknown operator cannot match
	}
}

// Evaluate a query condition tree against this endpoint (protocol §7.3).
// A leaf runs its condition sensor and compares the output to the value; a
// leaf whose sensor is unknown to the endpoint or fails to run evaluates
// false, so the endpoint stays silent rather than answering a query it
// cannot filter.
async fn eval_condition(node: &serde_json::Value, defs: &HashMap<i64, (String, String)>) -> bool {
	if let Some(logic) = node.get("logic").and_then(|v| v.as_str()) {
		let (left, right) = match (node.get("left"), node.get("right")) {
			(Some(l), Some(r)) => (l, r),
			_ => return false,
		};
		let l = Box::pin(eval_condition(left, defs)).await;
		let r = Box::pin(eval_condition(right, defs)).await;
		return if logic == "AND" { l && r } else { l || r };
	}
	let sid = match node.get("sid").and_then(|v| v.as_i64()) {
		Some(s) if s > 0 => s,
		_ => return false,
	};
	let op = match node.get("op").and_then(|v| v.as_str()) {
		Some(o) => o.to_string(),
		None => return false,
	};
	let value = match node.get("value").and_then(|v| v.as_str()) {
		Some(v) => v.to_string(),
		None => return false,
	};
	let mut params: HashMap<String, String> = HashMap::new();
	if let Some(obj) = node.get("params").and_then(|v| v.as_object()) {
		for (k, v) in obj {
			if let Some(s) = v.as_str() { params.insert(k.clone(), s.to_string()); }
		}
	}
	match run_sensor(sid, &params, defs).await.get("output").and_then(|v| v.as_str()) {
		Some(out) => cond_compare(out, &op, &value),
		None => {
			dbout(3, &format!("condition sensor {} did not run; treating as non-matching", sid));
			false
		}
	}
}

// core/query (protocol §6.1, §7.3): execute the named sensors and build the
// answer envelope (action=answer, data.qid echoed, one results entry per
// sensor). A malformed query is answered with the qid echoed when it is
// recoverable, so the server can still correlate it. An answer that would
// exceed the 64 KiB MQTT cap comes back as ERR/OUTPUT_TOO_LARGE until the
// data channel (§8.3) is in place. When the query carries a condition tree
// that evaluates false on this endpoint, a NO_MATCH answer is returned
// (data.qid echoed, no results): the server records it so it knows this
// endpoint processed the query (§7.3).
async fn apply_query(env: &Envelope, uid: &str) -> Option<Envelope> {
	let (qid, sensors) = match env.data.as_ref() {
		Some(d) => {
			let qid = match d.get("qid").and_then(|v| v.as_str()).filter(|q| is_uuid4(q)) {
				Some(q) => q.to_string(),
				None => return Some(query_err(uid, None, "INVALID_DATA")),
			};
			match d.get("sensors").and_then(|v| v.as_array()) {
				Some(list) if !list.is_empty() => (qid, list.clone()),
				_ => return Some(query_err(uid, Some(&qid), "INVALID_DATA")),
			}
		}
		None => return Some(query_err(uid, None, "INVALID_DATA")),
	};
	let defs = sensor_definitions();
	// Condition filtering (§7.3): before running any retrieve sensor, an
	// endpoint on which the tree evaluates false answers NO_MATCH (no
	// results) so the server knows it processed the query.
	if let Some(conds) = env.data.as_ref().and_then(|d| d.get("conditions")) {
		if !eval_condition(conds, &defs).await {
			dbout(3, &format!("query {} conditions not met on this endpoint; answering NO_MATCH", qid));
			return Some(query_no_match(uid, &qid));
		}
	}
	let mut results: Vec<serde_json::Value> = Vec::new();
	let mut ok_count = 0usize;
	for entry in sensors {
		let sid = match entry.get("sid").and_then(|v| v.as_i64()).filter(|s| *s > 0) {
			Some(sid) => sid,
			None => {
				results.push(serde_json::json!({
					"sid": entry.get("sid").cloned().unwrap_or(serde_json::Value::Null),
					"err": "INVALID_DATA"
				}));
				continue;
			}
		};
		let mut params: HashMap<String, String> = HashMap::new();
		let params_ok = match entry.get("params") {
			None | Some(serde_json::Value::Null) => true,
			Some(serde_json::Value::Object(obj)) => {
				let mut ok = true;
				for (k, v) in obj {
					if k.is_empty() || k.len() > 64 || !k.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
						ok = false;
						break;
					}
					match v.as_str() {
						Some(s) if s.len() <= 1024 => { params.insert(k.clone(), s.to_string()); }
						_ => { ok = false; break; }
					}
				}
				ok
			}
			Some(_) => false,
		};
		if !params_ok {
			results.push(serde_json::json!({ "sid": sid, "err": "INVALID_DATA" }));
			continue;
		}
		let result = run_sensor(sid, &params, &defs).await;
		if result.get("output").is_some() {
			ok_count += 1;
		}
		results.push(result);
	}
	let status = if ok_count == results.len() { "OK" } else if ok_count > 0 { "PARTIAL" } else { "ERR" };
	let mut resp = new_envelope("client", uid, "core", "answer", status, Some(serde_json::json!({ "qid": qid, "results": results })));
	if status == "ERR" {
		resp.err = Some(String::from("SENSOR_ERROR"));
	}
	let payload = serde_json::to_vec(&resp).expect("Error: unable to serialize the answer envelope");
	if payload.len() > 65536 {
		let mut oob = new_envelope("client", uid, "core", "answer", "ERR", Some(serde_json::json!({ "qid": qid })));
		oob.err = Some(String::from("OUTPUT_TOO_LARGE"));
		dbout(1, &format!("answer for qid {} is {} bytes, over the MQTT limit; reporting OUTPUT_TOO_LARGE", qid, payload.len()));
		return Some(oob);
	}
	Some(resp)
}

// A malformed query is answered on the answer action, echoing the qid when
// one was recoverable so the server can still correlate by data.qid.
fn query_err(uid: &str, qid: Option<&str>, err: &str) -> Envelope {
	let mut resp = new_envelope("client", uid, "core", "answer", "ERR", qid.map(|q| serde_json::json!({ "qid": q })));
	resp.err = Some(err.to_string());
	resp
}

// The no-match answer (protocol §7.3): the query's condition tree evaluated
// false on this endpoint, so it carries the qid (for correlation) and no
// results. The server records it per endpoint; it is not an answer, so it
// does not complete the command.
fn query_no_match(uid: &str, qid: &str) -> Envelope {
	new_envelope("client", uid, "core", "answer", "NO_MATCH", Some(serde_json::json!({ "qid": qid })))
}

// ---------------------------------------------------------------------------
// MQTT control channel (protocol §4)
// ---------------------------------------------------------------------------

// Check-in interval (seconds). The server is the source of truth (protocol
// §7.2): once it has delivered an interval, the persisted CHECKIN_SECS wins.
// Until the first delivery, LUMINUM_CHECKIN_SECS (testing) or the built-in
// default applies. Protocol §4.4: status check-ins are QoS 0, retained.
fn checkin_secs(ccfg: &HashMap<String, String>) -> u64 {
	if let Some(secs) = ccfg.get("CHECKIN_SECS").and_then(|v| v.parse().ok()) {
		if secs > 0 { return secs; }
	}
	std::env::var("LUMINUM_CHECKIN_SECS").ok().and_then(|v| v.parse().ok()).unwrap_or(CHECKIN_SECS)
}

// Build and sign a check-in envelope (protocol §6.1: action=checkin,
// status=OK). checkin is the interval the client is currently using
// (seconds); the server compares it with its own CHECKININT and pushes a
// correction when they differ (protocol §7.2).
fn build_checkin_envelope(uid: &str, seed: &[u8; 32], checkin: u64) -> Envelope {
	let endpointname = gethostname().to_string_lossy().into_owned();
	let ip_address = local_ip().map(|a| a.to_string()).unwrap_or_default();
	let data = serde_json::json!({
		"hostname": endpointname,
		"osplat": OSPLAT,
		"osrel": get_os_release(),
		"clientver": VER,
		"ipv4": ip_address,
		"checkin_secs": checkin,
		// P2P capability (docs/p2p.md 7.4): this build carries the peer
		// channel, so the broker may select the endpoint as a source.
		"p2p": true
	});
	let mut msg = new_envelope("client", uid, "core", "checkin", "OK", Some(data));
	sign_envelope(&mut msg, seed);
	msg
}

// The check-in envelope's JSON wire bytes (the MQTT status topic payload).
fn build_checkin(uid: &str, seed: &[u8; 32], checkin: u64) -> Vec<u8> {
	serde_json::to_vec(&build_checkin_envelope(uid, seed, checkin)).expect("Error: unable to serialize check-in envelope")
}

// The client's long-lived MQTT control channel (protocol §4): connects to the
// broker over TLS with username/password auth, a persistent session, and a
// pre-signed offline LWT; subscribes to its command topic; publishes periodic
// check-ins on the status topic; and processes incoming commands. Reconnects
// automatically on failure (poll() re-establishes the connection).
async fn mqtt_run(ccfg: HashMap<String, String>, p2p: luminum_p2p::P2P) {
	use rumqttc::{AsyncClient, ConnectReturnCode, ConnectionError, Event, LastWill, MqttOptions, Packet, QoS, Transport};
	use std::collections::VecDeque;

	// MQTT connection parameters (protocol §4.1). A missing value means the
	// control channel cannot start; the client keeps running (IPC, Lumys).
	let uid = match ccfg.get("UID") { Some(v) => v.clone(), None => return };
	let sid = match ccfg.get("SID") { Some(v) => v.clone(), None => { dbout(1, "No server ID (SID) on file; MQTT control channel unavailable."); return; } };
	let secret = match ccfg.get("MQTTSECRET") { Some(v) => v.clone(), None => { dbout(1, "No MQTT secret on file; MQTT control channel unavailable."); return; } };
	let host = match ccfg.get("MQTTHOST") { Some(v) => v.clone(), None => { dbout(1, "No MQTT host on file; MQTT control channel unavailable."); return; } };
	// The registration response's mqttport is the server's live value and
	// wins; the MPORT provisioned out of band is the fallback for a
	// response that omits it (protocol §2, §4.1).
	let port: u16 = match ccfg.get("MQTTPORT").and_then(|p| p.parse().ok())
		.or_else(|| ccfg.get("MPORT").and_then(|p| p.parse().ok())) {
		Some(p) => p,
		None => { dbout(1, "No valid MQTT port on file; MQTT control channel unavailable."); return; }
	};

	let (seed, _clpub) = client_keypair(&ccfg);
	let srvpub = server_pubkey(&ccfg);

	// Topic tree (protocol §4.2). The client subscribes to its own command
	// topic plus the group command topics it belongs to: all endpoints, its OS,
	// and any custom groups (GROUPS = comma-separated names, set by the server
	// via a setgroups command). Groups carry commands only (server -> client);
	// responses/check-ins always go to the per-UID topics below.
	let status_topic = format!("luminum/{}/{}/status", sid, uid);
	let resp_topic = format!("luminum/{}/{}/resp", sid, uid);
	let events_topic = format!("luminum/{}/{}/events", sid, uid);
	let mut cmd_topics: Vec<String> = vec![
		format!("luminum/{}/{}/cmd", sid, uid),
		format!("luminum/{}/all/cmd", sid),
		format!("luminum/{}/os/{}/cmd", sid, OSPLAT.to_lowercase()),
	];
	if let Some(groups) = ccfg.get("GROUPS") {
		for g in groups.split(',').map(|s| s.trim()).filter(|s| !s.is_empty()) {
			cmd_topics.push(format!("luminum/{}/grp/{}/cmd", sid, g));
		}
	}

	// LWT: a pre-signed offline envelope (protocol §7.5), retained, QoS 1.
	// Re-sent in the CONNECT packet on every (re)connect.
	let mut offline = new_envelope("client", &uid, "core", "checkin", "offline", None);
	sign_envelope(&mut offline, &seed);
	let offline_payload = serde_json::to_vec(&offline).expect("Error: unable to serialize LWT envelope");
	let will = LastWill::new(&status_topic, offline_payload, QoS::AtLeastOnce, true);

	// TLS trust anchor: the server certificate (config/server.crt).
	let ca = match fs::read(crt_path()) {
		Ok(c) => c,
		Err(_) => { dbout(1, "Server certificate not found (config/server.crt); MQTT control channel unavailable."); return; }
	};

	let mut mopts = MqttOptions::new(&uid, &host, port);
	mopts.set_transport(Transport::tls(ca, None, None));
	mopts.set_credentials(&uid, &secret);
	mopts.set_clean_session(false);
	mopts.set_keep_alive(Duration::from_secs(60));
	mopts.set_max_packet_size(65536, 65536);
	mopts.set_last_will(will);

	let (client, mut eventloop) = AsyncClient::new(mopts, 100);
	// Share the MQTT client with the P2P context (docs/p2p.md 5.3 item 3):
	// the data sessions (spawned on their own threads) publish their reports
	// through this same client.
	*p2p.mqtt.lock().unwrap() = Some(client.clone());

	// Shared connection state for the check-in subtask and the P2P context
	// (docs/p2p.md 5.3 item 3): the data sessions gate their progress reports
	// on this flag and fall back to the out-queue for terminal reports when
	// the control channel is down.
	let connected = p2p.connected.clone();

	// Check-in interval (seconds), shared with the check-in subtask. The
	// server can change it via core/setcheckinint (protocol §7.2); the
	// persisted value (CHECKIN_SECS) is the source of truth once delivered.
	let checkin_interval = Arc::new(AtomicU64::new(checkin_secs(&ccfg)));

	// Periodic check-ins (protocol §4.4). Gated on connection state so no
	// check-ins accumulate in the request channel while offline. The interval
	// is re-read every tick so a server-directed change applies from the next
	// check-in (protocol §7.2).
	let checkin_client = client.clone();
	let checkin_seed = seed;
	let checkin_uid = uid.clone();
	let checkin_topic = status_topic.clone();
	let checkin_flag = connected.clone();
	let checkin_interval_task = checkin_interval.clone();
	spawn(async move {
		let mut interval = time::interval(Duration::from_secs(checkin_interval_task.load(Ordering::SeqCst)));
		loop {
			interval.tick().await;
			let current = checkin_interval_task.load(Ordering::SeqCst);
			if interval.period().as_secs() != current {
				interval.reset_after(Duration::from_secs(current));
			}
			if !checkin_flag.load(Ordering::SeqCst) { continue; }
			let payload = build_checkin(&checkin_uid, &checkin_seed, current);
			let _ = checkin_client.publish(checkin_topic.clone(), QoS::AtMostOnce, true, payload).await;
			dbout(0, &format!("check-in sent (interval {}s)", current));
		}
	});

	// Command deduplication (protocol §9.2): bounded ring of recent message ids.
	let mut seen: VecDeque<String> = VecDeque::with_capacity(1024);

	// Deregistration probe state (protocol §4.1): last probe time and the
	// verdict it reached, so a persistent credential refusal neither re-logs
	// nor re-probes on every 30s retry.
	let mut last_probe: Option<Instant> = None;
	let mut last_verdict: DeregProbe = DeregProbe::Unknown;

	dbout(3, &format!("MQTT control channel starting ({}:{}, UID {})", host, port, uid));
	loop {
		match eventloop.poll().await {
			Ok(Event::Incoming(Packet::ConnAck(_))) => {
				connected.store(true, Ordering::SeqCst);
				dbout(3, &format!("MQTT connected; subscribing to {} command topic(s)", cmd_topics.len()));
				for topic in &cmd_topics {
					if let Err(err) = client.subscribe(topic, QoS::AtLeastOnce).await {
						dbout(1, &format!("MQTT subscribe failed ({}): {}", topic, err));
					}
				}
				// Immediate check-in on (re)connect: lets the server see us
				// promptly and overwrites any stale retained offline status.
				let payload = build_checkin(&uid, &seed, checkin_interval.load(Ordering::SeqCst));
				let _ = client.publish(&status_topic, QoS::AtMostOnce, true, payload).await;
				// One-shot P2P manifest sync (docs/p2p.md 8.1): let the server
				// rebuild PKGHOLDERS from what this endpoint holds.
				luminum_p2p::publish_have(&p2p).await;
				// Flush any events queued while the control channel was down
				// (protocol §9.1): re-publish to the per-UID events topic, then
				// mark them sent.
				drain_outqueue(&client, &events_topic, &uid, &seed).await;
			}
			Ok(Event::Incoming(Packet::Publish(p))) => {
				if !cmd_topics.contains(&p.topic) { continue; }
				let Ok(text) = std::str::from_utf8(&p.payload) else { continue };
				let Ok(env) = serde_json::from_str::<Envelope>(text) else { continue };
				// Verify the server's signature (protocol §3.3).
				let Some(srvpub) = &srvpub else {
					dbout(1, "No server signing key on file; cannot verify command.");
					continue;
				};
				if !verify_envelope(&env, srvpub) {
					dbout(1, "MSG_AUTH_FAIL: command signature verification failed.");
					continue;
				}
				// Deduplicate by message id (protocol §9.2).
				if seen.contains(&env.id) { continue; }
				seen.push_back(env.id.clone());
				while seen.len() > 1024 { seen.pop_front(); }
				dbout(3, &format!("MQTT command received: lumy={} action={}", env.lumy, env.action));
				// Apply the command (protocol 6) and build the response
				// envelope; the response is signed and published on the
				// per-UID resp topic (the server's worker correlates it back
				// to the outbox: setgroups/config by action, answers by
				// data.qid). A query whose conditions do not match on this
				// endpoint is answered NO_MATCH (§7.3).
				if let Some(mut resp) = handle_command(&client, &mut cmd_topics, &env, &uid, &sid, &checkin_interval).await {
					dbout(0, &format!("command {} {} -> {}", env.lumy, env.action, resp.status));
					sign_envelope(&mut resp, &seed);
					let payload = serde_json::to_vec(&resp).expect("Error: unable to serialize response");
					if let Err(err) = client.publish(&resp_topic, QoS::AtLeastOnce, false, payload).await {
						dbout(1, &format!("MQTT response publish failed: {}", err));
					}
				}
				// P2P fetcher (docs/p2p.md 8.1): a grant-form deploy whose
				// grant carries peer sources triggers the in-session source
				// walk on a blocking thread. A server-only grant (the seed
				// path) is served by the broker's 10704 push instead.
				if env.lumy == "core" && env.action == "deploy" {
					luminum_p2p::spawn_fetch(&p2p, &env);
				}
			}
			Ok(_) => {}
			Err(ConnectionError::ConnectionRefused(code)) => {
				connected.store(false, Ordering::SeqCst);
				// Both credential-refusal connack codes: 4 (bad username or
				// password) and 5 (not authorized) - brokers differ on which
				// they send for a rejected password_file entry.
				let credential_refusal = matches!(code, ConnectReturnCode::BadUserNamePassword | ConnectReturnCode::NotAuthorized);
				if !credential_refusal {
					// Protocol version, client id, or broker unavailability:
					// a configuration or broker-state problem, not a
					// credential revocation - retry as before.
					dbout(1, &format!("MQTT connection refused (code {:?}); check credentials.", code));
					time::sleep(Duration::from_secs(30)).await;
					continue;
				}
				// A credential refusal is the broker's authoritative "this
				// identity is not accepted"; retrying the same secret cannot
				// change it. Ask the bootstrap channel (signature-
				// authenticated, independent of the MQTT password store)
				// what the server thinks of this endpoint, rate-limited so a
				// persistent refusal cannot turn the probe into its own
				// retry loop.
				let due = last_probe.map_or(true, |t| Instant::now().duration_since(t) >= PROBE_EVERY);
				if due {
					last_probe = Some(Instant::now());
					let (shost, sport) = (ccfg.get("SHOST").cloned(), ccfg.get("SPORT").cloned());
					last_verdict = match (shost, sport) {
						(Some(h), Some(p)) => {
							let (uid, seed, checkin, srv) = (uid.clone(), seed, checkin_interval.load(Ordering::SeqCst), srvpub);
							// server_send_once is blocking (bounded by
							// CONNECT_TIMEOUT/IO_TIMEOUT); keep it off the
							// async runtime.
							tokio::task::spawn_blocking(move || dereg_probe(&h, &p, &uid, &seed, checkin, srv.as_ref()))
								.await
								.unwrap_or(DeregProbe::Unknown)
						}
						_ => DeregProbe::Unknown,
					};
				}
				match last_verdict {
					DeregProbe::Gone => {
						dbout(1, "MQTT credentials rejected and the server no longer recognizes this endpoint: it has been deregistered. The MQTT control channel will not retry; reinstall or re-provision the client to register a new endpoint.");
						break;
					}
					DeregProbe::Active => {
						if due {
							dbout(1, "MQTT credentials rejected, but the server accepted the bootstrap check-in: the server's MQTT credential store is likely out of sync. Retrying.");
						}
						time::sleep(Duration::from_secs(30)).await;
					}
					DeregProbe::Unknown => {
						if due {
							dbout(1, "MQTT credentials rejected and the bootstrap probe reached no verdict. Retrying slowly.");
						}
						time::sleep(SLOW_RETRY).await;
					}
				}
			}
			Err(err) => {
				connected.store(false, Ordering::SeqCst);
				dbout(2, &format!("MQTT connection error: {} (reconnecting)", err));
				time::sleep(Duration::from_secs(5)).await;
			}
		}
	}
}

// Dispatch a verified command and build its response envelope (protocol 6).
// The response is signed and published by the caller. Core actions:
// setgroups/setcheckinint/config/query are applied (a query whose conditions
// do not match is answered NO_MATCH, §7.3); deploy awaits the data channel
// (§8.3); client-originated actions and unknown actions/lumys are rejected
// per §6.3. Lumy namespaces are routed over MQTT as a follow-on (§6.2);
// until then a non-core lumy is answered UNKNOWN_LUMY.
async fn handle_command(
	client: &rumqttc::AsyncClient,
	cmd_topics: &mut Vec<String>,
	env: &Envelope,
	uid: &str,
	sid: &str,
	checkin_interval: &Arc<AtomicU64>,
) -> Option<Envelope> {
	if env.lumy != "core" {
		return Some(cmd_error(uid, &env.lumy, &env.action, "UNKNOWN_LUMY"));
	}
	match env.action.as_str() {
		"setgroups" => match apply_setgroups(client, cmd_topics, env, sid).await {
			Some(err) => Some(cmd_error(uid, &env.lumy, &env.action, &err)),
			None => Some(cmd_ok(uid, &env.lumy, &env.action)),
		},
		"setcheckinint" => match apply_checkinint(env, checkin_interval) {
			Some(err) => Some(cmd_error(uid, &env.lumy, &env.action, &err)),
			None => Some(cmd_ok(uid, &env.lumy, &env.action)),
		},
		"setdebug" => match apply_setdebug(env) {
			Some(err) => Some(cmd_error(uid, &env.lumy, &env.action, &err)),
			None => Some(cmd_ok(uid, &env.lumy, &env.action)),
		},
		"config" => match apply_sensor_config(env) {
			Some(err) => Some(cmd_error(uid, &env.lumy, &env.action, &err)),
			None => Some(cmd_ok(uid, &env.lumy, &env.action)),
		},
		// A query whose conditions do not match is answered NO_MATCH (§7.3).
		"query" => apply_query(env, uid).await,
		// The transfer runs on the data channel (10704, docs/p2p.md 3): the
		// server pushes under the grant embedded in the command's ref, and
		// the data session reports the outcome (p2p_fetch_ok/fail). The
		// command is acknowledged here; a command without the grant form is
		// rejected.
		"deploy" => {
			let refv = env.data.as_ref().and_then(|d| d.get("ref"));
			let ok = refv.and_then(|r| r.get("channel")).and_then(|c| c.as_str()) == Some("p2p")
				&& refv.and_then(|r| r.get("grant")).is_some();
			if ok {
				Some(cmd_ok(uid, &env.lumy, &env.action))
			} else {
				Some(cmd_error(uid, &env.lumy, &env.action, "INVALID_DATA"))
			}
		}
		// Client-originated actions (protocol §6.1): never valid on a cmd topic.
		"register" | "checkin" | "unregister" | "report" | "answer" => {
			Some(cmd_error(uid, &env.lumy, &env.action, "INVALID_DIRECTION"))
		}
		_ => Some(cmd_error(uid, &env.lumy, &env.action, "UNKNOWN_ACTION")),
	}
}

// An OK response echoing the command's lumy/action (§6).
fn cmd_ok(uid: &str, lumy: &str, action: &str) -> Envelope {
	new_envelope("client", uid, lumy, action, "OK", None)
}

// An ERR response echoing the command's lumy/action, with the given error.
fn cmd_error(uid: &str, lumy: &str, action: &str, err: &str) -> Envelope {
	let mut resp = new_envelope("client", uid, lumy, action, "ERR", None);
	resp.err = Some(err.to_string());
	resp
}

// core/setgroups (protocol 4.2): the server pushes the endpoint's full
// group-membership list. Applies it immediately (subscribes to newly-added
// group command topics, unsubscribes from the ones left behind) and persists
// it (GROUPS in the config DB) so the membership survives restarts. Returns
// an error string for the response envelope, or None when applied.
async fn apply_setgroups(
	client: &rumqttc::AsyncClient,
	cmd_topics: &mut Vec<String>,
	env: &Envelope,
	sid: &str,
) -> Option<String> {
	// data.groups: array of strings, the full replacement list. Each name
	// must match the charset the server's ACL generation uses
	// (Luminum::MQTT::gen_acl); anything else is rejected as a whole.
	let groups = match env.data.as_ref().and_then(|d| d.get("groups")).and_then(|v| v.as_array()) {
		Some(list) => {
			let mut out = Vec::new();
			for g in list {
				match g.as_str() {
					Some(s) if !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-')) => {
						if !out.iter().any(|x| x == s) { out.push(s.to_string()); }
					}
					_ => return Some(String::from("INVALID_DATA")),
				}
			}
			out
		}
		None => return Some(String::from("INVALID_DATA")),
	};

	let old: Vec<String> = cmd_topics.iter().filter(|t| t.contains("/grp/")).cloned().collect();
	let new: Vec<String> = groups.iter().map(|g| format!("luminum/{}/grp/{}/cmd", sid, g)).collect();

	// Unsubscribe from the groups we no longer belong to; subscribe to the
	// new ones. Subscribes happen before the receipt acknowledgment, so a
	// response the server sees on the resp topic means the membership is
	// already in effect (and in the config DB, below).
	for t in &old {
		if !new.contains(t) {
			if let Err(err) = client.unsubscribe(t).await {
				dbout(1, &format!("MQTT unsubscribe failed ({}): {}", t, err));
			}
		}
	}
	for t in &new {
		if !old.contains(t) {
			if let Err(err) = client.subscribe(t, rumqttc::QoS::AtLeastOnce).await {
				dbout(1, &format!("MQTT subscribe failed ({}): {}", t, err));
			}
		}
	}
	cmd_topics.retain(|t| !t.contains("/grp/"));
	cmd_topics.extend(new);

	if groups.is_empty() {
		config_delete("GROUPS");
	} else {
		config_set("GROUPS", &groups.join(","));
	}
	dbout(3, &format!("setgroups applied: {}",
		if groups.is_empty() { String::from("(no groups)") } else { groups.join(",") }));
	None
}

// ---------------------------------------------------------------------------
// Local IPC (Lumy channel, port 10461)
// ---------------------------------------------------------------------------

fn handle_ipc(stream: TcpStream) -> Result<(), Box<dyn Error>> {
	let mut stream = stream;
	let ccfg = parse_clientconfig();
	let uid = ccfg.get("UID").cloned().unwrap_or_default();
	let (seed, clpub) = client_keypair(&ccfg);

	let env = frame_read(&mut stream)?;
	dbout(4, &format!("IPC message from {}: action={}", env.lumy, env.action));

	// Lumy traffic is signed with the client's key (§8.2); reject
	// anything that does not verify.
	if env.src != "lumy" || !verify_envelope(&env, &clpub) {
		dbout(1, &format!("MSG_AUTH_FAIL: IPC message from {} rejected (src={}, signature={})",
			env.lumy, env.src, if verify_envelope(&env, &clpub) { "valid" } else { "invalid" }));
		let mut resp = new_envelope("client", &uid, &env.lumy, &env.action, "ERR", None);
		resp.err = Some(if env.src != "lumy" { String::from("INVALID_SRC") } else { String::from("BAD_SIGNATURE") });
		sign_envelope(&mut resp, &seed);
		frame_write(&mut stream, &resp)?;
		return Ok(());
	}

	match (env.lumy.to_lowercase().as_str(), env.action.as_str()) {
		// Lumy has no local configuration and is requesting its
		// configuration set from the server.
		(_, "newconfig") => {
			dbout(4, &format!("Received newconfig request from {} Lumy", env.lumy));
			let data = serde_json::json!({
				"hostname": gethostname().to_string_lossy().into_owned(),
				"uid": uid
			});
			let mut req = new_envelope("client", &uid, &env.lumy.to_lowercase(), "newconfig", "new", Some(data));
			sign_envelope(&mut req, &seed);
			let server_host = ccfg.get("SHOST").cloned().unwrap_or_default();
			let server_port = ccfg.get("SPORT").cloned().unwrap_or_default();

			match server_send(&server_host, &server_port, &crt_path(), &req) {
				Ok(response) => {
					// The server's configuration payload must verify
					// before it is handed to the Lumy.
					match server_pubkey(&ccfg) {
						Some(srvpub) if verify_envelope(&response, &srvpub) => {}
						Some(_) => {
							dbout(1, "MSG_AUTH_FAIL: server configuration response failed signature verification.");
							let mut resp = new_envelope("client", &uid, &env.lumy.to_lowercase(), "setconfig", "ERR", None);
							resp.err = Some(String::from("MSG_AUTH_FAIL"));
							sign_envelope(&mut resp, &seed);
							frame_write(&mut stream, &resp)?;
							return Ok(());
						}
						None => dbout(2, "No server signing public key on file; configuration response not verified."),
					}
					if response.status == "OK" {
						dbout(4, &format!("Configuration received from server for {} Lumy", env.lumy));
						let mut resp = new_envelope("client", &uid, &env.lumy.to_lowercase(), "setconfig", "OK", response.data);
						sign_envelope(&mut resp, &seed);
						frame_write(&mut stream, &resp)?;
						dbout(3, &format!("New configuration sent to {} Lumy", env.lumy));
					} else {
						let mut resp = new_envelope("client", &uid, &env.lumy.to_lowercase(), "setconfig", "ERR", None);
						resp.err = Some(response.err.unwrap_or_else(|| String::from("CONFIG_ERROR")));
						sign_envelope(&mut resp, &seed);
						frame_write(&mut stream, &resp)?;
					}
				}
				Err(err) => {
					dbout(2, &format!("Failed to send {} configuration request to server: {}", env.lumy, err));
					let mut resp = new_envelope("client", &uid, &env.lumy.to_lowercase(), "setconfig", "ERR", None);
					resp.err = Some(String::from("SERVER_UNREACHABLE"));
					sign_envelope(&mut resp, &seed);
					frame_write(&mut stream, &resp)?;
				}
			}
		}
		// Lumy alert (e.g., Integrity filesystem change). Events are
		// destined for the server events channel; while the control
		// channel is down, alerts are persisted to the local out-queue for
		// bulk transmission and logged.
		(_, "alert") => {
			dbout(3, &format!("Alert received from {} Lumy", env.lumy));
			queue_alert(&env);
			let mut resp = new_envelope("client", &uid, &env.lumy.to_lowercase(), "alert", "OK", None);
			sign_envelope(&mut resp, &seed);
			frame_write(&mut stream, &resp)?;
		}
		// Unknown action for a known Lumy (§6.3)
		(_, action) => {
			let mut resp = new_envelope("client", &uid, &env.lumy.to_lowercase(), action, "ERR", None);
			resp.err = Some(String::from("UNKNOWN_ACTION"));
			sign_envelope(&mut resp, &seed);
			frame_write(&mut stream, &resp)?;
		}
	}
	Ok(())
}

fn queue_alert(env: &Envelope) {
	if let Some(parent) = Path::new(&outq_path()).parent() {
		fs::create_dir_all(parent).ok();
	}
	let conn = match Connection::open(outq_path()) {
		Ok(conn) => conn,
		Err(err) => {
			dbout(1, &format!("Could not open out-queue database: {}", err));
			return;
		}
	};
	conn.execute(
		"create table if not exists OUTQUEUE ( ID integer primary key autoincrement, TS integer not null, LUMY text not null, ACTION text not null, PAYLOAD text not null, SENT integer not null default 0 )",
		[],
	).expect("Error: Could not create OUTQUEUE table");
	let payload = serde_json::to_string(&env.data).unwrap_or_default();
	conn.execute(
		"insert into OUTQUEUE (TS, LUMY, ACTION, PAYLOAD) values (?1, ?2, ?3, ?4)",
		params![env.ts, env.lumy.to_lowercase(), env.action, payload],
	).expect("Error: Could not queue alert");
	conn.close().unwrap();
}

// Re-publish events that were queued while the control channel was down
// (protocol §9.1). The out-queue persists client->server events to disk when
// the MQTT session is unavailable; on (re)connect they are flushed to the
// per-UID events topic (signed, QoS 1) in ID order and marked SENT. Bounded
// per drain (up to 100) so a large backlog cannot stall the connect path; a
// publish failure stops the flush and leaves the remaining rows un-sent so a
// later drain retries them, preserving order.
async fn drain_outqueue(
	client: &rumqttc::AsyncClient,
	events_topic: &str,
	uid: &str,
	seed: &[u8; 32],
) {
	let conn = match Connection::open(outq_path()) {
		Ok(c) => c,
		Err(_) => return,   // no out-queue yet; nothing to flush
	};
	let rows: Vec<(i64, String, String, String)> = match conn
		.prepare("select ID, LUMY, ACTION, PAYLOAD from OUTQUEUE where SENT = 0 order by ID limit 100")
	{
		Ok(mut sth) => match sth.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))) {
			Ok(it) => it.filter_map(|r| r.ok()).collect(),
			Err(_) => return,   // OUTQUEUE table not created yet
		},
		Err(_) => return,
	};
	if rows.is_empty() {
		conn.close().ok();
		return;
	}
	let mut flushed = 0;
	for (id, lumy, action, payload) in rows {
		let data: serde_json::Value = serde_json::from_str(&payload).unwrap_or(serde_json::Value::Null);
		let mut env = new_envelope("client", uid, &lumy, &action, "OK", Some(data));
		sign_envelope(&mut env, seed);
		let bytes = match serde_json::to_vec(&env) {
			Ok(b) => b,
			Err(_) => continue,
		};
		match client.publish(events_topic, rumqttc::QoS::AtLeastOnce, false, bytes).await {
			Ok(_) => {
				let _ = conn.execute("update OUTQUEUE set SENT = 1 where ID = ?", params![id]);
				flushed += 1;
			}
			Err(err) => {
				dbout(1, &format!("out-queue flush stopped (publish failed): {}", err));
				break;
			}
		}
	}
	if flushed > 0 {
		dbout(3, &format!("Flushed {} queued event(s) to the events topic", flushed));
	}
	conn.close().ok();
}

// ---------------------------------------------------------------------------
// Lumy discovery and launch
// ---------------------------------------------------------------------------

fn discover_lumys() -> HashMap<String, String> {
	let mut lumys: HashMap<String, String> = HashMap::new();
	let modpath = mod_path();
	if !Path::new(&modpath).is_dir() {
		dbout(4, &format!("No modules directory at {}", modpath));
		return lumys;
	}
	if let Ok(entries) = fs::read_dir(&modpath) {
		for entry in entries.flatten() {
			let dir = entry.path();
			if !dir.is_dir() { continue; }
			let name = entry.file_name().to_string_lossy().to_string();
			// Find the Lumy_<Name> binary in the module directory, matching
			// case-insensitively (module dir names are lowercase but binary
			// names may be capitalized, e.g. integrity/Lumy_Integrity). On
			// Windows the binary carries a .exe suffix.
			if let Ok(bin_entries) = fs::read_dir(&dir) {
				for bin in bin_entries.flatten() {
					let bin_name = bin.file_name().to_string_lossy().to_string();
					let stem = bin_name.strip_suffix(".exe").unwrap_or(&bin_name).to_lowercase();
					if bin.path().is_file() && stem == format!("lumy_{}", name).to_lowercase() {
						dbout(4, &format!("Found Lumy: {}", name));
						lumys.insert(name, bin.path().to_string_lossy().into_owned());
						break;
					}
				}
			}
		}
	}
	lumys
}

fn start_lumy(lumy: &str, cmd: &str) {
	dbout(0, &format!("Starting \"{}\" Lumy", lumy));
	match Command::new(cmd).stdout(Stdio::null()).stderr(Stdio::null()).spawn() {
		Ok(_child) => dbout(3, &format!("Successfully started \"{}\" Lumy", lumy)),
		Err(err) => dbout(1, &format!("Unable to start \"{}\" Lumy: {}", lumy, err)),
	}
}

// ---------------------------------------------------------------------------
// Setup (text wizard)
// ---------------------------------------------------------------------------

fn clientsetup() {
	println!("Luminum Client (Windows)\nby Christopher R. Curzio <ccurzio@luminum.net>\n");
	println!("Client Configuration\n--------------------");

	let mut ui_server = String::new();
	print!("Enter Luminum server hostname or IP address: ");
	io::stdout().flush().unwrap();
	io::stdin().read_line(&mut ui_server).expect("Error reading user input");
	let server = ui_server.trim().to_string();

	let mut port: u16 = DPORT;
	loop {
		let mut ui_port = String::new();
		print!("Enter server port [{}]: ", DPORT);
		io::stdout().flush().unwrap();
		io::stdin().read_line(&mut ui_port).unwrap();
		let ui_port = ui_port.trim();
		match ui_port.parse::<u16>() {
			Ok(num) if num >= 1 => { port = num; break; }
			_ => {
				if ui_port.is_empty() { break; }
				println!("Invalid port: {}\n", ui_port);
			}
		}
	}

	let mut ui_server_key = String::new();
	print!("Enter Luminum server key: ");
	io::stdout().flush().unwrap();
	io::stdin().read_line(&mut ui_server_key).expect("Error reading user input");
	let server_key = ui_server_key.trim().to_string();

	// Server certificate: the TLS trust anchor for the bootstrap channel.
	// Validated before anything is written so a bad path leaves no
	// partial configuration behind.
	let mut ui_cert = String::new();
	print!("Enter path to Luminum server certificate: ");
	io::stdout().flush().unwrap();
	io::stdin().read_line(&mut ui_cert).expect("Error reading user input");
	let cert_src = ui_cert.trim().to_string();
	let cert_pem = match fs::read(&cert_src) {
		Ok(pem) if String::from_utf8_lossy(&pem).contains("BEGIN CERTIFICATE") => pem,
		_ => {
			println!("Invalid server certificate: {}", cert_src);
			process::exit(1);
		}
	};

	// Server signing certificate: the bootstrap trust anchor for
	// verifying server→client signatures (protocol §7.1). Optional
	// here, but registration will not succeed without it.
	let mut ui_signing = String::new();
	print!("Enter path to Luminum server signing certificate [blank to skip]: ");
	io::stdout().flush().unwrap();
	io::stdin().read_line(&mut ui_signing).expect("Error reading user input");
	let signing_src = ui_signing.trim().to_string();
	let signing_pem = if signing_src.is_empty() {
		None
	} else {
		match fs::read(&signing_src) {
			Ok(pem) if String::from_utf8_lossy(&pem).contains("BEGIN CERTIFICATE") => Some(pem),
			_ => {
				println!("Invalid server signing certificate: {}", signing_src);
				process::exit(1);
			}
		}
	};

	let fpnt = write_client_config(&server, port, &server_key, &cert_pem, signing_pem.as_deref(), None, None);

	println!("\nLuminum Server: {}", server);
	println!("Server port: {}", port);
	println!("Server certificate: {}", cert_src);
	if signing_pem.is_some() {
		println!("Server signing certificate: {}", signing_src);
	} else {
		println!("Server signing certificate: (none provided - registration requires it)");
	}
	println!("Client fingerprint: {}\n", fpnt);
	println!("Luminum Client configuration complete.");
	process::exit(0);
}

// Shared configuration writer (wizard + provisioning import): persists the
// server trust anchors (TLS cert, and the signing cert when provided), seeds
// the config DB with the server connection parameters, and generates the
// client signing keypair + fingerprint (protocol §3.1). The port map
// (MPORT/IPORT/PPORT/DCPORT, protocol §2) and the check-in interval
// (CHECKIN_SECS, protocol §7.2) are stored when the provisioning file
// carries them; the wizard passes None and the client keeps its built-in
// defaults. Returns the client fingerprint. Both setup paths call this so
// the on-disk layout they produce cannot drift apart.
fn write_client_config(
	server: &str,
	port: u16,
	server_key: &str,
	cert_pem: &[u8],
	signing_pem: Option<&[u8]>,
	ports: Option<&ProvisionPorts>,
	checkin_secs: Option<u64>,
) -> String {
	if let Some(parent) = Path::new(&cfg_path()).parent() {
		fs::create_dir_all(parent).expect("Error: Could not create configuration directory");
	}
	fs::write(crt_path(), cert_pem).expect("Error: Could not save server certificate");
	if let Some(pem) = signing_pem {
		fs::write(signing_crt_path(), pem).expect("Error: Could not save server signing certificate");
	}
	let confconn = Connection::open(cfg_path()).expect("Error: Could not initialize configuration database");
	// KEY is unique: config_set relies on INSERT OR REPLACE semantics.
	confconn.execute("create table if not exists CONFIG ( KEY text not null unique, VALUE text not null )", [])
		.expect("Error: Could not create CONFIG table in configuration database");
	confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params!["SHOST", server])
		.expect("Error: Could not insert SHOST into CONFIG table.");
	confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params!["SPORT", &port.to_string()])
		.expect("Error: Could not insert SPORT into CONFIG table.");
	confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params!["SVRKEY", server_key])
		.expect("Error: Could not insert SVRKEY into CONFIG table.");
	// The server's port map (protocol §2) and check-in interval (§7.2) from
	// the provisioning file: the client dials MPORT (MQTT) and DCPORT
	// (direct connect), opens IPORT (inbound data) and PPORT (P2P peer) on
	// the endpoint, and heartbeats at CHECKIN_SECS. LPORT is the bootstrap
	// port already stored as SPORT above.
	if let Some(ports) = ports {
		for (key, p) in [("MPORT", ports.mport), ("IPORT", ports.iport), ("PPORT", ports.pport), ("DCPORT", ports.dcport)] {
			if let Some(p) = p {
				confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params![key, &p.to_string()])
					.expect("Error: Could not insert port into CONFIG table.");
			}
		}
	}
	if let Some(secs) = checkin_secs {
		confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params!["CHECKIN_SECS", &secs.to_string()])
			.expect("Error: Could not insert CHECKIN_SECS into CONFIG table.");
	}

	// Client signing keypair + fingerprint (protocol §3.1).
	let mut seed = [0u8; 32];
	getrandom::getrandom(&mut seed).expect("Error: unable to obtain randomness for key generation");
	let key = SigningKey::from_bytes(&seed);
	let pubb = *key.verifying_key().as_bytes();
	let fpnt = fingerprint(&pubb);
	confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params!["CLPPRV", base64ct::Base64::encode_string(&seed)])
		.expect("Error: Could not insert CLPPRV into CONFIG table.");
	confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params!["CLPPUB", base64ct::Base64::encode_string(&pubb)])
		.expect("Error: Could not insert CLPPUB into CONFIG table.");
	confconn.execute("insert into CONFIG (KEY,VALUE) values (?1, ?2)", params!["FPNT", &fpnt])
		.expect("Error: Could not insert FPNT into CONFIG table.");
	confconn.close().unwrap();
	// The config DB holds the client's private signing key (CLPPRV). On
	// Windows the install root is admin-owned and the DB inherits those
	// permissions; there is no 0600 equivalent to enforce here.
	fpnt
}

// ---------------------------------------------------------------------------
// Provisioning import (out-of-band setup)
// ---------------------------------------------------------------------------

// The infra-specific provisioning file (config.ini): a single self-contained
// JSON document carrying everything the client needs to register and talk to
// the server. The server-side generator (mkprovision.pl) emits it from an
// installed server's SYSTEM.CONFIG and certificates.
#[derive(Deserialize)]
struct ProvisionServer {
	host: String,
	port: u16,
	key: String,
}

#[derive(Deserialize)]
struct ProvisionCerts {
	server: String,
	signing: String,
}

// The server's port map (protocol §2): the listeners the client dials
// (mport MQTT, lport bootstrap/data, dcport direct connect) and the inbound
// listeners it opens on the endpoint (iport data, pport P2P peer). Optional
// per field for backward compatibility with pre-ports files; a client that
// does not receive a value keeps the built-in default for it.
#[derive(Deserialize)]
struct ProvisionPorts {
	mport: Option<u16>,
	lport: Option<u16>,
	iport: Option<u16>,
	pport: Option<u16>,
	dcport: Option<u16>,
}

#[derive(Deserialize)]
struct ProvisionFile {
	v: String,
	server: ProvisionServer,
	ports: Option<ProvisionPorts>,
	// The server's check-in interval in seconds (protocol §7.2): the
	// heartbeat cadence. Optional for backward compatibility.
	checkin_secs: Option<u64>,
	certificates: ProvisionCerts,
}

// Validate a provisioning certificate before import: it must parse as an
// X.509 certificate and must not be expired. An expired certificate leaves a
// client that cannot connect (server cert) or register (signing cert), so the
// import is refused rather than leaving a broken configuration behind. Returns
// an error message when either check fails.
fn check_cert_validity(label: &str, pem: &str) -> Result<(), String> {
	let der = match pem_to_der(pem.as_bytes()) {
		Some(d) => d,
		None => return Err(format!("Provisioning file {} certificate is not a valid X.509 certificate.", label)),
	};
	let (_, not_after) = match cert_validity(&der) {
		Some(w) => w,
		None => return Err(format!("Provisioning file {} certificate is not a valid X.509 certificate.", label)),
	};
	let now = std::time::SystemTime::now()
		.duration_since(std::time::UNIX_EPOCH)
		.map(|d| d.as_secs() as i64)
		.unwrap_or(0);
	if not_after < now {
		return Err(format!("Provisioning file {} certificate is expired.", label));
	}
	Ok(())
}

// Import a provisioning file in place of the interactive wizard. The file is
// validated fully before anything is written, so a bad file leaves no partial
// configuration behind. Exits the process on success (mirrors clientsetup).
fn clientimport(path: &str) {
	let raw = match fs::read_to_string(path) {
		Ok(r) => r,
		Err(err) => {
			dbout(1, &format!("Could not read provisioning file {}: {}", path, err));
			process::exit(1);
		}
	};
	let prov: ProvisionFile = match serde_json::from_str(&raw) {
		Ok(p) => p,
		Err(err) => {
			dbout(1, &format!("Provisioning file {} is not valid JSON: {}", path, err));
			process::exit(1);
		}
	};

	// Version gate (protocol §10): accept the same MAJOR (1.x).
	if !prov.v.starts_with("1.") {
		dbout(1, &format!("Unsupported provisioning file version: {}", prov.v));
		process::exit(1);
	}
	if prov.server.host.trim().is_empty() {
		dbout(1, "Provisioning file is missing the server host.");
		process::exit(1);
	}
	if prov.server.port == 0 {
		dbout(1, "Provisioning file has an invalid server port.");
		process::exit(1);
	}
	// The port map (protocol §2): present values must be non-zero, and
	// ports.lport must agree with server.port (the same bootstrap/data
	// listener, carried in both places).
	if let Some(ports) = &prov.ports {
		for (name, p) in [("mport", ports.mport), ("lport", ports.lport), ("iport", ports.iport), ("pport", ports.pport), ("dcport", ports.dcport)] {
			if p == Some(0) {
				dbout(1, &format!("Provisioning file has an invalid {} port.", name));
				process::exit(1);
			}
		}
		if let Some(lport) = ports.lport {
			if lport != prov.server.port {
				dbout(1, "Provisioning file ports.lport does not match the server port.");
				process::exit(1);
			}
		}
	}
	// The check-in interval (protocol §7.2): the heartbeat cadence; must be
	// non-zero when present.
	if prov.checkin_secs == Some(0) {
		dbout(1, "Provisioning file has an invalid check-in interval.");
		process::exit(1);
	}
	// SKEY charset (server validates ^[A-Za-z0-9]+$ at registration).
	if prov.server.key.is_empty() || !prov.server.key.chars().all(|c| c.is_ascii_alphanumeric()) {
		dbout(1, "Provisioning file has an invalid server key.");
		process::exit(1);
	}
	// Both certificates are required: the file must carry everything needed to
	// register (the signing cert is the bootstrap trust anchor, protocol §7.1).
	let cert_ok = prov.certificates.server.contains("BEGIN CERTIFICATE");
	let sign_ok = prov.certificates.signing.contains("BEGIN CERTIFICATE");
	if !cert_ok || !sign_ok {
		dbout(1, "Provisioning file is missing a valid server certificate and/or signing certificate.");
		process::exit(1);
	}
	// An expired certificate leaves a client that cannot connect (server cert)
	// or register (signing cert), so refuse to import rather than leave a
	// broken configuration behind.
	if let Err(msg) = check_cert_validity("server", &prov.certificates.server) {
		dbout(1, &msg);
		process::exit(1);
	}
	if let Err(msg) = check_cert_validity("signing", &prov.certificates.signing) {
		dbout(1, &msg);
		process::exit(1);
	}

	let fpnt = write_client_config(
		prov.server.host.trim(),
		prov.server.port,
		&prov.server.key,
		prov.certificates.server.as_bytes(),
		Some(prov.certificates.signing.as_bytes()),
		prov.ports.as_ref(),
		prov.checkin_secs,
	);

	// Plain, unconditional report: the import's outcome must be visible
	// (and logged) with or without --debug, identically on every platform.
	dbplain("Luminum Client provisioning imported.");
	dbplain(&format!("Luminum Server: {}:{}", prov.server.host, prov.server.port));
	if let Some(ports) = &prov.ports {
		if let Some(p) = ports.mport { dbplain(&format!("MQTT port: {}", p)); }
		if let Some(p) = ports.iport { dbplain(&format!("Inbound data port: {}", p)); }
		if let Some(p) = ports.pport { dbplain(&format!("P2P peer port: {}", p)); }
		if let Some(p) = ports.dcport { dbplain(&format!("Direct connect port: {}", p)); }
	}
	if let Some(secs) = prov.checkin_secs {
		dbplain(&format!("Check-in interval: {}s", secs));
	}
	dbplain(&format!("Client fingerprint: {}", fpnt));
	dbplain("Luminum Client configuration complete.");
	process::exit(0);
}

// ---------------------------------------------------------------------------
// Utilities
// ---------------------------------------------------------------------------

fn get_os_release() -> String {
	// The server validates osrel against ^[A-Za-z0-9\s\.\-]+$ (protocol
	// 6.1), so strip anything outside that set from the pretty name.
	#[cfg(target_os = "windows")]
	{
		use windows_sys::Win32::System::Registry::HKEY_LOCAL_MACHINE;
		const NT: &str = r"SOFTWARE\Microsoft\Windows NT\CurrentVersion";
		// The registry ProductName is not reliable for the major version:
		// Windows 11 machines report "Windows 10 Home"/"Windows 10 Pro"
		// there. The build number is authoritative: 22000+ is Windows 11.
		let product = registry_value(HKEY_LOCAL_MACHINE, NT, "ProductName")
			.unwrap_or_else(|| String::from("Windows"));
		let build: Option<u64> = registry_value(HKEY_LOCAL_MACHINE, NT, "CurrentBuildNumber")
			.and_then(|b| b.trim().parse().ok());
		let major = match build {
			Some(b) if b >= 22000 => "Windows 11",
			Some(_) => "Windows 10",
			None => "Windows",
		};
		// Keep only the edition (Home, Pro, ...) from ProductName, dropping
		// its (possibly wrong) "Windows 10"/"Windows 11" prefix.
		let edition = product
			.strip_prefix("Windows 11")
			.or_else(|| product.strip_prefix("Windows 10"))
			.unwrap_or(&product)
			.trim();
		let mut s = if edition.is_empty() {
			major.to_string()
		} else {
			format!("{} {}", major, edition)
		};
		let display = registry_value(HKEY_LOCAL_MACHINE, NT, "DisplayVersion");
		if let Some(d) = display {
			if !d.trim().is_empty() {
				s.push(' ');
				s.push_str(d.trim());
			}
		}
		return s
			.chars()
			.map(|c| if c.is_ascii_alphanumeric() || matches!(c, ' ' | '.' | '-') { c } else { ' ' })
			.collect::<String>()
			.split_whitespace()
			.collect::<Vec<_>>()
			.join(" ");
	}
	#[cfg(not(target_os = "windows"))]
	{
		String::from("Unknown")
	}
}

fn dbout(outlvl: i32, output: &str) {
	// Debug state is read at call time from the global, so a server-side
	// setdebug toggle takes effect immediately (see DEBUG above).
	let debug = DEBUG.load(Ordering::SeqCst);
	let dateformat = StrftimeItems::new("%Y-%m-%d %H:%M:%S");
	let current_datetime = Local::now();
	let formatted_datetime = current_datetime.format_with_items(dateformat).to_string();
	let mut etype = String::new();

	let line = if debug {
		if outlvl == 0 { etype = "PROC".cyan().to_string(); }
		else if outlvl == 1 { etype = "FAIL".red().to_string(); }
		else if outlvl == 2 { etype = "WARN".yellow().to_string(); }
		else if outlvl == 3 { etype = " OK ".green().to_string(); }
		else if outlvl == 4 { etype = "INFO".to_string(); }
		format!("{} [{}] {}", formatted_datetime, etype, output)
	} else if outlvl == 1 {
		output.to_string()
	} else {
		return;
	};

	println!("{}", line);
	// In service mode there is no console; mirror the line to the log file.
	if let Ok(guard) = LOG_FILE.lock() {
		if let Some(path) = guard.clone() {
			if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(&path) {
				let _ = writeln!(f, "{}", line);
			}
		}
	}
}

// Unconditional plain report line: printed whether or not debug mode is on
// and mirrored to the client log. The provisioning import uses it for its
// success report so the outcome is never silent (a one-shot import has no
// signal besides the exit code and whatever it prints).
fn dbplain(output: &str) {
	println!("{}", output);
	if let Ok(guard) = LOG_FILE.lock() {
		if let Some(path) = guard.clone() {
			if let Ok(mut f) = fs::OpenOptions::new().create(true).append(true).open(&path) {
				let _ = writeln!(f, "{}", output);
			}
		}
	}
}

// Point the service log file at <root>/logs/client.log (created if needed).
fn set_log_file() {
	let logdir = format!("{}/logs", base_path());
	fs::create_dir_all(&logdir).ok();
	let logpath = format!("{}/logs/client.log", base_path());
	if let Ok(mut guard) = LOG_FILE.lock() {
		*guard = Some(logpath);
	}
}

// ---------------------------------------------------------------------------
// Windows Service
// ---------------------------------------------------------------------------

// When started by the Service Control Manager, run the client as a service.
// Returns true if we were running as a service (and have now stopped), false
// if we were launched manually (in which case the caller runs foreground).
#[cfg(target_os = "windows")]
mod service {
	use super::*;
	use std::sync::atomic::AtomicPtr;
	use windows_sys::Win32::System::Services::*;
	use windows_sys::Win32::Foundation::*;

	const SERVICE_NAME: &str = "LuminumClient";
	// The service status handle, shared with the control handler so it can
	// report STOP_PENDING. Set before the service reports RUNNING, so the
	// handler never observes a null handle for a real control request.
	static STATUS_HANDLE: AtomicPtr<core::ffi::c_void> = AtomicPtr::new(core::ptr::null_mut());

	unsafe extern "system" fn control_handler(
		ctrl: u32,
		_et: u32,
		_ed: *mut core::ffi::c_void,
		_ctx: *mut core::ffi::c_void,
	) -> u32 {
		match ctrl {
			SERVICE_CONTROL_STOP => {
				let h = STATUS_HANDLE.load(Ordering::SeqCst);
				if !h.is_null() {
					let st = SERVICE_STATUS {
						dwServiceType: SERVICE_WIN32_OWN_PROCESS,
						dwCurrentState: SERVICE_STOP_PENDING,
						dwControlsAccepted: SERVICE_CONTROL_STOP,
						dwWin32ExitCode: 0,
						dwServiceSpecificExitCode: 0,
						dwCheckPoint: 1,
						dwWaitHint: 5000,
					};
					SetServiceStatus(h, &st);
				}
				STOP.store(true, Ordering::SeqCst);
				NO_ERROR
			}
			SERVICE_CONTROL_INTERROGATE => NO_ERROR,
			_ => ERROR_CALL_NOT_IMPLEMENTED,
		}
	}

	unsafe extern "system" fn service_main(_argc: u32, _argv: *mut windows_sys::core::PWSTR) {
		let name = to_wide(SERVICE_NAME);
		let handle = RegisterServiceCtrlHandlerExW(name.as_ptr(), Some(control_handler), std::ptr::null());
		if handle.is_null() {
			return;
		}
		STATUS_HANDLE.store(handle, Ordering::SeqCst);
		let mut st = SERVICE_STATUS {
			dwServiceType: SERVICE_WIN32_OWN_PROCESS,
			dwCurrentState: SERVICE_START_PENDING,
			dwControlsAccepted: SERVICE_CONTROL_STOP,
			dwWin32ExitCode: 0,
			dwServiceSpecificExitCode: 0,
			dwCheckPoint: 0,
			dwWaitHint: 3000,
		};
		SetServiceStatus(handle, &st);
		st.dwCurrentState = SERVICE_RUNNING;
		st.dwCheckPoint = 0;
		SetServiceStatus(handle, &st);

		// The service has no console; log to a file instead.
		set_log_file();

		// Run the client; blocks until the STOP control sets the stop flag.
		if let Ok(rt) = tokio::runtime::Runtime::new() {
			rt.block_on(run_client(true));
		}

		st.dwCurrentState = SERVICE_STOPPED;
		st.dwWin32ExitCode = 0;
		SetServiceStatus(handle, &st);
	}

	pub unsafe fn run() -> bool {
		let mut name = to_wide(SERVICE_NAME);
		let table = [
			SERVICE_TABLE_ENTRYW {
				lpServiceName: name.as_mut_ptr(),
				lpServiceProc: Some(service_main),
			},
			SERVICE_TABLE_ENTRYW {
				lpServiceName: std::ptr::null_mut(),
				lpServiceProc: None,
			},
		];
		StartServiceCtrlDispatcherW(table.as_ptr()) != 0
	}
}

#[cfg(target_os = "windows")]
fn run_service() -> bool {
	unsafe { service::run() }
}

// ---------------------------------------------------------------------------
// Client startup (shared by foreground and service modes)
// ---------------------------------------------------------------------------

async fn run_client() {
	dbout(0, &format!("Starting Luminum Client v{}...", VER));

	let mut ccfg = parse_clientconfig();

	// Register with the server if not yet registered. As a service the client
	// starts at boot, possibly before the network is up, so a single attempt
	// would leave it unregistered until a restart. Retry until registration
	// succeeds (UID written to the config DB) or the client is told to stop.
	loop {
		if ccfg.get("UID").is_some() {
			dbout(3, &format!("Endpoint is registered with UID {}", ccfg.get("UID").unwrap()));
			break;
		}
		dbout(4, "Endpoint is not registered with the Luminum server. Sending registration request...");
		register_with_server(&ccfg);
		// Registration writes UID/SID/MQTT* to the config DB on success; the
		// in-memory snapshot does not reflect that, so re-read it.
		ccfg = parse_clientconfig();
		if ccfg.get("UID").is_some() {
			break;
		}
		dbout(2, "Registration did not complete; retrying in 30 seconds...");
		for _ in 0..30 {
			if STOP.load(Ordering::SeqCst) {
				break;
			}
			time::sleep(Duration::from_secs(1)).await;
		}
		if STOP.load(Ordering::SeqCst) {
			break;
		}
	}

	// Client TLS certificate (protocol §7.1 v1.1): a registered endpoint
	// without a channel certificate on file (fleet upgrade to P2P, or a
	// registration the server could not certificate) requests a re-issue.
	if ccfg.get("UID").is_some() && !Path::new(&client_crt_path()).exists() {
		dbout(4, "No client TLS certificate on file. Requesting a certificate re-issue...");
		certrenew_with_server(&ccfg);
	}

	// Re-read the configuration: the re-issue path (above) may have generated
	// and persisted the signing keypair, which the in-memory snapshot does not
	// reflect. Every component below (P2P context, MQTT LWT, check-ins) loads
	// the keypair from this snapshot - a stale one makes each of them
	// regenerate a fresh keypair, so the LWT would end up signed with a
	// different key than the one ultimately stored.
	ccfg = parse_clientconfig();

	// Sensor definitions table (protocol §7.3): the home for sensor scripts
	// pushed by the server in core/config commands.
	ensure_sensors_table();

	// The P2P context (docs/p2p.md): the shared state for the 10704 seed
	// handler, the 10464 serving handler, and the fetcher. The used-token ring
	// is shared by reference (docs/p2p.md 5.3 item 5): a token consumed on any
	// path is refused on the others. An unregistered endpoint (no UID) or one
	// without the server signing key cannot validate a grant; its sessions are
	// refused. The MQTT client is shared (populated by mqtt_run once the
	// control channel is up) so every data session can publish its reports.
	let (p2p_uid, p2p_seed, p2p_srvpub) = match (ccfg.get("UID"), server_pubkey(&ccfg)) {
		(Some(uid), Some(srvpub)) => {
			let (seed, _pubb) = client_keypair(&ccfg);
			(uid.clone(), seed, srvpub)
		}
		_ => (String::new(), [0u8; 32], [0u8; 32]),
	};
	let p2p_sid = ccfg.get("SID").cloned().unwrap_or_default();
	let p2p_resp_topic = format!("luminum/{}/{}/resp", p2p_sid, p2p_uid);
	let p2p_events_topic = format!("luminum/{}/{}/events", p2p_sid, p2p_uid);
	let p2p = luminum_p2p::P2P {
		base: base_path(),
		osplat: OSPLAT,
		uid: p2p_uid,
		seed: p2p_seed,
		srvpub: p2p_srvpub,
		mqtt: Arc::new(Mutex::new(None)),
		connected: Arc::new(AtomicBool::new(false)),
		resp_topic: p2p_resp_topic,
		events_topic: p2p_events_topic,
		ring: luminum_p2p::token_ring_new(),
		log: Arc::new(move |lvl, msg| dbout(lvl, msg)),
		handle: tokio::runtime::Handle::current(),
	};
	// Terminal reports fall back to the out-queue when the control channel is
	// down (protocol 9.1); the client's queue_alert re-publishes on reconnect.
	luminum_p2p::set_queue_report_hook(Box::new(move |env| queue_alert(env)));

	// MQTT control channel (protocol §4): persistent session, LWT, periodic
	// check-ins, and command handling. Returns immediately (no-op) when the
	// client is not yet registered or lacks MQTT parameters. A clone goes to
	// the task: the IPORT/PPORT listener lookups below still read ccfg.
	spawn(mqtt_run(ccfg.clone(), p2p.clone()));

	// Local IPC listener (Lumy channel)
	let ipc_addr: SocketAddr = format!("127.0.0.1:{}", LPORT).parse().expect("Invalid IPC socket address");
	let ipclistener = match TcpListener::bind(ipc_addr) {
		Ok(l) => {
			dbout(3, &format!("Local IPC configured on port {}", LPORT));
			l
		}
		Err(err) => {
			dbout(1, &format!("Unable to configure local IPC: {}", err));
			process::exit(1);
		}
	};

	// Inbound data listener (server -> client bulk data, protocol §2, §8.3;
	// the P2P seed path, docs/p2p.md 3). Bound at startup like the IPC
	// listener; each connection is served on its own thread. The port is the
	// IPORT provisioned by the server when the file carried one (the server
	// dials the value it provisioned), else the built-in constant for
	// wizard-configured clients.
	let ip_address = local_ip().map(|a| a.to_string()).unwrap_or_default();
	let iport = ccfg.get("IPORT").and_then(|v| v.parse::<u16>().ok()).filter(|&p| p != 0).unwrap_or(IPORT);
	let data_addr: SocketAddr = format!("{}:{}", ip_address, iport).parse().expect("Invalid data socket address");
	let datalistener = match TcpListener::bind(data_addr) {
		Ok(l) => {
			dbout(3, &format!("Incoming data connection configured on port {}", iport));
			l
		}
		Err(err) => {
			dbout(1, &format!("Unable to configure incoming data connection: {}", err));
			process::exit(1);
		}
	};
	// The rustls acceptor configuration (needs the client certificate). An
	// endpoint without the certificate has no acceptor: its sessions are
	// dropped until the endpoint is certificated.
	let p2p_cfg = luminum_p2p::acceptor_config(&p2p);
	let p2p_cfg_peer = p2p_cfg.clone();
	let p2p_data = p2p.clone();
	thread::spawn(move || {
		for stream in datalistener.incoming() {
			match stream {
				Ok(stream) => {
					let (cfg, p) = (p2p_cfg.clone(), p2p_data.clone());
					thread::spawn(move || {
						if let Some(cfg) = cfg {
							luminum_p2p::handle_data_session(&p, stream, cfg);
						} else {
							dbout(2, "Data channel connection dropped: no client TLS certificate on file (the P2P channel is unavailable until the endpoint is certificated).");
						}
					});
				}
				Err(err) => {
					dbout(2, &format!("Error establishing data connection: {}", err));
				}
			}
		}
	});

	// P2P peer listener (client<->client file transfer, docs/p2p.md 2, 8.1;
	// protocol 8.4). Bound at startup like the data listener; this endpoint
	// serves a peer's grant (handle_peer_session). The 1-concurrent-session
	// gate is shared across all peer connections. The port is the PPORT
	// provisioned by the server when the file carried one, else the
	// built-in constant for wizard-configured clients.
	let pport = ccfg.get("PPORT").and_then(|v| v.parse::<u16>().ok()).filter(|&p| p != 0).unwrap_or(PPORT);
	let peer_addr: SocketAddr = format!("{}:{}", ip_address, pport).parse().expect("Invalid P2P socket address");
	let peerlistener = match TcpListener::bind(peer_addr) {
		Ok(l) => {
			dbout(3, &format!("P2P peer connection configured on port {}", pport));
			l
		}
		Err(err) => {
			dbout(1, &format!("Unable to configure P2P peer connection: {}", err));
			process::exit(1);
		}
	};
	let p2p_serving = Arc::new(AtomicUsize::new(0));
	let p2p_peer = p2p.clone();
	thread::spawn(move || {
		for stream in peerlistener.incoming() {
			match stream {
				Ok(stream) => {
					let (cfg, p, serving) = (p2p_cfg_peer.clone(), p2p_peer.clone(), p2p_serving.clone());
					thread::spawn(move || {
						if let Some(cfg) = cfg {
							luminum_p2p::handle_peer_session(&p, stream, cfg, serving);
						} else {
							dbout(2, "P2P connection dropped: no client TLS certificate on file (the P2P channel is unavailable until the endpoint is certificated).");
						}
					});
				}
				Err(err) => {
					dbout(2, &format!("Error establishing P2P connection: {}", err));
				}
			}
		}
	});

	// Discover and launch Lumys
	let lumys = discover_lumys();
	for (lumy, lpath) in &lumys {
		start_lumy(lumy, lpath);
		if lumys.len() > 1 { thread::sleep(Duration::from_secs(2)); }
	}

	// IPC accept loop. Runs on its own thread so the main task can keep
	// the tokio runtime alive (worker threads run the check-in task).
	thread::spawn(move || {
		for stream in ipclistener.incoming() {
			match stream {
				Ok(stream) => {
					thread::spawn(move || {
						if let Err(err) = handle_ipc(stream) {
							dbout(2, &format!("Error handling IPC connection: {}", err));
						}
					});
				}
				Err(err) => {
					dbout(2, &format!("Error establishing IPC connection: {}", err));
				}
			}
		}
	});

	// Keep the client process (and runtime) alive until told to stop.
	loop {
		if STOP.load(Ordering::SeqCst) {
			break;
		}
		time::sleep(Duration::from_secs(1)).await;
	}
	dbout(0, "Luminum Client Terminated.");
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

#[tokio::main]
async fn main() {
	let matches = App::new("Luminum Client (Windows)")
		.version(VER)
		.author("Christopher R. Curzio <ccurzio@luminum.net>")
		.arg(Arg::with_name("setup")
			.short('s')
			.long("setup")
			.help("Set client configuration parameters")
			.takes_value(false))
		.arg(Arg::with_name("debug")
			.short('d')
			.long("debug")
			.help("Enables debug mode")
			.takes_value(false))
		.arg(Arg::with_name("import")
			.short('i')
			.long("import")
			.help("Import a provisioning file (config.ini) instead of the wizard")
			.takes_value(true))
		.arg(Arg::with_name("deregister")
			.long("deregister")
			.help("Deregister this endpoint from the server and remove the local configuration")
			.takes_value(false))
		.get_matches();

	let setup = matches.is_present("setup");
	let import = matches.value_of("import");
	let deregister = matches.is_present("deregister");

	// Debug mode: on when the -d/--debug flag is set or the server last told
	// this endpoint to run in debug mode (persisted in the config DB by the
	// core/setdebug command). The server can override this at runtime.
	DEBUG.store(matches.is_present("debug") || persisted_debug(), Ordering::SeqCst);

	// One-shot configuration modes (exit after running).
	if setup {
		dbout(4, "Starting client setup...");
		if fs::metadata(cfg_path()).is_err() {
			clientsetup();
		} else {
			dbout(1, "Client configuration already exists. Aborting.");
			process::exit(1);
		}
	} else if let Some(path) = import {
		// Wire the log file up before the import so the report (success or
		// failure) is mirrored to <root>/logs/client.log even though the
		// one-shot path never reaches the client-startup set_log_file().
		set_log_file();
		dbout(4, "Starting client provisioning import...");
		if fs::metadata(cfg_path()).is_err() {
			clientimport(path);
		} else {
			dbout(1, "Client configuration already exists. Aborting.");
			process::exit(1);
		}
	} else if deregister {
		dbout(4, "Starting endpoint deregistration...");
		if fs::metadata(cfg_path()).is_err() {
			dbout(1, "Client configuration not found. Nothing to deregister.");
			process::exit(1);
		}
		deregister_with_server();
		process::exit(0);
	}

	// Windows: if we were started by the Service Control Manager, run as a
	// service (blocks until the service is stopped). Otherwise fall through
	// to the foreground client below.
	#[cfg(target_os = "windows")]
	if run_service() {
		return;
	}

	// Foreground break handler (Ctrl+C).
	let _ = ctrlc::set_handler(|| {
		STOP.store(true, Ordering::SeqCst);
		dbout(0, "Received BREAK signal.");
	});

	run_client().await;
}

// ---------------------------------------------------------------------------
// Tests (run on the host build target; the X.509 parser and anchor
// validation are pure Rust and target-independent).
//
// The tests read certificates generated by tests/gen_x509_test_certs.sh
// (which mirrors the server's prepare_ssl/prepare_signing). Set
// LUMINUM_X509_TEST_DIR to that directory; the tests skip if it is unset.
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
	use super::*;

	fn test_dir() -> Option<String> {
		std::env::var("LUMINUM_X509_TEST_DIR").ok()
	}

	fn read(dir: &str, name: &str) -> Vec<u8> {
		fs::read(format!("{}/{}", dir, name)).expect("test cert file missing")
	}

	#[test]
	fn x509_chain_anchor() {
		let Some(dir) = test_dir() else { return };
		let signing = read(&dir, "server-signing.crt");
		let root = read(&dir, "luminum-ca.crt");
		let expected_hex = std::str::from_utf8(&read(&dir, "server-signing.pub.hex"))
			.expect("expected pubkey hex")
			.trim()
			.to_string();
		let mut expected = [0u8; 32];
		for i in 0..32 {
			expected[i] = u8::from_str_radix(&expected_hex[i * 2..i * 2 + 2], 16).expect("hex byte");
		}
		let anchor = validate_signing_anchor(&signing, Some(&root)).expect("chain anchor should validate");
		assert_eq!(anchor, expected, "extracted Ed25519 key must match openssl ground truth");
	}

	#[test]
	fn x509_selfsigned_anchor() {
		let Some(dir) = test_dir() else { return };
		let signing = read(&dir, "server-signing-selfsigned.crt");
		let expected_hex = std::str::from_utf8(&read(&dir, "server-signing-selfsigned.pub.hex"))
			.expect("expected pubkey hex")
			.trim()
			.to_string();
		let mut expected = [0u8; 32];
		for i in 0..32 {
			expected[i] = u8::from_str_radix(&expected_hex[i * 2..i * 2 + 2], 16).expect("hex byte");
		}
		// No root: must validate as self-signed.
		let anchor = validate_signing_anchor(&signing, None).expect("self-signed anchor should validate");
		assert_eq!(anchor, expected, "extracted Ed25519 key must match openssl ground truth");
	}

	#[test]
	fn x509_untrusted_rejected() {
		let Some(dir) = test_dir() else { return };
		let signing = read(&dir, "server-signing.crt");
		// A root that did NOT issue the signing cert must not validate it
		// (and it is not self-signed), so the anchor is rejected.
		let wrong_root = read(&dir, "other-root.crt");
		assert!(validate_signing_anchor(&signing, Some(&wrong_root)).is_none());
	}
}

#[cfg(test)]
mod sensorpair_tests {
	use super::*;

	fn entry(wstype: Option<&str>, wscript: Option<&str>) -> serde_json::Value {
		let mut v = serde_json::json!({ "sid": 1, "name": "Test" });
		if let Some(t) = wstype { v["wstype"] = serde_json::json!(t); }
		if let Some(s) = wscript { v["wscript"] = serde_json::json!(s); }
		v
	}

	#[test]
	fn pair_defined_for_windows() {
		for t in ["powershell", "vbscript", "batch", "python"] {
			assert_eq!(
				sensor_pair_for_this_os(&entry(Some(t), Some("echo hi"))),
				Ok(Some((t.to_string(), "echo hi".to_string())))
			);
		}
	}

	#[test]
	fn pair_missing_for_windows_is_skipped() {
		// A sensor defined only for other platforms (the server stores NULL
		// for disabled platforms) is skipped, not an error.
		assert_eq!(sensor_pair_for_this_os(&entry(None, None)), Ok(None));
		assert_eq!(sensor_pair_for_this_os(&entry(Some("batch"), None)), Ok(None));
		assert_eq!(sensor_pair_for_this_os(&entry(None, Some("echo hi"))), Ok(None));
	}

	#[test]
	fn pair_present_but_malformed_is_invalid() {
		// The Linux/macOS type set is not a Windows type set.
		assert_eq!(sensor_pair_for_this_os(&entry(Some("shell"), Some("x"))), Err(()));
		assert_eq!(sensor_pair_for_this_os(&entry(Some("perl"), Some("x"))), Err(()));
		assert_eq!(sensor_pair_for_this_os(&entry(Some("powershell"), Some(""))), Err(()));
	}

	#[test]
	fn prog_map_covers_the_windows_type_set() {
		assert!(sensor_prog("powershell").is_some());
		assert!(sensor_prog("vbscript").is_some());
		assert!(sensor_prog("batch").is_some());
		assert!(sensor_prog("python").is_some());
		assert!(sensor_prog("shell").is_none());
		assert!(sensor_prog("perl").is_none());
	}

	#[test]
	fn newlines_normalized_to_crlf() {
		assert_eq!(normalize_newlines("echo hi\r\necho there"), "echo hi\r\necho there");
		assert_eq!(normalize_newlines("echo hi\necho there"), "echo hi\r\necho there");
		assert_eq!(normalize_newlines("a\rb\nc"), "a\r\nb\r\nc");
	}
}

#[cfg(test)]
mod provision_cert_tests {
	use super::*;

	// der_time_to_epoch: UTCTime and GeneralizedTime both parse to the same
	// Unix seconds for the same instant.
	#[test]
	fn der_time_epoch_cases() {
		// 2020-01-01 00:00:00 UTC (UTCTime, yy=20 -> 2020).
		assert_eq!(der_time_to_epoch(0x17, b"200101000000Z"), Some(1577836800));
		// 2021-01-01 00:00:00 UTC (UTCTime, yy=21 -> 2021).
		assert_eq!(der_time_to_epoch(0x17, b"210101000000Z"), Some(1609459200));
		// The same instant encoded as GeneralizedTime.
		assert_eq!(der_time_to_epoch(0x18, b"20210101000000Z"), Some(1609459200));
		// An unknown time tag is rejected.
		assert_eq!(der_time_to_epoch(0x05, b"20210101000000Z"), None);
	}

	// The cert-generation tests need the openssl CLI; skip where it is absent
	// (e.g. a Windows host without it).
	fn openssl_available() -> bool {
		Command::new("openssl").arg("version").output().map(|o| o.status.success()).unwrap_or(false)
	}

	fn openssl(args: &[&str]) -> String {
		let out = Command::new("openssl").args(args).output().expect("openssl CLI is required");
		assert!(out.status.success(), "openssl {} failed: {}", args.join(" "), String::from_utf8_lossy(&out.stderr));
		String::from_utf8_lossy(&out.stdout).into_owned()
	}

	fn make_cert(d: &std::path::Path, name: &str, not_before: &str, not_after: &str) -> String {
		let key = d.join(format!("{}.key", name));
		let csr = d.join(format!("{}.csr", name));
		let crt = d.join(format!("{}.crt", name));
		openssl(&["req", "-newkey", "rsa:2048", "-nodes", "-keyout", &key.to_string_lossy(), "-out", &csr.to_string_lossy(), "-subj", "/CN=luminum-test"]);
		openssl(&["x509", "-req", "-in", &csr.to_string_lossy(), "-signkey", &key.to_string_lossy(), "-not_before", not_before, "-not_after", not_after, "-out", &crt.to_string_lossy()]);
		fs::read_to_string(&crt).expect("read generated cert")
	}

	#[test]
	fn cert_validity_cases() {
		if !openssl_available() { return; }
		let d = std::env::temp_dir().join(format!(
			"luminum-provcert-w-{}-{}",
			std::process::id(),
			std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|x| x.as_nanos()).unwrap_or(0)
		));
		fs::create_dir_all(&d).expect("create temp dir");

		let valid = make_cert(&d, "valid", "20200101000000Z", "20990101000000Z");
		assert_eq!(check_cert_validity("server", &valid), Ok(()), "valid certificate must pass");

		let expired = make_cert(&d, "expired", "20200101000000Z", "20210101000000Z");
		let err = check_cert_validity("signing", &expired).unwrap_err();
		assert!(err.contains("expired"), "expired certificate must be reported as expired, got: {}", err);
		assert!(err.contains("signing"), "the message must name the certificate, got: {}", err);

		let err = check_cert_validity("server", "not a certificate").unwrap_err();
		assert!(err.contains("not a valid X.509"), "a non-certificate must be reported as invalid, got: {}", err);

		let _ = fs::remove_dir_all(&d);
	}
}

#[cfg(test)]
mod connect_any_tests {
	use super::*;
	use std::io::Read;

	#[test]
	fn falls_back_to_next_address_when_first_fails() {
		// An IPv4-only listener: the address list leads with the IPv6
		// loopback on the same port (refused, or unreachable on a box
		// without IPv6), so the dial must fall through to the IPv4 one.
		let listener = TcpListener::bind("127.0.0.1:0").expect("bind IPv4 loopback");
		let port = listener.local_addr().expect("listener addr").port();
		let v6: SocketAddr = format!("[::1]:{}", port).parse().expect("parse IPv6 addr");
		let v4: SocketAddr = format!("127.0.0.1:{}", port).parse().expect("parse IPv4 addr");
		let mut sconn = connect_any(&[v6, v4]).expect("must fall back to the IPv4 address");
		let (mut peer, _) = listener.accept().expect("accept");
		sconn.write_all(b"x").expect("write");
		let mut buf = [0u8; 1];
		assert_eq!(peer.read(&mut buf).expect("read"), 1);
		assert_eq!(buf, [b'x']);
	}

	#[test]
	fn all_addresses_failing_returns_err() {
		// A port nothing listens on (taken and released by a listener):
		// every dial is refused and the error surfaces.
		let listener = TcpListener::bind("127.0.0.1:0").expect("bind IPv4 loopback");
		let port = listener.local_addr().expect("listener addr").port();
		drop(listener);
		let a: SocketAddr = format!("127.0.0.1:{}", port).parse().expect("parse addr");
		let b: SocketAddr = format!("[::1]:{}", port).parse().expect("parse addr");
		assert!(connect_any(&[a, b]).is_err());
	}
}
