# Per-account storage in the web client — implementation plan

**Status:** proposed 2026-12-03. The owner accepted all seven recommendations (§11) the same day.
Steps 1 and 2 are built (step 1 in `3b9a820a`, step 2 in `f52b3c49`). Step 3 is split in two:
3a (localStorage) and 3b (media) are built (`6c3732a3`, `d9eb4b55`). Steps 4 (`ca79aabe`), 5 (`ed0f4a16`),
6 (`e2df023b`), 7 (`e146d5ac`), 8 (`1a810b23`) and 9 are built. Step 10 is not built (§5.8).
**Base:** `dev` at `f8f72206`. Every `file:line` below was read at that commit.
**Scope:** `web/` and one small server change. iOS and Android are not touched.
**Issue:** AsP3X/shroud#9 (follow-up to the fix in `f8f72206`).

Words used here:

- **Account item**: anything the browser stores for one account (keys, messages, media, session facts).
- **Browser item**: a preference or flag that belongs to the browser, not to an account (theme, logo).
- **Kept account**: an account that is signed out here, but whose sealed chats wait for its phrase.
- **Legacy name**: a storage name written by a build before this plan.
- **Namespace**: all storage names that start with `shroud.a.<user id>.`.

---

## 1. Summary

Today one browser origin holds one pool of account data. Most names in that pool do not say whose
they are. Logout, removal and the "nothing is left" check all act on the whole pool.

Since `f8f72206` a signed-out browser can keep account A's sealed chats. If account B then signs in
on that browser, anything that wipes B also wipes A. Several other things break too (§1.2).

This plan gives every account item an owner in its storage name:

- localStorage: `shroud.a.<user id>.<old name without "shroud.">`.
- IndexedDB: one media database per account, `shroud-media.<user id>`.
- The sealed bytes do not change. The old name stays the AAD. Moving an item is a rename.
- Logout, removal, the interrupted-wipe marker, the removal check and "Clear local cache" act on
  one account.
- The server's removal push says which account and device it means.

Only one account is signed in at a time. No account switcher is built.

### 1.1 How it works today

- `shroud.session` says who is signed in (`web/src/session.ts:9`, `:106-108`). The token is sealed
  in the vault (`session.ts:98-100`, `:182-193`).
- One vault per account seals everything else (`web/src/crypto/vault.ts:8-25`). The vault record is
  `shroud.vault.<user id>` (`vault.ts:27`, `:58-60`).
- Names that would show a message id or a contact id are keyed hashes: `prefix + HMAC(nameKey, id)`
  (`vault.ts:298-301`). `nameKey` comes from the vault key (`vault.ts:168`). The name holds no account.
- A sealed value is bound to its storage name through the AAD (`vault.ts:313-316`). The plaintext
  cache also binds the sender (`web/src/crypto/plaintextCache.ts:41-43`, `:99`, `:121`).
- Media sits in one IndexedDB database, `shroud-media`, store `blobs`
  (`web/src/crypto/mediaCache.ts:11-14`), sealed with the vault's media key and the entry name as
  AAD (`vault.ts:360-393`).
- Log Out wipes the whole origin and then proves it (`web/src/deviceWipe.ts:286-318`, `:340-383`,
  `:386-411`). An interrupted wipe is finished on the next load (`deviceWipe.ts:419-450`).
- Forgot PIN, PIN gone, "Use a different account" and 14 idle days call `clearSession`
  (`session.ts:250-268`). It leaves the note `shroud.awaiting-phrase = <user id>`
  (`web/src/awaitingPhrase.ts:10`, `:26-32`), so the next load does not sweep the sealed chats
  (`deviceWipe.ts:129-137`).
- Removal reaches the browser three ways (`web/src/deviceRemoval.ts:5-18`): a 401 or socket
  `auth.error` in the shell; `POST /auth/session-status` with the token's hash while locked; and a
  Web Push that the service worker handles (`web/public/sw.js:105-146`).

### 1.2 The problem, with evidence

A is kept (`shroud.awaiting-phrase = A`). B signs in. Then:

| # | What happens | Evidence |
| - | ------------ | -------- |
| P1 | B logs out. Everything goes, A's kept chats included. | `beginWipe` removes the note (`deviceWipe.ts:290-298`). The steps remove every localStorage key (`:361`), every database (`:222-234`) and every cache but the Whisper weights (`:236-244`). |
| P2 | B's session ends (401), or B is removed, or B's account is deleted. Same result as P1. | Same wipe (`web/src/screens/AppShell.tsx:278`, `:1465`, `:1482`, `:2937`; `web/src/App.tsx:90-93`). |
| P3 | A is removed on another device while B's tab is open. B is wiped and B's server session is ended. | The push names nobody (`server/crates/shroud-server/src/push/payload.rs:236-242`). The worker tells one tab (`sw.js:116-126`). The tab wipes whoever is signed in (`deviceRemoval.ts:132-141`, `AppShell.tsx:1463-1467`) and calls `api.logout` with B's token (`deviceWipe.ts:345-348`, `web/src/components/DeviceWipeDialog.tsx:125-130`). |
| P4 | A is removed while no tab is open. The worker deletes B's media too. On the next load the marker is dropped and A's sealed chats stay for good. | The worker deletes every database (`sw.js:159-187`). The load asks `session-status` with the only stored hash, which is now B's (`session.ts:155`), gets "not removed" and clears the marker (`deviceRemoval.ts:253-261`). |
| P5 | A's removal can no longer be asked about. | B's login overwrites the single `shroud.token-hash` (`session.ts:155`). The probe reads only that one (`deviceRemoval.ts:34-40`, `:84`). |
| P6 | A signs in again and lands on a new device. The old device stays in A's list, signed in. | B's login overwrites the single `shroud.device-anchor` (`session.ts:159`, `:282-291`). The lookup then misses (`session.ts:270-280`), so the login sends no device id (`web/src/screens/Auth.tsx:118`). |
| P7 | B is signed out and kept too. A is no longer marked as kept. | `awaitPhrase(B)` overwrites the one note (`awaitingPhrase.ts:26-32`). |
| P8 | B presses "Clear local cache". A's saved messages and media go. | `clearCache` removes every `shroud.pt.` and `shroud.preview.` key and clears the media store (`plaintextCache.ts:188-199`, `:214-223`; `mediaCache.ts:146-158`; `web/src/components/settings/PreferencesViews.tsx:87-96`). |
| P9 | B's voice language statistics replace A's. | One sealed key for all accounts (`web/src/voice/language.ts:13`, `:172`, `:186`). B cannot open A's value, reads it as empty and writes its own. |
| P10 | B gets no push while A is kept. | One browser has one push endpoint. The server refuses it to a second account while the first account's session is live (`server/crates/shroud-server/src/routes/push.rs:288-322`; `server/migrations/postgres/022_notifications.sql:42`). A's server session stays live, because `clearSession` cannot call logout: the token is sealed (`web/src/screens/Unlock.tsx:200-203`). |
| P11 | `clearSession` for B removes A's sealed token too, if one were there. | It removes every `shroud.token.*` key (`session.ts:261-264`). |

P1 and P2 are the data loss the owner reported. P3 and P4 are worse than a loss: the wrong account
is wiped, and the removed account's data stays.

Two accounts can also be mixed in older browsers. Before `f8f72206`, "Use a different account" led
to a new login in the same page, without a reload and so without the sweep. `sealLegacyStorage`
already expects this: it skips another account's previews and sessions (`web/src/crypto/vaultAccess.ts:256-258`).

### 1.3 What the server tells a removed browser

Checked, because the design depends on it:

- The removal push is `{ "v": 1, "kind": "device_removed" }`, plus `"reason": "account_deleted"`
  when the account is gone (`push/payload.rs:236-242`). **It names no account, device or session.**
- It is sent to the push endpoint the removed device had registered (`push/mod.rs:137-145`,
  `:417-460`; `routes/devices.rs:217-242`). A login that replaces a device at the 5-device cap sends
  the same push (`routes/auth.rs:349-364`).
- `POST /auth/session-status` takes a token hash and answers for that session only
  (`routes/auth.rs:594-621`, `auth/session.rs:234-256`). A signed-out or unknown session answers
  `removed: false`. A removed device's session row is never purged (`auth/session.rs:306-329`).
  This call is already per account. The client just stores only one hash.
- 401 `DEVICE_REMOVED` and the socket's `auth.error` belong to the token that was presented, so they
  are already per account.
- The PIN guard belongs to the device (`routes/auth.rs:494-499`). Removal deletes it
  (`routes/devices.rs:252-259`).
- A login with a known device id reuses that device and revokes its older sessions
  (`routes/auth.rs:1043-1062`, `:322-334`). The device is not revoked, so `session-status` for the
  old hash answers `removed: false`.

So: every channel except the push can already say which account is meant. The push needs a small
server change (§7).

---

## 2. Inventory of everything the browser keeps

"Sealed" means AES-256-GCM under the account's vault. "Clear" means readable without a key.
"Today on logout / removal" is the same for all rows unless noted: **everything goes**, whoever it
belongs to. "Today when signed out with kept chats" is `clearSession` (`session.ts:250-268`).

### 2.1 localStorage — account items

| Legacy name | Written / read | Sealed? AAD | Owner | Today when kept | Target name | Target behaviour |
| ----------- | -------------- | ----------- | ----- | --------------- | ----------- | ---------------- |
| `shroud.vault.<uid>` | `vault.ts:80-95`, `:207-222`, `:259-280` | JSON record. The vault key inside is sealed twice; AADs `shroud.vault.pin.<uid>` and `shroud.vault.phrase.<uid>` (`vault.ts:154-160`) | account (named) | stays | `shroud.a.<uid>.vault.<uid>` | Goes only with its account. |
| `shroud.identity.<uid>` | `crypto/store.ts:12-14`, `:36-47`, `:65-72` | sealed, AAD = legacy name. Clear in pre-vault browsers (`store.ts:27-34`) | account (named) | stays | `shroud.a.<uid>.identity.<uid>` | same |
| `shroud.token.<uid>` | `session.ts:98-100`, `:137`, `:182-193` | sealed, AAD = legacy name | account (named) | removed, for every account (`session.ts:261-264`) | `shroud.a.<uid>.token.<uid>` | Removed for the account that signs out only. |
| `shroud.token-hash` | `session.ts:155`, `:213-222`; `deviceRemoval.ts:28-40` | clear (a hash that cannot authenticate) | account, **no owner in name** | stays (`session.ts:258-259`) | `shroud.a.<uid>.token-hash` | One per account. Kept with a kept account. |
| `shroud.device-anchor` | `session.ts:270-291` | clear: `{ username, deviceId }` | account, **no owner in name** | stays | `shroud.a.<uid>.device-anchor` | One per account. Lookup by username scans the accounts. |
| `shroud.awaiting-phrase` | `awaitingPhrase.ts:10-50` | clear: a user id | account, one slot for all | written | `shroud.a.<uid>.kept` (value: time it was kept) | One per kept account. |
| `shroud.wipe-pending` | `deviceWipe.ts:52`, `:305`, `:379`, `:447` | clear: a time | browser-wide marker | not written | `shroud.a.<uid>.wipe-pending` | One per account being wiped. |
| `shroud.pt.<hmac>` | `plaintextCache.ts:36-38`, `:93-128`, `:136-146` | sealed, AAD = `<legacy name>#sender:<sender uid>` (`:41-43`). Older ones: AAD = legacy name (`:109-114`). Pre-vault: clear, `shroud.pt.<message id>` (`vaultAccess.ts:253-272`) | account, **no owner in name** | stays | `shroud.a.<uid>.pt.<hmac>` | AAD unchanged. |
| `shroud.preview.<hmac>` | `plaintextCache.ts:32-34`, `:45-86`, `:153-184` | sealed, AAD = legacy name. Value holds `me` and `peer`. Pre-vault: clear, `shroud.preview.<owner>.<peer>` | account, **no owner in name** | stays | `shroud.a.<uid>.preview.<hmac>` | AAD unchanged. |
| `shroud.ratchet.<hmac>` | `crypto/messageCrypto.ts:37-74` | sealed, AAD = legacy name. Pre-vault: clear, `shroud.ratchet.<owner>.<peer>` | account, **no owner in name** | stays | `shroud.a.<uid>.ratchet.<hmac>` | AAD unchanged. |
| `shroud.peer-key.<hmac>` | `crypto/peerIdentity.ts:17`, `:78-110` | sealed, AAD = legacy name | account, **no owner in name**. Missing from the wipe's key list (`deviceWipe.ts:54-65`); it only goes because the settings step removes every key | stays | `shroud.a.<uid>.peer-key.<hmac>` | Listed as key material. |
| `shroud.boxauth.*` | nothing writes it now (`deviceWipe.ts:57-59`) | sealed (name format unverified) | account | stays | `shroud.a.<uid>.boxauth.*` | Moved like the other hashed names, or left in the pool (§5.4). |
| `shroud.contact-names.<uid>`, `shroud.contact-names.published.<uid>` | `contactNames.ts:23-49` | sealed, AAD = legacy name. Clear in pre-vault browsers | account (named) | stays | `shroud.a.<uid>.contact-names.<uid>` and `…contact-names.published.<uid>` | same |
| `transcription.languageStats` | `voice/language.ts:13`, `:172`, `:186`, `:216` | sealed, AAD = legacy name | account, **no owner in name** (P9) | stays | `shroud.a.<uid>.transcription.languageStats` | One per account. |
| `shroud.pin.<uid>` | read and deleted only (`vaultAccess.ts:39`, `:58-71`, `:245-248`) | clear: salted SHA-256 of the PIN (pre-vault) | account (named) | stays | not moved | Used in place by the first unlock, then deleted, as today. A wipe of that account removes it too. |

### 2.2 localStorage — session and browser items

| Name | Written / read | Content | Owner | Today when kept | Target |
| ---- | -------------- | ------- | ----- | --------------- | ------ |
| `shroud.session` | `session.ts:106-121`, `:145-161`, `:167-176` | clear: user id, username, share code, device id; no token | the signed-in account | removed | unchanged name. It is the pointer to the one signed-in account. |
| `shroud.last-active` | `session.ts:63-89` | clear: a time | the session | removed | unchanged |
| `shroud.lock-on-hidden` | `session.ts:296-313` | `"0"`/`"1"` | browser | stays | unchanged |
| `shroud.theme` | `theme.ts:7`, `:16`, `:46` | preference | browser | stays | unchanged |
| `shroud.logo` | `logo.ts:7`, `:12`, `:20` | preference | browser | stays | unchanged |
| `shroud.notifications` | `notifications/prefs.ts:49`, `:79`, `:95` | preferences | browser | stays | unchanged |
| `shroud.linkPreviews` | `linkPreview/settings.ts:8-20` | preference | browser | stays | unchanged |
| `shroud.alwaysRelayCalls` | `calls/relay.ts:10-22` | preference | browser | stays | unchanged |
| `shroud.centerStage` | `calls/centerStage.ts:9-21` | preference | browser | stays | unchanged |
| `shroud.screenQuality` | `calls/screenQuality.ts:24`, `:50`, `:58` | preference | browser | stays | unchanged |
| `transcription.locale` | `voice/language.ts:14`, `:130` | preference | browser | stays | unchanged |
| `transcription.model` | `voice/transcription/session.ts:10`, `:28` | preference | browser | stays | unchanged |
| `shroud.username-kdf` | `crypto/username.ts:73`, `:102-121` | clear: a list of username digests that have signed in here | browser (it must be readable before login) | stays | unchanged name. On an account wipe that account's digest is taken out when it is known, else the list is reset (§4.3). |

