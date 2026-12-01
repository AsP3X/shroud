package de.corespace.shroud.core.transcription

import android.content.SharedPreferences
import androidx.core.content.edit
import de.corespace.shroud.core.storage.StorageSeal

/**
 * What the system says about free memory, as `ActivityManager.MemoryInfo` reports it: [availableBytes]
 * (`availMem`), [thresholdBytes] (`threshold`, below which the system starts killing processes) and
 * [lowMemory] (`lowMemory`). A value that could not be read is zero or negative.
 */
data class MemoryReading(val availableBytes: Long, val thresholdBytes: Long, val lowMemory: Boolean)

/**
 * Reads [MemoryReading] now, or null when the system could not be asked. The app passes one built on
 * `ActivityManager.getMemoryInfo` (`TranscriptionModule`); unit tests pass a fixed reading, so the
 * rule does not depend on the machine running the tests.
 */
fun interface AvailableMemory {
    fun read(): MemoryReading?
}

/**
 * Whether the phone can hold a Qwen3-ASR model before [SherpaQwenEngine] builds it. Loaded, the
 * 0.6B takes about 1.5 to 1.9 GB; on a phone without that much, Android kills the process (or ONNX
 * Runtime aborts) during the native load, with no callback, so a recording in progress is lost. So
 * the load is refused up front when the system already reports too little.
 */
object QwenLoadSafety {
    private const val MB = 1024L * 1024L

    /**
     * Free memory the 0.6B (the app's model) needs above the system's kill threshold, in MB. A first
     * guess from the 1.5 to 1.9 GB it holds loaded plus headroom for the recorder and the UI; to be
     * tuned on devices.
     */
    const val NEED_0_6B_MB = 2_300L

    /**
     * Free memory the 1.7B (the debug test model) needs above the system's kill threshold, in MB. A
     * first guess, scaled from [NEED_0_6B_MB] by the larger weights; to be tuned on devices.
     */
    const val NEED_1_7B_MB = 3_400L

    /** Bytes [model] needs free above the threshold; 0 for a Whisper model, which this engine never loads. */
    fun needBytes(model: TranscriptionModelId): Long = when (model) {
        TranscriptionModelId.Qwen3_0_6B -> NEED_0_6B_MB * MB
        TranscriptionModelId.Qwen3_1_7B -> NEED_1_7B_MB * MB
        TranscriptionModelId.Base, TranscriptionModelId.Small -> 0L
    }

    /**
     * False when the system reports low memory, or when what is available above its threshold
     * (`availMem - threshold`) is below [needBytes]. A reading that is missing, or whose available
     * memory or threshold could not be read, is unknown and allows the load: the check exists to
     * catch a phone that clearly cannot hold the model, not to block one it cannot measure.
     */
    fun allowsLoad(reading: MemoryReading?, model: TranscriptionModelId): Boolean {
        if (reading == null) return true
        if (reading.lowMemory) return false
        if (reading.availableBytes <= 0L || reading.thresholdBytes < 0L) return true
        return reading.availableBytes - reading.thresholdBytes >= needBytes(model)
    }
}

/**
 * The "a native load is running" flag of one Qwen3-ASR engine instance, kept in [prefs] under
 * [key]. [SherpaQwenEngine] sets it right before it builds the model and clears it when the build
 * returns or throws. A process Android kills during the build (or that ONNX Runtime aborts) never
 * clears it, so a later process that finds it still set knows the last load ended the process,
 * and does not load again until the user asks ([clear]).
 *
 * Written with `commit`, so the write is on disk before the native load starts. Every call runs on
 * the engine's own thread, never on the main thread. [StorageSeal]: during a wipe every write is
 * dropped, and the flag then reads as not set — a load during a wipe is not protected, and a flag
 * the wipe is deleting cannot block the next account.
 */
class QwenLoadInFlight(
    private val prefs: SharedPreferences,
    private val seal: StorageSeal,
    val key: String,
) {
    /** True when the flag is set and the store is not sealed. */
    fun isSet(): Boolean = !seal.isSealed && prefs.getBoolean(key, false)

    /** Sets the flag, synchronously on disk. Nothing while sealed. */
    fun mark() {
        if (!seal.isSealed) prefs.edit(commit = true) { putBoolean(key, true) }
    }

    /** Clears the flag, synchronously on disk. Nothing while sealed. */
    fun clear() {
        if (!seal.isSealed) prefs.edit(commit = true) { remove(key) }
    }

    companion object {
        /** The app engine's flag (`SherpaQwenEngine.forApp`). */
        const val APP_KEY = "transcription.qwen.loadInFlight"

        /** The debug test engine's flag (`SherpaQwenEngine.forTestPath`), apart from the app's. */
        const val TEST_KEY = "transcription.qwen-test.loadInFlight"
    }
}
