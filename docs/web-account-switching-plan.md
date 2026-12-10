# Switching between signed-in accounts in the web client — implementation plan

**Status:** proposed 2026-12-10. Steps 1 (`48f96788`) and 2 are built. Builds on per-account storage
([web-account-storage-plan.md](./web-account-storage-plan.md), steps 1–9, deployed).
**Design:** `design/webclient.quill`, approved 2026-12-10:

- "Desktop — Account menu · Accounts";
- "Desktop — Switch account · PIN";
- "Desktop — Unlock · Choose account";
- "Desktop — Add account";
- "Motion — Account switch", which holds the timings.

**Owner's decisions (2026-12-10):**

- **N1.** Every signed-in account gets its notifications while Shroud is closed. Those for an
  account that is not open show the neutral line from step 8.
- **N2.** At most 3 signed-in accounts per browser.
- **N3.** Switching asks for the PIN of the account being opened.
- **N4.** No list of accounts on the login page.

## 1. Words

- **Open account:** the one `shroud.session` names. Its chats are on screen, or behind the lock
  screen. Only one account is open per browser, in every tab.
- **Signed-in account:** it has a live server session, its token sealed in its own vault, and its
  own PIN. It can be switched to with that PIN.
- **Kept account:** signed out on this browser (Forgot PIN, 14 idle days, "Use a different
  account"). Only its sealed chats remain, waiting for its phrase. It is **not** in the switcher.
  Add account signs it in again.

## 2. What the browser stores

| Item | Today | New |
| ---- | ----- | --- |
| `shroud.session` | the signed-in account (meta, no token) | unchanged: the **open** account |
| `shroud.a.<U>.session` | — | the meta of a signed-in account that is not open (`{ user, device, at }`, the same clear facts `shroud.session` holds), with `at` = when it was last open. Its presence means "signed in, switch with its PIN". |
| Sealed token `shroud.a.<U>.token.<U>` | removed by `clearSession` | stays while U is signed in, open or not |
| PIN wrap and PIN guard | per account already | unchanged |
| `shroud.worker-state` `/signed-in` | the signed-in account | the open account (`mirrorSignedIn` on every switch) |

No migration: a browser from before this has one open account and no `.session` items.
The stash item is namespaced, so every per-account wipe (logout, removal, quiet wipe) already
deletes it.

## 3. Operations (`web/src/accountSwitch.ts`, new)

- `signedInAccounts()`: the open account first, then the stashed ones, most recently open
  first.
- `canAddAccount()`: fewer than 3 (N2).
- `stashOpenAccount()`:
  1. `lockNow()`, so the vault closes and the token leaves memory;
  2. copy the `shroud.session` meta to `shroud.a.<U>.session` with `at = now`;
  3. remove `shroud.session`.
  None of `clearSession`'s steps run: no kept mark, the sealed token stays, the hash stays.
- `openAccount(U)`:
  1. stash the open account;
  2. write U's meta to `shroud.session`;
  3. delete U's stash item;
  4. `setLocked(true)`;
  5. `mirrorSignedIn()`;
  6. post `{ type: "switch" }` on `shroud.accounts`.
  The caller routes to `/unlock`, which then asks for U's PIN.
- **Expiry rule:** a stashed account whose `at` is more than 14 days old is not opened by its
  PIN. `openAccount` treats it as today's idle expiry: `clearSession` for U makes it kept, and
  the login asks for its phrase. This mirrors `expireIfStale`, which only ever sees the open
  account.
- `promoteNextAccount()`: if there is no `shroud.session` but stashed accounts exist, the most
  recent becomes open, locked. It runs once at load, before the first render (`main.tsx`, after
  `finishWipeOnLoad`). So after the open account logs out or is removed, the page lands on the
  next account's lock screen instead of the welcome page.
- **Not during Forgot PIN:** `promoteNextAccount` does nothing while an account waits for its
  phrase in this tab: the session-storage note `shroud.phrase-pending`, set by `clearSession`
  and cleared by the phrase step or Back. Otherwise a reload in the middle of Forgot PIN would
  open the next account and hide the phrase step. In a new tab the next account opens, and the
  kept account is reached with Add account, as designed.
- **Other tabs:** they follow a switch. A `switch` message, or a `storage` event on
  `shroud.session` naming another user, makes them `lockNow()` and reload onto `/unlock`.
  Two tabs never show two accounts. This uses the channel `shroud.accounts` that the storage
  plan (§2.8) reserved.

**Never switch during a call.** With a call ringing or running, the switch entries are disabled
with the hint "End the call to switch accounts". A switch closes the socket the call needs.

**As built (step 2, 2026-12-10):**

- **`accountStorage.ts`:** a new single, `SIGNED_IN_NAME = "shroud.signed-in"`, stored as
  `shroud.a.<U>.signed-in`.
- **`accountSwitch.ts`** provides:
  - `signedInAccounts`, `canAddAccount` (`MAX_ACCOUNTS = 3`);
  - `rememberOpenAccount`, `openAccount` (`opened`, `expired`, `unknown` or `busy`),
    `promoteNextAccount`;
  - `onAccountsChanged`, `blockSwitching` and `switchBlockedBy`;
  - `followAccountSwitches`.
- **One change from §3:** the open account is *remembered* (its facts copied, its vault
  closed), and the next login or `openAccount` overwrites `shroud.session` in one write. The
  pointer is never removed in between. Other tabs therefore see one change from A to B, and a
  tab never promotes an account in the gap. `followAccountSwitches` follows exactly that: a
  `storage` event whose old and new value name different accounts, or a `switch` on the
  channel. A login where nobody was open, or the same account written again, is not a switch.
- **`session.ts`:** `clearSession` writes the tab note `shroud.phrase-pending`, and `saveSession`
  removes it.
- **`main.tsx`:** follows other tabs from the start, and calls `promoteNextAccount()` before the
  first render. `App` re-reads the session on `onAccountsChanged`.
- **Not wired yet:** nothing registers `blockSwitching` for calls. That comes with the switch
  entries in step 4.
- **Tests:**
  - `accountSwitch.selftest.ts`: remembering and opening keep every other account item byte for
    byte; locked after a switch; the channel; the limit; a call blocks a switch; the 14-day rule;
    promotion order, skipping a wipe and Forgot PIN; following other tabs;
  - `accountWipe.selftest.ts`: a quiet wipe removes a remembered account, and logging out the
    open account keeps the other byte for byte and promotes it;
  - `workerState.selftest.ts`: the phrase-pending note.
  The web suite has 66 files, all pass. Each of 11 deliberate breaks made a test fail. One
  first got through (the open account listed twice right after it was remembered) and has a
  check of its own now.

## 4. Server (N1): browsers may share one push endpoint

`web_push_subscriptions_endpoint_idx` is unique today, so a browser endpoint belongs to one
device. The `409 PUSH_TOKEN_IN_USE` rule keeps someone who knows an endpoint from taking it away
from another account.

- **Migration `035`:** drop the unique index and create a plain one on `endpoint`.
- **`put_web_subscription`, browser endpoints:**
  - still move away from this account's other devices, and from devices with no live session
    (today's `DELETE … USING devices`);
  - another account's signed-in device keeps its row, and this device gets its own row (no 409);
  - each row keeps its own keys, which are the same browser's keys.
  Android endpoints keep today's rule (`409`): one app install belongs to one account. Without
  the unique index the code enforces it: under the address lock the route already takes
  (`lock_push_address`, a transaction-scoped advisory lock on the endpoint), an Android
  registration is refused while another account's live device holds the endpoint, and a
  browser registration is refused while an Android row holds it. Concurrent registrations of
  one endpoint run one at a time, as now.
- **Why taking nothing away is safe:** a row only adds a recipient. Pushes for a row are
  encrypted with that row's keys. An attacker who registers someone's endpoint with made-up
  keys sends pushes that browser cannot decrypt, so they are dropped. Without that browser's
  auth secret, nothing can be shown there.
- **Each signed-in account's device has its own row, so the browser gets each account's
  pushes:**
  - the open account's show the sender, as before;
  - the others' show the neutral line (step 8, tag `other_account`, which replaces itself).
- **Step 9's wake-up table stays.** Its rows go with logout and removal as before. Removing it is
  later clean-up, not part of this work.
- **Tests (`api_notifications.rs`):**
  - two accounts' browser devices register one endpoint, and both get their message pushes;
  - an Android endpoint still answers 409;
  - one account's logout deletes only its own row.
  `migrations_backtest.rs` checks the count and that the index is no longer unique.
- **Web:** the Settings "in use by another account" note (step 6) can no longer appear with a
  new server, but stays for older ones.

**As built (step 1, 2026-12-10):**

- Migration `035_shared_web_push_endpoints.sql` drops the unique index and adds a plain one.
- `put_web_subscription` refuses only when an Android row is involved (`client = 'android' OR
  $3 = 'android'`), under the existing `lock_push_address`. Its comment explains the exception.
- The step 9 test no longer expects the browser refusal.
- New test: `accounts_on_one_browser_share_its_push_endpoint`. It covers:
  - two rows on one endpoint, each account's message reaching its own row;
  - the move within one account;
  - logout taking only its own row;
  - Android refused both ways.
  `migrations_backtest.rs` checks that the endpoint index is not unique.
- The server suite has 415 tests, all pass. Each of 3 deliberate breaks made a test fail: no
  sharing at all, a browser joining an Android endpoint, and the unique index left in place.
- `sqlx::migrate!` embeds the migration files when the code compiles, so a test binary built
  while a migration was being edited keeps the old one. `touch` the files that call it before
  testing again.

## 5. Lock screen (`screens/Unlock.tsx`)

- With two or more signed-in accounts, the account chip becomes a button with the round chevron.
  It opens the list that grows out of the chip ("Unlock · Choose account"):
  - the open account, with a check;
  - the others;
  - Add account, shown when `canAddAccount()`.
  The list closes on the chip, Escape, or any press outside. With one account, the chip is
  plain, as today.
- **Picking an account** calls `openAccount(U)`. `App` reads the session only when it renders,
  so `accountSwitch.ts` emits an `accounts-changed` event (a small subscribe function, the same
  shape as `onDeviceRemoved`). `App` and Unlock re-render on it, and Unlock re-renders for U in
  place, keyed by user id, with motion sequence 2: the avatar flight, the rolling handle, headline and label, the
  drained dots and the card's give. The keypad then checks U's PIN with U's own guard
  (`unlockWithPin(U)`; nothing in it changes).
- **Arriving by a switch** sets the router state `{ switchedFrom: U0 }`. The screen then reads
  "Switch to @U" and shows "Back to @U0", which calls `openAccount(U0)`.
- "Use encryption phrase instead" and Forgot PIN apply to the open account, as today.

**As built (step 3, 2026-12-10):**

- **New files:**
  - `components/AccountSwitcher.tsx`: the chip and its list;
  - `components/RollLine.tsx`: the rolling headline, lede and keypad label;
  - `motion/spring.ts`, `motion/fly.ts`, and `motion/spring.selftest.ts`.
- **Differences from the plan:**
  - Add account is not in the list yet; it comes with step 4.
  - `ContextMenu` keeps its own `fly` for now. `motion/fly.ts` is new, and the two are merged
    in step 4, when the menu gets its accounts section.
  - With several accounts, the trust line reads "Each account here has its own PIN".
- **A fix to step 2, found in the browser check:** `finishWipeOnLoad` runs before
  `promoteNextAccount`. It took a load with signed-in accounts but nobody open for data a past
  logout left behind, and swept the whole browser. `accountPresence.signedInHere` now protects
  those accounts: `hasOrphanedAccountData` and `leftoverAccounts` treat them like kept ones.
  `accountSwitch.selftest.ts` checks both, and two deliberate breaks each made it fail.
- **Browser check** (throwaway server and database, incognito tabs). Two accounts were signed in,
  each with its own PIN:
  - a reload with nobody open promoted the last account, locked, with its data intact;
  - the list opened from the chip, and closed on a press outside and on Escape, with focus back
    on the chip;
  - picking the other account flew its avatar into the chip and left no clone, and the screen
    read "Switch to @…" with "Back to @…";
  - the other account's PIN was refused ("Wrong PIN. 9 attempts left."), and its own opened its
    chats;
  - a second tab followed each switch and stayed locked;
  - the first account still opened with its PIN after the switch back.

## 6. Account menu (`components/Rail.tsx`, `components/ContextMenu.tsx`)

- **The header becomes the accounts section ("Account menu · Accounts"):**
  - the open account, with a check;
  - each other signed-in account, as "PIN to switch";
  - Add account (disabled at 3, with "3 accounts is the most on one browser").
  Then come Profile and Settings, and "Log out of @U", which logs out only the open account.
- **Picking another account runs motion sequence 4.** `ContextMenu` gains a closing variant
  that drains the menu into the picked row's avatar, using the clip-path and `fly` code it
  already has. The chats lock behind it, then `openAccount(U)` and the route change to `/unlock`.
  The unlock screen receives the avatar's last rectangle in the router state, flies its own copy
  into the chip and unfolds the chip.
- **One change from the prototype:** the real lock screen is its own route, not an overlay on
  the chats. So the chats dim fully to the lock screen's black (not 0.35) by the time the route
  changes. The swap is then a single identical frame, never a cross-fade. The storyboard frame
  is updated to match.

## 7. Add account (`screens/Auth.tsx`, route `/add-account`)

- It is the login form in "adding" mode ("Desktop — Add account"):
  - it ignores the open session;
  - "Back to chats" returns to `/app` (from the lock screen: to `/unlock`).
  The open account stays unlocked until the new login succeeds.
- **When the password step returns a session for U2:**
  - U2 is already signed in here: "@U2 is already on this browser", plus a switch button;
  - otherwise `stashOpenAccount()`, then today's login continues (`saveSession`, phrase, PIN
    for U2).
  A device-limit answer runs today's dialog.
- At 3 accounts the route redirects to the menu's disabled state. It never shows a form that
  cannot finish.

## 8. Logout, removal, expiry

- **Logout** of the open account: today's per-account wipe (step 4). Other signed-in accounts
  make it not the last, so they keep everything. The dialog's reload lands on
  `promoteNextAccount()`: the next account's lock screen.
- **Removal or deletion** of a stashed account: the probe (step 5) or the push (steps 6 and 8)
  wipes it quietly, and its stash item goes with its namespace.
- **The open account removed:** today's dialog, then `promoteNextAccount()`.
- A forced sign-out (401) of the open account wipes it, as today, then promotes the next.

**As built (step 4, 2026-12-10):**

- **No explicit stash in Auth.** `saveSession` itself keeps the account it replaces: when the
  stored session belongs to another user who has a vault here, it locks the tab and writes that
  account's signed-in note (token cleared) before saving the new one. That covers login, signup
  and anything else that calls `saveSession`, so `SignUp.tsx` needed no change.
  `rememberOpenAccount` now writes the same note through `writeSignedInNote`.
- **Signup from Add account** goes through route state (`/signup` with `{adding: true}`), so the
  signed-in user can reach it.
- **"Already on this browser"** is checked against `signedInAccounts()` before the password goes
  to the server; the switch button opens that account's lock screen.
- **Back from Add account** reopens the account that was open before (`openAccount`), because a
  started login may already have cleared the session.
- **An expired account** (away more than 14 days) goes to `/add-account` with its username and a
  notice, from the menu and from the lock screen.
- **`ContextMenu`** gained `section` (rendered above the items), `className`, and a `drain` exit
  through `useMenuExit()`. Its own open/close `fly` is still separate from `motion/fly.ts`.
- **The hand-off across the route change** is `handOff`/`takeHandOff` in `motion/fly.ts`: the
  avatar clone stays on the body (at most 1.5 s) until the lock screen's switcher takes it.
- **"Switched from" reaches the lock screen** through `noteSwitchedFrom` in `Unlock.tsx` as well as
  route state: App's own redirect to `/unlock` replaces the history entry and drops the state.
- **The call guard** is `blockSwitching(() => callHoldsTab() ? "End the call to switch accounts" :
  null)`. It sees only this tab's call; a call in another tab doesn't block a switch here.
- **Logout** confirmation copy is unchanged ("Log out of Shroud?"); it still says what is deleted
  for this account. The reload lands on the next account's lock screen.

**As built (step 5, 2026-12-10):** the mobile frames in `design/webclient.quill` turned into code,
so this step is a `TASK:` rather than `DOCS:`.

- **Settings → Account** (`components/settings/AccountView.tsx`) opens with a new profile card
  (card D): a tinted band, the avatar over its edge, and the QR code and invite link as two round
  icon buttons (labelled and titled "Show QR code" / "Copy invite link"; a copied link is
  announced). Under it, **Other accounts** lists the other signed-in accounts ("@alice · PIN to
  switch") and Add account, with the note on PINs and the limit. It shows on desktop too. A row
  switches through the shell's `switchAccount`, the same flow as the account menu; the drained
  avatar is a picture of the row's avatar. The call guard and the 3-account limit apply as in the
  menu. The list re-reads on `onAccountsChanged`.
- **Lock screen on a phone** (≤900px, where the rail and its account menu are gone): the chip
  opens `components/AccountSheet.tsx`, a bottom sheet over a scrim, instead of the list that grows
  from the chip. It rises on SNAP and closes on the scrim, Escape, a drag down past 80px or a
  flick. Rows are 60px with 40px avatars; the open one says "current". Crossing the breakpoint
  while it is open closes it.
- **Add account** (`AuthLayout` `plain`): when adding, a phone shows no logo or tagline and the
  form starts at the top with Back. The subtitle ends "…switch between them from the account
  menu" on desktop and "…in Settings" on a phone.
- Browser check (throwaway Postgres and server, incognito profile): one account shows only Add
  account; a second one appears under Other accounts; the Settings row lands on that account's
  "Switch to @…" screen with "Back to @…"; the phone sheet opens flush with the bottom, closes on
  the scrim, a short drag springs back and a long one closes, Escape closes, picking an account
  switches the chip; Add account on a phone shows the new layout and copy.

## 9. Motion (`web/src/motion/`)

- `spring.ts` samples a spring into a `linear()` easing, with a cubic fallback where `linear()`
  is missing (as `--roll` does). Snap spring: 520/34. Flight spring: 420/30.
- `ContextMenu`'s `fly` moves to `motion/fly.ts`, used by the menu and the lock screen. The
  clone loses its id, positions are measured from the padding box, and the handover happens in
  one frame.
- **`prefers-reduced-motion`:** everything changes in place.
- Every trigger acts on `pointerdown`, with keyboard activation kept on Enter and Space.

## 10. Steps

| # | What | Commit |
| - | ---- | ------ |
| 1 | Server: browsers share an endpoint (§4); tests; `server-plan.md` | `TASK: Let several accounts on one browser share its push endpoint.` |
| 2 | Web: signed-in accounts and switching primitives (§2, §3), no UI; `accountSwitch.selftest.ts` | `TASK: Keep several web accounts signed in and switch the open one.` |
| 3 | Web: lock screen switcher and switch PIN screen with their motion (§5, §9) | `TASK: Switch accounts from the web lock screen with each account's PIN.` |
| 4 | Web: account menu, Add account, limit, logout promotes (§6–§8). Quill first: the menu's disabled Add account at 3 accounts, the "End the call to switch accounts" hint on the switch rows, and the storyboard's sequence 4 dimming fully to black (§6) | `TASK: Add and switch web accounts from the account menu.` |
| 5 | Mobile frames in Quill and their code (profile card, Other accounts, phone sheet, Add account on a phone), docs (`web-client.md`, this plan "as built"), browser check | `TASK: Switch web accounts from Settings and a phone sheet.` |

Steps 1 and 2 can be built in either order. Step 3 needs step 2. Step 4 needs steps 2 and 3. I
stop for your approval and the commit after each step, as before.

## 11. Tests and checks

- **`accountSwitch.selftest.ts`:**
  - stash and open keep the sealed token, the hash and the PIN wrap byte for byte;
  - opening writes `shroud.session` and removes the stash item;
  - the 14-day rule;
  - `promoteNextAccount` picks the most recent;
  - the limit;
  - other tabs follow (channel and `storage` event);
  - no switch during a call;
  - `mirrorSignedIn` follows the open account.
- **The wipe tests** gain: logout of the open account with a stashed one keeps the stashed one
  byte for byte and promotes it, and a quiet wipe of a stashed account removes its stash item.
- **The worker and push tests:** two rows on one endpoint; the neutral line for the account that
  is not open.
- **Server:** §4.
- **Browser check** (throwaway server, database and profile):
  - sign in A, add B, add C, and confirm a 4th is refused;
  - switch A → B → A with each PIN, from the menu and from the lock screen;
  - a second tab follows;
  - a message to the account that isn't open arrives as the neutral line;
  - log out B and land on the next account's lock screen;
  - remove C on another device, and C disappears;
  - try the motion in slow motion and with reduced motion.

## 12. Risks

- **A sealed token stays on disk for every signed-in account.** It has the same protection as
  the open account's token while locked: it is sealed in that account's vault and opens only
  with that account's PIN, which needs the server's pepper. That is no weaker than today's locked
  state.
- **More pushes arrive per browser**, one per signed-in account. The neutral line collapses
  them into one notification.
- **The shared endpoint changes a security rule (§4).** The argument for it is in §4, and the
  server tests pin the Android exception.
- **No unread count for accounts that aren't open.** Their counts come from the server with
  their token, which only their PIN can open, so the menu cannot show one. Their notifications
  (the neutral line) are the signal.

- **A tab still running the previous build** does not follow a switch: it keeps the account it
  unlocked until it locks or reloads. It writes only that account's own names (its vault), so
  nothing is mixed. The update banner already asks such a tab to reload.

## 13. Review of this plan (2026-12-10)

Checked against the code at `06ca286b`:

- `session.ts`: `gateSessionLock`, `lockNow`, `clearSession` and `saveSession`.
- `screens/Unlock.tsx` and `crypto/vaultAccess.ts` (`unlockWithPin` takes the user id).
- `components/Rail.tsx` and `components/ContextMenu.tsx` (the morph and flight exist:
  `morphFrom`, `sharedAvatar`, `fly`).
- `index.css`: the `linear()` support check exists for `--roll`.
- `routes/push.rs`: `lock_push_address` serializes one endpoint.

Fixed in review:

1. Android uniqueness without the index (§4).
2. How the screen learns about a switch (§5).
3. Forgot PIN plus a reload (§3).
4. The missing design states, and the storyboard update (§10, step 4).
