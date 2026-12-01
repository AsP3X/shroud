package de.corespace.shroud.core.voice

import de.corespace.shroud.core.messaging.MessageArtifactSinks
import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.util.UUID
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToLong

/** What the voice bubbles draw (`ios/shroud/Services/Voice/VoicePlaybackCoordinator.swift:21-29`). */
data class VoicePlaybackState(
    /** The note loaded into the player, playing or paused mid-way. */
    val activeId: UUID? = null,
    val isPlaying: Boolean = false,
    /** Seconds into the active note. */
    val currentTime: Double = 0.0,
    /** Length of the active note in seconds; 0 until it is loaded (or when the container does not say). */
    val duration: Double = 0.0,
    /** Sticky across notes, like Telegram's per-chat speed. */
    val rate: Float = 1f,
    /** Notes listened to in this process (in memory only); drives the unplayed dot. */
    val playedIds: Set<UUID> = emptySet(),
)

/** A voice note ready to play: its message and the decrypted audio. [toString] never prints the audio. */
class VoiceNoteAudio(val id: UUID, val data: ByteArray) {
    override fun toString(): String = "VoiceNoteAudio(id=$id, bytes=${data.size})"
}

/**
 * The single owner of voice-note playback — iOS `VoicePlaybackCoordinator`
 * (`ios/shroud/Services/Voice/VoicePlaybackCoordinator.swift:5-198`; media-voice-links §8.3; plan
 * §1.7.9). One note at a time: starting a note stops the previous one, and playback survives a bubble
 * scrolling away. Holds no bytes beyond the player's copy; never fetches or decrypts — the bubble hands
 * in the decrypted audio (`MessagingController.mediaBytes`, plan C8).
 *
 * Differences forced by ExoPlayer: a note is marked active at once and prepared asynchronously;
 * duration, a pending seek and autoplay are applied when the player reports ready (iOS's
 * `AVAudioPlayer(data:)` knows the duration synchronously, `:141-155`). End of playback comes from the
 * player (`STATE_ENDED`) instead of the ticker noticing `isPlaying` dropped (`:176-182`); the 33 ms
 * ticker still drives [VoicePlaybackState.currentTime]. ExoPlayer refreshes its position only when its
 * playback loop wakes (about every 250 ms for audio), where `AVAudioPlayer.currentTime` is exact, so
 * the position in between is estimated from the clock and the speed ([liveProgress]).
 *
 * A take longer than one note plays as one (docs/voice-takes.md, "Playback"): when a note plays to its
 * end, [nextInTake] is asked for the note after it and, if there is one, it starts at once from its
 * beginning at the same speed. Only the end does that — a pause, a seek, a stop, a broken note or
 * another note starting never does, and whatever the listener does while the next note's audio is
 * being read wins over it. The coordinator knows nothing of threads or caches: the lookup does.
 *
 * Stopped by: a new note, [stopIfActive] (bubble gone while paused, message deleted —
 * [artifactSink] `onPurged`, `MessagingController.swift:1969`), chats locking (`onSensitiveMemoryLocked`),
 * the Log Out wipe (`DeviceWipeController.swift:92, 125`), a call's media starting
 * (`CallController.swift:1948`), recording starting (`ConversationView.swift:1420`) and leaving the
 * thread (`:370`).
 *
 * Main-confined.
 */
