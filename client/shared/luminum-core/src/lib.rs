// luminum-core: the Luminum wire-protocol primitives (docs/protocol.md).
//
// Every direct channel uses length-prefixed frames: a 4-byte big-endian length
// followed by a JSON envelope (§8.2). The envelope format is §5.1. Every
// outgoing envelope is signed with the sender's Ed25519 key over the canonical
// JSON (§3.3, §5.3); receivers verify against the sender's public key.
//
// This crate is shared by the Linux, macOS, and Windows clients. The code here
// is platform-independent and was previously duplicated byte-for-byte in each
// client's main.rs.

use base64ct::Encoding;
use chrono::Local;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::error::Error;
use std::io::{Read, Write};

// ---------------------------------------------------------------------------
// Envelope (protocol §5.1)
// ---------------------------------------------------------------------------

// The fields are public: the clients read them directly (env.src, env.uid,
// env.data, ...) and set env.err on refusals, exactly as they did when the
// struct lived in the same module. Construction goes through new_envelope.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Envelope {
	pub v: String,
	pub id: String,
	pub ts: i64,
	pub src: String,
	pub uid: String,
	pub lumy: String,
	pub action: String,
	pub status: String,
	#[serde(skip_serializing_if = "Option::is_none")]
	pub err: Option<String>,
	#[serde(skip_serializing_if = "Option::is_none")]
	pub data: Option<serde_json::Value>,
	#[serde(skip_serializing_if = "Option::is_none")]
	pub sig: Option<String>,
}

pub fn new_envelope(src: &str, uid: &str, lumy: &str, action: &str, status: &str, data: Option<serde_json::Value>) -> Envelope {
	Envelope {
		v: String::from("1.0"),
		id: uuid4(),
		ts: Local::now().timestamp(),
		src: String::from(src),
		uid: String::from(uid),
		lumy: String::from(lumy),
		action: String::from(action),
		status: String::from(status),
		err: None,
		data,
		// Signed in place before transmission (sign_envelope, §3.3).
		sig: None,
	}
}

pub fn uuid4() -> String {
	let mut b = [0u8; 16];
	getrandom::getrandom(&mut b).expect("Error: unable to obtain randomness for UUID");
	b[6] = (b[6] & 0x0f) | 0x40;
	b[8] = (b[8] & 0x3f) | 0x80;
	format!("{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
		b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
}

// A canonical UUIDv4 string (8-4-4-4-12 hex, version 4, variant 1).
pub fn is_uuid4(s: &str) -> bool {
	let b = s.as_bytes();
	b.len() == 36
		&& b[8] == b'-' && b[13] == b'-' && b[18] == b'-' && b[23] == b'-'
		&& b[0..8].iter().all(|c| c.is_ascii_hexdigit())
		&& b[9..13].iter().all(|c| c.is_ascii_hexdigit())
		&& b[14..18].iter().all(|c| c.is_ascii_hexdigit())
		&& b[19..23].iter().all(|c| c.is_ascii_hexdigit())
		&& b[24..36].iter().all(|c| c.is_ascii_hexdigit())
}

// ---------------------------------------------------------------------------
// Framing (protocol §8.2): 4-byte big-endian length + JSON payload
// ---------------------------------------------------------------------------

const MAX_FRAME: usize = 16 * 1024 * 1024; // 16 MiB data channel cap

pub fn frame_write<W: Write>(w: &mut W, env: &Envelope) -> Result<(), Box<dyn Error>> {
	let payload = serde_json::to_vec(env)?;
	if payload.len() > MAX_FRAME {
		return Err(Box::from("Frame payload exceeds maximum size"));
	}
	let len = (payload.len() as u32).to_be_bytes();
	w.write_all(&len)?;
	w.write_all(&payload)?;
	w.flush()?;
	Ok(())
}

pub fn frame_read<R: Read>(r: &mut R) -> Result<Envelope, Box<dyn Error>> {
	let mut lenbuf = [0u8; 4];
	r.read_exact(&mut lenbuf)?;
	let len = u32::from_be_bytes(lenbuf) as usize;
	if len == 0 || len > MAX_FRAME {
		return Err(Box::from("Invalid frame length"));
	}
	let mut payload = vec![0u8; len];
	r.read_exact(&mut payload)?;
	let env: Envelope = serde_json::from_slice(&payload)?;
	Ok(env)
}

// ---------------------------------------------------------------------------
// Ed25519 signatures (protocol §3.3, §5.3)
// ---------------------------------------------------------------------------

// SPKI/DER encoding of an Ed25519 public key (RFC 8410): a fixed
// 12-byte header followed by the raw 32-byte key.
const SPKI_ED25519_PREFIX: [u8; 12] = [0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00];

pub fn spki_der(pub_bytes: &[u8; 32]) -> Vec<u8> {
	let mut der = SPKI_ED25519_PREFIX.to_vec();
	der.extend_from_slice(pub_bytes);
	der
}

// Extract the raw 32-byte public key from an SPKI/DER encoding.
pub fn spki_to_raw(der: &[u8]) -> Option<[u8; 32]> {
	if der.len() != 44 || der[..12] != SPKI_ED25519_PREFIX[..] {
		return None;
	}
	let mut raw = [0u8; 32];
	raw.copy_from_slice(&der[12..]);
	Some(raw)
}

// Fingerprint: lowercase hex SHA-256 of the SPKI/DER public key (§3.1).
pub fn fingerprint(pub_bytes: &[u8; 32]) -> String {
	let digest = Sha256::digest(spki_der(pub_bytes));
	let mut hex = String::with_capacity(64);
	for b in digest { hex.push_str(&format!("{:02x}", b)); }
	hex
}

// Canonical JSON for signing (§5.3): keys sorted lexicographically at
// every level, no whitespace, RFC 8259 escaping, minimal number form.
// serde_json's Value uses a BTreeMap (byte-ordered keys) and its
// serializer emits exactly this form, so building the Value with the
// `sig` field omitted is sufficient.
pub fn canonical_json(env: &Envelope) -> String {
	let mut v = serde_json::json!({
		"v": env.v,
		"id": env.id,
		"ts": env.ts,
		"src": env.src,
		"uid": env.uid,
		"lumy": env.lumy,
		"action": env.action,
		"status": env.status,
	});
	if let Some(err) = &env.err { v["err"] = serde_json::json!(err); }
	if let Some(data) = &env.data { v["data"] = data.clone(); }
	serde_json::to_string(&v).expect("Error: unable to serialize canonical envelope")
}

pub fn sign_envelope(env: &mut Envelope, seed: &[u8; 32]) {
	let key = SigningKey::from_bytes(seed);
	let sig = key.sign(canonical_json(env).as_bytes());
	env.sig = Some(base64ct::Base64::encode_string(sig.to_bytes().as_slice()));
}

pub fn verify_envelope(env: &Envelope, pub_bytes: &[u8; 32]) -> bool {
	let Some(sig_b64) = env.sig.as_deref() else { return false; };
	let Ok(sig_raw) = base64ct::Base64::decode_vec(sig_b64) else { return false; };
	let Ok(signature) = Signature::from_slice(&sig_raw) else { return false; };
	let Ok(key) = VerifyingKey::from_bytes(pub_bytes) else { return false; };
	key.verify(canonical_json(env).as_bytes(), &signature).is_ok()
}
