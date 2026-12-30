# Ferry v0.2 Protocol & Architecture Specification

Ferry v0.2 is a cross-platform local-network and Tailscale file/folder/text transfer protocol designed to be implemented identically in Rust (macOS/Linux daemon + CLI) and pure Swift (iOS using `Network.framework`, `URLSession`, and `CryptoKit`).

## 1. Design Goals

- **Zero SSH dependency**: Direct HTTPS/TLS 1.3 over a fixed default TCP port (`7337`, configurable).
- **Effortless own-device fleet**: A single 32-byte **Fleet Key** gives automatic mutual authentication and zero-dialog auto-accept across all of a user's devices (no N×N pairing).
- **Seamless LAN & Tailscale discovery**: mDNS/Bonjour (`_ferry._tcp.local.`) on LAN, automatic Tailscale peer probing (`tailscale status --json`), and cached last-seen endpoints.
- **Payloads**: Single/multiple regular files, directory trees, and UTF-8 text/URLs.
- **Safety & Atomicity**: 1-pass streaming SHA-256 verification, hidden `.ferry-*` staging, atomic non-overwriting commit with auto-suffix deduplication (`photo (2).jpg`), owner-only (`0600`) file permissions, and inode-verified temporary file expiry.
- **Future non-fleet receive policies**: Wire protocol models `offer -> accept/pending/reject -> upload -> commit` so interactive `ask` approval prompts can be added in v0.3/iOS without breaking the protocol.

---

## 2. Cryptographic Primitives (Rust & Apple CryptoKit Native)

Every primitive is standard in both Rust and Apple `CryptoKit` / `Network.framework`:

| Purpose | Primitive |
| --- | --- |
| Transport security | TLS 1.3 with persistent self-signed **ECDSA P-256** X.509 server certificate |
| Certificate fingerprint | `cert_fp = hex(SHA-256(DER(server_cert)))` (64 lowercase hex chars) |
| Device identity | Ed25519 keypair; `device_id = hex(SHA-256(ed25519_pub)[0..16])` (32 hex chars) |
| Personal Fleet Key | 32 random bytes; `fleet_id = hex(SHA-256("ferry-fleet-id-v2" \|\| fleet_key)[0..16])` |
| Channel-bound auth | `HMAC-SHA256` keyed by `fleet_key` bound to observed `server_cert_fp` |
| 6-digit LAN PIN join | Ephemeral `X25519` ECDH + `HKDF-SHA256` + `HMAC-SHA256` + `AES-256-GCM` |

> **Why ECDSA P-256 for TLS + HMAC channel binding instead of mTLS client certs?**
> Apple `Network.framework` / `URLSession` supports ECDSA P-256 server TLS natively while client mTLS requires complex PKCS#12 Keychain plumbing. Binding every HMAC proof to the leaf certificate DER hash observed on the TLS socket prevents MITM without requiring a CA or client certificates.

### Fleet Token & QR Format

```text
ferry://join?v=2&k=<base64url-nopad(fleet_key)>
```

---

## 3. Discovery

### 3.1 LAN (mDNS / Bonjour)

- **Service type**: `_ferry._tcp.local.`
- **Instance name**: `<sanitized-name>-<device_id[0..6]>`
- **Port**: daemon TCP port (default `7337`)
- **TXT records**:
  - `v=2` — protocol version
  - `id=<device_id>` — 32-char hex device ID
  - `name=<display_name>` — UTF-8 display name (1–32 chars)
  - `fleet=<fleet_id[0..16]>` — 16-char hex prefix of `fleet_id` (omitted/empty if uninitialized)
  - `platform=<macos|linux|ios>`
  - `inv=1` — present only while an invite PIN window is open

### 3.2 Tailscale & Cached Endpoints

When browsing for peers (on desktop):
1. Listen for `_ferry._tcp.local.` mDNS announcements for a short window (~600 ms for interactive commands, continuous in daemon/picker).
2. Query `tailscale status --json` (best-effort, ignored if absent) to enumerate online `100.x.y.z` peers.
3. Combine discovered LAN addresses, Tailscale peer IPs, and cached addresses from `~/.config/ferry/peers.json`, and concurrently probe `GET /v2/info?nonce=<random>`.
4. Deduplicate by `device_id`, preferring **LAN** endpoints over **Tailscale** endpoints when both respond.

---

## 4. Channel-Bound Authentication

