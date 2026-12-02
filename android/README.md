# Shroud for Android

Kotlin + Jetpack Compose. Plan and open decisions: [docs/android-plan.md](../docs/android-plan.md).
Design: `design/Android-App.quill` — keep it in sync with every UI change (see `docs/agent-rules/design-sync.md`).

**One build, no Google.** There are no product flavors and no Firebase, Google Play services,
ML Kit, Tink, Play Core or analytics code anywhere. Push is UnifiedPush through a distributor the
user installs (for example ntfy) plus an opt-in background connection, off by default. See
*Choosing a distributor*.

## Build and run

Needs JDK 21 and the Android SDK with platform 37. `gradle/gradle-daemon-jvm.properties` pins
the Gradle daemon to JDK 21 (the compiler toolchain is 21 too): Gradle picks an installed JDK 21
and never downloads one, so install it first. Android Studio honours the same criteria.
The build compiles the vendored whisper.cpp (`app/src/main/cpp`, used by the debug test models and
the benchmark), so the SDK also needs the NDK and CMake pinned in `app/build.gradle.kts` (region
native): `sdkmanager "ndk;30.0.16248370" "cmake;4.1.2"`. The APK ships `arm64-v8a` and `x86_64` only.

```bash
cd android
./gradlew :app:assembleDebug
./gradlew :app:testDebugUnitTest
```

Or open `android/` in Android Studio and run the `app` configuration.

The debug build defaults to a self-hosted server at `http://10.0.2.2:8080/api/v1` — the local
stack as the emulator sees the host (see *End-to-end* below). On a physical phone, open the gear
on Welcome and enter your computer's LAN address. Release builds default to the official server.
Sign-up needs a screen lock on the phone. On Android 17 the app asks for local-network (Nearby
devices) access before it reaches a LAN or emulator-host server.

## Checks

```bash
./gradlew :app:testDebugUnitTest :app:lintDebug :app:verifyNoMaterial :app:verifyNoGoogleServices :app:verifyNoGoogleClasses :app:assembleRelease
```

- `verifyNoMaterial` fails on any Compose Material reference in the sources or among the shipped
  libraries: the app draws its own chrome from `ui/theme` tokens.
- `verifyNoGoogleServices` fails if a Firebase, Google Play services, ML Kit, Tink, Play Core,
  install-referrer or data-transport module reaches the debug or release runtime classpath, or if
  the merged release manifest mentions `com.google.firebase`. Play Services and C2DM strings are
  allowed there: the embedded FCM distributor (see *Choosing a distributor*) needs them and ships no
  Google classes (`VerifyNoGoogleServicesTask` in `app/build.gradle.kts`).
- `verifyNoGoogleClasses` reads R8's release mapping and fails if a class from one of those
  packages ships, by its original name. R8 moves most renamed classes into the unnamed package, so
  this (not the dex package list) is what catches an obfuscated or vendored copy. All three run as
  part of `check`.

## Layout

