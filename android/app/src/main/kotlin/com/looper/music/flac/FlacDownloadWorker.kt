package com.looper.music.flac

import android.content.Context
import android.util.Log
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin
import com.looper.music.LooperApplication
import dev.isar.isar_flutter_libs.IsarFlutterLibsPlugin
import com.github.dart_lang.jni.JniPlugin
import com.github.dart_lang.jni_flutter.JniFlutterPlugin
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Step 3.2 Production WorkManager worker for FLAC background downloads.
 *
 * Sole Android execution owner for FLAC jobs. Enforces single-process
 * ownership, native per-job locking, selective-plugin headless [FlutterEngine]
 * execution (`flacBackgroundMain`), lightweight [onStopped] signalling, and
 * bounded NonCancellable cleanup.
 */
class FlacDownloadWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    companion object {
        const val KEY_JOB_ID = "jobId"
        const val KEY_ERROR = "error"
        const val KEY_PLACEHOLDER = "placeholderOnly"
        const val KEY_EXECUTION_RESULT = "executionResult"
        const val KEY_CLEANUP_POISONED = "cleanupPoisoned"
        const val KEY_CLEANUP_RETRYABLE = "cleanupRetryable"
        const val KEY_CLEANUP_FAILED_STEP = "cleanupFailedStep"
        private const val WORKER_CHANNEL = "com.looper.music/flac_worker"
        private const val ENTRYPOINT = "flacBackgroundMain"
        private const val TAG = "FlacDownloadWorker"

        fun uniqueWorkName(jobId: String): String =
            FlacWorkerCoordinator.uniqueWorkName(jobId)

        fun enqueue(
            context: Context,
            jobId: String,
            initialDelayMs: Long = 0L,
            replaceExisting: Boolean = false,
        ) {
            val builder = OneTimeWorkRequestBuilder<FlacDownloadWorker>()
                .setInputData(Data.Builder().putString(KEY_JOB_ID, jobId).build())
                .setConstraints(
                    Constraints.Builder()
                        .setRequiredNetworkType(NetworkType.CONNECTED)
                        .build(),
                )
            if (initialDelayMs > 0L) {
                builder.setInitialDelay(initialDelayMs, TimeUnit.MILLISECONDS)
            }
            val policy = if (replaceExisting) {
                ExistingWorkPolicy.REPLACE
            } else {
                ExistingWorkPolicy.KEEP
            }

            WorkManager.getInstance(context).enqueueUniqueWork(
                uniqueWorkName(jobId),
                policy,
                builder.build(),
            )
        }

