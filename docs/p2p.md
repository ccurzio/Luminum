# Luminum P2P File Distribution — Design

**Version:** 0.2-draft
**Status:** PROPOSED — design for review; nothing here is built yet.
**Depends on:** `docs/protocol.md` v1.0-draft (envelope, framing, signing, MQTT control plane).

**Revisions:** 0.2 — swarm mechanics settled: ordered multi-source grants with
in-session fallback (§5.1, §6.1), transfer progress monitoring
(`p2p_progress`, `CLIENTS.P2PTRANSFERS`, §6.2, §7.5), transfer depth decided as
file-level with a piece-ready grant/manifest structure (§1), and the client TLS
implementation fixed to rustls (§4.4).

---

## 1. Purpose

Distribute package files from the server to many clients without the server being the
bottleneck. Once any client legitimately holds a file, the server may direct other
clients to fetch that file from the holding client. The server remains the authority:

1. **No client ever receives a file unless the server directs it to.** A transfer
   happens only under a server-signed, single-use transfer grant.
2. **The server decides who serves whom.** Holder tracking, source selection, and
   re-routing on failure are all server-side decisions.
3. **The server is always a valid source.** It holds every file it has published and
   is the fallback when no peer can serve (the "seed" path).

P2P is an extension of the existing bulk-data reference pattern (protocol §8.3), not
a new transport paradigm: same framing, same envelope, same signing, same trust
roots. The only new ingredients are a peer listener port, a client TLS identity, and
the transfer grant.

### Swarm model: private tracker

This is a **server-orchestrated swarm** — the "private tracker" variant of P2P
distribution — deliberately not a public BitTorrent-style swarm. In a public swarm,
possession of the metadata authorizes any peer to join; that violates requirement 1
above. Here the server plays the tracker role: it knows who holds what, it selects
the sources, and it signs a grant for every transfer. The swarm still grows
exponentially — each finished downloader becomes a source for the next batch of the
same deploy (fan-out), so the server uploads a small seed batch and the remainder of
the fleet copies at LAN speed.

**Transfer depth (decided):** v1 is **file-level** — whole-file streams with an
ordered fallback source list in the grant, automatic seeding, and full progress
monitoring. The grant and manifest structures are **piece-ready**: per-piece
SHA-256 can be added later as a minor protocol version (protocol §10 unknown-field
tolerance) to support BitTorrent-style parallel piece fetch if ~1 GB packages strain
single-source transfers (§13). v1 does not do piece-level fetch.

### Repository model (Phase 0)

The server's file **repository** is a content-addressed store under the install
root: `content/files/{aa}/{bb}/{sha256}` (the first two hash bytes as
subdirectories). A file's identity *is* its SHA-256 — the same identity grants,
holder manifests, and client-side verification use — so deduplication is free and
integrity is structural. Original file names live in the catalog
(`CONTENT.FILES`), not on disk.

Files reach the repository through **ingestion vectors**; all vectors converge on
one discovery path:

| Vector | How bytes arrive | Config key (default) |
|---|---|---|
| HTTP | Chunked console upload (small chunk POSTs reassembled server-side; PHP/nginx body limits rule out a single multipart POST for GB-scale files) | `REPOHTTP` (`Enabled`) |
| NFS | The server exports the staging directory; the operator mounts it and copies files in | `REPONFS` (`Disabled`) |
| SMB | Same, over a Samba share | `REPOSMB` (`Disabled`) |

Each vector has a staging directory (`content/staging/{http,nfs,smb}/`). The
broker runs a **discovery scan** every 60 s over the enabled vectors: a file is
accepted only when its mtime is ≥ 10 s old (an in-flight NFS/SMB copy keeps a
fresh mtime and is picked up on a later tick), then it is hashed (streaming
SHA-256), deduped against `CONTENT.FILES`, registered, and moved into the
content-addressed store. NFS/SMB drops go through that scan; HTTP uploads are
registered **immediately by the upload API's finish action** (the same
hash/dedupe/move steps, in PHP) so the console's create-package form can attach
the file without waiting for a scan tick. The scan still covers the http
staging directory as a safety net for a finish whose registration step failed
(the DONE row lets it resolve the original name), and a re-upload of the same
content dedupes onto the existing `FILES` row. Files the create-package form
registered but never saved are cleaned up the same way: the form's Cancel/Leave
fires an immediate **discard** (upload API `?action=discard`, which deletes a
`FILES` row only when no `PKGFILES` row references it), and the broker's
periodic scan runs an **orphan sweep** over `FILES` rows with no `PKGFILES`
reference staged more than 24 h ago (row + blob) as the safety net for exits
that never reach the discard (back button, closed tab).

**Cataloged, not authorized.** A file in the repository is inert: it becomes
distributable only when an administrator attaches it to a package (console, later
phase), which is the authorization gate. This bounds the risk of the writable
NFS/SMB exports — an attacker who reaches an export can fill disk with inert
files, not inject distributable content. The exports themselves must still be
access-restricted (host allowlist / valid users) when the vector is enabled.

`CONTENT.PKGFILES` is the **attachment** table: it links a repository file
(`FILEID`) into a package (`PKGID`) for one OS with its install `PATH` inside the
package. Size and hash come from `CONTENT.FILES`.

