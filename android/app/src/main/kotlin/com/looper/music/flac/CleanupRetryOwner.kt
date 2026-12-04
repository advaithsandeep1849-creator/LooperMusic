package com.looper.music.flac

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.concurrent.ConcurrentHashMap

/**
 * Process-lifetime owner for bounded same-process retries of
 * [FlacWorkerCoordinator.CleanupOutcome.RetryableFailure] bookkeeping steps.
 *
 * Lifetime & shutdown behavior:
 * - Runs on the application-lifetime [scope] (`LooperApplication.applicationScope`)
 *   so retries survive WorkManager worker coroutine cancellation.
 * - Retains the original [FlacWorkerCoordinator] instance, worker identity,
 *   and native lock lease; never reacquires the lock and never repeats
 *   already-completed destructive teardown.
 * - Uses atomic registration with lazy coroutine creation so at most one retry
 *   loop can own a given `(jobId, workerId)` key at any time.
 * - Uses identity-safe removal (`activeRetries.remove(retryKey, job)`) so an
 *   older exiting loop can never remove a newer registration.
 * - Mutually safe with [shutdown]: no retry can become active and untracked
 *   after shutdown, and no registration succeeds once closed.
 * - Immediately stops if cleanup reaches [FlacWorkerCoordinator.CleanupOutcome.Clean]
 *   or [FlacWorkerCoordinator.CleanupOutcome.Poisoned].
 * - If [maxAttempts] are exhausted without completing, retains the held/active
 *   state until OS process restart.
 */
class CleanupRetryOwner(
    private val scope: CoroutineScope,
    private val maxAttempts: Int = 5,
    private val initialDelayMs: Long = 25L,
    private val maxDelayMs: Long = 500L,
) {
    private val lock = Any()
    private val activeRetries = ConcurrentHashMap<String, Job>()

    @Volatile
    private var closed = false

    private fun key(jobId: String, workerId: String): String = "$jobId:$workerId"

    fun hasPendingRetry(jobId: String, workerId: String): Boolean =
        activeRetries[key(jobId, workerId)]?.isActive == true

    fun isShutdown(): Boolean = closed

    internal fun activeJobFor(jobId: String, workerId: String): Job? =
        activeRetries[key(jobId, workerId)]

    internal fun activeJobCount(): Int = activeRetries.size

    internal fun removeIfSameJob(jobId: String, workerId: String, job: Job): Boolean =
        activeRetries.remove(key(jobId, workerId), job)

    /**
     * Atomically registers and starts a retry loop for ([jobId], [workerId]).
     * Returns `true` if this call registered and started a new retry loop, or
     * `false` if an active loop already exists or the owner has been shut down.
     */
    fun enqueue(
        jobId: String,
        workerId: String,
        coordinator: FlacWorkerCoordinator,
        delegate: FlacWorkerCoordinator.ExecutionDelegate,
        transferActive: Boolean,
    ): Boolean {
        val retryKey = key(jobId, workerId)
        lateinit var job: Job
        job = scope.launch(start = CoroutineStart.LAZY) {
            try {
                var delayMs = initialDelayMs
                for (attempt in 1..maxAttempts) {
                    delay(delayMs)
                    val outcome = coordinator.cleanupIdempotent(
                        jobId = jobId,
                        workerId = workerId,
                        lease = null,
                        registered = true,
                        delegate = delegate,
                        transferActive = transferActive,
                    )
                    when (outcome) {
                        is FlacWorkerCoordinator.CleanupOutcome.Clean,
                        is FlacWorkerCoordinator.CleanupOutcome.Poisoned,
                        -> return@launch
                        is FlacWorkerCoordinator.CleanupOutcome.RetryableFailure -> {
                            delayMs = (delayMs * 2).coerceAtMost(maxDelayMs)
                        }
                    }
                }
            } finally {
                activeRetries.remove(retryKey, job)
            }
        }

        val won = synchronized(lock) {
            if (closed) {
                false
            } else {
                val existing = activeRetries.putIfAbsent(retryKey, job)
                if (existing == null) {
                    job.start()
                    true
                } else if (!existing.isActive &&
                    (activeRetries.replace(retryKey, existing, job) ||
                        activeRetries.putIfAbsent(retryKey, job) == null)
                ) {
                    job.start()
                    true
                } else {
                    false
                }
            }
        }

        if (!won) {
            job.cancel()
        }
        return won
    }

    fun shutdown() {
        val jobs: List<Job>
        synchronized(lock) {
            closed = true
            jobs = activeRetries.values.toList()
            activeRetries.clear()
        }
        for (job in jobs) {
            job.cancel()
        }
    }
}