Clients connect over HTTPS, accept the peer's self-signed TLS certificate, and compute `server_cert_fp = hex(SHA-256(peer_leaf_cert_der))` directly from the TLS connection before reading/trusting any response.

### 4.1 Server Proof (`GET /v2/info`)

Client sends `GET /v2/info?nonce=<32-hex-random>`. If the server belongs to a fleet, it returns:

```text
server_proof = hex(HMAC-SHA256(
    fleet_key,
    "ferry-v2-server|" || server_cert_fp || "|" || server_device_id || "|" || nonce
))
```

A fleet client verifies `server_proof` in constant time using its own `fleet_key` and the socket's actual `server_cert_fp`.

### 4.2 Client Auth Headers

On mutating endpoints (`POST /v2/offers`, `PUT /v2/transfers/{id}/items/{index}`, `POST /v2/transfers/{id}/commit`, `DELETE /v2/transfers/{id}`), a fleet client attaches:

- `X-Ferry-Device-Id: <client_device_id>`
- `X-Ferry-Timestamp: <unix_seconds>` (must be within ±300 seconds of server time)
- `X-Ferry-Nonce: <32-hex-random>`
- `X-Ferry-Auth: <hex-hmac>`

Where:

```text
X-Ferry-Auth = hex(HMAC-SHA256(
    fleet_key,
    "ferry-v2-client|" || server_cert_fp || "|" || METHOD || "|" || PATH || "|" ||
    client_device_id || "|" || timestamp || "|" || nonce
))
```

- `METHOD` is uppercase HTTP method (`POST`, `PUT`, `DELETE`).
- `PATH` is the URL path without query string (e.g. `/v2/offers`).
- If `client_device_id` is in the receiver's `blocked_devices` list, the server responds `403 Forbidden`.
- If `X-Ferry-Auth` verifies, the request has **Fleet trust** (auto-accepted under `fleet_only`, `ask`, and `open`).
- Otherwise, the request is **Unauthenticated** (rejected with `403` under `fleet_only`, accepted under `open`, or queued for user approval under future `ask`).

---

## 5. HTTP Endpoints

All JSON bodies use UTF-8 (`Content-Type: application/json`), bounded to 1 MiB. Error responses return HTTP 4xx/5xx with `{ "error": "<message>" }`.

### 5.1 `GET /v2/info[?nonce=<hex>]`

```json
{
  "version": 2,
  "device_id": "a1b2c3d4...",
  "name": "home-server",
  "platform": "linux",
  "cert_fp": "e3b0c442...",
  "fleet_id": "9f8e7d6c...",
  "folders": ["Inbox", "Work"],
  "temporary": true,
  "policy": "fleet_only",
  "inviting": false,
  "server_proof": "..."
}
```

### 5.2 `POST /v2/offers`

Propose a transfer of regular files, a folder tree, or UTF-8 text/URL.

**Request (`files`):**
```json
{
  "sender_name": "horvos-mac-mini",
  "destination": { "folder": "Inbox" },
  "kind": "files",
  "items": [
    { "path": "photo.jpg", "size": 1048576 }
  ]
}
```

**Request (`folder`):**
```json
{
  "sender_name": "horvos-mac-mini",
  "destination": { "temporary": "1h" },
  "kind": "folder",
  "root_name": "Trip",
  "empty_dirs": ["empty_sub"],
  "items": [
    { "path": "day1/img.jpg", "size": 204800 }
  ]
}
```

**Request (`text`):**
```json
{
  "sender_name": "horvos-mac-mini",
  "destination": { "folder": "Inbox" },
  "kind": "text",
  "text": "https://example.com",
  "save": false
}
```

**Response (`files` / `folder`, accepted):**
```json
{
  "status": "accepted",
  "transfer_id": "0123456789abcdef...",
  "upload_token": "fedcba9876543210..."
}
```

**Response (`text`, completed immediately):**
```json
{
  "status": "completed",
  "clipboard": true,
  "saved_as": null
}
```

**Response (future `ask` mode):**
```json
{
  "status": "pending",
  "transfer_id": "0123456789abcdef...",
  "poll_after_ms": 500
}
```

### 5.3 `PUT /v2/transfers/{id}/items/{index}`

- Headers: `X-Ferry-Upload-Token: <upload_token>`, `Content-Length: <exact_size>`, plus auth headers.
- Body: exact raw bytes of item `index` (0-based).
- Server streams directly to a hidden staging file on the destination filesystem, computing SHA-256 on the fly, verifies byte length == offered `size`, `fsync`s, and returns:

