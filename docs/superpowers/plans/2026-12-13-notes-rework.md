# Notes to me: rework and web support — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give the web client "Notes to me", rebuild Notes on iOS, Android and web as one module of
six small parts per client, sync voice notes and note deletes across devices, and remove to-dos.

**Architecture:** Notes stay the server's self conversation (`peer_user_id = own id`). Each client
gets a `notes` module — `NotesIdentity`, `NotesPolicy`, `NoteCodec`, `NotesSync`, `NotesIngest`,
`NotesPresentation` — that owns every notes-specific decision; the shared messaging pipeline is
called, not copied. The server's single change publishes `message.deleted` (scope `me`) to the
user's other devices when a note is deleted.

**Tech Stack:** Rust/axum/sqlx (server), React + TypeScript with `*.selftest.ts` (web), Swift/SwiftUI +
XCTest (iOS), Kotlin/Compose + JUnit (Android), Quill (design files).

**Spec:** `docs/superpowers/specs/2026-12-13-notes-rework-design.md`

## Global Constraints

- Work in a worktree off an up-to-date `dev` (`docs/agent-rules/worktrees-from-dev.md`); catch up
  with `dev`/`origin/dev` again before final tests and before merging back.
- Commit messages start with `TASK:`, `FIX:`, `BUGFIX:`, `DOCS:` or `CHORE:` (`.cursor/rules/git-commits.mdc`); no AI attribution.
- No database migration, no new API route. Sealing is unchanged: notes are sealed to your own
  identity key with `to` = own id.
- Local Notes key on every client: `00000000-0000-4000-8000-6e6f74657321` (the existing sentinel).
- Copy, identical on all clients: title `Notes to me`; header subtitle `Only you · end-to-end encrypted`;
  empty-state line `Personal notes, photos & files`; single-note delete button `Delete`;
  delete-all menu item `Delete All Notes`; delete-all confirmation title `Delete all notes?`.
- Note-only plaintext data lives under one optional key `"n"` (an object) inside the existing text
  and media envelopes. v1 writes no `"n"`. Only `NoteCodec` reads it.
- Legacy to-dos: a server text note whose body starts with `[todo:0]` or `[todo:1]` shows as plain
  text with exactly that 8-character marker removed. A local row stored with kind `todo` loads as
  kind text, text unchanged. Nothing on the server is rewritten.
- Notes policy (all `false` for Notes, all `true` for peer chats): `showsReceipts`, `sendsTyping`,
  `showsPresence`, `allowsCalls`, `allowsMute`, `allowsReactions`, `countsUnread`,
  `allowsDeleteForEveryone`, `prunedByRetention`.
- New voice notes recorded in Notes sync like other media. Voice notes already stored on a device
  are not uploaded.
- No deprecated APIs; Rust and Swift inline-documentation rules (`.cursor/rules/inline-documentation.mdc`);
  no panics outside tests (`rust-quality.mdc`).
- Design files only through Quill's MCP tools; never Pencil. Design work waits until the user has
  committed the `.quill` edits that are pending in the main checkout.

## Review Focus

1. **My own message to a brand-new peer from another device** (its chat not listed yet) must not be
   filed as a note: the sealed recipient is not me, so it is not a note → tested in Tasks 4, 9, 13.
2. **Switching web accounts** must not carry the remembered self-conversation id from one account
   into the next → tested in Task 2.
3. **Deleting a note that is still sending:** it disappears at once, and when the send later
   succeeds the note does not come back; the server copy is deleted → tested in Tasks 3, 8, 12.
4. **A `message.deleted` (scope `me`) for a note this device never had** is a no-op: no tombstone,
   no error, no extra refresh → tested in Tasks 4, 9, 13.
5. **A live note arriving while the Notes thread is open** (another device, or the echo of our own
   send) shows exactly once → tested in Tasks 4, 9, 13.

---

## Phase 1 — Server

### Task 1: Publish `message.deleted` when a note is deleted

**Files:**
- Modify: `server/crates/shroud-server/src/routes/messages.rs` (`delete_message` ~1270,
  `delete_for_me` ~1284, `hard_delete_notes_message` ~1336)
- Test: `server/crates/shroud-server/tests/api_ws.rs`, `server/crates/shroud-server/tests/api_conversations.rs`, `server/crates/shroud-server/tests/api_messages.rs`

**Interfaces:**
- Produces (wire, consumed by Tasks 4, 9, 13): realtime event
  `{"type":"message.deleted","message_id":<uuid>,"conversation_id":<uuid>,"scope":"me"}`, sent to
  the deleting user's devices except the deleting device, only for a note (self conversation).
  Delete-for-everyone keeps `"scope":"everyone"`; delete-for-me in a peer chat still sends nothing.

- [ ] **Step 1: Write the failing tests** in `api_ws.rs`, reusing `alice_on_two_devices`,
  `next_of_type`, `send_note`-style helpers (copy the helper pattern from `api_messages.rs:236` if
  it is not reachable):
  - `deleting_a_note_tells_only_my_other_devices`: phone sends a note to itself, phone deletes it with
    `scope=me`; laptop gets `message.deleted` with `message_id` = the note, `conversation_id` = the
    self conversation, `scope` = `"me"`; phone gets no `message.deleted` within 1 s.
  - `deleting_a_peer_message_for_me_sends_no_event`: phone hides Bob's message with `scope=me`;
    neither socket gets `message.deleted` within 1 s.
  - `a_new_note_reaches_my_other_device`: phone sends a note; laptop gets `message.new` whose
    `message.conversation_id` is the self conversation; phone does not.
  - In `api_conversations.rs`, unless an equivalent exists: `notes_are_never_listed_as_a_chat`
    (after sending a note, `GET /conversations` has no row whose peer is me).

