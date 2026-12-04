package com.looper.music.flac

import androidx.work.WorkManager
import com.looper.music.LooperApplication
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Exposes Step 1 native runtime state, locks, cancellation signals, and safe
 * filesystem operations over MethodChannel to both UI and worker engines.
 */
class FlacRuntimeBridge(
    private val app: LooperApplication,
) {
    private val recoveryLeases = ConcurrentHashMap<String, JobLockManager.JobAndPathLease>()
    companion object {
        const val CHANNEL = "com.looper.music/flac_runtime"
    }

    fun attach(messenger: BinaryMessenger): MethodChannel {
        val channel = MethodChannel(messenger, CHANNEL)
        channel.setMethodCallHandler(::onMethodCall)
        return channel
    }

    private fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getProcessInstanceId" -> {
                result.success(app.processInstanceId)
            }

            "isWorkerLive" -> {
                val workerId = call.argument<String>("workerId")
                result.success(app.activeWorkerRegistry.isLive(workerId))
            }

            "isWorkerLiveForJob" -> {
                val jobId = call.argument<String>("jobId")
                result.success(app.activeWorkerRegistry.isLiveForJob(jobId))
            }

            "isJobPoisoned" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val partialPath = call.argument<String>("partialPath")
                result.success(
                    app.jobLockManager.isPoisoned(jobId) ||
                        app.jobLockManager.isPathPoisoned(partialPath),
                )
            }

            "tryAcquireJobLock" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val partialPath = call.argument<String>("partialPath")
                if (jobId.isEmpty() || app.activeWorkerRegistry.isLiveForJob(jobId)) {
                    result.success(false)
                } else {
                    val lease = app.jobLockManager.tryAcquireJobAndPath(
                        jobId = jobId,
                        partialPath = partialPath,
                        token = "ui-recovery",
                    )
                    if (lease != null) {
                        recoveryLeases[jobId] = lease
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
            }

            "releaseJobLock" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val lease = recoveryLeases.remove(jobId)
                if (lease != null) {
                    app.jobLockManager.release(lease)
                }
                result.success(true)
            }

            "signalCancellation" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val workerId = call.argument<String>("workerId") ?: ""
                val cancelEpoch = call.argument<Int>("cancelEpoch")
                app.cancellationSignalRegistry.signalCancelled(jobId, workerId, cancelEpoch)
                result.success(true)
            }

            "updateClaimEpoch" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val workerId = call.argument<String>("workerId") ?: ""
                val claimEpoch = call.argument<Int>("claimEpoch") ?: -1
                result.success(
                    app.cancellationSignalRegistry.updateClaimEpoch(jobId, workerId, claimEpoch),
                )
            }

            "isCancellationSignalled" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val workerId = call.argument<String>("workerId") ?: ""
                result.success(app.cancellationSignalRegistry.isCancelled(jobId, workerId))
            }

            "acknowledgeQuiescence" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val workerId = call.argument<String>("workerId") ?: ""
                val claimEpoch = call.argument<Int>("claimEpoch") ?: -1
                val cancelEpoch = call.argument<Int>("cancelEpoch") ?: -1
                val sinkClosed = call.argument<Boolean>("sinkClosed") ?: false
                val accepted = app.cancellationSignalRegistry.acknowledgeQuiescence(
                    jobId = jobId,
                    workerId = workerId,
                    claimEpoch = claimEpoch,
                    cancelEpoch = cancelEpoch,
                    sinkClosed = sinkClosed,
                )
                result.success(accepted)
            }

            "deletePartialIfSafe" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val partialPath = call.argument<String>("partialPath") ?: ""
                val downloadDir = call.argument<String>("downloadDir") ?: ""
                val token = call.argument<String>("token") ?: "ui:${UUID.randomUUID()}"
                val alreadyLocked = call.argument<Boolean>("alreadyLocked") ?: false
                replyFileOp(result) {
                    app.jobFileExecutor.deletePartialIfSafe(
                        jobId = jobId,
                        partialPath = partialPath,
                        expectedDownloadDir = downloadDir,
                        token = token,
                        alreadyLocked = alreadyLocked,
                    )
                }
            }

            "deleteOrphanPartial" -> {
                val partialPath = call.argument<String>("partialPath") ?: ""
                val downloadDir = call.argument<String>("downloadDir") ?: ""
                val token = call.argument<String>("token") ?: "orphan:${UUID.randomUUID()}"
                replyFileOp(result) {
                    app.jobFileExecutor.deleteOrphanPartial(
                        partialPath = partialPath,
                        expectedDownloadDir = downloadDir,
                        token = token,
                    )
                }
            }

            "renamePartialToFinalNoOverwrite" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val partialPath = call.argument<String>("partialPath") ?: ""
                val destPath = call.argument<String>("destPath") ?: ""
                val destKey = call.argument<String>("destKey") ?: ""
                val downloadDir = call.argument<String>("downloadDir") ?: ""
                val token = call.argument<String>("token") ?: "ui:${UUID.randomUUID()}"
                val alreadyLocked = call.argument<Boolean>("alreadyLocked") ?: false
                replyFileOp(result) {
                    app.jobFileExecutor.renamePartialToFinalNoOverwrite(
                        jobId = jobId,
                        partialPath = partialPath,
                        destPath = destPath,
                        destKey = destKey,
                        expectedDownloadDir = downloadDir,
                        token = token,
                        alreadyLockedJobAndPath = alreadyLocked,
                    )
                }
            }

            "checkDestExistsConservative" -> {
                val destDir = call.argument<String>("destDir") ?: ""
                val targetBasename = call.argument<String>("targetBasename") ?: ""
                val exists = app.jobFileExecutor.hasConservativeBasenameCollision(
                    File(destDir),
                    targetBasename,
                )
                result.success(exists)
            }

            "enqueueFlacWork" -> {
                val jobId = call.argument<String>("jobId")
                val initialDelayMs = (call.argument<Number>("initialDelayMs")?.toLong() ?: 0L)
                    .coerceAtLeast(0L)
                val replaceExisting = call.argument<Boolean>("replaceExisting") ?: false
                if (!FlacWorkerCoordinator.isValidJobId(jobId)) {
                    result.success(false)
                } else {
                    FlacDownloadWorker.enqueue(
                        context = app,
                        jobId = jobId!!,
                        initialDelayMs = initialDelayMs,
                        replaceExisting = replaceExisting,
                    )
                    result.success(true)
                }
            }

            "cancelFlacWork" -> {
                val jobId = call.argument<String>("jobId")
                if (!FlacWorkerCoordinator.isValidJobId(jobId)) {
                    result.success(false)
                } else {
                    val liveWorkerId = app.activeWorkerRegistry.activeWorkerIdForJob(jobId)
                    if (!liveWorkerId.isNullOrBlank()) {
                        app.cancellationSignalRegistry.signalCancelled(jobId!!, liveWorkerId)
                    }
                    WorkManager.getInstance(app)
                        .cancelUniqueWork(FlacDownloadWorker.uniqueWorkName(jobId!!))
                    result.success(true)
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun replyFileOp(
        result: MethodChannel.Result,
        block: suspend () -> JobFileExecutor.FileOpResult,
    ) {
        app.applicationScope.launch {
            val payload = try {
                val opRes = block()
                mapOf(
                    "status" to opRes.status.name,
                    "message" to opRes.message,
                )
            } catch (t: Throwable) {
                mapOf(
                    "status" to JobFileExecutor.OpStatus.IO_ERROR.name,
                    "message" to (t.message ?: t.javaClass.simpleName),
                )
            }
            withContext(Dispatchers.Main) {
                result.success(payload)
            }
        }
    }
}
