# Vendored: sherpa-onnx 2.0.3 and ONNX Runtime 1.28.2 (iOS static libraries)

On-device speech recognition for voice messages: the app's Qwen3-ASR engine
(`shroud/Services/Transcription/SherpaQwenEngine.swift`), which replaced Whisper, and in debug
builds also the Developer screen's test model (background: design doc
`docs/superpowers/specs/2026-11-30-qwen3-asr-test-engine-design.md`, written when this was a
debug-only test engine). Every build configuration compiles against and links this folder.

## Why vendored, and why not through SwiftPM

The upstream Swift package (`https://github.com/k2-fsa/sherpa-onnx`, product `sherpa-onnx`) was
tried first. It had two problems:

- An Xcode package product embedded two framework stubs in the app (the library is static, so
  nothing needs embedding).
- Resolving the package downloads every binary target of both manifests, including the macOS,
  visionOS and shared variants.

(The first reason this was vendored, that a package product cannot be linked into Debug alone,
went away when the engine became the app's own; the static, unpacked frameworks stayed.)

Here the static frameworks are committed unpacked and linked by **build settings** on the `shroud`
app target, in both its Debug and Release configurations. There is no package, no build-phase
entry and no script, so nothing is downloaded or unpacked at build time.

| Setting (app target, Debug and Release configurations) | Value |
| --- | --- |
| `FRAMEWORK_SEARCH_PATHS[sdk=iphoneos*]` | `$(inherited) $(PROJECT_DIR)/Vendor/SherpaOnnx/iphoneos` |
| `FRAMEWORK_SEARCH_PATHS[sdk=iphonesimulator*]` | `$(inherited) $(PROJECT_DIR)/Vendor/SherpaOnnx/iphonesimulator` |
| `OTHER_LDFLAGS` | `$(inherited) -framework SherpaOnnxC -framework onnxruntime -lc++` |

The `shroudTests` target's Debug and Release configurations have the same two
`FRAMEWORK_SEARCH_PATHS` entries and no link flags. It needs them because `@testable import shroud` loads the app module, which
imports the `SherpaOnnxC` clang module. The tests run inside the app, which already contains the
library.

## sherpa-onnx (static C API)

| | |
| --- | --- |
| Upstream | https://github.com/k2-fsa/sherpa-onnx, tag `v2.0.3` (commit `38016c6e0622e90bf417c35e8b47e0eb805af417`) |
| Original zip | `https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.3-ios-static.xcframework.zip`, 21,010,826 bytes, SHA-256 `36603efc0908a18a3b4b5ec1a81a15accddbe9948720bf4d931ee14506f42481` (the checksum in upstream's `Package.swift` and the GitHub digest) |
| Licence | Apache-2.0 (`ios/scripts/licenses/sherpa-onnx.txt`) |
| Kept | `ios-arm64/SherpaOnnxC.framework` → `iphoneos/SherpaOnnxC.framework`, byte for byte. `ios-arm64_x86_64-simulator/SherpaOnnxC.framework` → `iphonesimulator/SherpaOnnxC.framework`; `Info.plist`, `Modules/module.modulemap` and `Headers/` byte for byte, the binary thinned to arm64 |
| Removed | The xcframework's own `Info.plist` (nothing reads it; the search paths point at the frameworks) and the x86_64 slice of the simulator library (Apple-silicon simulators only) |

## ONNX Runtime (static)

| | |
| --- | --- |
| Upstream | https://github.com/csukuangfj/onnxruntime-libs, tag `v1.28.2` (commit `8ebc5ebf92190903c274a7621ba4c96a732335ec`); a build of https://github.com/microsoft/onnxruntime 1.28.2 |
| Original zip | `https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-ios-static-xcframework-1.28.2.xcframework.zip`, 33,821,118 bytes, SHA-256 `2c2299acbb461d26d4bac4bc85985d40e7c7177ed6072703ae0846d88b0b4599` (the checksum in that repository's `Package.swift`) |
| Licence | MIT (`ios/scripts/licenses/onnxruntime.txt`) |
| Kept | `ios-arm64/onnxruntime.framework` → `iphoneos/onnxruntime.framework`, byte for byte. `ios-arm64_x86_64-simulator/onnxruntime.framework` → `iphonesimulator/onnxruntime.framework`; everything byte for byte except the binary, thinned to arm64 |
| Removed | The xcframework `Info.plist` and the simulator's x86_64 slice, as above |

Neither zip had macOS, Mac Catalyst or visionOS slices, so there were none to drop.

## Files and hashes

| File | Bytes | SHA-256 |
| --- | --- | --- |
| `iphoneos/SherpaOnnxC.framework/SherpaOnnxC` | 25,891,424 | `47b67711ddf1150e0f947bc997470c70f955ff03776f179cbe7ecf3fb6da05f9` |
| `iphoneos/onnxruntime.framework/onnxruntime` | 44,739,584 | `45f514c9eeb397c1047af5e00050c8e84ecd37c75c7db12854bdef48e86b2be4` |
| `iphonesimulator/SherpaOnnxC.framework/SherpaOnnxC` (arm64 only) | 25,988,896 | `f7cd630fc89ad6bdeb08b1598dd9afaea70dd8466add00c890055c1d73c76b2a` |
| `iphonesimulator/onnxruntime.framework/onnxruntime` (arm64 only) | 44,720,648 | `84abfb3c1e61a464befbfa794da237a6b61fbad909525533da63d7a1784bc9e7` |
| `*/SherpaOnnxC.framework/Headers/sherpa-onnx/c-api/c-api.h` | 186,217 | `1f738de63a206328253ff471edda96b011fa1bd6f2a028f82967a7761abc2edd` |
| `SherpaOnnx.swift` (patched, see below) | 86,870 | `7044202e55ee000888a09adeca2928198bfff8df33787b8c1030c8409ad972d3` |

The folder holds 143,856,640 bytes in all, about 36 MB zlib-compressed in git. The binaries are
stored as plain git objects (`.gitattributes` makes no LFS rule for them), the same way
`ios/Vendor/WebRTC` stores its zip.

## The Swift API file

`SherpaOnnx.swift` is upstream `swift-api-examples/SherpaOnnx.swift` at the same commit: 85,471
bytes, SHA-256 `fe8d3dfc007c6bdaed5b221c3e66a10a2bed3f9e41cd952169186879373011ea`, Apache-2.0,
copyright Xiaomi Corporation. The `shroud` target compiles it by an explicit file reference (it is
outside the synchronised `shroud/` folder). It is **modified**, mechanically, in three ways:

1. A two-line `// Shroud:` header goes first. (Until the engine became the app's own, the file was
   also wrapped in `#if DEBUG` … `#endif`; that guard is gone, since every build compiles it.)
2. `#if SWIFT_PACKAGE` / `import SherpaOnnxC` / `#endif` becomes a plain `import SherpaOnnxC`.
   Outside a package the guard is false, and upstream expects a bridging header instead.
3. `nonisolated ` is put before every top-level `public class`, `public func`, `public struct` and
   `final class` (103 declarations). The app target's default isolation is `MainActor`. Without
   this, every wrapper type would be main-actor isolated, and the engine actor could not use them.
   Swift 6.4's only per-file override, `using nonisolated`, is still a disabled experimental feature.

Nothing else changed: no declaration was added, removed or reworded. Reproduce with the script
below and compare the SHA-256.

## Reproducing

```bash
mkdir -p /tmp/sherpa && cd /tmp/sherpa
curl -sSLO https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.3-ios-static.xcframework.zip
curl -sSLO https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-ios-static-xcframework-1.28.2.xcframework.zip
curl -sSLo SherpaOnnx.upstream.swift https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/38016c6e0622e90bf417c35e8b47e0eb805af417/swift-api-examples/SherpaOnnx.swift
shasum -a 256 *.zip SherpaOnnx.upstream.swift   # 36603efc…, 2c2299ac…, fe8d3dfc…
unzip -q sherpa-onnx-v2.0.3-ios-static.xcframework.zip -d sherpa
unzip -q onnxruntime-ios-static-xcframework-1.28.2.xcframework.zip -d ort
V=<repo>/ios/Vendor/SherpaOnnx
mkdir -p $V/iphoneos $V/iphonesimulator
cp -R sherpa/sherpa-onnx.xcframework/ios-arm64/SherpaOnnxC.framework ort/onnxruntime.xcframework/ios-arm64/onnxruntime.framework $V/iphoneos/
cp -R sherpa/sherpa-onnx.xcframework/ios-arm64_x86_64-simulator/SherpaOnnxC.framework ort/onnxruntime.xcframework/ios-arm64_x86_64-simulator/onnxruntime.framework $V/iphonesimulator/
lipo $V/iphonesimulator/SherpaOnnxC.framework/SherpaOnnxC -thin arm64 -output $V/iphonesimulator/SherpaOnnxC.framework/SherpaOnnxC
lipo $V/iphonesimulator/onnxruntime.framework/onnxruntime -thin arm64 -output $V/iphonesimulator/onnxruntime.framework/onnxruntime
python3 -I - SherpaOnnx.upstream.swift $V/SherpaOnnx.swift <<'EOF'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
old = "#if SWIFT_PACKAGE\nimport SherpaOnnxC\n#endif\n"
assert text.count(old) == 1
text = text.replace(old, "import SherpaOnnxC\n")
text, n = re.subn(r"(?m)^(public (?:class|func|struct) |final class )", r"nonisolated \1", text)
assert n == 103, n
head = ("// Shroud: vendored from sherpa-onnx 2.0.3 (swift-api-examples/SherpaOnnx.swift); see VENDORED.md.\n"
        "// Compiled into every build: the app's voice-note transcription (Qwen3-ASR) runs on it.\n")
open(sys.argv[2], "w", encoding="utf-8").write(head + text + ("" if text.endswith("\n") else "\n"))
EOF
```

With Xcode 27.2's `lipo`, a second `lipo -thin` run and the patch script each reproduced the
hashes above exactly.

## Checking the Release build

The library is static, so it ends up inside the app binary and nothing is embedded for it:

```bash
xcodebuild build -project ios/shroud.xcodeproj -scheme shroud -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
nm <Release-iphoneos>/shroud.app/shroud | grep -cE "SherpaOnnx|OrtGetApiBase"   # > 0: the engine is in
ls <Release-iphoneos>/shroud.app/Frameworks                                     # WebRTC.framework only
```

To update: replace the frameworks and the Swift file as above from the new release, update the
versions in `ios/scripts/generate-licenses.py` (`NON_SPM`) and the texts under
`ios/scripts/licenses/`, update this file, and re-run the Release check.