- [ ] **Step 2: Run them to see the first two fail**

Run: `cd server && cargo test --test api_ws deleting_a_ -- --nocapture`
Expected: `deleting_a_note_tells_only_my_other_devices` FAILS (no event); the others pass.

- [ ] **Step 3: Implement**
  - `delete_message` passes `&auth` to `delete_for_me(state: &AppState, auth: &AuthContext, message_id: Uuid)`.
  - `DeleteTarget` also selects `m.conversation_id`.
  - `hard_delete_notes_message(state, auth: &AuthContext, message_id, conversation_id: Uuid, media_object_id)`
    publishes the event above after the commit with
    `state.realtime.publish_to_users([auth.user_id], Some(auth.device_id), &payload)`. A 404 path
    publishes nothing. Doc comment states who receives it and why (Human/Agent lines per rule).

- [ ] **Step 4: Run the server suite**

Run: `cd server && cargo test --workspace`
Expected: all pass (DB-backed tests need the local Postgres the suite already uses).

- [ ] **Step 5: Commit** — `TASK: Tell my other devices when I delete a note.`

---

## Phase 2 — Web

All web files are new under `web/src/notes/`. Selftests run with `cd web && npm test -- notes`.

### Task 2: Web notes core — identity, policy, codec, presentation

**Files:**
- Create: `web/src/notes/identity.ts`, `web/src/notes/policy.ts`, `web/src/notes/codec.ts`, `web/src/notes/presentation.ts`
- Create: `web/src/notes/identity.selftest.ts`, `web/src/notes/policy.selftest.ts`, `web/src/notes/codec.selftest.ts`
- Modify: `web/src/messaging.ts` (`forgetDecryptedState` calls `forgetSelfConversation`)
- Modify: `docs/architecture.md` (Sealed plaintext shapes: drop the to-do row, add the `n` row and the legacy rule)

**Interfaces — Produces:**
```ts
// identity.ts
export const NOTES_KEY = "00000000-0000-4000-8000-6e6f74657321";
export function isNotes(key: string): boolean;                      // case-insensitive
export function serverPeer(key: string, me: string): string;        // NOTES_KEY → me; else key; lowercased
export function storeKey(serverPeer: string, me: string): string;   // me → NOTES_KEY; else serverPeer; lowercased
export function rememberSelfConversation(conversationId: string): void;
export function knownSelfConversation(): string | null;
export function forgetSelfConversation(): void;
/** Candidate only: sender is me and the conversation is the remembered self one or not listed. */
export function maybeSelfConversation(
  dto: Pick<WireMessage, "conversation_id" | "sender_user_id">, me: string, listedConversationIds: string[],
): boolean;
// policy.ts
export type ChatPolicy = { showsReceipts: boolean; sendsTyping: boolean; showsPresence: boolean;
  allowsCalls: boolean; allowsMute: boolean; allowsReactions: boolean; countsUnread: boolean;
  allowsDeleteForEveryone: boolean; prunedByRetention: boolean };
export const PEER_POLICY: ChatPolicy;   // all true
export const NOTES_POLICY: ChatPolicy;  // all false
export function policyFor(key: string): ChatPolicy;
// codec.ts
export function stripLegacyTodo(text: string): string;
export function noteData(plaintext: string): Record<string, unknown> | null; // the "n" object, else null
export function fromServer(msg: ChatMessage): ChatMessage;  // text kind: strip legacy marker; others unchanged
// presentation.ts
export const NOTES_TITLE = "Notes to me";
export const NOTES_SUBTITLE = "Only you · end-to-end encrypted";
export const NOTES_EMPTY_LINE = "Personal notes, photos & files";
export function notesListSubtitle(preview: string): string;  // preview or NOTES_EMPTY_LINE when blank
```

- [ ] **Step 1: Write the failing selftests**
  - identity: `serverPeer(NOTES_KEY, ME) === ME`; `serverPeer(PEER, ME) === PEER`; `storeKey(ME, ME) === NOTES_KEY`;
    upper-case inputs map the same; after `rememberSelfConversation(C)`, `maybeSelfConversation({conversation_id: C, sender_user_id: ME}, ME, [C])` is true;
    a peer's message (`sender_user_id: PEER`) is false; my message in a listed peer conversation is false;
    my message in an unlisted conversation is true; after `forgetSelfConversation()` `knownSelfConversation() === null`;
    after `forgetDecryptedState()` (from `messaging.ts`) `knownSelfConversation() === null` (Review Focus 2).
  - policy: `policyFor(NOTES_KEY)` deep-equals `NOTES_POLICY`, every field false; `policyFor(PEER)` every field true.
  - codec: `stripLegacyTodo("[todo:0]Buy milk") === "Buy milk"`; `"[todo:1]Done"` → `"Done"`;
    `"[todo:2]x"` and `"Buy [todo:0]"` unchanged; `fromServer` on a text message `"[todo:1]x"` returns text `"x"`, kind `"text"`;
    `noteData('{"t":"text","c":"hi","n":{"pin":true}}')` deep-equals `{pin:true}`;
    `noteData('{"t":"text","c":"hi"}') === null`; `noteData("plain") === null`;
    `parseTextPayload('{"t":"text","c":"hi","n":{"x":1}}')` still yields body `"hi"` (unknown `n` ignored).
  - presentation: `notesListSubtitle("") === "Personal notes, photos & files"`; `notesListSubtitle("Photo") === "Photo"`.