| Path | What |
| --- | --- |
| `app/src/main/java/.../AppContainer.kt` | One per process, built after the first unlock: a registry of lazily built `di/` modules |
| `app/src/main/java/.../di` | One module per package (`NetModule`, `KeysModule`, `AuthModule`, …); only its package fills it |
| `app/src/main/java/.../core/lifecycle` | `AppPhaseMonitor`: Active / Inactive / Background from our activities (iOS scene phase) |
| `app/src/main/java/.../core/model` | `Ids` (UUIDs, lower-case wire form), `Bytes`, `AppClock`; the domain model every engine and screen shares (`ChatMessage`, `MediaTransfer`, reactions, outcomes, `MuteDuration`, peer identity, Notes) |
| `app/src/main/java/.../core/net` | `ApiClient` (OkHttp + kotlinx.serialization), `ShroudApi`, server settings; UUID-typed DTOs in `dto/`, strict dates and serializers in `wire/` |
| `app/src/main/java/.../core/realtime` | The one `RealtimeClient` (holders, focus and background frames, backoff), the event parser and the `AppForegroundCoordinator` |
| `app/src/main/java/.../core/crypto` | BIP39, phrase → identity keys, key bundle, `CryptoController`; the v1/v2/v3 envelopes, double ratchet, media crypto, sealed device names, safety numbers; `ByteOps`, `Primitives`, `LocalHistoryCrypto`, `PeerLocks` |
| `app/src/main/java/.../core/keys` | Sealed key stores (identity, ratchets, peer pins), the screen-lock-bound history-key vault, `LocalNames`, key-material wipe |
| `app/src/main/java/.../core/auth` | Session (`SessionController` with the auth listener every authenticated request reports to, Keystore-sealed `SessionStore`), password strength, the `WipeHooks` seam |
| `app/src/main/java/.../core/{messaging,contacts,media,links,notifications,calls,push,transcription}` | Engines for those packages. `AppContainer.onProcessStart` attaches the call engine once (`calls.controller.attach`) |
| `app/src/main/java/.../core/storage` | `KeystoreSealer`, sealed files in no-backup storage, `StorageSeal` (blocks writes during a wipe) |
| `app/src/main/java/.../ui/theme` | Colour tokens (light/dark), Inter, motion, the design's icons |
| `app/src/main/java/.../ui/components` | The app's own chrome: buttons, glass, toggle, toast, onboarding parts; avatars, chat rows, glass bars, scroll screens, settings rows; the overlay host, menus, sheets, dialogs, pull to refresh |
| `app/src/main/java/.../ui/onboarding` | Welcome, Server settings, Sign Up, Log In |
| `app/src/main/java/.../ui/shell` | The signed-in root: `RootScreen`, `MainShell` and the tab bar, `AppShellController` (lifecycle, auto-lock), window protection and the privacy cover |
| `app/src/main/java/.../ui/{lock,chats,conversation,contacts,calls,media,camera,settings,wipe,update,permissions}` | The screens: Lock, chats, conversation and composer, contacts, the call screen, media compose and viewer, camera, Settings, the wipe overlay, "Update required", the runtime permission requests |
| `app/src/test/java/.../testing` | JVM test kit: `MainDispatcherRule`, `FakeSharedPreferences`, `XorSealer`, `FakeAppClock`, `TempDirRule`, `SealedTestKey` |
| `e2e/` | Local stack and adb scripts (below) |

`UnifiedPushReceiver`, `BackgroundConnectionService`, `BootCompletedReceiver` and
`DecryptedMediaProvider` are implemented. `CallActivity` draws the call screen, also over the lock
screen. The signed-in UI root is `ui/shell/RootScreen.kt`. The launcher entry points are two
aliases of `MainActivity` (`.LauncherDetailed`, enabled, and `.LauncherSimple`), switched by the
logo setting.

## End-to-end (local stack)

Needs Docker, cargo and the Android SDK; nothing leaves the machine.

```bash
e2e/stack-up.sh             # Postgres, Redis, ntfy (the push server) in Docker + the API from server/ on :8080
e2e/emulator-setup.sh       # per emulator: PIN 1234, ACCESS_LOCAL_NETWORK (Android 17), adb reverse for ntfy
e2e/unlock.sh               # after a cold boot: wake and enter the PIN if the lock screen shows
e2e/launch.sh               # force-stop + cold start, prints the launch time
e2e/ui.py dump | tap <text> | wait <text> | type <text> | key <code> | shot <file>
e2e/enter_phrase.sh "<12 words>"
e2e/reset-limits.sh         # flush the rate-limit windows (auth 10 a minute for every local client together)
e2e/ntfy-check.sh           # the server sends a sealed high-urgency ring to the stack's ntfy (X1-SRV-UP's ignored test)
e2e/stack-down.sh
```

ntfy in that stack is only the push server. The distributor the emulator installs is
`e2e/up-stub`, built from this repo (`./gradlew -p e2e/up-stub assembleDebug`). The scripts do
not download an ntfy APK. `up-stub` subscribes to the local ntfy and forwards UnifiedPush
`MESSAGE` intents. See `e2e/up-stub/README.md`.

The wave 1 smoke test (`GET /config`, the socket's `auth.ok`, the vault round trip with real key
routes) runs on an emulator prepared by `emulator-setup.sh`, against the stack; it skips itself
when the API is not reachable:

```bash
./gradlew :app:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=de.corespace.shroud.e2e.W1SmokeTest
```

