package de.corespace.shroud.ui.conversation.menu

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.ui.conversation.ConversationFixtures.message
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** "Transcribe with test model": offered for a voice note whose audio is here, while a test model is chosen. */
class MessageMenuActionTest {
    private fun voice(mine: Boolean = false, fullMedia: Boolean = true, deleted: Boolean = false): ChatMessage =
        message(0, mine = mine, kind = ChatMessageKind.Voice, deleted = deleted).copy(hasFullMedia = fullMedia)

    private val model = TranscriptionModelId.Qwen3_0_6B

    @Test
    fun theMenuOffersTheTestItemOnlyForAVoiceNoteWithFullMediaWhenATestModelIsSelected() {
        assertTrue(MessageActions.offersTestTranscription(voice(), model))
        assertTrue("sent notes too", MessageActions.offersTestTranscription(voice(mine = true), model))
        assertTrue("with a normal transcript already", MessageActions.offersTestTranscription(voice().copy(transcript = "hello"), TranscriptionModelId.Base))

        assertFalse("audio not on this phone", MessageActions.offersTestTranscription(voice(fullMedia = false), model))
        assertFalse("a deleted note", MessageActions.offersTestTranscription(voice(deleted = true), model))
        assertFalse("text", MessageActions.offersTestTranscription(message(0), model))
        assertFalse("image", MessageActions.offersTestTranscription(message(0, kind = ChatMessageKind.Image).copy(hasFullMedia = true), model))
    }

    @Test
    fun theMenuNeverOffersTheTestItemWhenTestTranscriptionIsNull() {
        // A release build has no coordinator, and Off is the same: the model is null.
        assertFalse(MessageActions.offersTestTranscription(voice(), null))
        assertFalse(MessageMenuAction.TranscribeWithTestModel in MessageActions.menuActions(voice(), hasLink = false, testModel = null))
        assertFalse(MessageMenuAction.TranscribeWithTestModel in MessageActions.menuActions(voice(), hasLink = false))
    }

    @Test
    fun theCardListsTheItemAfterCopyAndBeforePin() {
        val actions = MessageActions.menuActions(voice().copy(transcript = "hello"), hasLink = false, testModel = model)

        assertEquals(
            listOf(MessageMenuAction.Reply, MessageMenuAction.Copy, MessageMenuAction.TranscribeWithTestModel, MessageMenuAction.Pin, MessageMenuAction.Forward, MessageMenuAction.Delete),
            actions,
        )
        assertEquals("Transcribe with test model", MessageMenuAction.TranscribeWithTestModel.title)
    }
}