- [ ] **Step 2: Run** `cd web && npm test -- notes` → FAIL (modules missing).
- [ ] **Step 3: Implement the four modules and the `forgetDecryptedState` hook.** Module state for the
  remembered id is a single `let`; no storage.
- [ ] **Step 4: Run** `cd web && npm test -- notes && npm run typecheck` → PASS.
- [ ] **Step 5: Update `docs/architecture.md`** sealed-shapes table: replace the "Notes to-do" row with
  "Note data (`n`, Notes only)" — optional object inside the text/media envelope, v1 writes none,
  readers ignore unknown sub-keys, owned by `NoteCodec` on each client — and a sentence on the
  legacy `[todo:0|1]` rule.
- [ ] **Step 6: Commit** — `TASK: Add the web notes core: identity, policy, codec and presentation.`

### Task 3: Web NotesSync and the delete-conversation API call

**Files:**
- Create: `web/src/notes/sync.ts`, `web/src/notes/sync.selftest.ts`
- Modify: `web/src/api/client.ts` (add `deleteConversation`)

**Interfaces:**
- Consumes: Task 2 (`serverPeer`, `rememberSelfConversation`, `fromServer`); `loadHistoryPage`,
  `sendText`, `sendImage`, `sendVideo`, `sendFile`, `sendVoice`, `sendLinkWithImage`,
  `forgetMessageLocally`, `api.deleteMessage` from existing modules.
- Produces:
```ts
// api/client.ts
deleteConversation: (token: string, peerUserId: string, scope: "me" | "everyone") => Promise<unknown>;
// sync.ts
export async function loadNotesPage(token: string, me: string, material: IdentityMaterial,
  before?: HistoryCursor | null): Promise<HistoryPage>;   // loadHistoryPage(serverPeer), fromServer on each, remembers conversation_id
export function notesSendTarget(me: string): string;     // the peerUserId to pass to every send* helper (= me)
export function adoptSent(sent: ChatMessage, wire: { conversationId?: string } | null): ChatMessage; // fromServer + remember id
export async function deleteNote(token: string, messageId: string, opts: { pending: boolean }): Promise<void>;
export async function deleteAllNotes(token: string, me: string): Promise<void>; // DELETE /conversations/{me}?scope=me
export function markDeletedWhileSending(optimisticId: string): void;
export function wasDeletedWhileSending(optimisticId: string): boolean;
```

- [ ] **Step 1: Write failing selftests** with the API stubbed the way `messaging.sender.selftest.ts` does:
  - `loadNotesPage` calls `listMessages` with peer = me, returns text `"x"` for a stored `"[todo:0]x"`,
    and afterwards `knownSelfConversation()` equals the page's `conversation_id`.
  - `deleteNote(..., {pending:false})` calls `deleteMessage(token, id, "me")`; with `{pending:true}` it
    makes no API call.
  - `deleteAllNotes` issues `DELETE /conversations/<me>?scope=me`.
  - Review Focus 3: after `markDeletedWhileSending(OPT)`, `wasDeletedWhileSending(OPT)` is true; the UI
    code path (Task 5) then calls `deleteNote(realId, {pending:false})` instead of showing it.
- [ ] **Step 2: Run** `cd web && npm test -- notes/sync` → FAIL.
- [ ] **Step 3: Implement** `sync.ts` and `api.deleteConversation` (match the server route
  `DELETE /api/v1/conversations/{peer_user_id}?scope=` and its JSON response in `routes/conversations.rs`).
- [ ] **Step 4: Run** `cd web && npm test -- notes && npm run typecheck` → PASS.
- [ ] **Step 5: Commit** — `TASK: Load, send and delete web notes through one sync module.`

### Task 4: Web NotesIngest

**Files:**
- Create: `web/src/notes/ingest.ts`, `web/src/notes/ingest.selftest.ts`

**Interfaces:**
- Consumes: Task 2 (`maybeSelfConversation`, `knownSelfConversation`, `rememberSelfConversation`, `fromServer`, `NOTES_KEY`), `ingestIncoming` from `messaging.ts`.
- Produces:
```ts
export type NotesEvent =
  | { kind: "note"; message: ChatMessage }   // file under NOTES_KEY
  | { kind: "removed"; messageId: string }   // drop completely, no tombstone
  | { kind: "cleared" }                      // all notes gone
  | { kind: "notNotes" };                    // let the existing handler run
export async function routeNewMessage(dto: WireMessage, me: string, listedConversationIds: string[],
  token: string, material: IdentityMaterial): Promise<NotesEvent>;
export function routeDeleted(raw: { message_id?: unknown; conversation_id?: unknown; scope?: unknown },
  heldNoteIds: ReadonlySet<string>): NotesEvent;
export function routeConversationDeleted(raw: { user_id?: unknown; peer_user_id?: unknown }, me: string): NotesEvent;
```
  `routeNewMessage`: when `maybeSelfConversation` is false → `notNotes`. Otherwise decode with
  `ingestIncoming(dto, me, me, …)`; a decode refused for recipient mismatch → `notNotes` (Review
  Focus 1); success → remember the conversation id, return `note` with `fromServer(message)`.
  `routeDeleted`: `scope === "me"` and the id is in `heldNoteIds` → `removed`; scope `me` and unknown → `removed`
  is still returned but the caller's removal is a no-op; any other scope → `notNotes`.
  `routeConversationDeleted`: `user_id === peer_user_id === me` → `cleared`; else `notNotes`.

