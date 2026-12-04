package com.looper.music.flac

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Native cancellation signal & epoch-correlated quiescence acknowledgement
 * registry keyed by "<jobId>:<workerId>".
 */
open class CancellationSignalRegistry {
    data class CancellationEntry(
        val jobId: String,
        val workerId: String,
        @Volatile var claimEpoch: Int,
        val cancelEpoch: AtomicInteger = AtomicInteger(-1),
        val cancelled: AtomicBoolean = AtomicBoolean(false),
        val quiescenceConfirmed: AtomicBoolean = AtomicBoolean(false),
    )

    private val entries = ConcurrentHashMap<String, CancellationEntry>()

    private fun key(jobId: String, workerId: String): String = "$jobId:$workerId"

    fun register(jobId: String, workerId: String, claimEpoch: Int): CancellationEntry {
        val entry = CancellationEntry(
            jobId = jobId,
            workerId = workerId,
            claimEpoch = claimEpoch,
        )
        entries[key(jobId, workerId)] = entry
        return entry
    }

    fun updateClaimEpoch(jobId: String, workerId: String, claimEpoch: Int): Boolean {
        if (claimEpoch <= 0) return false
        val entry = entries[key(jobId, workerId)] ?: return false
        if (entry.jobId != jobId || entry.workerId != workerId) return false
        entry.claimEpoch = claimEpoch
        return true
    }

    /**
     * Signals an in-memory execution stop for ([jobId], [workerId]).
     *
     * This is strictly an execution-stop signal; it never deletes partial
     * files or triggers a persistent user-cancellation transition.
     */
    fun signalCancelled(jobId: String, workerId: String, cancelEpoch: Int? = null) {
        val entry = entries[key(jobId, workerId)] ?: return
        if (cancelEpoch != null && cancelEpoch > 0) {
            entry.cancelEpoch.compareAndSet(-1, cancelEpoch)
        }
        entry.cancelled.set(true)
    }

    fun isCancelled(jobId: String, workerId: String): Boolean {
        return entries[key(jobId, workerId)]?.cancelled?.get() == true
    }

    /**
     * Validates that the quiescence acknowledgement matches the active
     * (jobId, workerId, claimEpoch, cancelEpoch) record and confirms sinkClosed.
     */
    fun acknowledgeQuiescence(
        jobId: String,
        workerId: String,
        claimEpoch: Int,
        cancelEpoch: Int,
        sinkClosed: Boolean,
    ): Boolean {
        if (!sinkClosed) return false
        val entry = entries[key(jobId, workerId)] ?: return false
        if (entry.jobId != jobId || entry.workerId != workerId) return false
        if (entry.claimEpoch != claimEpoch) return false
        val expectedCancelEpoch = entry.cancelEpoch.get()
        if (expectedCancelEpoch != -1 && expectedCancelEpoch != cancelEpoch) {
            return false
        }
        if (cancelEpoch <= claimEpoch) return false
        entry.cancelEpoch.compareAndSet(-1, cancelEpoch)
        entry.quiescenceConfirmed.set(true)
        return true
    }

    fun isQuiescenceConfirmed(jobId: String, workerId: String): Boolean {
        return entries[key(jobId, workerId)]?.quiescenceConfirmed?.get() == true
    }

    open fun unregister(jobId: String, workerId: String) {
        entries.remove(key(jobId, workerId))
    }
}
