package de.corespace.shroud.core.messaging

import android.util.Log
import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.net.ApiError
import de.corespace.shroud.core.net.MessageDeleteScope
import de.corespace.shroud.core.notes.NotesIdentity
import de.corespace.shroud.core.notes.NotesThreadHost
import kotlinx.coroutines.CancellationException
import java.util.UUID

/**
 * [NotesThreadHost] over the controller's [ThreadStore], its sealed [MessagingStore] and the
 * [MessagingBackend] (iOS: `MessagingController`'s `NotesThreadHost` conformance). Main-confined.
 *
 * Human: Writes only a real change; an emptied thread other than Notes is dropped, so no ghost
 * chat stays under your own id. Server deletes are logged by status only, never note content.
 * Agent: READS/WRITES ThreadStore threads; READS/WRITES `note-deletes.sealed` through [store];
 * HTTP `DELETE /messages/{id}?scope=me` in [deleteNoteOnServer].
 */
class MessagingNotesHost(
    private val state: ThreadStore,
    private val store: MessagingStore,
    private val backend: MessagingBackend,
    private val isOnline: () -> Boolean,
) : NotesThreadHost {
    override val currentUserId: UUID? get() = state.myUserId

    /** Memory holds the hydrated threads: false before the sealed cache was read and after a lock or stop. */
    override val threadsLoaded: Boolean get() = state.writable

    override fun messages(key: UUID): List<ChatMessage> = state.messages(key).orEmpty()

    override fun setMessages(key: UUID, messages: List<ChatMessage>) {
        state.setThread(key, if (messages.isEmpty() && !NotesIdentity.isNotes(key)) null else messages)
    }

    override fun persistThread(key: UUID) = state.persistThread(key)

    override fun purgeLocalArtifacts(ids: List<UUID>) = state.purge(ids)

    override fun handOff(from: UUID, to: UUID) = state.handOff(from, to)

    override fun loadPendingNoteDeletes(): Set<UUID>? {
        val me = state.myUserId ?: return null
        return store.pendingNoteDeletes(me)
    }

    override fun savePendingNoteDeletes(ids: Set<UUID>) {
        val me = state.myUserId ?: return
        store.savePendingNoteDeletes(me, ids)
    }

    /** A 404 means there is nothing left to delete. Failures are retried later by `NotesSync`. */
    override suspend fun deleteNoteOnServer(messageId: UUID): Boolean {
        val token = state.session?.token ?: return false
        if (!isOnline()) return false
        return try {
            backend.deleteMessage(token, messageId, MessageDeleteScope.Me)
            true
        } catch (e: CancellationException) {
            throw e
        } catch (e: ApiError) {
            if (e.isNotFound) return true
            val status = (e as? ApiError.Server)?.status?.toString() ?: "network"
            Log.w(TAG, "Note server delete failed ($status); will retry")
            false
        } catch (e: Exception) {
            Log.w(TAG, "Note server delete failed (${e.javaClass.simpleName}); will retry")
            false
        }
    }

    private companion object {
        const val TAG = "ShroudNotes"
    }
}