- [ ] **Step 1: Write failing selftests** (stub decode via the sealed fixtures used in `messaging.recipient.selftest.ts`):
  - my note in the remembered self conversation → `note`, text with legacy marker stripped.
  - my message sealed `to` a new peer in an unlisted conversation → `notNotes` (Review Focus 1).
  - a peer's message → `notNotes`.
  - `routeDeleted({message_id: X, scope: "me"}, new Set())` → `{kind:"removed", messageId: X}`;
    `scope: "everyone"` → `notNotes` (Review Focus 4: the caller removing an id it does not hold changes nothing).
  - `routeConversationDeleted({user_id: ME, peer_user_id: ME}, ME)` → `cleared`.
- [ ] **Step 2: Run** `cd web && npm test -- notes/ingest` → FAIL.
- [ ] **Step 3: Implement** `ingest.ts`.
- [ ] **Step 4: Run** `cd web && npm test -- notes && npm run typecheck` → PASS.
- [ ] **Step 5: Commit** — `TASK: Route live note events on the web.`

### Task 5: Web Notes UI

**Files:**
- Modify: `web/src/screens/AppShell.tsx` (chat list ~1786, thread load ~1243/1298/1387, sends,
  realtime ~1534/1591/1697, gates ~935-947 and ~2709, delete ~2601-2660)
- Modify: `web/src/components/ChatList.tsx`, `web/src/components/Thread.tsx`, `web/src/components/MessageMenu.tsx`, `web/src/components/ChatMenu.tsx` (or where the header menu lives)
- Modify: `docs/web-client.md`, `docs/architecture.md` (status rows; SHRO-58 done)
- Test: `web/src/notes/ui.selftest.ts` for any pure helper extracted from AppShell

**Interfaces:**
- Consumes: Tasks 2–4.
- Produces: user-visible Notes on the web.

- [ ] **Step 1: Write failing selftests** for the pure helpers you extract (keep AppShell thin):
  - `notesEntry(me, previewRev)` returns `{ id: NOTES_KEY, username: "Notes to me", subtitle: notesListSubtitle(previewLine(me, me)) }` and is always first in the list, also with an empty conversation list.
  - With a search query that matches neither title nor preview, the Notes entry is filtered out like any row.
- [ ] **Step 2: Run** `cd web && npm test -- notes/ui` → FAIL.
- [ ] **Step 3: Implement**
  - List: prepend the Notes entry (bookmark avatar as iOS uses, no presence, no unread, no mute).
  - Thread: when `isNotes(selected.id)`, load with `loadNotesPage`, send every kind with
    `notesSendTarget(me)` as `peerUserId` and pass each result through `adoptSent`; if
    `wasDeletedWhileSending(optimisticId)`, call `deleteNote(realId, {pending:false})` and do not insert.
    Voice recording is enabled in Notes and uses `sendVoice` with the same target.
  - Every existing gate on typing, recording, presence, receipts, read markers, mute, calls,
    reactions and delete-for-everyone reads `policyFor(selected.id)` instead of a peer check.
  - Header: bookmark avatar, `NOTES_TITLE`, `NOTES_SUBTITLE`, one menu with `Delete All Notes` →
    confirmation `Delete all notes?` → `deleteAllNotes`, then clear the thread and preview.
  - Single delete: the menu's `localOnly` variant with button `Delete` → `deleteNote`.
  - Realtime: call `routeNewMessage` / `routeDeleted` / `routeConversationDeleted` first; act on
    `note` (merge into the open Notes thread by id — Review Focus 5 — and bump the preview),
    `removed` (drop from thread and preview, `forgetMessageLocally`), `cleared`; fall through on `notNotes`.
  - Docs: `web-client.md` and `architecture.md` mark web Notes done, voice notes synced, to-dos removed.
- [ ] **Step 4: Run** `cd web && npm test && npm run typecheck && npm run build` → PASS.
- [ ] **Step 5: Manual check** with `npm run dev` against the local stack: create a note on web, see it
  on a second signed-in browser profile live; delete it, see it vanish there; Delete All Notes.
- [ ] **Step 6: Commit** — `TASK: Add Notes to me to the web client.`

---

## Phase 3 — iOS

New files go in `ios/shroud/Services/Notes/` (synchronized group, no project edits). Tests in
`ios/shroudTests/Notes/`. Test command:
`cd ios && xcodebuild test -project shroud.xcodeproj -scheme shroud -destination 'platform=iOS Simulator,name=iPhone 17,OS=27.1' -only-testing:shroudTests/<Class> | tail -40`

### Task 6: iOS notes core — identity, policy, codec, presentation

**Files:**
- Create: `ios/shroud/Services/Notes/NotesIdentity.swift`, `NotesPolicy.swift`, `NoteCodec.swift`, `NotesPresentation.swift`
- Create: `ios/shroudTests/Notes/NotesIdentityTests.swift`, `NotesPolicyTests.swift`, `NoteCodecTests.swift`
- Modify: `ios/shroud/Services/Messaging/LocalMessageStore.swift:15` (sentinel now comes from `NotesIdentity.storeKey`)