class VoicePlaybackCoordinator(
    private val player: VoicePlayer,
    private val scope: CoroutineScope,
    private val tickMs: Long = TICK_MS,
    /** Monotonic clock for the position estimate; tests drive it by hand. */
    private val nanoTime: () -> Long = System::nanoTime,
    /** Runs before a note starts or resumes playing: an audio file stops (docs/file-sharing.md §11.5, one sound at a time). */
    private val onStarting: () -> Unit = {},
    /**
     * The note that follows [ended] in its take (docs/voice-takes.md, "Playback"), with its audio, or
     * null when there is none: an ordinary note, the last of its take, or a next note that is missing or
     * whose audio is not on this phone. Asked only when a note has played to its end.
     */
    private val nextInTake: suspend (ended: UUID) -> VoiceNoteAudio? = { null },
) {
    private val mutableState = MutableStateFlow(VoicePlaybackState())
    val state: StateFlow<VoicePlaybackState> = mutableState.asStateFlow()

    /** Bumped whenever the loaded note changes, so a late ready event cannot touch the next note. */
    private var generation = 0L
    private var loadedGeneration = -1L
    private var ready = false

    /** Applied when the loading note becomes ready: where to start, whether to play. */
    private var pendingFraction = 0.0
    private var wantsPlay = false
    private var ticker: Job? = null

    /** The running question "which note follows the one that just ended?"; cancelled by every transport action. */
    private var continuation: Job? = null

    /**
     * The position estimate between the player's reports: the last position it reported, where the
     * estimate stood and when (clock ns), and the furthest position shown since the last jump (a seek,
     * a pause, a new note), so a late report never steps the playhead back.
     */
    private var reportedMs = -1L
    private var baseMs = 0.0
    private var baseAt = 0L
    private var shownMs = 0.0

    init {
        player.listener = object : VoicePlayer.Listener {
            override fun onReady(durationMs: Long?) = handleReady(durationMs)
            override fun onEnded() = finishPlayback()
            override fun onError() = stop()
            override fun onPausedBySystem() = handleSystemPause()
        }
    }

    // ---- Queries (`VoicePlaybackCoordinator.swift:38-56`) ----

    /** 0…1 position of [id], or 0 when it is not the active note (`:40-44`). */
    fun progress(id: UUID): Double {
        val s = mutableState.value
        if (s.activeId != id || s.duration <= 0) return 0.0
        return min(1.0, max(0.0, s.currentTime / s.duration))
    }

    /**
     * [id]'s position (0…1) right now: estimated from the player's last report while it plays, else
     * [progress]. The bubble's playhead redraws from this every frame; [state] only moves at 30 Hz and
     * the player's own position in ~250 ms steps, both visible as jumps on a 60–120 Hz screen. A seek
     * shows at once (the player reports its target).
     */
    fun liveProgress(id: UUID): Double {
        val s = mutableState.value
        if (s.activeId != id || s.duration <= 0) return 0.0
        val seconds = if (ready && s.isPlaying) livePositionMs() / 1000.0 else s.currentTime
        return min(1.0, max(0.0, seconds / s.duration))
    }

    fun isActive(id: UUID): Boolean = mutableState.value.activeId == id

    fun isPlaying(id: UUID): Boolean = mutableState.value.let { it.activeId == id && it.isPlaying }

    /** Elapsed seconds while [id] is active, otherwise its own length (`:50-54`). */
    fun displayTime(id: UUID, fallbackMs: Int): Double {
        val s = mutableState.value
        return if (s.activeId == id) s.currentTime else fallbackMs / 1000.0
    }

    fun hasPlayed(id: UUID): Boolean = id in mutableState.value.playedIds

    // ---- Transport (`:58-129`) ----

    /** Play/pause [id], loading [data] when it is not the active note (`:60-71`). */
    fun toggle(id: UUID, data: ByteArray) {
        cancelContinuation()
        val s = mutableState.value
        if (s.activeId == id) {
            if (s.isPlaying) pause() else resume()
            return
        }
        start(id, data, fraction = 0.0, autoplay = true)
    }

    fun pause() {
        cancelContinuation()
        wantsPlay = false
        stopTicker()
        if (mutableState.value.activeId == null) return
        // The estimate, not the player's last report: that can be 250 ms old and would step the playhead back.
        val position = if (ready && mutableState.value.isPlaying) livePositionMs() / 1000.0 else mutableState.value.currentTime
        player.pause()
        update { it.copy(isPlaying = false, currentTime = clampToDuration(position)) }
    }

    /** Resumes the active note at the sticky rate (`:80-90`). */
    fun resume() {
        cancelContinuation()
        if (mutableState.value.activeId == null) return
        onStarting()
        wantsPlay = true
        update { it.copy(isPlaying = true) }
        if (!ready) return
        restartEstimate(mutableState.value.currentTime * 1000)
        player.setSpeed(mutableState.value.rate)
        player.play()
        startTicker()
    }

    /** Scrubs [id] to [fraction] (0…1); a note that is not loaded yet loads paused at that point (`:92-103`). */
    fun seek(id: UUID, data: ByteArray, fraction: Double) {
        cancelContinuation()
        val clamped = clampFraction(fraction)
        if (mutableState.value.activeId != id) {
            start(id, data, fraction = clamped, autoplay = false)
            return
        }
        if (!ready) {
            pendingFraction = clamped
            return
        }
        val duration = mutableState.value.duration
        if (duration <= 0) return
        val positionMs = (duration * clamped * 1000).roundToLong()
        player.seekTo(positionMs)
        restartEstimate(positionMs.toDouble())
        update { it.copy(currentTime = positionMs / 1000.0) }
    }

    /** Advances to the next speed in [RATES], live if something is playing (`:105-112`). */
    fun cycleRate() {
        val index = RATES.indexOf(mutableState.value.rate).let { if (it < 0) 0 else it }
        val next = RATES[(index + 1) % RATES.size]
        // The estimate so far ran at the old speed; it goes on from where it stands at the new one.
        if (ready && mutableState.value.isPlaying) {
            baseMs = livePositionMs()
            baseAt = nanoTime()
        }
        update { it.copy(rate = next) }
        if (ready && mutableState.value.isPlaying) player.setSpeed(next)
    }

    /** Unloads everything; the rate and the played set stay (`:114-123`). */
    fun stop() {
        cancelContinuation()
        generation++
        ready = false
        wantsPlay = false
        pendingFraction = 0.0
        stopTicker()
        player.stop()
        restartEstimate(0.0)
        update { it.copy(activeId = null, isPlaying = false, currentTime = 0.0, duration = 0.0) }
    }

    /** Stops if [id] is the active note (bubble disappearing while paused, message deleted) (`:125-129`). */
    fun stopIfActive(id: UUID) {
        if (mutableState.value.activeId == id) stop()
    }

    /**
     * Purges, locks and re-keys from the messaging engines (plan §1.7.7 `MessageArtifactSinks`);
     * W2-INT registers it with `MessagingController.registerArtifactSink`.
     */
    val artifactSink: MessageArtifactSinks = object : MessageArtifactSinks {
        override fun onPurged(messageIds: Collection<UUID>) {
            val active = mutableState.value.activeId
            if (active != null && active in messageIds) stop()
            if (mutableState.value.playedIds.any { it in messageIds }) {
                update { it.copy(playedIds = it.playedIds - messageIds.toSet()) }
            }
        }

        override fun onSensitiveMemoryLocked() = stop()

        override fun onMessageRekeyed(from: UUID, to: UUID) {
            update { s ->
                s.copy(
                    activeId = if (s.activeId == from) to else s.activeId,
                    playedIds = if (from in s.playedIds) s.playedIds - from + to else s.playedIds,
                )
            }
        }
    }

    // ---- Internals (`:131-197`) ----

    private fun start(id: UUID, data: ByteArray, fraction: Double, autoplay: Boolean) {
        cancelContinuation()
        if (autoplay) onStarting()
        generation++
        loadedGeneration = generation
        ready = false
        pendingFraction = fraction
        wantsPlay = autoplay
        stopTicker()
        update { it.copy(activeId = id, isPlaying = autoplay, currentTime = 0.0, duration = 0.0) }
        player.setSpeed(mutableState.value.rate)
        player.load(data)
    }

    private fun handleReady(durationMs: Long?) {
        if (loadedGeneration != generation || ready) return
        val id = mutableState.value.activeId ?: return
        ready = true
        val duration = (durationMs ?: 0L) / 1000.0
        val startMs = if (duration > 0) (duration * pendingFraction * 1000).roundToLong() else 0L
        pendingFraction = 0.0
        if (startMs > 0) player.seekTo(startMs)
        restartEstimate(startMs.toDouble())
        update { it.copy(duration = duration, currentTime = startMs / 1000.0, playedIds = it.playedIds + id) }
        if (wantsPlay) {
            player.setSpeed(mutableState.value.rate)
            player.play()
            update { it.copy(isPlaying = true) }
            startTicker()
        }
    }

    /**
     * Reached the end: rewind so the next tap replays from the start (`:192-197`), then run on into the
     * next note of the take if there is one ([continueTake]).
     */
    private fun finishPlayback() {
        val ended = mutableState.value.activeId ?: return
        wantsPlay = false
        stopTicker()
        player.pause()
        player.seekTo(0)
        restartEstimate(0.0)
        update { it.copy(isPlaying = false, currentTime = 0.0) }
        continueTake(ended)
    }

    // Human: The note [ended] played to its end. If it is one of a take and not the last, the next note
    // starts from its beginning at the speed the listener chose (docs/voice-takes.md, "Playback").
    // Finding it may take a moment (its audio is read from the sealed cache); until then the ended note
    // sits rewound, and anything the listener does meanwhile cancels the question, so a note never
    // starts over a pause, a seek, a stop or another note. No next note: playback stays stopped.
    // Agent: CALLS nextInTake(ended) in [scope] (starts undispatched, so a lookup that does not suspend
    // answers in the same turn); CALLS start(next, autoplay) unless cancelled; a lookup that throws leaves playback stopped.
    private fun continueTake(ended: UUID) {
        cancelContinuation()
        continuation = scope.launch(start = CoroutineStart.UNDISPATCHED) {
            val next = try {
                nextInTake(ended)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                null
            }
            // A lookup that does not check for cancellation itself still must not start anything.
            ensureActive()
            continuation = null
            if (next != null) start(next.id, next.data, fraction = 0.0, autoplay = true)
        }
    }

    private fun cancelContinuation() {
        continuation?.cancel()
        continuation = null
    }

    private fun handleSystemPause() {
        cancelContinuation()
        if (!mutableState.value.isPlaying) return
        val position = if (ready) livePositionMs() / 1000.0 else mutableState.value.currentTime
        wantsPlay = false
        stopTicker()
        update { it.copy(isPlaying = false, currentTime = clampToDuration(position)) }
    }

    /** 30 Hz is enough for a smooth playhead (`:169-185`). */
    private fun startTicker() {
        ticker?.cancel()
        ticker = scope.launch {
            while (isActive) {
                delay(tickMs)
                if (!ready || !mutableState.value.isPlaying) return@launch
                val position = livePositionMs() / 1000.0
                update { it.copy(currentTime = clampToDuration(position)) }
            }
        }
    }

    private fun stopTicker() {
        ticker?.cancel()
        ticker = null
    }

    /**
     * Where the playing note is now, in ms. A new report from the player — or a player that is not
     * moving (buffering, a transient focus loss) — restarts the estimate there; in between it runs on
     * at the playback speed, at most [MAX_ESTIMATE_MS] past the report, and never below what it showed.
     */
    private fun livePositionMs(): Double {
        val reported = player.positionMs
        val now = nanoTime()
        if (reported != reportedMs || !player.isAdvancing) {
            reportedMs = reported
            baseMs = reported.toDouble()
            baseAt = now
        }
        val elapsedMs = min((now - baseAt) / 1_000_000.0, MAX_ESTIMATE_MS)
        shownMs = max(shownMs, baseMs + elapsedMs * mutableState.value.rate)
        return shownMs
    }

    /** The position jumped to [positionMs] (a seek, a pause or resume, a new note): the estimate starts over there. */
    private fun restartEstimate(positionMs: Double) {
        reportedMs = -1L
        shownMs = positionMs
    }

    private fun clampToDuration(seconds: Double): Double {
        val duration = mutableState.value.duration
        return if (duration > 0) min(seconds, duration) else seconds
    }

    /** Equality-guarded write (plan §1.1 rule 3). */
    private inline fun update(transform: (VoicePlaybackState) -> VoicePlaybackState) {
        val next = transform(mutableState.value)
        if (next != mutableState.value) mutableState.value = next
    }

    private fun clampFraction(fraction: Double): Double = if (fraction.isNaN()) 0.0 else min(1.0, max(0.0, fraction))

    companion object {
        /** Speeds cycled by the bubble's rate chip (`:18-19`); chip text via [rateLabel]. */
        val RATES: List<Float> = listOf(1f, 1.5f, 2f)

        /** Playhead refresh while playing (`:174`). */
        const val TICK_MS = 33L

        /** How far the position estimate may run past the player's last report: well over its ~250 ms refresh. */
        const val MAX_ESTIMATE_MS = 1_000.0

        /** `1×`, `1.5×`, `2×`: whole rates without decimals, else one decimal (`VoiceMessageBubble.swift:479-507`). */
        fun rateLabel(rate: Float): String {
            val whole = rate.toInt()
            return if (rate == whole.toFloat()) "$whole×" else String.format(java.util.Locale.ROOT, "%.1f×", rate)
        }
    }
}

/** Which note a take's playback runs on into (docs/voice-takes.md, "Playback"). */
object VoiceTakeQueue {
    // Human: The note that follows [current] in its take: the voice message in the same chat, from the
    // same sender, with the same take id and the next place. Null when [current] is an ordinary note or
    // the last of its take, and when the next note is not there, deleted, or its audio is not on this
    // phone — playback stops then, it never runs on into another take or another message.
    // Agent: READS threads (open chats, oldest first); RETURNS the next ChatMessage or null; no I/O.
    fun nextAfter(threads: Map<UUID, List<ChatMessage>>, current: UUID): ChatMessage? {
        for (thread in threads.values) {
            val ended = thread.firstOrNull { it.id == current } ?: continue
            val take = ended.voiceTake?.takeIf { ended.kind == ChatMessageKind.Voice && it.hasNext } ?: return null
            // By its place in the take, not by its row: another message may have landed between two notes.
            return thread.firstOrNull { note ->
                note.kind == ChatMessageKind.Voice && note.senderUserId == ended.senderUserId &&
                    note.voiceTake?.id == take.id && note.voiceTake.part == take.part + 1
            }?.takeIf { it.hasFullMedia && !it.deleted }
        }
        return null
    }
}
