package de.corespace.shroud.core.net.wire

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.util.UUID
import kotlin.math.floor

/**
 * A voice note's place in a take (docs/voice-takes.md): a recording longer than one note is several
 * notes, sent one after the other and played back as one. Sealed inside the note's media payload as
 * `tk` (the take's id, the same in every note), `tp` (this note's place, from 1) and `tn` (how many
 * notes the take has). A take of one note carries none of them.
 *
 * The three fields are the sender's word. They are kept only when all three are well-formed, so a
 * take is always whole: built only through [of], [parse] or [notes], and `copy` is private so nothing
 * skips the check.
 */
@ConsistentCopyVisibility
data class VoiceTake private constructor(
    /** `tk`: the take's id, 1…[MAX_ID_LENGTH] characters. Senders write a random UUID in lower case. */
    val id: String,
    /** `tp`: this note's place in the take, 1…[count]. */
    val part: Int,
    /** `tn`: how many notes the take has, 2…[MAX_COUNT]. */
    val count: Int,
) {
    /** Another note follows this one in the take. */
    val hasNext: Boolean get() = part < count

    companion object {
        const val KEY_ID = "tk"
        const val KEY_PART = "tp"
        const val KEY_COUNT = "tn"

        /** The longest `tk` a reader keeps. */
        const val MAX_ID_LENGTH = 64

        /** The most notes a reader believes a take has. */
        const val MAX_COUNT = 1000

        // Human: The rule every client reads the fields by (docs/voice-takes.md, "Reading the fields"):
        // all three well-formed, or the note is an ordinary one.
        // Agent: RETURNS null unless id is 1…64 chars, count is 2…1000 and part is 1…count; no trimming, no I/O.
        fun of(id: String?, part: Int?, count: Int?): VoiceTake? {
            if (id == null || part == null || count == null) return null
            if (id.isEmpty() || id.length > MAX_ID_LENGTH) return null
            if (count !in 2..MAX_COUNT || part !in 1..count) return null
            return VoiceTake(id, part, count)
        }

        // Human: Reads `tk`, `tp`, `tn` out of a media payload. `tk` must be a JSON string and is taken
        // as it is (two notes belong together only when their ids are equal, so nothing is trimmed);
        // `tp` and `tn` must be JSON numbers with a whole value (`2` or `2.0`, never `"2"`, `2.5` or `true`).
        // Agent: READS obj[tk|tp|tn]; RETURNS null when any is missing or malformed; never throws.
        fun parse(obj: JsonObject): VoiceTake? =
            of(LenientJson.string(obj[KEY_ID]), wholeNumber(obj[KEY_PART]), wholeNumber(obj[KEY_COUNT]))

        // Human: The take fields of each note of one recording, oldest first. One note is an ordinary
        // voice message and gets none; two or more share one fresh id.
        // Agent: RETURNS a list of [count] entries, all null when count < 2; CALLS UUID.randomUUID (lower case).
        fun notes(count: Int, id: String = UUID.randomUUID().toString()): List<VoiceTake?> =
            List(count) { index -> of(id, index + 1, count) }

        /** A JSON number with a whole value that fits an `Int`; null for strings, booleans, fractions and everything else. */
        private fun wholeNumber(value: JsonElement?): Int? {
            val primitive = value as? JsonPrimitive ?: return null
            if (primitive is JsonNull || primitive.isString) return null
            // `true` / `false` are not numbers: `toDoubleOrNull` refuses them.
            val number = primitive.content.toDoubleOrNull() ?: return null
            if (number != floor(number) || number < Int.MIN_VALUE || number > Int.MAX_VALUE) return null
            return number.toInt()
        }
    }
}