**Interfaces — Produces:**
```swift
enum NotesIdentity {
    static let storeKey: UUID                       // the sentinel
    static func isNotes(_ key: UUID) -> Bool
    static func serverPeer(forStoreKey key: UUID, me: UUID) -> UUID
    static func storeKey(forServerPeer peer: UUID, me: UUID) -> UUID
}
@MainActor final class SelfConversationTracker {
    func remember(_ conversationID: UUID)
    var known: UUID? { get }
    func forget()
    func maybeSelfConversation(conversationID: UUID, senderID: UUID, me: UUID, listed: Set<UUID>) -> Bool
}
struct ChatPolicy: Equatable { let showsReceipts, sendsTyping, showsPresence, allowsCalls, allowsMute,
    allowsReactions, countsUnread, allowsDeleteForEveryone, prunedByRetention: Bool
    static let peer: ChatPolicy; static let notes: ChatPolicy }
enum NotesPolicy { static func policy(for key: UUID) -> ChatPolicy }
enum NoteCodec {
    static func stripLegacyTodo(_ text: String) -> String
    static func noteData(fromPlaintext plaintext: String) -> [String: Any]?
    /// Re-keys under storeKey, isMine, receipt .sent, strips the legacy marker on text.
    static func fromServer(_ message: MessagingController.ChatMessage) -> MessagingController.ChatMessage
}
enum NotesPresentation {
    static let title = "Notes to me"
    static let subtitle = "Only you · end-to-end encrypted"
    static let emptyLine = "Personal notes, photos & files"
}
```

- [ ] **Step 1: Write the failing tests** — same cases and values as Task 2's selftests, in XCTest
  (`testServerPeerMapsNotesToMe`, `testTrackerRejectsListedPeerConversation`, `testPolicyNotesAllFalse`,
  `testStripLegacyTodoOnlyExactMarker`, `testNoteDataReadsNKey`, `testTextPayloadIgnoresNKey`,
  `testFromServerRekeysAndStrips`).
- [ ] **Step 2: Run** with `-only-testing:shroudTests/NoteCodecTests` etc. → FAIL (types missing).
- [ ] **Step 3: Implement** the four files. Inline docs per `inline-documentation.mdc`.
- [ ] **Step 4: Run** the three test classes → PASS.
- [ ] **Step 5: Commit** — `TASK: Add the iOS notes core: identity, policy, codec and presentation.`

### Task 7: iOS to-do removal

**Files:**
- Delete: `ios/shroud/ShroudUI/Components/TodoMessageBubble.swift`, `ios/shroud/Services/Messaging/NotesLocal.swift`
- Modify: `MessagingController.swift` (`ChatMessageKind.todo`, `todoDone` 246-333, 416/426, `sendTodo`/`toggleTodo` 1903-1920, `notesMessageFromServer` 1609-1640 → `NoteCodec.fromServer`),
  `ConversationView.swift` (`notesToolbar` 1986-2008 and its uses 383-396, bubble at 1959-1965),
  `MessageActionMenu.swift:991-995`, `ReplyQuoteView.swift:128`, `ChatListFormatting.swift:22-29`,
  `OutboundPending.swift:54`, `LocalMessageStore.swift` (98/142/186/210/587/598), `MessagingLocalRepository.swift`
- Modify tests: `LocalMessageStoreTests.swift` (149-176 `NotesLocalTests` removed; 547/565), `SealedRecipientTests.swift:50-52`

**Interfaces:**
- Consumes: Task 6 (`NoteCodec.fromServer`, `NotesPresentation.emptyLine`, `NotesIdentity`).
- Produces: no `todo` kind anywhere in iOS; `ChatMessageKind` = text, image, video, voice, file.

- [ ] **Step 1: Write failing tests** in `LocalMessageStoreTests`:
  `testLegacyTodoRowLoadsAsText` (a stored row JSON with `"kind":"todo","todoDone":true,"text":"Buy milk"` loads as kind `.text`, text `"Buy milk"`);
  `testNotesEmptyPreviewLine` (`ChatListFormatting.preview` for an empty Notes thread is `"Personal notes, photos & files"`).
- [ ] **Step 2: Run** `-only-testing:shroudTests/LocalMessageStoreTests` → FAIL.
- [ ] **Step 3: Remove the to-do code** listed above; unknown stored kinds `todo` decode as `.text`; drop `todoDone` from the model and the stored model (decoding ignores the old field).
- [ ] **Step 4: Run** the full iOS test command (no `-only-testing`) → PASS; `grep -rn "todo" ios/shroud --include=*.swift -i` shows no to-do feature code (comments about the legacy marker in `NoteCodec` only).
- [ ] **Step 5: Commit** — `TASK: Remove Notes to-dos from iOS.`

### Task 8: iOS NotesSync and synced voice notes

**Files:**
- Create: `ios/shroud/Services/Notes/NotesSync.swift`, `ios/shroudTests/Notes/NotesSyncTests.swift`
- Modify: `MessagingController.swift` — move notes logic of `appendAndSyncNote` (~5773-5865), stray
  cleanups in `sendImage` (~2593), `sendVideo` (~2792), `sendFile` (~4511), `deleteNote`/`deleteLocalNote`
  (~1924-2028), the Notes parts of `loadThread`/`fetchHistoryPage`/`performThreadLoad`/`performOlderLoad`
  (~1151-1566); voice: `stageVoice` (~3608-3691) stops marking Notes voice local-only
- Modify: `OutboundPending.swift:18-22` (Notes no longer skipped for voice)

