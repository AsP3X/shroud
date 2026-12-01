package de.corespace.shroud.core.voice

import de.corespace.shroud.core.model.ChatMessage
import de.corespace.shroud.core.model.ChatMessageKind
import de.corespace.shroud.core.net.wire.VoiceTake
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.util.UUID

/**
 * `VoicePlaybackCoordinator` against a hand-driven player (`ios/shroud/Services/Voice/VoicePlaybackCoordinator.swift`;
 * media-voice-links §8.3): one note at a time, toggle/pause/resume, seek that loads paused, sticky
 * rates `1× → 1.5× → 2×`, the 33 ms playhead, rewind at the end, stop on a broken note, and the
 * messaging sink (purge, lock, re-key).
 */
@OptIn(ExperimentalCoroutinesApi::class)
class VoicePlaybackCoordinatorTest {
    private val a = UUID.fromString("3f2504e0-4f89-41d3-9a0c-0305e82c3301")
    private val b = UUID.fromString("c56a4180-65aa-42ec-a945-5fd21dec0538")
    private val noteA = byteArrayOf(1, 2, 3)
    private val noteB = byteArrayOf(4, 5, 6)
    private val player = FakeVoicePlayer()

    /** The estimate's clock, in ns: still unless a test moves it. */
    private var clockNs = 0L

    private fun TestScope.coordinator() = VoicePlaybackCoordinator(player, backgroundScope, nanoTime = { clockNs })

    /** The take queue of the tests below: which note follows which, and every note the coordinator asked about. */
    private val takeQueue = HashMap<UUID, VoiceNoteAudio>()
    private val askedAfter = ArrayList<UUID>()

    private fun TestScope.takeCoordinator(
        nextInTake: suspend (UUID) -> VoiceNoteAudio? = { takeQueue[it] },
    ) = VoicePlaybackCoordinator(
        player,
        backgroundScope,
        nanoTime = { clockNs },
        nextInTake = {
            askedAfter += it
            nextInTake(it)
        },
    )

    private fun advanceClock(ms: Long) {
        clockNs += ms * 1_000_000
    }

    @Test
    fun toggleLoadsTheNoteAndPlaysItWhenReady() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        assertEquals(a, playback.state.value.activeId)
        assertTrue(playback.isPlaying(a))
        assertEquals(1, player.loads)
        assertFalse("nothing plays before the player is ready", player.playing)
        assertFalse(playback.hasPlayed(a))