The wave 2 engine e2e (`EngineE2eTest`) runs the real `AppContainer` with every engine wired
against scripted web peers (`e2e/peer/peer.ts`: each one web account run by the web client's own
crypto, API and call modules with in-memory stores, driven over a loopback control API; the calls
run the web `CallController` on the web selftest's fake media, `e2e/peer/fakeMedia.ts`). Four
peers listen on ports 8099–8102: the chat partner, one added by share code, one added by link, and
one that logs in as this phone's other device. Five tests, each with its own account, cover the W2
cards:

- every kind both ways — text, a reply, link previews small and large, photos (passthrough and
  HD), a video, a voice note, receipts, typing, reactions, deletes for everyone — then Log Out;
- the other device — it reads this phone's sealed name as "Android app", unread and read sync both
  ways, mutes, Notes, delete for me, a reaction 409 it causes, and its revoke wipes this phone;
- chat deletes for both, without and with the peer's consent;
- contacts by share code, link and name, presence, block and unblock, a key change detected and
  trusted;
- calls both ways (ring, accept, sealed offer, answer and candidates, connected, hangup) with a
  fake media engine (`E2eCallEngine`).

Every wipe must leave nothing (`leftovers()` empty). The script bundles the peer with the web's
esbuild (`npm ci` in `web/` first), starts the peers, clears the stack's rate-limit windows before
each test (auth allows 10 requests a minute for every local client together) and fails instead of
skipping when something is missing:

```bash
e2e/engine-e2e.sh emulator-5556                                     # all five tests
e2e/engine-e2e.sh emulator-5556 callsRingConnectAndHangUpBothWays   # one of them
```

`e2e/ui.py type` types in short chunks into the focused field and reads each one back (the
software-rendered API 30 emulator drops characters from long `input text` runs).

Video tests need software decoders on the emulator: start the AVDs with
`-feature -HardwareDecoder` (the default `c2.goldfish.h264.decoder` fails every decode with
`-no-window`). Add `-gpu host` too: headless, the emulator may pick the `swangle` software GLES,
and then every Media3 Transformer encode fails with `eglChooseConfig failed`. The transcription benchmark downloads the public model from huggingface.co on its
first run and keeps it in the app's `no_backup/whisper/`:

```bash
adb shell am instrument -w -e class de.corespace.shroud.core.transcription.TranscriptionBenchmarkDeviceTest \
  [-e models base,small] de.corespace.shroud.test/androidx.test.runner.AndroidJUnitRunner
```

### Voice-note transcription

Voice notes are transcribed on the phone with Qwen3-ASR 0.6B (int8) through sherpa-onnx with ONNX
Runtime, vendored under `android/vendor/sherpa-onnx` (see its `VENDORED.md`) and shipped in every
build (`SherpaQwenEngine`). The model (about 1 GB, with the Silero VAD) is downloaded from
huggingface.co, pinned by size and SHA-256, the first time a note is transcribed, into the app's
`no_backup/qwen3-asr/`, which Log Out keeps. Loaded it takes about 1.5 to 1.9 GB of memory; it is
freed when chats lock and when the app goes to the background. A pinned language is passed to the
model when Qwen3-ASR knows it; otherwise the model detects the language. R8 keeps sherpa-onnx's
classes by name (`app/proguard-rules.pro`), because its native code reads them so.

### Test transcription models (debug builds)

Debug builds can try other models on a voice note beside the normal transcript: Qwen3-ASR 0.6B and
1.7B on a second engine instance (`sherpa-qwen3-test`, which never downloads inside a run), and
Whisper Base and Small (whisper.cpp) if their files are already on the phone. Open Settings ›
Developer, download a Qwen model, then long-press a voice note and choose Transcribe with test
model; the panel shows the text, the time and the memory. Test transcripts stay in memory only.
"Delete downloaded test models" removes the 1.7B only; the app's 0.6B and the VAD stay.

A debug build cannot install over a release build of Shroud: the two are signed with different
keys. To put the debug build on a phone beside the release app, give it its own application id:

```bash
./gradlew :app:assembleDebug -PshroudDebugIdSuffix=.debug
adb install app/build/outputs/apk/debug/app-debug.apk
```

It installs as `de.corespace.shroud.debug` with its own data and needs its own sign-in. Without the
property the debug build keeps `de.corespace.shroud`, which the e2e scripts and instrumented tests
expect.

### Transcription benchmark (P7)

This benchmark measures whisper.cpp, the app's transcription engine before Qwen3-ASR replaced it;
it still runs for comparison. The P7 gate asks for a worst real-time factor (transcription time ÷ audio length) of at most 0.3
with `ggml-base-q5_1` on three physical phones. **Only emulator numbers exist so far**, and the
emulators fail the gate; the phone measurement is still owed. Emulator runs (whisper.cpp 1.9.4,
4 threads, CPU backend `libggml-cpu-android_armv8.2_2.so`, arm64 AOSP images on an Apple-silicon
host; worst RTF over four clips: English 11 s and 60 s, German 13 s and 60 s):

| Device (emulator) | Model | Load | Peak RSS | Worst RTF | RTF of the 60 s clips | Gate (≤ 0.3) |
| --- | --- | --- | --- | --- | --- | --- |
| `shroud_api37` (API 37, 4 cores, 3.9 GB) | base q5_1 | 309 ms | 518 MB | 0.77 | 0.32 / 0.36 | fail |
| `shroud_api37` | small q5_1 | 1 572 ms | 712 MB | 3.39 | 1.12 / 1.17 | fail |
| `shroud_api30` (API 30, 4 cores, 2 GB), run 1 | base q5_1 | 483 ms | 483 MB | 0.65 | 0.29 / 0.32 | fail |
| `shroud_api30`, run 1 | small q5_1 | 671 ms | 601 MB | 1.61 | 0.70 / 0.71 | fail |
| `shroud_api30`, run 2 | base q5_1 | 188 ms | 479 MB | 0.62 | 0.28 / 0.34 | fail |
| `shroud_api30`, run 2 | small q5_1 | 1 055 ms | 665 MB | 2.52 | 1.01 / 1.03 | fail |

The worst RTF is always a short clip: language detection (3–4 s with base on the emulators) runs
before the transcription and weighs most on 11–13 s of audio. Language detection and the
transcripts were right on every run (English 0.95–1.00, German 1.00). The emulator benchmark
numbers in the table were not re-measured for on-device voice-note transcription and are unchanged
from the last measured figures recorded above.

`SERIAL` picks a device when several are attached; ports, container names and the state folder
(server log, media) are in `e2e/common.sh` and can be overridden from the environment. Use AOSP
emulator images without Google APIs: the app must not need them.

## Release

One Google-free build. Release has R8 (`isMinifyEnabled`) and resource shrinking on. It ships two
installable APKs and no universal APK:

| APK | ABI | version code |
| --- | --- | --- |
| `app-arm64-v8a-release.apk` | phones and tablets | `2 * 1000 + versionCode` |
| `app-x86_64-release.apk` | emulators and Chromebooks | `4 * 1000 + versionCode` |

A phone build is `./apk.sh` from the repository root. It saves options in `android/.apk.env` (not committed) and copies a signed APK to the folder you choose. `./apk.sh --edit` changes an option. `-PshroudAbi`, `-PshroudVersionCode`, and `-PshroudVersionName` override the same values for one Gradle run. Leave them unset and the build stays the default: both CPUs, version name `0.1.0`, version code `1`.

Unsigned builds use the same names with `-unsigned` before `.apk`. Debug stays one file,
`app/build/outputs/apk/debug/app-debug.apk`, which the e2e scripts install. `ndk.abiFilters` is
still those two ABIs. AGP rejects that together with ABI splits unless a universal APK is
requested, so the universal flag stays on and the release universal output is disabled.

The release key is an RSA 4096 PKCS12 keystore valid for 30 years, made once by `./apk.sh` (signing
key option 1) at `~/.shroud/shroud-release.p12`; its password is in `android/.apk.env`. Back up both
offline: Android only installs an update signed with the same key, so losing it means every phone
has to uninstall Shroud and its data. Builds signed with the old `apk-test.p12` test key don't
install over release-key builds; uninstall them once. The key is not in this repo or in
`e2e/repro-build.sh`. That script makes a throwaway PKCS12 keystore under `/tmp`, builds the
signed release APKs twice with the same key, and compares zip entry payloads. It does not print
the password. v1 signing is off, so a JAR signature timestamp is not in the APK. The v2/v3
signing block is not a zip entry. If the payloads match and the file bytes differ, the script
reports that and still passes.

```bash
e2e/repro-build.sh
```

16 KB: `app/src/main/cpp/check-native.sh` is POSIX sh. It checks ELF LOAD alignment of every `.so`
in the APK (whisper, ggml, libc++, WebRTC, sherpa-onnx and ONNX Runtime) and runs `zipalign -P 16`. A split APK must contain
its own ABI; any other APK must contain both. It needs `build-tools;36.0.0` for `zipalign` and
`llvm-readelf` from NDK `30.0.16248370`.

```bash
app/src/main/cpp/check-native.sh \
  app/build/outputs/apk/release/app-arm64-v8a-release-unsigned.apk \
  app/build/outputs/apk/release/app-x86_64-release-unsigned.apk
```

Foreground services, as declared: the background connection is `specialUse`, with
`PROPERTY_SPECIAL_USE_FGS_SUBTYPE` "Keeps the connection to the user's Shroud server open to
receive messages and calls without a push service". The call service is
`phoneCall|microphone|mediaProjection`. Incoming calls declare `USE_FULL_SCREEN_INTENT`. Play is
not set up.

Licence notices ship in `app/src/main/assets/licenses/`: one text per component and
`third_party.json`, the list Settings › About Shroud › Open-Source Licenses shows (every module of the
release runtime classpath, plus native code, fonts, icons and data files). After a dependency change,
run `python3 scripts/generate_licenses.py` from `android/` (it calls `:app:dependencies` and reads the
POMs from the Gradle cache) and commit the JSON; it fails when a license cannot be mapped or a text is
missing.

Dependency updates: Dependabot (`.github/dependabot.yml`, the `gradle` entry for `/android`) proposes
the version catalog, plugin and Gradle wrapper updates weekly as pull requests against `dev`. Such a
pull request does not run the licence script, so regenerate the JSON on its branch before merging.

whisper.cpp is the exception: it is vendored, not a Gradle dependency, so nothing proposes its
updates. The copy is **v1.9.4**, commit `927cfce34f31707e17f2bff35c349632fb9e2c3a`, unchanged and
pruned to what the build compiles. To see whether it is behind, compare that tag with the latest
release at https://github.com/ggml-org/whisper.cpp/releases. To update it, follow *Updating* in
`app/src/main/cpp/VENDORED.md`: replace the kept paths from the new tag's archive, then update the
provenance table there, `SHROUD_WHISPER_COMMIT` and `WHISPER_VERSION` in
`app/src/main/cpp/CMakeLists.txt`, the whisper.cpp and ggml versions in `scripts/generate_licenses.py`
and `whisper.cpp-LICENSE.txt` in `app/src/main/assets/licenses/` (then regenerate the JSON), and
re-run the transcription benchmark above.

F-Droid listing copy is `fastlane/metadata/android/en-US/` (`title.txt`, `short_description.txt`,
`full_description.txt`). `fdroid build` is not run here. A builder needs JDK 21, NDK
`30.0.16248370`, CMake `4.1.2`, and `:app:assembleRelease`. No anti-feature is declared in this
repo. ntfy and the Shroud server are chosen by whoever runs them, and this build does not link
Google services (`verifyNoGoogleServices`, `verifyNoGoogleClasses`).

`e2e/repro-build.sh` was run once on this branch with the build cache off. The two signed splits
were byte-identical, including the signing block. No zip entry had to be excluded.

## Choosing a distributor

Nothing arrives while Shroud is closed unless one of these is on.

- **Google Play, when it is installed.** UnifiedPush's embedded FCM distributor (no Play
  Services SDK) is the default. The server POSTs RFC 8291 ciphertext to
  `https://fcm.googleapis.com/fcm/send/…`. Google sees that this install got a push and how big
  it was, not the message. There is no permanent notification.