New browser items: `shroud.legacy-pool` (§5.4) and nothing else.

Today all of these go at any logout or removal (`deviceWipe.ts:361`). §4.3 says when they go in the
new layout; that was decision D3.

### 2.3 sessionStorage (per tab)

| Name | Where | Target |
| ---- | ----- | ------ |
| `shroud.locked` | `session.ts:13`, `:315-323` | unchanged |
| `shroud.tab-live` | `session.ts:14`, `:53-60`, `:157` | unchanged |
| `shroud.session` (old builds only) | moved to localStorage on load (`session.ts:40-44`) | unchanged |

They describe the tab's one signed-in account. A wipe of that account clears them. A wipe of
another account leaves them.

### 2.4 IndexedDB

| Database | Where | Content | Today | Target |
| -------- | ----- | ------- | ----- | ------ |
| `shroud-media`, store `blobs` | `mediaCache.ts:11-46` | key `m.<hmac>` (`:9`, `:48-50`); value sealed with the media key, AAD = the key (`vault.ts:360-393`). Voice bytes, sealed photo or clip, poster (`mediaCache.ts:109-118`). Pre-vault entries are clear, under the message id (`:160-185`). | One database for all accounts. Every wipe deletes every database (`deviceWipe.ts:222-234`). The worker does too (`sw.js:159-187`). | `shroud-media.<uid>`, same store, same keys, same AAD. The legacy database is emptied by the migration, then deleted. |

Nothing else opens a database (grep for `indexedDB` in `web/src` and `web/public`).

### 2.5 Cache Storage

| Cache | Where | Content | Today | Target |
| ----- | ----- | ------- | ----- | ------ |
| `transformers-cache` | `voice/transcription/whisper-worker.ts:30`; kept by `deviceWipe.ts:82` and `sw.js:39` | public Whisper weights | never deleted | unchanged |
| `shroud.device-removed`, entry `/device-removed` | written by `sw.js:148-157`; read by `deviceRemoval.ts:184-264` | a time, or `{ "reason": "account_deleted" }` | one marker for the browser | same cache. Entry `/device-removed/<uid>` with `{ device, reason, at }` when the push names the account; the old entry stays for pushes that do not (§7.2). |

### 2.6 Cookies

The web client sets none. The wipe expires any cookie on path `/` anyway (`deviceWipe.ts:246-251`)
and reports leftovers (`:408`). The operator console lives on the same origin under `/admin`
(`web/admin-proxy.conf`, `sw.js:237-245`) and signs in with cookies on `Path=/`
(`admin/api/src/auth.rs:1344-1353`). The session cookie is `HttpOnly`, so no script can expire it. The
CSRF cookie is not, so where the console shares the messenger's origin (no `ADMIN_HOST`), today's wipe
removes it too. Target: unchanged behaviour.

### 2.7 Service worker and push

| Item | Where | Today | Target |
| ---- | ----- | ----- | ------ |
| Worker registration `/sw.js`, scope `/` | `notifications/push.ts:50-60` | unregistered by every wipe (`push.ts:334-359`) | stays while any account is left in the browser; goes with the last one |
| Push subscription (one per browser) | `push.ts:80-106` | unsubscribed by every wipe and by the worker (`sw.js:198-205`) | same rule as the registration |
| Server row `web_push_subscriptions` (one endpoint, one device) | `routes/push.rs:288-345` | see P10 | unchanged; step 9 added `web_push_wake_subscriptions`, a wake-only registration (D1) |
| Notifications on screen | `sw.js:76-103`, `push.ts:213-252` | closed by every wipe | closed by every wipe (they may name a contact; the worker cannot tell whose they are) |
| App badge | `sw.js:207-215`, `push.ts:354-358` | cleared | cleared when the signed-in account is wiped |
| `pendingOpen` in the worker | `sw.js:45`, `:268-280` | memory, 2 minutes | unchanged |

### 2.8 BroadcastChannel and memory

| Item | Where | Today | Target |
| ---- | ----- | ----- | ------ |
| Channel `shroud.device-wipe`, message `"wipe"` | `deviceWipe.ts:85`, `:255-277`, `:316` | every other tab stops writing and reloads | kept for old tabs (§5.7). New channel `shroud.accounts` carries `{ type: "wipe", user }`. |
| Channel `shroud.calls` | `calls/service.ts:122-137` | "this call was taken in another tab" | unchanged |
| `sealStorage()` | `storageSeal.ts:8-16` | one flag per tab; stops all account writes | unchanged meaning: "this tab's signed-in account is being wiped". Wiping another account does not set it. |
| Open vault (`open`) | `vault.ts:55`, `:162-176`, `:283-289` | one at a time | unchanged; it now also decides the namespace |
| Live token | `session.ts:96` | memory | unchanged |
| Pending identity | `crypto/store.ts:10` | memory until the first PIN | unchanged |
| Peer key cache | `peerIdentity.ts:37-40`, `:191-197` | cleared when a vault opens | unchanged |
| Withdrawn message ids | `plaintextCache.ts:18` | per tab | unchanged |
| Removal handlers and pending signal | `deviceRemoval.ts:119-172` | one pending removal, no account | carries the account (§3.4) |
| Fresh sign-in flag | `deviceNaming.ts:12-25` | memory | unchanged |
| Username KDF cache | `crypto/username.ts:89-90` | memory | unchanged |

Search done for this inventory: `localStorage`, `sessionStorage`, `indexedDB`, `caches.`,
`document.cookie`, `BroadcastChannel`, `pushManager`, `serviceWorker`, and every `"shroud.…"` and
`"transcription.…"` string in `web/src` and `web/public`. No further key was found.

---

## 3. The layout

### 3.1 Alternatives

| # | Layout | Verdict |
| - | ------ | ------- |
| A | **Prefix per account in localStorage, one media database per account, sealed bytes unchanged.** | **Chosen.** |
| B | Give an owner only to the names that lack one; leave `shroud.vault.<uid>` and the other named items where they are. | Fewer renames, but two naming schemes. "Is this key account U's?" becomes a table of special cases in the wipe, the verify step and the tests. An old build would also half-work on such a browser (it finds the vault but not the ratchets) and fork the ratchet state. Rejected. |
| C | Everything in IndexedDB, one database per account. | Deleting an account would be one call. But the vault API is synchronous and is read during render (`App.tsx:28-42`, `session.ts:128-143`). Making all of it async is a rewrite of the client's start-up, for no gain in the end state. Rejected. |
| D | A random id per vault instead of the user id in the names. | Hides nothing: the user id is already in `shroud.session`, and a login must find the account's data by user id before any key is open, so a clear map from user id to that id would have to sit beside it. It also cannot be computed by the service worker from the push. Rejected. |
| E | Re-seal every item under a new name when the account unlocks. | Needs the key, so a kept or locked account could not be moved until it comes back, and the hashed names cannot be recomputed without the message ids. Not needed: see 3.2. Rejected. |
| F | Keep the pool and tag ownership in a side index. | The index and the pool can disagree after a crash. Names that carry the owner cannot. Rejected. |

Is there something much simpler? Two candidates were checked:

- *"Never wipe while another account is kept."* It breaks "B's logout leaves nothing of B".
- *"Erase A when B signs in."* It is the smallest change, and it is one of the three options the
  owner already compared and did not choose. It is also not enough on its own: P3 to P6 happen
  before B has done anything wrong.

So layout A stands. It is also smaller than it looks, because of the next point.

### 3.2 Why a rename is enough (the AAD check)

Every sealed item is bound to two things: the vault key (through the subkeys, `vault.ts:162-173`)
and an AAD string. Today the AAD string happens to be the storage name. Nothing requires that. If
the code keeps passing the **legacy name** as AAD and only stores the value under a new key, every
existing ciphertext still opens, with no key in memory during the move.

Every AAD user was checked:

| Item | AAD today | After |
| ---- | --------- | ----- |
| Vault key under PIN / phrase | fixed strings with the user id (`vault.ts:154-160`) | unchanged; not a storage name |
| Everything read with `vaultGet` / written with `vaultSet` (identity, token, ratchet, preview, peer key, contact names, language statistics) | the name (`vault.ts:313-355`) | the legacy name |
| Plaintext cache | name + `#sender:` + sender id (`plaintextCache.ts:41-43`) | legacy name + the same suffix. **Sender binding unchanged.** |
| Media | entry key `m.<hmac>` (`mediaCache.ts:52-107`, `vault.ts:360-393`) | unchanged; only the database name changes |

Is it safe that the AAD does not name the account? Yes. The account is already bound by the key:
each vault has its own random key, so account B cannot open or forge A's items. The AAD's job is to
stop one item being swapped for another inside one vault, and it still does that.

No new crypto is written. `seal`, `unseal`, `sealMedia` and `openMedia` do not change.

### 3.3 Names

```
localStorage, account item of user U (U = lowercase UUID):
    shroud.a.<U>.<legacy name without the leading "shroud.">
    shroud.a.<U>.transcription.languageStats        (the one legacy name without "shroud.")

    logical name (= legacy name = AAD)          storage key
    shroud.vault.<U>                             shroud.a.<U>.vault.<U>
    shroud.identity.<U>                          shroud.a.<U>.identity.<U>
    shroud.token.<U>                             shroud.a.<U>.token.<U>
    shroud.pt.<hmac>                             shroud.a.<U>.pt.<hmac>
    shroud.preview.<hmac>                        shroud.a.<U>.preview.<hmac>
    shroud.ratchet.<hmac>                        shroud.a.<U>.ratchet.<hmac>
    shroud.peer-key.<hmac>                       shroud.a.<U>.peer-key.<hmac>
    shroud.contact-names.<U>                     shroud.a.<U>.contact-names.<U>
    shroud.contact-names.published.<U>           shroud.a.<U>.contact-names.published.<U>
    transcription.languageStats                  shroud.a.<U>.transcription.languageStats
    shroud.token-hash         (clear)            shroud.a.<U>.token-hash
    shroud.device-anchor      (clear)            shroud.a.<U>.device-anchor
    shroud.kept               (clear, new)       shroud.a.<U>.kept
    shroud.wipe-pending       (clear)            shroud.a.<U>.wipe-pending

IndexedDB:      shroud-media.<U>      store "blobs", keys "m.<hmac>" as today
Cache Storage:  cache "shroud.device-removed", entry "/device-removed/<U>"
Unchanged:      shroud.session, shroud.last-active, every browser item in §2.2, sessionStorage
```

The mapping is mechanical and can be reversed, so the migration, the tests and any repair tool need
no table. The user id appears twice in a few keys (`vault.<U>`); that costs a few bytes and keeps
the rule to one line.

Each key grows by 39 characters. For 5,000 saved messages that is about 0.4 MB of the browser's
quota (roughly 5 million characters per origin). §5.6 covers a full store.

Nothing new becomes readable from a name: the user id is already in `shroud.vault.<uid>` and others
today. No message or contact id enters a name; the hashed part is unchanged.

**Account states.** Derived from storage on every read, never stored as one field:

| State | Rule |
| ----- | ---- |
| signed in | `shroud.session` names U |
| kept | not signed in, `shroud.a.<U>.kept` exists and `shroud.a.<U>.vault.<U>` is a valid record |
| being wiped | `shroud.a.<U>.wipe-pending` exists (this outranks the two above) |
| leftover | any key in U's namespace, or a database `shroud-media.<U>`, and none of the above |

Leftovers and accounts being wiped are erased on the next load, as today, but one account at a time.

### 3.4 New and changed modules

**`web/src/accountStorage.ts` (new).** Names and listing only. No crypto, no React, no imports from
the vault, so `vault.ts`, `session.ts`, `deviceWipe.ts` and the tests can all use it.

```ts
export const ACCOUNT_PREFIX = "shroud.a.";
export type KeyStore = Pick<Storage, "length" | "key" | "getItem" | "setItem" | "removeItem">;

/** Storage key of `logicalName` (a legacy name) for `userId`. */
export function accountKey(userId: string, logicalName: string): string;
/** The reverse. Null for anything that is not an account key. */
export function parseAccountKey(key: string): { userId: string; logicalName: string } | null;
/** Every storage key of one account, read before any is changed. */
export function accountKeys(userId: string, store?: KeyStore): string[];
/** User ids that own at least one key. */
export function storedAccounts(store?: KeyStore): string[];
export function mediaDbName(userId: string): string; // "shroud-media." + lowercase id

export type AccountState = "signed-in" | "kept" | "wiping" | "leftover";
export function accountState(userId: string, store?: KeyStore): AccountState;
export function keptAccounts(store?: KeyStore): string[];

/** Clear per-account facts that must be readable while locked. */
export function readTokenHash(userId: string): string | null;
export function writeTokenHash(userId: string, hash: string): void;
export function tokenHashes(): { userId: string; hash: string }[];
export function deviceAnchorFor(username: string): { userId: string; deviceId: string } | null;
```

`accountKey` lowercases the id and refuses anything that is not a UUID, so a bad id can never
build a key that collides with another account's prefix.

**`web/src/crypto/vault.ts` (changed).** The open vault already knows its user (`vault.ts:47-53`).
The storage functions map the logical name to the storage key themselves; callers keep passing the
logical name, which is also the AAD.

```ts
export function vaultGet(name: string): string | null;            // reads accountKey(open.userId, name)
export function vaultSet(name: string, value: string): boolean;
/** New: callers no longer touch localStorage with an account name. */
export function vaultRemove(name: string): void;
export function vaultHas(name: string): boolean;
/** New: for the plaintext cache, which seals with its own AAD. */
export function vaultRead(name: string, aad: string): string | null;
export function vaultWrite(name: string, value: string, aad: string): boolean;
/** New: logical names of the open account that start with `prefix` (cache statistics, redaction). */
export function vaultNames(prefix: string): string[];
```

`readRecord` / `writeRecord` use `accountKey(userId, "shroud.vault." + userId)`. `createVault`
first removes every sealed item in that namespace: they were sealed under the key it replaces and
can never open again (`vault.ts:206`, "Replaces any vault already there").

**`web/src/awaitingPhrase.ts` (changed).**

```ts
export function isAwaitingPhrase(userId?: string, store?: KeyStore): boolean; // any kept account when no id
export function awaitPhrase(userId: string): void;      // writes shroud.a.<U>.kept = ISO time
export function endPhraseWait(userId: string): void;    // removes it
```

`forgetAwaitingPhrase()` goes away; a removal wipes the named account instead.

**`web/src/session.ts` (changed).** `saveSession` writes the token hash and the device anchor into
the account's namespace. `clearSession` removes only the signed-in account's sealed token.
`loadDeviceAnchor(username)` scans the accounts.