```json
{
  "index": 0,
  "size": 1048576,
  "sha256": "..."
}
```

### 5.4 `POST /v2/transfers/{id}/commit`

- Headers: `X-Ferry-Upload-Token: <upload_token>`, plus auth headers.
- Request:

```json
{
  "items": [
    { "index": 0, "sha256": "..." }
  ]
}
```

- Server verifies every item is uploaded and matches the sender's SHA-256, registers expiry leases (for `temporary` destinations) *before* exposing files, and atomically commits into the destination with auto-suffix deduplication (`name (2).ext` or `Folder (2)`).
- Response:

```json
{
  "status": "committed",
  "saved": [
    {
      "requested": "photo.jpg",
      "saved_as": "photo (2).jpg",
      "size": 1048576,
      "sha256": "...",
      "expires": null
    }
  ]
}
```

### 5.5 `DELETE /v2/transfers/{id}`

Cancels an in-progress transfer and deletes any staged files.

### 5.6 `GET /v2/transfers/{id}/status` (Reserved for `ask` policy)

Returns `{ "status": "pending" | "accepted" | "rejected", "upload_token": "..." }` when waiting on interactive approval.

---

## 6. 6-Digit LAN PIN Fleet Join

Allows onboarding a new device onto an existing fleet over LAN without typing a 43-character token.

1. Inviting device starts a time-limited invite window (default 5 minutes, max 5 failed attempts) with a random 6-digit decimal PIN (`000000`–`999999`) and advertises `inv=1` over mDNS.
2. Joining device sends `POST /v2/join/start`:
   ```json
   { "device_id": "...", "name": "horvo-asus", "client_ephemeral_pub": "<64-hex>" }
   ```
   Server generates an ephemeral X25519 keypair and 16-byte random `salt`, returning:
   ```json
   { "session_id": "<32-hex>", "server_ephemeral_pub": "<64-hex>", "salt": "<32-hex>" }
   ```
3. Both sides compute:
   ```text
   shared = X25519(local_priv, peer_pub)
   okm    = HKDF-SHA256(
              ikm  = shared || utf8(pin_digits_only),
              salt = salt,
              info = "ferry-v2-join|" || server_cert_fp || "|" || session_id
            )  // 64 bytes
   mac_key  = okm[0..32]
   aead_key = okm[32..64]
   ```
4. Joining device sends `POST /v2/join/finish`:
   ```json
   {
     "session_id": "<32-hex>",
     "client_mac": "<hex(HMAC-SHA256(mac_key, \"client\"))>"
   }
   ```
5. Inviting device verifies `client_mac` in constant time. On mismatch, increments failure counter (revoking invite after 5 failures) and returns `403`. On match, encrypts the 32-byte `fleet_key` using `AES-256-GCM` with random 12-byte `nonce` and AAD `"ferry-v2-fleet|" || server_cert_fp || "|" || session_id`, returning:
   ```json
   {
     "nonce": "<24-hex>",
     "ciphertext": "<hex>",
     "server_mac": "<hex(HMAC-SHA256(mac_key, \"server\"))>",
     "fleet_id": "<32-hex>"
   }
   ```
6. Joining device verifies `server_mac`, decrypts `fleet_key`, confirms its derived `fleet_id` matches, and saves `fleet_key`.

---

## 7. Path Validation, Permissions & Expiry

- **File / Root names**: 1–255 UTF-8 bytes, non-empty, must not start with `.`, must not contain `/` or `\`, and must not contain control characters or Unicode bidi overrides (`U+202A..U+202E`, `U+2066..U+2069`).
- **Folder relative paths**: Split on `/`; every segment must be non-empty, not `.` or `..`, no `\`, no control/bidi characters, depth ≤ 64, total items ≤ 10,000.
- **Permissions**: All received files are `0600` (`rw-------`); directories under `~/Ferry` and `~/.config/ferry` are `0700`.
- **Auto-suffix deduplication**: If `name.ext` exists at commit time, try `name (2).ext`, `name (3).ext`, ... using atomic `hard_link` (for files) or locked non-clobbering directory rename (for folders). Never overwrites existing files.
- **Temporary expiry**: `15m`, `1h`, or `24h` copies land in `~/Ferry/Temporary` with lease records in `~/.config/ferry/leases/<id>.json` storing `(dev, ino, mtime, size)` (or folder lease metadata). The daemon sweeps every 30s and skips any file whose identity/size/mtime changed or that was moved out.
