# Shroud iOS

Native SwiftUI client for the E2E encrypted messenger.

## Structure

| Path | Role |
| --- | --- |
| `shroud/App/` | `@main` entry |
| `shroud/Features/` | Screens (MVVM) — 1:1 with `design/iOS-App.quill` |
| `shroud/ShroudUI/` | Reusable components + `Theme` tokens |
| `shroud/Services/` | API client, crypto, persistence (no keys in views) |
| `shroud/Resources/` | Asset catalog (design tokens) |
| `ShroudNotificationService/` | Notification service extension (sealed sender names) |
| `ShroudScreenShare/` | Broadcast upload extension: shares the whole screen into a call (docs/calls.md, "Screen sharing") |
| `ShroudShared/` | Code compiled into the app and its extensions |

Both extensions sign with the team's automatic signing and need the app group
`group.de.corespace.shroud` on their App IDs (`de.corespace.shroud.NotificationService`,
`de.corespace.shroud.ScreenShare`). Xcode registers a new one on the first device build; if it
reports a missing app group, add it to that App ID in the developer portal.

## Run

1. Start the API: `docker compose up -d` then `cd server && cargo run -p shroud-server`
2. Open `shroud.xcodeproj` in Xcode
3. Run on an iOS Simulator — Debug uses `http://127.0.0.1:8080/api/v1`

### A second app next to the installed one

To put a test build on an iPhone without replacing the installed Shroud, build with an id suffix:

```bash
xcodebuild build -project shroud.xcodeproj -scheme shroud -configuration Debug \
  -destination 'id=<device udid>' -allowProvisioningUpdates \
  SHROUD_ID_SUFFIX=.debug "SHROUD_NAME_SUFFIX= Test"
```

The app and both extensions then use `de.corespace.shroud.debug…` and the app group
`group.de.corespace.shroud.debug`, so the two apps share no data, Keychain items or container.
The second app shows as "shroud Test" and gets no push notifications: the server sends them for
the real bundle id only. Without the two settings nothing changes.

## Voice-message transcription

Voice messages are transcribed on the phone with Qwen3-ASR 0.6B through sherpa-onnx
(`shroud/Services/Transcription/SherpaQwenEngine.swift`). The library and its ONNX Runtime are
vendored under `ios/Vendor/SherpaOnnx` and linked into every build configuration by build settings
(see its `VENDORED.md`). The model (about 1 GB, hash-pinned files from huggingface.co) downloads the
first time a note is transcribed, into `Application Support/qwen3-asr`, which survives Log Out.
Loaded, it takes about 1.5–1.9 GB, so it is freed on a memory warning, in the background and when
the chats lock, and loaded again for the next note. WhisperKit stays in the app only as a test
model on the debug Developer screen.

## Test transcription models (debug builds)

Debug builds can try Qwen3-ASR 0.6B and 1.7B (and a second Whisper) on a voice note. Open
Settings › Developer, download a model, then long-press a voice note and choose Transcribe with
test model. Test transcripts stay in memory only. The test path has its own engine instance
(`sherpa-qwen3-test`), which never downloads inside a run; "Delete downloaded test models" removes
only the 1.7B, never the app's 0.6B. To measure load time and memory on a device, run the Debug
scheme with the launch argument `-qwenLoadTest` (optionally `-qwenLoadTestThreads 2`) and filter
the Xcode console for `QWEN-LOAD-TEST`; it prints numbers only.

## Onboarding flow (implemented)

`Welcome` → `Sign Up` or `Log In Flow` (Zoom transition from the Welcome brand mark) → main shell placeholder.

`Log In Flow` is a single screen: hero, content slot, and actions morph between credentials and phrase steps.

Design reference: `Log In Flow — Credentials Step` and `Log In Flow — Phrase Step` in `design/iOS-App.quill` (two state variants of one morphing screen).