**Interfaces:**
- Consumes: Task 6.
- Produces:
```swift
@MainActor protocol NotesThreadHost: AnyObject {
    var currentUserID: UUID? { get }
    func messages(for key: UUID) -> [MessagingController.ChatMessage]
    func setMessages(_ messages: [MessagingController.ChatMessage], for key: UUID)
    func persistThread(_ key: UUID)
    func purgeLocalArtifacts(messageIDs: [UUID])   // media, plaintext, decode cache, transfers
}
@MainActor final class NotesSync {
    init(host: NotesThreadHost, tracker: SelfConversationTracker)
    func absorbHistoryPage(_ page: [MessagingController.ChatMessage], conversationID: UUID?) -> [MessagingController.ChatMessage]
    /// Replaces the optimistic note by the server copy; returns false (and the caller deletes the server copy) when it was deleted meanwhile.
    func adoptSent(_ sent: MessagingController.ChatMessage, optimisticID: UUID, conversationID: UUID?) -> Bool
    func removeLocally(messageID: UUID)            // Notes thread and any stray copy under me
    func clearLocally()
}
```
  `MessagingController` conforms to `NotesThreadHost` and owns one `NotesSync`. Sends still go through
  the existing delivery functions with peer = `NotesIdentity.serverPeer(...)`.

- [ ] **Step 1: Write failing tests** with a fake host:
  `testAbsorbRekeysAndStripsLegacy`, `testAdoptReplacesOptimisticAndDropsStrayUnderMe`,
  `testAdoptAfterLocalDeleteReturnsFalse` (Review Focus 3), `testRemoveLocallyPurgesArtifacts`,
  `testVoiceNoteInNotesIsQueuedForSync` (an offline Notes voice note lands in `OutboundPending`).
- [ ] **Step 2: Run** `-only-testing:shroudTests/NotesSyncTests` → FAIL.
- [ ] **Step 3: Implement** `NotesSync`, conform the controller, delete the moved code from it. When
  `adoptSent` returns false, the controller calls the delete API with `scope=me` for the server id.
- [ ] **Step 4: Run** the full iOS test command → PASS.
- [ ] **Step 5: Commit** — `TASK: Move iOS note sync into NotesSync and sync Notes voice notes.`

### Task 9: iOS NotesIngest and policy adoption

**Files:**
- Create: `ios/shroud/Services/Notes/NotesIngest.swift`, `ios/shroudTests/Notes/NotesIngestTests.swift`
- Modify: `MessagingController.swift` — `ingestIncoming` (~5359-5451), `handleDeletedEvent` (~5205),
  `handleConversationDeletedEvent` (~5233), and every `isNotesChat` gate (697, 769, 813, 1116, 1159,
  1277, 1292, 6182, 6361, 6552, 6622, 6673, 6739, 6756, 6874, 6933, 3853) → `NotesPolicy.policy(for:)`
- Modify: `ConversationView.swift` (170-186, 259, 822/834, 870, 1518/1545/1939/2351, 2607, 474/488) and `ChatsView.swift` (27-163) → `NotesPolicy` / `NotesPresentation`
- Modify: `docs/architecture.md` iOS status row (voice notes synced; tick removed)

**Interfaces:**
- Consumes: Tasks 6, 8.
- Produces:
```swift
enum NotesRoute: Equatable { case note(MessagingController.ChatMessage), removed(UUID), cleared, notNotes }
@MainActor final class NotesIngest {
    init(tracker: SelfConversationTracker, sync: NotesSync)
    /// `decode` decodes with chat peer = me and reports a refused recipient.
    func routeNew(_ dto: MessageDTO, me: UUID, listed: Set<UUID>,
                  decode: (MessageDTO) async -> (MessagingController.ChatMessage, refused: Bool)) async -> NotesRoute
    func routeDeleted(_ json: [String: Any]) -> NotesRoute
    func routeConversationDeleted(_ json: [String: Any], me: UUID) -> NotesRoute
}
```
  Same rules as Task 4. `.removed` for an id the Notes thread does not hold changes nothing.

- [ ] **Step 1: Write failing tests**: `testOwnNoteFromOtherDeviceFilesUnderNotes` (the bug from the spec),
  `testOwnMessageToNewPeerIsNotANote` (Review Focus 1), `testDeletedScopeMeRemovesNote`,
  `testDeletedScopeMeUnknownIdIsNoOp` (Review Focus 4), `testLiveNoteWhileOpenAppearsOnce` (Review Focus 5),
  `testConversationDeletedForSelfClears`, `testNotesPolicyHidesReceiptsAndCalls` (view-model level where testable).
- [ ] **Step 2: Run** `-only-testing:shroudTests/NotesIngestTests` → FAIL.
- [ ] **Step 3: Implement** `NotesIngest`, call it first in the three handlers, replace the gates.
  After this task `grep -n "isNotesChat" ios/shroud` finds only `NotesPolicy`/`NotesIdentity` call sites or nothing.
- [ ] **Step 4: Run** the full iOS test command → PASS; build and launch on the simulator per
  memory `ios-sim-local-stack` and check: Notes row, send text/photo/voice, delete one, delete all.
- [ ] **Step 5: Commit** — `FIX: File notes from my other devices under Notes on iOS, and read Notes rules from NotesPolicy.`

---

## Phase 4 — Android

New files in `android/app/src/main/java/de/corespace/shroud/core/notes/`, tests in
`android/app/src/test/java/de/corespace/shroud/core/notes/`. Test command:
`cd android && ./gradlew :app:testDebugUnitTest --tests 'de.corespace.shroud.core.notes.*'`;
gate: `./gradlew :app:testDebugUnitTest :app:lintDebug :app:verifyNoMaterial`.

