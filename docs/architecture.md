# Shroud architecture

High-level structure for the E2E encrypted messenger.

| Doc | Role |
| --- | --- |
| **[server-plan.md](./server-plan.md)** | Server decisions, milestones, locked Auth API |
| [thought-collection.md](../thought-collection.md) | Calls, WebRTC, Compose scaling notes |
| [file-sharing.md](./file-sharing.md) | Files: the `t:"file"` payload, SHRF1 blobs, supported types, name rules, warnings, UI |
| **[android-plan.md](./android-plan.md)** | Android client: open decisions and workstreams (design in `design/Android-App.quill`; foundation, sign-up and log-in in `android/`) |

## Components

```text
┌─────────────────┐     ciphertext envelopes + media refs     ┌─────────────────┐
│   iOS app       │  ───────────────────────────────────────► │  Rust server    │
│  Swift/SwiftUI  │  ◄─────────────────────────────────────── │  Axum           │
│  CryptoKit      │     delivery metadata only (no plaintext) │                 │
└────────┬────────┘                                           └────────┬────────┘
         │                       ┌─────────────────┐                   │
         │                       │  Web client     │  same-origin      │
         │                       │  Vite/React     │  /api/v1 via nginx│
         │                       │  WebCrypto      │ ──────────────────┤
         ▼                       └────────┬────────┘                   │
  Keychain / Secure Enclave               ▼              ┌─────────────┼─────────────┐
  (identity keys, encryption phrase   IndexedDB sealed   ▼             ▼             ▼
   — never on wire)                   + PIN / idle lock Postgres     Redis      Nebular OS
                                                      (durable)    (fan-out,    (ciphertext
                                                                    limits,       blobs)
                                                                    presence)
```

**coturn** (Compose profile) supplies TURN when P2P fails. Call media does not flow through the Rust API. App media ciphertext lives in **Nebular OS** when `NEBULAR_URL` is set (Compose sets it), so every API replica sees the same blobs; otherwise in files under `MEDIA_DATA_DIR`. Clients always use `/media/{id}/content`, where the API checks access and streams the bytes: clients never reach Nebular, and Nebular never sees a client address or token. The API talks to Nebular with a SigV4 access key. Nebular gives that key the `editor` role on the `shroud-media` bucket only, verifies each request's body hash before storing it, and refuses requests more than 15 minutes old. Deleted media is removed at once (`NOS_SOFT_DELETE_TTL_SECS=0`); the orphan GC retries a delete the store missed. New object keys are `media/{xx}/{media id}` and never name the uploader. Blobs earlier releases kept on the local volume are moved into Nebular on start (see `media_store`). Prometheus text metrics: `GET /operator/metrics` on the internal operator listener (bearer `OPERATOR_TOKEN`), never on the public port.

## Repository map

| Layer | Location | Responsibility |
| --- | --- | --- |
| Design | `design/iOS-App.quill`, `design/webclient.quill` | Screen specs, tokens, components |
| iOS UI | `ios/shroud/ShroudUI/` | Reusable SwiftUI components + `Theme` |
| iOS features | `ios/shroud/Features/` | Screens (MVVM), 1:1 with design |
| iOS services | `ios/shroud/Services/` | API client, crypto, persistence |
| Android | `android/` | Kotlin + Compose app; `core/` (API, crypto, storage), `ui/` (theme, components, screens) |
| iOS extension | `ios/ShroudNotificationService/`, `ios/ShroudShared/` | Notification service extension (names the sender of a push); code it shares with the app |
| Web | `web/` | Vite + React SPA; nginx same-origin `/api/v1` |
| API | `server/crates/shroud-server/` | HTTP `/api/v1`, WebSocket, auth, relay |
| Schema | `server/migrations/postgres/` | Forward-only sqlx migrations |
| Docs | `docs/` | Architecture, server plan, protocol notes |

## API contract

