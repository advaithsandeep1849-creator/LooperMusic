package com.looper.music.flac

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/**
 * Coordinates the native lifecycle of [FlacDownloadWorker] independently of
 * WorkManager's Android framework wrapper so ownership, locking, stop/cancel
 * distinction, and idempotent NonCancellable cleanup can be unit-tested.
 */
class FlacWorkerCoordinator(
    private val processInstanceId: String,
    private val activeWorkerRegistry: ActiveWorkerRegistry,
    private val jobLockManager: JobLockManager,
    private val cancellationSignalRegistry: CancellationSignalRegistry,
    private val quiescenceTimeoutMs: Long = 5_000L,
    private val cleanupRetryOwner: CleanupRetryOwner? = null,
) {
    enum class StopKind {
        NONE,
        WORKMANAGER_INTERRUPTION,
        USER_CANCELLATION,
        /**
         * Represents stale ownership from an abrupt OS process termination.
         * Never detected via WorkManager's [onStopped]; instead, the next OS
         * process detects it by comparing [LooperApplication.processInstanceId]
         * against Isar's persisted owner process ID (Step 2.1.4 protocol).
         */
        PROCESS_DEATH,
    }

    /**
     * Explicit retry classification for each cleanup step.
     */
    enum class CleanupStepState {
        /** Not yet executed. */
        PENDING,
        /** Completed cleanly; skipped on any repeated cleanup call. */
        COMPLETED,
        /** Failed in a non-destructive bookkeeping step; safely retryable in the same process. */
        RETRYABLE_FAILED,
        /** Failed or timed out with uncertain resource state; permanently poisoned until process restart. */
        PERMANENTLY_POISONED,
    }

    sealed class ExecutionResult {
        data class Success(val placeholderOnly: Boolean = true) : ExecutionResult()
        data class Failure(val reason: String, val cause: Throwable? = null) : ExecutionResult()
        data object Cancelled : ExecutionResult()
    }

    sealed class CleanupOutcome {
        data object Clean : CleanupOutcome()
        data class RetryableFailure(val failedStep: String, val reason: String) : CleanupOutcome()
        data class Poisoned(val failedStep: String, val reason: String) : CleanupOutcome()
    }

    data class CoordinatorOutcome(
        val executionResult: ExecutionResult,
        val cleanupOutcome: CleanupOutcome,
    ) {
        val isFullySuccessful: Boolean
            get() = executionResult is ExecutionResult.Success &&
                cleanupOutcome is CleanupOutcome.Clean
    }

    interface ExecutionDelegate {
        /**
         * Step 3.1 placeholder or Step 3.2+ headless FlutterEngine execution.
         * Returns `true` if a Dart transfer stream/sink was opened and requires
         * quiescence confirmation on stop.
         */
        suspend fun runBody(
            jobId: String,
            workerId: String,
            processInstanceId: String,
        ): ExecutionResult

        /**
         * Waits for stream/sink quiescence if a transfer was started.
         * Returns `true` if quiescent (or no transfer was started), `false` if
         * stream/sink close failed or timed out.
         */
        suspend fun awaitQuiescence(jobId: String, workerId: String): Boolean = true

        /**
         * Aborts/shuts down the HTTP client if one was created.
         * Returns `true` if shut down cleanly (or none active), `false` if
         * shutdown failed or timed out.
         */
        suspend fun shutdownHttpClient(): Boolean = true

        /**
         * Flushes and closes the partial file sink if one was opened.
         * Returns `true` if flushed and closed cleanly (or none active), `false`
         * if flush/close failed or timed out.
         */
        suspend fun flushAndCloseSink(): Boolean = true

        /**
         * Destroys the headless FlutterEngine if one was created. Must be safe
         * to call idempotently.
         */
        suspend fun destroyEngine() {}
    }

    companion object {
        private const val MAX_JOB_ID_LENGTH = 512

        fun uniqueWorkName(jobId: String): String = "flac:$jobId"

        fun isValidJobId(jobId: String?): Boolean {
            if (jobId.isNullOrBlank()) return false
            if (jobId.length > MAX_JOB_ID_LENGTH) return false
            return jobId.none { it.isISOControl() || it.isWhitespace() }
        }
    }

    private val stoppedFlag = AtomicBoolean(false)
    private val userCancelledFlag = AtomicBoolean(false)
    private val stopKindRef = AtomicReference(StopKind.NONE)

    private val cleanupMutex = Mutex()
    private val cleanupCompleted = AtomicBoolean(false)
    private val cleanupOutcomeRef = AtomicReference<CleanupOutcome>(CleanupOutcome.Clean)
    private var quiescenceState = CleanupStepState.PENDING
    private var httpShutdownState = CleanupStepState.PENDING
    private var sinkCloseState = CleanupStepState.PENDING
    private var engineDestroyState = CleanupStepState.PENDING
    private var cancelUnregisterState = CleanupStepState.PENDING
    private var activeUnregisterState = CleanupStepState.PENDING
    private var lockReleaseState = CleanupStepState.PENDING
    private var poisonedDuringCleanup = false
    private var lastPoisonStep: String = "unknown"
    private var lastPoisonReason: String = "Resource state uncertain"
    private var storedLease: JobLockManager.JobAndPathLease? = null
    private var storedActiveRegistered = false
    private var storedCancelRegistered = false

    val lastStopKind: StopKind
        get() = stopKindRef.get()

    val lastCleanupOutcome: CleanupOutcome
        get() = cleanupOutcomeRef.get()

    fun isUserCancelled(): Boolean = stopKindRef.get() == StopKind.USER_CANCELLATION

    fun shouldPreservePartialData(): Boolean = stopKindRef.get() != StopKind.USER_CANCELLATION

    /**
     * Marks this coordinator state as [StopKind.PROCESS_DEATH] if stale
     * ownership is recorded by a caller. Note: this is NOT expected to run
     * after abrupt OS process termination; the next application process detects
     * process death via its new `processInstanceId` and Isar recovery.
     */
    fun markProcessDeath() {
        stoppedFlag.set(true)
        stopKindRef.compareAndSet(StopKind.NONE, StopKind.PROCESS_DEATH)
    }

    /**
     * Records a stop signal. Never infers [StopKind.USER_CANCELLATION] from
     * WorkManager's `onStopped()` (`isUserCancelled = false`). The explicit
     * user-cancellation bridge and Isar cancellation transition will be
     * integrated in a later step.
     */
    fun onStopped(
        workerId: String,
        jobId: String?,
        isUserCancelled: Boolean = false,
    ) {
        stoppedFlag.set(true)
        if (isUserCancelled) {
            userCancelledFlag.set(true)
            stopKindRef.set(StopKind.USER_CANCELLATION)
        } else {
            stopKindRef.compareAndSet(StopKind.NONE, StopKind.WORKMANAGER_INTERRUPTION)
        }

        activeWorkerRegistry.markStopping(workerId)
        if (!jobId.isNullOrBlank()) {
            cancellationSignalRegistry.signalCancelled(jobId, workerId)
        }
    }

    suspend fun execute(
        rawJobId: String?,
        workerId: String,
        delegate: ExecutionDelegate,
        transferActiveProvider: () -> Boolean = { false },
    ): ExecutionResult = executeDetailed(
        rawJobId = rawJobId,
        workerId = workerId,
        delegate = delegate,
        transferActiveProvider = transferActiveProvider,
    ).executionResult

    suspend fun executeDetailed(
        rawJobId: String?,
        workerId: String,
        delegate: ExecutionDelegate,
        transferActiveProvider: () -> Boolean = { false },
    ): CoordinatorOutcome {
        if (!isValidJobId(rawJobId)) {
            return CoordinatorOutcome(
                executionResult = ExecutionResult.Failure("Invalid or missing jobId"),
                cleanupOutcome = CleanupOutcome.Clean,
            )
        }
        val jobId = rawJobId!!

        if (jobLockManager.isPoisoned(jobId)) {
            return CoordinatorOutcome(
                executionResult = ExecutionResult.Failure("Job lock is poisoned until process restart"),
                cleanupOutcome = CleanupOutcome.Poisoned("pre_lock_check", "Job lock is poisoned"),
            )
        }
        if (activeWorkerRegistry.isCleanupRetryingForJob(jobId)) {
            return CoordinatorOutcome(
                executionResult = ExecutionResult.Failure("Duplicate live worker already active for $jobId"),
                cleanupOutcome = CleanupOutcome.Clean,
            )
        }

        var lease: JobLockManager.JobAndPathLease? = null
        var activeRegistered = false
        var cancelRegistered = false
        val executionResult = try {
            lease = jobLockManager.acquireJobAndPath(
                jobId = jobId,
                partialPath = null,
                token = workerId,
            )
            storedLease = lease

            // Revalidate stop, poisoned status, and worker liveness under the lock.
            if (stoppedFlag.get()) {
                ExecutionResult.Cancelled
            } else if (jobLockManager.isPoisoned(jobId)) {
                ExecutionResult.Failure("Job lock is poisoned until process restart")
            } else if (activeWorkerRegistry.isLiveForJob(jobId)) {
                ExecutionResult.Failure("Duplicate live worker already active for $jobId")
            } else {
                val handle = activeWorkerRegistry.tryRegister(workerId, jobId, claimEpoch = 0)
                if (handle == null) {
                    ExecutionResult.Failure("Duplicate live worker already active for $jobId")
                } else {
                    activeRegistered = true
                    storedActiveRegistered = true
                    @Suppress("UNUSED_VARIABLE")
                    val ignoredHandle = handle

                    cancellationSignalRegistry.register(jobId, workerId, claimEpoch = 0)
                    cancelRegistered = true
                    storedCancelRegistered = true

                    if (stoppedFlag.get()) {
                        cancellationSignalRegistry.signalCancelled(jobId, workerId)
                        ExecutionResult.Cancelled
                    } else {
                        delegate.runBody(jobId, workerId, processInstanceId)
                    }
                }
            }
        } catch (e: PoisonedLockException) {
            ExecutionResult.Failure("Job lock is poisoned until process restart", e)
        } catch (_: CancellationException) {
            if (stopKindRef.get() == StopKind.NONE) {
                onStopped(workerId = workerId, jobId = jobId, isUserCancelled = false)
            }
            ExecutionResult.Cancelled
        } catch (t: Throwable) {
            ExecutionResult.Failure(t.message ?: t.javaClass.simpleName, t)
        }

        val transferActive = transferActiveProvider()
        val cleanupOutcome = cleanupIdempotent(
            jobId = jobId,
            workerId = workerId,
            lease = lease,
            registered = activeRegistered || cancelRegistered,
            delegate = delegate,
            transferActive = transferActive,
        )

        if (cleanupOutcome is CleanupOutcome.RetryableFailure) {
            activeWorkerRegistry.markCleanupRetrying(workerId)
            cleanupRetryOwner?.enqueue(
                jobId = jobId,
                workerId = workerId,
                coordinator = this,
                delegate = delegate,
                transferActive = transferActive,
            )
        }

        return CoordinatorOutcome(
            executionResult = executionResult,
            cleanupOutcome = cleanupOutcome,
        )
    }

    /**
     * Bounded, idempotent, strictly dependency-ordered cleanup executed
     * internally under [NonCancellable] so callers cannot forget to protect it
     * and coroutine cancellation cannot interrupt while waiting for or holding
     * [cleanupMutex]:
     * 1. Transfer quiescence
     * 2. HTTP client shutdown
     * 3. Sink flush and close
     * 4. FlutterEngine destruction
     * 5. Cancellation registry removal
     * 6. Active worker registry removal
     * 7. Native lock release
     */
    suspend fun cleanupIdempotent(
        jobId: String,
        workerId: String,
        lease: JobLockManager.JobAndPathLease?,
        registered: Boolean,
        delegate: ExecutionDelegate,
        transferActive: Boolean,
    ): CleanupOutcome = withContext(NonCancellable) {
        if (cleanupCompleted.get()) {
            return@withContext CleanupOutcome.Clean
        }

        cleanupMutex.withLock {
            if (cleanupCompleted.get()) {
                return@withLock CleanupOutcome.Clean
            }

            if (lease != null && storedLease == null) {
                storedLease = lease
            }
            val effectiveLease = lease ?: storedLease
            val needCancelUnregister = storedCancelRegistered || registered
            val needActiveUnregister = storedActiveRegistered || registered

            fun poisonOutcome(step: String, reason: String): CleanupOutcome.Poisoned {
                poisonedDuringCleanup = true
                lastPoisonStep = step
                lastPoisonReason = reason
                jobLockManager.markPoisoned(jobId, effectiveLease?.partialPath)
                return CleanupOutcome.Poisoned(step, reason).also { cleanupOutcomeRef.set(it) }
            }

            // 1. Transfer quiescence (PERMANENTLY_POISONED if uncertain; never skip to HTTP/sink/engine)
            when (quiescenceState) {
                CleanupStepState.PERMANENTLY_POISONED ->
                    return@withLock CleanupOutcome.Poisoned(lastPoisonStep, lastPoisonReason)
                CleanupStepState.COMPLETED -> Unit
                CleanupStepState.PENDING, CleanupStepState.RETRYABLE_FAILED -> {
                    if (transferActive || stoppedFlag.get()) {
                        var failureReason = "Transfer quiescence timed out or returned false"
                        val quiescent = try {
                            withTimeoutOrNull(quiescenceTimeoutMs) {
                                delegate.awaitQuiescence(jobId, workerId)
                            }
                        } catch (t: Throwable) {
                            failureReason = t.message ?: t.javaClass.simpleName
                            null
                        } ?: false
                        if (!quiescent) {
                            quiescenceState = CleanupStepState.PERMANENTLY_POISONED
                            return@withLock poisonOutcome("transfer_quiescence", failureReason)
                        }
                    }
                    quiescenceState = CleanupStepState.COMPLETED
                }
            }

            // 2. HTTP client shutdown (only after quiescence COMPLETED)
            when (httpShutdownState) {
                CleanupStepState.PERMANENTLY_POISONED ->
                    return@withLock CleanupOutcome.Poisoned(lastPoisonStep, lastPoisonReason)
                CleanupStepState.COMPLETED -> Unit
                CleanupStepState.PENDING, CleanupStepState.RETRYABLE_FAILED -> {
                    var failureReason = "HTTP client shutdown timed out or returned false"
                    val httpOk = try {
                        withTimeoutOrNull(quiescenceTimeoutMs) {
                            delegate.shutdownHttpClient()
                        }
                    } catch (t: Throwable) {
                        failureReason = t.message ?: t.javaClass.simpleName
                        null
                    } ?: false
                    if (!httpOk) {
                        httpShutdownState = CleanupStepState.PERMANENTLY_POISONED
                        return@withLock poisonOutcome("http_shutdown", failureReason)
                    }
                    httpShutdownState = CleanupStepState.COMPLETED
                }
            }

            // 3. Sink flush and close (only after HTTP shutdown COMPLETED)
            when (sinkCloseState) {
                CleanupStepState.PERMANENTLY_POISONED ->
                    return@withLock CleanupOutcome.Poisoned(lastPoisonStep, lastPoisonReason)
                CleanupStepState.COMPLETED -> Unit
                CleanupStepState.PENDING, CleanupStepState.RETRYABLE_FAILED -> {
                    var failureReason = "Sink flush/close timed out or returned false"
                    val sinkOk = try {
                        withTimeoutOrNull(quiescenceTimeoutMs) {
                            delegate.flushAndCloseSink()
                        }
                    } catch (t: Throwable) {
                        failureReason = t.message ?: t.javaClass.simpleName
                        null
                    } ?: false
                    if (!sinkOk) {
                        sinkCloseState = CleanupStepState.PERMANENTLY_POISONED
                        return@withLock poisonOutcome("sink_close", failureReason)
                    }
                    sinkCloseState = CleanupStepState.COMPLETED
                }
            }

            // 4. FlutterEngine destruction (only after sink close COMPLETED)
            when (engineDestroyState) {
                CleanupStepState.PERMANENTLY_POISONED ->
                    return@withLock CleanupOutcome.Poisoned(lastPoisonStep, lastPoisonReason)
                CleanupStepState.COMPLETED -> Unit
                CleanupStepState.PENDING, CleanupStepState.RETRYABLE_FAILED -> {
                    var failureReason = "FlutterEngine destruction timed out"
                    val engineOk = try {
                        withTimeoutOrNull(quiescenceTimeoutMs) {
                            delegate.destroyEngine()
                            true
                        }
                    } catch (t: Throwable) {
                        failureReason = t.message ?: t.javaClass.simpleName
                        null
                    } ?: false
                    if (!engineOk) {
                        engineDestroyState = CleanupStepState.PERMANENTLY_POISONED
                        return@withLock poisonOutcome("engine_destroy", failureReason)
                    }
                    engineDestroyState = CleanupStepState.COMPLETED
                }
            }

            // 5. Cancellation registry removal (safely retryable once steps 1-4 COMPLETED)
            if (cancelUnregisterState != CleanupStepState.COMPLETED) {
                if (needCancelUnregister) {
                    try {
                        cancellationSignalRegistry.unregister(jobId, workerId)
                        cancelUnregisterState = CleanupStepState.COMPLETED
                    } catch (t: Throwable) {
                        cancelUnregisterState = CleanupStepState.RETRYABLE_FAILED
                        return@withLock CleanupOutcome.RetryableFailure(
                            "cancel_unregister",
                            t.message ?: t.javaClass.simpleName,
                        ).also { cleanupOutcomeRef.set(it) }
                    }
                } else {
                    cancelUnregisterState = CleanupStepState.COMPLETED
                }
            }

            // 6. Active worker registry removal (safely retryable once step 5 COMPLETED)
            if (activeUnregisterState != CleanupStepState.COMPLETED) {
                if (needActiveUnregister) {
                    try {
                        activeWorkerRegistry.unregister(workerId)
                        activeUnregisterState = CleanupStepState.COMPLETED
                    } catch (t: Throwable) {
                        activeUnregisterState = CleanupStepState.RETRYABLE_FAILED
                        return@withLock CleanupOutcome.RetryableFailure(
                            "active_unregister",
                            t.message ?: t.javaClass.simpleName,
                        ).also { cleanupOutcomeRef.set(it) }
                    }
                } else {
                    activeUnregisterState = CleanupStepState.COMPLETED
                }
            }

            // 7. Native lock release (safely retryable once step 6 COMPLETED; never if poisoned)
            if (lockReleaseState != CleanupStepState.COMPLETED) {
                if (effectiveLease == null) {
                    lockReleaseState = CleanupStepState.COMPLETED
                } else if (!poisonedDuringCleanup && !jobLockManager.isPoisoned(jobId)) {
                    try {
                        jobLockManager.release(effectiveLease)
                        lockReleaseState = CleanupStepState.COMPLETED
                    } catch (t: Throwable) {
                        lockReleaseState = CleanupStepState.RETRYABLE_FAILED
                        return@withLock CleanupOutcome.RetryableFailure(
                            "lock_release",
                            t.message ?: t.javaClass.simpleName,
                        ).also { cleanupOutcomeRef.set(it) }
                    }
                } else {
                    return@withLock CleanupOutcome.Poisoned(lastPoisonStep, lastPoisonReason)
                        .also { cleanupOutcomeRef.set(it) }
                }
            }

            cleanupCompleted.set(true)
            CleanupOutcome.Clean.also { cleanupOutcomeRef.set(it) }
        }
    }
}
