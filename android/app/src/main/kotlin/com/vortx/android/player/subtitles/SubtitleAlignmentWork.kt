package com.vortx.android.player.subtitles

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.util.UUID

/** One bounded CPU query at a time across both Android engines. No owner monitor crosses this work. */
internal object SubtitleAlignmentWork {
    /** The whole attempt's wall clock (design 5.2): waiting for the lane counts against it too. */
    const val DEFAULT_BUDGET_MS = SubtitleTimingContract.ATTEMPT_BUDGET_S * 1000
    private val queryLane = Mutex()
    // The native call blocks and cannot be interrupted. It runs outside the caller's job so the caller's
    // wait is bounded by the budget; a late answer is dropped, and the lane stays held until the call ends.
    private val worker = CoroutineScope(SupervisorJob() + Dispatchers.Default)

    suspend fun align(
        bytes: ByteArray,
        reference: List<SubtitleReferenceQuery.Timing>,
        referenceLanguage: String? = null,
        referenceForced: Boolean? = null,
        budgetMs: Long = DEFAULT_BUDGET_MS,
        query: (ByteArray, List<SubtitleReferenceQuery.Timing>) -> ReferenceOutcome = { file, rows ->
            SubtitleReferenceQuery.align(file, rows, UUID.randomUUID().toString(), referenceLanguage, referenceForced)
        },
    ): ReferenceOutcome {
        if (budgetMs <= 0) return ReferenceOutcome.EngineUnavailable
        val work = worker.async {
            queryLane.withLock {
                currentCoroutineContext().ensureActive()
                try {
                    query(bytes, reference)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    ReferenceOutcome.EngineUnavailable
                } catch (_: LinkageError) {
                    ReferenceOutcome.EngineUnavailable
                }
            }
        }
        try {
            val outcome = withTimeoutOrNull(budgetMs) { work.await() } ?: return ReferenceOutcome.EngineUnavailable
            currentCoroutineContext().ensureActive()
            return outcome
        } finally {
            // Expired or abandoned: whatever the engine says later is never read.
            if (!work.isCompleted) work.cancel()
        }
    }
}

/**
 * Immutable owned copy used by the raw fallback and the alignment query. Reading an arbitrary cache
 * path again after I/O would not bind the native visible primary to the bytes that were scored.
 * The host retains this exact file through the player lifetime and deletes only its own files.
 */
internal class SubtitleAlignmentFile private constructor(val file: File, bytes: ByteArray) {
    private val ownedBytes = bytes.copyOf()
    val bytes: ByteArray get() = ownedBytes.copyOf()
    companion object {
        const val MAX_BYTES = 1024 * 1024

        fun freeze(input: InputStream, cacheDirectory: File): SubtitleAlignmentFile? {
            val bytes = readBounded(input) ?: return null
            if (bytes.isEmpty()) return null
            val target = File.createTempFile("vortx-sub-align-", ".srt", cacheDirectory)
            var complete = false
            try {
                FileOutputStream(target).use { output -> output.write(bytes) }
                if (!target.setReadOnly()) return null
                complete = true
                return SubtitleAlignmentFile(target, bytes)
            } finally {
                if (!complete) target.delete()
            }
        }

        /** Read at most [maxBytes]+1. Never trust a remote/file length as a body-size certificate. */
        fun readBounded(input: InputStream, maxBytes: Int = MAX_BYTES): ByteArray? {
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(16 * 1024)
            var remaining = maxBytes + 1
            while (remaining > 0) {
                val count = input.read(buffer, 0, minOf(buffer.size, remaining))
                if (count < 0) break
                if (count == 0) return null
                output.write(buffer, 0, count)
                remaining -= count
            }
            return output.toByteArray().takeIf { it.size <= maxBytes }
        }
    }
}