**`web/src/deviceWipe.ts` (changed).**

```ts
export type WipeScope = {
  userId: string;
  /** True when this tab is signed in as `userId`: the tab is sealed and reloads at the end. */
  current: boolean;
  /** True when no other account stays in the browser: the browser-wide items go too. */
  last: boolean;
};
export function wipeScope(userId: string): WipeScope;
export async function beginWipe(scope: WipeScope): Promise<WipeInventory>;
export async function runWipeStep(step: WipeStepId, opts: { scope: WipeScope; token: string | null; inventory: WipeInventory }): Promise<StepResult>;
export async function findLeftovers(scope: WipeScope): Promise<Leftover[]>;
/** Wipes an account nobody is looking at (a kept account that was removed). No dialog. */
export async function wipeAccountQuietly(userId: string): Promise<Leftover[]>;
/** On load: finishes interrupted wipes and erases leftovers, one account at a time. */
export function finishWipesOnLoad(): Promise<void> | null;
```

**`web/src/deviceRemoval.ts` (changed).**

```ts
export type Removal = { userId: string | null; deviceId: string | null; reason: string | null };
export function signalDeviceRemoved(removal: Removal): void;
export function watchForRemoval(onRemoved: (removal: Removal) => void, skipUserId?: string): () => void;
export async function removedWhileClosed(): Promise<Removal[]>;
```

`userId: null` means "the push did not say" (an old server, §7.2).

**`web/src/storageMigration.ts` (new).** §5.

```ts
export type LoadMigration = { moved: number; deleted: number; pooled: number; failed: number };
/** Synchronous, first thing on load. Renames what needs no key. Safe to run again at any time. */
export function migrateOnLoad(store?: KeyStore): LoadMigration;
/** After a vault opened: claims this account's items from the legacy pool. */
export async function claimLegacyPool(userId: string, knownPeers?: readonly string[]): Promise<{ claimed: number; left: number }>;
/** Moves legacy media entries into the account's database. */
export async function migrateLegacyMedia(userId: string, mode: "all" | "opens-with-key"): Promise<{ moved: number; left: number }>;
```

**`web/src/crypto/mediaCache.ts` (changed).** `openDb()` opens `mediaDbName(open user)`. One open
handle at a time, closed when the vault closes or another account's vault opens.

---

## 4. Lifecycle

A and B are two accounts. "A's data" means A's namespace and A's media database. "Server" means
what the client asks of the server at that moment.

### 4.1 One account

| Event | Today | Target |
| ----- | ----- | ------ |
| **Login** (`Auth.tsx:113-131`, `session.ts:145-161`) | Writes `shroud.session`, the one token hash, the one anchor; ends the phrase wait for this user. | Same, but hash and anchor go into the account's namespace. The anchor lookup finds the account by username, so the login reuses this account's device even after another account signed in here. Other accounts are not touched. |
| **Phrase step** (`Auth.tsx:139-163`) | Opens the vault if there is one, checks the phrase, publishes keys. | Same. After the vault opens: `claimLegacyPool` (§5.4). |
| **Sign-up** (`SignUp.tsx:53-73`) | Session, pending identity, then the PIN creates the vault. | Same, in the new account's namespace. |
| **First PIN** (`vaultAccess.ts:119-135`) | Creates the vault, seals what waited. | Same. `createVault` clears sealed items left under an older vault of this account first. |
| **Unlock** (`vaultAccess.ts:138-176`) | Opens the vault, seals pre-vault plaintext. | Same, then `claimLegacyPool`. |
| **Lock** (`session.ts:235-241`) | Key and token leave memory. | Same. The media database handle closes too. |
| **Forgot PIN** (`Unlock.tsx:204-232`) | Server pepper deleted, PIN wrap dropped, `clearSession`: the account is kept. | Same. The account becomes *kept*: `shroud.a.<U>.kept` is written before `shroud.session` goes. |
| **PIN gone** (too many wrong PINs; `Unlock.tsx:148-157`) | Asks `session-status` first; if not removed, `clearSession`. | Same, asking with this account's hash. |
| **"Use a different account"** (`Auth.tsx:214-228`) | Server logout if the page has a token, then `clearSession`. With a vault the account is kept; without one nothing sealed exists and the next load sweeps. | Same rule per account. Without a vault the account's few clear keys (hash, anchor) are removed at once, not at the next load. |
| **14 idle days** (`session.ts:31-36`) | `clearSession` on load; the account is kept. | Same. |
| **Log Out** (`AppShell.tsx:2701`, `:2915`) | Wipes the origin. | Wipes this account (§4.3). |
| **Session ended (401 streak)** (`AppShell.tsx:1481-1482`) | Wipes the origin. | Wipes this account. |
| **Removed, tab unlocked** | 401 `DEVICE_REMOVED` or socket `auth.error` → wipe. | Same signal, which belongs to this account's token → wipe this account. |
| **Removed, tab locked / PIN setup / phrase step** | `session-status` on load, on focus, every 30 s (`deviceRemoval.ts:76-115`). | Same, with this account's hash. |
| **Removed, signed out and kept** | Probe with the kept hash (`App.tsx:75-79`); wipe through `finishWipeOnLoad` (`App.tsx:57-66`). | Probe with the kept account's hash; `wipeAccountQuietly`. |
| **Removed, no tab open** | Push → worker deletes databases, caches, subscription; marker; next load wipes before it renders. | Push names the account → worker deletes that account's media database and leaves a marker for that account → next load wipes that account before it renders (§7.2). |
| **Account deleted** | As removal, with `reason: account_deleted` and other wording. | Same, per account. |
| **Device-limit replacement** (`routes/auth.rs:349-364`) | The replaced device gets the removal signals. | Same, per account. |
| **Interrupted wipe** | `shroud.wipe-pending` → next load finishes it for the whole origin. | `shroud.a.<U>.wipe-pending` → next load finishes it for U only. |

### 4.2 Two accounts: A is kept, then B

| B's state / event | A's data | B's data | Notes |
| ----------------- | -------- | -------- | ----- |
| B logs in | untouched | created | A's hash and anchor stay. |
| B locked, unlocked, idle | untouched | — | A's hash is probed every 30 s while a tab is visible, whatever B is doing (§7.3). |
| B: Forgot PIN / PIN gone / different account / 14 days | untouched | B kept too | Two kept accounts. |
| B logs out | untouched | erased and verified | The dialog checks B's namespace and database only. The worker and push subscription stay (A still needs its wake-up). |
| B's session ended (401) | untouched | erased | |
| B removed or deleted (any state of B's tab) | untouched | erased | Signal is B's own token, or the probe with B's hash, or a push naming B. |
| B "Clear local cache" | untouched | B's messages, previews, media | |
| **A removed, B unlocked in a tab** | erased quietly in the background | untouched; B's tab is not sealed, not reloaded, not signed out | Found by the push naming A, or by the probe with A's hash. |
| **A removed, B locked** | erased quietly | untouched | Same. |
| **A removed, nobody signed in** (sign-in page open) | erased quietly | — | |
| **A removed, no tab open** | worker deletes `shroud-media.<A>` and leaves A's marker; the next load erases A's namespace before the first render | untouched | |
| A deleted | as removed | untouched | |
| A logs in again (B signed out or kept) | A's vault opens with the phrase; `kept` is removed; A's device is reused | untouched | |
| A logs in again while B is signed in | not possible without signing B out first; the sign-in page is only reached without a session (`App.tsx:112-122`) | | unchanged |
| A's wipe was interrupted | finished on the next load, for A only | untouched | A newer login as B no longer cancels it. Today a session makes the load skip the leftover (`deviceWipe.ts:133`). |

### 4.3 What a wipe of account U removes

Same six rows as today (`deviceWipe.ts:26-35`), same order, each safe to repeat.

| Step | Scope `current` (this tab is signed in as U) | Scope not `current` (U is kept; quiet wipe) |
| ---- | --------------------------------------------- | -------------------------------------------- |
| begin | Seal the tab. Close the vault. Remove `shroud.session`, `shroud.last-active`, U's sealed token and token hash and `kept`. Clear sessionStorage. Write `shroud.a.<U>.wipe-pending`. Count. Tell other tabs `{ type: "wipe", user: U }`. | Do not seal. Remove U's token hash and `kept`. Write the marker. Tell other tabs. |
| session | `api.logout` with the token if the page has one. | nothing (no token) |
| messages | U's `pt.` and `preview.` keys | same |
| media | delete `shroud-media.<U>` | same |
| keys | U's `vault.`, `identity.`, `ratchet.`, `peer-key.`, `boxauth.`, `token.`, `token-hash` | same |
| settings | the rest of U's namespace (anchor, contact names, language statistics); notifications on screen; sessionStorage; **the browser items of §2.2**; and, when `last`: cookies, the push subscription, the worker, every cache but the Whisper weights and unresolved markers | the rest of U's namespace; when `last`: the same extras, and the browser items |
| verify | No key in U's namespace but the marker. No database `shroud-media.<U>`. No session naming U. When `last`: all of today's checks (`deviceWipe.ts:386-411`) plus "no account key of anyone, no legacy pool". Then the marker goes. | same |

Rule for the browser items: they go when the **signed-in** account is wiped, and when the **last**
account is wiped. They stay when a kept account is removed while someone else is using the browser.
That keeps "nothing of B is left" literal for B's own logout, and does not reset B's theme and
notification settings because A was removed (D3).

`shroud.username-kdf`: U's digest is not known at wipe time (it is a hash of the username under a
server parameter), so the list is reset whenever the browser items go. The only cost is one extra
legacy digest on the next login (`crypto/username.ts:114-121`).

### 4.4 Multiple tabs

| Situation | Behaviour |
| --------- | --------- |
| Tab 1 wipes U (`current`). Tab 2 is signed in as U. | Tab 2 hears `{ wipe, U }`, seals and reloads, as today. |
| Tab 1 wipes kept A quietly. Tab 2 is signed in as B. | Tab 2 hears it and does nothing but re-render: nothing of B changed. |
| Two tabs find the same removal. | The marker is the lock: the tab that writes `wipe-pending` first runs; the other sees it and waits for the broadcast. A wipe run twice is harmless (every step is safe to repeat). |
| The worker picks one tab for a removal (`sw.js:116-126`). | Unchanged. That tab wipes the named account; if it is not this tab's account, quietly. |
| A tab on an old build is still open. | §5.7. |

### 4.5 Three accounts

Nothing changes with a third. A and B kept, C signed in: each has its namespace, database, hash,
anchor and marker. The probe asks for every hash it holds, at most 5 per round (the limit is 60 per
minute per IP, `docs/server-plan.md:609`). The legacy pool rules (§5.4) are written for any number.

### 4.6 What the layout would allow later (not built)

- A list of kept accounts on the sign-in page, each with "Remove from this browser" (D5).
- Choosing a kept account to sign in to, with its username filled in.
- Switching by PIN only would need the sealed token to stay with a kept account. Today
  `clearSession` removes it (`session.ts:261-264`) and this plan keeps that.
- Two accounts unlocked at once would need more than storage: one open vault (`vault.ts:55`), one
  session pointer and one set of lock flags per tab are all single today.

---

## 5. Migration

### 5.1 Principles

1. Never delete something a build at `f8f72206` would have kept.
2. Never keep something readable that `f8f72206` would have erased.
3. Every move is: write the new key, read it back, then remove the old key. A crash between the
   two leaves both; the next run sees the new one and only removes the old.
4. No journal. Each run looks at storage and does what is still to do. It runs on every load and
   after every unlock, for as long as legacy code exists.