- **A distributor the user installs.** ntfy is one; it can point at a public server or one they
  host. It is listed on the Delivery screen on every phone, including one with Play Services,
  and choosing it replaces the embedded distributor. With no Play Services and exactly one
  distributor, the app registers that one. With several and no embedded distributor, it waits
  (`NoPushReason.NoneChosen`) until `chooseDistributor` is called. The server still refuses
  Google hosts other than the embedded Web Push endpoint.
- **Background connection.** Off unless turned on (`shroud.push`, default false). It starts a
  `specialUse` foreground service, keeps the WebSocket open with `background: true`, and shows
  "Connected to receive messages". Contacts are not shown this phone as online because of that
  socket. This is the fallback when neither distributor is available.

With neither, `PushCopy` says the phone has no way to receive notifications while Shroud is
closed. Settings › Notifications and Sounds › Delivery (`ui/settings/push/PushDeliveryScreen.kt`)
lists the distributors, lets the user choose one and switches the background connection.

The end-to-end scripts follow the same split. `e2e/stack-up.sh` runs ntfy in Docker as the push
server. The distributor on the emulator is `e2e/up-stub`, not a downloaded ntfy APK.

## Conventions

- iOS is the reference implementation. Port against its code and tests; wire formats must be
  byte-compatible (golden vectors, e.g. `IdentityKeyMaterialTest`). Cite the iOS `file:line` in
  KDoc or test names for ported behaviour.
- Controllers live in `AppContainer` modules, never in an activity; composables reach them
  through `LocalAppContainer`.
- Copy, spacing and colours come from the design file; motion from `ui/theme/Motion.kt`, never
  ad-hoc springs.
- Never log tokens, keys, names or plaintext.
- Fonts: Inter 4.1 (OFL), icons: Lucide and Phosphor paths. Licences in `app/src/main/assets/licenses/`.
