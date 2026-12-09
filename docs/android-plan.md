# Android client — plan

What has to be decided and built for the Android app, beyond what the design already fixes.
Read this before the first commit in `android/`.

| Doc | Role |
| --- | --- |
| `design/Android-App.quill` | Every screen, light and dark, plus the Android-only surfaces (see [Design reference](#design-reference)) |
| [architecture.md](./architecture.md) | Wire formats, sealed shapes, security invariants — all apply unchanged |
| [calls.md](./calls.md) | Call signalling, media, screen sharing, pushes |
| [privacy-options.md](./privacy-options.md) | Privacy settings; Phase 5 (device protections) has Android equivalents below |

**Status (2026-11-13, checked against `dev` `790c84c3`):** the signed-in app is the shell
(`ui/shell/RootScreen.kt`, `ui/shell/MainShell.kt`), with the Lock screen at launch
(`ui/lock/LockScreen.kt`), the call screen (`ui/calls/CallActivity.kt`), the wipe overlay
(`ui/wipe/DeviceWipeOverlay.kt`) and Settings › Delivery (`ui/settings/push/PushDeliveryScreen.kt`).
In [Workstreams](#workstreams), a ticked box names the code that does it and, where one is owed,
the physical-phone run; an open box names what is still missing. Paths there are under
`android/app/src/main/java/de/corespace/shroud/` unless they start with `android/` or `gradle/`.
The dated status notes below are history; where one no longer matches the code, it says so. The
`docs/android-handover*.md` files are history too.

**Status (2026-10-01, wave 1 merged):** the port follows a five-wave plan (W0 contracts, W1
foundations, W2 engines, W3 screens and platform, W4 hardening and release). Waves 0 and 1 are in
`android/` (see [android/README.md](../android/README.md)):

- **Foundations:** the full REST client (`ApiClient`, `ShroudApi`, error model with Retry-After,
  connectivity), the one realtime socket (holders, focus and background frames, backoff), every
  sealed plaintext shape, the v1/v2/v3 envelopes and double ratchet, media crypto, sealed device
  names, safety numbers — all pinned by the iOS and web vectors.
- **Keys:** the sealed key stores, the history-key vault bound to the screen lock (Keystore wrap
  key, system biometric prompt), key-material wipe, and `CryptoController` parity with iOS. The
  Lock screen that opens the vault at launch has since landed (`ui/lock/LockScreen.kt`). Going to
  the background drops the keys after the chosen auto-lock delay (invariant 5), except while the
  vault's own prompt is up.
- **Session:** every authenticated request and the socket report to the session; three 401s in a
  row and `DEVICE_REMOVED` (token-checked) both sign out and delete the stored identity and vault at
  once, as iOS's full wipe does. Log Out deletes them too. The full wipe overlay has since landed
  (`ui/wipe/DeviceWipeOverlay.kt`).
- **UI kit:** every colour token, SwiftUI-matched motion, haptics, icons, tiered glass, toasts,
  list rows, bars, settings parts, menus, sheets, dialogs, pull to refresh — no Material.
- **Seams for wave 2** are published with their final signatures (messaging, contacts, media,
  video, links, notifications, calls, wipe hooks, the shared domain model).
- **Server, iOS, web (wave 1):** the server sends UnifiedPush to Android subscriptions and knows
  background sockets; iOS and web read the Android device kind (4); the web sends delivery acks.

**Status (2026-10-02, phase A system work):** the engines are in the tree. Checked against the code:

- This phone seals its device name with kind byte 4 (`DeviceNameSync`). A custom name an older client saved as kind 0 is re-sealed with kind 4.
- Notifications while the app is closed are UnifiedPush plus the opt-in background connection, default off. Since 2026-10-03, UnifiedPush's embedded FCM distributor is the default when Play Services is installed. It brings no Play Services SDK, and the server reaches it as a Web Push endpoint (see *Choosing a distributor* in [android/README.md](../android/README.md)). One installed distributor is registered; several wait until one is chosen on Settings › Delivery (`ui/settings/push/PushDeliveryScreen.kt`).
- Voice notes are transcribed on device with whisper.cpp. Per-chat language stats are sealed at `language-stats.sealed` and do not leave the phone. The physical-phone RTF gate in [android/README.md](../android/README.md) is still owed.
- Release: R8 and resource shrinking are on. The release build is one APK per ABI (`arm64-v8a`, `x86_64`) and no universal APK. Debug stays `app-debug.apk`. The owner's key is not in the repo. `android/e2e/repro-build.sh` compares two builds signed with a throwaway `/tmp` keystore. `check-native.sh` is POSIX sh and checks every `.so`, including WebRTC. It runs by hand: there is no Android CI workflow (removed in `7d5f9c3c`).

That branch's interim root (`ShroudApp`) is gone. The signed-in UI is the shell (`ui/shell/RootScreen.kt`), and `CallActivity` draws the call screen.

**Status (2026-10-02, `grok/g9-prep`):** this branch prepared the non-UI half of G9. It is merged into `dev` together with `claude/android-ui`, and the points below hold there.

- Production attaches the call engine once, from `AppContainer.onProcessStart`, after the call controller and the call system have started: `calls.controller.attach(callsMedia.engine, callsSystem.system)`. `CallsSystemModule` does not attach, and `onCallPush` is not fed to the push dispatcher. `PushModule` already forwards a call push to `CallController.handleCallPush`.
- A wipe deletes every `cacheDir/shroud-*` file (`WipeHooksImpl.haltWriters` calls `SensitiveTempFiles.sweep()` with no age). Chat lock still passes `SensitiveTempFiles.STALE_AGE_MS` (ten minutes).
- `ShroudApplication` no longer locks chats from `ON_STOP`. `ShellModule.onProcessStart()` stays a no-op. The shell starts from `MainActivity` via `container.shell.startShell()` and owns auto-lock.

Still open from wave 1:

- **Design (W1-DESIGN and the design parts of X1-IOS / X1-WEB): not done.** The kit frames
  (action sheet, alert with a field, inset and compact sheets, menu picker, pull to refresh, light
  and dark context card, toast with action) and the token variables of `design/Android-App.pen`,
  the Log In new-phrase state, the removed-device wipe overlay and the Devices "Android app" tile
  in `design/iOS-App.pen`, and the Devices "Android app" tile in `design/webclient.pen` are not in
  the committed `.pen` files yet.
- **Media crypto speed (media risk R1):** the streaming GCM benchmark
  (`MediaCryptoBenchmarkTest`, 256 MiB, BouncyCastle) measured 2026-10-01 on emulators only:
  Android 17 (API 37, `sdk_gphone64_arm64`) seal 44.3 MB/s, open 45.4 MB/s; Android 11 (API 30)
  seal 66.7 MB/s, open 66.8 MB/s — the API 37 image is below the 50 MB/s target. No physical
  phone measured yet; W2-MEDIA-STORE plans the hardware AES/CTR + GHASH fallback as required
  unless a mid-range ARM64 phone reaches 50 MB/s.
- Not run yet: the logcat review of §6.8 on a physical phone and the manual crypto matrix on a
  Pixel and a Samsung (the emulator runs of the wave 1 device tests logged no token, username or
  key).

Sign Up still has two steps, unlike iOS (*Account*, then *Phrase*; nothing reaches the server
before the phrase step's Create Account), refuses a phone without a screen lock, and asks for
Android 17's local-network permission before the first request to a LAN or emulator-host server.
After unlocking, the main shell opens (`ui/shell/MainShell.kt`); the temporary placeholder with
Log Out that stood in for it is gone.

## Ground rules

- **Same app, not a Material app.** The design is the iOS design. Chrome (app bar, floating tab
  bar, switches, sheets, context menus) is drawn by the app; Material 3 widgets are not used for it.
  Only system-owned UI differs — the list is the *Android · Platform Notes* card in the design file.
- **Same wire.** Envelopes, ratchet, sender tags, sealed device names, media crypto and safety
  numbers must be byte-compatible with iOS and web. Port against the iOS test vectors
  (`ios/shroudTests`), not against prose.
- **Security invariants 1–13 in architecture.md hold.** Where an invariant names Keychain or
  Face ID, the Android mapping is in [Key storage](#1-key-storage-and-unlock).
- **Design stays in sync.** `android/` ↔ `design/Android-App.quill`, as in `docs/agent-rules/design-sync.md`.

## Decisions

These three change the architecture. **All decided on 2026-10-01** by the product owner; the
decision record below supersedes the options tables, which stay for the reasoning.

**Decision record 2026-10-01 (binding):**

- **No Google, one build.** No Firebase/FCM, no Google Play services, ML Kit, Tink or Play Core,
  directly or transitively; no `play`/`foss` flavors. `check` enforces it (`verifyNoGoogleServices`,
  `verifyNoGoogleClasses`).
- **Decision 1 (key storage):** as recommended, with these corrections. Items the phone must read
  while locked — call secrets, the UnifiedPush subscription keys, the notification name cache —
  use a Keystore key without user auth and **without** `unlockedDeviceRequired` (readable after
  the first unlock, iOS `AfterFirstUnlockThisDeviceOnly`). There is **no push name key** on
  Android: UnifiedPush carries the sender inside the RFC 8291 ciphertext. The vault's wrap key is
  imported (not generated) and auth-bound; a software-only Keystore is allowed with a one-line
  notice on the lock screen and in Privacy and Security.
- **Decision 2 (push):** **UnifiedPush** (Web Push RFC 8030/8291 + VAPID, which the server already
  sends) through a distributor the user installs, e.g. ntfy, **plus an opt-in "Background
  connection"**: a foreground service that keeps the WebSocket open for phones without a
  distributor. Messages, call rings and the device-removed wipe arrive through either path. The
  UnifiedPush connector library is not used (it depends on Tink): the app implements the receiver
  protocol and RFC 8291 decryption on BouncyCastle. No FCM routes, table or sender on the server.
- **Decision 3 (calls):** ring when the app is killed or the phone locked — a high-urgency
  UnifiedPush message (`Urgency: high`, TTL 60 s = ring time) or a ring on the background
  connection, then a CallStyle notification with a full-screen intent first, Telecom and the
  `phoneCall` foreground service after. Without the Android 14+ full-screen-intent permission the
  heads-up ring is accepted.
- **Other product decisions** (device kind 4 "Android app", notification permission timing,
  screenshot protection, whisper.cpp transcription, CameraX, own release key with direct APK +
  F-Droid, and the rest) are recorded in the port plan; Play is an optional later channel
  shipping the same Google-free APK.

### 1. Key storage and unlock

iOS: `historyKey` is AES-GCM wrapped under a device key gated by user presence
(`HistoryKeyVault`); identity keys are `WhenUnlockedThisDeviceOnly`; the push name key is
readable after first unlock.

| Question | Options | Recommendation |
| --- | --- | --- |
| Wrap key | Keystore AES key, `setUserAuthenticationRequired(true)`, authenticators `BIOMETRIC_STRONG \| DEVICE_CREDENTIAL` | Yes. StrongBox when the device has it, TEE otherwise; never software-only without telling the user |
| Auth validity | Per-use (`CryptoObject`) vs. time window | Per-use: one prompt unwraps the history key, which then lives in memory as on iOS |
| New fingerprint enrolled | `setInvalidatedByBiometricEnrollment(true)` (key dies) vs. `false` | `true`. The lock screen falls back to the phrase — designed as *Locked — Fingerprints Changed* |
| Weak (class 2) face unlock only | Cannot unlock a Keystore key | Offer screen lock and phrase only; label the button by the enrolled strong biometric |
| No screen lock | — | Refuse to open the vault: *Locked — No Screen Lock* |
| Key needed while locked (call secrets, UnifiedPush keys, notification name cache) | Separate Keystore key without user auth; with or without `unlockedDeviceRequired` | **Without** `unlockedDeviceRequired` (decided): mirrors `AfterFirstUnlockThisDeviceOnly`, since pushes and rings arrive while the phone is locked. No push name key on Android (the sender travels inside the UnifiedPush ciphertext) |

Open: what to show on devices whose Keystore is known to be unreliable (keys lost after OS
update). The phrase path covers it, but it needs a test on at least one such device.

### 2. Push transport

The server speaks APNs and Web Push (`server/crates/shroud-server/src/push/`). It has no FCM
client. Android needs one of:

| Option | Server work | Notes |
| --- | --- | --- |
| **FCM data messages** (high priority) | New FCM HTTP v1 client, new token type | Works on nearly every phone sold with Play services. Google sees ids and the sealed name, same as Apple today |
| **UnifiedPush** | Small: it *is* Web Push (RFC 8291 + VAPID), which the server already sends; allow-list of distributor hosts (`WEB_PUSH_ALLOWED_HOSTS`) needs a policy | For de-Googled phones. The user must install a distributor |
| **Persistent socket** (foreground service) | None | Battery cost and a permanent notification; last resort |

~~Recommendation: FCM first, UnifiedPush second.~~ **Decided 2026-10-01: UnifiedPush plus the
opt-in persistent socket ("Background connection"), no FCM** (decision record above). Android
subscriptions use `PUT /push/web/subscription` with `client: "android"` and a distributor host
policy on the server.

The payload stays ids and a kind; the sender's name travels inside the RFC 8291 ciphertext, which
only this phone can open (no sealed `e` for Android).

### 3. Incoming calls

iOS uses PushKit + CallKit. Android has no equivalent pair; the pieces are:

- Telecom self-managed calls (Core-Telecom Jetpack) for audio focus, Bluetooth and
  interaction with cellular calls.
- A `CallStyle` notification with a full-screen intent, and a `phoneCall` foreground service.
- The full-screen-intent permission is restricted on Android 14+ (granted by default only to
  calling apps; declare it for Play). Without it the ring is a heads-up notification on the
  lock screen — acceptable fallback, already in the design.
- A `call` push (high-urgency UnifiedPush, or the background socket) starts the ring;
  `call_ended` stops it. A distributor broadcast carries no foreground-service start exemption,
  so the notification rings first. Same ids as calls.md.

Decided 2026-10-01: the first release rings when the app is killed (all of the above), on the
UnifiedPush and background-connection transports instead of FCM (decision record above).

## Workstreams

Order is roughly dependency order. iOS sources are the reference implementation.

### A. Foundation

- [x] Project: Kotlin, Jetpack Compose, single activity, edge-to-edge. Min SDK 30 (Android 11,
      the oldest in the test matrix; Keystore auth parameters need it). Blur needs 31, fallback
      designed as *Glass — Without Blur*.
- [x] Theme tokens from the design variables (light + dark), Inter bundled, motion constants
      from `ios/shroud/ShroudUI/Theme/Motion.swift`.
- [x] Reproducible release builds from day one (pinned toolchain, no build timestamps); our own
      release key (decided), so F-Droid can ship our signature. Gradle wrapper pinned by checksum,
      versions in `gradle/libs.versions.toml`, no dependency metadata in the APK. The owner's key
      stays offline. `android/e2e/repro-build.sh` builds twice with one throwaway `/tmp` keystore
      and compares zip entry payloads (v1 signing is off). See the result note in android/README.md.
- [x] `android:allowBackup="false"` and `dataExtractionRules` excluding everything
      (invariant 4: files excluded from backups).

### B. Crypto and storage

- [x] Port `Services/Crypto`: BIP39, identity keys, double ratchet, message and media crypto,
      sender tags, sealed device names, safety numbers. Pass the iOS vectors (wave 1).
- [x] Vault per decision 1, with the Lock screen and the auto-lock delay of privacy-options
      Phase 5. Backgrounding clears the history key and decrypted threads from memory
      (invariant 5). Code: `core/keys/HistoryKeyVault.kt`, `ui/lock/LockScreen.kt`, auto-lock in
      `ui/shell/AppShellController.kt` (`onBackground`, `lockIfAutoLockDue`, `lockChatsInMemory`),
      the delay setting in `ui/settings/privacy/PrivacySecurityModel.kt`. Owed: the Keystore rows
      of the [test matrix](#test-matrix) on physical phones.
- [x] Sealed local store (files, AES-256-GCM under `historyKey`), including `SealedLocalState`
      and the ratchet session store. Code: `core/messaging/local/LocalMessageStore.kt`,
      `core/keys/SealedLocalState.kt`, `core/keys/RatchetSessionStore.kt`.
- [x] Sensitive temp files: app-private cache only, wiped on lock and on start.

### C. Messaging

- [x] REST + WebSocket client, focus reporting (`{type:"focus"}`, `"background": true` for the
      background connection), reconnect rules (wave 1).
- [x] Known traps carried over from iOS: the server re-keys sent messages (drop the client
      id on send), tombstones reach the newest page only, annotation caches need purging.
      Code: `core/messaging/SendPipeline.kt` (`ThreadState.rekey`), `core/messaging/HistoryPager.kt`
      (`tombstonesToPurge`), `core/messaging/DeleteEngine.kt` (`ThreadState.purge`).
- [x] Device removal: `DEVICE_REMOVED` + wake push wipes at once, also when the app is killed.
      Code: `core/auth/DeviceRemovalWake.kt` (`RemovalWake`), `core/push/DeviceRemovalWorker.kt`,
      the `device_removed` kind in `core/push/PushDispatcher.kt`. The emulator engine e2e covers a
      revoke from the other device (android/README.md). Owed: a removal while the app is killed,
      on a physical phone.
- [x] Log out: the wipe sequence in *Log Out — Clearing this phone*, then forget push tokens.
      Code: `core/auth/DeviceWipeController.kt` (`endLocalSession` runs `forgetPush`),
      `ui/wipe/DeviceWipeOverlay.kt`.

### D. Notifications

- [x] Transport per decision 2: UnifiedPush registration (distributor choice, subscription keys
      made on the phone) and the opt-in background connection. Registration is in
      `PushRegistrar`; the choice is drawn on Settings › Delivery
      (`ui/settings/push/PushDeliveryScreen.kt`).
- [x] The receiver decrypts the RFC 8291 message and posts the notification; a process started
      before the first unlock does nothing until the user unlocks (distributors deliver queued
      pushes then).
- [ ] Channels: Messages, Calls, Contact requests. Per-device settings from the server still
      apply; channel settings in Android can override them and the screen should reflect that.
      Done: the Messages, Contact requests and Missed calls channels
      (`core/notifications/NotificationChannels.kt`, `Family`) and the incoming and ongoing call
      channels (`core/calls/system/CallDevices.kt`). Gap: Settings › Notifications reflects only a
      blocked Messages channel (`messagesChannelBlocked` in
      `ui/settings/notifications/NotificationsSettingsScreen.kt`), not Contact requests or Missed
      calls.
- [x] `POST_NOTIFICATIONS` (Android 13+) asked once after the first unlock, then from the
      Settings cards (decided). Code: `NotificationPermissionOnFirstUnlock` in
      `ui/shell/RootScreen.kt`, the card's request in
      `ui/settings/notifications/NotificationsSettingsScreen.kt`.
- [x] Badges: launcher dots; count from the push where the launcher supports it. Code: the
      push's badge as `number` in `core/notifications/SystemNotifier.kt`, `setNumber` in
      `core/notifications/AndroidNotificationSink.kt`. Owed: a look at the dot and the count on a
      Pixel and a Samsung launcher.
- [ ] OEM battery restrictions: detect the common ones and link to the right settings page;
      expect late pushes on Xiaomi, Huawei, Oppo, older Samsung regardless. Gap: nothing detects
      an OEM manager. The app asks once for the system battery exemption when the background
      connection is turned on (`core/push/backgroundconnection/BatteryOptimization.kt`).

### E. Calls and screen sharing

- [x] WebRTC (same stack version policy as iOS), signalling from calls.md unchanged. Code: the
      WebRTC M150 AAR (`gradle/libs.versions.toml`, `webrtc`), `core/calls/media/WebRtcRuntime.kt`,
      the one production attach in `AppContainer.kt` (`calls.controller.attach`). Owed: the Calls
      rows of the [test matrix](#test-matrix) on physical phones (the emulator engine e2e uses a
      fake media engine).
- [ ] Decision 3 for ringing. Audio routing (earpiece, speaker, wired, Bluetooth) via Telecom.
      Done: the ring (`CallStyle` and the full-screen intent in
      `core/calls/system/CallNotices.kt`, self-managed Telecom in `core/calls/system/CallTelecom.kt`)
      and the route seam (`audioRoutes`, `currentRoute`, `selectRoute` in `core/calls/CallSeams.kt`).
      Gap: the call screen has only the speaker toggle (`ui/calls/CallScreen.kt`); nothing picks a
      wired or Bluetooth route.
- [x] Mic level for the speaking indicator: iOS polls sender stats
      (`media-source.audioLevel`); same approach works here. Code: `audioLevel` in
      `core/calls/media/CallMediaStats.kt`, `CallController.localAudioLevel`,
      `core/calls/SpeakingMeter.kt`.
- [x] Screen share: MediaProjection + `mediaProjection` foreground service; consent dialog at
      every start; tolerate single-app sharing (Android 14+) and projection stopping on its own.
      App audio capture (`AudioPlaybackCapture`) is possible on Android where iOS has none —
      not in v1 (decided). Code: the consent launch in `ui/calls/CallScreen.kt`
      (`createScreenCaptureIntent`), `core/calls/media/ScreenCaptureSource.kt` (its
      `MediaProjection.Callback.onStop`), the `mediaProjection` service type in
      `core/calls/system/AndroidCallSystem.kt` (`screenShareStarted`). Owed: the Screen
      share row of the [test matrix](#test-matrix).
- [x] Proximity sensor screen-off during voice calls (iOS gets it for free). Code: the
      `PROXIMITY_SCREEN_OFF_WAKE_LOCK` in `core/calls/system/CallDevices.kt`.

### F. Media, links, voice

- [ ] Metadata strip before encrypt: EXIF/XMP/IPTC for JPEG, HEIC, PNG, WebP; test with real
      Samsung and Pixel camera files (iOS found HEIC XMP and JPEG APP13 survivors). Done: the
      JPEG, PNG and HEIF scrubbers (`core/media/scrub/MediaMetadataScrubber.kt`); WebP is never
      passed through and is re-encoded (`allowsPassthrough` in `core/media/scrub/ImageHeader.kt`).
      Gap: no real camera files have been run. `RealCameraPhotosTest` skips itself unless
      `SHROUD_REAL_PHOTOS` points at a folder of them, and none are committed.
- [x] Photos through the system photo picker; `READ_MEDIA_*` only for the Recents strip,
      with the denied and partial states from the design. Code: `PickVisualMedia` in
      `ui/conversation/pickers/MediaPickers.kt`, `ui/conversation/attach/PhotoAccess.kt`.
- [x] Video: trim, transcode, thumbnails (Media3 Transformer); match the iOS output limits.
      Code: `core/media/video/VideoEncoder.kt` (trim, mute, poster),
      `core/media/video/Media3VideoExporter.kt`, the limits in `core/media/video/VideoPlanner.kt`.
- [x] Link previews fetched on device, user agent rule from iOS (`WhatsApp/2…`), sealed into
      the message. Code: `core/links/LinkPreviewFetcher.kt` (`USER_AGENT`),
      `core/links/LinkPreviewComposer.kt`.
- [ ] Voice messages: record, waveform, playback. Transcription: whisper.cpp on device, with
      sealed per-chat language memory (`TranscriptionLanguageMemory`); still gated by a benchmark
      on a mid-range phone ([android/README.md](../android/README.md)); the Transcription screen's
      copy depends on it. Done: `core/voice/VoiceRecorder.kt`, `core/voice/VoiceWaveform.kt`,
      `core/voice/VoicePlaybackCoordinator.kt`, `core/transcription/WhisperCppEngine.kt`,
      `core/transcription/TranscriptionLanguageMemory.kt`. Gap: the P7 benchmark on physical
      phones; only emulator numbers exist, and they fail the gate.

### G. Device protections (privacy-options Phase 5 equivalents)

- [x] **Screenshots / recents.** Recents cover is designed. Decided: a per-API-level scheme
      (`FLAG_SECURE`, Recents, the recording callback) behind one switch, on by default, like
      iOS's "Hide chats during screen recording". Code: the API table in
      `ui/shell/WindowProtection.kt`, `ui/shell/ScreenCaptureMonitor.kt`,
      `ui/shell/PrivacyCover.kt`. Owed: Recents and a screen recording on a phone at API 30–32,
      33–34 and 35+.
- [x] **Keyboards.** iOS can refuse third-party keyboards; Android cannot. Set
      `IME_FLAG_NO_PERSONALIZED_LEARNING` on composer, search and phrase fields, and drop the
      "Only Apple keyboards" switch from the Android privacy screen. Code: `NoLearningTextInput`
      in `ui/components/SearchField.kt`, used by `ui/conversation/composer/ChatComposer.kt` and
      the phrase field in `ui/onboarding/LogInScreen.kt`; the privacy screen has no keyboard switch
      (`ui/settings/privacy/PrivacySecurityModel.kt`).
- [x] Clipboard: mark phrase copies sensitive (`EXTRA_IS_SENSITIVE`) and clear as iOS does.
      Code: `ui/onboarding/PhraseClipboard.kt` (the sensitive flag, cleared after a minute).

### H. Platform polish

- [ ] Predictive back for every dismissible surface (storyboard in the design). Done: pushed
      screens (`PredictiveBackHandler` in `ui/shell/StackHost.kt`) and every menu, sheet and dialog
      (`ui/components/OverlayHost.kt`). Gap: the full-screen layers (media viewer, photo and video
      compose, camera, QR scanner, onboarding) close on a plain `BackHandler` with no back
      animation, for example in `ui/conversation/composer/ComposeMediaLayers.kt`.
- [x] IME insets: composer follows the keyboard frame by frame (*Conversation — Keyboard Open*).
      Code: `WindowInsets.ime` in `ui/conversation/composer/ComposeSeams.kt` and
      `ui/conversation/ConversationScreen.kt`.
- [x] Window sizes: 360 dp minimum, list–detail from 600 dp. Code: `twoPaneMinWidth` and
      `listPaneWidth` in `ui/shell/ShellLayoutMath.kt`. Owed: the foldable row of the
      [test matrix](#test-matrix).
- [x] App icon switch (Detailed / Simple) via `activity-alias`. Code: `.LauncherDetailed` and
      `.LauncherSimple` in `android/app/src/main/AndroidManifest.xml`. Owed: the switch on a
      Samsung launcher.
- [x] Haptics mapped from `Haptics.swift`; long-press menu timing from the iOS numbers. Code:
      `ui/theme/Haptics.kt`, `MESSAGE_LONG_PRESS_MS` (0.25 s, as iOS) in
      `ui/conversation/gestures/MessageGestures.kt`.
- [ ] Accessibility: TalkBack labels, font scale up to 200 %, touch targets 48 dp. Done: labels
      and semantics on the shared components and most screens. Gap: no pass over every screen at
      200 % font and for 48 dp targets, and no TalkBack run on a phone.

## Server changes

- [x] UnifiedPush for Android subscriptions (`client: "android"`, distributor host policy,
      `UNIFIEDPUSH_*` settings), background sockets that never count as online; tests in
      `api_push.rs` (wave 1).
- [x] Call pushes for Android: `call` / `video_call` / `call_ended` as high-urgency Web Push with
      TTL = ring time, sent regardless of foreground (wave 1).
- [x] Device list: kind byte 4 "Android app" in the sealed device name; iOS and web read it
      (wave 1); Android writes it (`DeviceNameSync`, kind 4, including a custom name an older
      client saved as kind 0).
- [ ] Share links (`/u/<code>`): Android App Links need `/.well-known/assetlinks.json` with our
      release-key fingerprint. Gap: the manifest asks for verification (`autoVerify` on the
      `/u/` filter in `android/app/src/main/AndroidManifest.xml`), but nothing serves the file.

## Test matrix

| Area | Minimum |
| --- | --- |
| Keystore | One StrongBox phone (Pixel), one TEE-only, one Samsung (also: the vault prompt on One UI); enrol a new fingerprint; remove the screen lock; reboot, unlock, and receive the queued push |
| Push | UnifiedPush with ntfy and the background connection; app killed, Doze, battery saver, one aggressive OEM; AOSP images without Google APIs |
| Calls | Locked, in another app, killed; Bluetooth headset; cellular call arriving mid-call; iPhone ↔ Android and web ↔ Android |
| Screen share | Whole screen and single app; stop from the system chip |
| Media | Metadata strip on real camera files per vendor |
| Layout | 360 dp phone, foldable unfolded, font scale 200 %, dark theme, Android 11 (no blur) |

## Release

- Own release key; direct APK and F-Droid (reproducible build) are the channels (decided). Play
  is an optional later channel shipping the same Google-free APK; it would add the data-safety
  form and the foreground-service and full-screen-intent declarations (`phoneCall`,
  `mediaProjection`, `microphone`, `specialUse` for the background connection). Never `camera`:
  the call service is `phoneCall|microphone|mediaProjection` (calls D3). The release APKs are
  per-ABI (`arm64-v8a`, `x86_64`) with no universal APK. R8 and resource shrinking are on. The
  key stays offline; `android/e2e/repro-build.sh` is the two-build compare. 16 KB alignment is
  `android/app/src/main/cpp/check-native.sh` (POSIX sh). Listing copy is
  `android/fastlane/metadata/android/en-US/`. `fdroid build` is not run from this repo. The
  build recipe, the foreground-service notes and choosing a distributor are in
  [android/README.md](../android/README.md).

## Design reference

Sections in `design/Android-App.quill` that exist only for Android:

| Section | Holds |
| --- | --- |
| Android · Platform Notes (card) | Every deviation from iOS in one place |
| Dark Theme | Eleven screens in dark; all colours are themed variables |
| Android · System Surfaces | Notification shade per kind, incoming-call heads-up, incoming call on a locked phone, recents cover |
| Android · Permissions | System dialogs and denied states for notifications, microphone, camera, photos |
| Android · Keyboard & Screen Sizes | Keyboard open, five screens at 360 × 800, two-pane layout |
| Android · Back, Fallbacks & Recovery | Predictive back storyboard, glass without blur |
| Lock | *Locked — System Biometric Prompt*, *Locked — Fingerprints Changed*, *Locked — No Screen Lock* |
| Screen Share | *Screen Share — System Consent* |
| Onboarding (right of the Platform Notes card) | *Sign Up — Phrase* (+ Dark), *Sign Up — No Screen Lock*, *Log In Flow — Phrase Step · At Launch*, *Permission — Local Network*, *Sign Up — Phrase · Local Network Denied* |

Not designed yet (wave 3 design work, now that the decisions are taken): the Android privacy
screen without the keyboard switch and with the screen-capture switch (G), the push delivery
screen (distributor choice, background connection, battery restriction help) (D), and the
Transcription copy for whisper.cpp (F).