5. A legacy-named item is always newer than a namespaced item of the same logical name, because the
   new build never writes legacy names. So when both exist and the contents differ, **the legacy
   one wins** (an old tab or a rolled-back build wrote it after the last migration).
   This only holds if the new build never leaves an older legacy copy beside a newer one of its
   own. So `vaultSet`, `vaultWrite` and `vaultRemove` also remove the legacy twin of the name they
   write (for `transcription.languageStats`, only if it opens with the open vault's key, because
   that name is not hashed and may be another account's). Otherwise an item that could not be moved
   for lack of space could later put an old ratchet state back.

### 5.2 Order on load (`migrateOnLoad`, synchronous, before anything else reads storage)

Called from `main.tsx` in place of line 16, before `finishWipeOnLoad`.

1. **Old tabs out.** If any legacy account key exists, post `"wipe"` on the old channel
   `shroud.device-wipe` (§5.7).
2. **Old interrupted wipe.** If `shroud.wipe-pending` exists **and there is no `shroud.session`**:
   that build was erasing everything it knew. Remove every legacy account key and mark the legacy
   media database for deletion. Then remove the marker. Namespaces are not touched: that build did
   not know them. With a session the marker is stale (a newer sign-in outranks it,
   `deviceWipe.ts:133`, and `finishWipeOnLoad` leaves it behind on purpose): remove only the marker.
3. **Old leftovers.** Today's rule (`deviceWipe.ts:129-137`), made safe for a half-finished move.
   Erase the legacy account keys only if **all** of these hold: no `shroud.session`; no
   `shroud.awaiting-phrase` whose vault record exists under the legacy **or** the new name; no kept
   account in any namespace; no `shroud.legacy-pool`. Without the last two, the pool of two kept
   accounts, or the rest of a move that stopped after step 6, would be erased on the next load.
4. **Who is here.** `S` = the user in `shroud.session`, if any. `K` = the user in
   `shroud.awaiting-phrase`, if its vault record exists under the legacy **or** the new name (a
   move that stopped after the vault was renamed must still find it). Decide here, before anything
   moves, which accounts stay. Write `kept` for them, and `shroud.legacy-pool` if there are two or
   more vaults, **first**: a namespace with a vault and no `kept` counts as a leftover (§3.3).
5. **Named items.** For every legacy key that ends in a user id (`vault`, `identity`, `token`,
   `contact-names`, `contact-names.published`): move it to that user's namespace. Having passed
   steps 2 and 3, `f8f72206` would have kept all of them.
   Every user who has a valid legacy vault record and is neither `S` nor `K` gets `kept` set
   (in step 4, before its vault moves). This is
   the mixed case of §1.2: a second account's sealed data that sat beside a session. Without the
   mark it would count as a leftover and be erased (principle 1).
   A user with named items but no vault record, who is not `S`, is a leftover: sealed items that
   nothing can open, or pre-vault plaintext. It is erased on this load (principle 2). The phrase
   re-creates the identity at the next login.
6. **The single-slot items.** `shroud.token-hash` → `S`, else `K`. `shroud.device-anchor` → `S` if
   its username matches the session's, else `K`. `shroud.awaiting-phrase` → `shroud.a.<K>.kept`
   with the current time.
7. **Pre-vault plaintext.** Clear `shroud.preview.<owner>.<peer>` and `shroud.ratchet.<owner>.<peer>`
   go to their owner's namespace if the owner is `S` (the first unlock seals them, as today), else
   they are deleted. Clear `shroud.pt.<message id>` goes to `S` (today the first account to unlock
   takes them, `vaultAccess.ts:258`), and is deleted when nobody is signed in. `shroud.pin.<uid>`
   stays where it is.
8. **Hashed names** (`pt`, `preview`, `ratchet`, `peer-key`, `boxauth`, and
   `transcription.languageStats`): see §5.4.
9. **Media**: see §5.5. Async; started here, finished later.

### 5.3 Why this needs no key

Steps 5 and 6 read the owner from the name or from the session. Step 8 is the only hard part: a
hashed name carries no owner, and neither does the sealed value.

### 5.4 Hashed names: one owner, or the pool

**One vault in the browser.** Count the valid vault records (after step 5). If there is exactly
one, of user U, every hashed item is U's or is garbage: an item sealed under any other key can
never be opened again, because that key's record is gone. So all hashed items move to U's
namespace, with no key, even while U is locked or kept. Garbage moves with them and is erased with
U. This is by far the usual case.

**Two or more vaults.** Ownership cannot be decided without a key. The items stay under their
legacy names as the **legacy pool**, and `shroud.legacy-pool` records who may own them:

```ts
type LegacyPool = { v: 1; candidates: string[]; claimed: string[] };
```

After a vault of U opens (`claimLegacyPool`, called from `unlockWithPin`, `setPin` and the phrase
step, next to `sealLegacyStorage`):

| Kind | How U claims it |
| ---- | --------------- |
| `preview`, `ratchet`, `peer-key`, `boxauth`, language statistics | Try to open it with U's key and the legacy name as AAD. It opens → it is U's → move it. This is exact. |
| `pt` | The AAD holds the sender, which the name does not show. Try: the bare name (old unbound records), `#sender:<U>`, and `#sender:<P>` for every peer P that U knows: the `peer` in U's previews (claimed first), the keys of U's contact book, and `knownPeers` from the shell's contact and conversation lists. First hit → move. |
| media | Try `openMedia` with the entry key. It opens → move the entry to `shroud-media.<U>`. Exact. |

`claimLegacyPool` runs once at unlock, and once more when the shell has loaded its lists (they add
peers). Then U is added to `claimed`.

A hit on a `pt` item costs one AES-GCM try per candidate sender. 5,000 items and 50 contacts are
250,000 small decryptions: a few seconds in the worst case, done in slices so the page stays
responsive. **Unverified:** the real cost; measure it in step 3.

What is left in the pool after every candidate has claimed is garbage, or a saved message whose
sender U no longer knows. It is **not** deleted then. It goes when the last candidate account
leaves the browser (D4). Reason: principle 1.

The pool is also the fallback when a rename cannot be done (§5.6).

**Reads fall through.** While `shroud.legacy-pool` exists, `vaultGet`, `vaultRead` and the media
read look under the legacy name when the namespaced key is missing, and move the item on a hit. A
hashed name computed under U's name key that exists in the pool is U's (it is an HMAC under U's
key), so this needs no trial. It keeps a claim that is still running from showing as "message
missing". The one exception is `transcription.languageStats`: its name is the same for every
account, so it moves only if it opens with U's key.

**Wipes and the pool.**

- U logs out (unlocked): `claimLegacyPool(U)` runs first, so U's items are in its namespace and go
  with it. U leaves `candidates`.
- U is wiped while locked or kept: U's unclaimed items stay in the pool. Their key is gone with U's
  vault record, so they can never be read. U leaves `candidates`.
- `candidates` empty → the pool is deleted.

### 5.5 Media

IndexedDB cannot rename a database. Entries are moved one batch at a time: put a batch into
`shroud-media.<U>`, wait for that transaction to complete, then delete the batch from
`shroud-media`. A crash leaves an entry in both; the next run puts it again (same key, same bytes)
and deletes the old one.

- One vault: `migrateLegacyMedia(U, "all")`. No key needed, runs while locked.
- Two or more vaults: `migrateLegacyMedia(U, "opens-with-key")` after U unlocks.
- Clear pre-vault entries (keys that are not `m.<64 hex>`) are deleted, as today
  (`mediaCache.ts:160-185`).
- The legacy database is deleted when it is empty, or when the pool is deleted.
- Reads fall through to the legacy database while it exists, as for localStorage.

### 5.6 Failures and crash points

| Crash or failure | State left | Next run |
| ---------------- | ---------- | -------- |
| After writing a new key, before removing the old | both exist, same content | removes the old |
| Between two items | some moved, some not | continues |
| After `kept` is written, before `shroud.awaiting-phrase` is removed | both | removes the old note |
| During step 2 or 3 (erasing legacy) | marker still there | erases again |
| localStorage full on a `setItem` | the item stays under its legacy name | The run stops moving that kind and writes `shroud.legacy-pool` with the known candidates. Reads fall through (§5.4). The next load tries again. A move writes before it removes, so it needs room for one item; the 39 extra characters per moved item add up, and a nearly full store can run out part-way. The rest then stays in the pool until space is freed ("Clear local cache"). Nothing is lost. |
| IndexedDB quota on a batch | the batch stays in the legacy database | retried on the next load; reads fall through |
| `indexedDB.databases()` missing | cannot list databases | The migration does not need it: it knows both names. |
| A vault is locked or kept | nothing needs its key in the one-vault case | pool case: waits for that account's unlock |
| The page is closed during the async media move | some entries moved | continues |

### 5.7 Old tabs, old worker, rollback

**An old tab is open while a new tab migrates.** An old tab holds a vault in memory and writes
legacy names. If it kept running next to a new tab of the same account, both would advance the
same ratchets in different places. So `migrateOnLoad` step 1 posts `"wipe"` on the old channel.
An old tab answers that by stopping all writes and reloading (`deviceWipe.ts:268-277`); it deletes
nothing itself. The reload fetches `index.html` with `no-cache` (`web/nginx.conf.template:138-140`; `sw.js` too, `:153-155`),
so it comes back on the new build.

New tabs must not reload each other this way. They listen on the old channel only to follow a real
logout from an old tab: on `"wipe"` they check `shroud.session`. A real old wipe has already removed
it (`deviceWipe.ts:290-298` runs before `:316`); the migration's signal has not. Session still
there → ignore. Session gone → stop writing and reload.

If an old tab still wrote something before it reloaded, principle 5 handles it on the next run.

**An old worker with a new page.** Until the browser updates `sw.js`, a removal push with no tab
open is handled the old way: every database is deleted and the old marker is left. The page treats
the old marker as "the push did not say who" (§7.2). The cost is the other accounts' cached media
(photos, clips and voice notes download again, `mediaCache.ts:160-163`). To shorten this window the
new page calls `registration.update()` once per load.

**A new worker with an old page.** The worker's message gains fields the old page ignores. The old
page wipes everything, as it always did.

**Rollback to an older build.** An old build does not know the `shroud.a.` names. It sees
`shroud.session` but no vault, so it shows the welcome page (`session.ts:139`). Its load sweep does
not match the new names (`deviceWipe.ts:53-73`, `:136`), so nothing is deleted by loading it. Data
is lost only if someone logs in **and logs out** on the old build: its wipe removes every key
(`deviceWipe.ts:361`). That is today's behaviour and cannot be changed from here.
If someone signs in on the old build, it creates a second vault for the same account under legacy
names. Rolling forward finds two vault records for one user. Rule: the legacy one is the live one
(principle 5; it also holds the valid PIN guard, since the server keeps one per device). The
namespace's older sealed items are moved aside to `shroud.a.<U>.old.<n>.…` and kept until the
account is wiped. Reading them back is not planned (they can only be opened through that vault's
phrase wrap, and the hashed names cannot be recomputed); it is listed here so nobody deletes them
in haste.

### 5.8 When the old-layout code may go

The migration, the old channel, the legacy pool and the read fall-through can be removed when all
of these hold:

- The new layout has been the deployed build for longer than the longest time a browser may stay
  away and still hold data that matters. There is no hard limit today (a kept account waits for
  ever, D2). Suggested: one year, or the limit chosen in D2 plus a margin.
- The removal of the legacy code replaces it with one line that erases legacy-named keys on load
  only if that is acceptable to the owner at that time (it is data loss for a browser that slept
  through the whole window).

---

## 6. Threats and privacy

### 6.1 What becomes newly visible

Someone who can read this browser's storage (another person at the computer, a copied profile)
sees, compared with `f8f72206`:

| Fact | Today | After |
| ---- | ----- | ----- |
| The user id of each account stored here | yes (`shroud.vault.<uid>`, `shroud.identity.<uid>`, …) | yes, now in every key of the account |
| How many saved messages, chats, sessions and pinned contact keys **each** account has | only the totals for the browser | per account. This is the one new fact. |
| How much media each account has | total | per account (one database each) |
| Username of a stored account | the last one that signed in (`shroud.device-anchor`) | one per stored account |
| That two accounts used this browser | yes when two vault records exist | yes |
| Message ids, contact ids, who talks to whom | no | no (the hashed part of every name is unchanged) |
| Any content | no | no |

No offline guess becomes possible that is not possible today. Opening a vault still needs the PIN
and the server's pepper (ten tries), or the phrase (`vault.ts:14-22`). The hashed names stay keyed
by a secret from the vault key, so a name cannot be tested against a guessed message or contact id.

### 6.2 Security properties, one by one

| Property | Kept? | How |
| -------- | ----- | --- |
| No plaintext at rest | yes | No value is rewritten. Pre-vault plaintext that belongs to nobody signed in is erased on load (§5.2 steps 5 and 7), which is stricter than today. |
| No ids in names | yes | §3.3 |
| AAD binding | yes | The legacy name stays the AAD (§3.2). A test opens old ciphertext under the new key (§10). |
| Sender binding in the plaintext cache | yes | Suffix unchanged. The claim step tries senders but never stores a value under another AAD. |
| No hand-rolled crypto | yes | No primitive, mode or derivation is added. |
| A wipe cannot be undone by a late write | yes | The tab that wipes its own account is sealed (`storageSeal.ts`), as today. A quiet wipe of a kept account has no tab writing into it: only a tab unlocked as U writes U's keys. |
| Removal is prompt | yes, and better | Every stored account is asked about, not only the last one that signed in (P5). The push names the account. |

### 6.3 Shared computers

- A kept account stays until its phrase is entered, it is removed from another device, or the
  site's data is cleared in the browser. This is `f8f72206`'s behaviour. The plan adds no time
  limit (D2). The button (D5) is a later task of its own.
- While A is kept, the server still sends A's notifications to this browser, and the worker shows
  them, whoever is signed in. With "show sender" on they name the sender. This also exists at
  `f8f72206`. Step 8 makes them neutral when they are not for the signed-in account (D6).
- B never sees that A was removed (the quiet wipe shows nothing).

### 6.4 Stale data

| Could stay behind | Why it is acceptable, or what removes it |
| ----------------- | ---------------------------------------- |
| A kept account that never comes back | D2 |
| Pool items of an account that was wiped while locked (§5.4) | Their key is destroyed with the vault record. Removed when the pool is (D4). |
| Items moved aside after a rollback (§5.7) | Go with their account. |
| A removal marker for an account that is no longer here | Dropped by the load that finds no such account. |

### 6.5 The "nothing is left" guarantee

Today the dialog may say "This browser is clear" only after it has re-read every store
(`deviceWipe.ts:371-381`). After this plan it says so **for one account**, and proves this:

1. No localStorage key starts with `shroud.a.<U>.` (the marker excepted, and removed last).
2. `shroud.session` does not name U.
3. No database `shroud-media.<U>` (from `indexedDB.databases()`, or from the delete call's own
   result where that is missing, as today `deviceWipe.ts:197-198`, `:395-398`).
4. No removal marker for U.
5. When U was the signed-in account: sessionStorage is empty, no notification is on screen, the
   browser items are gone.
6. When U was the last account: every one of today's checks, plus no account key at all and no
   legacy pool.

The check is a prefix test, so it cannot miss an item kind that is added later: a new kind is
either in the namespace (and covered) or it fails the "names" test in §10.

What the check does not claim: that the legacy pool holds nothing sealed by U (§5.4). That can
only be the case in a browser that mixed two accounts before this plan.

---

## 7. Server and service worker

### 7.1 Server: the removal push names its target (step 1)

`push/payload.rs:236-242` becomes:

```json
{ "v": 1, "kind": "device_removed", "user": "<user uuid>", "device": "<device uuid>" }
```

plus `"reason": "account_deleted"` as today. `RemovedDeviceWake` already holds the device id
(`push/mod.rs:137-145`); it gains the user id. The three callers have it
(`routes/devices.rs:217-242`, `routes/auth.rs:349-364`, and the account deletion at `:743-759` and `:866`).

- Nothing new is stored. The push body is encrypted to the browser (RFC 8291), so the push service
  does not see the ids. The browser knows both ids already.
- Old web clients ignore unknown fields (`sw.js:61-64`, `:105-106`). The Android app receives the
  same body through UnifiedPush (`routes/push.rs:1-11`); its parser reads only `kind` for a removal
  (`PushContents.isDeviceRemoval`), which `PushContentsTest` and `PushDispatcherTest` check with the
  new fields.
- The APNs payload is not changed.
- Tests to update: `push/payload.rs:550-555`, `tests/api_notifications.rs:1572`, `:1834`, `:2345`.
- Docs: `docs/server-plan.md` near line 859.

No change to `session-status`, the 401 body or the socket. No migration.

### 7.2 Service worker (step 6)

```
push kind device_removed
  user in payload?
    yes: marker  cache "shroud.device-removed", entry "/device-removed/<user>"
                 body { "device", "reason" | null, "at" }
         tell one tab: { type: "shroud.device-removed", user, device, reason }
         no tab open: delete database "shroud-media.<user>" only
         do not unsubscribe, do not delete other caches
    no (old server): exactly today's behaviour (sw.js:105-146), old marker entry
  always: close notifications on screen, show the neutral one
```

On load (`removedWhileClosed`), for each marker:

| Marker | Account still here? | Server answer for that account's hash | Action |
| ------ | ------------------- | ------------------------------------- | ------ |
| names U | no | — | drop the marker |
| names U | yes | removed | wipe U (reason from the server) |
| names U | yes | not removed, and the marker's device is U's current device | drop the marker (a newer login; today's rule, `deviceRemoval.ts:258-261`) |
| names U | yes | not removed, other device | drop the marker |
| names U | yes | no answer (offline) | wipe U (the marker is trusted offline, as today) |
| names nobody | one account stored | as today | as today |
| names nobody | several stored | ask for each hash; wipe those the server says are removed | If the server cannot be reached: keep the marker, render the sign-in or lock screen, ask again (D7). |

A signed-in account that is to be wiped gets the dialog before the first render, as today
(`main.tsx:28-39`). A kept account is wiped quietly before the first render.

### 7.3 Asking for every account

`watchForRemoval` (`deviceRemoval.ts:76-115`) asks for every stored token hash except the one of an
account that is unlocked in the shell (the shell hears its own 401). It runs in every state of the
page, the shell included. Today it runs only outside the shell (`App.tsx:74-79`).

### 7.4 The push subscription is shared (step 6, and step 9)

One browser has one subscription. Rules:

- A wipe unsubscribes and unregisters the worker only when the last account leaves.
- Turning notifications off, or a sync that finds them off, deletes this account's row on the
  server but does not call `unsubscribe()` on the browser while another account is stored
  (`push.ts:108-117`, `:182-188` do today). Otherwise B's switch would cut A's wake-up.
- B's registration is refused with `409 PUSH_TOKEN_IN_USE` while A's server session is live (P10).
  Settings must say so instead of "notifications are on" (§8).

Step 9 (D1) closes the gap that B cannot be woken while A holds the endpoint: a second table,
`web_push_wake_subscriptions (device_id PK, endpoint, p256dh, auth, updated_at)`, with **no**
unique index on the endpoint; `PUT /push/web/wake-subscription` (session, same endpoint checks as
`routes/push.rs:266-281`); read by `RemovedDeviceWake` when the device has no main subscription;
deleted by logout and by removal. Only `device_removed` is ever sent to it. Someone who registers
another browser's endpoint there gains nothing: the only push it can cause is its own removal
notice, which that browser shows as a neutral line and ignores (no account matches).

---

## 8. UI copy, design and accessibility

No new screen. Copy changes so that no text claims the whole browser when only one account is
meant. The wording is the same whether or not another account is kept, so it reveals nothing.

| Place | Today | Proposed |
| ----- | ----- | -------- |
| Logout confirmation (`LogoutDialog.tsx:46-50`) | "Everything Shroud keeps in this browser is deleted: messages, photos and voice notes, your encryption keys and settings. …" | "Everything Shroud keeps for this account in this browser is deleted: messages, photos and voice notes, your encryption keys and settings. …" (rest unchanged) |
| Wipe dialog title, running (`DeviceWipeDialog.tsx:230-234`) | "Clearing this browser" | "Clearing your account from this browser" |
| Wipe dialog title, done | "This browser is clear" | "Your account is cleared" |
| Wipe dialog subtitle | "Removing everything Shroud stored for @name." / "Nothing from @name is left on this device." | unchanged (already per account) |
| Screen-reader announcement (`DeviceWipeDialog.tsx:140`) | "This browser is clear. Nothing from your account is left on it." | "Your account is cleared. Nothing from it is left on this browser." |
| Failure text (`:236`) | "… clear this site’s data in your browser settings." | unchanged. Add when another account is stored: nothing (do not reveal it). |
| Settings › Data and Storage (`PreferencesViews.tsx:100-129`) | counts for the browser | counts for this account; copy unchanged |
| Settings › Notifications, when the endpoint is held by another account (409) | shows "open only" | "Notifications while Shroud is closed are in use by another account on this browser. You get them while Shroud is open." (for good: step 9 only carries the removal notice, not message notifications). Built in step 6. |
| Worker notice for a removal push (step 6) | "This browser was signed out." | "An account was signed out of this browser." (the same words whether or not another account is kept) |
| Worker notification for a push that is not for the signed-in account (step 8) | sender name, "New message" | title "Shroud", body "New activity in another account" |

The quiet wipe of a kept account shows nothing and announces nothing. That is deliberate (§6.3).

**Design file.** `design/webclient.quill`, through Quill only (`docs/agent-rules/design-sync.md`).
Frames to change, by purpose (their names were not looked up: **unverified**; the account-deletion
plan exported the web wipe frames as `web-wipe-account-deleted` and siblings in
`docs/account-deletion/`):

- the logout confirmation dialog (body text);
- the wipe dialog in its states: logout running, logout done, session ended, removed, account
  deleted, failed (title text in running and done);
- Settings › Notifications: the new "in use by another account" state;
- nothing for Data and Storage (same copy).

D5 is a later task: the sign-in page gains a "kept chats" row and needs new frames; that is a
separate piece of work.

**Accessibility.** The dialog keeps `role="alertdialog"`, its focus trap and its live region
(`DeviceWipeDialog.tsx:189-213`, `:298-300`). The new titles are longer: check that they wrap at
320 px width and at 200 % text size. The new Notifications line must be text, not colour only.
Reduced motion is unchanged.

---

## 9. Work steps

Each step can ship alone. After every step the client is at least as safe as at `f8f72206`:
no step loses data that build would keep, and no step keeps data that build would erase on a
removal. Tests are written first in every step. Web tests are `*.selftest.ts` scripts run by
`web/scripts/selftest.mjs`; baseline at `f8f72206`: 56 passed, 0 failed.

Commit messages follow `.cursor/rules/git-commits.mdc`. No AI attribution.

### Step 1 — Server: removal push names account and device

**Built** in `3b9a820a`.

- **Files:** `server/crates/shroud-server/src/push/payload.rs` (`web_device_removed`),
  `push/mod.rs` (`RemovedDeviceWake`, `send_removal_wakes`), `routes/devices.rs`, `routes/auth.rs`
  (the callers), `docs/server-plan.md`.
- **Tests first:** in `push/payload.rs` tests, `web_device_removed` carries `user` and `device`,
  with and without `reason`. In `tests/api_notifications.rs`: removing a device, replacing one at
  the device limit, and deleting the account each record a wake whose payload names the right
  user and device. Old-client check: the payload still has `v` and `kind` unchanged.
- **Accept:** `cargo test --workspace`, `cargo clippy --all-targets -- -D warnings`,
  `cargo fmt --check` clean. Android parser checked (§7.1).
- **Browser check:** with today's web build, remove a browser from another device: it still wipes.
- **Risk:** low. **Rollback:** revert; clients treat a missing `user` as "did not say".
- **Commit:** `TASK: Name the account and device in the Web Push that tells a removed browser to wipe.`

### Step 2 — Web: one door to account storage (no behaviour change)

**Built.** What was built differs from the text below in these points:

- A sixth function, `vaultRaw(name, userId?)`, returns the stored value as it is (sealed, or
  pre-vault plaintext). The pre-vault identity, the old PIN hash and `sealLegacyStorage` need it.
- `vaultRemove`, `vaultHas`, `vaultRaw` and `vaultNames` take an optional `userId`: left out, the
  open vault's account. While locked they still work, because today's callers remove and list
  without a key. With no account known, or `null`, an item is looked up under its legacy name and
  a listing covers every account's items, as before. `clearSession` passes `null` on purpose, so it
  still removes every account's sealed token (P11) in the same order. Step 3 narrows it.
- `parseAccountKey` reads the owner from names that end in a user id (`vault`, `identity`,
  `token`, `contact-names`, `contact-names.published`, `pin`). For hashed names, pre-vault
  names and `transcription.languageStats` it returns `userId: null`, because the name does not
  say. It never guesses. It returns null for browser items and for the clear single-slot items
  (`token-hash`, `device-anchor`, `awaiting-phrase`, `wipe-pending`), which step 3 handles.
- `accountKey` refuses a non-UUID id and also a name that is no account item.
- The legacy PIN hash `shroud.pin.<uid>` goes through the vault functions too. §2.1 keeps it
  under its legacy name, so step 3's `accountKey` must return `shroud.pin.` names unchanged.
- Still outside the vault functions, on purpose: `shroud.session`, `shroud.last-active` and
  the browser items of §2.2; the clear single-slot items (`session.ts`, `deviceRemoval.ts`,
  `awaitingPhrase.ts`, `deviceWipe.ts`), which step 3 moves into `accountStorage.ts`; and the
  whole-origin wipe in `deviceWipe.ts`, which steps 3 and 4 change.

- **Files:** `web/src/crypto/vault.ts` (add `vaultRemove`, `vaultHas`, `vaultRead`, `vaultWrite`,
  `vaultNames`; the vault record at `:82`, `:94`), and the callers that touch `localStorage` with
  an account name: `crypto/plaintextCache.ts:99`, `:124`, `:142`, `:180`, `:188-223`;
  `crypto/messageCrypto.ts:70`; `contactNames.ts:44`; `crypto/store.ts:20`, `:29`, `:52`, `:87`;
  `voice/language.ts:172-216`; `crypto/vaultAccess.ts:64`, `:194`, `:201-273`; `session.ts:150`,
  `:261-264`. New `web/src/accountStorage.ts` with `accountKey` **returning the legacy name** for
  now.
- **Tests first:** `accountStorage.selftest.ts`: `accountKey`/`parseAccountKey` round-trip; a bad
  id is refused. `storageNames.selftest.ts`: run a scripted session (save identity, session,
  ratchet, preview, plaintext, peer key, contact names, statistics) and assert every key in
  localStorage is on an allow-list; fails when a new kind is added without a decision.
- **Accept:** all selftests pass; storage after the scripted session is byte-for-byte what
  `f8f72206` writes (golden snapshot of key names). As built, the snapshot
  (`storageNames.snapshot.json`, recorded at `3b9a820a`, whose web app code equals `f8f72206`; only a selftest differs) logs
  every write and delete in order, with clear values and the AAD each sealed value opens under.
- **Browser check:** sign in, send, lock, unlock, log out; nothing differs.
- **Risk:** low; it is a refactor. **Rollback:** revert.
- **Commit:** `TASK: Route every read and write of account storage in the web client through the vault module.`

### Step 3 — Web: the new layout and the migration

Split in two on 2026-12-07, each with its own review and commit: **3a** localStorage (built,
`6c3732a3`), **3b** the media database per account and its migration (built; its tests use the
`fake-indexeddb` dev dependency). As built, 3a differs from the text below in these points:

- **When it runs.** `migrateOnLoad` runs from `storageBoot.ts`, the first import of `main.tsx`,
  not from `main.tsx`'s body: `session.ts` reads storage while it is imported (14 idle days sign
  out there), before any statement of `main.tsx` runs.
- **No account is erased by the migration itself.** An account with named items but no vault,
  who is not signed in, has them moved to its own namespace, not deleted (§5.2 step 5). Clear
  `preview.<owner>.<peer>` and `ratchet.<owner>.<peer>` go to their owner's namespace, whoever it
  is (step 7). Such a namespace is a leftover and is erased by `finishWipeOnLoad` at the moment
  `f8f72206` would have swept it: on a load without a session. This keeps principle 1 literal.
- **Clear `pt.<message id>`** goes to the signed-in account, else the kept one, else it stays
  where it is (step 7 said: deleted when nobody is signed in).
- **An older build's interrupted wipe, and old leftovers** (§5.2 steps 2 and 3): the migration
  leaves them alone and `finishWipeOnLoad` sweeps the whole browser, as today. The wipe is still
  whole-origin in 3a, so there is nothing per account to spare yet; step 4 makes the marker per
  account. A stale marker beside a session is removed (today it stayed).
- **Single slots** (§5.2 step 6): when nobody is signed in or noted as waiting, but exactly one
  vault is stored, the token hash and device anchor go to that vault's account.
- **The leftover rule** (`deviceWipe.ts`): with a kept account or a legacy pool present, only the
  namespaces nobody keeps are erased, one at a time; browser items, databases and caches stay.
  With none, the whole browser is swept, as before.
- **Removal check:** it asks with the signed-in account's hash, else the most recently kept one's.
  `forgetAwaitingPhrase` (`App.tsx:63`) still unmarks every kept account, as the one note did:
  until step 5 names the account, a removal of a signed-out browser wipes everything (P3, P4).
- **`clearSession`** removes only the signing-out account's sealed token (P11). A sign-out without
  a vault does not remove the hash and anchor at once; the next load's leftover rule does.
- **The legacy PIN hash** `shroud.pin.<uid>` keeps its name: `accountKey` returns it unchanged.
- **Claiming** (`claimLegacyPool`) runs at the end of `sealLegacyStorage` (every vault opening),
  and again from the shell once its chats and contacts are loaded. It is not sliced; its cost is
  still unmeasured (§5.4).
- **Not covered in 3a:** §10.3 "B logs out before A returns" and "B removed while locked" need the
  per-account wipe of step 4. §10.4 "a media batch" belongs to 3b.
- **Fixtures:** `web/src/storageMigration.fixtures.json`, written by
  `web/scripts/legacyStorageFixtures.ts` running against the `f8f72206` sources.
- **Browser check (3a), 2026-12-07:** a profile filled by the `f8f72206` build (A kept with
  chats, C signed in with chats, both with the same peer) loaded under the new build: only
  namespaced account keys plus the pool; C unlocked and claimed exactly its five items; C's chat
  and a new message over the moved ratchet worked both ways; C signed out (two kept accounts, a
  reload erased nothing); A signed in with the phrase, claimed the rest, the pool record went,
  and A's chats were all there. Media was not part of it (3b).

As built, 3b differs from the text below in these points:

- **Where the move lives.** The IndexedDB work is `moveLegacyMedia` in `crypto/mediaCache.ts`;
  `storageMigration.ts` has `migrateLegacyMedia(userId)`, which picks the mode by counting vault
  records (one, and it is this account's: `"all"`; else `"opens-with-key"`, only while its vault
  is open), `migrateMediaOnLoad` and `claimLegacyMedia`.
- **When it runs.** On load from `main.tsx`, after `finishWipeOnLoad` and only when no removal
  marker was found, so it never reopens a database a wipe is deleting; only with one vault. At
  every vault opening from `sealLegacyStorage`, not awaited: the unlock does not wait for the
  copy. Batches of 4 entries (a sealed video is up to 25 MB).
- **Clear pre-vault entries** stay where they are until a vault opens, then go
  (`dropUnsealedMediaBlobs`, as before; it now looks only at the legacy database, the only place
  they can be). The legacy database is deleted once it holds nothing.
- **Never created by a read.** Looking for the legacy database opens it without a version and
  aborts the open if it would create it. An empty one with no store is deleted.
- **Writes and deletes drop the legacy twin**, as in local storage: `saveMediaBlob` and
  `deleteMediaBlobs` also delete the entry from the legacy database, so a deleted message's media
  cannot come back with a later move.
- **"Clear local cache"** empties only the open account's database (P8 for media). An entry of
  that account still unclaimed in the legacy database (two vaults, before its move) is not cleared;
  the next unlock moves it in.
- **The wipe** deletes every account's database: the names from `indexedDB.databases()`, plus the
  legacy one and `shroud-media.<U>` for every account local storage names, noted before a wipe
  empties local storage (for browsers without `databases()`). The leftover rule deletes a leftover
  account's database with its namespace. The service worker (`sw.js`) is unchanged: without
  `databases()` it still deletes only `shroud-media`, so on such browsers a closed-tab removal
  leaves the account databases to the next load's wipe. Step 5 changes the worker.
- **Connections.** One per database; when another account's vault opens, the connections to
  other accounts' databases close. A lock does not close them (they hold nothing readable).
- **Fixtures** now include each scenario's media database, written by the `f8f72206`
  `saveMediaBlob` under fake-indexeddb, plus one clear pre-vault entry
  (`web/src/storageMigration.fixtures.json`, regenerated; the localStorage dumps were regenerated
  with it).
- **Tests:** `storageMigration.media.selftest.ts` — one vault moved while locked; kept; two vaults
  (each unlock takes exactly its own, reads fall through and move); delete and save drop the
  legacy twin; clear cache per account; a run stopped after the put (§10.4 "a media batch");
  out of space; leftover and full wipes, also without `databases()`; nothing reopens a database
  during a wipe. Each case was checked to fail on a deliberately broken implementation.
- **Browser check (3b), 2026-12-07:** two browsers filled by the `f8f72206` build with photos
  sent both ways: B alone (one vault, two photos), and A kept plus C signed in (two vaults, three
  photos). Under the new build: B's photos were in `shroud-media.<B>` before the unlock, the
  legacy database gone, and both showed after it without a download. C's unlock took exactly its
  one photo; C signed out (both kept, a reload erased nothing); A signed in with the phrase, took
  its two, the legacy database and the pool went, and A's photos showed without a download.

- **Files:** `accountStorage.ts` (real mapping), `crypto/vault.ts` (keys by open user; record under
  the namespace; `createVault` clears the namespace's sealed items), `crypto/mediaCache.ts`
  (database per account), `storageMigration.ts` (new), `main.tsx:16` (call `migrateOnLoad`),
  `awaitingPhrase.ts`, `session.ts` (hash, anchor, `clearSession`), `crypto/vaultAccess.ts`
  (`sealLegacyStorage` inside the namespace; call `claimLegacyPool`), `deviceWipe.ts` (leftover
  rule per account; the wipe itself still clears the whole origin, namespaces included),
  `deviceRemoval.ts:34-40` (read the signed-in or kept account's hash), `App.tsx:63`.
- **Tests first** (`storageMigration.selftest.ts`, one case per row of §10.2 and §10.3):
  the fixture is a localStorage dump written by the real `f8f72206` code paths (create a vault,
  save items), not hand-made keys, so the test proves old ciphertext opens after the move.
- **Accept:** every case of §10.2 to §10.4 passes; `awaitingPhrase.selftest.ts`,
  `deviceWipe.selftest.ts`, `vault.selftest.ts` updated and passing; the old channel signal works
  (§10.5).
- **Browser check:** with a profile filled by the `f8f72206` build (signed in, chats, media):
  load the new build, unlock, every chat and photo is there; DevTools shows only `shroud.a.<uid>.`
  account keys and the database `shroud-media.<uid>`. Repeat for: locked; kept (Forgot PIN, then
  load the new build, sign in with the phrase); A kept plus B signed in.
- **Risk:** highest of the plan. Mitigation: principle 3 (write, read back, then remove), the
  fixtures from real code, and the crash tests.
- **Rollback:** deploy the previous build. Data is not lost by loading it (§5.7); users see the
  welcome page until the new build is back.
- **Still true after this step:** a wipe erases the whole origin (P1 to P4 remain). P5 to P9 and
  P11 are fixed.
- **Commit:** `TASK: Store each web account under its own names and its own media database, and move older browsers over without re-encrypting.`

### Step 4 — Web: wipe, verify and clear one account

Built on 2026-12-07. As built, it differs from the text below in these points:

- **Names.** `finishWipeOnLoad` keeps its name (the plan says `finishWipesOnLoad`). The dialog
  computes its own scope (`wipeScope(session.user.id, true)`), so `App.tsx` and `AppShell.tsx` do
  not pass one.
- **No `shroud.accounts` channel.** A wipe of the signed-in account posts `"wipe"` on the old
  channel, as before: the session is gone, so every tab of the browser follows. A quiet wipe of a
  kept account tells no tab; nothing another tab shows changes.
- **The marker** is `shroud.a.<U>.wipe-pending` = `{at, current}`. `current` says the account was
  signed in, so a load that finishes the wipe also removes the browser items, unless someone has
  signed in since. A login as another account does not stop it; a login as the same account
  does, as before. An older build's whole-browser marker still sweeps the whole browser.
- **`last`** means no other account has anything here (items, legacy named items, a session or a
  pool candidacy) besides a wipe marker. The last account's wipe is today's, step by step.
- **The legacy pool.** An account that is wiped leaves the candidates; with the last candidate the
  pool goes, record, items and legacy media database (D4).
- **Legacy items of the account** (named legacy keys a full store left behind, the PIN hash) go
  with it. The legacy single slots an older build left (`shroud.token-hash`,
  `shroud.device-anchor`, the old note) are not counted as browser items: their owner is unknown.
- **Notifications.** A wipe of the signed-in account that is not the last closes the
  notifications on screen and keeps the worker and its subscription.
- **Not wired yet:** `wipeAccountQuietly` is built and tested, but nothing calls it until step 5.
  A removal found while nobody is signed in still unmarks every kept account and sweeps the whole
  browser (`App.tsx`, `forgetAwaitingPhrase`): P3 and P4 remain until steps 5 and 6.
- **Design:** updated in Quill on 2026-12-08, after the step 5 commit. The frames "Desktop — Log
  out · Confirm", "· Clearing", "· Done" and "Desktop — Account deleted · Clearing" carry the new
  logout and wipe-dialog copy; the new titles fit the modal on one line. The Settings ›
  Notifications "in use by another account" state belongs to step 6.
- **Tests:** `accountWipe.selftest.ts`, the rows of §10.6. The "two tabs" row is checked through
  the channel messages (a signed-in wipe posts, a quiet one does not), not with two pages. Each
  case was checked to fail on a deliberately broken implementation.
- **Browser check, 2026-12-07** (throwaway server): A kept with a chat and a photo, C signed in
  with a chat and a photo. C logged out through Settings: A's twelve keys were byte-for-byte as
  before and A's media database kept its photo; nothing of C was left, nor the browser items. A
  signed in with the phrase: chat and photo there. A logged out as the last account: local and
  session storage, databases and caches empty. The dialog read "Clearing your account from this
  browser", then "Your account is cleared". The dev server registers no service worker, so
  "the worker stays" was checked only in the selftest.

- **Files:** `deviceWipe.ts` (`WipeScope`, per-account steps and verify, `wipeAccountQuietly`,
  `finishWipesOnLoad`, channel `shroud.accounts`), `components/DeviceWipeDialog.tsx` (scope, copy),
  `components/LogoutDialog.tsx` (copy), `crypto/plaintextCache.ts` (`cacheStats`, `clearCache` for
  the open account), `crypto/mediaCache.ts` (`clearMediaBlobs` for the open account),
  `notifications/push.ts` (`forgetPushRegistration` only for the last account), `App.tsx`,
  `screens/AppShell.tsx` (pass the scope), `main.tsx`.
- **Tests first** (`accountWipe.selftest.ts`): §10.6.
- **Accept:** P1, P2 and P8 are fixed. For a single account the verify step checks everything it
  checks today.
- **Browser check:** A kept, B signed in. Log B out: the dialog completes; DevTools shows A's keys
  and database untouched and nothing of B. Sign A in with the phrase: chats are there. Then with
  one account only: log out; storage is as empty as today.
- **Design:** update the frames listed in §8 in the same piece of work.
- **Risk:** medium (the "nothing left" promise). **Rollback:** revert to step 3's whole-origin wipe.
- **Commit:** `BUGFIX: Log out, end a session and clear the cache for one web account, so another account's kept chats on the same browser survive (#9).`

### Step 5 — Web: ask about every account, wipe the one that was removed

Built on 2026-12-07. As built, it differs from the text below in these points:

- **No `Removal` object yet.** `signalDeviceRemoved(reason, userId?)` and the handlers take the
  account as a second argument; `deviceId` comes with step 6, which is the first to have one.
- **Routing** lives in `signalDeviceRemoved`: a removal that names an account other than the
  signed-in one goes to the app, never to the shell, and is wiped with `wipeAccountQuietly`; one
  that names the signed-in account, or none, runs the dialog as before. A kept account's removal
  that arrives before the app listens waits for it and does not hold the dialog.
- **The probe** (`watchForRemoval`) runs in every state of the page except during a wipe, the
  shell included, and skips the account unlocked in the shell. It asks for up to five hashes a
  round, the signed-in account's first, then the kept ones, most recently kept first, and reports
  each removed account once. A hash a legacy slot still holds is asked for the signed-in or most
  recently kept account, as before.
- **Unchanged until step 6:** the worker's push and its marker name no account. A removal through
  them is the signed-in account's, or, with nobody signed in, still unmarks every kept account and
  sweeps the browser (P3, P4).
- **Tests:** `deviceRemoval.selftest.ts` gains the two-account cases (every hash asked, the shell's
  own skipped, only the removed one reported and only once, routing by account, the waiting kept
  removal, five per round). Each was checked to fail on a deliberately broken implementation. The
  quiet wipe itself is covered by `accountWipe.selftest.ts`.
- **Browser check, 2026-12-07** (throwaway server): A kept, B unlocked in the shell. A removed
  this browser from A's other device; two seconds later B's tab had asked and A's keys were gone.
  B's tab did not reload, stayed in the chat, and a new message from B reached A's other device.

- **Files:** `deviceRemoval.ts` (`Removal` type, `watchForRemoval` for all hashes,
  `signalDeviceRemoved(removal)`), `App.tsx:51-79` (run the watcher in the shell too; route a
  removal to the dialog or to `wipeAccountQuietly`), `screens/AppShell.tsx:1463-1467`,
  `screens/Unlock.tsx:22-30`.
- **Tests first** (`deviceRemoval.selftest.ts`): §10.7 rows without the worker.
- **Accept:** P5 fixed. A removal found by the probe wipes exactly the account whose hash it was.
- **Browser check:** A kept, B unlocked. Remove A's browser from A's phone. Within 30 s A's keys
  and database are gone; B's tab did not reload and still sends.
- **Risk:** medium. **Rollback:** revert; step 4 stays.
- **Commit:** `BUGFIX: Ask the server about every account a browser holds, and erase only the one that was removed.`

### Step 6 — Service worker: act on the account the push names

Planned in detail on 2026-12-08 against `dev` at `a6e4bfc5`. Step 1 (`3b9a820a`) already sends
`user` and `device` in the removal push (`push/payload.rs:242-253`).

**As built (2026-12-08).** It follows the plan below, with these differences:

- **The not-here check lives in `signalDeviceRemoved`.** It is not in `App.tsx`, so every path
  goes through it: the worker's message, the marker at load and the probe. A named removal of an
  account with nothing here is ignored.
- **`clearRemovalMarker(userId?)`.** With an id, it drops that account's entry, and the cache goes
  once it is empty. Without one, it drops the whole cache, as before. That is the path for "nobody
  signed in is left". `clearUnnamedMarker()` drops only the unnamed entry.
- **No `removalMarker.ts`**, as the review in §6.2 decided.
- **The worker posts `{ type, user, device, reason }`.** `reason` is left out when it is null,
  and `user` and `device` are left out for an unnamed push. The marker body for a named push is
  `{ device, reason, at }`.
- **`accountPresence.ts`** holds `accountsHere`, `othersHere`, `isHere` and
  `isPreservedStorageKey`. `deviceWipe.ts` re-exports the last one for its own callers.
- **Tests:**
  - `deviceRemoval.selftest.ts`: the named worker cases and every row of §7.2;
  - `accountWipe.selftest.ts`: marker cleanup, the single wipe and `accountPresence`;
  - `push.selftest.ts` (new): the shared subscription.
  The suite has 63 files, all pass. Each of 12 deliberate breaks made a test fail:
  1. the worker deleting every database for a named push;
  2. the named marker written at the unnamed URL;
  3. a stale entry kept;
  4. offline not trusted;
  5. unnamed treated as one account;
  6. a live unnamed message not resolved;
  7. an account with nothing here not ignored;
  8. no cap on questions;
  9. the subscription not treated as shared;
  10. a wipe that keeps its marker;
  11. no single wipe;
  12. `refreshWorker` registering a worker.
- **Design:** the frame "Desktop — Settings · Notifications · In use by another account" was added
  in Quill. It holds the new note, and the test row is dimmed to 60 %, like
  `.set-row-button:disabled`.
- **Browser check, 2026-12-08** (throwaway server, database and incognito profile; A kept and B
  signed in on `localhost`; A also signed in on `[::1]`):
  1. **Stale named entry for A**, with A's device not removed: the entry was dropped. A's and B's
     keys were byte-identical, and both media databases stayed.
  2. A's `localhost` device was removed from `[::1]`. `session-status` answered `removed: true`
     for A and `false` for B.
  3. **Unnamed entry, server stopped:** nothing was erased. B's lock screen showed, and the entry
     stayed. The old code would have trusted it and wiped B.
  4. **Named entry for A**, with `shroud-media.<A>` deleted as the new worker does, and the server
     running: before the first screen, A's keys and the entry were gone. B's keys were
     byte-identical, B's media database kept its entry, the browser items stayed, and B unlocked
     into the chats.
  - **Not checked in the browser:**
    - the worker itself, because no account had a push subscription, so no real push was sent;
    - the unnamed case with the server running;
    - the named offline case;
    - the "in use" note, which needs A to hold the endpoint.
    The self-tests cover each of these.

**Goal.** A removal push or marker that names account U erases U only, and P3 and P4 are fixed.
One browser keeps one push subscription for all its accounts (§7.4). A push or marker that names
no account (an older server or worker) is checked against the server before anything is erased
when more than one account is stored (D7).

**What changes from §7.2 as first written:**

- The page does not need the device id to decide. The two "not removed" rows of the §7.2 table
  have the same action (drop the marker), and a push only reaches the endpoint of this browser.
  The worker passes `device` along and the marker stores it, for logs and later use, but no
  decision reads it.
- A live removal message that names no account goes through the same check as an unnamed marker
  at load. Until now, with nobody signed in, it swept the browser (`App.tsx:70-77`), and with
  someone signed in it ran the dialog for that account. Both are P3 when the removal was for a
  kept account.
- The worker's notice changes from "This browser was signed out." to "An account was signed out
  of this browser." The worker cannot know whether another account is kept, so the same words
  are used either way. That keeps §8's rule: no text claims the whole browser, and none reveals
  whether another account is kept.
- A kept account's removal found at load is erased before the first render, as §7.2 says, but
  the wait is capped at 5 s. After that the page renders, and the wipe finishes in the background
  or, if the tab closes, on the next load through its `wipe-pending` marker (step 4).

#### 6.1 Worker (`web/public/sw.js`)

`deviceRemoved(data)` branches on `named = userOf(data)`. `userOf` returns the lowercased `user`
when it is a UUID (the same regex as `isUserId`, `accountStorage.ts:54`), else null.

- **Named (U):**
  1. Marker first: cache `shroud.device-removed`, entry `/device-removed/<U>`, body
     `{ "device": <string|null>, "reason": "account_deleted"|null, "at": <ms> }`. Other accounts'
     entries and the unnamed entry are left alone.
  2. One tab (the same choice as today: focused, else visible, else first, never `/admin`) gets
     `{ type: "shroud.device-removed", user: U, device, reason }`. `reason` is left out when it
     is null, as today.
  3. No tab open: delete only the database `shroud-media.<U>` (the same 2.5 s timeout). No other
     database, no cache, no `unsubscribe()`. The legacy `shroud-media` may hold pool media of
     other accounts, so it stays; the page's wipe at the next load handles the pool (step 4).
  4. Close every notification on screen and clear the badge, as today: the worker cannot tell
     whose they are until step 8. Then show the neutral notice with the new body text.
- **Unnamed** (no `user`, or a `user` that is not a UUID): exactly today's code path, including
  the full delete with no tab open. It also shows the new body text, so there is one wording.
- Constants: `REMOVED_MARKER_PREFIX = "/device-removed/"` next to `REMOVED_MARKER_CACHE`, with a
  "must match `src/deviceRemoval.ts`" comment, as the other shared names have.

#### 6.2 Markers on load (`deviceRemoval.ts`, `main.tsx`)

- `removedWhileClosed()` keeps its 1.5 s bound and its late-answer path. It now returns a plan:
  `{ signedIn: { reason } | null, kept: { userId, reason }[] }`, or null when nothing applies.
  It reads every entry of the marker cache with `cache.keys()`.
  - **Named entry U**, in this order:
    1. U has nothing here (not in `accountsHere()`, §6.4): drop the entry.
    2. No token hash for U: the marker is trusted (today's rule for a session from before
       hashes existed).
    3. Ask `session-status` with U's hash. If removed, wipe U with the server's reason. If not
       removed, drop the entry. If there is no answer, wipe U with the marker's reason (trusted
       offline, as today).
    4. "Wipe U": if U is `sessionUserId()`, U goes into `signedIn`; otherwise into `kept`.
  - **Unnamed entry** `/device-removed`: with at most one account here, today's rule applies
    (`removalIfMarkerApplies`, for that account). With more than one, `resolveUnnamedRemoval()`
    (§6.3) runs. The entry is dropped once every account that has a hash has answered. If any
    account could not be asked, the entry stays, and the next load or the probe (step 5) asks
    again (D7).
  - Asking is capped by `MAX_HASHES_PER_ROUND` across all entries. A named entry whose account
    was not asked this round stays for the next load.
- `main.tsx` waits for `finishing` (`finishWipeOnLoad`), so an interrupted wipe of U is not run
  twice at once. It then runs `wipeAccountQuietly` for each `kept` entry, one at a time, capped
  at 5 s in total. It calls `signalDeviceRemoved(reason, U)` for `signedIn`, which starts the
  dialog before the first render as today, and then renders. `migrateMediaOnLoad` runs only when
  nothing was wiped, as today.
- **Dropping an entry when the wipe is done.** The `verify` step of `runWipeStep`
  (`deviceWipe.ts`) deletes `/device-removed/<U>` when it finds nothing left of U. That covers
  the dialog, the quiet wipe and a resumed wipe. A wipe of the last account still deletes the
  whole marker cache with every other cache (`deleteCaches`). `deviceWipe.ts` imports
  `clearRemovalMarker(userId?)` from `deviceRemoval.ts`. Without `userId` it deletes the unnamed
  entry, and with one it deletes `/device-removed/<userId>`; the cache goes when it is empty.
  This makes no import cycle: `deviceRemoval.ts` imports `accountStorage`, `api/client`,
  `awaitingPhrase` and `crypto/bytes`, and none of them reaches `deviceWipe.ts`.
- **One quiet wipe per account at a time.** `wipeAccountQuietly(U)` returns the running promise
  when a wipe of U is already under way. Otherwise a load whose wipe passes the 5 s cap, and the
  probe that starts after the render, would run two wipes of U side by side.

#### 6.3 Live messages (`deviceRemoval.ts`, `App.tsx`)

- `installRemovalMessages` reads `user` (validated and lowercased) and calls
  `signalDeviceRemoved(reason, user)`. Step 5's routing then sends a kept account to
  `wipeAccountQuietly` and the signed-in account to the dialog.
- **A named removal of an account that has nothing here** is dropped in `App.tsx`'s `removed`
  before `wipeAccountQuietly`. With no other account here, `wipeScope` would otherwise call it
  the last account and sweep the browser items.
- **A message with no `user`:** with at most one account here, nothing changes. With more,
  `resolveUnnamedRemoval()` asks with `hashesToAsk()` (up to 5). It returns
  `{ removed: { userId, reason }[], complete }`, where `complete` means every account that has a
  hash answered. The load path (§6.2) sorts `removed` into `signedIn` and `kept`. The live path
  calls `signalDeviceRemoved(reason, userId)` for each, and does nothing for the others. Either
  path drops the unnamed entry only when `complete`; otherwise it stays for the next load. `App.tsx`'s no-snapshot sweep (`finishWipeOnLoad` and then `clearRemovalMarker`)
  is then reached only with at most one account here, which is today's case.

#### 6.4 Who is here (`accountPresence.ts`, new)

`otherAccounts` moves out of `deviceWipe.ts:400-412`, together with the marker-key test it
needs, so that the push code can use it without importing the wipe:

- `accountsHere(store?)`: namespaced owners, legacy-named owners, pool candidates and the
  session's user, leaving out keys that are only a `wipe-pending` marker.
- `othersHere(userId, store?)`.

`deviceWipe.ts` (`wipeScope`), `deviceRemoval.ts` and `push.ts` all import it. It imports only
`accountStorage.ts` and `storageMigration.ts`, so there is no cycle.

#### 6.5 The shared subscription (`notifications/push.ts`, §7.4)

- `unsubscribe(token)` (used by `turnOff`) and the disabled branch of `syncNotifications` still
  delete this account's server row. They call the browser's `unsubscribe()` only when
  `othersHere(sessionUserId())` is empty.
- `subscribe(token)`: on `409 PUSH_TOKEN_IN_USE` while another account is here, keep the
  browser subscription (that account's server row points at it), set an in-memory flag
  `pushHeldElsewhere = true`, and return false without throwing. In every other case today's code
  stays: on another 4xx, or on a 409 with nobody else here, unsubscribe and throw, and the next
  unlock subscribes again with a fresh endpoint. Another 4xx refuses the endpoint itself, which
  would refuse it for the other account too, so nothing of theirs is lost. A successful PUT
  clears the flag.
- `EnableOutcome` gains `"in-use"`. `enableNotifications` returns it when the flag is set.
  `pushInUseElsewhere()` exposes the flag.
- A changed server key (`sameKey` false) still replaces the subscription. The old one cannot
  carry pushes for anyone anyway.
- `refreshWorker()`: once per load from `main.tsx`, `registration.update()` on an existing
  registration. It never registers a worker and ignores errors (§5.7).

#### 6.6 Settings › Notifications (`components/settings/NotificationsView.tsx`)

- When notifications are on and `pushInUseElsewhere()` is set (or the outcome was `"in-use"`):
  - a `SettingsNote`: "Notifications while Shroud is closed are in use by another account on
    this browser. You get them while Shroud is open.";
  - "Send a test notification" is disabled, as it is in the open-only state;
  - the open-only note does not show at the same time.
- The note is text, so it does not rely on colour, and it wraps at 320 px.
- **Design:** add one frame, "Desktop — Settings · Notifications · In use by another account",
  copied from "Desktop — Settings · Notifications" (`c4SXpn`), with the note and the disabled
  test row. Edit it with Quill, save it, and check it with a screenshot (the design-sync rule).
  The worker's notice is a system notification and has no frame in the file, so no frame
  changes for it.

#### 6.7 Tests first

Each case is first checked to fail against a deliberately broken implementation.

- `deviceRemoval.selftest.ts`, worker:
  - named, no tab: only `shroud-media.<U>` is deleted (not `shroud-media`, not
    `shroud-media.<B>`, not `offline-v1`); entry `/device-removed/<U>` holds device, reason and
    time; no unsubscribe; notifications closed; one notice with the new text;
  - named, tab open: the message carries `user`, `device` and `reason`, and nothing is deleted;
  - named with `account_deleted`;
  - `user` in upper case is lowercased;
  - `user` that is not a UUID behaves as unnamed;
  - the unnamed cases that exist today stay, with the new notice text.
- `deviceRemoval.selftest.ts`, page: one case per row of the §7.2 table (as amended above), and
  the "no hash" row. Also:
  - a named entry for the signed-in account lands in `signedIn` (the dialog), and one for a kept
    account lands in `kept` (the quiet wipe);
  - two named entries at once;
  - a named and an unnamed entry together;
  - five-question cap across entries;
  - a live named message routes to `app:KEPT`;
  - a live named message for an unknown account is dropped;
  - a live unnamed message with two accounts asks both and reports only the removed one;
  - the same message offline reports nothing and keeps the marker.
  The fake Cache Storage gains `keys()` and `delete(request)`.
- `accountWipe.selftest.ts`: a wipe of U removes `/device-removed/<U>` and keeps
  `/device-removed/<A>` and the unnamed entry; a wipe of the last account removes the cache.
  Two calls of `wipeAccountQuietly(U)` at once run one wipe. The test gains a fake `caches`.
- `push.selftest.ts` (new):
  - 409 with A kept: subscription kept, outcome `"in-use"`, flag set;
  - 409 alone: unsubscribed, as today;
  - turning off with A kept: server row deleted, subscription kept;
  - turning off alone: both;
  - sync with notifications off: the same two cases;
  - a later successful PUT clears the flag;
  - `refreshWorker` updates an existing registration and never registers one.
- `accountPresence`: covered through the moved `wipeScope` cases, plus one direct case: a
  `wipe-pending` marker alone does not count as an account.
- Whole suite, typecheck and build.

#### 6.8 Browser check (throwaway server, database and profile)

Real push delivery to the preview browser is not certain (it needs the browser's push service
over the internet; §10.8). The check therefore has two parts:

1. **Page half, always.** A kept, with a photo cached; B signed in, with a photo cached. A is
   also signed in on a second browser (`[::1]`), so that A's device here can be removed for real.
   Before each case, dump localStorage and IndexedDB, so "unchanged" can be checked byte for byte.
   - **Named:**
     1. Close every `localhost` tab, and remove the `localhost` device from A's list on `[::1]`.
     2. Write `/device-removed/<A>` into Cache Storage, as the worker would, and delete
        `shroud-media.<A>`. Do it from a page on the same origin that does not load the app
        (`/icon-192.png`), so no check runs before the entry is in place.
     3. Open Shroud. Expected: B's lock screen; B's keys, messages and media unchanged; nothing
        of A left; the entry gone.
   - **Stale named:** the same, but A's device is not removed. Expected: the server says "not
     removed", the entry is dropped, and A is unchanged.
   - **Unnamed, two accounts:** the same as Named, with the unnamed entry instead. Expected: both
     accounts are asked about, and only A is erased.
   - **Unnamed, offline:** the same, with the server stopped. Expected: nothing is erased, and the
     entry stays. Then start the server and reload: A is erased.
   - **Named, offline:** the same, with the server stopped. Expected: A is erased (the marker is
     trusted offline, as today), and B is unchanged.
   - **Live:** B's tab open. Remove A on `[::1]`. Expected: the worker's message (if push
     arrives) or the probe erases A, and B's tab does not reload.
2. **Worker half, if the preview browser receives pushes.** Same set-up with all tabs closed;
   remove A on another device. Expected: the notice with the new text, only `shroud-media.<A>`
   gone, the subscription still there. If pushes do not arrive, say so in the report. The worker
   half then rests on the self-tests.
3. Settings › Notifications as B while A holds the endpoint: the "in use" note shows, and the
   test button is disabled.

#### 6.9 Old builds (§5.7)

- New worker, old page: the old page ignores `user` and wipes the account signed in there, as
  before. This lasts until that tab reloads.
- Old worker, new page: the unnamed path; the D7 check protects the accounts the server did not
  remove. Media the old worker deleted downloads again.
- Rollback to before step 6: the old page treats the marker cache, if it exists at all, as an
  unnamed marker. It asks with its one hash, and drops the cache on "not removed"; with no hash,
  it wipes the browser. So a named entry left from before the rollback can make the old page wipe
  more, never less. That is the rollback rule above. New pages always come with the new worker:
  `index.html` and `sw.js` are served `no-cache` (§5.7), and only a tab that was already open
  runs old page code, which never reads markers again.

#### 6.10 Docs, effort, commit

- **Docs:** this section becomes "as built". `docs/web-client.md`: the removal paragraph (the
  worker erases only the account named; the "in use" state). §8: the notice row and the Settings
  row.
- **Effort:** 2 days (the self-tests are the bulk), plus the design frame.
- **Accept:** P3 and P4 fixed with a step 1 server. A named removal never erases another
  account's keys, messages or media. B's notification switch never cuts A's subscription.
- **Risk:** medium. A worker reaches browsers late (§5.7). **Rollback:** revert. The old worker
  wipes more, never less.
- **Commit:** `BUGFIX: Let the web service worker erase only the account a removal push names, instead of every account's media.`

### Step 7 — Docs and clean-up

- **Files:** `docs/web-client.md` (rows "At rest" and "Logout"), `docs/architecture.md` where it
  describes the web vault, `docs/server-plan.md` (payload), `web/README.md` if it lists storage.
- **Commit:** `DOCS: Describe per-account storage, per-account logout and the named removal push in the web client.`
- **As built (2026-12-08):** steps 3 to 6 had already updated `web-client.md`'s "At rest" and
  "Logout" rows as they went. This step changed what was still stale:
  - in `web-client.md`, the unsealed items now use the per-account names: the token hash, the
    device anchor and the "kept" time;
  - in `architecture.md`, the logout-wipe row now says a browser keeps each account apart;
  - in `server-plan.md`, the removal payload now says the web worker acts on `user`, and the
    APNs payload carries neither field.
  `web/README.md` does not describe storage, so it is unchanged.

### Step 8 — Neutral notifications for an account that is not signed in (D6)

- **Files:** server `push/payload.rs` (add `user` to every Web Push body), `web/public/sw.js`
  (compare with the signed-in user; neutral line and no chat routing otherwise), `session.ts`
  (mirror the signed-in user id into Cache Storage `shroud.worker-state`, entry `/signed-in`,
  which the worker can read; removed on sign-out and by every wipe of that account).
- **Tests first:** worker test: push for the signed-in user shows the sender; for another user,
  or with no entry, the neutral line and `peer: null`. Server payload tests for `user`.
- **Risk:** low. **Commit:** `TASK: Show a neutral notification for a web account that is not the one signed in.`
- **As built (2026-12-08).** It follows the plan, with these details:
  - **Server:** `web()` and `web_read()` take the receiving account (`Target.user_id`, now loaded
    with the device). The Android app's parser reads field by field, so it ignores `user`.
  - **The note for the worker** lives in `notifications/workerState.ts`
    (`mirrorSignedIn`). It is written:
    - after a login (`saveSession`);
    - after signing out with the chats kept (`clearSession`);
    - on every load, once an interrupted wipe has finished;
    - by the wipe of the signed-in account when another account stays.
    Writes run one at a time, and each reads the session when it runs, so the last state wins.
    Clearing deletes the cache without opening it, so a wipe's final check never finds a cache
    recreated empty.
  - **The neutral line:**
    - It reads "Shroud — New activity in another account", with tag `other_account`, so it
      replaces itself.
    - It keeps the push's "silent".
    - It carries no peer, sets no badge and does not ring; a kept account's call shows as the
      same line.
    - A click opens Shroud without a chat.
    - With no note, or no Cache Storage, every push that names an account is neutral (the safe
      side).
    - A push that names no account (an older server) is shown as before.
  - **Tests:**
    - the worker cases in `deviceRemoval.selftest.ts`: the signed-in account's push names the
      sender and sets the badge; the id is compared without case; a kept account's push is the
      neutral line; nobody signed in, a kept account's call and an older server's push; a click
      opens no chat;
    - `accountWipe.selftest.ts`: the note follows the session and the wipes, and is never
      recreated;
    - `notifications/workerState.selftest.ts` (new): login and sign-out through `session.ts`;
    - the server's payload tests and `api_notifications.rs`.
    The web suite has 64 files, all pass, and the server has 409 tests, all pass. Each of
    8 deliberate breaks made a test fail.
  - **Not checked in a browser:** a real push. No throwaway setup here can deliver one (§10.8).
  - **No design change:** the line is a system notification, which the design file does not
    draw.

### Step 9 — Wake-only push registration (D1)

- **Files:** new migration `server/migrations/postgres/0NN_web_push_wake.sql`, `routes/push.rs`,
  `routes/mod.rs`, `push/mod.rs` (`RemovedDeviceWake::load`), `routes/auth.rs`
  (`clear_signed_out_device`), `routes/devices.rs` (`revoke_device`), `tests/api_push.rs`,
  `tests/migrations_backtest.rs`; web `notifications/push.ts`, `api/client.ts`.
- **Tests first:** two accounts register the same endpoint for wake-ups; removing either sends one
  push naming it; logout deletes its row; the main subscription's uniqueness is unchanged.
- **Risk:** medium (new endpoint, new table). **Commit:** `TASK: Let a second account on one browser be woken when it is removed.`
- **As built (2026-12-08):**
  - **Migration `034_web_push_wake_subscriptions.sql`:** one row per device, with the same key
    length checks as the main table and no unique index on the endpoint.
  - **Routes:** `PUT` and `DELETE /push/web/wake-subscription`. They are for browsers only and
    run the same endpoint and key checks as the main subscription.
  - **Removal push:** `RemovedDeviceWake::load` takes the device's own subscription, else the
    wake-up, so a removal pushes once.
  - **Clean-up:** `clear_signed_out_device` (logout) and `purge_device_secrets` (removal,
    account deletion, the device-limit replacement) delete the row. `revoke_device` needed no
    change of its own.
  - **Web:** on `409 PUSH_TOKEN_IN_USE` while another account is here, `subscribe` registers the
    same endpoint as this account's wake-up. This is best effort, because the probe and the
    next load also catch a removal. The row stays while notifications are off, since the
    removal push is not a notification; logout and removal delete it.
  - **Tests:**
    - `api_notifications.rs::a_second_account_on_one_browser_is_woken_when_it_is_removed`:
      the main subscription is still one account's per endpoint (409); two accounts hold the
      same endpoint as a wake-up; an invalid endpoint gets 400; a message never goes to a
      wake-up; each removal sends one push naming its account; a device's own subscription
      wins (an Android app is woken through UnifiedPush, not the browser's wake-up); logout
      deletes the row;
    - `migrations_backtest.rs`: the migration count and the table;
    - `push.selftest.ts`: the wake-up is registered on the 409 with another account here, and
      not without one.
    The server suite has 410 tests and the web suite 64 files, all pass. Each of 4 deliberate
    breaks made a test fail: the removal ignoring the wake-up, logout keeping it, the wake-up
    winning over the subscription, and the web client not registering it. The third first got
    through, because the test's wake-up and subscription shared one endpoint; the Android case
    was added to tell them apart.
  - **Not checked in a browser:** real push delivery (§10.8).
- **Owner's check on shroud-app.com, 2026-12-08** (steps 6, 8 and 9 deployed; the live `sw.js`
  and bundle were confirmed to carry them). On one browser, A was kept and B signed in, and all
  of these worked as planned:
  - Settings showed the "in use by another account" note.
  - A message to A arrived as "Shroud — New activity in another account".
  - With every tab closed, B was removed on another device. The notice "An account was signed
    out of this browser." showed.
  - The next load erased B only, and A's chats opened with A's phrase.
  This was the real push delivery that no test here could cover.

### Step 10 — Remove the old-layout code

When §5.8 holds. `storageMigration.ts`, the old channel listener, the pool and the read
fall-through go. **Commit:** `CHORE: Drop the migration from the web client's shared storage layout.`

---

## 10. Test matrix

A = first account, B = second. "Dump" = localStorage and IndexedDB content produced by running the
real `f8f72206` functions in the test.

### 10.1 Names (step 2, step 3)

| Test | Setup | Assert |
| ---- | ----- | ------ |
| `accountKey round-trips` | every logical name in §3.3 | `parseAccountKey(accountKey(u, n))` returns `u`, `n` |
| `accountKey refuses a bad id` | `"../x"`, `""`, a 35-char id | throws |
| `no account key outside a namespace` | scripted session after step 3 | every localStorage key is in a namespace or on the browser-item list of §2.2 |
| `old ciphertext opens under its new key` | dump; move; open the vault | identity, ratchet, preview, peer key, contact names, statistics, plaintext (with sender) and a media entry all open; plaintext with the wrong sender does not |

### 10.2 Migration, one account

| Test | Setup | Assert |
| ---- | ----- | ------ |
| signed in, locked | dump, session present | all keys moved; `loadSession()` locked; unlock opens everything |
| kept | dump, then `clearSession` at `f8f72206` | `kept` set; hash and anchor in the namespace; pool empty; nothing deleted |
| pre-vault plaintext, signed in | clear `identity`, `pt.<id>`, `preview.<o>.<p>`, `ratchet.<o>.<p>`, `shroud.pin.<uid>` | moved; first unlock seals them and deletes the PIN hash (as `vault.selftest.ts` checks today) |
| old leftovers | account keys, no session, no note | erased, as today |
| old interrupted wipe | `shroud.wipe-pending` plus keys | erased; marker gone |
| note without a vault | note names a user with no record | treated as leftovers |
| idempotent | run `migrateOnLoad` twice | second run moves 0, deletes 0 |

### 10.3 Migration, two accounts mixed

| Test | Setup | Assert |
| ---- | ----- | ------ |
| A kept, B signed in (both with vaults) | dump of both | named items in their namespaces; both hashed sets in the pool; A has `kept` |
| B unlocks | as above | B's previews, ratchets, peer keys, statistics, plaintext and media are in B's namespace; none of A's moved |
| A returns | then B signs out, A signs in with the phrase | A's items claimed; pool empty; pool record removed |
| B logs out before A returns | | B's namespace gone; pool still holds A's items; A can still claim them |
| B removed while locked | | B's namespace gone; pool unchanged; `candidates` = [A] |
| unknown sender | a plaintext item of B from a sender not in B's lists | stays in the pool; not deleted while A is a candidate |
| vault without session or note beside a session | | gets `kept`, is not erased |

### 10.4 Crash points

Each test stops the migration by making storage throw at the n-th call, then runs it again.

| Stop after | Assert after the second run |
| ---------- | --------------------------- |
| writing a new key, before removing the old | one copy, under the new key, opens |
| half of the items | all moved, none lost, none doubled |
| `kept` written, note not yet removed | `kept` set once, note gone |
| a media batch put, not yet deleted | each entry once, in the account's database |
| quota error on the 3rd `setItem` | moved items open; the rest open through the fall-through; pool record present |
| quota error, then space freed | next run finishes; pool record gone |
| legacy and namespaced copy differ | the legacy copy wins |
| stale `shroud.wipe-pending` beside a session | nothing is erased but the marker |
| kept A: after the vault moved, before the hashed names | A's remaining legacy items are moved, not erased |
| kept A: after the note moved, before the hashed names | same |
| a second vault moved, stopped before its named items | that account is still `kept`, nothing erased |
| two kept accounts, nobody signed in, pool present; load three times | the pool is still complete |
| an item left behind for lack of space, then written by the new build; load again | the newer value stays |
| `transcription.languageStats` of A, read and written while B is open | A's value is still in the pool |

### 10.5 Tabs and builds

| Test | How | Automated? |
| ---- | --- | ---------- |
| migration tells old tabs to leave | fake `BroadcastChannel`; assert `"wipe"` is posted only when legacy keys exist | yes |
| a new tab ignores that signal | post `"wipe"` with `shroud.session` present | yes |
| a new tab follows a real old logout | post `"wipe"` with `shroud.session` removed | yes |
| old tab + new tab in a real browser | open the old build, deploy, open a new tab | **manual** |
| old worker + new page | keep the old `sw.js` registered, send a removal push | **manual** |
| rollback and forward | serve the old build, sign in, serve the new build | **manual** |

### 10.6 Wipe (step 4)

| Test | Setup | Assert |
| ---- | ----- | ------ |
| B logs out, A kept | two namespaces | no key of B; A's keys, hash, anchor, `kept`, database untouched; worker registration kept |
| last account logs out | one namespace | everything today's verify checks is empty |
| verify finds a leftover | re-add one key of B after the keys step | reported under the right step; "Try again" clears it |
| interrupted wipe of B | stop after "messages"; reload | B finished; A untouched; a new login as C does not stop it |
| quiet wipe of kept A while B is unlocked | | A gone; tab not sealed; B can still write |
| clear cache | A kept, B unlocked | B's `pt`, `preview`, media gone; A's untouched |
| browser items | B (signed in) wiped → gone; kept A wiped beside B → stay; last account → gone | |
| two tabs | tab 2 signed in as B hears `{wipe, B}` → sealed and reloads; hears `{wipe, A}` → not sealed | |

### 10.7 Removal (steps 5 and 6)

For each row: the right account is erased, the other is byte-for-byte unchanged, and the other's
tab is not sealed.

| Who is removed | State of the browser | Found through |
| -------------- | -------------------- | ------------- |
| B | B unlocked | 401 / socket |
| B | B locked, PIN setup, phrase step | probe with B's hash |
| B | no tab open | push naming B (needs step 9 while A holds the endpoint; else the next load's probe) |
| A (kept) | B unlocked | probe with A's hash; push naming A |
| A (kept) | B locked | same |
| A (kept) | nobody signed in | same |
| A (kept) | no tab open | push naming A → worker → marker → next load |
| A deleted | each of the above | `reason` passed through |
| nobody (stale marker) | A re-signed in on the same device | marker dropped |
| unnamed push | one account | as today |
| unnamed push | two accounts, server answers | only the removed one |
| unnamed push | two accounts, offline | nothing wiped yet; asked again (D7) |
| device-limit replacement of B | A kept | as "B removed" |

### 10.8 What cannot be automated

- Real Web Push delivery and the worker's life cycle (Chrome, Firefox, Safari).
- `indexedDB.databases()` missing (older Firefox, some private modes): run the wipe there by hand.
- A database delete blocked by another tab (`deviceWipe.ts:209-211`).
- Real quota limits per browser.
- The three manual rows of §10.5.

---

## 11. Decisions

On 2026-12-03 the owner accepted the recommendation in every row: D1 b, D2 a, D3 a, D4 a, D5 b, D6 a,
D7 a. So steps 8 and 9 are part of the work, and D5 is a task of its own after step 6, with its own
design frames.

| # | Question | Options and what follows | Decided |
| - | -------- | ------------------------ | -------------- |
| D1 | While A is kept, the server gives this browser's push endpoint to A only. May B go without push? | **a)** Leave it: B gets notifications only while a tab is open, and B's removal with no tab open is noticed at the next load instead of at once. **b)** Step 9: a wake-only registration; B's removal is prompt again, B still has no message notifications while closed. **c)** Share the endpoint fully: larger server change, and it weakens "one person's notifications never ring on someone else's screen" (`routes/push.rs:4-9`). | **b**. It is what "as prompt as now" needs for B. |
| D2 | How long may a kept account's sealed chats stay? | **a)** Until the phrase, a removal or the browser's own data clearing (today). **b)** A limit, e.g. 90 days after `kept`: stale data goes, but someone back from a long absence finds older messages gone (those from before 23 September 2026 cannot be fetched again, `PreferencesViews.tsx:125-129`). | **a** for this work. The `kept` time is stored, so a limit can be added later without another migration. |
| D3 | Do browser preferences (theme, notification switches, …) go when one of two accounts is wiped? | **a)** They go with the signed-in account and with the last account (§4.3). **b)** Always: simplest to prove, but removing kept A resets B's settings mid-session. **c)** Never unless last: B's logout leaves B's preferences behind. | **a** |
| D4 | In a browser that already mixed two accounts: may sealed items whose owner cannot be shown stay in the pool until the last candidate account leaves? | **a)** Yes: no saved message is ever deleted by a wrong guess; ciphertext without a key may sit there. **b)** Delete the rest once every remaining account has claimed: tidier, but a saved message from a sender the account no longer knows is lost. | **a** |
| D5 | Should the sign-in page list kept accounts with "Remove from this browser"? | **a)** Not now (today there is no such control either). **b)** Yes, as its own task with new design frames: it is the only in-app way to clean a shared computer and to free storage. | **b**, after step 6. |
| D6 | A kept account's notifications still arrive and can name a sender to whoever uses the browser. Make them neutral? | **a)** Yes, step 8. **b)** Leave as today. | **a** |
| D7 | An unnamed removal push (old server or old worker), several accounts stored, server unreachable: wipe all, or wait? | **a)** Wait and ask again: nothing can be unlocked offline anyway (the PIN needs the server, `vaultAccess.ts:138-155`), and the removed device's PIN guard is already gone. **b)** Wipe all: strictest, costs the other account its data. | **a**. With one account stored, today's rule stays (trust the marker). |

