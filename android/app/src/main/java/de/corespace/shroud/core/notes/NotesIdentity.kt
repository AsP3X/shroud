package de.corespace.shroud.core.notes

import java.util.UUID

/**
 * Who "Notes to me" is, locally and on the server (iOS `NotesIdentity`, web `notes/identity.ts`).
 *
 * Human: Notes is the server's self conversation (peer = your own id). Locally it is stored under
 * one fixed sentinel key so it never collides with a real peer; this object maps between the two.
 * Agent: Pure functions; the sentinel is the same on every client.
 */
object NotesIdentity {
    /** The local key Notes is stored under on every client; the last six bytes spell "notes!". */
    val STORE_KEY: UUID = UUID.fromString("00000000-0000-4000-8000-6e6f74657321")

    /** True when [key] is the local Notes key. */
    fun isNotes(key: UUID): Boolean = key == STORE_KEY

    /** The peer id the server knows a local key by: Notes is the self conversation, so it is [me]. */
    fun serverPeer(key: UUID, me: UUID): UUID = if (isNotes(key)) me else key

    /** The local key a server peer is stored under: your own id is Notes. */
    fun storeKey(serverPeer: UUID, me: UUID): UUID = if (serverPeer == me) STORE_KEY else serverPeer
}