        /**
         * Maps separated execution and cleanup outcomes to a WorkManager [Result].
         *
         * - Never returns [Result.success] if required cleanup failed.
         * - Never returns [Result.retry] when the job lock is permanently poisoned.
         * - Preserves the original execution result/exception for diagnostics.
         */
        fun toWorkResult(outcome: FlacWorkerCoordinator.CoordinatorOutcome): Result {
            val executionSummary = when (val exec = outcome.executionResult) {
                is FlacWorkerCoordinator.ExecutionResult.Success -> "success"
                is FlacWorkerCoordinator.ExecutionResult.Cancelled -> "cancelled"
                is FlacWorkerCoordinator.ExecutionResult.Failure ->
                    "failure:${exec.cause?.javaClass?.simpleName ?: "error"}:${exec.reason}"
            }

            return when (val cleanup = outcome.cleanupOutcome) {
                is FlacWorkerCoordinator.CleanupOutcome.Poisoned -> Result.failure(
                    Data.Builder()
                        .putString(KEY_ERROR, "Poisoned cleanup at ${cleanup.failedStep}: ${cleanup.reason}")
                        .putBoolean(KEY_CLEANUP_POISONED, true)
                        .putString(KEY_CLEANUP_FAILED_STEP, cleanup.failedStep)
                        .putString(KEY_EXECUTION_RESULT, executionSummary)
                        .build(),
                )
                is FlacWorkerCoordinator.CleanupOutcome.RetryableFailure -> Result.failure(
                    Data.Builder()
                        .putString(KEY_ERROR, "Cleanup failed at ${cleanup.failedStep}: ${cleanup.reason}")
                        .putBoolean(KEY_CLEANUP_RETRYABLE, true)
                        .putString(KEY_CLEANUP_FAILED_STEP, cleanup.failedStep)
                        .putString(KEY_EXECUTION_RESULT, executionSummary)
                        .build(),
                )
                is FlacWorkerCoordinator.CleanupOutcome.Clean -> when (val exec = outcome.executionResult) {
                    is FlacWorkerCoordinator.ExecutionResult.Success -> Result.success(
                        Data.Builder()
                            .putBoolean(KEY_PLACEHOLDER, exec.placeholderOnly)
                            .build(),
                    )
                    is FlacWorkerCoordinator.ExecutionResult.Cancelled -> {
                        // WorkManager ignores return values once stopped; never delete .partial here.
                        Result.success()
                    }
                    is FlacWorkerCoordinator.ExecutionResult.Failure -> Result.failure(
                        Data.Builder()
                            .putString(KEY_ERROR, exec.reason)
                            .putString(KEY_EXECUTION_RESULT, executionSummary)
                            .build(),
                    )
                }
            }
        }
    }

    @Volatile
    private var coordinator: FlacWorkerCoordinator? = null

    override suspend fun doWork(): Result {
        val app = applicationContext as? LooperApplication
            ?: return Result.failure(
                Data.Builder()
                    .putString(KEY_ERROR, "Application is not LooperApplication")
                    .build(),
            )

        val jobId = inputData.getString(KEY_JOB_ID)
        val workerId = id.toString()
        val activeCoordinator = FlacWorkerCoordinator(
            processInstanceId = app.processInstanceId,
            activeWorkerRegistry = app.activeWorkerRegistry,
            jobLockManager = app.jobLockManager,
            cancellationSignalRegistry = app.cancellationSignalRegistry,
            cleanupRetryOwner = app.cleanupRetryOwner,
        ).also { coordinator = it }

        if (isStopped) {
            // Never infer user cancellation merely from WorkManager's onStopped().
            activeCoordinator.onStopped(
                workerId = workerId,
                jobId = jobId,
                isUserCancelled = false,
            )
        }

        val headlessDelegate = HeadlessFlacExecutionDelegate(
            app = app,
            coordinator = activeCoordinator,
        )

        val outcome = activeCoordinator.executeDetailed(
            rawJobId = jobId,
            workerId = workerId,
            delegate = headlessDelegate,
            transferActiveProvider = { headlessDelegate.isTransferActive() },
        )
        return toWorkResult(outcome)
    }

    private class HeadlessFlacExecutionDelegate(
        private val app: LooperApplication,
        private val coordinator: FlacWorkerCoordinator,
    ) : FlacWorkerCoordinator.ExecutionDelegate {
        @Volatile
        private var engine: FlutterEngine? = null

        @Volatile
        private var currentJobId: String? = null

        @Volatile
        private var currentWorkerId: String? = null

        private val transferStarted = AtomicBoolean(false)
        private val completedCleanly = AtomicBoolean(false)

        fun isTransferActive(): Boolean = transferStarted.get() && !completedCleanly.get()

        override suspend fun runBody(
            jobId: String,
            workerId: String,
            processInstanceId: String,
        ): FlacWorkerCoordinator.ExecutionResult {
            currentJobId = jobId
            currentWorkerId = workerId
            transferStarted.set(true)
            val dartReady = CompletableDeferred<Unit>()

            val createdEngine = withContext(Dispatchers.Main) {
                val created = FlutterEngine(app.applicationContext)
                // Selective plugin registration only — avoid Activity-dependent
                // plugins (mpv_audio_kit, webview_flutter, file_picker, etc.).
                if (!created.plugins.has(IsarFlutterLibsPlugin::class.java)) {
                    created.plugins.add(IsarFlutterLibsPlugin())
                }
                if (!created.plugins.has(FlutterSecureStoragePlugin::class.java)) {
                    created.plugins.add(FlutterSecureStoragePlugin())
                }
                if (!created.plugins.has(JniPlugin::class.java)) {
                    created.plugins.add(JniPlugin())
                }
                if (!created.plugins.has(JniFlutterPlugin::class.java)) {
                    created.plugins.add(JniFlutterPlugin())
                }

                FlacRuntimeBridge(app).attach(created.dartExecutor.binaryMessenger)
                MethodChannel(created.dartExecutor.binaryMessenger, WORKER_CHANNEL)
                    .setMethodCallHandler { call, result ->
                        if (call.method == "workerReady") {
                            dartReady.complete(Unit)
                            result.success(true)
                        } else {
                            result.notImplemented()
                        }
                    }

                val loader = FlutterInjector.instance().flutterLoader()
                if (!loader.initialized()) {
                    loader.startInitialization(app.applicationContext)
                    loader.ensureInitializationComplete(app.applicationContext, null)
                }

                val entrypoint = DartExecutor.DartEntrypoint(
                    loader.findAppBundlePath(),
                    "package:looper_player/features/online/data/flac_background_worker.dart",
                    ENTRYPOINT,
                )
                created.dartExecutor.executeDartEntrypoint(entrypoint)
                created
            }
            engine = createdEngine

            val response = try {
                withTimeout(15_000L) {
                    dartReady.await()
                }

                invokeWorkerMethod(
                    engine = createdEngine,
                    method = "executeJob",
                    args = mapOf(
                        "jobId" to jobId,
                        "workerId" to workerId,
                        "processInstanceId" to processInstanceId,
                    ),
                ) as? Map<*, *> ?: emptyMap<Any?, Any?>()
            } catch (e: CancellationException) {
                coordinator.onStopped(
                    workerId = workerId,
                    jobId = jobId,
                    isUserCancelled = false,
                )
                throw e
            }

            return when (response["status"] as? String) {
                "success", "retry_handoff" -> {
                    completedCleanly.set(true)
                    FlacWorkerCoordinator.ExecutionResult.Success(placeholderOnly = false)
                }
                "cancelled" -> FlacWorkerCoordinator.ExecutionResult.Cancelled
                "claim_rejected" -> {
                    completedCleanly.set(true)
                    if (coordinator.lastStopKind != FlacWorkerCoordinator.StopKind.NONE) {
                        FlacWorkerCoordinator.ExecutionResult.Cancelled
                    } else {
                        val reason = response["reason"] as? String ?: "Job not runnable or claim rejected"
                        FlacWorkerCoordinator.ExecutionResult.Failure(reason)
                    }
                }
                else -> {
                    completedCleanly.set(true)
                    val reason = response["reason"] as? String ?: "Headless Dart execution failed"
                    FlacWorkerCoordinator.ExecutionResult.Failure(reason)
                }
            }
        }

        override suspend fun awaitQuiescence(jobId: String, workerId: String): Boolean {
            if (!transferStarted.get() || completedCleanly.get()) return true
            if (app.cancellationSignalRegistry.isQuiescenceConfirmed(jobId, workerId)) return true

            val activeEngine = engine ?: return false
            val ack = try {
                withTimeoutOrNull(4_500L) {
                    invokeWorkerMethod(
                        engine = activeEngine,
                        method = "awaitQuiescence",
                        args = mapOf(
                            "jobId" to jobId,
                            "workerId" to workerId,
                        ),
                    ) as? Boolean ?: false
                }
            } catch (_: Throwable) {
                false
            } ?: false

            return ack || app.cancellationSignalRegistry.isQuiescenceConfirmed(jobId, workerId)
        }

        override suspend fun shutdownHttpClient(): Boolean {
            if (!transferStarted.get() || completedCleanly.get()) return true
            val jobId = currentJobId ?: return true
            val workerId = currentWorkerId ?: return true
            return app.cancellationSignalRegistry.isQuiescenceConfirmed(jobId, workerId) ||
                coordinator.lastStopKind == FlacWorkerCoordinator.StopKind.NONE
        }

        override suspend fun flushAndCloseSink(): Boolean {
            if (!transferStarted.get() || completedCleanly.get()) return true
            val jobId = currentJobId ?: return true
            val workerId = currentWorkerId ?: return true
            return app.cancellationSignalRegistry.isQuiescenceConfirmed(jobId, workerId) ||
                coordinator.lastStopKind == FlacWorkerCoordinator.StopKind.NONE
        }

        override suspend fun destroyEngine() {
            val activeEngine = engine ?: return
            engine = null
            withContext(Dispatchers.Main) {
                try {
                    activeEngine.destroy()
                } catch (t: Throwable) {
                    Log.e(TAG, "Failed to destroy headless FlutterEngine", t)
                    throw t
                }
            }
        }

        private suspend fun invokeWorkerMethod(
            engine: FlutterEngine,
            method: String,
            args: Map<String, Any?>,
        ): Any? = withContext(Dispatchers.Main) {
            suspendCancellableCoroutine { cont ->
                val channel = MethodChannel(engine.dartExecutor.binaryMessenger, WORKER_CHANNEL)
                channel.invokeMethod(
                    method,
                    args,
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {
                            if (cont.isActive) cont.resume(result)
                        }

                        override fun error(
                            errorCode: String,
                            errorMessage: String?,
                            errorDetails: Any?,
                        ) {
                            if (cont.isActive) {
                                cont.resumeWithException(
                                    IllegalStateException("$errorCode: $errorMessage"),
                                )
                            }
                        }

                        override fun notImplemented() {
                            if (cont.isActive) {
                                cont.resumeWithException(
                                    IllegalStateException("$method not implemented in Dart"),
                                )
                            }
                        }
                    },
                )
            }
        }
    }
}
