package de.corespace.shroud.core.net.wire

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.UUID

/**
 * The take fields of a voice note (docs/voice-takes.md, "Sending" and "Reading the fields"): `tk`,
 * `tp`, `tn` are kept only when all three are well-formed, and a take of one note has none.
 */
class VoiceTakeTest {
    private val id = "0b0f3c3a-6f0e-4d0b-9d55-2f6c1f5f0a11"

    private fun parse(fields: String): VoiceTake? = VoiceTake.parse(Json.parseToJsonElement("{$fields}").jsonObject)

    @Test
    fun wellFormedFieldsAreKept() {
        val take = parse(""""tk":"$id","tp":2,"tn":3""")!!
        assertEquals(id, take.id)
        assertEquals(2, take.part)
        assertEquals(3, take.count)
        assertTrue(take.hasNext)
        assertFalse(parse(""""tk":"$id","tp":3,"tn":3""")!!.hasNext)
    }

    @Test
    fun theLimitsThemselvesAreWellFormed() {
        val longest = "k".repeat(64)
        assertEquals(longest, parse(""""tk":"$longest","tp":1,"tn":2""")?.id)
        assertEquals(1000, parse(""""tk":"$id","tp":1000,"tn":1000""")?.part)
        assertEquals(1, parse(""""tk":"$id","tp":1,"tn":2""")?.part)
        // A whole number written as a double is still a whole number (JavaScript writes `2`, others may write `2.0`).
        assertEquals(VoiceTake.of(id, 2, 3), parse(""""tk":"$id","tp":2.0,"tn":3.0"""))
        // The id is the sender's word and is compared as it is: nothing is trimmed or folded.
        assertEquals(" A ", parse(""""tk":" A ","tp":1,"tn":2""")?.id)
    }

    @Test
    fun aMissingFieldMakesItAnOrdinaryNote() {
        assertNull(parse(""""tp":1,"tn":2"""))
        assertNull(parse(""""tk":"$id","tn":2"""))
        assertNull(parse(""""tk":"$id","tp":1"""))
        assertNull(parse(""""tk":null,"tp":1,"tn":2"""))
        assertNull(parse(""""tk":"$id","tp":null,"tn":2"""))
        assertNull(parse(""))
    }

    @Test
    fun aMalformedFieldMakesItAnOrdinaryNote() {
        assertNull("empty id", parse(""""tk":"","tp":1,"tn":2"""))
        assertNull("id of 65 characters", parse(""""tk":"${"k".repeat(65)}","tp":1,"tn":2"""))
        assertNull("id that is not a string", parse(""""tk":7,"tp":1,"tn":2"""))
        assertNull("a take of one note", parse(""""tk":"$id","tp":1,"tn":1"""))
        assertNull("a take of 1001 notes", parse(""""tk":"$id","tp":1,"tn":1001"""))
        assertNull("place 0", parse(""""tk":"$id","tp":0,"tn":2"""))
        assertNull("a negative place", parse(""""tk":"$id","tp":-1,"tn":2"""))
        assertNull("a place past the end", parse(""""tk":"$id","tp":3,"tn":2"""))
        assertNull("a place that is not whole", parse(""""tk":"$id","tp":1.5,"tn":2"""))
        assertNull("a count that is not whole", parse(""""tk":"$id","tp":1,"tn":2.5"""))
        assertNull("a place written as a string", parse(""""tk":"$id","tp":"1","tn":2"""))
        assertNull("a count written as a string", parse(""""tk":"$id","tp":1,"tn":"2""""))
        assertNull("a boolean is not a place", parse(""""tk":"$id","tp":true,"tn":2"""))
        assertNull("a number far outside an integer", parse(""""tk":"$id","tp":1,"tn":1e30"""))
        assertNull("an object", parse(""""tk":"$id","tp":{},"tn":2"""))
    }

    @Test
    fun ofAppliesTheSameRule() {
        assertNotNull(VoiceTake.of(id, 1, 2))
        assertNull(VoiceTake.of(null, 1, 2))
        assertNull(VoiceTake.of(id, null, 2))
        assertNull(VoiceTake.of(id, 1, null))
        assertNull(VoiceTake.of("", 1, 2))
        assertNull(VoiceTake.of("k".repeat(65), 1, 2))
        assertNull(VoiceTake.of(id, 1, 1))
        assertNull(VoiceTake.of(id, 0, 2))
        assertNull(VoiceTake.of(id, 3, 2))
        assertNull(VoiceTake.of(id, 1, 1001))
    }

    @Test
    fun aTakeOfOneNoteHasNoFieldsAndALongerOneSharesAFreshLowerCaseUuid() {
        assertEquals(listOf<VoiceTake?>(null), VoiceTake.notes(1))
        assertEquals(emptyList<VoiceTake?>(), VoiceTake.notes(0))

        val notes = VoiceTake.notes(3)
        assertEquals(listOf(1, 2, 3), notes.map { it!!.part })
        assertEquals(listOf(3, 3, 3), notes.map { it!!.count })
        val takeId = notes.map { it!!.id }.distinct().single()
        assertEquals("a UUID in lower case", takeId, UUID.fromString(takeId).toString())
        assertEquals(takeId, takeId.lowercase())
        assertFalse("a fresh id for every take", takeId == VoiceTake.notes(2).first()!!.id)
    }
}
