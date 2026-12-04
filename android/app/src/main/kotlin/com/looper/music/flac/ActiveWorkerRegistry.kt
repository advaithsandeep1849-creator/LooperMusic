package com.looper.music.flac

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * In-process registry tracking currently executing FlacDownloadWorker instances.
 * A worker remains live here until its HTTP stream is aborted, its IOSink is
 * closed, Isar ownership is released, and its FlutterEngine is destroyed.
 */
open class ActiveWorkerRegistry {
    data class ActiveWorkerHandle(
        val workerId: String,
        val jobId: String,
        val claimEpoch: Int,
        val isStopping: AtomicBoolean = AtomicBoolean(false),
        val isCleanupRetrying: AtomicBoolean = AtomicBoolean(false),
    )

    private val lock = Any()
    private val byWorkerId = ConcurrentHashMap<String, ActiveWorkerHandle>()
    private val workerIdByJobId = ConcurrentHashMap<String, String>()

    /**
     * Atomically registers [workerId] as the sole live worker for [jobId].
     * Returns `null` if [workerId] is already registered or another worker is
     * currently live for [jobId].
     */
    fun tryRegister(workerId: String, jobId: String, claimEpoch: Int): ActiveWorkerHandle? {
        if (workerId.isEmpty() || jobId.isEmpty()) return null
        synchronized(lock) {
            if (byWorkerId.containsKey(workerId)) return null
            if (workerIdByJobId.containsKey(jobId)) return null
            val handle = ActiveWorkerHandle(
                workerId = workerId,
                jobId = jobId,
                claimEpoch = claimEpoch,
            )
            byWorkerId[workerId] = handle
            workerIdByJobId[jobId] = workerId
            return handle
        }
    }

    fun register(workerId: String, jobId: String, claimEpoch: Int): ActiveWorkerHandle {
        synchronized(lock) {
            val handle = ActiveWorkerHandle(
                workerId = workerId,
                jobId = jobId,
                claimEpoch = claimEpoch,
            )
            byWorkerId[workerId] = handle
            workerIdByJobId[jobId] = workerId
            return handle
        }
    }

    fun markStopping(workerId: String) {
        byWorkerId[workerId]?.isStopping?.set(true)
    }

    fun markCleanupRetrying(workerId: String) {
        byWorkerId[workerId]?.isCleanupRetrying?.set(true)
    }

    fun isCleanupRetryingForJob(jobId: String?): Boolean {
        if (jobId.isNullOrEmpty()) return false
        val workerId = workerIdByJobId[jobId] ?: return false
        return byWorkerId[workerId]?.isCleanupRetrying?.get() == true
    }

    open fun unregister(workerId: String) {
        synchronized(lock) {
            val removed = byWorkerId.remove(workerId)
            if (removed != null) {
                workerIdByJobId.remove(removed.jobId, workerId)
            }
        }
    }

    fun isLive(workerId: String?): Boolean {
        if (workerId.isNullOrEmpty()) return false
        return byWorkerId.containsKey(workerId)
    }

    fun isLiveForJob(jobId: String?): Boolean {
        if (jobId.isNullOrEmpty()) return false
        val workerId = workerIdByJobId[jobId] ?: return false
        return byWorkerId.containsKey(workerId)
    }

    fun isStopping(workerId: String?): Boolean {
        if (workerId.isNullOrEmpty()) return false
        return byWorkerId[workerId]?.isStopping?.get() == true
    }

    fun activeWorkerIdForJob(jobId: String?): String? {
        if (jobId.isNullOrEmpty()) return null
        return workerIdByJobId[jobId]
    }
}