---

## 12. Effort and dependencies

| Step | Rough effort | Depends on |
| ---- | ------------ | ---------- |
| 1 Server: named removal push | 0.5 day | — |
| 2 One door to account storage | 1–1.5 days | — |
| 3 Layout and migration | 4–6 days | 2 |
| 4 Per-account wipe, verify, copy, design frames | 2–3 days (+0.5 design) | 3 |
| 5 Ask about every account | 1–1.5 days | 4 |
| 6 Service worker | 1.5–2 days | 1, 5 |
| 7 Docs | 0.5 day | 6 |
| 8 Neutral notifications | 1 day | 1, 6, D6 |
| 9 Wake-only registration | 2 days | 6, D1 |
| 10 Remove old-layout code | 0.5 day | §5.8 |

Steps 1 and 2 can run side by side. Steps 3 to 6 are in order. Total for steps 1 to 9:
about 14 to 18.5 working days, plus manual browser checks. D5 is not counted.

---

## 13. Not verified

- The storage name format of `shroud.boxauth.*` (nothing writes it at this commit).
- The real cost of claiming plaintext items in the pool (§5.4).
- That every deployment serves `index.html` with `no-cache`; only the nginx template was read.
- What the shell does with a notification click that names a peer the signed-in account does not
  know (`AppShell.tsx:984`).
- Browser behaviour that needs a real browser: push delivery, worker update timing, quota,
  `indexedDB.databases()` gaps.
