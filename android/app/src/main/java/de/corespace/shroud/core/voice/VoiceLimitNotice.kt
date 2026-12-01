package de.corespace.shroud.core.voice

/**
 * What the composer shows above the recording bar once a take has run past one voice note.
 *
 * @property stopped always false now: a take is no longer stopped at the limit, it runs on into a
 *   further note ([VoiceRecorder]). Kept so the pill's two looks stay in one place until the design
 *   of this note is settled.
 */
data class VoiceLimitNotice(val stopped: Boolean, val text: String) {
    companion object {
        /**
         * The note for a take that has run for [elapsedSeconds]: none while it fits one voice note
         * ([VoiceFormat.MAX_SECONDS]); after that, which message the recording has reached, so the
         * sender knows it will arrive as several.
         */
        fun at(elapsedSeconds: Double): VoiceLimitNotice? {
            val part = (elapsedSeconds / VoiceFormat.MAX_SECONDS).toInt() + 1
            if (part < 2) return null
            return VoiceLimitNotice(stopped = false, text = "Continues as voice message $part")
        }
    }
}
