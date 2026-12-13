# Notes to me: rework and web support — design

Date: 2026-12-13 · Status: draft for approval

## Intent

"Notes to me" is the chat a person has with themselves: text, photos, videos, files and voice
notes that only they can read and that follow them to their other devices. Today it exists on iOS
and Android only, and it was grown inside each app's messaging code as a set of special cases.

This work does three things:

1. **Web gets Notes to me** with the same model as the apps: the self conversation on the server.
2. **The notes system is rebuilt from small, separate parts** on every client, so later features
   (pinning, editing, checklists done properly, search, folders …) can each be added as one new
   part instead of another special case threaded through the messaging controller.
3. **The to-do feature is removed** from iOS and Android and is not built on the web. It comes back
   later, on the new foundation, as its own feature.

## Goals

- Web: a "Notes to me" row at the top of the chat list, a Notes thread, sending text, replies,
  link previews, photos, videos and files to yourself, deleting single notes and all notes, and
  notes written on another device appearing live.
- iOS, Android, web: everything notes-specific lives in one `notes` module per client, split into
  the parts listed under [Structure](#structure). Messaging code asks those parts; it no longer
  checks `isNotesChat` and decides for itself.
- One written rule set of what a Notes chat does and does not have (receipts, typing, presence,
  calls, mute, reactions, delete-for-everyone, unread counts, retention), owned by the notes module
  and used by every client.
- A defined, forward-compatible place in the sealed plaintext for future note data.
- Notes written on one device show up live on the others (fixes the current gap, see
  [Known bug fixed](#known-bug-fixed)).
- To-dos gone from code, UI, tests, docs and design files, with already-sent to-dos still readable.

## Non-goals

- No database migration and no new API. The server keeps the self conversation exactly as it is
  (`peer_user_id = own id`, migration 015). The one server code change is the delete event under
  [Server](#server); everything else there is tests.
- No new user-facing note features (no pinning, editing, titles, folders, search).
- No separate notes storage (notes stay messages in the self conversation).
- iPad: no layout change beyond what removing the to-do bar implies.

## Anti-goals

- Losing or hiding anyone's existing notes, including old to-dos.
- A web Notes chat that behaves differently from the apps (different copy, rules, or deletes).
- Older app builds breaking on notes written by new builds, or new builds breaking on notes written
  by old builds.
- A "foundation" that is only a rename: if a later feature still has to touch the messaging
  controller's send, load and receive paths in several places, the rework failed.

## Constraints

- End-to-end encryption and the plaintext boundaries are unchanged (`.cursor/rules/security-crypto.mdc`).
  Notes are sealed to your own identity key exactly as today (v2 dual-seal, `to` = own id).
- The sealed plaintext shapes in `docs/architecture.md#sealed-plaintext-shapes` stay compatible in
  both directions: unknown keys are ignored, anything unrecognised reads as plain text.
- Local stores on iOS and Android hold `kind: "todo"` rows and `todoDone` fields today; they must
  still load after the update.
- Design files change only through Quill (`docs/agent-rules/design-sync.md`). All four `design/*.quill`
  files currently carry uncommitted local edits from other work; those are not ours to commit.
- Work happens in a worktree off an up-to-date `dev` (`docs/agent-rules/worktrees-from-dev.md`).
- No deprecated APIs; Rust/Swift inline-documentation rules; regression tests for every changed
  behaviour.

## Approaches

| | Approach | Trade-off | Decision |
|---|---|---|---|
| A | Keep the server as it is; rebuild the notes logic on each client as a separate module, with a typed extension point in the sealed plaintext | No API or data risk; all the current friction is client-side. Server keeps its scattered `peer == me` checks | **Chosen** |
| B | A, plus make the server name Notes explicitly (a notes flag/API) | Cleaner server, but every client changes how it talks to the server, needs backward compatibility, no visible gain yet | Later, if a feature needs it |
| C | Separate notes table/service on the server | Contradicts keeping Notes as the self conversation; throws away working sync, media and replies | Rejected |

The user chose A, with the explicit requirement that the client-side structure be **atomic**: small
parts with one job each, so features can be added by adding parts.

## Structure

Each client gets a `notes` module (iOS `ios/shroud/Services/Notes/`, Android
`core/notes/`, web `web/src/notes/`) made of these parts. Names are the same on all three platforms
(adjusted to each language's conventions) so a feature can be ported part by part.

1. **`NotesIdentity`** — the only place that knows the mapping between the local thread key and the
   server peer. Answers: `isNotes(peer)`, `storeKey(forServerPeer:)`, `serverPeer(forStoreKey:)`,
   `isSelfConversation(serverPeer, me)`. iOS and Android keep the existing sentinel UUID
   `00000000-0000-4000-8000-6e6f74657321` as the local key (it is in their stored data). The web
   keys Notes under the same sentinel for the same reason it helps the apps: a Notes thread never
   collides with a peer thread or with "me" in caches.
2. **`NotesPolicy`** — the written rule set of what the Notes chat has, as data, not scattered
   `if`s. Today's behaviour, collected:
   - no receipts, delivery acks, read markers, unread count, typing, recording indicator,
     presence, calls, mute, contact gate;
   - reactions: off (as today on both apps);
   - delete: "for me" only, which the server turns into a permanent delete; "Delete All Notes"
     only, never "for everyone";
   - retention: Notes are never pruned by the 90-day local window;
   - header: bookmark avatar, title "Notes to me", subtitle "Only you · end-to-end encrypted".
   Messaging and UI code ask `NotesPolicy` (for example `policy(for: peer).showsReceipts`) instead
   of `!isNotesChat(peer)`. A later feature that changes a rule (say, reactions on notes) changes
   one entry.
3. **`NoteCodec`** — turns a decoded message of the self conversation into a note and back. It is
   the one place that reads or writes note-specific plaintext. See [Wire format](#wire-format).
4. **`NotesSync`** — the notes paths of send, history load and delete: map the store key to the
   server peer, call the shared messaging pipeline, re-key results back to the store key, clean up
   stray copies. Replaces `appendAndSyncNote`, `notesMessageFromServer`, `deleteNote` and the
   notes branches in the media senders on iOS (`MessagingController.swift`) and Android
   (`SendPipeline.kt`, `HistoryPager.kt`, `DeleteEngine.kt`, `ThreadStore.kt`).
5. **`NotesIngest`** — routes a live `message.new` / `message.deleted` / `conversation.deleted`
   event whose conversation is the self conversation into the Notes thread. Fixes the bug below.
6. **`NotesPresentation`** — list-row data (title, preview line, empty-state line, last activity,
   avatar) and header data. Pure; the existing list and header components render it.

The shared messaging pipeline (seal, upload, send, decode, cache) is reused as it is. The notes
module calls into it; it does not copy it.

What "atomic" buys, by example: bringing checklists back later means a new `NoteCodec` field, a
bubble component, and a composer action — no edits to send, load, ingest or delete.

## Wire format

- A note is sent as the ordinary sealed shape of its kind: text uses the text envelope
  `{"t":"text","c":…,"to":<own id>}` (with `re`/`lp` when present), media uses
  `MediaMessagePayload`. Old builds and other clients read new notes unchanged.
- **Extension point:** note-only data goes in one optional key, `"n"`, an object inside the same
  envelope (text and media). v1 writes no `"n"`. Readers that do not know `"n"` ignore it (true
  today on all three clients). Each future feature adds a sub-key inside `"n"`; unknown sub-keys are
  ignored. `NoteCodec` is the only reader and writer of `"n"`.
- **Old to-dos:** a text note whose `c` starts with `[todo:0]` or `[todo:1]` is shown as a plain text
  note with the marker removed, on all three clients, both for notes loaded from the server and for
  `kind: "todo"` rows in iOS/Android local stores. Nothing is rewritten on the server.
- `docs/architecture.md` loses the to-do row and gains a "Note data (`n`)" row.

## Known bug fixed

A note written on device A reaches device B as a live `message.new` for the self conversation, but
iOS (`ingestIncoming`, `MessagingController.swift` ~5365) and Android (`MessagingController.kt`
~880) resolve the thread from the chat list, which never contains the self conversation. The note
files under `threads[me]` instead of the Notes thread and only shows up after Notes reloads. With
`NotesIngest` it lands in Notes immediately. The web gets the same routing from the start.

## To-do removal

- iOS: `ChatMessageKind.todo`, `todoDone`, `TodoMessageBubble.swift`, the notes toolbar
  (`ConversationView.notesToolbar`), `sendTodo`, `toggleTodo`, the todo branches in
  `MessageActionMenu`, `ReplyQuoteView`, `ChatListFormatting` (the ✓/○ preview), `OutboundPending`,
  `LocalMessageStore`, `NotesLocal`, and their tests.
- Android: `ChatMessageKind.Todo`, `todoDone`, `TodoBubble.kt`, `NotesTodoBar.kt`, `sendTodo`,
  `toggleTodo`, `todoWire`, todo branches in previews, menus, reply quotes, pending queue, stored
  models, and their tests.
- Stored `kind: "todo"` rows decode as text (marker stripped). Stored `todoDone` is ignored.
- The Notes empty-state line changes from "Personal notes, photos & todos" to "Personal notes,
  photos & files" on all three clients *(builder's call on exact wording; keep it identical across
  clients)*.
- `NotesLocal` (both apps) is replaced by the module above and deleted.

## Web

- **List:** a "Notes to me" row pinned above the chats (bookmark avatar, preview, time), always
  present once signed in, as on iOS (`ChatsView.swift` ~82). Its preview comes from the newest
  note via the existing preview cache.
- **Thread:** opening it loads history with the server peer = own id (`loadHistoryPage`), sends with
  the same peer (`sendText` and the media senders), and applies `NotesPolicy` to the header, menus
  and composer (no call buttons, no typing signal, no receipts).
- **Delete:** single note via the existing message menu, labelled "Delete" (the dialog already has a
  `localOnly` variant). "Delete All Notes" in the Notes header menu, which calls the server's
  delete-conversation (`me` scope) — the web client gains that API call.
- **Live:** `NotesIngest` routes live events for the self conversation to the Notes thread and
  preview.
- **Settings:** wherever iOS links to Saved Messages from Settings (`SettingsView.swift:224`), web
  does the same if its Settings has the equivalent spot *(builder's call)*.
- `docs/web-client.md` and `docs/architecture.md` are updated (SHRO-58 closed).

## Voice notes in Notes

**Decided by the user: new voice notes sync.** Today a voice note recorded in Notes stays on that
device on iOS and Android. From this change on, a voice note recorded in Notes is sealed and sent to
the self conversation like any other media, on all three clients, and appears on the other devices.
Its transcript travels the same way it does in other chats (the transcript annotation, sent to own
id). Voice notes already stored on a phone stay device-only: nothing old is uploaded. Old builds
receiving a synced voice note show it as they show any voice message in the self conversation; the
builder confirms this with a test against the current decode path.

## Server

**One code change, decided by the user:** when a note is deleted (`hard_delete_notes_message`,
`routes/messages.rs` ~1336), the server publishes the existing `message.deleted` event to the
user's other devices (not the deleting device, same rule as `message.new`), so the note disappears
from them live. No new event type, no API change; the payload matches what clients already handle
for `message.deleted`. Clients route it with `NotesIngest`. Old builds that receive it for the self
conversation must not misbehave; the builder checks their current handling.

New or extended integration tests in `server/crates/shroud-server/tests/` lock in
the behaviour the clients now rely on: self send without contact gate, history listing for self,
live `message.new` delivered to the sender's other devices, delete-for-me hard delete that
publishes `message.deleted` to the other devices only, delete-all
for Notes, delete-all-for-everyone rejected, self conversation excluded from the chat list.

## Design files

- `design/webclient.quill`: Notes row in the chat list, Notes thread (header, empty state, composer
  without call buttons), delete dialog wording, "Delete All Notes" menu.
- `design/iOS-App.quill`, `design/iPad-App.quill`, `design/Android-App.quill`: remove the to-do bar
  (`nPQKZ` "Todo Bar" on Android) and to-do bubbles; update the empty-state line.
- Edited only in Quill, saved with Quill's save tool, checked by screenshot.
- **Order, decided by the user:** the uncommitted `.quill` edits already in the main checkout are
  committed or settled by the user (or the session that made them) first. Design work for this
  change starts only after that, on top of the committed files, and is committed with this work.

## Testing

- Unit tests per part on each client: `NotesIdentity` mapping, `NotesPolicy` table, `NoteCodec`
  (plain text, reply, link preview, media, `"n"` ignored and round-tripped, legacy `[todo:x]`
  stripped), `NotesIngest` routing (including a note from another device while the Notes thread is
  closed and while it is open), `NotesSync` send/load/delete re-keying and stray cleanup.
- Migration tests: an iOS and an Android local store holding `kind: "todo"` rows loads as text.
- Web self-tests in the existing `*.selftest.ts` style.
- Server integration tests above.
- Manual: two devices (iOS + web, Android + web) — write on one, see it live on the other; delete
  one; delete all.

## Calls made while writing this (check them)

- The web also keys Notes under the sentinel UUID, like the apps.
- Reactions stay off in Notes (as today).
- Note-only data goes under one optional `"n"` key; v1 writes none.
- Old `[todo:x]` notes show as plain text with the marker stripped; nothing on the server is rewritten.
- Empty-state line becomes "Personal notes, photos & files".
- Web links Notes from Settings only if its Settings has the matching spot.

## Left to the builder

- File and type names within each platform's conventions, as long as the six parts stay separate.
- Order of work across platforms, how to split commits.
- Exact empty-state wording (identical everywhere).
