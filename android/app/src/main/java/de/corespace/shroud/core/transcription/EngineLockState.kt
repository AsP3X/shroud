package de.corespace.shroud.core.transcription

import java.util.concurrent.atomic.AtomicLong

/**
 * Whether a transcription engine may load its model or go on decoding, as the chat lock decides.
 * Pure and thread-safe: [lock] and [unlock] never block, so the lock listener can call them on the
 * main thread while a decode runs on the engine's own thread.
 *
 * A request takes a [ticket] when it is made; the engine and the session ask [admits] before they
 * load, before each piece is decoded and about once a second while the VAD is fed. A ticket is
 * admitted only while the chats are unlocked and nothing has locked them since it was taken. So:
 * - a run in progress when the chats lock stops at its next check;
 * - a request made before the lock (queued, or still decoding its audio) is refused even after the
 *   unlock: the user did not ask for it again;
 * - a request made while locked is refused, and it does not reopen anything;
 * - only a request made after the unlock runs.
 *
 * The flag is cleared by [unlock] alone, which the app calls from the chat lock's own unlock
 * signal (`SealedLocalState.Listener.onUnlock`, wired in [ModelReleaseHooks]). Clearing it from the
 * next `prepare` or `transcribe` instead could not tell a request made after the unlock from one
 * queued before the lock; the phase counter below tells them apart without that guess.
 *
 * It starts open, as the Whisper engine did: the lock listener only reports a lock that follows
 * an unlock, and `VoiceTranscriber` does not need an unlocked history key to transcribe.
 */
class EngineLockState {
    /** Even: unlocked; odd: locked. Moves on by one at each real change, never back. */
    private val phase = AtomicLong(0)

    /** True between [lock] and the next [unlock]. */
    val isLocked: Boolean get() = phase.get() % 2 == 1L

    /** The chats locked: every ticket taken so far stops being admitted. Idempotent. */
    fun lock() {
        phase.updateAndGet { if (it % 2 == 0L) it + 1 else it }
    }

    /** The chats unlocked: tickets taken from now on are admitted. Idempotent. */
    fun unlock() {
        phase.updateAndGet { if (it % 2 == 1L) it + 1 else it }
    }

    /** The current phase, taken when a request is made. */
    fun ticket(): Long = phase.get()

    /** True when [ticket] was taken while unlocked and no lock has happened since. */
    fun admits(ticket: Long): Boolean = ticket % 2 == 0L && phase.get() == ticket
}