- Base path: `/api/v1`
- Errors: `{ "error": { "code": string, "message": string } }` (`AppError` / Swift `APIError`)
- Auth routes and bodies: [server-plan.md — Milestone 1](./server-plan.md#milestone-1--auth-locked)
- WebSocket events: [server-plan.md — WS events](./server-plan.md). `conversation.deleted`
  (`DELETE /conversations/:peer`) reaches the deleter's other devices, and the peer's devices
  only for `scope=everyone` when the peer's copy changed (the deleter's messages became
  tombstones or lost their reactions, or the peer's history was cleared) and neither has blocked
  the other. A stranger's delete, or one repeated with nothing left to change, stays with the
  deleter.

## Sealed plaintext shapes

The server only ever sees `content_type` (`text` / `media` / `annotation`) and an opaque
envelope. What the three clients (web, iOS, Android) agree on *inside* that envelope, and the code
on each that writes and reads it:

| Shape | Sealed plaintext | Written and read by |
| --- | --- | --- |
| Plain text | raw UTF-8, exactly as typed; current builds seal it as `{"t":"text","c":<body>,"to":<id>}` (below) | written raw by builds from before `to`; every client reads both: iOS `MessageTextPayload` (`MessageReplyReference.swift`), web `textWire` / `parseTextPayload` (`web/src/reply.ts`), Android `MessageTextPayload.kt` |
| Reply | `{"t":"text","c":<body>,"re":{"id","u","k","x"}}` | iOS `MessageReplyReference.swift`, web `web/src/reply.ts`, Android `MessageReplyReference.kt` + `MessageTextPayload.kt` |
| Text with link preview | `{"t":"text","c":<body>,"lp":{…}}` (plus `re` when it is also a reply) | iOS `MessageTextPayload`; web `sendText` (`web/src/messaging.ts`) via `textWire`, read by `parseTextPayload` (`web/src/reply.ts`); Android `MessageTextPayload.textWire` / `parse` |
| Link with a large preview image | `content_type = media`: `MediaMessagePayload` with `t:"link"`, `c` = the whole message text, `lp`, and the image as the encrypted blob | iOS `deliverLinkWithImage` (`MessagingController.swift`); web `sendLinkWithImage` (`web/src/messaging.ts`), read by `payloadLinkPreview` (`web/src/crypto/mediaPayload.ts`); Android `SendPipeline.deliverLinkWithImage`, read by `MediaMessagePayload.isLink` |
| Media | `MediaMessagePayload` JSON (`t`, `mime`, `k`, …), with the same `re` object when it is a reply | iOS `MediaModels.swift`, web `web/src/crypto/mediaPayload.ts`, Android `MediaMessagePayload.kt` |
| File | `MediaMessagePayload` with `t:"file"`, the cleaned name `n`, size `s` and the key of an SHRF1 blob; read before any MIME sniffing. Audio files add `d`, `ti`, `ar` and cover art (§11) | [file-sharing.md](./file-sharing.md) |
| Annotation | `{"t":"transcript","r":<message id>,"c":<text>}` | iOS `MessageAnnotation.swift`; web `shareTranscript` / `parseAnnotation` (`web/src/messaging.ts`); Android `AnnotationSender.kt`, read by `MessageAnnotation.parseTranscript` |
| Reaction (not a message: `PUT /messages/{id}/reaction`) | `{"t":"reaction","r":<message id>,"e":[<emoji>, …]}` (the person's whole set, oldest first), always a tagged v2 envelope | iOS `MessageReaction.swift`, web `reactionPayload` / `parseReaction` (`web/src/reactions.ts`), Android `MessageReactionPayload.kt` |
| Note data (`n`, Notes only) | Optional object under the key `"n"` inside the text and media envelopes, e.g. `{"t":"text","c":"hi","n":{…}}`. v1 writes none; readers ignore unknown sub-keys. Only `NoteCodec` reads it | iOS, Android and web `NoteCodec` (web: `web/src/notes/codec.ts`) |

Legacy to-dos: older clients sent a Notes to-do as a text note whose body starts with `[todo:0]` (open) or `[todo:1]` (done). Every client now shows such a note as plain text with exactly that 8-character marker removed; a local row stored with kind `todo` loads as kind text, text unchanged. Nothing on the server is rewritten.

`re` carries the quoted message's id (`id`), its author (`u`), its kind (`k`) and a ≤120-character
snippet (`x`) so a quote still reads when the original has aged out of the local window. Anything
that does not parse as one of these shapes is treated as plain text, which is what keeps old and
new builds interoperable in both directions.

**`content_type` is not authenticated.** The server sets it outside the seal and may change it, so a
client never trusts it to say what the plaintext is. It only picks how a plaintext that passed the
checks below is drawn.

**Sealed recipient (`to`, security audit M7 and C1).** The `self` box does not say whom it was for,
so new builds seal the recipient's user id (lowercase UUID; your own id in Notes) as `to` in the
text envelope (`{"t":"text","c":…,"to":…}`), the media payload and the annotation. On opening, and
again on every read of a cached plaintext, a client checks it against the chat's *expected
recipient*: the chat's peer for a message you sent, you for the peer's (you in Notes). The check
reads the plaintext only, never `content_type`:

1. Strip one leading UTF-8 BOM and surrounding whitespace, and parse the plaintext as JSON. If it
   is not a JSON object (raw text, broken JSON, an array), it names nobody: **accept**.
2. If `content_type` is neither `media` nor `annotation` (so `text`, or anything else) and the
   object is shaped like a media payload (`t` and `k` are both strings) or like an annotation
   (`t` is the string `"transcript"` and `r` is a string): **refuse** as misfiled, whatever `to`
   says. Shown as text, its raw JSON (caption, file name, media key, transcript) would be the
   bubble.
3. If the object has no `to`, or `to` is `null`, it names nobody (builds from before `to`):
   **accept**.
4. If `to` is a string that is the expected recipient's id (compared case-insensitively; web
   compares the strings, Android and iOS parse an exact UUID): **accept**. Anything else (another
   id, a number, an empty or padded string): **refuse**.

The rule applies to every object, envelope or not: a bare `{"to":…}` is checked like the
envelope. A refused message shows as "[Unable to decrypt]" ("Media" for a media label on web),
is never cached in that chat or acked, and leaves an entry cached for its real chat alone. Web
`sealedRecipient.ts`, Android `SealedRecipient.kt` and iOS `SealedRecipient.swift` implement this
rule and share the fixtures of their tests.

**Reactions** are not messages. Each user has at most one sealed record per message on the server
(`message_reactions`, migration 020) — their whole set of emoji — so the server learns who reacted
to which message and when, never the emoji. They are sealed as a v2 envelope (identity
boxes only, with the sender tag), not through the Double Ratchet: a reaction is overwritten in
place, so ratchet steps would be lost, and every device must be able to open it at any time. That
costs forward secrecy for the emoji only. A reader accepts only a *tagged* v2 box, from one of the
chat's two people: every build that writes reactions tags, so an untagged one could only be the
server's invention. `r` binds the record to its message — a reader drops a reaction whose `r` is
not the message it is attached to, which stops the server moving a genuine box onto another message.

`e` holds the person's set, oldest first. How many one person may leave is a server setting
(`REACTIONS_MAX_PER_USER`, default 5, handed out by `GET /config`); clients enforce it when adding
(a pick past it drops the oldest), since the server can't count sealed emoji. A reader keeps each
single emoji of at most 32 bytes once, up to 20, and ignores anything else. Each person's emoji
share one chip under the bubble. Clients keep the highest `seq` per (message, user) and catch up per
conversation with `GET /conversations/{peer}/reactions?after_seq=` (removals come back with a null
ciphertext). Because a record is the whole set, a write names the `seq` it was built on: when
another device of the same person wrote in between, the server answers `409` with the record as it
is now, and the client re-applies what it changed (the emoji it added and the ones it took back)
onto that set and tries again — neither device's pick is lost.

What reactions do not protect against: a removal is not sealed (it is the absence of a
ciphertext), so the server can hide a reaction, or put back an older genuine one for the same
message and user. It cannot invent one, change the emoji, or move one to another message. A
modified client can leave more emoji than the limit, up to the 4 KiB record cap; readers show at
most 20. Records are not padded (messages aren't either), so a record's size hints at how many
emoji it holds. The unseen-reaction badge is server metadata of the same kind as read receipts; to
keep a taken-back emoji from lighting it, a write also tells the server whether it added one.

`lp` is a link preview (`LinkPreview.swift` / `web/src/links.ts` / Android `LinkPreview.kt`): `u`
the page URL (http/https only), `n` site name, `ti` title, `d` description, `th` a ≤6 KB square JPEG for the small layout,
`w`/`h` the image size, `vd` a video page (play badge), `ab` drawn above the text instead of under
it. Only the **sender's** phone contacts the website (HTTPS only; no local names, IP literals,
or names that resolve to a private address; ephemeral session, head only; Android applies the
same rules in `LinkTargetRules.kt`) and seals the result;
recipients never load anything from the link.
A picture too big for the envelope goes out as the blob of a `t:"link"` media message — the server
cannot tell it from a photo, and a build without link support shows it as a photo with the text as
its caption. Links themselves are found on each device by the same rules (`LinkDetector.swift` /
`links.ts` / `LinkDetector.kt`, shared test vectors).

**The web client builds its previews through the link relay.** A browser cannot read other
websites (CORS, and the client's own CSP), and fetching a link *for* it would hand the server the
message's plaintext. So the browser speaks TLS itself — rustls compiled to WebAssembly
(`web/tls/`, loaded on first use) — and `GET /api/v1/link-relay` (a WebSocket, `link_relay.rs`)
only moves the encrypted bytes to port 443 of one public host. Like Signal's link-preview proxy,
the relay learns which host was contacted and nothing else: not the path, the headers, or the
page, none of which it can decrypt; it logs no host. The website in turn sees the server's
address, not the user's. The relay refuses IP literals, local names, and names that resolve to a
private address (the same rules the iOS fetcher applies), connects only to the addresses it
checked, caps bytes in both directions, and holds at most six pipes per account. The preview the
browser builds is sealed into the message exactly as the iPhone's is — recipients still never
contact the website.

### Sealed device names

`DeviceNameSeal.swift` / `web/src/crypto/deviceName.ts` / Android `DeviceNameSeal.kt` (golden
vectors shared by `DeviceNameSealTests`, `deviceName.selftest.ts` and `DeviceNameSealTest.kt`).
The server keeps a device's name only as `devices.sealed_name`, which it cannot open:

- key: HKDF-SHA256 of the phrase's `historyKey`, salt `shroud-v1`, info `shroud-device-name-v1`,
  32 bytes. Every device of the account derives it; nobody else can.
- associated data: `shroud-device-name-v1:` + the lowercase device id, so a stored name cannot be
  moved onto another device.
- plaintext: one kind byte (1 iPhone app, 2 iPad app, 3 web browser, 4 Android app, 0 other;
  `| 0x80` when a person typed the name), the UTF-8 name (at most 96 bytes, one line, no control or bidi
  characters), `0x80`, zeros to 128 bytes. Every name
  seals to the same 156 bytes (`nonce ‖ ciphertext ‖ tag`), so its length does not show.

The iPhone app asks nothing: it uses the phone's own name (the model, such as "iPhone 16 Pro",
while iOS hands out only the generic "iPhone") and seals it after each unlock when it has changed,
unless someone renamed it, which it then keeps. A browser asks in a dialog when the app opens after
a login or sign-up, and whenever it has no name its account can read ("Not now" keeps a guess such
as "Safari on iPhone"). The Android app asks nothing either: it seals the phone's own name
(`Settings.Global.DEVICE_NAME`, otherwise the manufacturer and model) with kind 4 after an unlock
when the sealed name has changed. A name someone typed is kept, except that a custom name an older
client saved with kind 0 is sealed again with kind 4. Settings → Devices renames any device
on iOS (`DevicesView.swift`), web (`web/src/components/settings/DevicesView.tsx`) and Android
(`DevicesModel.rename`, sealed by `DevicesController.rename`). Login and register carry no name; a
plaintext `device_name` from an older build is ignored.

## Message envelopes and sender authentication

`MessageCrypto.swift` / `web/src/crypto/messageCrypto.ts` + `sealedBox.ts`. The envelope is JSON
inside the server's opaque `ciphertext`:

| `v` | Contents | Sent by |
| --- | --- | --- |
| 1 | `ek`, `ct`: one box to the peer | nothing any more; refused (it never carried a sender tag) |
| 2 | `peer` box + `self` box | the higher `user_id` until a ratchet session exists |
| 3 | Double Ratchet `dh`/`n`/`pn`/`ct` + `peer` box + `self` box | everything else |

**Identity box.** `ek` = ephemeral X25519 key, key = HKDF(ECDH(ephemeral, recipient identity),
salt `shroud-v1`, info `shroud-msg-v1 ‖ ek ‖ sender IK ‖ recipient IK`), AES-GCM. That key uses no
secret of the sender's, so **anyone holding the two public identity keys — the server included —
can build a box that opens "from" the peer**. Builds before the sender tag had exactly that hole on
every v1/v2 message and on every v3 peer-box fallback (a junk ratchet body forces the fallback), and
on `self` boxes ("sent by me" on our other devices).

**Sender tag (`t`).** Every box now carries
`t = HMAC-SHA256(K, "shroud-box-tag-v1" ‖ ek ‖ ct)` with
`K = HKDF(ECDH(sender IK, recipient IK), salt "shroud-box-auth-v1", info "shroud-box-auth-v1" ‖ sender IK ‖ recipient IK)`.
Only the two identity private keys can compute the static ECDH, the ordered keys in the info stop
a box being reflected back to its sender, and `ek ‖ ct` fix the plaintext. It gives the sender
authentication of libsodium `crypto_box` (deniable in the same way: the recipient could tag too).
A box with a `t` that does not verify is refused; it is never read as untagged. The Double Ratchet
body needs no tag: its root is HKDF of the same identity ECDH.

**Why a tag and not a new `v`.** Builds before the tag throw on an unknown `v`, and nothing tells a
sender what its peer runs (the server is not involved). The tag is one extra JSON field those builds
ignore, so every build keeps reading every message. Separate `crypto_box`-style boxes next to the
old ones would have carried the plaintext four or five times and pushed media envelopes past the
server's 64 KiB cap. Folding the static ECDH into the box key as a `v:4` is possible later; it would
add nothing the tag does not already give.

**Untagged boxes are refused** (`openIdentityBox`): every v1 envelope, and every v2/v3 `peer` or
`self` box without a `t`, fails with `unauthenticatedSender` and shows as "Unable to decrypt". Only
the ratchet body of a v3 message opens without a tag. There is no transition policy left: the
per-sender watermarks (`shroud.boxauth.*` / `SenderTagStore`) and `legacyBoxCutoff` that let
untagged boxes through while older builds were around are gone; sign-out still deletes watermark
entries an earlier build left behind. The builds that cannot tag are stopped by the server's
minimum version instead (`IOS_MIN_VERSION`, see [server-plan.md](./server-plan.md#the-minimum-on-every-request)).

The cost: messages from before the tag (2026-09-23) read only from a device's plaintext cache. A
device that never opened them (a fresh sign-in, a new browser) shows them as "Unable to decrypt",
unless it reads them by ratchet.

What the tag does not cover:

- **Replays.** A genuine envelope re-sent under a new message id still verifies; tags bind the
  box, not the message id.
- **Key substitution.** The tag proves the key the directory returned. Safety numbers are what
  catch the server handing out the wrong identity key.

## Notifications

A device in the foreground notifies its user itself: it can read the message, so the open app
shows the sender and, if the user wants, the text (an in-app banner on iOS; a sound in a focused
web tab). The server pushes to every signed-in device that is not in front
(`push/mod.rs`) — including one whose socket is still open — and only ids and a kind. It has no
content to send.

- **Who gets a push.** Each of the recipient's signed-in devices with an APNs token or a Web
  Push subscription that is not in the foreground. A live socket counts as in front until the
  client sends `{type:"focus", focused:false}` (the iPhone does this when it backgrounds, the
  browser when the tab is hidden or unfocused). The server also pings every 30 s and closes a
  socket 75 s after the last frame it heard, and the iPhone closes its socket when it goes to
  the background (unless a call needs it). A device signed out by a password change gets none
  until it signs in again. Per-device settings (`device_notification_settings`: on/off, sender name, reactions,
  contact requests, sound, badge, whether muted chats count) decide the rest. A muted chat
  (`chat_mutes`, per account, for a while or until unmuted) pushes nothing — only a silent badge
  to an iPhone that counts muted chats; contact requests and calls ignore mutes. Saved
  Messages, annotations and taking an emoji back never push.
- **What a push says.** APNs: a fixed line per kind ("New message") as the body,
  `mutable-content`, and a `shroud` object with the kind and `e`: the ids (chat, sender, message,
  call) and the sender's name, AES-256-GCM sealed under a 32-byte key the iPhone generated and
  registered with its token (AAD `shroud-push-v2|kind`). A chat's `thread-id` and a call's
  collapse id are HMACs under the same key, different on every iPhone, so Apple sees the kind of
  push and nothing it could match between two people. The notification
  service extension opens `e` with the key from the app group's Keychain
  (`AfterFirstUnlockThisDeviceOnly`), makes the name the title and files the notification under
  the chat; without the key (before the first unlock) the push shows no name and stays sealed
  for the app. A sealed VoIP push in that window has no call id the app can read, so CallKit
  is told the call failed. The call id stays inside the seal: in the clear, Apple could link
  the two phones. The session and the call secret use the same Keychain class, so the phone
  could not finish the call before that first unlock anyway. An older build that registered
  no key still gets the ids in the clear. The key
  keeps ids and names from Apple, not from the server, which chose them. Web Push is RFC 8291 (`aes128gcm`) with VAPID (RFC 8292); the push
  service cannot read the payload, so the name travels inside it and the service worker
  (`web/public/sw.js`) writes the text.
- **Calls** ring iPhones through PushKit (`call` / `video_call`), even when the app is not in
  front, and a `call_ended` VoIP push stops CallKit when the ring ends. The Android app gets the
  same `call` / `video_call` and `call_ended` through UnifiedPush, in front or not (`notify_call`
  and `notify_call_ended` in `push/mod.rs`), and rings with a CallStyle notification and a
  self-managed Telecom call (`AndroidCallSystem.kt`); a push and the socket's `call.ring` for the
  same call ring once (`CallController.handleCallPush`). Older iPhones and
  browsers get an alert only while they are not in front. The server keeps the ring while the
  call rings, and hands it to a device that connects meanwhile, so opening the app from the
  notification lands on the ringing call.
- **Unread counts are server metadata** (`conversation_reads`, one read marker per user and chat,
  moved by reading and by replying). `GET /conversations` returns `unread_count` (capped at 999)
  and `mute`; pushes carry the total as the icon badge; reading on one device clears the others
  (`conversation.read`, plus badge-only pushes to iPhones without a socket). Like read receipts,
  the markers tell the server when a chat was read, never what it says.
- **Web Push endpoints** must be https on a known push service (`WEB_PUSH_ALLOWED_HOSTS` adds
  more), so a subscription cannot aim the server's requests at an arbitrary address. The
  Android app's endpoints (`client: "android"`, from the UnifiedPush distributor) pass their own
  policy instead: https on port 443 on a built-in UnifiedPush server (`ntfy.sh`,
  `up.conversations.im`, Mozilla's autopush), the embedded FCM distributor's
  `fcm.googleapis.com/fcm/send/` endpoint, or one the operator lists (`UNIFIEDPUSH_ALLOWED_HOSTS`);
  with `UNIFIEDPUSH_PUBLIC_HOSTS=true` any public name whose every address is globally routable,
  the push connecting only to the addresses checked. Other Google hosts are never accepted.
- **Android** links no Play Services SDK. The payload is RFC 8291 ciphertext
  (`PUT /push/web/subscription`, `client: "android"`); the phone decrypts it. On a phone with
  Play Services the embedded FCM distributor is the default: Google sees that a push was
  delivered and its size, not the message, and there is no permanent notification. A distributor
  the user installs (ntfy, or one they run) replaces it, including on that phone. With neither,
  an opt-in background connection (default off) is a `specialUse` foreground service that keeps
  the WebSocket open with `background: true` and shows a permanent notification, so contacts do
  not see the phone as online. With none of the three, nothing arrives until the app is open.
  If Play Services is absent and exactly one distributor is installed, the app registers it; if
  several are and none is the embedded distributor, it waits until one is chosen.
- **Sounds** are generated (`scripts/gen_notification_sounds.py`) and shared by the web, iOS and
  Android apps (`web/public/sounds/`, `ios/shroud/Resources/Sounds/`,
  `android/app/src/main/res/raw/`).

## Security invariants

1. Message plaintext exists **only on devices**, and **only in memory** while messaging is unlocked.
2. Private keys and the 12-word encryption phrase **never leave the device**.
3. Server stores ciphertext envelopes, encrypted media references, and minimal delivery metadata.
4. **Local at-rest:** chats, notes, media, and decrypt caches on disk are AES-256-GCM sealed with the BIP39-derived `historyKey` (HKDF `shroud-history-aes`). Files are excluded from backups. Without the history key, sealed blobs are unreadable.
5. **History key vault:** raw `historyKey` is **never** stored in the identity Keychain. It is AES-GCM wrapped under a device wrap key gated by **userPresence** (Face ID / Touch ID / passcode) via `HistoryKeyVault`. Phrase unlock re-derives and re-vaults the key. Backgrounding clears history key + decrypted threads from RAM.
6. Voice transcription is **on-device** for v1 (no server transcript APIs yet). On iOS and Android the engine is **Qwen3-ASR 0.6B**, run through sherpa-onnx 2.0.3 with ONNX Runtime (vendored in `android/vendor/sherpa-onnx` and `ios/Vendor/SherpaOnnx`, see each `VENDORED.md`); the web client still uses Whisper through transformers.js. The mobile model, about 1 GB, downloads once on first use from huggingface.co at a pinned revision, every file checked for size and SHA-256 before use, into a `qwen3-asr` directory that survives Log Out. Loaded, it needs roughly 1.5–1.9 GB of memory; the apps free it when the app locks and under memory pressure, and iOS also when the app goes to the background.
   How a note is transcribed: the audio is resampled to 16 kHz with a band-limited resampler (windowed sinc on Android and web, `AVAudioConverter` on iOS), a Silero voice-activity detector finds the speech, neighbouring speech is packed into stretches of at most 20 s cut at pauses, each stretch is decoded on its own, the model's prompt header is stripped, and the pieces are joined.
   Language: a pinned transcription language is told to the model when Qwen3-ASR supports it. On Automatic the model detects the language itself, per stretch, so the device languages and the chat's history no longer weigh the choice. Per-chat language stats are still sealed with the history key (`shroud-local-language-stats-v1` at `language-stats.sealed`) and still read, but Qwen3-ASR reports no probability, so they no longer learn from mobile transcriptions. Qwen3-ASR has no Ukrainian, Hebrew, Norwegian Bokmål, Catalan or Croatian; pinning one of them means the model detects.
   Whisper on mobile: WhisperKit (iOS) and whisper.cpp (Android) remain in the code and serve only as comparison models in the debug Developer screen. The web client's Whisper path keeps its own rules: Whisper detects the language once and the note is decoded in it; its probabilities are weighed by the device languages, region and the chat's history; only a note whose audio settled the language teaches that history.
   **Measuring.** `tools/transcription-eval/` (README there) runs the same decode pipeline on the Mac over a folder of voice notes with reference texts and scores the word error rate per language, so a change to the engine's tuning (`QwenDecodeSettings`, shared with the harness by symlink) or to its pure helpers is measured before it ships. Design: `docs/superpowers/specs/2026-12-01-transcription-eval-harness-design.md`.
   **Test transcription models (debug builds).** Debug builds of the iOS and Android apps have a Developer screen that runs another model on a voice note (Qwen3-ASR 0.6B or 1.7B on a second engine instance, or a Whisper model already on the phone) and shows the text, the time and the memory in a panel under the note. Test transcripts live in memory only: they are never shared, stored, or fed to the language history. The coordinator, the Developer screen, the menu item and the panel exist only in debug builds; a debug-only model slot keeps the app's model and a test model from being loaded at the same time. Detail and history: `docs/superpowers/specs/2026-11-30-qwen3-asr-test-engine-design.md`.

7. Contact requests and blocks are enforced on the server before full messaging.
8. Push payloads carry **ids and a kind only** — no content or keys. A sender's name goes only to a device that asks for it, sealed so the relay (Apple, or the browser's push service) cannot read it.
9. Sessions are **device-bound opaque tokens** with no time-based logout (revoke on logout / device remove / password change of other devices). Logout also forgets the device's push tokens, Web Push subscription and notification settings, so a logged-out device stops receiving the account's pushes.
10. Presence is visible only to **accepted contacts**.
11. Identity Keychain items use `WhenUnlockedThisDeviceOnly` (no backup restore; unavailable while device locked).
12. A message reads as coming from a contact only if its ratchet body decrypts or its identity box carries a verified **sender tag**; untagged boxes are refused.
13. **Nothing is stored in the clear unless the server needs to read it.** Device names, for one, are sealed to the account ([Sealed device names](#sealed-device-names)).

## Local development

Compose stack: **Postgres + Redis + Nebular OS + API + web**.

```bash
docker compose -f docker-compose.yml -f docker-compose.local.yml up -d --build   # from repo root
curl http://127.0.0.1:8080/api/v1/health/live   # process up
curl http://127.0.0.1:8080/api/v1/health/ready  # Postgres (+ Redis if configured)
curl http://127.0.0.1:8080/api/v1/health        # same as ready (compat)
```

Optional native API: `docker compose -f docker-compose.yml -f docker-compose.local.yml up -d postgres redis nebular` then `cd server && cargo run -p shroud-server`.

Open `ios/shroud.xcodeproj` — Debug API base URL `http://127.0.0.1:8080/api/v1`.

## Implementation milestones

Detail: [server-plan.md](./server-plan.md#implementation-milestones).

### Server

1. **Auth** — **done** (register/login, multi-device, opaque tokens, argon2id)  
2. **Key bundles** — **done** (per-device identity/SPK/OTPK, PUT/GET single + multi-device list, status, atomic consume)  
3. **Contacts** — **done** (UUID requests, mutual auto-accept, directed contacts, blocks)  
4. **Messages** — **done** (HTTP send/history; lazy conversations; delivery acks)  
4b. **WebSocket** — **done** (in-process fan-out; `message.new` + `message.delivered`)  
5. **Media** — **done** (API-proxied upload/download → message link; blobs in Nebular OS or a local directory; 2 GiB)  
6. **Presence / receipts** — **done** (typing / recording WS; online/last-seen contacts-only; read receipts)  
7. **Deletes** — **done** (for me / for everyone; account deletion deletes each chat for both and keeps a scrubbed placeholder user row)  
8. **Push** — **done** (token register; offline gate; live HTTP/2 APNs with .p8 JWT when configured)  
9. **Calls** — **done** (1:1 signaling ring/accept/reject/hangup/signal; ICE servers; coturn compose profile)  
10. **Reactions** — **done** (sealed per-user reaction sets, migration 020; catch-up by per-chat sequence; WS `message.reaction`, `reactions.seen`)  
11. **Notifications** — **done** (APNs alerts with a sealed sender name, Web Push with VAPID; per-device settings; chat mutes; server unread counts and badges; socket liveness by ping)

### iOS client

| Area | Status |
| --- | --- |
| Onboarding UI + server settings | **done** |
| Auth session (Keychain + `/auth/me` validate) | **done** |
| Encryption phrase (BIP39 generate/validate) | **done** |
| Identity keys + `PUT /keys/bundle` | **done** (CryptoKit X25519/Ed25519 + AES-GCM seal) |
| Session ≠ messaging unlock | **done** (phrase or Keychain identity restore) |
| Live contacts + chats | **done** (requests/list, conversations, sealed send/recv, WS) |
| Offline local cache | **done** — 90 days of peer chats + media on device; hydrate offline, merge online |
| Local at-rest encryption | **done** — AES-256-GCM under phrase-derived `historyKey`; no plaintext on disk |
| Local store layout | **done** — sealed `roster` + per-peer `threads/{id}.sealed` (not one monolithic blob) |
| MessagingLocalRepository | **done** — offline/disk/decrypt-cache separated from MessagingController |
| OutboundPending + ChatListFormatting | **done** — pure helpers for offline queue + list previews |
| MessageDecoder + Notes module | **done** — decrypt pipeline pulled out of the controller; Notes live in `Services/Notes/` (`NotesIdentity`, `NotesPolicy`, `NoteCodec`, `NotesSync`, `NotesIngest`, `NotesPresentation`) |
| History key vault | **done** — biometry/passcode wrap; no plain historyKey in identity Keychain; RAM wipe on background |
| Logout wipe | **done** — iOS and web clear every store the app uses (files, Keychain, defaults, HTTP cache, snapshots, notifications) behind a step-by-step overlay, then verify; identity keys go too, so signing in again takes the phrase. A browser keeps each account under its own storage names and media database ([web-account-storage-plan.md](./web-account-storage-plan.md)): logout, a removal and "Clear local cache" act on that one account, and another account kept in the browser for its phrase keeps its chats; the last account to leave empties the browser. The device-id anchor goes too; at the 5-device cap a login reuses the account's longest-idle device with no live session. Interrupted wipes finish on next launch. Server logout also drops the device's push token. |
| History pagination | **done** — a chat opens on its newest 40 messages; older `before_created_at`/`before_id` pages load in the background (up to ~300) and then as the reader scrolls up, within the 90-day window. Clients render only the newest rows and add older ones near the top |
| Notes multi-device | **done** — the self conversation (`peer_user_id = self`), excluded from the chat list; notes, new voice notes included, and their deletes reach your other devices live (`NotesSync`, `NotesIngest`). To-dos are gone |
| Notes to me | **done** — the self chat (`peer_user_id = self`, excluded from the chat list) on iOS, Android and web (SHRO-58), behind one `notes` module per client (web: `web/src/notes/`; iOS: `Services/Notes/`; Android: `core/notes/` — `NotesIdentity`, `NotesPolicy`, `NoteCodec`, `NotesSync`, `NotesIngest`, `NotesPresentation`). Text, replies, link previews, photos, videos, files and voice notes are sealed to yourself and reach your other devices, live (`NotesIngest`); a voice note recorded now syncs like other media, one stored on a device before stays there. Deleting a note deletes it on your other devices too (`message.deleted`, scope `me`); Delete All Notes clears the self conversation for you. No receipts, typing, presence, calls, mute, reactions, unread counts or delete for everyone (`NotesPolicy`). To-dos are removed; an older `[todo:0]` / `[todo:1]` note shows as plain text ([Sealed plaintext shapes](#sealed-plaintext-shapes)) |
| Photo media messages | **done** — E2E AES-GCM blobs + caption compose |
| Files | **done** — text, PDF, Word/Excel/PowerPoint, image and video files as they are, APKs; streamed SHRF1 blobs up to 2 GiB; warnings for APKs and macro-capable Office files ([file-sharing.md](./file-sharing.md)) |
| Voice messages | **done** — record/upload/play; on-device Whisper on iOS and web (pluggable engines) |
| Replies | **done** — swipe right on iOS and Android, left on the web (or the context menu) to quote; the quote is sealed **inside** the plaintext, never server metadata |
| Links & link previews | **done** — links are tappable (in-app browser), Telegram-style preview block; the sender builds the preview (the iPhone directly, the browser through the link relay) and seals it, recipients never contact the site; toggle in Privacy & Security |
| Calls UI / WebRTC | **done** — signaling + native WebRTC + CallKit; voice & video |
| Notifications | **done** — alert pushes named by the notification service extension; in-app banner, sound and haptic while in front; Settings → Notifications and Sounds (per-device toggles, sound picker, badge, muted chats, test notification); mute from the chat list or contact info; icon badge from server unread counts; a tap opens the chat. PushKit rings calls when the app is backgrounded or locked, and a `call_ended` VoIP push stops the ring |
| Sealed messaging v2 | **done** — dual-seal (peer + self) so sender devices can decrypt history |
| Sealed messaging (live) | **v3 Double Ratchet** (default) + self dual-seal; first message from non-initiator uses **v2** |
| Dual-initiator prevention | **done** — only lower `user_id` starts a new DR session; higher UUID sends v2 until session exists |
| Legacy v1/v2 open | v2 opens with a sender tag; v1 and untagged v2 are refused; `useRatchet: false` forces v2 |
| Sender tags | **done** — every identity box carries `t` (static identity ECDH → HMAC); untagged boxes refused outright; builds that can't tag blocked by the server's minimum version |