        player.ready(4_000)
        assertTrue(player.playing)
        assertEquals(4.0, playback.state.value.duration, 0.0)
        assertTrue(playback.hasPlayed(a))
        assertEquals(1f, player.currentSpeed)
    }

    @Test
    fun thePlayheadFollowsThePlayerEvery33Ms() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 1_000
        advanceTimeBy(VoicePlaybackCoordinator.TICK_MS + 1)
        assertEquals(1.0, playback.state.value.currentTime, 0.0)
        assertEquals(0.25, playback.progress(a), 0.0)
        assertEquals(0.0, playback.progress(b), 0.0)
        assertEquals(1.0, playback.displayTime(a, fallbackMs = 9_999), 0.0)
        assertEquals(4.2, playback.displayTime(b, fallbackMs = 4_200), 0.0)
    }

    @Test
    fun theLivePlayheadReadsThePlayerBetweenTicks() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        assertEquals("nothing to read before the note is ready", 0.0, playback.liveProgress(a), 0.0)
        player.ready(4_000)
        player.positionMs = 1_000
        assertEquals("no tick yet: the state still says 0", 0.0, playback.progress(a), 0.0)
        assertEquals(0.25, playback.liveProgress(a), 0.0)
        assertEquals(0.0, playback.liveProgress(b), 0.0)

        // Paused, it is the state's position — the player may still report a stale one.
        playback.pause()
        player.positionMs = 3_000
        assertEquals(0.25, playback.liveProgress(a), 0.0)
        playback.seek(a, noteA, 0.5)
        assertEquals(0.5, playback.liveProgress(a), 0.0)
    }

    @Test
    fun theLivePlayheadRunsOnBetweenThePlayersReports() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 1_000
        assertEquals(0.25, playback.liveProgress(a), 1e-9)

        // ExoPlayer reports every ~250 ms; the frames in between move on with the clock.
        advanceClock(100)
        assertEquals(1_100.0 / 4_000, playback.liveProgress(a), 1e-9)

        // At 1.5× from where it stood.
        playback.cycleRate()
        advanceClock(100)
        assertEquals(1_250.0 / 4_000, playback.liveProgress(a), 1e-9)

        // A report behind the estimate restarts it there, but the playhead never steps back.
        player.positionMs = 1_200
        assertEquals(1_250.0 / 4_000, playback.liveProgress(a), 1e-9)
        advanceClock(100)
        assertEquals(1_350.0 / 4_000, playback.liveProgress(a), 1e-9)

        // A player that stops reporting is not run past by more than the cap.
        advanceClock(10_000)
        assertEquals((1_200 + VoicePlaybackCoordinator.MAX_ESTIMATE_MS * 1.5) / 4_000, playback.liveProgress(a), 1e-9)
    }

    @Test
    fun theLivePlayheadHoldsWhileThePlayerIsNotMoving() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 1_000
        playback.liveProgress(a)
        // Buffering, or a transient focus loss: the state still says playing, the player does not move.
        player.playing = false
        advanceClock(500)
        assertEquals(0.25, playback.liveProgress(a), 1e-9)
        player.playing = true
        advanceClock(100)
        assertEquals(1_100.0 / 4_000, playback.liveProgress(a), 1e-9)
    }

    @Test
    fun pausingKeepsTheEstimateAndASeekBackStartsItOver() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 1_000
        playback.liveProgress(a)
        advanceClock(200)

        // Paused where the playhead stood, not at the player's older report.
        playback.pause()
        assertEquals(1.2, playback.state.value.currentTime, 1e-9)
        assertEquals(0.3, playback.liveProgress(a), 1e-9)

        // Resumed: the late report does not pull the playhead back.
        playback.resume()
        assertEquals(0.3, playback.liveProgress(a), 1e-9)

        // A seek backwards is a jump, not a correction: the playhead follows it.
        playback.seek(a, noteA, 0.1)
        assertEquals(0.1, playback.liveProgress(a), 1e-9)
        advanceClock(100)
        assertEquals(500.0 / 4_000, playback.liveProgress(a), 1e-9)
    }

    @Test
    fun theTickerWritesTheEstimate() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 1_000
        advanceTimeBy(VoicePlaybackCoordinator.TICK_MS + 1)
        assertEquals(1.0, playback.state.value.currentTime, 1e-9)
        advanceClock(100)
        advanceTimeBy(VoicePlaybackCoordinator.TICK_MS)
        assertEquals(1.1, playback.state.value.currentTime, 1e-9)
    }

    @Test
    fun toggleTheActiveNotePausesAndResumes() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 1_500

        playback.toggle(a, noteA)
        assertFalse(playback.isPlaying(a))
        assertFalse(player.playing)
        assertEquals(1.5, playback.state.value.currentTime, 0.0)
        assertEquals("the note stays loaded while paused", a, playback.state.value.activeId)

        playback.toggle(a, noteA)
        assertTrue(playback.isPlaying(a))
        assertTrue(player.playing)
        assertEquals(1, player.loads)
    }

    @Test
    fun startingAnotherNoteStopsThePreviousOne() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.toggle(b, noteB)
        assertEquals(b, playback.state.value.activeId)
        assertEquals(2, player.loads)
        assertTrue(player.loaded.contentEquals(noteB))
        assertFalse(playback.isPlaying(a))
        assertEquals(0.0, playback.progress(a), 0.0)
        player.ready(2_000)
        assertTrue(playback.isPlaying(b))
        assertEquals(setOf(a, b), playback.state.value.playedIds)
    }

    /** Scrubbing a note that is not loaded loads it paused at that point (`:92-99`). */
    @Test
    fun seekingAnInactiveNoteLoadsItPausedThere() = runTest {
        val playback = coordinator()
        playback.seek(b, noteB, 0.5)
        assertEquals(b, playback.state.value.activeId)
        assertFalse(playback.isPlaying(b))
        player.ready(2_000)
        assertEquals(listOf(1_000L), player.seeks)
        assertEquals(1.0, playback.state.value.currentTime, 0.0)
        assertFalse(player.playing)
        assertTrue(playback.hasPlayed(b))
        assertEquals(0.5, playback.progress(b), 0.0)
    }

    @Test
    fun seekingTheActiveNoteMovesThePlayer() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.seek(a, noteA, 0.25)
        assertEquals(1_000L, player.seeks.last())
        assertEquals(1.0, playback.state.value.currentTime, 0.0)
        playback.seek(a, noteA, 7.0)
        assertEquals("fractions clamp to 0…1", 4_000L, player.seeks.last())
        playback.seek(a, noteA, -1.0)
        assertEquals(0L, player.seeks.last())
    }

    @Test
    fun aSeekBeforeTheNoteIsReadyAppliesWhenItIs() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        playback.seek(a, noteA, 0.75)
        assertTrue(player.seeks.isEmpty())
        player.ready(4_000)
        assertEquals(listOf(3_000L), player.seeks)
        assertTrue(player.playing)
    }

    @Test
    fun pausingWhileLoadingKeepsTheNoteQuiet() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        playback.toggle(a, noteA)
        player.ready(4_000)
        assertFalse(player.playing)
        assertFalse(playback.isPlaying(a))
    }

    @Test
    fun ratesCycleAndStickAcrossNotes() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.cycleRate()
        assertEquals(1.5f, playback.state.value.rate)
        assertEquals("applied live", 1.5f, player.currentSpeed)
        playback.cycleRate()
        assertEquals(2f, playback.state.value.rate)
        playback.toggle(b, noteB)
        player.ready(2_000)
        assertEquals("sticky across notes", 2f, player.currentSpeed)
        playback.cycleRate()
        assertEquals(1f, playback.state.value.rate)
        assertEquals(listOf("1×", "1.5×", "2×"), VoicePlaybackCoordinator.RATES.map(VoicePlaybackCoordinator::rateLabel))
    }

    /** End of the note: rewind so the next tap replays from the start (`:192-197`). */
    @Test
    fun reachingTheEndRewinds() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 4_000
        player.end()
        val state = playback.state.value
        assertFalse(state.isPlaying)
        assertEquals(0.0, state.currentTime, 0.0)
        assertEquals(a, state.activeId)
        assertEquals(0L, player.seeks.last())
        assertFalse(player.playing)

        playback.toggle(a, noteA)
        assertTrue(player.playing)
        assertEquals(1, player.loads)
    }

    /** Corrupt or still-encrypted bytes: everything clears (`:141-145`); the note never counts as played. */
    @Test
    fun aBrokenNoteStopsPlayback() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.fail()
        assertNull(playback.state.value.activeId)
        assertFalse(playback.state.value.isPlaying)
        assertFalse(playback.hasPlayed(a))
        assertEquals(1, player.stops)
    }

    @Test
    fun aLateReadyAfterStopIsIgnored() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        playback.stop()
        player.ready(4_000)
        assertNull(playback.state.value.activeId)
        assertFalse(player.playing)
    }

    @Test
    fun theSystemPausingPlaybackShowsPaused() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 2_000
        player.systemPause()
        assertFalse(playback.isPlaying(a))
        assertEquals(2.0, playback.state.value.currentTime, 0.0)
        player.positionMs = 3_000
        advanceTimeBy(200)
        assertEquals("the ticker stopped", 2.0, playback.state.value.currentTime, 0.0)
    }

    @Test
    fun unknownDurationStillPlaysButCannotSeek() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(null)
        assertTrue(player.playing)
        assertEquals(0.0, playback.state.value.duration, 0.0)
        assertEquals(0.0, playback.progress(a), 0.0)
        playback.seek(a, noteA, 0.5)
        assertTrue(player.seeks.isEmpty())
    }

    @Test
    fun stopIfActiveOnlyStopsThatNote() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.stopIfActive(b)
        assertEquals(a, playback.state.value.activeId)
        playback.stopIfActive(a)
        assertNull(playback.state.value.activeId)
    }

    @Test
    fun stopKeepsTheRateAndThePlayedMarks() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.cycleRate()
        playback.stop()
        val state = playback.state.value
        assertEquals(VoicePlaybackState(rate = 1.5f, playedIds = setOf(a)), state)
        runCurrent()
    }

    // ---- MessageArtifactSinks (plan §1.7.7; `MessagingController.swift:1969`) ----

    @Test
    fun aPurgedNoteStopsAndForgetsItWasPlayed() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.artifactSink.onPurged(listOf(b))
        assertEquals(a, playback.state.value.activeId)
        playback.artifactSink.onPurged(listOf(a))
        assertNull(playback.state.value.activeId)
        assertFalse(playback.hasPlayed(a))
    }

    @Test
    fun lockingStopsPlayback() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.artifactSink.onSensitiveMemoryLocked()
        assertNull(playback.state.value.activeId)
        assertFalse(player.playing)
    }

    @Test
    fun aRekeyedNoteKeepsPlayingUnderItsServerId() = runTest {
        val playback = coordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.artifactSink.onMessageRekeyed(a, b)
        assertTrue(playback.isPlaying(b))
        assertTrue(playback.hasPlayed(b))
        assertFalse(playback.hasPlayed(a))
    }

    // ---- Takes of several notes (docs/voice-takes.md, "Playback") ----

    /** A note that plays to its end runs on into the next note of its take, from the beginning. */
    @Test
    fun aNoteThatEndsContinuesIntoTheNextNoteOfItsTake() = runTest {
        takeQueue[a] = VoiceNoteAudio(b, noteB)
        val playback = takeCoordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 4_000
        player.end()

        assertEquals(listOf(a), askedAfter)
        assertEquals(b, playback.state.value.activeId)
        assertTrue(playback.isPlaying(b))
        assertEquals(2, player.loads)
        assertTrue(noteB.contentEquals(player.loaded))
        player.ready(3_000)
        assertTrue(player.playing)
        assertEquals("from its beginning", 0L, player.positionMs)
        assertEquals(0.0, playback.state.value.currentTime, 0.0)
        assertEquals(3.0, playback.state.value.duration, 0.0)
        assertTrue(playback.hasPlayed(a))
        assertTrue(playback.hasPlayed(b))
    }

    @Test
    fun theNextNoteOfATakePlaysAtTheSameRate() = runTest {
        takeQueue[a] = VoiceNoteAudio(b, noteB)
        val playback = takeCoordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.cycleRate()
        assertEquals(1.5f, player.currentSpeed)
        player.end()
        // A fresh player would start at 1×: the speed is set again for the next note.
        player.currentSpeed = 1f
        player.ready(3_000)
        assertEquals(b, playback.state.value.activeId)
        assertTrue(player.playing)
        assertEquals(1.5f, player.currentSpeed)
        assertEquals(1.5f, playback.state.value.rate)
    }

    /** After the last note the lookup has nothing: playback stops as after any note, rewound. */
    @Test
    fun playbackStopsAfterTheLastNoteOfATake() = runTest {
        takeQueue[a] = VoiceNoteAudio(b, noteB)
        val playback = takeCoordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.end()
        player.ready(3_000)
        player.positionMs = 3_000
        player.end()

        assertEquals(listOf(a, b), askedAfter)
        assertEquals(2, player.loads)
        assertEquals(b, playback.state.value.activeId)
        assertFalse(playback.state.value.isPlaying)
        assertFalse(player.playing)
        assertEquals(0.0, playback.state.value.currentTime, 0.0)
    }

    /** The next note is not there, or its audio is not on this phone: the lookup says so and playback stops. */
    @Test
    fun playbackStopsWhenTheNextNoteIsMissing() = runTest {
        val playback = takeCoordinator()
        playback.toggle(a, noteA)
        player.ready(4_000)
        player.positionMs = 4_000
        player.end()

        assertEquals(listOf(a), askedAfter)
        assertEquals(1, player.loads)
        assertEquals(a, playback.state.value.activeId)
        assertFalse(playback.state.value.isPlaying)
        assertFalse(player.playing)
        assertEquals(0L, player.seeks.last())
    }

    /** Only reaching the end continues: pausing, seeking, stopping, a broken note or another note do not ask. */
    @Test
    fun onlyReachingTheEndContinuesATake() = runTest {
        takeQueue[a] = VoiceNoteAudio(b, noteB)
        val c = UUID.randomUUID()
        val playback = takeCoordinator()

        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.pause()
        playback.resume()
        playback.seek(a, noteA, 0.9)
        player.systemPause()
        playback.resume()
        playback.toggle(c, byteArrayOf(9))
        assertEquals(c, playback.state.value.activeId)
        playback.stop()
        playback.toggle(a, noteA)
        player.fail()
        runCurrent()

        assertTrue("nothing but the end asks for the next note", askedAfter.isEmpty())
        assertNull(playback.state.value.activeId)
        assertFalse(player.playing)
    }

    /**
     * The audio of the next note is read from the sealed cache, which takes a moment. Whatever the
     * listener does meanwhile wins: the next note does not start over it.
     */
    @Test
    fun whatTheListenerDoesWhileTheNextNoteLoadsWins() = runTest {
        val c = UUID.randomUUID()
        for (act in listOf<(VoicePlaybackCoordinator) -> Unit>(
            { it.toggle(a, noteA) },
            { it.seek(a, noteA, 0.5) },
            { it.toggle(c, byteArrayOf(9)) },
            { it.stop() },
            { it.stopIfActive(a) },
        )) {
            val gate = CompletableDeferred<VoiceNoteAudio?>()
            val playback = takeCoordinator { gate.await() }
            playback.toggle(a, noteA)
            player.ready(4_000)
            player.end()
            assertEquals("the ended note waits rewound", a, playback.state.value.activeId)

            act(playback)
            val before = playback.state.value
            val loads = player.loads
            gate.complete(VoiceNoteAudio(b, noteB))
            runCurrent()

            assertEquals(before, playback.state.value)
            assertEquals(loads, player.loads)
            playback.stop()
        }
    }

    /** The lookup's answer after a moment still starts the next note when nothing else happened. */
    @Test
    fun theNextNoteStartsOnceItsAudioIsRead() = runTest {
        val gate = CompletableDeferred<VoiceNoteAudio?>()
        val playback = takeCoordinator { gate.await() }
        playback.toggle(a, noteA)
        player.ready(4_000)
        playback.cycleRate()
        player.end()
        assertEquals(1, player.loads)
        gate.complete(VoiceNoteAudio(b, noteB))
        runCurrent()
        assertEquals(b, playback.state.value.activeId)
        assertTrue(playback.isPlaying(b))
        player.ready(3_000)
        assertTrue(player.playing)
        assertEquals(1.5f, player.currentSpeed)
    }

    /** A note sent from this phone gets its server id while it plays: the lookup is asked by the id it has at the end. */
    @Test
    fun aRekeyedNoteContinuesItsTakeUnderItsServerId() = runTest {
        takeQueue[b] = VoiceNoteAudio(a, noteA)
        val optimistic = UUID.randomUUID()
        val playback = takeCoordinator()
        playback.toggle(optimistic, noteB)
        player.ready(4_000)
        playback.artifactSink.onMessageRekeyed(optimistic, b)
        player.end()
        assertEquals(listOf(b), askedAfter)
        assertEquals(a, playback.state.value.activeId)
    }

    // ---- VoiceTakeQueue: which note is the next ----

    private val chat = UUID.fromString("7d444840-9dc0-11d1-b245-5ffdce74fad2")
    private val them = UUID.fromString("8d444840-9dc0-11d1-b245-5ffdce74fad2")

    private fun voice(
        id: UUID,
        take: VoiceTake?,
        sender: UUID = them,
        peer: UUID = chat,
        full: Boolean = true,
        deleted: Boolean = false,
        kind: ChatMessageKind = ChatMessageKind.Voice,
    ) = ChatMessage(
        id = id, peerUserId = peer, senderUserId = sender, text = "Voice message", createdAt = Instant.EPOCH, isMine = false,
        kind = kind, hasFullMedia = full, deleted = deleted, voiceTake = take,
    )

    private fun take(id: String, part: Int, count: Int): VoiceTake = VoiceTake.of(id, part, count)!!

    @Test
    fun theQueueFindsTheNextNoteOfTheSameTake() {
        val c = UUID.randomUUID()
        val text = UUID.randomUUID()
        // Another message landed between the notes: the next one is found by its place, not by its row.
        val thread = listOf(voice(a, take("t1", 1, 3)), voice(text, null, kind = ChatMessageKind.Text), voice(b, take("t1", 2, 3)), voice(c, take("t1", 3, 3)))
        val threads = mapOf(chat to thread)
        assertEquals(b, VoiceTakeQueue.nextAfter(threads, a)?.id)
        assertEquals(c, VoiceTakeQueue.nextAfter(threads, b)?.id)
        assertNull("the last note of a take ends it", VoiceTakeQueue.nextAfter(threads, c))
        assertNull(VoiceTakeQueue.nextAfter(threads, UUID.randomUUID()))
        assertNull(VoiceTakeQueue.nextAfter(emptyMap(), a))
    }

    @Test
    fun theQueueNeverRunsOnIntoAnotherTakeOrAnOrdinaryNote() {
        val first = voice(a, take("t1", 1, 2))
        fun next(vararg after: ChatMessage, from: ChatMessage = first) = VoiceTakeQueue.nextAfter(mapOf(chat to listOf(from, *after)), a)

        assertNull("an ordinary note follows", next(voice(b, null)))
        assertNull("another take's second note follows", next(voice(b, take("t2", 2, 2))))
        assertNull("the same take id from the other side of the chat", next(voice(b, take("t1", 2, 2), sender = UUID.randomUUID())))
        assertNull("not the place after this one", next(voice(b, take("t1", 1, 2))))
        assertNull("a file is not a voice note", next(voice(b, take("t1", 2, 2), kind = ChatMessageKind.File)))
        assertNull("an ordinary note is followed by nothing", next(voice(b, take("t1", 2, 2)), from = voice(a, null)))
        assertNull(
            "the same take id in another chat",
            VoiceTakeQueue.nextAfter(mapOf(chat to listOf(first), them to listOf(voice(b, take("t1", 2, 2), peer = them))), a),
        )
        assertEquals(b, next(voice(b, take("t1", 2, 2)))?.id)
    }

    @Test
    fun theQueueStopsWhenTheNextNoteIsDeletedOrItsAudioIsNotHere() {
        val first = voice(a, take("t1", 1, 2))
        assertNull(VoiceTakeQueue.nextAfter(mapOf(chat to listOf(first, voice(b, take("t1", 2, 2), full = false))), a))
        assertNull(VoiceTakeQueue.nextAfter(mapOf(chat to listOf(first, voice(b, take("t1", 2, 2), deleted = true))), a))
        assertNull(VoiceTakeQueue.nextAfter(mapOf(chat to listOf(first)), a))
    }
}
