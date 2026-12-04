package com.looper.music

import android.content.Context
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.Data
import androidx.work.WorkerParameters
import dev.isar.isar_flutter_libs.IsarFlutterLibsPlugin
import com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Minimal Stage 5D.2a Proof-of-Concept CoroutineWorker that boots a headless
 * FlutterEngine using applicationContext, registers only the minimal plugins
 * needed for Isar/storage, executes `flacBackgroundPocMain`, and shuts down
 * the engine cleanly without an Activity.
 */
class FlacPocWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    companion object {
        const val KEY_JOB_ID = "jobId"
        const val KEY_ISAR_OK = "isarInitialized"
        const val KEY_METADATA_GOD_OK = "metadataGodInitialized"
        const val KEY_JOB_FOUND = "jobFound"
        const val KEY_REUSED_ISAR = "reusedExistingIsar"
        const val KEY_ERROR = "error"
        private const val CHANNEL = "com.looper.music/flac_poc"
        private const val TAG = "FlacPocWorker"
    }

    override suspend fun doWork(): Result {
        val jobId = inputData.getString(KEY_JOB_ID) ?: ""
        var engine: FlutterEngine? = null

        return try {
            engine = withContext(Dispatchers.Main) {
                val created = FlutterEngine(applicationContext)
                // Selective plugin registration only — avoid Activity-dependent
                // plugins (mpv_audio_kit, webview_flutter, file_picker, etc.).
                created.plugins.add(IsarFlutterLibsPlugin())
                created.plugins.add(FlutterSecureStoragePlugin())

                val loader = FlutterInjector.instance().flutterLoader()
                if (!loader.initialized()) {
                    loader.startInitialization(applicationContext)
                    loader.ensureInitializationComplete(applicationContext, null)
                }

                val entrypoint = DartExecutor.DartEntrypoint(
                    loader.findAppBundlePath(),
                    "flacBackgroundPocMain",
                )
                created.dartExecutor.executeDartEntrypoint(entrypoint)
                created
            }

            val resultMap = withTimeout(30_000L) {
                invokePoc(engine, jobId)
            }

            val output = Data.Builder()
                .putBoolean(KEY_ISAR_OK, resultMap[KEY_ISAR_OK] as? Boolean ?: false)
                .putBoolean(
                    KEY_METADATA_GOD_OK,
                    resultMap[KEY_METADATA_GOD_OK] as? Boolean ?: false,
                )
                .putBoolean(KEY_JOB_FOUND, resultMap[KEY_JOB_FOUND] as? Boolean ?: false)
                .putBoolean(KEY_REUSED_ISAR, resultMap[KEY_REUSED_ISAR] as? Boolean ?: false)
                .build()

            Log.i(TAG, "Headless POC succeeded: $resultMap")
            Result.success(output)
        } catch (t: Throwable) {
            Log.e(TAG, "Headless POC failed", t)
            Result.failure(
                Data.Builder()
                    .putString(KEY_ERROR, t.message ?: t.javaClass.simpleName)
                    .build(),
            )
        } finally {
            val activeEngine = engine
            if (activeEngine != null) {
                withContext(Dispatchers.Main) {
                    activeEngine.destroy()
                }
            }
        }
    }

    private suspend fun invokePoc(
        engine: FlutterEngine,
        jobId: String,
    ): Map<*, *> = withContext(Dispatchers.Main) {
        suspendCancellableCoroutine { cont ->
            val channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL)
            channel.invokeMethod(
                "runPoc",
                mapOf("jobId" to jobId),
                object : MethodChannel.Result {
                    override fun success(result: Any?) {
                        val map = result as? Map<*, *> ?: emptyMap<Any?, Any?>()
                        if (cont.isActive) cont.resume(map)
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
                                IllegalStateException("runPoc not implemented in Dart"),
                            )
                        }
                    }
                },
            )
        }
    }
}