### Task 10: Android notes core

**Files:**
- Create: `core/notes/NotesIdentity.kt`, `NotesPolicy.kt`, `NoteCodec.kt`, `NotesPresentation.kt`, `SelfConversationTracker.kt`
- Create tests: `NotesIdentityTest.kt`, `NotesPolicyTest.kt`, `NoteCodecTest.kt`
- Modify: `core/model/Notes.kt` (constants move to `NotesIdentity` / `NotesPresentation`; delete the file once unused)

**Interfaces — Produces:** the Kotlin mirror of Task 6:
`object NotesIdentity { val STORE_KEY: UUID; fun isNotes(key: UUID): Boolean; fun serverPeer(key: UUID, me: UUID): UUID; fun storeKey(serverPeer: UUID, me: UUID): UUID }`,
`class SelfConversationTracker { fun remember(id: UUID); val known: UUID?; fun forget(); fun maybeSelfConversation(conversationId: UUID, senderId: UUID, me: UUID, listed: Set<UUID>): Boolean }`,
`data class ChatPolicy(...)` with the nine fields and `ChatPolicy.PEER` / `ChatPolicy.NOTES`, `object NotesPolicy { fun policyFor(key: UUID): ChatPolicy }`,
`object NoteCodec { fun stripLegacyTodo(text: String): String; fun noteData(plaintext: String): JsonObject?; fun fromServer(message: ChatMessage): ChatMessage }`,
`object NotesPresentation { const val TITLE; const val SUBTITLE; const val EMPTY_LINE }` with the Global Constraints copy.

- [ ] **Step 1: Write failing tests** — Task 6's cases as JUnit (`serverPeerMapsNotesToMe`, `trackerRejectsListedPeerConversation`, `notesPolicyAllFalse`, `stripLegacyTodoOnlyExactMarker`, `noteDataReadsNKey`, `textPayloadIgnoresNKey`, `fromServerRekeysAndStrips`).
- [ ] **Step 2: Run** the notes test command → FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** — `TASK: Add the Android notes core: identity, policy, codec and presentation.`

### Task 11: Android to-do removal

**Files:**
- Delete: `ui/conversation/bubble/TodoBubble.kt`, `ui/conversation/composer/NotesTodoBar.kt`, `core/messaging/NotesLocal.kt`, `test/.../core/messaging/NotesLocalTest.kt`
- Modify: `core/model/ChatMessage.kt` (24, 123, 227, 236), `SendPipeline.kt` (619-651, 2273), `ComposeController.kt` (99-113, 313, 337-343), `ComposeSeams.kt:178`, `ConversationViewModel.kt:902`,
  `ChatListFormatting.kt:28-42`, `MessageBubble.kt:62`, `ReplyQuote.kt:149`, `MessageMenuAction.kt` (94, 121-129), `OutboundPending.kt:50-70`, `local/StoredModels.kt` (120, 170, 192, 228), `ReactionEngine.kt:133-134`
- Modify tests that reference to-dos (list in the spec map: `SendPipelineTest` :363 etc., `ComposeControllerTest`, `ComposerScreensRenderTest`, `BubbleScreensRenderTest`, `ChatsUiStateTest`, `OutboundPendingTest`, `MessageDecoderTest`, `StoredModels` tests)

**Interfaces:** Consumes Task 10. Produces: `ChatMessageKind` without `Todo`; no `todoDone`.

- [ ] **Step 1: Write failing tests**: `legacyTodoRowLoadsAsText` in the local store tests (stored `"kind":"todo"` → `Text`, text unchanged) and `notesEmptyPreviewLine` in `ChatListFormattingTest` (`"Personal notes, photos & files"`).
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Remove the to-do code**; stored kind `todo` decodes as `Text`; old `todoDone` field ignored.
- [ ] **Step 4: Run** the gate command → PASS; `grep -rni "todo" android/app/src/main` shows only the legacy marker in `NoteCodec`.
- [ ] **Step 5: Commit** — `TASK: Remove Notes to-dos from Android.`

### Task 12: Android NotesSync and synced voice notes

**Files:**
- Create: `core/notes/NotesSync.kt`, test `NotesSyncTest.kt`
- Modify: `ThreadStore.kt` (151-175 storePeer/apiPeer/stray cleanup move into NotesSync), `SendPipeline.kt` (329, 552-615 `appendAndSyncNote`, 691, 923, 1242, 1635 voice now synced, 1936-1960, 2127-2133), `HistoryPager.kt` (94-106, 165-184, 266, 299, 362-376), `DeleteEngine.kt` (41, 90-99, 181-211), `OutboundPending.kt`

**Interfaces:** the Kotlin mirror of Task 8:
`interface NotesThreadHost { val currentUserId: UUID?; fun messages(key: UUID): List<ChatMessage>; fun setMessages(key: UUID, messages: List<ChatMessage>); fun persistThread(key: UUID); fun purgeLocalArtifacts(ids: List<UUID>) }`,
`class NotesSync(host: NotesThreadHost, tracker: SelfConversationTracker) { fun absorbHistoryPage(page: List<ChatMessage>, conversationId: UUID?): List<ChatMessage>; fun adoptSent(sent: ChatMessage, optimisticId: UUID, conversationId: UUID?): Boolean; fun removeLocally(messageId: UUID); fun clearLocally() }`.

