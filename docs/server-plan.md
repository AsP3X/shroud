# Shroud server plan

Source of truth for the Rust API (`server/`): product decisions, behavior, milestones, and locked HTTP contracts.

| | |
| --- | --- |
| **Status** | Server m1–m9 **done** + notifications (m11) + metrics + multi-replica media in Nebular OS 0.2. iOS: live chats, media, voice, calls/WebRTC/CallKit, notifications, Double Ratchet v3. |
| **Last updated** | 2026-09-24 |
| **Related** | [architecture.md](./architecture.md) · [thought-collection.md](../thought-collection.md) · [README.md](../README.md) |

---

## Contents

1. [Goals and non-goals](#goals)
2. [Decision log](#decision-log)
3. [Security invariants](#security-invariants-server)
4. [Runtime topology](#runtime-topology)
5. [Domain model](#domain-model) (includes locked Auth SQL)
6. [Feature behavior](#feature-behavior)
7. [Implementation milestones](#implementation-milestones)
8. [API surface](#api-surface)
9. [Configuration](#configuration)
10. [Known risks](#known-product-risks)
11. [Still open](#still-open)

---

## Goals

- E2E messenger: server stores and relays **ciphertext only**.
- Stack: **Axum** + **PostgreSQL**, base path `/api/v1`, native iOS client.
- Scale API horizontally from day one (stateless handlers + shared **Redis**).
- Privacy-first identity: **no phone or email**.
- Session UX like Signal: stay logged in on a device until **explicit revoke**.

## Non-goals (v1)

- Group chats / MLS
- Server-side voice transcription / transcript sync APIs
- Call media (WebRTC media plane, SFU); custom TURN stack (use **coturn** later)
- Password recovery via email/SMS
- Username rename after registration
- Open username directory or prefix search

---

## Decision log

### Identity and auth

| Area | Decision |
| --- | --- |
| Account | Username + password only |
| Username | `[a-z0-9_]`, length 3–32, **case-insensitive** unique, **immutable**. The client checks and case-folds the name and sends only `username_hash`, an argon2id digest under this server's public salt (`GET /auth/username-kdf`, `username_kdf.rs`). The server never receives or stores the name (migration 029 dropped `users.username`); a contact learns it only sealed (`contact_sealed_names`). Rows from before the argon2id digest still hold SHA-256 and move on their next successful login (`routes::auth::login`) |
| Reserved names | Denylist + prefix rules — see [Reserved usernames](#reserved-usernames). The client refuses both; the server refuses the denylist by digest only (`UsernameKdf::reject_reserved`), since it never sees a name to match a prefix against |
| Password hash | **argon2id**, OWASP 2023 baseline (e.g. m≈19 MiB, t=2, p=1), pinned in code |
| Password policy | Min 8 chars; reject **embedded** common-password denylist |
| Password recovery | None (phrase does not re-authenticate to the server) |
| Password change | Revoke **other** devices’ sessions; keep current session |
| Sessions | Opaque token; store **hash** only; `Authorization: Bearer`; bound to `device_id` |
| Session lifetime | **No time expiry**; end on logout, device delete, password-change (others), account delete |
| Devices | Max **5** per account; name only **sealed** by the account's devices (`PUT /devices/:id/name`), never in the clear |
| Device limit | New device when full → reuse the longest-idle device with no live session (its keys, push tokens, notification settings and PIN guard are dropped); `DEVICE_LIMIT` only when every device is signed in, naming the least recently active one and listing all; a retry with `replace_device_id` set to the one the user picked removes that device (as `DELETE /devices/:id`) once the user agreed |
| Returning device | Optional `device_id` on login: reuse if owned by user; else new device (cap applies) |

### Crypto and keys

| Area | Decision |
| --- | --- |
| Protocol | Signal-style **X3DH + Double Ratchet**; server stores public material only |
| Key scope | **Per device** (identity, signed pre-key, OTPK pool each tied to `devices.id`) |
| Key upload | Separate authenticated call after register/login |
| Keys gate | Session OK without keys; messaging / being fetchable as recipient needs bundle (`KEYS_REQUIRED`) |
| PUT semantics | Upsert **identity + signed pre-key**; **merge/add** OTPKs by `(device_id, key_id)` (do not wipe unconsumed OTPKs) |
| GET target | Single bundle for user: device with keys, prefer **most recently `last_seen_at`** among devices that have identity+SPK |
| OTPK on GET | **Atomically consume** one OTPK if available; omit field if pool empty (still return identity + SPK) |
| OTPKs | Client uploads batches of up to **100** per request; refills when remaining under **25** (`GET /keys/status`) |
| OTPK pool max | **200** per device; reject uploads that would exceed |
| Key field sizes | After base64 decode: public keys **32–64** bytes; signatures **64–128** bytes; reject empty/oversized |
| ID ranges | `registration_id` **0–16383**; `key_id` **0–0xFFFFFF** (non-negative) |
| Encoding | Public keys / signatures as **standard Base64** of raw bytes; `key_id` / `registration_id` as integers |
| Fetch ACL (m2) | **Any authenticated user** may fetch; contact gate deferred to contacts/messaging |
| Key fetch rate limit | **60/min per user** + **120/min per IP** (when Redis limits land; document now) |
| History crypto (client) | Phrase → account backup key wraps history; server sees opaque blobs only |

### Messaging and social

| Area | Decision |
| --- | --- |
| Topology | **1:1 only** |
| Conversations | Explicit `conversations` row; **lazy-create on first message** |
| Message address | `POST /messages` with **`peer_user_id`** (not conversation_id required) |
| Ciphertext wire | **Base64** in JSON → `BYTEA` in DB |
| content_type | `text` \| `media` |
| Max ciphertext | **64 KiB** decoded |
| Message quota | An account's stored message ciphertext must fit `MESSAGE_QUOTA_MIB` (default 1 GiB). `message_usage.bytes` holds the total per sender; the trigger `messages_usage` (migration 033) moves it when a message's ciphertext is stored, cleared or deleted, so unsending or clearing a chat gives the room back |
| Multi-device store | **One message row** + `message_deliveries` per device |
| Real-time m4 | HTTP send + history (done) |
| Real-time 4b | **WebSocket** in-process fan-out (**done**) |
| Redis fan-out | **Optional** when `REDIS_URL` set: local hub + pub/sub on `shroud:user:{user_id}`; revoked sessions on `shroud:sessions:revoked` |
| WS events | `message.new`, `message.delivered`, `message.read`, `message.deleted`, `message.reaction`, `reactions.seen`, `conversation.deleted`, `typing`, `recording`, `presence.update` |
| WS recipients | Peer devices + sender’s **other** devices (not the sending device for new) |
| Delivery receipts | `POST /messages/:id/delivered` for current device (m4); read later |
| Retention | Indefinite until user delete |
| History recovery | Login + encryption phrase on client → download ciphertext |
| Discovery | Share code (QR / deep link) → **`users.id` (UUID)**; the username is for login only and never finds an account |
| Profile lookup | `GET /users/:user_id` → `{ id }`, plus `share_code` on the caller's own card (auth, rate-limited; `routes::users::get_user`) |
| Code lookup | `GET /users/by-code/:code` → `{ id, share_code }` (`routes::users::get_user_by_share_code`). There is no lookup by name: `GET /users/by-username/:u` went with migration 029, and `discoverable_by_username` (migration 026) is still stored but changes nothing |
| New share code | `POST /users/me/share-code` → `{ share_code }`; the old code stops resolving (10 per hour) |
| Contact names | Each account seals its username to each contact (`PUT /contacts/:user_id/sealed-name`, table `contact_sealed_names`, migration 029); `GET /contacts` hands the contact's seal to this account. The names an account's devices have opened are kept in one sealed book per account (`GET`/`PUT /users/me/contact-names`, table `contact_name_books`, migration 030), so a new browser learns them. The server can open neither |
| First contact | **Contact request by target UUID only** before full messaging |
| Contact request | No expiry in v1; pending until accept / reject / cancel / block |
| Mutual request | If reverse pending exists → **auto-accept** both ways |
| Contacts storage | **Two directed rows** A→B and B→A |
| Block | Cancel pending either way + drop contact edges; end live calls between them; store block; unblock does not re-friend |
| Message delete | Delete-for-me via `message_hides`; delete-for-everyone **anytime** (tombstone + clear ciphertext) |
| Delete WS | `message.deleted` fan-out for for-everyone |
| Account delete | Every chat deleted **for both**: their messages become tombstones; a peer with `allow_peer_chat_delete` loses the chat, others keep their own messages. Users row stays as a scrubbed placeholder (migration 021); username digest and share code are released |
| Receipts | Delivery + optional read |
| Multi-device send | Server fan-out to sender’s other devices |
| History page | Keyset cursor `(created_at, id)` |
| Envelope metadata | Minimal relay fields only (no plaintext/previews) |
| Presence | Typing + online/last-seen; **accepted contacts only** |

### Media and real-time

| Area | Decision |
| --- | --- |
| Types (v1 messaging) | Text + encrypted voice/images |
| Object store | [Nebular OS](https://github.com/AsP3X/nebular-os) 0.2 (pinned image); a local directory without `NEBULAR_URL` |
| Transfer | Through the Shroud API (`/media/{id}/content`, streamed). Clients never reach the store, which never sees them |
| Store auth | SigV4 access key: `editor` role, `shroud-media` bucket only (`NOS_BUCKET_POLICY`), signed body hash, 15-minute replay window. No JWT secret or presigned URLs in the API |
| Layout | Bucket `shroud-media`, key `media/{xx}/{object_id}` (no uploader id); rows from before keep `{uploader_user_id}/{object_id}` |
| Deletion | Immediate in the store (`NOS_SOFT_DELETE_TTL_SECS=0`); a failed delete keeps the row for the orphan GC to retry |
| Upload publish | The body is staged first. The upload then sets `media_objects.publishing_at` in a statement of its own, publishes with no connection held, and clears it (migration 032, `routes::media::put_content`). A send that links the media and the purges refuse a row whose marker is live, so a linked blob is never replaced and a purged row never gets a blob. A marker older than the longest publish was left by a dead process and counts as unset |
| Presign TTL | **15 minutes** (the `expires_at` field; the URLs are API paths) |
| Max object size | **2 GiB** |
| Transcripts | No transcript APIs in v1 |
| Real-time | WebSocket + Redis pub/sub |
| WS auth | First message with token within **10 seconds** |

### Ops

| Area | Decision |
| --- | --- |
| Rate limits | Redis; budgets in [Rate limits](#rate-limits-starting-budgets) |
| Account delete | Scrubbed placeholder row, never `DELETE FROM users` (conversations, messages, media and calls cascade from it) |
| Push | Alerts to the devices without a live socket: APNs (sender name sealed to the notification extension) and Web Push (RFC 8291 + VAPID) — to browsers, and to the Android app through the UnifiedPush distributor its user installed (no Google service). Ids and a kind, never content; per-device settings, per-chat mutes, server-side unread counts |
| Calls | After messaging + data push; signaling + coturn |
| Compose | Postgres + Redis + Nebular + API; + coturn for calls |

### Reserved usernames

Match after case-folding.

**Denylist:**  
`admin`, `administrator`, `support`, `help`, `shroud`, `system`, `root`, `security`, `null`, `undefined`, `api`, `www`, `mail`, `email`, `mod`, `moderator`, `staff`, `official`, `everyone`, `all`, `me`, `self`, `owner`.

**Prefix blocks:**  
`shroud_`, `system_`, `admin_`, `support_`.

Keep as one shared constant in code; reject with `USERNAME_RESERVED`.

---

## Security invariants (server)

1. Never accept, store, or log message **plaintext**, **private keys**, or the **encryption phrase**.
2. Session tokens: persist **hash only**; return raw token once at register/login.
3. Pre-key APIs: **public** material only; one-time pre-keys consumed atomically.
4. Media objects are **ciphertext**; clients upload/download via the API (`/media/{id}/content`). Only the API talks to Nebular.
5. Pushes (APNs, Web Push): **ids and a kind** only (message / conversation / call). A sender's name only when the device asks for it, and only where the relay cannot read it.
6. Enforce **contacts** and **blocks** before full message envelopes.
7. Rate-limit auth, lookups, contact requests, messages, calls, media, WS connects.
8. Presence visible only to **accepted contacts**.

---

## Runtime topology

```text
 clients (iOS) ──HTTPS + WebSocket──► shroud-server (N replicas)
                                         │
                    ┌────────────────────┼────────────────────┐
                    ▼                    ▼                    ▼
               Postgres              Redis               Nebular OS
               (durable)          (fan-out,            (ciphertext
                                   limits,               blobs)
                                   presence)
```

Calls phase adds **coturn** (TURN). Media bytes do not transit the Rust API.

| Service | Role | Horizontal scale |
| --- | --- | --- |
| `shroud-server` | HTTP + WS, auth, relay, later signaling | Yes |
| Postgres | Durable app state | Primary only (v1) |
| Redis | Pub/sub, rate limits, presence | Yes (later) |
| Nebular OS | Ciphertext objects | Per Nebular model |
| coturn | TURN when P2P fails | Yes |

**Scaling rules**

- Stateless HTTP; WS fan-out via Redis (`user_id` / `device_id` channels).
- Run migrations once (single job / `RUN_MIGRATIONS`), not on every replica concurrently.
- Configurable `DATABASE_POOL_MAX`.
- Idempotent message inserts via `client_message_id`.
- Liveness vs readiness — **done** (`GET /health/live`, `/health/ready`; `/health` = ready; Redis required when `REDIS_URL` set).
- Graceful SIGTERM / Ctrl-C drain — **done** (`axum::serve` + `with_graceful_shutdown` on the public listener and, when `OPERATOR_TOKEN` is set, the operator listener).
- Operator listener — **done** when `OPERATOR_TOKEN` is set: a second bind on `OPERATOR_HOST`:`OPERATOR_PORT` (default 127.0.0.1:8090; Compose does not publish the port and sets the host to `shroud-api-operator`, an alias the API has on `shroud-internal` only, which the image's entrypoint resolves to that one address, so a container on `proxy-network` cannot connect). An empty token does not bind it. `/operator/*` is 404 on the public port; `/health*` and the public API are not on the operator port. `GET /operator/metrics` is the Prometheus text, which the public port no longer serves.
- `DATABASE_POOL_MAX` / `RUN_MIGRATIONS` — **done** (env-backed; Compose sets both).

---

## Domain model

### Milestone 1 — Auth schema (locked)

Forward-only sqlx migrations under `server/migrations/postgres/`. Do not edit applied migrations; add `002_…` (or replace `001` only if no environment has applied it yet).

#### `users`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `UUID` PK | `gen_random_uuid()`; shareable public id |
| `username_hash` | `BYTEA` NULL | 32-byte digest of the case-folded name: argon2id under the server's salt, or SHA-256 until the row's next login (migration 029 replaced `username`); NULL once deleted |
| `password_hash` | `TEXT` NULL | argon2id PHC string; NULL once deleted |
| `share_code` | `TEXT` NULL UNIQUE | QR / deep-link code (migration 011); NULL once deleted |
| `allow_peer_chat_delete` | `BOOLEAN` NOT NULL | Default false (migration 016) |
| `send_read_receipts` | `BOOLEAN` NOT NULL | Default true (migration 025); both ways, see [Presence and push](#presence-and-push) |
| `send_typing` | `BOOLEAN` NOT NULL | Default true (migration 025); typing and recording indicators |
| `share_presence` | `BOOLEAN` NOT NULL | Default true (migration 025); online and last seen |
| `discoverable_by_username` | `BOOLEAN` NOT NULL | Default true (migration 026). Unused since migration 029 removed the name lookup; kept so older clients still read the privacy settings (`routes::privacy`) |
| `created_at` | `TIMESTAMPTZ` NOT NULL | `now()` |
| `deleted_at` | `TIMESTAMPTZ` NULL | Set by `DELETE /auth/account`; the row stays as a placeholder (migration 021) |

Indexes: partial unique `users_username_hash_uidx` on `username_hash` where it is not NULL (migration 029). CHECK `users_deleted_scrubbed`: a live row has `username_hash`, `share_code` and `password_hash`; a deleted row has none of them, so it can't sign in or be found, and its name and code are free for new signups.

#### `devices`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `UUID` PK | Client may send this back on login |
| `user_id` | `UUID` NOT NULL FK → `users(id)` **ON DELETE CASCADE** | |
| `sealed_name` | `BYTEA` NULL | Name sealed by the account's devices, 28–512 bytes (migration 027 replaced the plaintext `name`); cleared when a login reclaims the device. See [architecture.md](./architecture.md#sealed-device-names) |
| `created_at` | `TIMESTAMPTZ` NOT NULL | `now()` |
| `last_seen_at` | `TIMESTAMPTZ` NULL | Updated on authenticated activity |
| `revoked_at` | `TIMESTAMPTZ` NULL | Set by `DELETE /devices/:id`; the row stays as history (migration 019) |

Indexes: `(user_id)`, `(user_id) WHERE revoked_at IS NULL`. Max 5 non-revoked devices enforced in application code (not a DB CHECK). Revoked devices are skipped by `GET /devices`, delivery fan-out, key bundles, session auth and login (a revoked `device_id` gets a fresh device).

#### `sessions`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `UUID` PK | |
| `device_id` | `UUID` NOT NULL FK → `devices(id)` **ON DELETE CASCADE** | |
| `token_hash` | `BYTEA` NOT NULL UNIQUE | SHA-256 of opaque token (raw 32 bytes) |
| `created_at` | `TIMESTAMPTZ` NOT NULL | `now()` |
| `revoked_at` | `TIMESTAMPTZ` NULL | Set on logout / device delete / superseded login / password-change (others) |
| `last_used_at` | `TIMESTAMPTZ` NULL | Optional touch on auth |

Indexes:

- Unique on `token_hash`
- `(device_id)`
- **Partial unique:** `UNIQUE (device_id) WHERE revoked_at IS NULL` — one live session per device

**Retention:** keep revoked rows; purge job (`purge_revoked_sessions`, hourly) deletes where `revoked_at < now() - interval '30 days'`, except the sessions of removed devices (`devices.revoked_at` set): those stay so the device is told `DEVICE_REMOVED` however long it was offline.

Auth lookup: `SELECT … FROM sessions JOIN devices … JOIN users … WHERE token_hash = $1 AND revoked_at IS NULL`.

### Milestone 2 — Key bundle schema (locked)

All public material only. Cascade delete with `devices`.

#### `device_identity_keys`

| Column | Type | Notes |
| --- | --- | --- |
| `device_id` | `UUID` PK FK → `devices(id)` **ON DELETE CASCADE** | One identity row per device |
| `registration_id` | `INT` NOT NULL | Client Signal registration id (0–16380 typical) |
| `public_key` | `BYTEA` NOT NULL | Identity public key raw bytes |
| `created_at` | `TIMESTAMPTZ` NOT NULL | `now()` |
| `updated_at` | `TIMESTAMPTZ` NOT NULL | Bumped on PUT replace |

#### `device_signed_prekeys`

| Column | Type | Notes |
| --- | --- | --- |
| `device_id` | `UUID` PK FK → `devices(id)` **ON DELETE CASCADE** | One **current** SPK per device (replace on PUT) |
| `key_id` | `INT` NOT NULL | Client-assigned SPK id |
| `public_key` | `BYTEA` NOT NULL | |
| `signature` | `BYTEA` NOT NULL | Signature over SPK by identity key |
| `uploaded_at` | `TIMESTAMPTZ` NOT NULL | `now()` on each replace |

#### `device_one_time_prekeys`

| Column | Type | Notes |
| --- | --- | --- |
| `device_id` | `UUID` NOT NULL FK → `devices(id)` **ON DELETE CASCADE** | |
| `key_id` | `INT` NOT NULL | Client-assigned; unique per device |
| `public_key` | `BYTEA` NOT NULL | |
| `created_at` | `TIMESTAMPTZ` NOT NULL | `now()` |
| PK | `(device_id, key_id)` | Merge insert: conflict skip or update public_key |

Indexes: `(device_id)` on OTPK for count/consume. Consume: `DELETE … WHERE device_id = $1 LIMIT 1 RETURNING *` (or `FOR UPDATE SKIP LOCKED` pattern).

**Eligible device for GET:** has rows in `device_identity_keys` and `device_signed_prekeys`; order by `devices.last_seen_at DESC NULLS LAST`, then `devices.created_at DESC`.

### Milestone 3 — Contacts schema (locked)

#### `contact_requests`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `UUID` PK | |
| `from_user_id` | `UUID` NOT NULL FK → `users` CASCADE | Requester |
| `to_user_id` | `UUID` NOT NULL FK → `users` CASCADE | Target |
| `status` | `TEXT` NOT NULL | `pending` \| `accepted` \| `rejected` \| `cancelled` |
| `created_at` | `TIMESTAMPTZ` NOT NULL | |
| `responded_at` | `TIMESTAMPTZ` NULL | Set on accept/reject/cancel/block cleanup |

Constraints:

- `from_user_id <> to_user_id`
- **Partial unique:** at most one `pending` pair `(from_user_id, to_user_id)` where `status = 'pending'`
- Indexes: `(to_user_id, status)`, `(from_user_id, status)`

#### `contacts`

| Column | Type | Notes |
| --- | --- | --- |
| `user_id` | `UUID` NOT NULL FK → `users` CASCADE | Owner of this edge |
| `contact_user_id` | `UUID` NOT NULL FK → `users` CASCADE | Peer |
| `created_at` | `TIMESTAMPTZ` NOT NULL | |
| PK | `(user_id, contact_user_id)` | Directed; always insert **both** directions on accept |

#### `blocks`

| Column | Type | Notes |
| --- | --- | --- |
| `blocker_id` | `UUID` NOT NULL FK → `users` CASCADE | |
| `blocked_id` | `UUID` NOT NULL FK → `users` CASCADE | |
| `created_at` | `TIMESTAMPTZ` NOT NULL | |
| PK | `(blocker_id, blocked_id)` | |
| Check | `blocker_id <> blocked_id` | |

On **block**: under the pair lock an accept also takes (`lock_pair`), delete both `contacts` rows for the pair; set any `pending` requests either way to `cancelled`; upsert block row (`routes::blocks::create_block`). Migration 031 deleted the contact edges that a block racing an accept had left behind before that.  
On **unblock**: delete block row only.

#### `contact_sealed_names` (migration 029)

| Column | Type | Notes |
| --- | --- | --- |
| `owner_id` | `UUID` NOT NULL FK → `users` CASCADE | The account whose username is sealed |
| `peer_id` | `UUID` NOT NULL FK → `users` CASCADE | The contact it is sealed to |
| `sealed` | `TEXT` NOT NULL | Sealed box (`ek`, `ct`, `t`) of the owner's username for `peer_id`; at most 2048 bytes. The server cannot open it |
| PK | `(owner_id, peer_id)` | |

Written by `PUT /contacts/:user_id/sealed-name` (`routes::contacts::put_sealed_name`), only between contacts. `DELETE /contacts/:user_id` deletes both directions; `DELETE /auth/account` deletes every row naming the account.

#### `contact_name_books` (migration 030)

| Column | Type | Notes |
| --- | --- | --- |
| `user_id` | `UUID` PK FK → `users` CASCADE | One book per account |
| `sealed` | `TEXT` NOT NULL | AES-256-GCM, under a key from the phrase's history key, of the contact names the account's devices have opened; at most 512 KiB of Base64. The server cannot open it |
| `version` | `BIGINT` NOT NULL | Compare-and-swap counter: a write names the version it was built on |
| `updated_at` | `TIMESTAMPTZ` NOT NULL | `now()` on each write |

Read and written by `GET`/`PUT /users/me/contact-names` (`routes::users::get_contact_names`, `put_contact_names`); deleted with the account.

### Milestone 4 — Messages schema (locked)

#### `conversations`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `UUID` PK | |
| `user_a_id` | `UUID` NOT NULL FK → `users` | Store **ordered** pair: `user_a_id < user_b_id` |
| `user_b_id` | `UUID` NOT NULL FK → `users` | |
| `created_at` | `TIMESTAMPTZ` NOT NULL | |
| UNIQUE | `(user_a_id, user_b_id)` | One 1:1 conversation per pair |

#### `messages`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `UUID` PK | Server id |
| `conversation_id` | `UUID` NOT NULL FK → `conversations` CASCADE | |
| `sender_user_id` | `UUID` NOT NULL FK → `users` | |
| `sender_device_id` | `UUID` NOT NULL FK → `devices` | |
| `client_message_id` | `UUID` NOT NULL | Idempotency key from client |
| `content_type` | `TEXT` NOT NULL | `text` \| `media` |
| `ciphertext` | `BYTEA` NOT NULL | Decoded envelope; max 64 KiB |
| `created_at` | `TIMESTAMPTZ` NOT NULL | |

Constraints:

- UNIQUE `(sender_user_id, client_message_id)` — idempotent POST
- Indexes: `(conversation_id, created_at DESC, id DESC)` for cursor pagination

#### `message_deliveries`

| Column | Type | Notes |
| --- | --- | --- |
| `message_id` | `UUID` NOT NULL FK → `messages` CASCADE | |
| `device_id` | `UUID` NOT NULL FK → `devices` CASCADE | Recipient (or sender’s other) device |
| `delivered_at` | `TIMESTAMPTZ` NULL | Set when device acks |
| PK | `(message_id, device_id)` | |

On send: insert delivery rows for **all devices of peer** + **all other devices of sender** (not the sending device, or include with delivered_at=now for sender device — prefer create rows for all devices of both users except mark sender device delivered immediately).

### Milestone 5 — Media schema (locked)

#### `media_objects`

| Column | Type | Notes |
| --- | --- | --- |
| `id` | `UUID` PK | |
| `uploader_user_id` | `UUID` NOT NULL FK → `users` | |
| `uploader_device_id` | `UUID` NOT NULL FK → `devices` | |
| `bucket` | `TEXT` NOT NULL | Default `shroud-media` |
| `object_key` | `TEXT` NOT NULL | `{uploader_user_id}/{id}` |
| `size_bytes` | `BIGINT` NULL | Declared size at presign; optional verify later |
| `content_type` | `TEXT` NULL | Client-declared opaque type (e.g. `application/octet-stream`) |
| `message_id` | `UUID` NULL FK → `messages` | Set when message posts with this media |
| `created_at` | `TIMESTAMPTZ` NOT NULL | |
| `publishing_at` | `TIMESTAMPTZ` NULL | Set while `PUT /media/:id/content` publishes the blob, then cleared (migration 032, `routes::media::put_content`). Live, it makes `POST /messages` and the purges leave the row alone; older than the longest publish it counts as unset |
| UNIQUE | `(bucket, object_key)` | |

Extend `messages` (or keep ciphertext as envelope that may contain media keys; server also accepts):

- Optional `media_object_id UUID NULL REFERENCES media_objects` on `messages` via new migration — link server-side for ACL.

### Milestone 6 — Read receipts schema (locked)

#### `message_reads`

| Column | Type | Notes |
| --- | --- | --- |
| `message_id` | `UUID` NOT NULL FK → `messages` CASCADE | |
| `user_id` | `UUID` NOT NULL FK → `users` CASCADE | Reader (recipient) |
| `read_at` | `TIMESTAMPTZ` NOT NULL | |
| PK | `(message_id, user_id)` | User-level (not per-device) |

Presence uses existing `devices.last_seen_at` + in-process / Redis online sets — no extra tables.

### Milestone 7 — Deletes schema (locked)

#### `messages` columns (add)

| Column | Type | Notes |
| --- | --- | --- |
| `deleted_for_everyone_at` | `TIMESTAMPTZ` NULL | Set on unsend |
| `ciphertext` | `BYTEA` NULL | **Become nullable**; cleared on for-everyone |

#### `message_hides`

| Column | Type | Notes |
| --- | --- | --- |
| `user_id` | `UUID` NOT NULL FK → `users` CASCADE | |
| `message_id` | `UUID` NOT NULL FK → `messages` CASCADE | |
| `created_at` | `TIMESTAMPTZ` NOT NULL | |
| PK | `(user_id, message_id)` | |

History `GET /messages` excludes rows hidden for the caller; for-everyone rows return with empty/null ciphertext and a deleted flag.

### Milestone 8 — Push schema (locked)

#### `push_tokens`

| Column | Type | Notes |
| --- | --- | --- |
| `device_id` | `UUID` FK → `devices` CASCADE | PK `(device_id, kind)` since migration 022 |
| `kind` | `TEXT` NOT NULL | `alert` \| `voip` (022; the old `voip:` token prefix became this) |
| `apns_token` | `TEXT` NOT NULL | Hex device token |
| `environment` | `TEXT` NOT NULL | `sandbox` \| `production` |
| `payload_key` | `BYTEA` NULL | 32 bytes (022): AES-256-GCM key the iPhone's notification extension opens the push's ids and the sender's name with. Keeps them from Apple; not an end-to-end key |
| `updated_at` | `TIMESTAMPTZ` NOT NULL | |

The admin console's view `admin_unsealed_push_devices` (`admin/api/grants.sql`) selects devices that have no alert row with a `payload_key`. A migration that drops or renames that column has to drop the view first.

### Milestone 11 — Notifications schema (migration 022)

#### `web_push_subscriptions`

| Column | Type | Notes |
| --- | --- | --- |
| `device_id` | `UUID` PK FK → `devices` CASCADE | One subscription per device (a browser's, or the Android app's) |
| `endpoint` | `TEXT` NOT NULL UNIQUE | Push-service URL; registering it on another device moves it there |
| `p256dh` | `BYTEA` NOT NULL | Browser's P-256 key, 65-byte uncompressed point |
| `auth` | `BYTEA` NOT NULL | 16-byte auth secret |
| `client` | `TEXT` NOT NULL DEFAULT `'browser'` | `browser` or `android` (migration 028): which host policy the endpoint passed, and what the device is sent (Android also gets rings in front, `call_ended` and `read`). Rows from before 028 are browsers |
| `created_at` / `updated_at` | `TIMESTAMPTZ` NOT NULL | |

#### `device_notification_settings`

No row = the defaults: everything on, sound `default`, muted chats not counted in the badge.

| Column | Type | Notes |
| --- | --- | --- |
| `device_id` | `UUID` PK FK → `devices` CASCADE | |
| `enabled` | `BOOLEAN` | Push to this device at all |
| `show_sender` | `BOOLEAN` | Name the sender (sealed for APNs) |
| `reactions` / `contact_requests` | `BOOLEAN` | Push those too |
| `sound` | `TEXT` | `default`, `none`, or a sound the app bundles (`^[a-z0-9_-]{1,32}$`) |
| `badge` / `badge_includes_muted` | `BOOLEAN` | Unread total on the icon; whether muted chats count |
| `updated_at` | `TIMESTAMPTZ` NOT NULL | |

#### `chat_mutes`

| Column | Type | Notes |
| --- | --- | --- |
| `user_id` | `UUID` FK → `users` CASCADE | Who muted; applies to all of their devices |
| `peer_user_id` | `UUID` FK → `users` CASCADE | The chat, by its other participant (index for account deletion) |
| `muted_until` | `TIMESTAMPTZ` NULL | NULL = until unmuted; a past time = not muted |
| PK | `(user_id, peer_user_id)` | Never self |

#### `conversation_reads`

| Column | Type | Notes |
| --- | --- | --- |
| `user_id` | `UUID` FK → `users` CASCADE | |
| `conversation_id` | `UUID` FK → `conversations` CASCADE | |
| `read_at` | `TIMESTAMPTZ` NOT NULL | The peer's messages created after it are unread. Only moves forward. Backfilled to each chat's latest message, so nothing was unread right after the migration |
| PK | `(user_id, conversation_id)` | |

#### `server_keys`

`name` PK, `secret BYTEA`: the Web Push (VAPID) signing key as PKCS#8, generated on first start and
shared by every replica.

### Later entities (sketch)

None left. The presence online hash sketched here is built (`c67ca550`): Redis HASH
`shroud:online:{user_id}`, one field per device, 90 s TTL refreshed by the WS heartbeat
(`realtime/mod.rs`, `ONLINE_TTL_SECS`, `refresh_online`).

Redis: pub/sub fan-out across replicas and the online hash (`realtime/mod.rs`), rate-limit counters
`rl:{scope}:{id}` (`rate_limit.rs`, `17350c2a`).

---

## Feature behavior

### Auth and devices

- **Register** — check the `username_hash` (32 bytes, not a reserved name's digest, not taken) and the password → user + first device + session token. The client has already checked the name itself.
- **Login** — verify password; reuse `device_id` if owned, else new device if under cap, else reclaim the longest-idle device with no live session; issue new session and **revoke any prior sessions on that same device** (one live token per device).
- **Logout** — revoke **current session only**; device row remains (counts toward the cap, but a login at the cap can reclaim it). Clients forget the device id on logout.
- **Delete device** — revoke all sessions for that device; free a slot.
- **Password change** — validate current; set new hash; revoke all sessions except current.
- Client: store `token` + `device.id` in Keychain.

### Key bundles

- After auth, client `PUT /keys/bundle` for the **current device** (identity + SPK + OTPK batch).
- Replenish OTPKs via `PUT /keys/bundle` (merge) or `POST /keys/otpk`; poll `GET /keys/status` and refill when `otpk_count < 25`.
- Peer `GET /keys/bundle/:user_id` (authenticated): pick most recently active device with keys; attach one consumed OTPK if any.
- Server never validates cryptographic correctness of signatures beyond size/presence checks (optional later); stores bytes only.
- Messaging (later) may need **per-device** fetches for multi-device fan-out; m2 ships single-device GET only.

### Contacts

- Share `users.id`; open link → `GET /users/:id` → `POST /contacts/requests` with `user_id`.
- Reject self-request, existing contact, existing pending (idempotent or conflict), and if **either** direction is blocked.
- Mutual pending → auto-accept: both `contacts` rows + mark requests `accepted`.
- Accept/reject only by **to_user**; cancel only by **from_user**.
- Messaging (later) requires a `contacts` edge and no block either way.

### Messages (m4 HTTP)

- Require **accepted contact** and no block either way.
- `POST` with `peer_user_id` + `client_message_id` + `content_type` + base64 `ciphertext`.
- Lazy-create conversation (ordered user pair).
- Idempotent on `(sender_user_id, client_message_id)` → return existing message.
- Create `message_deliveries` for peer devices + sender’s other devices; sending device marked delivered at insert.
- History: `GET /messages?peer_user_id=&before_created_at=&before_id=&limit=` keyset page.
- `POST /messages/:id/delivered` marks current device delivery.
- WS / Redis push deferred after m4.
- **Note:** one ciphertext blob shared across devices is a server simplification; true per-device sealed ciphertext can upgrade later.

### Media

- Client encrypts → register upload → PUT `/media/{id}/content` (≤2 GiB) → envelope refs media id.
- Path: `shroud-media` / `{uploader_user_id}/{object_id}`.

### Rate limits (starting budgets)

| Scope | Budget |
| --- | --- |
| Auth (register/login) | 10/min per IP; 5/min per username digest (keyed on the decoded `username_hash`, and on `legacy_username_hash` too when a login sends one) |
| Auth sensitive (password change / account delete) | 5/hour per user |
| User lookup | 30/min per IP |
| Key bundle / identity GET | 60/min per user; 120/min per IP |
| Contact requests | 10/hour per user |
| Message send | 120/min per user |
| Chat delete (`DELETE /conversations/:peer`) | 30/min per user |
| Call create / signal | 30/min per user |
| ICE servers (`GET /calls/ice-servers`, mints a TURN login) | 60/min per user |
| Media upload registration | 60/min per user |
| WebSocket connect | 30/min per IP |
| Link relay connect | 120/min per IP; 60/min per user (plus 6 open pipes per account) |
| Test notification | 6/min per device |
| Device name | 60/hour per user |
| Session status (`POST /auth/session-status`) | 60/min per IP |
| PIN-guard unlock | 20/min per IP |

`Retry-After` mirrors the budget window (seconds). An IP budget is keyed on the connection's peer address. With `TRUST_FORWARDED_HEADERS=true` and a peer that is a proxy the deployment names (in `TRUSTED_PROXIES`, or on one of this container's networks with `TRUST_PROXY_NETWORKS=true`), it is keyed on `X-Real-IP` instead, else on the right-most `X-Forwarded-For` hop. Every other peer's headers never count, whether its address is public, private or loopback (security audit S3): a LAN client, and under Docker Desktop, rootless Docker or the IPv6 userland proxy every client, reaches a published port from a private address. Compose names the web container (`TRUSTED_PROXIES=web`, looked up again every 2 s since a recreated container gets a new address, and believed only on this container's own networks). The npm overlay also sets `TRUST_PROXY_NETWORKS` for the API and nginx, since NPM's address on `proxy-network` is not known in advance and that overlay publishes no port. In `local` mode nginx trusts no proxy in front of it, only `TRUSTED_PROXIES` (`web/nginx-real-ip.sh`). The web nginx overwrites both headers with the client it resolved. An IPv6 client is keyed on its /64 prefix (`2001:db8::/64`), since one subscriber gets a whole /64; an IPv4 client, and an IPv4-mapped IPv6 address, on the single IPv4 address. The operator console keys its sign-in budget on the same client, but it still believes `X-Real-IP` from any loopback or private peer (`admin/api/src/limit.rs`): it has no host port and is reached only through the web nginx, which sets that header to the client it resolved. Key pattern: `rl:{scope}:{id}`.

### Link-preview relay

#### `GET /api/v1/link-relay` → WebSocket upgrade

A byte pipe so the **web client** can build link previews without the server learning what was
sent (see [architecture.md](./architecture.md)). The browser runs TLS itself; the relay carries
its bytes to one public host on port 443.

1. Client connects, then within **10 seconds** sends one text frame:
   ```json
   { "type": "connect", "token": "<session token>", "host": "example.com" }
   ```
2. Server authenticates the token, applies the budgets above, resolves `host`, and refuses it
   unless every address is public — no IP literals, no `localhost`, `.local`, `.internal`, `.lan`,
   `.home`, `.arpa`, `.intranet`, `.corp`, and no private, loopback, link-local, or NAT64/6to4
   address. It connects to exactly the addresses it checked (a rebinding DNS cannot swap one in).
3. On success:
   ```json
   { "type": "connected" }
   ```
   after which **binary frames** carry TLS bytes both ways, until either side closes.
4. On failure: `{ "type": "error", "error": { "code", "message" } }` and close. Codes:
   `UNAUTHORIZED`, `VALIDATION_ERROR` (not a DNS name), `FORBIDDEN` (not public),
   `LINK_UNREACHABLE` (DNS or connect failed), `RATE_LIMITED` (budget or open-pipe limit).

Limits per pipe: 64 KiB up, 8 MiB down, 15 s idle, 45 s lifetime. The server never logs the host
and cannot read the traffic.

### Presence and push

- **Visibility switches** (`GET/PUT /privacy/settings`: `send_read_receipts`, `send_typing`, `share_presence`; PUT is partial). Each works both ways and only has an effect while **both** users in a chat leave it on (`routes::privacy::both_allow`): hiding yours also hides your contacts' from you. Details in `docs/privacy-options.md`.
- **Typing** — ephemeral WS only: client `{ "type": "typing", "peer_user_id", "is_typing" }` → peer gets same shape plus `user_id` / `device_id`. Contacts only, both must allow typing; no DB.
- **Recording** — same relay as typing: client `{ "type": "recording", "peer_user_id", "is_recording" }` → peer only. Keepalive every 3s while the mic is live; no idle timeout (silence is still a take). Receiver expires after 6s.
- **Online / last-seen** — online = at least one live WS (in-process hub + optional Redis `shroud:online:{user_id}` HASH with TTL) — a background socket (the Android app's background connection, `"background": true` in its auth frame) counts only while its app is in front, and never touches `last_seen_at`. `last_seen_at` = max `devices.last_seen_at`. `GET /presence/:user_id` contacts-only (self always allowed); while either side hides presence it answers `online: false` with no `last_seen_at`. On connect/disconnect, fan-out `presence.update` to accepted contacts who share theirs — nobody when the user hides it. At most one fan-out per user every 2 s per replica: a change inside that interval is folded into one update at its end that tells the state as it is then. Turning `share_presence` off sends every contact `{online: false, last_seen_at: null}` at once; turning it on sends the current state.
- **Read receipts** — user-level (`message_reads`); not per-device. Recipient only; idempotent. Single + bulk up-to cursor. WS `message.read`. While either side hides receipts, nothing is recorded or sent, and `GET /messages` reports `read: false` on the caller's messages; the reader's unread marker (`conversation_reads`) moves either way.
- WS must auth within 10s.
- **Pushes** go to each of the recipient's devices that registered for them and has **no live socket**: a device with one notifies its user itself, since it can read the message. The server pings every 30 s and closes a socket 75 s after the last frame it heard, so a phone the OS suspended counts as offline. A background socket whose app is not in front does not count either: it gets the events and the pushes, and the app drops the second copy by id. A device signed out elsewhere (a password change) gets none until it signs in again. APNs needs `APNS_KEY_PATH` or `APNS_KEY_PEM` + `APNS_KEY_ID` + `APNS_TEAM_ID` + `APNS_TOPIC`; Web Push works out of the box, for browsers and for the Android app (UnifiedPush; `UNIFIEDPUSH_*` widen which distributor hosts it may use). What is sent and to whom: [Milestone 11](#milestone-11--notifications).

### Calls (m9)

- **1:1 only**; contacts required; one ringing/active call per user.
- State machine: `ringing` → `active` | `rejected` | `cancelled` | `missed`; `active` → `ended`.
- Unanswered `ringing` rows auto-expire to `missed` after 90s (background GC).
- SDP/ICE are **opaque client blobs** (relayed, not stored).
- `GET /calls/ice-servers` returns STUN (default) + optional TURN from env.
- Compose: `docker compose --profile calls up` starts **coturn** (host network, local-only credentials).
- Callee's iPhones without a live socket: an APNs alert (`call` / `video_call`, expires after 90 s). Mutes don't silence it; browsers get none (the web client has no calls). Not a PushKit ring: CallKit would ring on after a hang-up that a locked app cannot hear about.
- Callee's Android phones (a Web Push subscription with `client: "android"`): a `call` /
  `video_call` push through their UnifiedPush distributor **even while the app looks in front**,
  `Urgency: high`, `TTL` 60 s; when the ring ends without them, `call_ended` (all but the device
  that answered or ended it), then `missed_call` to those not in front if nobody answered. The
  app drops a ring it already has from its socket by call id.
- The ring waits for them: `call.ring` (with the offer) is kept while the call rings (Redis `shroud:ring:{callee}` when configured, else in memory), and a callee device that connects in that time — its user tapped the alert — gets it right after `auth.ok`, so the app opens on the ringing call. Nothing is replayed once the call was answered, declined or given up.

---

## Implementation milestones

| # | Milestone | Deliverables |
| --- | --- | --- |
| **1** | **Auth** | **Done** — register/login/logout/me/password, devices, sessions, migration 002, tests |
| **2** | **Key bundles** | **Done** — migration 003; PUT/GET/status/otpk; atomic OTPK consume; tests |
| **3** | **Contacts** | **Done** — migration 004; user card; requests; mutual accept; contacts; blocks |
| **4** | **Messages (HTTP)** | **Done** — migration 005; send/list/conversations/delivered |
| **4b** | **WebSocket** | **Done** — `/ws`, in-process hub, message.new + message.delivered |
| **5** | **Media** | **Done** — migration 006; API-proxied put/get content; blobs in Nebular OS (SigV4) or a local directory; media on messages |
| **6** | **Receipts & presence** | **Done** — migration 009 `message_reads`; `POST /messages/:id/read` + bulk; `GET /presence/:user_id`; WS `typing` + `presence.update` + `message.read` |
| **7** | **Deletes** | **Done** — migration 007; for me / everyone; account delete; message.deleted WS |
| **8** | **APNs** | **Done** — migration 008; `PUT /push/token`; offline WS gate; HTTP/2 ES256 JWT client (`.p8` / `APNS_KEY_PEM`); drop invalid tokens |
| **9** | **Calls** | **Done** — migration 010; ring/accept/reject/hangup/signal; `GET /calls/ice-servers`; WS events; coturn compose profile; call alert push |
| **10** | **Reactions** | **Done** — migration 020 (`426c473f`); sealed per-user sets via `PUT`/`DELETE /messages/:id/reaction`; catch-up `GET /conversations/:peer_user_id/reactions`; WS `message.reaction` + `reactions.seen`; tests `api_reactions.rs` |
| **11** | **Notifications** | **Done** — migration 022; APNs alerts (sealed sender name) + Web Push (RFC 8291, VAPID via `ring`); per-device settings; chat mutes; read markers → `unread_count` + icon badges; `conversation.read` / `conversation.mute`; WS ping / idle close; test push |

**Compose:** Postgres + Redis + Nebular + API → later + coturn.

---

## API surface

- Base: `/api/v1`
- Errors: `{ "error": { "code": string, "message": string } }`
- Timestamps: ISO-8601 UTC
- UUIDs: lowercase strings
- Optional JSON fields may be omitted or `null`

### Milestone 1 — Auth (locked)

The username never reaches the server (migration 029). The client checks it (3–32, `[a-z0-9_]`, not reserved), case-folds it, and sends `username_hash`: standard Base64 of the 32-byte argon2id digest of the folded name under the server's salt.

#### `GET /auth/username-kdf` → `200`

**No session** — a client needs it before it can sign up or log in (`routes::auth::username_kdf`, `username_kdf.rs`).

```json
{
  "algorithm": "argon2id",
  "version": 19,
  "salt": "<standard Base64, 16 bytes>",
  "memory_kib": 65536,
  "iterations": 8,
  "parallelism": 1,
  "output_bytes": 32
}
```

The salt is `USERNAME_KDF_SALT` (32 hex characters), public and per server; the server refuses to start with the published test salt. The cost is fixed in code, and clients refuse a cheaper answer. Rotating the salt makes every username stop matching. A `404` is a server from before this route; clients then send SHA-256 of the folded name.

#### `POST /auth/register` → `201`

```json
{
  "username_hash": "<b64 argon2id digest>",
  "password": "correct-horse-battery"
}
```

| Field | Required | Notes |
| --- | --- | --- |
| `username_hash` | yes | Decodes to 32 bytes; not the digest of a reserved name under this server's salt |
| `password` | yes | min 8; not common |

A `device_name` from older builds is ignored and never stored: the name is sealed once the client
has the phrase (`PUT /devices/:id/name`).

Success:

```json
{
  "token": "<opaque>",
  "user": { "id": "<uuid>", "share_code": "<code>" },
  "device": { "id": "<uuid>" }
}
```

There is no `username` to return. Client persists `token` and `device.id` and keeps the name it typed.

#### `POST /auth/login` → `200`

```json
{
  "username_hash": "<b64 argon2id digest>",
  "legacy_username_hash": "<b64 SHA-256 digest>",
  "password": "correct-horse-battery",
  "device_id": "<uuid>",
  "replace_device_id": "<uuid>"
}
```

| Field | Required | Notes |
| --- | --- | --- |
| `username_hash` | yes | As for register. One that does not decode to 32 bytes answers `INVALID_CREDENTIALS` |
| `legacy_username_hash` | no | SHA-256 of the same folded name, sent until this device has seen the account move. Absent or `null` once it has |
| `password` | yes | |
| `device_id` | no | Reuse if owned by user; else new device |
| `replace_device_id` | no | Only used when every device slot is signed in: the device of a `DEVICE_LIMIT` answer the user agreed to sign out (`oldest_device` or another of `devices`). Ignored while a slot is free |

Success body: same as register, plus `device.sealed_name` (Base64) when the reused device has one. Reusing a device revokes its previous session (one live session per device) and closes that session's WebSocket.

The account under `username_hash` is tried first, then the one under `legacy_username_hash` when the password does not open it. A legacy row the password opens moves to `username_hash` inside the login's transaction, so a `DEVICE_LIMIT` refusal rolls the move back; if another account already holds that digest, the row keeps the legacy one (`routes::auth::login`). Once a row has moved, a build that sends only SHA-256 can no longer sign in to it.

**Full account.** With 5 devices and none idle, the answer is `409 DEVICE_LIMIT` with the device a retry may sign out — the least recently active one (`COALESCE(last_seen_at, created_at)`). Its sealed name is left out: the device logging in has no phrase yet to open it.

```json
{
  "error": { "code": "DEVICE_LIMIT", "message": "…" },
  "oldest_device": { "id": "<uuid>", "sealed_name": "<b64>", "created_at": "<ts>", "last_seen_at": "<ts>" },
  "devices": [ { "id": "<uuid>", "sealed_name": "<b64>", "created_at": "<ts>", "last_seen_at": "<ts>" } ],
  "identity_key": "<b64>"
}
```

`devices` lists every device of the account, least recently active first (`oldest_device` is the first), with the same sealed names as `GET /devices` — opened by the phrase's history key, so only someone with the password and the phrase reads them.

`identity_key` is the account's published identity key (as `GET /keys/identity/:user_id`), absent while no device has published keys. Clients first take the encryption phrase and check that it derives this key; only then do they open the names and ask the user to confirm signing that device out (or pick another from `devices`), and repeat the login with `replace_device_id` set to the chosen one. A wrong phrase, or no `identity_key` to check it against, never offers the sign-out. The device is removed exactly like `DELETE /devices/:id` (its socket closes with `DEVICE_REMOVED`, a wake push makes it wipe itself) and the login gets a new device. If that device is already gone and the account is full again, the answer is another `DEVICE_LIMIT` naming the next one, so nothing the user didn't confirm is signed out.

#### `POST /auth/logout` → `204`

`Authorization: Bearer <token>` — empty body; revokes current session only, closes its WebSocket, forgets the device's push tokens, Web Push subscription and notification settings, and deletes its PIN guard.

#### `GET /auth/me` → `200`

```json
{
  "user": { "id": "<uuid>", "share_code": "<code>" },
  "device": { "id": "<uuid>", "sealed_name": "<base64>" }
}
```

`device.sealed_name` is omitted until a device of the account has named this one (`routes::auth::me`).

#### `POST /auth/session-status` → `200`

**No session** — a locked browser keeps its token sealed in its vault, so it asks with the token's
hash, which it keeps readable for this (the hash is what `sessions.token_hash` stores; presenting it
authenticates nothing). Body `{ "token_hash": "<standard Base64 of SHA-256(token)>" }` →
`{ "removed": true | false }`. `removed` is true only when the session with that hash belongs to a
removed device or a deleted account; the client then wipes everything of the account. A session a
logout or a password change signed out, and a hash the server does not know, answer `false`: only a
removal the server can point to wipes anything. `400 VALIDATION_ERROR` unless the hash decodes to 32
bytes. Rate limit: 60/min per IP.

#### `POST /auth/password` → `204`

```json
{
  "current_password": "...",
  "new_password": "..."
}
```

Revokes all **other** sessions and closes their WebSockets.

#### `GET /devices` → `200`

```json
{
  "devices": [
    {
      "id": "<uuid>",
      "sealed_name": "<base64>",
      "created_at": "2026-07-15T12:00:00Z",
      "last_seen_at": "2026-07-15T12:05:00Z",
      "is_current": true
    }
  ]
}
```

`sealed_name` / `last_seen_at` are omitted when null.

#### `PUT /devices/:id/name` → `204`

```json
{ "sealed_name": "<base64>" }
```

Stores a device's name sealed by the account's devices ([format](./architecture.md#sealed-device-names));
the server checks only that it decodes to 28–512 bytes. Any of the caller's non-revoked devices may
be named, not only the current one. `404` for a foreign or removed id, `400 VALIDATION_ERROR` for bad
Base64 or size. Budget: 60 per hour per user.

#### `DELETE /devices/:id` → `204`

Body `{ "password": "…" }`: the account password, so a stolen session cannot sign the owner's other devices out (security audit L4). `400 VALIDATION_ERROR` without it, `401 INVALID_CREDENTIALS` when it is wrong (the caller stays signed in). Budget: 10 per hour per user, every attempt counted.

Revokes sessions for that device, deletes its keys, push tokens, Web Push subscription, notification settings, PIN guard, sealed name and undelivered delivery rows, and sets `devices.revoked_at`. The row is **not** deleted: messages, uploads and calls reference their sending device with `ON DELETE CASCADE`, so history the device sent stays for both participants. `404` for a foreign or already-removed id. Deleting the current device invalidates the caller’s token.

The removed device must wipe the account's data at once, wherever it is:

- Its open WebSocket gets `auth.error` with code `DEVICE_REMOVED` and closes.
- Every request it makes answers `401 DEVICE_REMOVED` (its session rows are never purged). Clients wipe on the first one; a plain `401 UNAUTHORIZED` still only counts toward the iPhone's three-in-a-row sign-out.
- Once the removal commits, the server sends one last push to the registration it just deleted (a browser with no subscription of its own uses its wake-up, `PUT /push/web/wake-subscription`): APNs `background` (priority 5) `{ "aps": { "content-available": 1 }, "type": "device_removed" }`, or Web Push `{ "v": 1, "kind": "device_removed", "user": "<user uuid>", "device": "<device uuid>" }` (`Urgency: high`; a browser's, or the Android app's through its distributor). `user` and `device` say which account removed which of its devices, since one browser can hold the data of several accounts: the web client's service worker erases only that account (`web/public/sw.js`). The Android app ignores them; the APNs payload has neither. The iPhone and the Android app confirm with `GET /auth/me` before they delete anything.
- A locked browser asks `POST /auth/session-status` and gets `{ "removed": true }`.

`DELETE /auth/account` does the same for the account's other devices, and every one of those answers adds `"reason": "account_deleted"`: the HTTP `error` object (message "This account was deleted."), the WebSocket `auth.error`, the wake payload, and `POST /auth/session-status` (`{ "removed": true, "reason": "account_deleted" }`). A device that was only removed has no `reason`. An account that is deleted and whose device was revoked earlier still answers `account_deleted`. The code stays `DEVICE_REMOVED`, so an older build still wipes.

#### PIN guard (web vault)

The web client wraps its vault key under PIN **and** a server-held pepper, so a copied browser profile cannot be brute-forced offline (`web/src/crypto/vault.ts`). One guard per device (`device_pin_guards`); the server stores `SHA-256(auth_key)` and the pepper, never the PIN or the auth key.

- `POST /pin-guard` (session) `{ "verifier": "<b64 SHA-256(auth_key)>" }` → `201 { "guard_id", "pepper", "max_attempts" }`. Replaces the device's guard (new id, new pepper, counter reset).
- `POST /pin-guard/unlock` (**no session** — the web token is sealed in the vault this opens) `{ "guard_id", "auth_key" }` → `200 { "pepper" }`; wrong key `403 PIN_INCORRECT` (message says attempts left); the 10th wrong key in a row deletes the guard, and it and every later call get `410 PIN_GUARD_GONE` — only the phrase opens the vault then. A success resets the counter. Rate limit: 20/min per IP.
- `DELETE /pin-guard` (session) → `204`. Logout and device removal delete it too.

#### Auth error codes

| Code | When |
| --- | --- |
| `VALIDATION_ERROR` | Bad JSON; at register, a `username_hash` that does not decode to 32 bytes (the name's charset and length are checked on the client) |
| `USERNAME_TAKEN` | Register: another account holds that `username_hash` |
| `USERNAME_RESERVED` | Register: the digest of a denylisted name; prefixes are refused on the client |
| `PASSWORD_TOO_SHORT` | Fewer than 8 characters |
| `PASSWORD_TOO_COMMON` | On embedded denylist |
| `INVALID_CREDENTIALS` | Failed login (no user enumeration) |
| `DEVICE_LIMIT` | Would exceed 5 devices and all 5 are signed in; carries `oldest_device` (see `POST /auth/login`) |
| `UNAUTHORIZED` | Missing / invalid / revoked token |
| `DEVICE_REMOVED` | The token's device was removed, or its account was deleted (401); the client wipes itself. A deleted account adds `"reason": "account_deleted"` and the message "This account was deleted." A removed device has no `reason` and the message "This device was removed from your account." |
| `FORBIDDEN` | Authenticated but not allowed |
| `NOT_FOUND` | Device not found for user |
| `RATE_LIMITED` | Budget exceeded |
| `PIN_INCORRECT` | Wrong PIN against a PIN guard (403) |
| `PIN_GUARD_GONE` | PIN guard deleted after too many wrong PINs, or never created (410) |

### Milestone 2 — Key bundles (locked)

All routes require `Authorization: Bearer` unless noted. Key material fields are **standard Base64** strings of raw bytes.

#### `PUT /keys/bundle` → `204`

Uploads/replaces keys for the **authenticated current device**.

```json
{
  "registration_id": 12345,
  "identity_key": "<base64>",
  "signed_pre_key": {
    "key_id": 1,
    "public_key": "<base64>",
    "signature": "<base64>"
  },
  "one_time_pre_keys": [
    { "key_id": 1, "public_key": "<base64>" }
  ]
}
```

| Field | Required | Notes |
| --- | --- | --- |
| `registration_id` | yes | Integer |
| `identity_key` | yes | Base64 public key |
| `signed_pre_key` | yes | Replaces current SPK for device |
| `one_time_pre_keys` | no | Array max **100** items; merge by `key_id`. Reject if resulting pool would exceed **200** |

#### `GET /keys/bundle/:user_id` → `200`

Fetch a pre-key bundle for the **most recently active** publishable device (any authenticated caller). Prefer multi-device list for fan-out.

```json
{
  "user_id": "<uuid>",
  "device_id": "<uuid>",
  "registration_id": 12345,
  "identity_key": "<base64>",
  "signed_pre_key": {
    "key_id": 1,
    "public_key": "<base64>",
    "signature": "<base64>"
  },
  "one_time_pre_key": {
    "key_id": 42,
    "public_key": "<base64>"
  }
}
```

- `one_time_pre_key` **omitted** if pool empty (not an error).
- If user has **no** device with identity+SPK → `404` + `KEYS_REQUIRED`.
- OTPK row deleted in the same transaction as the read when present.

#### `GET /keys/bundles/:user_id` → `200`

All publishable devices (identity + signed pre-key) for multi-device sealed send.

```json
{
  "user_id": "<uuid>",
  "bundles": [
    {
      "device_id": "<uuid>",
      "registration_id": 12345,
      "identity_key": "<base64>",
      "signed_pre_key": {
        "key_id": 1,
        "public_key": "<base64>",
        "signature": "<base64>"
      },
      "one_time_pre_key": {
        "key_id": 42,
        "public_key": "<base64>"
      }
    }
  ]
}
```

- Ordered by `last_seen_at DESC`, then `created_at DESC`.
- **One OTPK consumed per device** when that device’s pool is non-empty (omitted otherwise).
- Empty publishable set → `404` + `KEYS_REQUIRED` (same enumeration posture as single GET).
- Same rate limits as single bundle GET (`keys_ip` / `keys_user`).
- **Contact gate:** requester must be an accepted contact of the target (or self). Non-contacts receive `404` + `KEYS_REQUIRED` (same as missing keys).

#### `GET /keys/status` → `200`

Status for the **current device** (for refill logic).

```json
{
  "device_id": "<uuid>",
  "has_identity": true,
  "signed_pre_key_id": 1,
  "otpk_count": 87
}
```

`signed_pre_key_id` null / omitted if no SPK yet. Client refills when `otpk_count < 25`.

#### `POST /keys/otpk` → `204`

Replenish OTPKs only for current device (merge by `key_id`). Max **100** keys per request; pool cap **200**.

```json
{
  "one_time_pre_keys": [
    { "key_id": 101, "public_key": "<base64>" }
  ]
}
```

#### Key error codes

| Code | When |
| --- | --- |
| `VALIDATION_ERROR` | Missing fields, bad base64, wrong byte lengths, invalid `registration_id`/`key_id`, array &gt; 100 |
| `PREKEY_POOL_FULL` | Upload would exceed **200** OTPKs on the device |
| `KEYS_REQUIRED` | Target user missing or has no publishable bundle (GET) |
| `UNAUTHORIZED` | No/invalid bearer |
| `RATE_LIMITED` | Budget exceeded |

**Enumeration:** unknown `user_id` and “no keys” both return `404` + `KEYS_REQUIRED` (identical body).

### Milestone 3 — Contacts (locked)

All routes require Bearer auth.

No route here takes or returns a username (migration 029). A contact's name arrives only sealed (`sealed_name` on `GET /contacts`).

#### `GET /users/:user_id` → `200`

```json
{ "id": "<uuid>", "share_code": "<code>" }
```

- `share_code` only on the caller's own card (`routes::users::get_user`).
- `404` + `NOT_FOUND` if the user does not exist or was deleted.
- Still returns card if blocked (block only affects requests/messaging); optional harden later.
- Rate limit: 30/min per IP, shared with `GET /users/by-code/:code`.

#### `GET /users/by-code/:code` → `200`

The way to find an account (QR code, share link): `{ "id": "<uuid>", "share_code": "<code>" }`. The code is normalized first; a malformed or unknown code is `404 NOT_FOUND` (`routes::users::get_user_by_share_code`). There is no lookup by username: `GET /users/by-username/:u` was removed with migration 029.

#### `POST /users/me/share-code` → `200`

`{ "share_code": "<code>" }`, a new code; the old one stops resolving at once. Budget 10 per hour per user (`routes::users::rotate_share_code`).

#### `GET /users/me/contact-names` → `200`

The account's sealed contact-name book (table `contact_name_books`, migration 030; `routes::users::get_contact_names`): `{ "sealed": "<b64>", "version": 3 }`, or `{ "version": 0 }` before any device stored one. Opaque to the server.

#### `PUT /users/me/contact-names` → `200`

```json
{ "sealed": "<b64>", "version": 3 }
```

`version` is the one the book was built on (`0` for the first). The server replaces the book only if nobody wrote since and answers `{ "version": 4 }`; otherwise `409 VERSION_CONFLICT`, and the device reads the newer book, merges, and tries again. `400 VALIDATION_ERROR` for an empty `sealed` or one over 512 KiB (`routes::users::put_contact_names`).

#### `POST /contacts/requests` → `201` (or `200` if auto-accepted)

```json
{ "user_id": "<uuid>" }
```

Response:

```json
{
  "id": "<request-uuid>",
  "from_user_id": "<uuid>",
  "to_user_id": "<uuid>",
  "status": "pending",
  "created_at": "..."
}
```

If mutual auto-accept: `status` is `accepted` and contacts exist both ways.

Errors: `VALIDATION_ERROR` (self), `NOT_FOUND`, `FORBIDDEN` (blocked either way), `CONFLICT` / `ALREADY_EXISTS` if already contacts or pending outbound.

#### `GET /contacts/requests` → `200`

Query: `?box=incoming|outgoing` (default `incoming`), optional `status=pending` (default pending only).

```json
{
  "requests": [
    {
      "id": "<uuid>",
      "from_user_id": "<uuid>",
      "to_user_id": "<uuid>",
      "status": "pending",
      "created_at": "...",
      "user": { "id": "<peer-uuid>" }
    }
  ]
}
```

`status` filters by `pending` (default), `accepted`, `rejected` or `cancelled`; another value is `400 VALIDATION_ERROR`. `responded_at` appears once set (`routes::contacts::list_requests`).

#### `POST /contacts/requests/:id/accept` → `200`

Only `to_user`. Creates both contact edges; sets request `accepted`.

#### `POST /contacts/requests/:id/reject` → `200`

Only `to_user`. Sets `rejected`.

#### `POST /contacts/requests/:id/cancel` → `200`

Only `from_user`. Sets `cancelled`.

#### `GET /contacts` → `200`

```json
{
  "contacts": [
    { "user_id": "<uuid>", "created_at": "...", "sealed_name": "<sealed box>" }
  ]
}
```

`sealed_name` is the contact's username, sealed by them to this account; omitted until their app has published it. Deleted accounts are left out (`routes::contacts::list_contacts`).

#### `PUT /contacts/:user_id/sealed-name` → `204`

```json
{ "sealed": "<sealed box>" }
```

This account's username, sealed to that contact (table `contact_sealed_names`, migration 029; `routes::contacts::put_sealed_name`). Opaque to the server. `400 VALIDATION_ERROR` for oneself, an empty value or one over 2048 bytes; `404 NOT_FOUND` unless the two are contacts.

#### `DELETE /contacts/:user_id` → `204`

Remove both directed edges (unfriend) and the names the two sealed to each other. Does not create a block.

#### `POST /blocks` → `204`

```json
{ "user_id": "<uuid>" }
```

Block side effects as in schema section.

#### `DELETE /blocks/:user_id` → `204`

Unblock only.

#### `GET /blocks` → `200`

```json
{
  "blocks": [
    { "user_id": "<uuid>", "created_at": "..." }
  ]
}
```

#### Contact error codes

| Code | When |
| --- | --- |
| `VALIDATION_ERROR` | Self-target, bad body |
| `NOT_FOUND` | User or request not found / not yours |
| `FORBIDDEN` | Blocked either way; not allowed to accept others’ requests |
| `ALREADY_EXISTS` | Already contacts or pending request |
| `UNAUTHORIZED` | No bearer |
| `RATE_LIMITED` | Contact request budget |

### Milestone 4 — Messages (locked)

#### `POST /messages` → `201` (or `200` if idempotent replay)

```json
{
  "peer_user_id": "<uuid>",
  "client_message_id": "<uuid>",
  "content_type": "text",
  "ciphertext": "<base64>"
}
```

Success:

```json
{
  "id": "<uuid>",
  "conversation_id": "<uuid>",
  "sender_user_id": "<uuid>",
  "sender_device_id": "<uuid>",
  "client_message_id": "<uuid>",
  "content_type": "text",
  "ciphertext": "<base64>",
  "created_at": "..."
}
```

Errors: `FORBIDDEN` (not contacts / blocked), `VALIDATION_ERROR` (size, content_type, base64), `UNAUTHORIZED`, `MESSAGE_QUOTA_EXCEEDED` (413: the account's stored messages, this one included, would pass `MESSAGE_QUOTA_MIB`; nothing is stored, and an idempotent replay of a stored message is never refused).

#### `GET /messages` → `200`

Query: `peer_user_id` (required), `limit` (default 50, max 100), optional `before_created_at` + `before_id` cursor.

```json
{
  "conversation_id": "<uuid>|null",
  "messages": [ /* same fields as POST, newest or oldest first — **descending by created_at, id** */ ]
}
```

Empty conversation (no messages yet / no row) → `messages: []`, `conversation_id: null`.

#### `GET /conversations` → `200`

List conversations for me with peer card + last message preview metadata (optional thin):

```json
{
  "conversations": [
    {
      "id": "<uuid>",
      "peer": { "id": "<uuid>", "deleted": false },
      "created_at": "...",
      "last_message_at": "..."
    }
  ]
}
```

The peer card carries no name: `deleted` is true once the peer's account was deleted, and clients show it as "Deleted account" (`routes::conversations::list_conversations`).

#### `POST /messages/:id/delivered` → `204`

Marks `message_deliveries.delivered_at = now()` for **current device**. `404` if message not addressed to this user/device.

### Milestone 5 — Media (locked)

#### `POST /media/uploads` → `201`

```json
{
  "size_bytes": 12345,
  "content_type": "application/octet-stream"
}
```

`size_bytes` required, 1…2 GiB. The account's media, this upload included, must fit
`MEDIA_QUOTA_MIB` (default 20 GiB; `413 MEDIA_QUOTA_EXCEEDED` otherwise). Response:

```json
{
  "media_object_id": "<uuid>",
  "upload_url": "https://…",
  "object_key": "<user_id>/<media_object_id>",
  "expires_at": "…"
}
```

#### `POST /media/:id/download` → `200`

```json
{
  "download_url": "https://…",
  "expires_at": "…"
}
```

#### `POST /messages` extension

Optional field: `"media_object_id": "<uuid>"` required when `content_type` is `media`.

#### Media error codes

| Code | When |
| --- | --- |
| `VALIDATION_ERROR` | size/type |
| `FORBIDDEN` | not allowed to download / not owner of media |
| `NOT_FOUND` | media missing |
| `ALREADY_EXISTS` | media already linked to a message |
| `MEDIA_QUOTA_EXCEEDED` (413) | the account's media would pass `MEDIA_QUOTA_MIB` |
| `UPLOAD_IN_PROGRESS` (409) | a `PUT` to this media object is still streaming or publishing (also on `POST /messages` linking it; see `docs/file-sharing.md` "Upload lifecycle on the server") |
| `RATE_LIMITED` | more than 8 uploads of the account stream at once |

A `PUT` whose body sends nothing for 60 s ends with its scratch file; abandoned scratch files are
swept every 15 minutes once an hour old.

### Milestone 4b — WebSocket (locked)

#### `GET /api/v1/ws` → WebSocket upgrade

1. Client connects (no auth header required; optional).
2. Within **10 seconds**, client sends text JSON:
   ```json
   { "type": "auth", "token": "<session token>" }
   ```
   The Android app's background connection (a foreground service that keeps the socket open
   while the app is not on screen) adds `"background": true`. Such a socket gets every event, but
   until its app sends `focus:true` it makes its user neither online (no `presence.update`, no
   `last_seen_at` touch, not online in `GET /presence`) nor in front (its pushes still go out).
   After `focus:true` it counts like any socket; the next `focus:false` returns it to background
   accounting. Revocation and `DEVICE_REMOVED` close it like any socket.
3. Server validates token (same as Bearer), binds socket to `(user_id, device_id)` and the session, replies:
   ```json
   { "type": "auth.ok", "user_id": "<uuid>", "device_id": "<uuid>" }
   ```
4. On failure or timeout: close connection.
5. The socket lives only as long as its session. When the session is revoked (logout, a password change for the other sessions, device removal, account deletion, a new login on the same device), the server sends
   ```json
   { "type": "auth.error", "error": { "code": "UNAUTHORIZED", "message": "This session was signed out." } }
   ```
   (with code `DEVICE_REMOVED` and message "This device was removed from your account." when the device was removed, or message "This account was deleted." and `"reason": "account_deleted"` when the account was deleted; authenticating with such a token gets the same frame) and closes the socket, on every replica (Redis `shroud:sessions:revoked`). The socket also re-checks its session right after `auth.ok` and every 30 s, so a revocation its replica missed still closes it. Clients treat `auth.error` as final and do not reconnect with that token. A newer socket from the same device replaces the older one, which closes without a frame.
6. The server pings every 30 s and closes a socket 75 s after the last frame it heard (any frame, a pong too). A write the socket does not take within 10 s closes it as well: a full send buffer must not stall the loop. Browsers and URLSession answer pings on their own (the iOS app also pings every 25 s to notice a dead socket). A device whose socket closed counts as offline and gets pushes again; with Redis, a closing socket clears the device's online entry only while it is still the one that socket wrote.
7. Right after `auth.ok`, a call still ringing for the user reaches the new socket (see [Calls](#calls-m9)).
8. The client says when its app comes to the front or leaves it:
   ```json
   { "type": "focus", "focused": false, "background": true }
   ```
   A socket that never says counts as in front (older clients). A device whose socket says
   `focused: false` gets pushes again; it stays online (a browser tab in the background) unless
   it is a background socket. `background` is optional: `true` turns the socket into a background
   socket from now on (an Android app that leaves the screen and keeps its socket for the
   background connection), `false` into an ordinary one; absent leaves it as it is.

#### Server → client events

```json
{
  "type": "message.new",
  "message": { /* same fields as POST /messages response */ }
}
```

```json
{
  "type": "message.delivered",
  "message_id": "<uuid>",
  "device_id": "<uuid>",
  "delivered_at": "..."
}
```

#### Fan-out (in-process)

- Keep `HashMap<device_id, mpsc::Sender<Event>>` (or user→devices) behind `tokio::sync::RwLock` on `AppState`.
- On `POST /messages` success: notify all online devices of peer + sender except `sender_device_id`.
- On `POST /messages/:id/delivered`: notify online devices of the **message sender** (other devices / peer may care — notify **sender_user**’s online devices and peer’s other devices; minimum: notify **sender’s devices** so ticks update).
- **Recommended delivered notify:** all online devices of both conversation users except the device that just acked.

#### Not in 4b (partially lifted in m6)

- Redis pub/sub — optional when `REDIS_URL` set
- Typing / presence — **m6**
- Client→server after auth: **`typing`** / **`recording`** (m6); unknown types ignored

### Milestone 6 — Presence & read receipts (locked)

#### `GET /presence/:user_id` → `200`

```json
{
  "user_id": "<uuid>",
  "online": false,
  "last_seen_at": "2026-07-15T12:00:00Z"
}
```

- Self always allowed. Other users: **accepted contacts only** → else `403` + `FORBIDDEN`.
- Either side has `share_presence` off → `online: false`, `last_seen_at` omitted (migration 025).
- `online`: any live WebSocket for that user (local hub / Redis online set).
- `last_seen_at`: max `devices.last_seen_at` (omitted if null).

#### `POST /messages/:id/read` → `204`

- Caller must be a conversation participant and **not** the sender.
- Upserts `message_reads (message_id, user_id)`; idempotent.
- WS fan-out to conversation users except acking device:

```json
{
  "type": "message.read",
  "message_id": "<uuid>",
  "conversation_id": "<uuid>",
  "user_id": "<reader>",
  "device_id": "<device>",
  "read_at": "..."
}
```

#### `POST /messages/read` → `200`

```json
{
  "peer_user_id": "<uuid>",
  "up_to_message_id": "<uuid>"
}
```

Marks all messages **from** `peer_user_id` **to** the caller in that conversation with `(created_at, id) <=` the cursor message. Response:

```json
{ "marked": 2, "read_at": "..." }
```

WS `message.read` includes `up_to_message_id` + `marked` when bulk.

#### WebSocket client → server (after auth)

```json
{ "type": "typing", "peer_user_id": "<uuid>", "is_typing": true }
```

```json
{ "type": "recording", "peer_user_id": "<uuid>", "is_recording": true }
```

Server → peer only (contacts required):

```json
{
  "type": "typing",
  "user_id": "<sender>",
  "device_id": "<device>",
  "peer_user_id": "<uuid>",
  "is_typing": true
}
```

```json
{
  "type": "recording",
  "user_id": "<sender>",
  "device_id": "<device>",
  "peer_user_id": "<uuid>",
  "is_recording": true
}
```

#### WebSocket server → contacts (connect / full disconnect)

```json
{
  "type": "presence.update",
  "user_id": "<uuid>",
  "online": true,
  "last_seen_at": "..."
}
```

Offline fan-out only when the user has **no** remaining online devices. A background socket is
announced only when its app comes to the front (`online: true`) and leaves again or closes from
there (`online: false`); opening or closing it in the background announces nothing.

### Milestone 9 — Calls (locked)

#### Schema `calls`

| Column | Notes |
| --- | --- |
| `id` | UUID |
| `caller_user_id` / `caller_device_id` | Originator |
| `callee_user_id` / `callee_device_id` | Target; device set on accept |
| `modality` | `voice` \| `video` |
| `status` | `ringing` \| `active` \| `ended` \| `rejected` \| `busy` \| `missed` \| `cancelled` |
| `ended_reason` / timestamps | Minimal metadata only |

#### Routes

| Method | Path | Notes |
| --- | --- | --- |
| GET | `/calls/ice-servers` | Auth; STUN/TURN for WebRTC; 60/min per user (`429 RATE_LIMITED`) |
| POST | `/calls` | `{ peer_user_id, modality?, sdp_offer? }` → `201` ringing |
| GET | `/calls/:id` | Participant only |
| POST | `/calls/:id/accept` | Callee; `{ sdp_answer? }` |
| POST | `/calls/:id/reject` | Callee while ringing |
| POST | `/calls/:id/hangup` | Cancel / end |
| POST | `/calls/:id/signal` | `{ signal_type, payload }` relay to peer |

#### WebSocket events

- `call.ring`, `call.accepted`, `call.ended`, `call.signal`

Errors: `CALL_BUSY` (409) when peer or self already in ringing/active call; `FORBIDDEN` non-contacts.

### Milestone 8 — Push (locked)

#### `PUT /push/token` → `204`

```json
{ "token": "<apns device token>", "environment": "sandbox", "kind": "alert", "payload_key": "<base64, 32 bytes>" }
```

- `environment`: `sandbox` | `production` (selects APNs host at send time).
- `kind`: `alert` (default) | `voip` (PushKit). One token per device and kind; a token another
  device of this account held moves to this one, as does one held by a device nothing is pushed
  to any more (all its sessions ended). Another account's signed-in device keeps it, and this
  call fails `409 PUSH_TOKEN_IN_USE`: knowing a token must not move someone's notifications.
  Logout forgets the device's tokens, so switching accounts on one phone frees it. A `voip:`
  token prefix (older builds) still means `kind: voip`.
- `payload_key` (alerts, optional): the key the notification extension opens each push's ids
  and sender name with. Without one (an older build) the server sends the ids readable and leaves
  names out.
- `token`: hex, as APNs hands it out (stored lowercase).

#### `DELETE /push/token?kind=alert|voip` → `204`

No `kind`: both.

#### Alert push (server-internal)

For each device that should hear about an event ([Milestone 11](#milestone-11--notifications)):

1. An alert token → HTTP/2 POST `https://api[.sandbox].push.apple.com/3/device/{token}` with:
   - JWT bearer (`iss` = team, `kid` = key id, ES256, cached ~50m)
   - `apns-topic`, `apns-push-type: alert`, `apns-priority: 10`, `apns-expiration` now + 24 h (calls 90 s)
   - Body (the badge only when the device shows one, the sound per its setting):
     ```json
     {
       "aps": { "alert": { "body": "New message" }, "thread-id": "<keyed thread>",
                "mutable-content": 1, "category": "message", "sound": "default", "badge": 3 },
       "shroud": { "v": 2, "k": "message", "e": "<sealed ids>" }
     }
     ```
   - `k`: `message`, `reaction`, `contact_request`, `call`, `video_call`, `missed_call`,
     `call_ended`, `test`. Apple reads nothing else of ours.
   - `e` = base64(nonce ‖ AES-256-GCM(`payload_key`, JSON) ‖ tag), AAD `shroud-push-v2|<k>`.
     The JSON holds what applies of `c` (conversation), `p` (peer user), `m` (message), `call`
     (a call's id) and `n` (the sender's name; the server has none today). All in one seal, so
     none can be moved onto another push, and the AAD stops it passing as another kind. The
     notification service extension opens it, makes the name the title, files a chat's
     notification under the conversation id and puts the opened ids back in `userInfo`.
   - `thread-id`: for a message or reaction, the first 16 bytes of HMAC-SHA256(`payload_key`,
     `shroud-push-thread-v1|<conversation id>`) in lowercase hex, so the same chat has a
     different thread on every iPhone and Apple can't link the two people in it; `contacts` /
     `calls` / `test` otherwise. `apns-collapse-id` (a call's alerts, so "Missed call" replaces
     "Incoming call") is the same HMAC over `shroud-push-collapse-v1|<call id>`.
   - A device without a `payload_key` gets `{"v": 1, "k", "c", "p", "m", "call"}` in the clear,
     the conversation as `thread-id` and the call id as collapse id, and no name. The console's
     privacy checks count these devices.
2. Else a Web Push subscription → POST to its endpoint: RFC 8291 `aes128gcm` body, VAPID
   (RFC 8292) `Authorization: vapid t=…, k=…`, `TTL` 24 h (a test push 60 s), `Urgency`
   (reactions `normal`, else `high`), `Topic` = a per-subscription key of the thread
   (base64url of the first 24 bytes of HMAC-SHA256(subscription auth secret,
   `shroud-push-topic-v1:<id>`), 32 characters), so queued message pushes of one chat collapse
   while the push service never sees the conversation id and cannot link the two participants'
   devices (reactions get none: one must not replace an unseen message).
   The encrypted JSON:
   `{ "v": 1, "kind", "user", "tag", "silent", "conversation_id", "peer_user_id", "message_id", "call_id", "sender", "badge" }`
   — `user` is the receiving account (one browser can keep several; for any account but the one
   signed in there, the service worker shows only "New activity in another account"), `tag` is
   the conversation id, `<id>:reaction` for a reaction. The service worker writes the text.
   For an Android subscription (`client: "android"`, through its UnifiedPush distributor) the
   same JSON, plus: rings (`call` / `video_call`) and `call_ended` with `TTL` 60 s (the ring
   time) at `high`, the rings' and `missed_call`'s `Topic` keyed from the call id the same way (a
   "Missed call" replaces its queued ring; `call_ended` has none, so it never replaces one); and
   `read` (`{ "v": 1, "kind": "read", "user", "tag", "conversation_id", "badge"? }`, `normal`, `Topic`
   keyed from the conversation id like a message push) when the chat was read on another device.
3. Relay not configured → log only. A badge that could not be counted is left out, never sent as 0.

`BadDeviceToken` / `Unregistered` / `DeviceTokenNotForTopic` / `ExpiredToken` → delete token row;
Web Push `404` / `410` → delete the subscription.

### Milestone 7 — Deletes (locked)

#### `DELETE /messages/:id?scope=me|everyone` → `204`

- **me** (default): insert `message_hides` for caller if participant; no WS required (optional multi-device later).
- **everyone**: only **sender** may call; set `deleted_for_everyone_at`, set `ciphertext = NULL`, unlink media (`media_objects.message_id` null / message.media_object_id null). WS:

```json
{
  "type": "message.deleted",
  "message_id": "<uuid>",
  "conversation_id": "<uuid>",
  "scope": "everyone"
}
```

Fan-out: both conversation users' online devices.

#### Message response fields

Add optional:

- `deleted_for_everyone`: bool
- `ciphertext`: null when deleted for everyone

#### `DELETE /conversations/:peer?scope=me|everyone` → `200`

- **me** (default): my clear watermark moves to now. **everyone**: as well, the peer's watermark
  moves too when they set `allow_peer_chat_delete`; otherwise my messages become tombstones and my
  reactions are taken back. The contact stays. Budget: 30/min per user (`429` `RATE_LIMITED`).
- WS `conversation.deleted` (`conversation_id`, `user_id` me, `peer_user_id`, `scope`,
  `cleared_for_peer`) goes to my other devices on every call. The peer's devices get it only for
  `everyone`, when a chat existed and their copy changed (a message they still saw was cleared,
  or something of mine was tombstoned or taken back), and when neither of us has blocked the
  other.

#### `DELETE /auth/account` → `204`

- Authenticated; body `{ "password": "..." }` **required** (verified first; `401` when wrong).
- Every chat is deleted **for both**, as `DELETE /conversations/:peer?scope=everyone` does: all messages
  where `sender_user_id = me` become tombstones (ciphertext and media cleared, `deleted_for_everyone_at`
  set), my clear watermark moves to now, and a peer with `allow_peer_chat_delete` gets theirs moved too
  (their copy is gone; messages both have cleared past are deleted). Every other peer keeps the chat
  with their own messages; `GET /conversations` marks me `"deleted": true`, which clients show as "Deleted account".
- Reactions on my tombstoned messages and every reaction I left lose their ciphertext, each with a new
  `seq`, so a peer who keeps the chat catches up with the removals (`GET /conversations/:peer/reactions`);
  in a cleared copy they go with the purged messages. They no longer cascade away with the `users` row.
- The `users` row is **not** deleted: conversations, messages, media and calls reference it (and my
  devices) with `ON DELETE CASCADE`, so deleting it wiped each peer's side of the chat as well. It stays
  as a placeholder (migration 021): `username_hash`, `share_code` and `password_hash` NULL, `deleted_at` set.
  The name and code can be registered again; `GET /users/*` and contact requests answer `404`.
- Devices are revoked as by `DELETE /devices/:id` (sessions, keys, push tokens, Web Push subscriptions,
  notification settings, PIN guards, undelivered deliveries) and their names cleared; their open
  WebSockets close with `DEVICE_REMOVED` and `"reason": "account_deleted"`. The same reason is on
  the wake push and on `POST /auth/session-status`. A later request with a token of this account
  answers `401` with that reason. `DELETE /auth/account` itself is still `204`; if the account was
  already deleted, that `401` carries the reason too. Saved Messages, my uploads (rows and blobs), contacts, contact requests, blocks,
  hides, reaction seen marks, read markers, chat mutes (mine, and others' of me), the usernames sealed by or to me (`contact_sealed_names`) and my contact name book (`contact_name_books`) are deleted. Ringing or
  active calls end as if I hung up, then all my call rows are deleted.
- WS to peers after commit: `conversation.deleted` per chat (`user_id` me, `scope: "everyone"`,
  `cleared_for_peer`), `contact.removed` per contact, `call.ended` per call that was still live.
- `POST /messages` and `PUT /messages/:id/reaction` hold the caller's device row (`FOR SHARE`) until
  commit, so a send or reaction racing the deletion is either tombstoned or cleared with the rest, or
  refused with `401`.

### Milestone 10 — Reactions

Migration 020: `message_reactions(message_id, user_id, conversation_id, message_sender_id,
ciphertext NULL, seq, added_seq, updated_at)`, primary key `(message_id, user_id)`, indexes
`(conversation_id, seq)` (catch-up), `(user_id)` (account deletion finds the reactions to clear;
the users row stays, so they don't cascade) and the partial unseen index
`(conversation_id, message_sender_id, added_seq) WHERE ciphertext IS NOT NULL AND user_id <>
message_sender_id`; `conversation_reaction_seqs` (one change counter per conversation);
`reaction_reads(user_id, conversation_id, seen_seq)`. `message_sender_id` copies the message's
sender (it never changes). Every set, replace and remove takes the conversation's next `seq`; a
removal keeps the row with `ciphertext NULL`. No push, no `last_message_at` bump. Own budget
`REACTION_USER` (120/min).

**Why a counter row and not a sequence.** A write bumps the counter under its row lock in the same
transaction, so within a conversation `seq` order is commit order: a reader that sees N sees every
change up to N, and every later change gets a higher number. Global sequence values commit out of
order — a snapshot taken between two such commits would skip a change for good (a client's cursor
passes it; a page reconciled against it drops it).

**Lock order.** Everything that writes a chat's messages, reaction counter, reaction rows or
seen marks takes the conversation row first. Reaction writes: the conversation row
(`FOR KEY SHARE`, which sends' `last_message_at` updates don't block), the message row
(`FOR KEY SHARE`), the counter, reaction rows. Deleting a message for everyone: the conversation
row (`FOR KEY SHARE`), the message row (`FOR UPDATE`), the counter, reaction rows. Marking
reactions seen: the conversation row (`FOR KEY SHARE`), then its `reaction_reads` row. Deleting a
chat: the conversation row `FOR UPDATE`, which waits for all of the above and keeps them out while
it runs its own order (seen marks, counter, then the messages it purges). Deleting an account:
every chat of it `FOR UPDATE`, in id order, before its messages. A new reaction holds its device
row (`FOR SHARE`) before all of that, as a send does. So a reaction can't land on a message
deleted a moment earlier (the lock waits for the delete and re-reads the row), and none of these
deadlock with each other. Both deletes clear the deleted messages' reactions (a new `seq` each),
so no sealed reaction outlives its message; deleting an account also clears every reaction the
account left, and deleting a chat for both where the peer keeps it clears the deleter's
reactions on the peer's messages (nothing of theirs stays readable there).

#### `PUT /messages/:id/reaction` `{ "ciphertext": "<base64>", "base_seq": 41, "added": true }` → `200` reaction

- Caller must be a participant; the message must be one they can see — not deleted for everyone,
  deleted for them or before their chat clear (`404`, like an unknown or foreign message) — and not
  an annotation (`400`); outside Notes the peer must be an accepted, unblocked contact (`403`).
  Ciphertext 1–4096 bytes.
- `base_seq`: the `seq` of the caller's record the new set was built on, `0` when they had none or
  had taken it back (a removal matches `0` too). When the record has moved on — another of their
  devices wrote it — nothing is written and the answer is `409`
  `{ "error": { "code": "REACTION_CHANGED", … }, "current": <reaction> }`: the client merges its
  change onto `current` and retries from `current.seq`. Omitted: the write always wins.
- `added` (default true): the set has an emoji the base lacked. Only such a change is new for the
  message's author (see Unseen reactions); replacing a removal always counts.

#### `DELETE /messages/:id/reaction?base_seq=` → `200` reaction (ciphertext null) or `204` when there is none

- Participants only; allowed after the contact is gone and on messages the caller hid, so a
  reaction can always be taken back. With `base_seq`, a live record the caller did not build on is
  `409 REACTION_CHANGED` as for `PUT`.

Reaction body (also the WS payload's `reaction`):

```json
{ "message_id": "<uuid>", "user_id": "<uuid>", "ciphertext": "<base64>|null", "seq": 42, "updated_at": "…" }
```

WS, to the reactor's other devices and to the other participant's devices while they can see the
message (not after they hid it or cleared past it — catch-up masks those too). `message_sender_id`
is who wrote the message, so a client can tell a reaction to its own message without holding it;
`added` says whether the change is news for that person (false for removals):

```json
{ "type": "message.reaction", "conversation_id": "<uuid>", "message_sender_id": "<uuid>", "device_id": "<uuid>", "added": true, "reaction": { … } }
```

#### `GET /conversations/:peer_user_id/reactions?after_seq=&limit=` → `200`

`{ "reactions": [ … ], "next_seq": 57, "has_more": false }` — every change after `after_seq`, oldest
first, removals included; `limit` default 200, max 500. Rows for messages the caller cannot see
(deleted for everyone, deleted for me, before a chat clear) come back with a null ciphertext.

#### History

`GET /messages` adds `reactions` (live ones, oldest change first; omitted when empty) to each message,
and `reaction_seq`: the conversation's latest `seq`, read before the page. The page's reactions are
the full live set as of that value or later (an entry may carry a higher `seq`), so a client keeps
its own newer changes and drops older ones the page no longer lists; a client without a catch-up
cursor starts from it. Deleting for everyone clears the message's reactions (a new `seq` each, so
catch-up reports them).

#### Several reactions per person

A record's sealed `e` holds a person's whole set (oldest first); `PUT` replaces it, `DELETE`
removes it. How many one person may leave is a server setting, `REACTIONS_MAX_PER_USER` (default
5), handed to clients by `GET /config` → `{ "reactions": { "max_per_user": 5 } }`. The server can't
count sealed emoji, so clients enforce it when adding (a pick past the limit drops that person's
oldest); readers show what a record holds, deduplicated, up to their own cap of 20. The 4 KiB
ciphertext cap bounds what a modified client could store. Because one record is the whole set,
writes carry `base_seq`: two devices of one person changing it at once merge instead of the later
write dropping the earlier one's emoji.

#### Unseen reactions (the chat list's heart badge)

`GET /conversations` adds, per chat, `reaction_seq` (latest change, 0 when none) and
`unseen_reactions`: live reactions by the other participant to the caller's messages whose latest
added emoji (`added_seq`) is above the caller's `seen_seq` (deleted, hidden and cleared messages
excluded). A reaction that gains an emoji counts again; one that only loses one does not, and a
removed one stops counting. Clearing a chat marks everything in it seen. The count walks one range
of the partial unseen index per chat, so it costs what is unseen, not the chat's history.

`POST /conversations/:peer_user_id/reactions/seen` `{ "up_to_seq": 57 }` → `{ "seen_seq": 57 }` —
clamped to the latest `seq`, never moves backwards. When it moves, the caller's other devices get
`{ "type": "reactions.seen", "conversation_id", "peer_user_id", "seen_seq" }` so their badge clears.

### Milestone 11 — Notifications

A device with a live socket notifies its user itself; it can read the message. Pushes are for the
others, and carry ids and a kind (schema: [Milestone 11 — Notifications schema](#milestone-11--notifications-schema-migration-022);
wire format: [Alert push](#alert-push-server-internal)).

#### Who gets a push

- **Events:** a message (never to Saved Messages, never an annotation); an emoji **added** to one
  of the recipient's messages (removals don't push); a contact request; a ringing call; `POST /push/test`.
- **Devices:** the recipient's signed-in devices (a live session) with an alert token or a Web
  Push subscription and no live socket in front (a socket that said `focus:false`, or a
  background socket whose app is not in front, does not count). Their settings decide the rest: `enabled`, `reactions`,
  `contact_requests`; `show_sender` adds the name, `badge` the unread total
  (`badge_includes_muted` counts muted chats).
- **Mutes:** a muted chat pushes nothing for messages or reactions — to an iPhone that counts
  muted chats, a message still sends a badge-only push. Contact requests and calls ignore
  mutes.
- **Android** (a Web Push subscription with `client: "android"`): the app decides what to show,
  so beyond what a browser gets it is sent what a PushKit iPhone gets — `call` / `video_call`
  **even while it looks in front** (a phone the OS just froze still has its socket), and
  `call_ended` to every Android phone but the one that answered or ended the call, both at
  `Urgency: high` with `TTL` 60 s; `missed_call` as to browsers (not in front). After a chat was
  read on another device, an Android phone not in front gets `read` with the new unread total
  (`normal`; nothing is shown, the app closes that chat's notifications). Browsers get neither
  `call_ended` nor `read`: every push to them must show a notification.

#### `GET /notifications/settings` → `200`

```json
{ "enabled": true, "show_sender": true, "reactions": true, "contact_requests": true,
  "sound": "default", "badge": true, "badge_includes_muted": false }
```

The calling device's settings; the defaults when it never saved any.

#### `PUT /notifications/settings` → `200` settings

Any subset of the fields above, saved in one statement (two saves at once keep each other's
fields); returns what is stored. `sound`: `default`, `none`, or a sound the
app bundles (`^[a-z0-9_-]{1,32}$`, else `400`). The web client sends `default` or `none` (the
service worker cannot pick a sound).

#### `PUT /conversations/:peer_user_id/mute` `{ "seconds": 28800 }` → `200`

```json
{ "peer_user_id": "<uuid>", "mute": { "until": "2026-09-24T22:00:00Z" } }
```

`seconds` 60–31622400 (a year); `null` or omitted mutes until unmuted (`until: null`). Per account,
so every device goes quiet. `DELETE` → `204` unmutes. When a mute was set or removed, the
caller's other devices get
`{ "type": "conversation.mute", "peer_user_id", "mute": { "until" } | null }`, and their iPhones'
icon badges follow. `400` for Saved Messages, `404` for an unknown user. The clients offer a
mute once the chat exists: a mute shows in the chat list.

#### `POST /conversations/:peer_user_id/read` `{ "up_to_message_id": "<uuid>" }` → `200`

```json
{ "read_at": "...", "unread_count": 0, "receipts": 2 }
```

The caller looked at the chat. Moves their read marker (never backwards) to the message — omitted:
the newest — and sends the peer read receipts for what it covers while they are still a contact,
as `POST /messages/read` does. `POST /messages/:id/read` and `POST /messages/read` move the marker
too, and so does sending a message (a reply means the chat was read; only one that read
something unread is announced). When the marker moves, the caller's other devices get
`{ "type": "conversation.read", "conversation_id", "peer_user_id", "read_at", "unread_count" }`
(they drop the chat's badge and its delivered notifications), their iPhones without a socket
a badge-only push (`apns-priority: 5`, collapse id `badge`), and their Android phones not in
front a `read` Web Push (`{ "v": 1, "kind": "read", "tag", "conversation_id", "badge" }`,
`Urgency: normal`) so they close that chat's notifications. A mute change syncs iPhone badges
only.

#### `GET /conversations` additions

- `unread_count`: the peer's messages after the later of the read marker and the chat's clear —
  not annotations, not deleted for everyone, not hidden — capped at 999.
- `mute`: `{ "until": null | "<time>" }` while muted, else `null`.

#### `GET /push/web/key` → `200`

`{ "public_key": "<base64url uncompressed P-256 point>" }` — the `applicationServerKey` browsers
subscribe with. `404` when Web Push is unavailable.

#### `PUT /push/web/subscription` → `204`

```json
{ "endpoint": "https://fcm.googleapis.com/fcm/send/…", "keys": { "p256dh": "<base64url>", "auth": "<base64url>" } }
```

The browser's `PushSubscription.toJSON()`. The endpoint must be `https` on a known push service
(Google, Mozilla, Apple, Microsoft, plus `WEB_PUSH_ALLOWED_HOSTS`), never an IP address, a port
or credentials, else `400` — the server must not POST wherever a client points it. It is checked
and stored as the HTTP client parses it (a `\` ends a host there, as in browsers). `404` when
Web Push is unavailable. One per device. An endpoint this account's other device held moves
here, as does one a device with no live session held. A browser's endpoint is shared by every
account signed in on that browser, one row per device (migration `035`): the browser gets each
account's notifications, and its service worker shows those for an account that is not open as
a neutral line. A row only adds a recipient, encrypted with that row's keys, so registering
someone else's endpoint takes nothing from them. An Android app's endpoint stays one account's:
`409 PUSH_TOKEN_IN_USE` while another account's signed-in device holds it, in either direction
between an Android row and a browser row. `DELETE /push/web/subscription` → `204`.

#### `PUT /push/web/wake-subscription` → `204`

The same body and the same endpoint checks, browsers only. It registers the browser's endpoint
for one push only: the `device_removed` push that tells this device it was removed. A browser
can keep several accounts, and its endpoint carries one account's notifications. When another
account's signed-in device held it (`409` above, before browsers could share an endpoint), the
web client registered it here instead, so this account's removal still reaches the browser at
once. Newer clients share the endpoint itself, so new rows here are rare. Several devices may hold the same
endpoint here, because nothing else is ever sent to it. Someone who registers another browser's
endpoint can only send their own removal notice there, which that browser shows as a neutral
line and ignores. One per device (`web_push_wake_subscriptions`). Logout and removal delete it,
and a device's own subscription wins over it, so a removal pushes once.
`DELETE /push/web/wake-subscription` → `204`.

The Android app sends the endpoint its UnifiedPush distributor (ntfy, Sunup, …) handed it, its
own RFC 8291 keys, and `"client": "android"` (absent = `"browser"`, so browsers and older clients
are unchanged; anything else → `400` "client must be 'browser' or 'android'."). Its endpoint
passes the distributor policy instead of the browser list:

- `https` on port 443, a domain name, no credentials, on `ntfy.sh`, `up.conversations.im` or
  `push.services.mozilla.com` (Mozilla autopush, which Sunup uses), or a host suffix in
  `UNIFIEDPUSH_ALLOWED_HOSTS` (an operator's own ntfy);
- `https://fcm.googleapis.com/fcm/send/<token>`, the embedded FCM distributor's Web Push
  endpoint (the body is still RFC 8291; Google sees the delivery, not the message);
- with `UNIFIEDPUSH_PUBLIC_HOSTS=true`, any public name whose **every** resolved address is
  globally routable — checked at subscription and again at every send, and the push connects
  only to the addresses checked (the check is that HTTP client's resolver; it uses no proxy);
- **never any other Google host** (`android.googleapis.com`, `googleapis.com`, a subdomain of
  `fcm.googleapis.com`), whatever the settings say;
- `UNIFIEDPUSH_ALLOW_LOCAL_HTTP=true` (end-to-end tests only, logged as a warning at start,
  never in the compose files) also accepts `http://` to loopback (`localhost`, `127.0.0.1`,
  `[::1]`), e.g. a local ntfy reached through `adb reverse`.

Refused: `400 VALIDATION_ERROR` "This server doesn’t send to that UnifiedPush distributor." The
app shows it as such. The server sends exactly what it sends a browser — RFC 8291 ciphertext with
its VAPID `Authorization` — so the distributor sees ciphertext and timing only.

#### `POST /push/test` → `200`

```json
{ "channel": "apns", "status": "sent" }
```

A "Notifications are working" push to the calling device, socket or not. `channel`: `apns`, `web`
(a browser), `unifiedpush` (the Android app's distributor), or null when it registered for none. `status`: `sent`, `not_registered`, `not_configured` (this
server cannot reach that relay), `misconfigured` (the relay refused this server's key or topic —
`BadEnvironmentKeyInToken`, `InvalidProviderToken`, a VAPID 401/403 from a listed push service, …;
nothing on the device can fix it), `rejected` (the relay refused the token or subscription; it was
removed), `failed`; `detail` says why for the last three. A push service's answer in `detail` is
cut to 200 characters and escaped (printable ASCII as is, anything else as `\n`, `\u{1b}`); an
endpoint allowed only by `UNIFIEDPUSH_PUBLIC_HOSTS` is never quoted (`detail` is `HTTP 401`), and
its 401/403 is `failed`, not `misconfigured`: anyone can run such a host. Budget: 6 per minute
per device.

#### Sign-out and deletion

Logout, device removal, reusing a device at the cap, and account deletion drop the device's
tokens, subscription and settings. A device signed out by a password change keeps them until it
opens again, but gets no pushes meanwhile (only devices with a live session are pushed to). Account deletion also drops the user's read markers and mutes,
and other users' mutes of them.

### Client versions

#### `GET /client-version?platform=ios&version=1.2.0` → `200`

```json
{ "status": "update_available", "latest_version": "1.4.0", "update_url": "https://testflight.apple.com/join/…", "server_version": "0.1.0" }
```

No session needed, so the sign-in and lock screens can ask too; the route keeps nothing about the
caller, and the answer is `Cache-Control: no-store`. `platform` is `ios`, `android` or `web`. Apps
send their version (`CFBundleShortVersionString`, Android's `versionName`); a leading `v`, anything
after the leading numbers (`1.2.0-beta`) and parts past the fourth are ignored, and `1.2` equals
`1.2.0`. The iOS app compares only its marketing version, so a TestFlight build that should prompt
needs a higher `MARKETING_VERSION`, not just a new build number. `status`:

- `update_required` — older than `<PLATFORM>_MIN_VERSION`. The app blocks until it is updated.
- `update_available` — older than `<PLATFORM>_LATEST_VERSION`. The app offers the update once per
  version and launch; the user may dismiss it.
- `current` — otherwise, and whenever nothing is configured.

`latest_version` is the version to update to (the minimum when only that is set), or null.
`update_url` is the operator's `<PLATFORM>_UPDATE_URL`, or null: the prompt then has no Update
button. `server_version` is this server's release (the crate version); the apps show it on their About
page.

The web client sends its build id. `./deploy.sh` hashes what goes into the web image and bakes the
hash into the bundle (`VITE_WEB_BUILD`, also a `shroud-build` meta in `index.html`). Once the stack
is up it writes the hash to `.shroud-run/web-build`, which Compose mounts read-only into the API
(`WEB_BUILD_FILE`); the API reads it on each question, so a web-only deploy doesn't restart the
API. A tab whose id differs gets `update_available` with the deployed id and offers a reload once
`/index.html` carries that id. A reload always fetches the deployed bundle, so the web never gets
`update_required`. With no file yet, or a hand-run `docker compose`, tabs are always `current`.
`WEB_BUILD` instead sets one fixed id (hand-run setups); setting both stops startup.

Clients ask at start and when they come back to the foreground (at most every 10 minutes after an
answer; a failed request doesn't hold the next one back), and the web also every 30 minutes and on
each WebSocket reconnect. A failed request changes nothing. `400 VALIDATION_ERROR` for a missing or
unknown platform, or a missing version, one over 64 characters, or one without a number to compare
(a part over 4294967295 counts as none).

#### The minimum on every request

The minimum is enforced by the server too, not only by the apps' own check. Every app names itself
on every request in `X-Shroud-Client: <platform>/<version>` (`ios/1.1`, `android/0.2.0`,
`web/<build id>`). A browser can't set headers on a WebSocket, so the web client sends the same value
as the `client` query parameter on `/ws` and `/link-relay`; the header wins when both are there.

With no `<PLATFORM>_MIN_VERSION` set, nothing is checked. Once either is set, every route except
`/health*` and `/client-version` answers `426 UPDATE_REQUIRED` to:

- an iOS or Android app below its platform's minimum, or whose version has no number to compare;
- a request without the header, or with an unknown platform, on either platform whichever minimum
  is set. Every build that sends the header is newer than the ones a minimum is there to stop, so an
  unnamed request is one of those: iOS builds before 1.1, Android builds from before the header,
  and web tabs loaded before it (a reload fixes those).

A request carrying a token that no longer authenticates gets its `401` first (`UNAUTHORIZED`, or
`DEVICE_REMOVED` for a removed device), as without the gate, so an old build still learns it was
signed out or removed and wipes itself. Only a working session is told to update; the lookup runs
on refused requests only.

`GET /client-version` answers in kind: an iOS or Android check that names no version in the header
gets `update_required` whenever the API would refuse it, even if its own platform has no minimum.
So every build with the version check (iOS since 1.0 of 2026-10-04, every Android build) shows its
blocking "Update required" screen, and the newer ones also check at once when a request gets the
426; none of them signs out. Older iOS builds, which never ask, just see their requests fail. Web
tabs are only ever offered a reload. The header carries nothing the version check doesn't already
send.

426 is HTTP's protocol-upgrade status, borrowed here; the response has no `Upgrade` header, and
clients go by the `UPDATE_REQUIRED` code.

### Later routes (outline)

| Area | Routes |
| --- | --- |


---

## Configuration

| Variable | Purpose |
| --- | --- |
| `DATABASE_URL` | Postgres. Compose connects as `shroud_api`, a role that owns the API's tables and nothing more (`server/docker/api-role.sql`), never as the superuser |
| `DATABASE_POOL_MAX` | Pool size per instance |
| `REDIS_URL` | Optional; enables multi-replica WS fan-out, shared rate limits, presence |
| `TRUST_FORWARDED_HEADERS` | Honor `X-Real-IP` / right-most `X-Forwarded-For` for rate-limit keys, from a peer in `TRUSTED_PROXIES` or `TRUST_PROXY_NETWORKS` only (default false: the peer address) |
| `TRUSTED_PROXIES` | The proxies trusted for those headers: addresses, CIDR ranges or host names, comma- or space-separated (default none). A host name is looked up again every 2 s; Compose sets `web`. A name without a dot (a Compose service or container) counts only on loopback or an address on one of this container's networks, so a LAN host of that name, answered by the host's resolvers while the container is gone, is never trusted. A private or loopback address is trusted only when listed. Ignored while `TRUST_FORWARDED_HEADERS` is off |
| `TRUST_PROXY_NETWORKS` | Also trust every peer on the networks this container is attached to, read from `/proc/net/route` and `/proc/net/ipv6_route` (Linux only; default false). The npm overlay sets it, since NPM's address is not known in advance. Safe only where no port of this container is published |
| `REACTIONS_MAX_PER_USER` | Most emoji one person may leave on one message (default 5; outside 1–20 the server refuses to start); clients read it from `GET /config` |
| `MEDIA_QUOTA_MIB` | Most encrypted media one account may store, in MiB (default 20480 = 20 GiB; 0 = no limit) |
| `MESSAGE_QUOTA_MIB` | Most message ciphertext one account may have stored, in MiB (default 1024 = 1 GiB; 0 = no limit). Counts what the account sent and is still kept; reactions are not counted |
| `SESSION_IDLE_DAYS` | Days a session may go unused before the hourly job revokes it (default 90; 0 = never). A revoked session answers like a sign-out (`UNAUTHORIZED`); the device signs in again, and the iPhone and web clients clear their local data as they do on any sign-out |
| `IOS_LATEST_VERSION` / `ANDROID_LATEST_VERSION` | Newest released app version (`1.2.3`); older apps offer an update (`GET /client-version`) |
| `IOS_MIN_VERSION` / `ANDROID_MIN_VERSION` | Oldest app version still served; older apps block until updated, and the API answers them (and any request without `X-Shroud-Client`) with `426 UPDATE_REQUIRED`. Must not be newer than the latest |
| `IOS_UPDATE_URL` / `ANDROID_UPDATE_URL` | Link the update prompt opens (TestFlight / App Store, an APK page): https for iOS, http(s) for Android |
| `WEB_BUILD_FILE` | File holding the deployed web bundle's build id, re-read on each question; Compose points it at `.shroud-run/web-build`, which `./deploy.sh` writes after each deploy. Tabs from another build are offered a reload |
| `WEB_BUILD` | A fixed web build id instead of `WEB_BUILD_FILE` (not both) |
| `HOST` / `PORT` | Bind (default localhost:8080) |
| `OPERATOR_PORT` | Internal operator listener (default 8090). Bound only when `OPERATOR_TOKEN` is set, and never published by Compose. Must be a real port and must differ from `PORT`; otherwise the process refuses to start |
| `OPERATOR_HOST` | Address the operator listener binds (default `127.0.0.1`). Compose sets `shroud-api-operator`, the API's alias on `shroud-internal` only; the image's entrypoint resolves a name to its IPv4 address and stops if it resolves to none, so the console reaches the listener and `proxy-network` does not. The server itself takes only an IP address and refuses to start on anything else |
| `OPERATOR_TOKEN` | Bearer token for that listener (`Authorization: Bearer`). Empty or unset: the API does not bind `OPERATOR_PORT`. Whitespace-only counts as unset. A set token is used exactly as written, must not contain a line break, and must be 32 to 256 bytes (the listener has no attempt limit). The admin service uses the same value. Not logged |
| `RUN_MIGRATIONS` | Prefer single migrator when scaled |
| `MEDIA_DATA_DIR` | Local ciphertext blob directory; with Nebular, the older volume moved into it on start |
| `NEBULAR_URL` | Nebular base URL (bare origin, e.g. `http://nebular:9000`); unset = local directory |
| `NEBULAR_ACCESS_KEY_ID` / `NEBULAR_SECRET_ACCESS_KEY` | The API's SigV4 key (Nebular's `NOS_S3_ACCESS_KEY` / `NOS_S3_SECRET_KEY`); required with `NEBULAR_URL`, secret ≥ 16 chars |
| `NEBULAR_MEDIA_BUCKET` | Default `shroud-media` (S3 naming rules) |
| `NEBULAR_REGION` | Signature scope only; default `us-east-1` |
| `APNS_KEY_PATH` or `APNS_KEY_PEM` | PKCS#8 AuthKey `.p8` (path or inline PEM) |
| `APNS_KEY_ID` | Key ID from Apple developer |
| `APNS_TEAM_ID` | Apple Team ID (JWT `iss`) |
| `APNS_TOPIC` | App bundle id (`apns-topic`) |
| `WEB_PUSH_VAPID_PRIVATE_KEY` / `WEB_PUSH_VAPID_PUBLIC_KEY` | Optional, both or neither: your own VAPID key pair (base64url, `web-push generate-vapid-keys` format). Unset, the server generates one on first start and keeps it in `server_keys` (it retries every minute while that table is missing). A new key makes each browser subscribe again the next time it opens Shroud |
| `WEB_PUSH_SUBJECT` | VAPID `sub`: how push services reach the operator (`mailto:` or `https:`). Default: the `WEB_PUBLIC_URL` origin when it is https, else a placeholder |
| `WEB_PUSH_ALLOWED_HOSTS` | Extra push-service host suffixes, comma separated (Google, Mozilla, Apple and Microsoft are built in) |
| `UNIFIEDPUSH_ALLOWED_HOSTS` | Extra UnifiedPush server host suffixes for Android subscriptions, comma separated (`ntfy.sh`, `up.conversations.im` and Mozilla's autopush are built in; Google's hosts are refused whatever is listed) |
| `UNIFIEDPUSH_PUBLIC_HOSTS` | `true`: Android subscriptions may also point at any public https host whose every address is globally routable; pushes connect only to the addresses checked. Default `false` |
| `UNIFIEDPUSH_ALLOW_LOCAL_HTTP` | Tests only: `true` accepts `http://` to loopback for Android subscriptions (a local ntfy). Logged as a warning at start; never set it in production |
| `TURN_URLS` / `TURN_USERNAME` / `TURN_CREDENTIAL` | Optional TURN for ICE response |
| `ICE_SERVERS_JSON` | Full ICE server JSON array (overrides TURN_* defaults) |

---

## Known product risks

| Risk | Note |
| --- | --- |
| No password recovery | No live session ⇒ no server history access even with phrase. Document in UI; optional recovery codes later. |
| Indefinite retention | Storage growth; rely on user delete + account deletion + capacity planning. |
| Shareable UUIDs | Still require contact accept; rate-limit lookups and requests. |

---

## Still open

1. **Multi-replica media** — **done**: with `NEBULAR_URL` set, Nebular OS is the only media store, so every replica sees every blob (the earlier mirror never authenticated and stored nothing). Blobs from the old local volume are moved into Nebular on start. Orphan GC + download ACL are **done**.
2. **Multi-device key fetch for send** — **done** (`GET /keys/bundles/:user_id` returns all publishable devices with optional OTPK each; single-device `GET /keys/bundle/:user_id` kept).
3. **Redis rate-limit wiring** — **done** (auth, keys, contacts, media, WS, messages, calls, sensitive auth; Redis when configured).
4. **VoIP / CallKit push** — iOS registers PushKit tokens (`kind: voip`) and the client can send `apns-push-type: voip` (topic `<bundle>.voip`), but calls ring by alert push for now. A PushKit ring must be reported to CallKit and ended when the caller hangs up; that needs the hang-up to reach a locked iPhone without its socket first (a `call.ended` VoIP push).
5. **iOS polish** — **done** for media, voice, call UI/WebRTC/CallKit, presence, unread, multi-device self-box decrypt. Remaining: group chats, SFU, server-assist transcription.
6. **Double Ratchet** — **done** on client (envelope v3 default; identity X3DH-lite bootstrap; dual-initiator session reset; v1/v2 still openable).
7. **Envelope ciphertext encoding** — server stores opaque bytes; client uses JSON sealed / DR envelope inside Base64 ciphertext field.
8. **Observability** — **done** (lightweight Prometheus text at `GET /operator/metrics` on the operator listener, bearer `OPERATOR_TOKEN`; not on the public port: request counts, media puts/gets, store errors, legacy-volume reads and moves, calls). Full OpenTelemetry tracing still optional later.

---

## Related docs

- [architecture.md](./architecture.md) — system overview
- [thought-collection.md](../thought-collection.md) — calls, WebRTC, scaling notes
- [README.md](../README.md) — local run
