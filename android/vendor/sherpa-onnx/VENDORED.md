# Vendored: sherpa-onnx 2.0.3 (Android AAR, repacked)

On-device speech recognition with ONNX Runtime for the app's voice-note transcription with
Qwen3-ASR (`app/src/main/.../SherpaQwenEngine.kt`; design doc
`docs/superpowers/specs/2026-11-30-qwen3-asr-test-engine-design.md`). It is an `implementation`
dependency: every APK, release included, contains both libraries of its ABI. Its native code finds
the Kotlin classes of `com.k2fsa.sherpa.onnx` by name and reads their fields by name, and the AAR
ships no consumer rules, so `app/proguard-rules.pro` keeps the whole package with its members.

| | |
| --- | --- |
| Upstream | https://github.com/k2-fsa/sherpa-onnx |
| Tag | `v2.0.3` (released 2026-11-22; commit `38016c6e0622e90bf417c35e8b47e0eb805af417`) |
| Original AAR | `https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-2.0.3.aar`, 52,411,426 bytes, SHA-256 `4c766e2e74c9d33d595338c21fe3b305c73ba45d47e96a235675c33142a2ec50` (matches the GitHub release digest) |
| ONNX Runtime | 1.28.2, inside the AAR as `libonnxruntime.so` |
| Licences | sherpa-onnx Apache-2.0; ONNX Runtime MIT (`app/src/main/assets/licenses/`) |
| Coordinates | `com.k2fsa.sherpa:sherpa-onnx:2.0.3` (chosen here; upstream publishes no Maven artifact) |
| Repacked AAR | `com/k2fsa/sherpa/sherpa-onnx/2.0.3/sherpa-onnx-2.0.3.aar`, 21,931,353 bytes, SHA-256 `9f8c393449bffbc1458d8faf558b18cdc27505a05c524f77db0febe7610ce91b` |

Upstream publishes the Android library only as an AAR on GitHub releases, and the build resolves
only from Google Maven and Maven Central. This directory is a file-based Maven repository, declared
in `android/settings.gradle.kts` for the group `com.k2fsa.sherpa` only.

## What was kept

Every kept entry is byte-identical to the original AAR (same names, order and timestamps; only the
zip compression differs):

- `AndroidManifest.xml` (unchanged: `package="com.k2fsa.sherpa.onnx"`, `minSdkVersion 21`), `classes.jar`
  (the Kotlin API, package `com.k2fsa.sherpa.onnx`), `R.txt` and `proguard.txt` (both empty),
  `META-INF/com/android/build/gradle/aar-metadata.properties`
- `jni/arm64-v8a/` and `jni/x86_64/`: `libsherpa-onnx-jni.so` and `libonnxruntime.so`

## What was removed

- The `armeabi-v7a` and `x86` ABIs (the app builds only `arm64-v8a` and `x86_64`).
- `libsherpa-onnx-c-api.so` and `libsherpa-onnx-cxx-api.so` in every ABI. The Kotlin classes load only
  `sherpa-onnx-jni` (`System.loadLibrary`), and `libsherpa-onnx-jni.so` lists only `libonnxruntime.so`
  besides the system libraries (`libandroid`, `liblog`, `libm`, `libdl`, `libc`) as `NEEDED`.

## C++ runtime

The AAR ships no `libc++_shared.so` and none of its libraries needs one: `llvm-objdump -p` shows no
`NEEDED libc++_shared.so`, and `llvm-nm -D` shows no undefined `std::__ndk1` symbols, so libc++ is
linked statically and hidden. It cannot clash with the `libc++_shared.so` whisper.cpp brings, and no
packaging rule is needed.

## Redoing the repack

```bash
mkdir -p /tmp/sherpa && cd /tmp/sherpa
curl -sSLo sherpa-onnx-2.0.3.aar https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/sherpa-onnx-2.0.3.aar
shasum -a 256 sherpa-onnx-2.0.3.aar     # 4c766e2e…2ec50
python3 -I - sherpa-onnx-2.0.3.aar repacked.aar <<'EOF'
import sys, zipfile
ABIS, LIBS = ("arm64-v8a", "x86_64"), ("libsherpa-onnx-jni.so", "libonnxruntime.so")
def keep(name):
    parts = name.split("/")
    if parts[0] != "jni" or name == "jni/":
        return True
    if parts[1] not in ABIS:
        return False
    return len(parts) < 3 or not parts[2] or parts[2] in LIBS
with zipfile.ZipFile(sys.argv[1]) as zin, \
        zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zout:
    for info in zin.infolist():
        if keep(info.filename):
            out = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            out.external_attr = info.external_attr
            out.compress_type = zipfile.ZIP_STORED if info.filename.endswith("/") else zipfile.ZIP_DEFLATED
            zout.writestr(out, zin.read(info.filename))
EOF
cp repacked.aar <repo>/android/vendor/sherpa-onnx/com/k2fsa/sherpa/sherpa-onnx/2.0.3/sherpa-onnx-2.0.3.aar
```

With macOS's Python 3.9.6 this reproduces the committed file's SHA-256 exactly; another zlib may
compress differently, so compare the extracted entries (`unzip` both and `cmp`) if the hash differs.

To update: repack the new release the same way into a new version directory with a copy of the
`.pom` (version changed), delete the old directory, set `sherpaOnnx` in
`android/gradle/libs.versions.toml`, update this file and the versions in
`android/scripts/generate_licenses.py`, and re-check the `NEEDED` lists and the C++ runtime as above.
