# R8 rules of the single release build (00-plan §5.2). Shared file: one owner per wave (§2.6).

# kotlinx.serialization: keep generated serializers of @Serializable classes.
-keepclassmembers @kotlinx.serialization.Serializable class ** {
    *** Companion;
    kotlinx.serialization.KSerializer serializer(...);
}
-keepattributes *Annotation*, InnerClasses

# BouncyCastle is used through its lightweight API only.
-dontwarn org.bouncycastle.**

# WebRTC (W3-CALLS-MEDIA): the native library calls back into Java by name (JNI).
-keep class org.webrtc.** { *; }
# JNI_OnLoad looks up org.jni_zero.JniZero and calls init(). Nothing in Java references
# that class, so R8 removes it and accepting a call aborts with java_class == null.
# JniZeroJni is a generated stub this AAR does not ship; only setJniClassLoader calls it.
-keep class org.jni_zero.JniZero {
    private static java.lang.Object[] init();
}
-dontwarn org.jni_zero.JniZeroJni

# Embedded FCM registers through Play Services Messenger IPC. The call starts in
# EmbeddedFcmBridge, and the incoming push reaches the library's FirebaseReceiver through it too.
# Nothing else names those classes, and shrinking them leaves registration hanging.
-keep class org.unifiedpush.android.embedded_fcm_distributor.** { *; }

# whisper.cpp JNI (W2-WHISPER, media-voice-links §13.4): native methods and the segment class the
# native side constructs.
-keep class de.corespace.shroud.core.transcription.WhisperNative {
    native <methods>;
}
-keep class de.corespace.shroud.core.transcription.NativeSegment {
    <init>(...);
    <fields>;
}

# sherpa-onnx (Qwen3-ASR transcription, vendor/sherpa-onnx): its native code finds the Kotlin
# config classes by name and reads their fields by name (GetFieldID), and builds result objects
# through their constructors. Renaming or stripping any of them breaks or crashes the native
# side, and the AAR ships no consumer rules, so the whole package is kept with its members.
-keep class com.k2fsa.sherpa.onnx.** { *; }
