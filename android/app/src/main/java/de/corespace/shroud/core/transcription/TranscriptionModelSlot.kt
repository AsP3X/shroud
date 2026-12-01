package de.corespace.shroud.core.transcription

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.concurrent.ConcurrentHashMap

/** Which transcription path holds the model slot. */
enum class SlotOwner { Normal, Test }

/**
 * Arbiter that keeps the normal (Qwen3-ASR 0.6B) and the test transcription model from being loaded at
 * the same time. One [run] block executes at a time; a block is never interrupted. When the owner
 * of a [run] differs from the owner of the previous one, the previous owner's evictor (registered
 * with [register]) runs first, inside the lock and before the new block, so the old model is freed
 * only once nothing is decoding with it. Only debug builds create a slot; without one each path
 * behaves as it always did.
 *
 * Holds no audio, text or model: it only orders calls.
 */
class TranscriptionModelSlot {
    private val lock = Mutex()
    private val evictors = ConcurrentHashMap<SlotOwner, suspend () -> Unit>()

    /** The owner whose model may still be loaded; guarded by [lock]. */
    private var lastOwner: SlotOwner? = null

    /** Sets what frees [owner]'s model when another owner needs the slot. Replaces an earlier one. */
    fun register(owner: SlotOwner, evict: suspend () -> Unit) {
        evictors[owner] = evict
    }

    /**
     * Runs [block] as [owner] once no other block is running. Evicts the previous owner first when
     * it differs. If that eviction throws, the slot is freed, the exception reaches the caller and
     * the previous owner stays recorded, so the next switch tries the eviction again. [block] must
     * not call [run] itself: the lock is not re-entrant.
     */
    suspend fun <T> run(owner: SlotOwner, block: suspend () -> T): T = lock.withLock {
        val previous = lastOwner
        if (previous != null && previous != owner) {
            evictors[previous]?.invoke()
        }
        lastOwner = owner
        block()
    }
}
