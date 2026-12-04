package com.looper.music.flac

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import java.io.File
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.text.Normalizer
import java.util.Locale

/**
 * Executes mutating FLAC filesystem operations natively on [applicationScope]
 * under [JobLockManager] so FlutterEngine destruction or lost MethodChannel
 * responses never leak locks or leave unlocked operations in flight.
 */
class JobFileExecutor(
    private val lockManager: JobLockManager,
    private val applicationScope: CoroutineScope,
) {
    enum class OpStatus {
        OK,
        BUSY,
        POISONED,
        ALREADY_EXISTS,
        INVALID_PATH,
        IO_ERROR,
    }

    data class FileOpResult(
        val status: OpStatus,
        val message: String? = null,
    )

    fun isSafePartialPath(partialPath: String, expectedDownloadDir: String): Boolean {
        return try {
            val dirCanon = File(expectedDownloadDir).canonicalFile
            val fileCanon = File(partialPath).canonicalFile
            val parent = fileCanon.parentFile ?: return false
            parent == dirCanon && fileCanon.name.endsWith(".partial")
        } catch (_: Throwable) {
            false
        }
    }

    suspend fun deletePartialIfSafe(
        jobId: String,
        partialPath: String,
        expectedDownloadDir: String,
        token: String,
        alreadyLocked: Boolean,
    ): FileOpResult {
        if (!isSafePartialPath(partialPath, expectedDownloadDir)) {
            return FileOpResult(OpStatus.INVALID_PATH, "Unsafe partial path")
        }
        val canonPartial = File(partialPath).canonicalPath
        if (lockManager.isPoisoned(jobId) || lockManager.isPathPoisoned(canonPartial)) {
            return FileOpResult(OpStatus.POISONED, "Lock is poisoned")
        }

        return applicationScope.async(Dispatchers.IO) {
            var lease: JobLockManager.JobAndPathLease? = null
            try {
                if (!alreadyLocked) {
                    lease = lockManager.tryAcquireJobAndPath(jobId, canonPartial, token)
                        ?: return@async FileOpResult(OpStatus.BUSY, "Job or path lock busy")
                }
                val target = File(canonPartial)
                if (!target.exists() || target.delete() || !target.exists()) {
                    FileOpResult(OpStatus.OK)
                } else {
                    FileOpResult(OpStatus.IO_ERROR, "Failed to delete $canonPartial")
                }
            } catch (t: Throwable) {
                FileOpResult(OpStatus.IO_ERROR, t.message ?: t.javaClass.simpleName)
            } finally {
                if (lease != null) {
                    lockManager.release(lease)
                }
            }
        }.await()
    }

    suspend fun deleteOrphanPartial(
        partialPath: String,
        expectedDownloadDir: String,
        token: String,
    ): FileOpResult {
        if (!isSafePartialPath(partialPath, expectedDownloadDir)) {
            return FileOpResult(OpStatus.INVALID_PATH, "Unsafe orphan partial path")
        }
        val canonPartial = File(partialPath).canonicalPath
        if (lockManager.isPathPoisoned(canonPartial)) {
            return FileOpResult(OpStatus.POISONED, "Partial path lock is poisoned")
        }

        return applicationScope.async(Dispatchers.IO) {
            val lease = lockManager.tryAcquirePath(canonPartial, token)
                ?: return@async FileOpResult(OpStatus.BUSY, "Partial path lock busy")
            try {
                val target = File(canonPartial)
                if (!target.exists() || target.delete() || !target.exists()) {
                    FileOpResult(OpStatus.OK)
                } else {
                    FileOpResult(OpStatus.IO_ERROR, "Failed to delete orphan $canonPartial")
                }
            } catch (t: Throwable) {
                FileOpResult(OpStatus.IO_ERROR, t.message ?: t.javaClass.simpleName)
            } finally {
                lockManager.releasePath(lease)
            }
        }.await()
    }

    /**
     * Moves [partialPath] to [destPath] without overwriting an existing file.
     * Distinguishes no-overwrite enforcement ([FileAlreadyExistsException]) from
     * cross-FUSE atomicity guarantees.
     */
    suspend fun renamePartialToFinalNoOverwrite(
        jobId: String,
        partialPath: String,
        destPath: String,
        destKey: String,
        expectedDownloadDir: String,
        token: String,
        alreadyLockedJobAndPath: Boolean,
    ): FileOpResult {
        if (!isSafePartialPath(partialPath, expectedDownloadDir)) {
            return FileOpResult(OpStatus.INVALID_PATH, "Unsafe partial path")
        }
        val canonPartial = File(partialPath).canonicalPath
        if (lockManager.isPoisoned(jobId) || lockManager.isPathPoisoned(canonPartial)) {
            return FileOpResult(OpStatus.POISONED, "Lock is poisoned")
        }

        return applicationScope.async(Dispatchers.IO) {
            var jpLease: JobLockManager.JobAndPathLease? = null
            var dLease: JobLockManager.DestLease? = null
            try {
                if (!alreadyLockedJobAndPath) {
                    jpLease = lockManager.tryAcquireJobAndPath(jobId, canonPartial, token)
                        ?: return@async FileOpResult(OpStatus.BUSY, "Job or path lock busy")
                }
                dLease = lockManager.tryAcquireDest(destKey, token)
                    ?: return@async FileOpResult(OpStatus.BUSY, "Destination lock busy")

                val srcFile = File(canonPartial)
                val dstFile = File(destPath)
                dstFile.parentFile?.mkdirs()

                // Conservative case/NFC check across existing directory entries.
                val parent = dstFile.parentFile
                if (parent != null && hasConservativeBasenameCollision(parent, dstFile.name)) {
                    return@async FileOpResult(
                        OpStatus.ALREADY_EXISTS,
                        "Destination basename collision detected",
                    )
                }

                Files.move(srcFile.toPath(), dstFile.toPath())
                FileOpResult(OpStatus.OK)
            } catch (_: FileAlreadyExistsException) {
                FileOpResult(OpStatus.ALREADY_EXISTS, "Destination already exists")
            } catch (t: Throwable) {
                FileOpResult(OpStatus.IO_ERROR, t.message ?: t.javaClass.simpleName)
            } finally {
                if (dLease != null) lockManager.releaseDest(dLease)
                if (jpLease != null) lockManager.release(jpLease)
            }
        }.await()
    }

    fun hasConservativeBasenameCollision(parentDir: File, targetBasename: String): Boolean {
        val normalizedTarget = Normalizer.normalize(targetBasename, Normalizer.Form.NFC)
            .lowercase(Locale.ROOT)
        val entries = parentDir.list() ?: return false
        for (entry in entries) {
            val normalizedEntry = Normalizer.normalize(entry, Normalizer.Form.NFC)
                .lowercase(Locale.ROOT)
            if (normalizedEntry == normalizedTarget) {
                return true
            }
        }
        return false
    }
}
