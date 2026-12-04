package com.looper.music.flac

import kotlinx.coroutines.sync.Mutex
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

class PoisonedLockException(message: String) : IllegalStateException(message)

/**
 * Coroutine-aware per-job, per-partial-path, and per-destination locking.
 *
 * Enforces the global lock order:
 *   1. jobMutex(jobId)
 *   2. pathMutex(canonicalPartialPath)
 *   3. destMutex(canonicalDestKey)  [at most one held at a time]
 *
 * Poisoned entries remain locked for the remainder of the OS process lifetime
 * and are never unlocked or stolen on a timeout.
 */
class JobLockManager {
    class LockEntry {
        val mutex: Mutex = Mutex()
        val holderToken: AtomicReference<String?> = AtomicReference(null)
        val poisoned: AtomicBoolean = AtomicBoolean(false)
    }

    data class JobAndPathLease(
        val jobId: String,
        val partialPath: String?,
        val token: String,
        val jobEntry: LockEntry,
        val pathEntry: LockEntry?,
    )

    data class PathLease(
        val partialPath: String,
        val token: String,
        val pathEntry: LockEntry,
    )

    data class DestLease(
        val destKey: String,
        val token: String,
        val destEntry: LockEntry,
    )

    private val jobLocks = ConcurrentHashMap<String, LockEntry>()
    private val pathLocks = ConcurrentHashMap<String, LockEntry>()
    private val destLocks = ConcurrentHashMap<String, LockEntry>()

    private fun jobEntryFor(jobId: String): LockEntry =
        jobLocks.computeIfAbsent(jobId) { LockEntry() }

    private fun pathEntryFor(partialPath: String): LockEntry =
        pathLocks.computeIfAbsent(partialPath) { LockEntry() }

    private fun destEntryFor(destKey: String): LockEntry =
        destLocks.computeIfAbsent(destKey) { LockEntry() }

    fun isPoisoned(jobId: String): Boolean =
        jobLocks[jobId]?.poisoned?.get() == true

    fun isPathPoisoned(partialPath: String?): Boolean {
        if (partialPath.isNullOrEmpty()) return false
        return pathLocks[partialPath]?.poisoned?.get() == true
    }

    fun isJobLocked(jobId: String): Boolean =
        jobLocks[jobId]?.mutex?.isLocked == true

    suspend fun acquireJobAndPath(
        jobId: String,
        partialPath: String?,
        token: String,
    ): JobAndPathLease {
        if (isPoisoned(jobId) || isPathPoisoned(partialPath)) {
            throw PoisonedLockException("Job or partial path lock is poisoned for $jobId")
        }
        val jEntry = jobEntryFor(jobId)
        jEntry.mutex.lock()
        if (jEntry.poisoned.get()) {
            jEntry.mutex.unlock()
            throw PoisonedLockException("Job lock became poisoned while waiting: $jobId")
        }
        jEntry.holderToken.set(token)

        if (partialPath.isNullOrEmpty()) {
            return JobAndPathLease(jobId, null, token, jEntry, null)
        }

        val pEntry = pathEntryFor(partialPath)
        try {
            pEntry.mutex.lock()
            if (pEntry.poisoned.get()) {
                pEntry.mutex.unlock()
                throw PoisonedLockException("Partial path lock is poisoned: $partialPath")
            }
            pEntry.holderToken.set(token)
        } catch (t: Throwable) {
            if (!jEntry.poisoned.get() && jEntry.holderToken.compareAndSet(token, null)) {
                jEntry.mutex.unlock()
            }
            throw t
        }
        return JobAndPathLease(jobId, partialPath, token, jEntry, pEntry)
    }

    fun tryAcquireJobAndPath(
        jobId: String,
        partialPath: String?,
        token: String,
    ): JobAndPathLease? {
        if (isPoisoned(jobId) || isPathPoisoned(partialPath)) return null
        val jEntry = jobEntryFor(jobId)
        if (!jEntry.mutex.tryLock()) return null
        if (jEntry.poisoned.get()) {
            jEntry.mutex.unlock()
            return null
        }
        jEntry.holderToken.set(token)

        if (partialPath.isNullOrEmpty()) {
            return JobAndPathLease(jobId, null, token, jEntry, null)
        }

        val pEntry = pathEntryFor(partialPath)
        if (!pEntry.mutex.tryLock()) {
            if (jEntry.holderToken.compareAndSet(token, null)) {
                jEntry.mutex.unlock()
            }
            return null
        }
        if (pEntry.poisoned.get()) {
            pEntry.mutex.unlock()
            if (jEntry.holderToken.compareAndSet(token, null)) {
                jEntry.mutex.unlock()
            }
            return null
        }
        pEntry.holderToken.set(token)
        return JobAndPathLease(jobId, partialPath, token, jEntry, pEntry)
    }

    fun tryAcquirePath(partialPath: String, token: String): PathLease? {
        if (isPathPoisoned(partialPath)) return null
        val pEntry = pathEntryFor(partialPath)
        if (!pEntry.mutex.tryLock()) return null
        if (pEntry.poisoned.get()) {
            pEntry.mutex.unlock()
            return null
        }
        pEntry.holderToken.set(token)
        return PathLease(partialPath, token, pEntry)
    }

    suspend fun acquireDest(destKey: String, token: String): DestLease {
        val dEntry = destEntryFor(destKey)
        dEntry.mutex.lock()
        dEntry.holderToken.set(token)
        return DestLease(destKey, token, dEntry)
    }

    fun tryAcquireDest(destKey: String, token: String): DestLease? {
        val dEntry = destEntryFor(destKey)
        if (!dEntry.mutex.tryLock()) return null
        dEntry.holderToken.set(token)
        return DestLease(destKey, token, dEntry)
    }

    fun release(lease: JobAndPathLease) {
        val pEntry = lease.pathEntry
        if (pEntry != null && !pEntry.poisoned.get()) {
            if (pEntry.holderToken.compareAndSet(lease.token, null)) {
                pEntry.mutex.unlock()
            }
        }
        if (!lease.jobEntry.poisoned.get()) {
            if (lease.jobEntry.holderToken.compareAndSet(lease.token, null)) {
                lease.jobEntry.mutex.unlock()
            }
        }
    }

    fun releasePath(lease: PathLease) {
        if (!lease.pathEntry.poisoned.get()) {
            if (lease.pathEntry.holderToken.compareAndSet(lease.token, null)) {
                lease.pathEntry.mutex.unlock()
            }
        }
    }

    fun releaseDest(lease: DestLease) {
        if (lease.destEntry.holderToken.compareAndSet(lease.token, null)) {
            lease.destEntry.mutex.unlock()
        }
    }

    /**
     * Permanently poisons the job and partial-path locks for the remainder of
     * the current OS process lifetime when quiescence/close cannot be confirmed.
     */
    fun markPoisoned(jobId: String, partialPath: String?) {
        jobEntryFor(jobId).poisoned.set(true)
        if (!partialPath.isNullOrEmpty()) {
            pathEntryFor(partialPath).poisoned.set(true)
        }
    }
}
