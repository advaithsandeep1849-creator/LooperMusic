package com.looper.music

import com.looper.music.flac.ActiveWorkerRegistry
import com.looper.music.flac.CancellationSignalRegistry
import com.looper.music.flac.CleanupRetryOwner
import com.looper.music.flac.JobFileExecutor
import com.looper.music.flac.JobLockManager
import io.flutter.app.FlutterApplication
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import java.util.UUID

class LooperApplication : FlutterApplication() {
    /**
     * Unique per OS-process instance. Generated once on process creation and
     * never persisted globally; a different ID in Isar proves the previous
     * OS process died and the kernel closed all of its file descriptors.
     */
    val processInstanceId: String = UUID.randomUUID().toString()

    /**
     * Process-lifetime scope for native filesystem operations so they complete
     * and release locks safely even if a FlutterEngine is destroyed mid-call.
     */
    val applicationScope: CoroutineScope =
        CoroutineScope(SupervisorJob() + Dispatchers.Default)

    val activeWorkerRegistry: ActiveWorkerRegistry = ActiveWorkerRegistry()
    val jobLockManager: JobLockManager = JobLockManager()
    val cancellationSignalRegistry: CancellationSignalRegistry = CancellationSignalRegistry()
    val jobFileExecutor: JobFileExecutor = JobFileExecutor(jobLockManager, applicationScope)
    val cleanupRetryOwner: CleanupRetryOwner = CleanupRetryOwner(applicationScope)

    override fun onCreate() {
        super.onCreate()
    }
}