NFS/SMB *export* configuration (the distro's NFS/Samba daemons) is generated by
setup when the vector is enabled; the distro packages themselves
(`nfs-kernel-server`, `samba`) are a per-distro install dependency flagged in
§12.

---

## 2. Port allocation

| Port | Name | Direction | Purpose |
|---|---|---|---|
| 8883 | `MPORT` | client → server | MQTT control plane (existing) |
| 10465 | `LPORT` | client → server | Bootstrap + client→server bulk data (existing) |
| **10464** | **`PPORT`** | **client ↔ client** | **P2P file transfer (new)** |
| 10704 | `IPORT` | server → client | Server→client bulk data / seed path (existing, reserved) |
| 10461 | `LPORT_LOCAL` | local | Lumy IPC (existing) |

**10704 is already reserved** for the server→client data channel (protocol §2, §8.3):
the server opens a TLS connection to `client:10704` to push package bytes. The client
already binds it on all three platforms (handler not yet implemented). It stays
dedicated to the server; P2P traffic never uses it.

**10464 (`PPORT`) is the new peer listener.** Every registered client binds it at
startup, exactly like `IPORT`. Any client may connect to any other client's 10464,
but the connection is only useful if the initiator presents a valid transfer grant
(§5). As with 10704, reachability (NAT/firewall) is the operator's responsibility.

---

## 3. Current state (what the design builds on / what is missing)

| Item | State |
|---|---|
| Envelope + Ed25519 signing + canonical JSON | Implemented (client + broker) |
| MQTT control plane, outbox (`CLIENTS.COMMANDS`) | Implemented |
| Bootstrap channel (10465), registration | Implemented |
| Client inbound data listener (10704) | Bound on client; handler is a TODO; server side not implemented |
| `deploy` command | Queued by broker; client answers `NOT_IMPLEMENTED` |
| Package storage / upload | Implemented (Phase 0) — content-addressed file store + `FILES`/`UPLOADS`/`PKGFILES` catalog, chunked HTTP upload API, and the console's Create New Package form (files attached per OS, package + attachments stored) |
| Client content directories | `Packages/` and `Downloads/` exist in the install layout (all platforms) |
| Luminum CA | Exists in generate mode (`luminum-ca.crt`/`.key`); import mode falls back to the self-signed server certificate as its own trust anchor |
| Client TLS identity | **Does not exist** — clients authenticate to the server one-way only. This design adds it (§4) |

**Prerequisite (Phase 0):** the server must actually hold package files with
per-file SHA-256 hashes before any of this can work. P2P distributes what the
package upload feature stores; it does not replace that feature.

---

## 4. Peer trust: client certificates

P2P channels carry file bytes between endpoints that have no prior relationship.
Two requirements:

- **Confidentiality in transit** — TLS 1.2+ on 10464, no plaintext fallback
  (protocol §2 rule).
- **Peer identity** — the serving client must be able to prove *which* endpoint is
  on the other end, so the server's grant (which names a specific requester UID)
  can be bound to the actual peer.

Neither is provided by today's one-way TLS. The design reuses the existing trust
root: **the Luminum CA issues each client a TLS certificate at registration.**

### 4.1 Issuance (registration extension)

The registration flow (protocol §7.1) gains one exchange:

1. At first run, alongside the Ed25519 signing keypair, the client generates a
   dedicated TLS keypair (P-256 ECDSA) and a CSR. The private key never leaves the
   endpoint.
2. The `register` request carries `tls_csr` (base64 PEM CSR).
3. The server signs the CSR with **the key that issued the server TLS
   certificate** — `luminum-ca.key` in generate mode, or the server certificate's
   own key in import/self-signed mode (mirroring the existing `prepare_signing`
   fallback). Subject: `CN = luminum-client-{UID}`; the UID is the identity.
4. The signed certificate (PEM) is returned in the signed `register` response as
   `clientcert`. The client stores it at `config/client.crt` next to
   `config/client.key` (both mode 0600).

No new trust material reaches the client: it verifies peer certificates against the
same root it already uses for the server (`luminum-ca.crt`, or the self-signed
`server.crt` in import mode). A client certificate chains to that root by
construction.

### 4.2 Verification on the P2P channel

Both ends of a 10464 connection perform mutual TLS:

- Each side presents its client certificate + key.
- Each side verifies the peer's certificate against its trusted root and extracts
  the peer UID from the CN (`luminum-client-{UID}`).
- The serving client additionally requires **peer UID == grant requester UID**
  (§5.3) — this binds the server's grant to the authenticated channel identity. A
  client holding a grant cannot hand it to a third party over its own connection,
  because the third party's certificate would name a different UID.

### 4.3 Revocation (v1 limitation)

v1 has no CRL/OCSP. Mitigations: grants are single-use and expire in 5 minutes, so
the exposure window for a de-registered or deactivated certificate is bounded; the
server stops issuing grants for deactivated UIDs immediately. Certificate
validity is set to 1 year at issuance; re-issuance on re-registration replaces the
stored certificate. A revocation list is a documented v2 item.

### 4.4 TLS implementation (client)

The P2P channels (10464 in both directions, and the client-side acceptor of the
10704 seed path) are implemented with **rustls** (0.23, already linked via
`rumqttc`), not `native-tls`: the cached native-tls 0.2.18 acceptor cannot request
or validate client certificates (no `request_client_auth`; the OpenSSL backend
never sets `VerifyMode::PEER`), which the serving side requires. rustls provides
`with_client_cert_verifier` (server side), `peer_certificates()` (UID extraction),
and a custom server-cert verifier (client side). Because peers are addressed by IP
and client certificates carry no IP SAN, both sides replace hostname verification
with chain-to-root + validity + **cert UID == the grant's expected UID** — the
identity binding §4.2 requires. Existing native-tls usage (bootstrap channel,
MQTT) is unchanged. CSR generation: the `openssl` crate on Linux; on
macOS/Windows the P-256 keypair, SPKI encoding, and CSR signature come from
`aws-lc-rs` (already in the dependency graph via rustls) and the CSR's DER is
assembled by hand (RFC 2986).

---

## 5. The transfer grant

The grant is the server's directive: *requester R may fetch file set F from source
S, once, within 5 minutes.* It is a **signed envelope** (protocol §5), so it is
self-authenticating — the serving peer verifies it with the server signing key the
client already holds (the §7.1 trust anchor). No out-of-band channel is needed to
validate a grant.

### 5.1 Format

```json
{
  "v": "1.0",
  "id": "9b2f...-grant-uuid",
  "ts": 1735689600,
  "src": "server",
  "uid": "451",
  "lumy": "core",
  "action": "p2pgrant",
  "status": "OK",
  "data": {
    "token": "c1a0...-uuid",
    "pkgid": 17,
    "os": "Linux",
    "aid": "cmd-...-uuid",
    "files": [
      { "fileid": 311, "path": "scripts/apply.sh", "size": 48213, "sha256": "ab12..." },
      { "fileid": 312, "path": "content/policy.xml", "size": 90211, "sha256": "cd34..." }
    ],
    "sources": [
      { "uid": 208, "ip": "172.16.0.44", "port": 10464 },
      { "uid": 114, "ip": "172.16.0.51", "port": 10464 },
      { "uid": 0,   "ip": "luminum.example.net", "port": 10704 }
    ],
    "exp": 1735689900,
    "pkgcmd": "/bin/sh ./apply.sh",
    "pkgcmd_secs": 300
  },
  "sig": "base64..."
}
```

- `uid` is the **requester** UID. `data.sources` is an **ordered list of
  pre-authorized sources**: up to two peer entries (`uid` = peer's numeric UID,
  `ip` from `CLIENTS.STATUS.IPV4`, `port` = 10464), always terminated by the server
  entry (`uid` = 0, `ip` = server address, `port` = 10704). The requester walks the
  list in-session (§6.1): the first source that completes the session wins; a
  source that is down, busy, or fails mid-transfer is skipped to the next. The
  server signature authorizes the whole list, so fallback needs no server
  round-trip.
- The grant covers **one package revision for one OS** — the full per-file list, so
  a multi-file package is one grant and one connection per source attempt, not N
  connections per file.
- `exp` = `ts` + max(300 s, the package's Download Timeout) — the 300 s floor
  (same 5-minute lifetime as §8.3 data tokens) is raised for large packages;
  see §13.
- `token` is single-use per grant (one completed transfer session; the requester
  may walk the source list with it, §6.1) and tracked server-side (§7.3).
- `aid` is the deploy command's action id, carried in the grant so the
  requester's `p2p_progress` reports can name the action without a second
  channel (the grant is the only thing the requester is handed).
- `pkgcmd` is the package's per-OS package command line
  (`PACKAGES.LSCRIPT`/`MSCRIPT`/`WSCRIPT`), and `pkgcmd_secs` is the package's
  completion timeout in seconds (`COMPLETIONTIMEOUT`). Both are present only
  when the package carries a package command for the grant's OS (a NULL
  column omits both). After the files are installed the requester runs the
  command line through the platform shell (`sh -c` on Linux/macOS, `cmd.exe /c`
  on Windows) with the package's install directory (`Packages/{pkgid}/`) as the
  working directory, bounded by `pkgcmd_secs`, and writes the command, its
  output, and any errors to `Actions/{aid}.log` (the per-action log, §8.2).
  The serving peer ignores both fields (it only serves the files).
- **Piece-ready:** each `files[]` entry carries `size` + whole-file `sha256` in
  v1. The structure reserves a `pieces` member (piece size + per-piece SHA-256
  array) for a later minor version; per protocol §10 a v1 client ignores the
  unknown field and does whole-file transfer, and the broker only mints piece
  grants to clients that advertise piece capability in the check-in.

The grant travels to the requester inside the `deploy` command:

```json
{ "aid": "...", "pkgid": 17, "ref": { "channel": "p2p", "grant": "<grant envelope>" } }
```

(`ref.channel: "data"` with a plain token remains the §8.3 form for the
client→server direction and oversized sensor output; the deploy flow always uses
the grant form, including the server-seeded case, so there is one token mechanism.)

### 5.2 Lifecycle

1. Console queues a `deploy` for target set T (existing outbox flow).
2. For each target, the broker resolves a source (§7.1) and mints a grant
   (new token, `exp` = now + max(300 s, the package's Download Timeout)),
   recording it in `CLIENTS.P2PTOKENS`.
3. The grant is embedded in that target's `deploy` command data.
4. The requester presents it to the first source in the list (§6). The source
   verifies it (§5.3) and serves the session.
5. On completion the requester reports `p2p_fetch_ok`; the server marks the token
   `USED` and records the requester as a holder. A token is consumed **on
   completion, not on start**, so the requester may walk the source list (§6.1)
   with the same token. If every source in the grant fails, the server mints a
   replacement grant (§7.2).
6. Unconsumed tokens expire after 5 minutes (broker sweep).

### 5.3 Source-side verification checklist

The serving peer accepts a transfer only if **all** hold:

1. mTLS succeeded and the peer certificate validated against the trusted root.
2. Peer certificate UID == grant `uid` (channel identity bound to the grant).
3. Grant signature verifies under the server signing key (the §7.1 anchor).
4. `exp` is in the future.
5. `token` has not been used on this endpoint (local used-token ring, same
   pattern as the 1,000-entry message-ID dedup ring, protocol §9.2). The ring is
   local: a token completed at a *different* source is not visible here — §11
   bounds the exposure.
6. Every `fileid` in the grant is present in the local file manifest (§8.2) with
   matching `size` and `sha256` (a holder whose copy was modified locally cannot
   serve it; the mismatch is reported to the server).

Any failure ⇒ `ERR` response with a machine-readable code (`BAD_GRANT`,
`GRANT_EXPIRED`, `GRANT_USED`, `UID_MISMATCH`, `FILE_MISSING`, `FILE_MISMATCH`)
and the connection closes. The requester reports the failure to the server.

---

## 6. Peer channel wire protocol

Port 10464, TLS 1.2+, then the existing length-prefixed framing (protocol §8.2:
4-byte big-endian length + payload). One connection per (requester, source) grant.

```
Requester (R)                          Source (S)
  |=== mTLS (both present client certs) =>|
  |-- frame: p2pgrant envelope (the grant) ->|
  |                                       | verify §5.3
  |<-- frame: core/p2pfetch resp ----------|  {token, status: OK, files: [sizes]}
  |                                       |
  |  for each file in grant order:        |
  |  |-- frame: core/p2pfetch req -------->|  {token, fileid}
  |  |<-- frame: core/p2pfetch resp -------|  {token, fileid, status: OK, size}
  |  |<-- raw chunks (4B len + bytes) ---->|  up to 1 MiB per chunk
  |  |<-- frame: zero-length (EOF) --------|
  |                                       |
  |-- TLS close -------------------------->|
```

- Handshake envelopes are signed by the **requester** (the grant envelope is
  server-signed and forwarded verbatim; the per-file `p2pfetch` req/resp envelopes
  are signed by their sender).
- Raw chunks are plain file bytes in the same framing — not JSON. A zero-length
  frame terminates a file's stream.
- The requester writes each file to `Downloads/` (staging), verifies total size and
  SHA-256, then moves it to its final path under `Packages/` and records it in the
  local manifest. A hash mismatch aborts the whole session: staged files are
  deleted, `p2p_fetch_fail` is reported, nothing is installed.
- The requester's package **Download Timeout** (the field already on the package
  form, default 2 min) bounds the whole session; the per-file stream has no
  independent timeout in v1.

### 6.1 Source fallback (in-session)

If a session fails before completion (connect refused, `ERR` handshake, TLS
failure, chunk error, source disconnect, or the requester's per-source read
timeout), the requester discards staged data for that source and opens a new
session with the **same grant** against the next `sources[]` entry. The grant's
`exp` bounds the whole walk; if the list is exhausted or `exp` passes, the
requester reports `p2p_fetch_fail` and the server re-mints (§7.2).

### 6.2 Progress reporting

Progress does not travel over the peer channel. The requester publishes throttled
`p2p_progress` reports to the server over MQTT (resp topic, QoS 0 — loss is
harmless, the next report is ≤ 5 s away): one per in-flight file when ≥ 5 s or
≥ 10 % of that file has passed since the previous report, plus a final report at
100 %. Payload: `aid`, `fileid`, `state` (`FETCHING` / `VERIFYING`), `received`,
`total`, `srcuid`. The server folds each into `CLIENTS.P2PTRANSFERS` (§7.5); the
terminal `p2p_fetch_ok` / `p2p_fetch_fail` reports close the row. The terminal
reports are published on the resp topic; when the client is not connected at
that moment they queue locally and are flushed on the events topic, and the
server folds both topics, so a report cannot be lost to a transient
disconnection.

---

## 7. Server-side behavior

### 7.1 Source selection (broker, at deploy-queue time)

For each target endpoint and each file set in the deploy:

1. **Candidates** = rows in `CONTENT.PKGHOLDERS` for the package's files where
   holder UID ≠ target, the holder is online (`CSTATE` live, not `MISSING`, not
   `DEACT`), reports the P2P capability (§7.4), and `P2PENABLED` is `Enabled`.
   A candidate must hold **every** file in the grant's list.
2. If candidates exist: rank them (v1: least recently selected, tracked by
   `P2PTOKENS` history; same-/24 preference per `CLIENTS.STATUS.IPV4` is a v2
   nicety) and mint a grant whose `sources` list is the top two candidates
   followed by the server entry.
3. Otherwise: mint a grant whose `sources` list is the server entry alone — the
   seed path over the existing server→client data channel.

The server therefore de-loads itself automatically: the first endpoints to finish
a deploy become sources for the rest of the target set, which the broker processes
row by row as reports arrive.

### 7.2 Failure re-routing

Two tiers. **In-session:** the requester walks the grant's `sources` list itself
(§6.1) — no server involvement. **Cross-session:** on `p2p_fetch_fail` from
target T (every source in the grant exhausted):

1. Mark the grant's token used (a failed walk consumes the grant).
2. Re-run source selection for T, excluding every source that appeared in the
   failed grant (they are excluded for the remainder of this deploy; repeated
   failures across deploys demote a source — v1 simply excludes per-deploy).
3. Mint a fresh grant (new token, new source list) and enqueue a new `deploy`
   command for T.
4. If no peer remains, the fresh grant's list is the server entry alone.

A target that fails against every source (and the server) is reported to the
console as a failed deploy, same as any command timeout.

### 7.3 Token and holder bookkeeping

- `CLIENTS.P2PTOKENS` rows are swept by the broker's existing periodic sweep
  (the one that already handles `MISSINGAFTER`): `EXPIRES` passed and unused ⇒
  delete; `USED` rows are retained briefly for audit then pruned.
- `p2p_fetch_ok` ⇒ upsert `CONTENT.PKGHOLDERS (fileid, requester, source)` for
  every file in the grant, mark token `USED`.
- Deregistration (console or client-initiated) and the missing sweep delete the
  endpoint's `PKGHOLDERS` rows.
- A new package **revision** mints new file rows (new SHA-256) ⇒ old holders do
  not qualify as sources for the revision, by construction.

### 7.4 Capability advertisement

The check-in payload (protocol §6.1 `core/checkin`) gains one optional field:
`p2p` (boolean). The broker stores it (new `CLIENTS.STATUS.P2P` column) and uses
it in candidate selection, so pre-P2P clients are never selected as sources nor
sent peer grants. The server itself is always a valid source regardless.

### 7.5 Progress tracking

`p2p_progress` reports are folded into `CLIENTS.P2PTRANSFERS` (one row per
deploy, endpoint, and file — upserted on each report): `STATE`, `RECEIVED`,
`TOTAL`, `SRCUID`, `TS`. Terminal reports set `STATE` = `DONE` / `FAILED` (with
`ERR` on failure) and carry total bytes + duration for the action history. The
console's action info view (the Action History "Get Info" details page,
`api/actionhistory.php?qid=`) polls this table live (the query-results polling
pattern) and renders, per action: endpoints done, in flight (with per-endpoint
progress and current source), waiting, and failed. Stale rows (in flight but no
report for 3× the report interval, or past the command deadline) are marked
`FAILED` / `TIMEDOUT` by the broker sweep.

---

## 8. Client-side behavior

### 8.1 New components (shared crate; all three platforms)

The P2P client logic lives in a shared Rust crate (`client/shared/luminum-p2p`),
alongside the protocol core (`client/shared/luminum-core`); all three clients
(Linux, macOS, Windows) depend on it, so the P2P code is written once. The
crate is cross-platform: TLS via rustls (aws-lc-rs), the manifest via rusqlite,
and the peer-certificate CN is read with a hand-rolled DER walker (no OpenSSL
dependency). Each client supplies the shared `P2P` context (base path, osplat,
UID, signing seed, the server signing key, the MQTT client + connected flag,
the used-token ring, and a log hook) and calls the crate's session handlers
(`handle_data_session` on 10704, `handle_peer_session` on 10464) and
`spawn_fetch` on a deploy command.

| Component | Responsibility |
|---|---|
| P2P listener | Bind `PPORT` 10464 at startup (like `IPORT`); accept loop, one thread per connection; enforce a max of **1 concurrent serving session** (v1) — excess connections are refused with `ERR BUSY` |
| Fetcher | On a `deploy` command with `ref.channel = "p2p"`: walk the grant's `sources` list (§6.1) — mTLS to each, verify peer cert UID == the entry's `uid` — run the §6 session, stage in `Downloads/`, verify, install under `Packages/`, update manifest, emit `p2p_progress` (§6.2), report |
| Grant/token state | Local used-token ring (in-memory, §5.3 item 5); in-flight session state |
| File manifest | SQLite table (new `config/p2p.db`, mode 0600): `FILEID, PKGID, OS, PATH, SIZE, SHA256, TS` — the endpoint's record of what it holds |
| Startup sync | After MQTT connect, publish a one-shot `p2p/have` event (events topic) listing manifest `FILEID`s, so the server can rebuild `PKGHOLDERS` after client or server restarts |

### 8.2 Storage layout

- Staging: `Downloads/{token}/…` (deleted on success or failure).
- Final: `Packages/{pkgid}/{path}` where `{path}` is the grant's relative path
  (server-assigned, sanitized — no `..`, no absolute paths; the client rejects
  anything else before writing).
- Actions: `Actions/{aid}.log` — one log per deploy action, written after the
  files are installed. It records the package command line, its stdout and
  stderr, and the exit code (or a timeout / spawn error). The directory is
  created by the installer alongside `Packages/` and `Downloads/` and on demand
  by the client (a package with no package command still gets a log noting that
  nothing was executed). The log is the endpoint's record for the operator; the
  console does not read it.
- The manifest is the single source of truth for "what can I serve"; a file on
  disk without a manifest row is not served.

### 8.3 Registration extension

Generate the TLS keypair + CSR at first run (§4.1), send `tls_csr` in the
`register` request, store `clientcert` from the response. A client that
registered before this feature exists re-registers on upgrade (new keypair/UUID
flow already handles this) — or, to avoid churning endpoint records, the broker
supports a `core/certrenew` bootstrap request (existing fingerprint, same UID)
that mints and returns a client certificate without re-registering. **[DECISION:
recommend `certrenew`; avoids endpoint-record churn on fleet upgrade.]**

---

## 9. Database schema additions

```sql
-- CONTENT: the file repository catalog (Phase 0, docs/p2p.md "Repository
-- model"). One row per content-addressed blob under content/files/.
CREATE TABLE IF NOT EXISTS `FILES` (
  `ID` int(20) NOT NULL AUTO_INCREMENT,
  `SHA256` char(64) NOT NULL,
  `SIZE` bigint(20) NOT NULL,
  `NAME` tinytext NOT NULL,          -- original file name (not the on-disk name)
  `VIA` tinytext NOT NULL,           -- 'http' | 'nfs' | 'smb' (VIA, not VECTOR: MariaDB 11.7+ reserves that word)
  `STAGED` datetime NOT NULL,
  PRIMARY KEY (`ID`),
  UNIQUE KEY `UQ_FILES_SHA` (`SHA256`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- CONTENT: in-flight chunked HTTP uploads (Phase 0). The console API
-- appends raw chunks to content/staging/http/.up-{ID}.part; on finish the
-- temp file is renamed into the staging directory and the discovery scan
-- registers it like any other drop.
CREATE TABLE IF NOT EXISTS `UPLOADS` (
  `ID` char(36) NOT NULL,            -- UUIDv4, returned by the init action
  `NAME` tinytext NOT NULL,
  `SIZE` bigint(20) NOT NULL,
  `RECEIVED` bigint(20) NOT NULL DEFAULT 0,
  `VIA` tinytext NOT NULL DEFAULT 'http',
  `CREATED` datetime NOT NULL,
  `DONE` datetime DEFAULT NULL,
  PRIMARY KEY (`ID`),
  KEY `IDX_UPLOADS_CREATED` (`CREATED`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- CONTENT: package attachment (Phase 0). Links a repository file into a
-- package for one OS, with the file's install path inside the package.
-- Size and hash come from FILES.
CREATE TABLE IF NOT EXISTS `PKGFILES` (
  `ID` int(20) NOT NULL AUTO_INCREMENT,
  `PKGID` int(20) NOT NULL,
  `OS` tinytext NOT NULL,            -- 'Linux' | 'Mac' | 'Windows'
  `FILEID` int(20) NOT NULL,         -- FILES.ID
  `PATH` tinytext NOT NULL,          -- relative install path inside the package
  PRIMARY KEY (`ID`),
  KEY `IDX_PKGFILES_PKG` (`PKGID`),
  KEY `IDX_PKGFILES_FILE` (`FILEID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- CONTENT: which endpoints currently hold which files
CREATE TABLE IF NOT EXISTS `PKGHOLDERS` (
  `ID` int(20) NOT NULL AUTO_INCREMENT,
  `FILEID` int(20) NOT NULL,
  `UID` int(20) NOT NULL,
  `SOURCE` tinytext NOT NULL,        -- 'server', 'local', or the serving peer's UID
  `TS` datetime NOT NULL,
  PRIMARY KEY (`ID`),
  UNIQUE KEY `UQ_PKGHOLDERS` (`FILEID`,`UID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- CLIENTS: single-use P2P transfer grants (protocol p2p.md 5)
CREATE TABLE IF NOT EXISTS `P2PTOKENS` (
  `TOKEN` char(36) NOT NULL,
  `PKGID` int(20) NOT NULL,
  `REQUID` int(20) NOT NULL,
  `SOURCES` tinytext NOT NULL,       -- JSON: ordered [{uid,ip,port}], server entry last
  `EXPIRES` datetime NOT NULL,
  `USED` datetime DEFAULT NULL,
  PRIMARY KEY (`TOKEN`),
  KEY `IDX_P2PTOKENS_EXPIRES` (`EXPIRES`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

-- CLIENTS: live transfer progress per (deploy, endpoint, file)
CREATE TABLE IF NOT EXISTS `P2PTRANSFERS` (
  `ID` int(20) NOT NULL AUTO_INCREMENT,
  `AID` char(36) NOT NULL,           -- the deploy command's QID
  `UID` int(20) NOT NULL,
  `FILEID` int(20) NOT NULL,
  `STATE` tinytext NOT NULL,         -- FETCHING | VERIFYING | DONE | FAILED | TIMEDOUT
  `RECEIVED` bigint(20) NOT NULL DEFAULT 0,
  `TOTAL` bigint(20) NOT NULL DEFAULT 0,
  `SRCUID` int(20) DEFAULT NULL,     -- current source (0 = server)
  `ERR` tinytext DEFAULT NULL,
  `TS` datetime NOT NULL,
  PRIMARY KEY (`ID`),
  UNIQUE KEY `UQ_P2PTRANSFERS` (`AID`,`UID`,`FILEID`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;
```

Plus one column: `CLIENTS.STATUS.P2P` tinyint(1) default 0 (capability, §7.4).

Server-side file storage: `SVRPATH/content/packages/{pkgid}/{os}/{path}` (new
`content/` subtree under the server install root, mode 0750, owned by the broker
service account).

---

## 10. Protocol catalog additions (for protocol.md v1.1)

| Direction | lumy | action | `data` | Description |
|---|---|---|---|---|
| c→s (bootstrap) | core | `register` | + `tls_csr` (base64 PEM) | Existing, extended (§4.1) |
| s→c (bootstrap) | core | `register` | + `clientcert` (base64 PEM) | Existing, extended (§4.1) |
| c→s (bootstrap) | core | `certrenew` | `fingerprint`, `tls_csr` (base64 PEM) | Re-issue client certificate for an existing fingerprint (UID unchanged); the server signs the presented CSR |
| s→c | core | `p2pgrant` | `token`, `pkgid`, `os`, `aid`, `files[]`, `sources[]`, `exp`, `pkgcmd?`, `pkgcmd_secs?` | The transfer grant (§5.1); server-signed, forwarded to the source verbatim. `pkgcmd`/`pkgcmd_secs` are present only when the package carries a package command for the OS |
| c→s | core | `deploy` (resp) | — | Unchanged; the command's `ref` carries the grant |
| c→s | core | `report` | `event: "p2p_fetch_ok"` / `"p2p_fetch_fail"`, `token`, `pkgid`, `srcuid`, `files[]` (ok) or `err` (fail) | Terminal transfer outcome; drives holder bookkeeping and re-routing. Published on the resp topic; when the client is not connected it queues and is flushed on the events topic, and the server folds both (§6.2) |
| c→s | core | `report` | `event: "p2p_progress"`, `aid`, `fileid`, `state`, `received`, `total`, `srcuid` | Throttled in-transfer progress (QoS 0, §6.2); drives `P2PTRANSFERS` |
| c→s (events) | core | `p2p/have` | `files` (array of fileids) | One-shot startup sync of the local manifest |
| peer | core | `p2pfetch` | req: `token`, `fileid`; resp: `token`, `fileid`, `status`, `size`/`err` | Per-file handshake inside a grant session (§6) |
| c→s | core | `checkin` | + `p2p` (boolean) | Capability advertisement (§7.4) |

New server config key: `P2PENABLED` (`Enabled`/`Disabled`, default `Enabled`) —
master switch; when `Disabled` the broker mints only server grants.

New client config DB values: none (certificates are files: `config/client.crt`,
`config/client.key`; the manifest is `config/p2p.db`).

---

## 11. Security analysis

| Threat | Mitigation |
|---|---|
| Client receives a file it was not directed to fetch | Impossible without a valid grant; grants are server-signed, single-use, 5-min expiry, name the exact file set (SHA-256 each) and the exact requester |
| Malicious peer serves tampered content | Receiver verifies size + SHA-256; the hashes are inside the server-signed grant, so substitution fails verification. Source-side manifest check (§5.3 item 6) stops a *corrupted holder* from poisoning others |
| Grant replay / forwarding to a third party | Single-use token (server table + local ring); channel identity binding — peer cert UID must equal grant `uid` (§4.2) |
| Grant replay across sources after completion | Token consumed on completion (§5.2); a source's used-ring is local, so a token completed at peer A is not visible to peer B. Bounded: the requester is a managed endpoint (a compromised one already holds the file and its keys), serving is capped at 1 concurrent session, grants expire in 5 minutes, and the file set is named in the grant |
| Impersonation of a peer | mTLS with CA-issued client certificates; both ends verify the full chain and the UID |
| Eavesdropping on transfers | TLS 1.2+ on 10464; no plaintext fallback (protocol §2 rule extended to P2P) |
| Deactivated client keeps serving | No CRL in v1 (documented limitation, §4.3); exposure bounded by grant lifetime, and the server stops minting grants for deactivated UIDs |
| Bandwidth abuse (one client DDoS'd by serving) | v1: 1 concurrent serving session per client; grants bound the total bytes to the named file set; `P2PENABLED` kills the feature fleet-wide |
| Path traversal via grant `path` | Server sanitizes at package upload; client re-validates (relative, no `..`) before writing (§8.2) |

---

## 12. Build phases

| Phase | Scope | Depends on |
|---|---|---|
| **0. File repository** | Content-addressed store + `FILES`/`UPLOADS`/`PKGFILES` schema; per-vector staging dirs; broker discovery scan (60 s, mtime-stability rule, streaming SHA-256, dedupe) for NFS/SMB drops plus an http safety net; chunked HTTP upload API with the console's create-package JS driving it (4 MiB raw chunk POSTs; finish registers the file immediately and returns the catalog id the form attaches per OS); `REPOHTTP`/`REPONFS`/`REPOSMB` config keys; nginx `client_max_body_size` + php-fpm `post_max_size` raised for chunk bodies. NFS/SMB *export* config generation is deferred until the distro packages (`nfs-kernel-server`, `samba`) can be verified per target distro (unverified in the dev container) | — |
| **1. Schema + config** | `PKGHOLDERS`, `P2PTOKENS`, `P2PTRANSFERS`, `STATUS.P2P`, `P2PENABLED`; protocol.md v1.1 section | 0 |
| **2. Client certificates** | Broker: CSR signing at registration + `certrenew`; client: keypair/CSR generation, `clientcert` storage, `certrenew` on upgrade | 1 |
| **3. Seed path (10704)** | Implement the existing TODO: client inbound data handler + broker push, using the grant form with a server-only `sources` list (`uid = 0`). This makes `deploy` work end-to-end before any peer is involved | 1 |
| **4. Client P2P (Linux)** | `PPORT` listener, fetcher, manifest, staging/install, `p2p/have` sync, `p2p` check-in flag | 2, 3 |
| **5. Broker P2P** | Source selection, grant minting (source lists), `p2p_fetch_ok/fail` + `p2p_progress` handling, re-routing, token/holder/progress sweeps | 4 |
| **6. Console deploy wiring** | Deploy action against selected clients (outbox already exists); live deploy progress view (polling `P2PTRANSFERS`); per-endpoint transfer status in the action history | 5 |
| **7. macOS + Windows parity** | Same client components on the other two platforms | 6 |
| **8. Tests** | Extend `tests/deploy_test.sh`: two-client P2P transfer, tampered-hash rejection, grant replay rejection, seed fallback when peer offline | 7 (Linux-only variant after 5) |

Each phase is independently verifiable; Phases 3–5 give a working (server-seeded)
deploy before any peer-to-peer traffic exists.

**Status (2026-11-29): Phases 0–8 are complete.** Phase 7 (macOS + Windows
parity) and Phase 8 (tests) landed as the shared P2P crate: the client P2P
logic that lived only in the Linux client (Phase 4) was extracted into
`client/shared/luminum-p2p` (alongside the protocol core,
`client/shared/luminum-core`, extracted in the same effort), and all three
clients now depend on it, so the P2P code is written once and the three
platforms are at parity. The crate is cross-platform: TLS via rustls
(aws-lc-rs), the manifest via rusqlite, and the peer-certificate CN read with
a hand-rolled DER walker (no OpenSSL dependency, which the Linux client used).
The `client/` directory is now a Cargo workspace (the three clients plus the
two shared crates; a single `Cargo.lock` and shared `target/`). Each client
supplies the shared `P2P` context (base path, osplat, UID, signing seed, the
server signing key, the MQTT client + connected flag, the used-token ring, and
a log hook) and calls the crate's session handlers (`handle_data_session` on
10704, `handle_peer_session` on 10464) and `spawn_fetch` on a deploy command;
the Linux client's ~1250 lines of P2P code were deleted in favor of the crate
calls. The macOS and Windows clients gained the 10704 seed acceptor, the 10464
peer listener, the fetcher, the manifest, the `p2p/have` startup sync, and the
`p2p` check-in flag (previously Linux-only); the Windows client's `deploy`
command branch (previously `NOT_IMPLEMENTED`) now ACKs the grant form. The
crate carries the P2P unit tests (grant validation, framing, the token ring,
the manifest), and the existing end-to-end tests (`tests/p2p_seed_test.sh`,
`tests/p2p_peer_test.sh`) now exercise the shared path through the Linux
client. Verified: the crate's unit tests pass, the Linux client builds and its
tests pass, `tests/p2p_seed_test.sh` and `tests/p2p_peer_test.sh` pass, the
Windows client cross-compiles clean, the macOS client is verified by review
(its dependencies do not resolve in the dev container's offline cargo cache),
and the regression suite passes. Phase 6 (console deploy
wiring) landed as: the console's deploy producer (`api/commands.php` deploy
branch — validates the target exists and is not deactivated, the package exists
and carries files for the target's OS, then enqueues one PENDING outbox row per
selected UID with `DATA = {"pkgid": N}` and a fresh QID; the grant's aid
defaults to the QID, so the progress rows and the token are keyed by the
command's QID), the packages listing API (`api/packages.php` — the catalog with
each package's deployable OSes from the distinct `PKGFILES.OS` values), the
deploy dialog in the Client Status page (the "Deploy Action" button opens the
console's forced-focus overlay with a package select, then queues one deploy
command per selected UID — the fan-out the single-endpoint grant requires), and
the action history wiring (`admin/actionhistory.php` + `api/actionhistory.php`
— one row per root deploy, with a re-route chain grouped under the original via
the `DATA.parent` the broker's `reroute` now records, the overall transfer
status derived from the per-endpoint `P2PTRANSFERS` rows (the most recent
attempt per file wins, closed to DONE/FAILED/TIMEDOUT), the re-route count, the
serving source, the start/end/last-modification dates, and the per-endpoint,
per-file transfer status (STATE, RECEIVED/TOTAL, the current source SRCUID — 0
is the server — and ERR) joined to the file name and endpoint). The live
progress view originally landed as a standalone Deploy Status page
(`admin/deployprogress.php` + `api/deployprogress.php` — one row per (deploy,
file) from `P2PTRANSFERS`, polled every second while a deploy is in flight); it
was later folded into the action history: the page and its API were removed and
the per-file progress moved to the action info details page
(`admin/actioninfo.php`, served by `api/actionhistory.php?qid=` — the action's
per-endpoint, per-file progress with a RECEIVED/TOTAL progress bar per file,
polled every second while the action is in flight and every five seconds once
it is done, reached from the Action History "Get Info" button enabled for
exactly one selected action). The broker's `reroute` gained the `parent`
field (the root deploy's QID, propagated through the chain) so the action
history groups the chain under the original. Verified by
`tests/console_deploy_test.sh` (the deploy gates, the packages API, and the
action history API including the per-file progress, the `?qid=` narrowing, and
the re-route grouping) and the regression suite. Phase 5 (broker P2P)
landed as: source selection (`Luminum::P2P::select_sources` — a candidate is an
endpoint holding every file in the package's list for the OS (`PKGHOLDERS`),
live (`CSTATE` OK, not `MISSING`), P2P-capable (`STATUS.P2P`), and not the
target; ranked least-recently-selected, the top two peers plus the server entry,
and server-only when `P2PENABLED` is Disabled or no candidate qualifies), grant
minting with the real peer source list (the outbox pump's deploy branch selects
sources and passes them to `mint_grant`, which falls back to the seed form),
the `P2PTOKENS.AID` column (the deploy action id, so the terminal report —
which names only the token — resolves the aid to close the matching
`P2PTRANSFERS` rows; migrated on pre-Phase-5 installs), `p2p_fetch_ok/fail`
folding (`on_report` closes the in-flight progress rows to DONE/FAILED),
`p2p_progress` upserts, re-routing (`Luminum::P2P::reroute` — on a peer grant's
`p2p_fetch_fail`, enqueue a replacement deploy under a fresh QID with an
accumulated `exclude_sources` set so the failed peers are skipped; a server-only
grant is not re-routed), the token/holder/progress sweeps (expired unused
tokens deleted, used tokens pruned after 1 h, stale in-flight rows timed out,
every 60 s), and holder cleanup on deregistration and the missing sweep.
Verified by `tests/p2p_grant_test.pl` (source selection, minting with peer
lists, report folding, re-routing with accumulated exclusion, progress upsert,
and the sweeps) and the regression suite. Phase 4 (client P2P, Linux)
landed as: the client's 10464 (`PPORT`) serving side (mutual-TLS acceptor,
chain-to-root peer verification, cert-UID == grant-UID check, the source-side
checklist of §5.3, serve-from-local-`Packages/`, 1-concurrent-session gate),
the fetcher (dial-out over the grant's `sources[]`, present the grant, receive
and verify each file, discard staging and walk to the next source on failure
per §6.1), the one-shot `p2p/have` startup manifest publish, and the `p2p`
check-in flag (advertised on the status check-in so the worker sets
`STATUS.P2P`). Verified end-to-end by `tests/p2p_peer_test.sh` (two-client P2P
transfer, tampered-hash rejection, grant-replay rejection, `p2p/have` and the
`p2p` check-in flag; one real client plus a Perl stand-in peer, since two real
clients cannot share one host's fixed 10464/10704 ports), with
`tests/p2p_peer_helper.pl` as the stand-in peer. Phase 3 (the seed path) landed
as: the client's inbound data handler on 10704 (rustls acceptor, chain-to-root
peer verification per §4.4, staging/verify/install/manifest, terminal reports),
the broker's grant minting and the push session (`Luminum::P2P::mint_grant` /
`push_grant`, run in a forked child), and the terminal-report folding
(`Luminum::P2P::on_report`, on both the resp and the events topic). Verified
end-to-end by `tests/p2p_seed_test.sh` (deploy command → grant mint → push over
10704 → install → `p2p_fetch_ok` → token consumed, holders recorded) and
`tests/p2p_grant_test.pl` (minting and report folding in isolation).

---

## 13. Open items (resolved)

1. **`certrenew` vs. forced re-registration on upgrade** — resolved:
   `certrenew` (§8.3). The broker's `certrenew` branch and the client's
   startup re-issue path landed in Phase 2, so an endpoint registered before
   P2P obtains its client certificate without a full re-registration.
2. **Piece-level trigger** — resolved for v1: transfer depth is file-level,
   piece-ready (§1). If ~1 GB packages show single-source strain (slow uplinks,
   mid-transfer source death), v2 adds per-piece SHA-256 in the grant,
   have-bitfield exchange, and parallel multi-source piece fetch as a minor
   protocol version; the grant/manifest structure is already reserved for it.
3. **Source selection policy** — resolved for v1: least-recently-selected, top
   two candidates + server entry in the grant. Same-subnet preference and
   per-client serving rate caps are v2.
4. **Serving concurrency** — resolved for v1: 1 concurrent session per client;
   a config key (`P2PSEEDMAX`?) only if operators ask for more.
5. **Non-package files** — resolved for v1: the grant mechanism is
   file-set-generic, but v1 mints grants only for package deploys. Ad-hoc "send
   this file to that client" would be a thin console feature on the same
   machinery, deferred.
6. **Grant lifetime vs. the source walk** — resolved: the grant `exp` is the
   larger of 300 s and the package's Download Timeout. `CONTENT.PACKAGES`
   carries a `DOWNLOADTIMEOUT` column (the same `"NNN"+"S"/"M"` form the sensor
   timeout uses, e.g. `"2M"` = 120 s, default `"2M"`); the worker reads it for
   the deploy target's package, parses it to seconds, and `mint_grant` sets
   `exp = now + max(GRANT_SECS, download_timeout)`. A large package on a slow
   link therefore does not outlive the grant and re-mint until deadline. (The
   package form's Download Timeout field is now persisted to this column.)

---

*End of design.*