- [ ] **Step 1: Write failing tests**: `absorbRekeysAndStripsLegacy`, `adoptReplacesOptimisticAndDropsStrayUnderMe`, `adoptAfterLocalDeleteReturnsFalse` (Review Focus 3), `removeLocallyPurgesArtifacts`, `voiceNoteInNotesIsSynced` (replaces `SendPipelineTest:755` "voice stays local").
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement**; callers delete the server copy when `adoptSent` returns false.
- [ ] **Step 4: Run** the gate command → PASS.
- [ ] **Step 5: Commit** — `TASK: Move Android note sync into NotesSync and sync Notes voice notes.`

### Task 13: Android NotesIngest and policy adoption

**Files:**
- Create: `core/notes/NotesIngest.kt`, test `NotesIngestTest.kt`
- Modify: `MessagingController.kt` (`ingestIncoming` 873-925, gates 252, 490, 576, 1023, 1029), `DeleteEngine.onMessageDeleted` (126-131), conversation-deleted handling,
  `RealtimeEvent.kt:59` + `RealtimeEventParser.kt:149` (`MessageDeleted` gains `scope: String?`),
  `ReadStateEngine.kt` (120, 208, 244, 265), `ReactionEngine.kt` (259, 460, 533, 682), `AnnotationSender.kt:125`,
  UI gates: `ConversationHeader.kt` (93-190), `ConversationViewModel.kt`, `ConversationScreen.kt`, `ConversationSeams.kt`, `ThreadList.kt:197`, `DeleteMessageSheet.kt`, `MessageMenuAction.kt`, `ChatsUiState.kt`, `ChatsList.kt`, `ChatRowMenu.kt`, `ChatDelete.kt` → `NotesPolicy` / `NotesPresentation`
- Modify: `docs/android-handover.md` (79, 620) and `docs/architecture.md` Android notes rows

**Interfaces:** Kotlin mirror of Task 9:
`sealed interface NotesRoute { data class Note(val message: ChatMessage); data class Removed(val messageId: UUID); data object Cleared; data object NotNotes }`,
`class NotesIngest(tracker: SelfConversationTracker, sync: NotesSync) { suspend fun routeNew(dto: MessageDto, me: UUID, listed: Set<UUID>, decode: suspend (MessageDto) -> Pair<ChatMessage, Boolean>): NotesRoute; fun routeDeleted(event: RealtimeEvent.MessageDeleted): NotesRoute; fun routeConversationDeleted(event: RealtimeEvent.ConversationDeleted, me: UUID): NotesRoute }`.

- [ ] **Step 1: Write failing tests**: the seven cases of Task 9 Step 1, plus `parserReadsDeleteScope` in `RealtimeEventParserTest`.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement**, call `NotesIngest` first in the handlers, replace gates.
- [ ] **Step 4: Run** the gate command, plus `./gradlew :app:verifyNoGoogleServices :app:verifyNoGoogleClasses :app:assembleRelease` → PASS.
- [ ] **Step 5: Commit** — `FIX: File notes from my other devices under Notes on Android, and read Notes rules from NotesPolicy.`

---

## Phase 5 — Design and finish

### Task 14: Design files

**Precondition:** the user has committed or settled the pending `.quill` edits in the main checkout
(`git status design/` clean on `dev`). If not, stop and ask.

**Files:** `design/webclient.quill`, `design/iOS-App.quill`, `design/iPad-App.quill`, `design/Android-App.quill` — through Quill MCP only.

- [ ] **Step 1:** Merge `dev` into the worktree so it has the committed design files.
- [ ] **Step 2:** In Quill: `get_state`, `get_guide`; open `webclient.quill`; confirm no unsaved changes.
- [ ] **Step 3:** Add, reusing the file's components and variables and matching Task 5's code: the
  Notes row at the top of the chat list; the Notes thread (header with bookmark avatar,
  `Notes to me`, `Only you · end-to-end encrypted`, a single More menu, empty state
  `Personal notes, photos & files`, composer with mic and no call buttons); the `Delete All Notes`
  menu and `Delete all notes?` confirmation; the single-note `Delete` dialog.
- [ ] **Step 4:** `get_state` confirms the open document is `webclient.quill`; `save_document`; screenshot the changed frames.
- [ ] **Step 5:** For each of `iOS-App.quill`, `iPad-App.quill`, `Android-App.quill`: open, check no unsaved changes, remove the to-do bar (Android `nPQKZ` "Todo Bar") and to-do bubbles, set the Notes empty line to `Personal notes, photos & files`, confirm, save, screenshot.
- [ ] **Step 6: Commit** — `TASK: Update the designs for web Notes and the removed to-dos.`

### Task 15: Final verification

- [ ] **Step 1:** `git fetch origin && git merge dev && git merge origin/dev` in the worktree.
- [ ] **Step 2:** Run every suite: `cd server && cargo test --workspace`; `cd web && npm test && npm run typecheck && npm run build`;
  the full iOS `xcodebuild test`; Android gate plus `assembleRelease`. All PASS.
- [ ] **Step 3:** Cross-device check on the local stack: web ↔ iOS simulator ↔ Android emulator —
  a note (text, photo, voice) written on each appears live on the others; delete one on each, it
  disappears on the others; Delete All Notes on one clears all; an old `[todo:1]x` note (send one
  with a pre-change build or seed the plaintext) reads `x` everywhere.
- [ ] **Step 4:** Walk `.cursor/rules/definition-of-done.mdc` and record the evidence.
- [ ] **Step 5:** Hand back for merge into `dev` (superpowers:finishing-a-development-branch).
