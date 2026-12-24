package com.vortx.android.downloads

import android.content.ContextWrapper
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import java.io.ByteArrayInputStream
import java.io.EOFException
import java.io.File
import java.nio.file.Files
import java.net.HttpURLConnection
import java.net.ProtocolException
import java.net.URL
import java.net.SocketTimeoutException
import java.util.concurrent.CountDownLatch
import kotlin.concurrent.thread
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class DownloadTransferPolicyTest {
    private class Reply(private val code: Int, vararg fields: Pair<String, String>) :
        HttpURLConnection(URL("https://video.invalid/movie")) {
        private val response = fields.groupBy({ it.first }, { it.second })
        var closed = false
        var bytes = ByteArray(64) { it.toByte() }
        var streamClosed = false
        override fun getInputStream(): ByteArrayInputStream = object : ByteArrayInputStream(bytes) {
            override fun close() {
                streamClosed = true
                super.close()
            }
        }
        override fun connect() = error("Test unexpectedly connected")
        override fun disconnect() { closed = true }
        override fun usingProxy() = false
        override fun getResponseCode() = code
        override fun getResponseMessage() = "test"
        override fun getHeaderFields() = response
    }

    private val saved = "\"movie\""
    private fun open(vararg replies: Reply, total: Long = 0, access: () -> Unit = {}): ProgressiveDownloadHttp.Accepted {
        val requests = replies.iterator()
        return ProgressiveDownloadHttp.open(
            mapOf("Referer" to "view", "accept-encoding" to "gzip", "RANGE" to "bytes=1-", "If-Range" to "other"),
            6L, total, saved, access,
        ) { requests.next() }
    }

    @Test fun savedPrefixNeedsAnExactUnencodedSuffix() {
        val suffix = Reply(206, "ETag" to saved, "Content-Range" to "bytes 6-9/10",
            "content-encoding" to "Identity", "Content-Length" to "4")
        val accepted = open(suffix)
        assertEquals(DownloadTransferPolicy.ReconciledProgress(10, 6), accepted.progress)
        assertEquals(DownloadTransferPolicy.ContentRange(6, 9, 10), accepted.range)
        assertEquals("bytes=6-", suffix.getRequestProperty("Range"))
        assertEquals(saved, suffix.getRequestProperty("If-Range"))
        assertEquals("identity", suffix.getRequestProperty("Accept-Encoding"))
        assertEquals("view", suffix.getRequestProperty("Referer"))
        assertFalse(suffix.closed)
    }

    @Test fun unknownLengthExhaustionCanRestartOnceWithoutStaleHeadersOrProgress() {
        val spent = Reply(416, "Content-Range" to "bytes */6")
        val fresh = Reply(200, "Content-Length" to "9", "ETag" to "\"different\"")
        val result = open(spent, fresh)
        assertTrue(spent.closed)
        assertFalse(fresh.closed)
        assertNull(fresh.getRequestProperty("Range"))
        assertNull(fresh.getRequestProperty("If-Range"))
        assertEquals("identity", fresh.getRequestProperty("Accept-Encoding"))
        assertEquals("view", fresh.getRequestProperty("Referer"))
        assertEquals(DownloadTransferPolicy.ReconciledProgress(9, 0), result.progress)
        assertNull(result.range)
        assertEquals("\"different\"", result.eTag)
        val second = Reply(416)
        assertEquals(416, assertThrows(DownloadHttpStatusException::class.java) {
            open(Reply(416), second)
        }.statusCode)
        assertTrue(second.closed)
        assertThrows(DownloadHttpStatusException::class.java) { open(Reply(416), total = 10) }
        assertThrows(DownloadHttpStatusException::class.java) { open(Reply(403)) }
    }

    @Test fun ignoringRangeOrChangingTheFileAlwaysStartsFresh() {
        val ignored = Reply(200, "Content-Length" to "11")
        val full = open(ignored, total = 10)
        assertEquals(DownloadTransferPolicy.ReconciledProgress(11, 0), full.progress)
        assertNull(full.eTag)
        val old = Reply(206, "ETag" to "\"changed\"", "Content-Range" to "bytes 6-9/10")
        val first = Reply(206, "ETag" to "\"changed\"", "Content-Range" to "bytes 0-7/8")
        val result = open(old, first, total = 10)
        assertTrue(old.closed)
        assertNull(first.getRequestProperty("Range"))
        assertEquals(DownloadTransferPolicy.ReconciledProgress(8, 0), result.progress)
        assertEquals("\"changed\"", result.eTag)
        val noProof = Reply(200)
        val unproven = ProgressiveDownloadHttp.open(null, 10, 0, "W/\"video\"", {}) { noProof }
        assertNull(noProof.getRequestProperty("If-Range"))
        assertNull(noProof.getRequestProperty("Range"))
        assertEquals(DownloadTransferPolicy.ReconciledProgress(0, 0), unproven.progress)
    }

    @Test fun lateAccessLossClosesEvenAnOtherwiseValidFile() {
        val fresh = Reply(200, "Content-Length" to "12")
        var admitted = false
        assertThrows(IllegalStateException::class.java) {
            open(fresh) {
                check(!admitted)
                admitted = true
            }
        }
        assertTrue(fresh.closed)
    }

    @Test fun failedOrRevokedReplacementCannotBeUsedAsAResponse() {
        val changed = Reply(206, "ETag" to "\"changed\"", "Content-Range" to "bytes 6-9/10")
        val encoded = Reply(200, "Content-Encoding" to "gzip")
        assertThrows(ProtocolException::class.java) { open(changed, encoded) }
        assertTrue(changed.closed && encoded.closed)
        val expired = Reply(416)
        assertThrows(IllegalStateException::class.java) { open(expired) { check(!expired.closed) } }
        assertTrue(expired.closed)
    }

    @Test fun aReplacementWithGenericTypeChecksItsFirstBytesAndReplaysThemExactlyOnce() {
        for (document in listOf("<html>Sign in</html>", "\uFEFF #EXTM3U\n", "<?xml version=\"1.0\"?>")) {
            val response = Reply(200).also { it.bytes = document.toByteArray() }
            assertThrows(ProtocolException::class.java) { open(Reply(416), response) }
            assertTrue(response.closed && response.streamClosed)
        }
        val empty = Reply(200).also { it.bytes = byteArrayOf() }
        assertThrows(EOFException::class.java) { open(Reply(416), empty) }
        val short = Reply(200, "Content-Length" to "300").also { it.bytes = ByteArray(3) }
        assertThrows(EOFException::class.java) { open(short) }
        val binary = Reply(200, "Content-Type" to "application/octet-stream").also {
            it.bytes = ByteArray(10037) { n -> (n % 256).toByte() }
        }
        val file = open(Reply(416), binary)
        file.body().use { assertTrue(binary.bytes.contentEquals(it.readBytes())) }
    }

    @Test fun replacementMustNotAcceptAnErrorPageOrManifest() {
        for (type in listOf("text/HTML; charset=UTF-8", "multipart/byteranges; boundary=test",
            "application/json", "application/vnd.apple.mpegurl", "application/dash+xml")) {
            val body = Reply(200, "Content-Length" to "40", "Content-Type" to type)
            assertThrows(ProtocolException::class.java) { open(Reply(416), body) }
            assertTrue(body.closed)
        }
    }

    @Test fun theCheckedStreamIsClosedOnAccessLossAndAnAbandonedResponse() {
        val revoked = Reply(200)
        var attempts = 0
        assertThrows(IllegalStateException::class.java) { open(revoked) { check(++attempts < 3) } }
        assertTrue(revoked.closed && revoked.streamClosed)
        val abandoned = Reply(200)
        open(abandoned).close()
        assertTrue(abandoned.closed && abandoned.streamClosed)
    }

    @Test fun failedIndexCannotPublishTheNewRepresentationOrStartItsBody() {
        val row = DownloadRecord(id = "direct", contentId = "tt12345", videoId = "tt12345", type = "movie",
            name = "Film", remoteURL = "https://video.invalid/movie", localFilename = "direct.mp4",
            state = DownloadState.DOWNLOADING, transferGeneration = "matching", bytesDone = 6, bytesTotal = 10,
            representationETag = saved)
        @Suppress("UNCHECKED_CAST")
        val active = DownloadManager::class.java.getDeclaredField("activeGenerations").run {
            isAccessible = true
            get(DownloadManager) as MutableMap<String, String>
        }
        // The isolated index has no mounted directory, so a real disk commit is impossible.
        withPeerIndexRow(row) {
            check(row.id !in active)
            active[row.id] = "matching"
            try {
                var discarded = false
                assertEquals(DownloadTransferAdmission.REJECTED,
                    DownloadManager.detachProgressivePrefix(row.id, "retired", 6, 20) { discarded = true })
                assertThrows(DownloadWriteException::class.java) {
                    DownloadManager.detachProgressivePrefix(row.id, "matching", 6, 20) { discarded = true }
                }
                assertFalse(discarded)
                assertEquals(row, DownloadStore.record(row.id))
                assertNull(DownloadManager.handleTransferProgress(row.id, "stale", write = DownloadIndexWrite.VERIFIED) {
                    error("The retired worker cannot touch the record")
                })
                assertThrows(DownloadWriteException::class.java) {
                    DownloadManager.handleTransferProgress(row.id, "matching", write = DownloadIndexWrite.VERIFIED) {
                        it.copy(bytesDone = 0, bytesTotal = 20, representationETag = "\"different\"")
                    }
                }
                assertEquals(row, DownloadStore.record(row.id))
                assertEquals(7L, DownloadManager.handleTransferProgress(row.id, "matching", write = DownloadIndexWrite.MEMORY) {
                    it.copy(bytesDone = 7)
                }?.bytesDone)
            } finally {
                active.remove(row.id)
            }
        }
    }

    private fun withUnwritableTransfer(total: Long, test: (DownloadRecord, Map<String, String>) -> Unit) {
        val id = "6dd90f86-e481-4e0b-b302-87130ac4ccde"
        val row = DownloadRecord(id = id, contentId = "tt12345", videoId = "tt12345", type = "movie",
            name = "Film", remoteURL = "https://video.invalid/movie", localFilename = "$id.mp4",
            state = DownloadState.DOWNLOADING, transferGeneration = "matching", bytesDone = 6, bytesTotal = total,
            representationETag = saved)
        @Suppress("UNCHECKED_CAST")
        val active = DownloadManager::class.java.getDeclaredField("activeGenerations").run {
            isAccessible = true
            get(DownloadManager) as MutableMap<String, String>
        }
        withPeerIndexRow(row) {
            check(row.id !in active)
            active[row.id] = "matching"
            try { test(row, active) } finally { active.remove(row.id) }
        }
    }

    private fun withDownloadDirectory(test: (File) -> Unit) {
        val root = Files.createTempDirectory("download-transfer").toFile()
        val context = DownloadStore::class.java.getDeclaredField("appContext").apply { isAccessible = true }
        val before = context.get(DownloadStore)
        try {
            context.set(DownloadStore, object : ContextWrapper(null) {
                override fun getFilesDir(): File = root
            })
            test(DownloadStore.downloadsDirectory().apply { check(mkdirs()) })
        } finally {
            context.set(DownloadStore, before)
            root.deleteRecursively()
        }
    }

    @Test fun unknownLengthHeaderIsSyncedAndReadBackOnceBeforeMemoryOnlyTicks() =
        withUnwritableTransfer(0) { row, _ ->
            withDownloadDirectory { directory ->
                val index = File(directory, "index.json")
                var writes = 0
                var reads = 0
                fun publish(write: DownloadIndexWrite, bytes: Long) = DownloadStore.updateIf(
                    id = row.id, write = write, predicate = { it.transferGeneration == "matching" },
                    writeIndex = { rows, current ->
                        writes++
                        val encoded = checkNotNull(DownloadStore.indexBytes(rows))
                        DownloadReplacement.persistIndex(
                            expected = encoded, current = checkNotNull(current),
                            writeAndSync = { index.outputStream().use { it.write(encoded); it.fd.sync() } },
                            finish = {}, abort = {}, restore = {},
                            openRead = { reads++; index.inputStream() },
                        )
                    },
                ) { it.copy(bytesDone = bytes, representationETag = "\"bound\"") }
                assertEquals(6L, publish(DownloadIndexWrite.VERIFIED, 6L)?.bytesDone)
                assertEquals(1, writes)
                assertEquals(1, reads)
                for (bytes in 7L..20L) assertEquals(bytes, publish(DownloadIndexWrite.MEMORY, bytes)?.bytesDone)
                assertEquals(1, writes)
                assertEquals(1, reads)
                val persisted = JSONArray(index.readText()).getJSONObject(0)
                assertEquals("\"bound\"", persisted.getString("representationETag"))
                assertEquals(6L, persisted.getLong("bytesDone"))
                assertEquals(20L, DownloadStore.record(row.id)?.bytesDone)
            }
        }

    @Test fun unknownLengthProgressChecksSpaceWithoutRecommittingTheResponse() = withUnwritableTransfer(0) { row, _ ->
        assertThrows(DownloadWriteException::class.java) {
            DownloadManager.handleTransferProgress(row.id, "matching", write = DownloadIndexWrite.VERIFIED) { it }
        }
        for (bytes in 7L..10L) {
            val tick = DownloadManager.handleTransferProgress(row.id, "matching", write = DownloadIndexWrite.MEMORY,
                checkStorage = true) { it.copy(bytesDone = bytes) }
            assertEquals(row.copy(bytesDone = bytes), tick)
        }
        assertNull(DownloadManager.handleTransferProgress(row.id, "stale", write = DownloadIndexWrite.MEMORY,
            checkStorage = true) { error("Retired generation") })
        // A mounted directory makes the JVM StatFs stub report zero remaining bytes.
        withDownloadDirectory {
            assertThrows(DownloadOutOfSpaceException::class.java) {
                DownloadManager.handleTransferProgress(row.id, "matching", write = DownloadIndexWrite.MEMORY,
                    checkStorage = true) { it.copy(bytesDone = 11L) }
            }
            assertEquals(10L, DownloadStore.record(row.id)?.bytesDone)
        }
    }

    @Test fun failedCompletionCommitNeverPublishesReadyOrRetiresTheWorkerBeforeFailureHandling() =
        withUnwritableTransfer(10) { row, active ->
            var installs = 0
            assertEquals(DownloadTransferAdmission.REJECTED,
                DownloadManager.handleTransferComplete(row.id, "stale", 10L) { installs++ })
            assertThrows(DownloadWriteException::class.java) {
                DownloadManager.handleTransferComplete(row.id, "matching", 10L) { installs++ }
            }
            assertEquals(1, installs)
            assertEquals(row, DownloadStore.record(row.id))
            assertEquals("matching", active[row.id])
        }

    @Test fun unknownLengthRollbackRetriesLocallyOnlyForTheRestoredTerminalFile() {
        for (conflict in listOf(false, true)) withUnwritableTransfer(0) { row, active ->
            withDownloadDirectory { directory ->
                val part = DownloadStore.partFileFor(row)
                val media = DownloadStore.fileFor(row)
                val original = ByteArray(row.bytesDone.toInt()) { it.toByte() }
                val newer = ByteArray(original.size) { 42 }
                part.writeBytes(original)
                check(File(directory, "index.json").mkdir())
                assertThrows(DownloadWriteException::class.java) {
                    DownloadManager.handleTransferComplete(row.id, "matching", row.bytesDone) {
                        check(part.renameTo(media))
                        if (conflict) part.writeBytes(newer)
                    }
                }
                val retry = checkNotNull(DownloadStore.record(row.id))
                assertEquals("matching", active[row.id])
                assertEquals(!conflict, DownloadTransferPolicy.shouldFinalizeLocalPartial(retry.bytesTotal, part.length()))
                if (conflict) {
                    assertEquals(row, retry)
                    assertTrue(part.readBytes().contentEquals(newer))
                    assertTrue(media.readBytes().contentEquals(original))
                } else {
                    assertEquals(row.copy(bytesTotal = row.bytesDone), retry)
                    assertFalse(media.exists())
                    assertTrue(part.readBytes().contentEquals(original))
                }
            }
        }
    }

    @Test fun rejectedIndexRestoresTheActualManagedFileWithoutReplacingANewerPartial() =
        withUnwritableTransfer(10) { row, active ->
            withDownloadDirectory { directory ->
                val part = DownloadStore.partFileFor(row)
                val media = DownloadStore.fileFor(row)
                val original = ByteArray(10) { it.toByte() }
                part.writeBytes(original)
                check(File(directory, "index.json").mkdir())
                for (conflict in listOf(false, true)) {
                    assertThrows(DownloadWriteException::class.java) {
                        DownloadManager.handleTransferComplete(row.id, "matching", 10L) {
                            check(part.renameTo(media))
                            if (conflict) part.writeText("newer")
                        }
                    }
                    if (conflict) {
                        assertEquals("newer", part.readText())
                        assertTrue(media.readBytes().contentEquals(original))
                    } else {
                        assertFalse(media.exists())
                        assertTrue(part.readBytes().contentEquals(original))
                    }
                    assertEquals(row, DownloadStore.record(row.id))
                    assertEquals("matching", active[row.id])
                }
            }
        }

    @Test fun contradictoryLengthRangeOrRepresentationFailsBeforeWriting() {
        for (reply in listOf(
            Reply(206, "ETag" to saved, "Content-Range" to "bytes 5-9/10"),
            Reply(206, "ETag" to saved, "Content-Range" to "bytes 6-9/12"),
            Reply(206, "ETag" to saved, "Content-Range" to "bytes 6-9/10", "Content-Length" to "3"),
            Reply(206, "ETag" to saved, "Content-Range" to "bytes 6-9/10", "Content-Encoding" to "br"),
            Reply(200, "Content-Encoding" to "identity", "content-encoding" to "gzip"),
            Reply(200, "Content-Length" to "-1"),
            Reply(200, "Content-Range" to "bytes 0-9/10"),
        )) {
            assertThrows(ProtocolException::class.java) { open(reply, total = 10) }
            assertTrue(reply.closed)
        }
    }

    @Test fun malformedOrMultipleTagsCannotProveTheSavedPrefix() {
        for (tag in listOf("\"old\", \"new\"", "\"bad tag\"", "\"newline\nbody\"", "\"bad\u007f\"")) {
            assertNull(DownloadTransferPolicy.strongETag(tag))
            assertEquals(0L, DownloadTransferPolicy.resumeOffset(18, tag))
        }
        assertEquals("\"a,b\"", DownloadTransferPolicy.strongETag(" \"a,b\" "))
        assertEquals("\"\"", DownloadTransferPolicy.strongETag("\"\""))
    }

    @Test fun `an unknown range total cannot overrun the reserved representation`() {
        val known = 100L * 1_048_576
        val start = 40L * 1_048_576
        fun accepted(end: Long, expected: Long) =
            DownloadTransferPolicy.contentRangeForResume("bytes $start-$end/*", start, expected) != null
        assertTrue(accepted(known - 1, known))
        assertFalse(accepted(known, known))
        assertFalse(accepted(2 * known - 1, known))
        assertTrue(accepted(2 * known - 1, 0)) // Reconciliation still requires proof before writing.
    }

    @Test fun `storage failures retain private source retirement and give the right next step`() {
        val failed = DownloadWriteException("private path", DownloadOutOfSpaceException("private link"))
        val peer = DownloadManager.interruptionNotice(failed, peer = true)
        val server = DownloadManager.interruptionNotice(java.io.IOException("ENOSPC private link"), peer = false)
        assertTrue(peer.contains("Free up space") && peer.endsWith(PeerDownload.RESELECT))
        assertTrue(server.contains("Free up space") && server.endsWith(ServerDownloads.RESELECT))
        assertFalse(peer.contains("private") || server.contains("private"))
        assertEquals(PeerDownload.RESELECT, DownloadManager.interruptionNotice(java.io.IOException("private link"), peer = true))
    }


    @Test
    fun `download actions describe restart without promising byte reuse`() {
        fun action(part: Long?, tag: String? = null, done: Long = 20L, total: Long = 80L,
                   state: DownloadState = DownloadState.PAUSED) =
            DownloadRetryAction.forTransfer(state, done, total, part, tag)
        assertEquals(DownloadRetryAction.RESTART, action(20))
        assertEquals(DownloadRetryAction.RESTART, action(20, "W/\"old\""))
        assertEquals(DownloadRetryAction.RESTART, action(0, "\"old\""))
        assertEquals(DownloadRetryAction.RESTART, action(20, state = DownloadState.FAILED))
        assertEquals(DownloadRetryAction.RESUME, action(20, "\"strong\""))
        assertEquals(DownloadRetryAction.RESUME, action(80))
        assertEquals(DownloadRetryAction.START, action(0, done = 0))
        assertEquals(DownloadRetryAction.RETRY, action(0, done = 0, state = DownloadState.FAILED))
        assertEquals(DownloadRetryAction.RETRY, action(null))
        assertEquals(null, action(20, state = DownloadState.COMPLETED))
        assertEquals(null, action(20, state = DownloadState.DOWNLOADING))
        assertTrue(DownloadRetryAction.RESTART.note.orEmpty().contains("whole file"))
        assertTrue(DownloadRetryAction.RESUME.note.orEmpty().contains("may"))
    }

    @Test
    fun `known response length must match the completed file exactly`() {
        assertTrue(DownloadTransferPolicy.hasCompleteLength(declaredBytes = 4_000, actualBytes = 4_000))
        assertFalse(DownloadTransferPolicy.hasCompleteLength(declaredBytes = 4_000, actualBytes = 3_999))
        assertFalse(DownloadTransferPolicy.hasCompleteLength(declaredBytes = 4_000, actualBytes = 4_001))
    }

    @Test
    fun `unknown response length accepts a nonempty completed file`() {
        assertTrue(DownloadTransferPolicy.hasCompleteLength(declaredBytes = 0, actualBytes = 1))
        assertTrue(DownloadTransferPolicy.hasCompleteLength(declaredBytes = -1, actualBytes = 9_000))
        assertFalse(DownloadTransferPolicy.hasCompleteLength(declaredBytes = 0, actualBytes = 0))
    }

    @Test
    fun `unknown resumed response length retains the previously known total`() {
        val expectedTotal = requireNotNull(
            DownloadTransferPolicy.resolveExpectedTotal(
                responseTotal = 0,
                knownTotal = 9_000,
                isPartialResponse = true,
            ),
        )

        assertEquals(9_000L, expectedTotal)
        assertFalse(DownloadTransferPolicy.hasCompleteLength(expectedTotal, actualBytes = 8_999))
        assertTrue(DownloadTransferPolicy.hasCompleteLength(expectedTotal, actualBytes = 9_000))
    }

    @Test
    fun `usable response total replaces the previously known total`() {
        assertEquals(
            10_000L,
            DownloadTransferPolicy.resolveExpectedTotal(
                responseTotal = 10_000,
                knownTotal = 9_000,
                isPartialResponse = false,
            ),
        )
    }

    @Test
    fun `resumed unknown range total keeps known representation total and ignores response length`() {
        val range = DownloadTransferPolicy.contentRangeForResume(
            value = "bytes 4000-4999/*",
            requestedOffset = 4_000,
        )
        val responseTotal = DownloadTransferPolicy.representationTotal(
            contentRange = range,
            contentLength = 1_000,
        )

        assertEquals(0L, responseTotal)
        assertEquals(
            9_000L,
            DownloadTransferPolicy.resolveExpectedTotal(
                responseTotal = responseTotal,
                knownTotal = 9_000,
                isPartialResponse = true,
            ),
        )
    }

    @Test
    fun `resumed explicit total must agree with the known representation total`() {
        val range = requireNotNull(
            DownloadTransferPolicy.contentRangeForResume(
                value = "bytes 4000-4999/10000",
                requestedOffset = 4_000,
            ),
        )
        assertNull(
            DownloadTransferPolicy.resolveExpectedTotal(
                responseTotal = DownloadTransferPolicy.representationTotal(range, contentLength = 1_000),
                knownTotal = 9_000,
                isPartialResponse = true,
            ),
        )
    }

    @Test
    fun `resumed transfer with no known or explicit total fails closed`() {
        assertNull(
            DownloadTransferPolicy.resolveExpectedTotal(
                responseTotal = 0,
                knownTotal = 0,
                isPartialResponse = true,
            ),
        )
    }

    @Test
    fun `multi gigabyte process death resume retains total and reconciles bytes done`() {
        val gib = 1_024L * 1_024L * 1_024L
        val total = 12 * gib
        val partial = 4 * gib
        val firstResponse = requireNotNull(
            DownloadTransferPolicy.reconcileProgress(
                responseTotal = total,
                knownTotal = 0,
                isPartialResponse = false,
                startAt = 0,
            ),
        )
        val starRange = requireNotNull(
            DownloadTransferPolicy.contentRangeForResume(
                value = "bytes $partial-${partial + gib - 1}/*",
                requestedOffset = partial,
            ),
        )
        val explicitRange = requireNotNull(
            DownloadTransferPolicy.contentRangeForResume(
                value = "bytes $partial-${partial + gib - 1}/$total",
                requestedOffset = partial,
            ),
        )
        val changedRange = requireNotNull(
            DownloadTransferPolicy.contentRangeForResume(
                value = "bytes $partial-${partial + gib - 1}/${total + 1}",
                requestedOffset = partial,
            ),
        )

        val resumedFromStar = requireNotNull(
            DownloadTransferPolicy.reconcileProgress(
                responseTotal = DownloadTransferPolicy.representationTotal(starRange, contentLength = gib),
                knownTotal = firstResponse.bytesTotal,
                isPartialResponse = true,
                startAt = partial,
            ),
        )
        val resumedFromExplicit = requireNotNull(
            DownloadTransferPolicy.reconcileProgress(
                responseTotal = DownloadTransferPolicy.representationTotal(explicitRange, contentLength = gib),
                knownTotal = firstResponse.bytesTotal,
                isPartialResponse = true,
                startAt = partial,
            ),
        )

        assertEquals(total, firstResponse.bytesTotal)
        assertEquals(total, resumedFromStar.bytesTotal)
        assertEquals(partial, resumedFromStar.bytesDone)
        assertEquals(total, resumedFromExplicit.bytesTotal)
        assertEquals(partial, resumedFromExplicit.bytesDone)
        assertNull(
            DownloadTransferPolicy.reconcileProgress(
                responseTotal = DownloadTransferPolicy.representationTotal(changedRange, contentLength = gib),
                knownTotal = firstResponse.bytesTotal,
                isPartialResponse = true,
                startAt = partial,
            ),
        )
    }

    @Test
    fun `offset zero partial response with unknown representation total fails closed`() {
        val hostileRange = requireNotNull(
            DownloadTransferPolicy.contentRangeForResume(
                value = "bytes 0-999/*",
                requestedOffset = 0,
            ),
        )

        assertNull(
            DownloadTransferPolicy.reconcileProgress(
                responseTotal = DownloadTransferPolicy.representationTotal(
                    hostileRange,
                    contentLength = 1_000,
                ),
                knownTotal = 0,
                isPartialResponse = true,
                startAt = 0,
            ),
        )
    }

    @Test
    fun `content range accepts the exact requested resume offset`() {
        val range = DownloadTransferPolicy.contentRangeForResume(
            value = "bytes 4000-8999/9000",
            requestedOffset = 4_000,
        )

        assertEquals(4_000L, range?.start)
        assertEquals(8_999L, range?.endInclusive)
        assertEquals(9_000L, range?.totalBytes)
    }

    @Test
    fun `content range rejects a mismatched resume offset`() {
        assertNull(
            DownloadTransferPolicy.contentRangeForResume(
                value = "bytes 3000-8999/9000",
                requestedOffset = 4_000,
            ),
        )
    }

    @Test
    fun `content range rejects malformed and internally inconsistent values`() {
        assertNull(DownloadTransferPolicy.contentRangeForResume("bytes nope", requestedOffset = 4_000))
        assertNull(DownloadTransferPolicy.contentRangeForResume("bytes 4000-3999/9000", requestedOffset = 4_000))
        assertNull(DownloadTransferPolicy.contentRangeForResume("bytes 4000-9000/9000", requestedOffset = 4_000))
        assertNull(
            DownloadTransferPolicy.contentRangeForResume(
                "bytes 4000-8999/999999999999999999999999",
                requestedOffset = 4_000,
            ),
        )
        assertNull(DownloadTransferPolicy.contentRangeForResume(null, requestedOffset = 4_000))
    }

    @Test
    fun `retry state policy preserves every resting state`() {
        assertTrue(DownloadTransferPolicy.mayRetryRecord(DownloadState.DOWNLOADING))
        assertFalse(DownloadTransferPolicy.mayRetryRecord(DownloadState.QUEUED))
        assertFalse(DownloadTransferPolicy.mayRetryRecord(DownloadState.PAUSED))
        assertFalse(DownloadTransferPolicy.mayRetryRecord(DownloadState.COMPLETED))
        assertFalse(DownloadTransferPolicy.mayRetryRecord(DownloadState.FAILED))
    }

    @Test
    fun `complete partial is finalized locally before another range request`() {
        assertTrue(DownloadTransferPolicy.shouldFinalizeLocalPartial(knownTotal = 9_000, partialBytes = 9_000))
        assertFalse(DownloadTransferPolicy.shouldFinalizeLocalPartial(knownTotal = 9_000, partialBytes = 8_999))
        assertFalse(DownloadTransferPolicy.shouldFinalizeLocalPartial(knownTotal = 0, partialBytes = 9_000))
    }

    @Test
    fun `range body extent rejects both short and overlong responses`() {
        val range = requireNotNull(
            DownloadTransferPolicy.contentRangeForResume(
                value = "bytes 4000-4999/9000",
                requestedOffset = 4_000,
            ),
        )

        assertTrue(DownloadTransferPolicy.hasExactRangeBodyLength(range, actualBytes = 1_000))
        assertFalse(DownloadTransferPolicy.hasExactRangeBodyLength(range, actualBytes = 999))
        assertFalse(DownloadTransferPolicy.hasExactRangeBodyLength(range, actualBytes = 1_001))
    }

    @Test
    fun `range ignored restart resets storage accounting to zero`() {
        assertFalse(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = 9_000,
                bytesDone = 8_000,
                freeBytes = 8_999,
                marginBytes = 0,
            ),
        )
        val bytesDone = DownloadTransferPolicy.bytesDoneForResponse(
            restartingFromZero = true,
            previousBytesDone = 8_000,
        )

        assertEquals(0L, bytesDone)
        assertTrue(
            DownloadQueuePolicy.hasStorageShortfall(
                bytesTotal = 9_000,
                bytesDone = bytesDone,
                freeBytes = 8_999,
                marginBytes = 0,
            ),
        )
    }

    @Test
    fun `write retry budget allows only the first genuine transfer failure`() {
        assertTrue(DownloadTransferPolicy.canRetryWrite(retryCount = 0))
        assertFalse(DownloadTransferPolicy.canRetryWrite(retryCount = 1))
        assertFalse(DownloadTransferPolicy.canRetryWrite(retryCount = 2))
    }

    @Test
    fun `process recreation cannot regrant write retry within the same work generation`() {
        val persistedRetryCount = 1

        assertFalse(DownloadTransferPolicy.canRetryWrite(persistedRetryCount))
    }

    @Test
    fun `resume accepts only paused and failed records`() {
        assertTrue(DownloadTransferStatePolicy.mayResume(DownloadState.PAUSED))
        assertTrue(DownloadTransferStatePolicy.mayResume(DownloadState.FAILED))
        assertFalse(DownloadTransferStatePolicy.mayResume(DownloadState.QUEUED))
        assertFalse(DownloadTransferStatePolicy.mayResume(DownloadState.DOWNLOADING))
        assertFalse(DownloadTransferStatePolicy.mayResume(DownloadState.COMPLETED))
    }

    @Test
    fun `strong etag is required before a partial can issue range`() {
        assertEquals("\"v1\"", DownloadTransferPolicy.strongETag("\"v1\""))
        assertNull(DownloadTransferPolicy.strongETag("W/\"v1\""))
        assertNull(DownloadTransferPolicy.strongETag("v1"))
        assertNull(DownloadTransferPolicy.strongETag(null))
        assertEquals(
            4_096L,
            DownloadTransferPolicy.resumeOffset(partialBytes = 4_096, representationETag = "\"v1\""),
        )
        assertEquals(
            0L,
            DownloadTransferPolicy.resumeOffset(partialBytes = 4_096, representationETag = null),
        )
    }

    @Test
    fun `same length remote replacement cannot be appended`() {
        assertFalse(
            DownloadTransferPolicy.canAppendRange(
                requestedOffset = 4_096,
                persistedETag = "\"old\"",
                responseETag = "\"replacement\"",
            ),
        )
        assertFalse(
            DownloadTransferPolicy.canAppendRange(
                requestedOffset = 4_096,
                persistedETag = "\"old\"",
                responseETag = null,
            ),
        )
        assertTrue(
            DownloadTransferPolicy.canAppendRange(
                requestedOffset = 4_096,
                persistedETag = "\"same\"",
                responseETag = "\"same\"",
            ),
        )
    }

    @Test
    fun `stale reconciliation snapshot never selects replacement generation`() {
        val candidates = listOf(
            DownloadWorkSnapshot(id = "stale-a", generation = "generation-a", isFinished = false),
            DownloadWorkSnapshot(id = "replacement-b", generation = "generation-b", isFinished = false),
            DownloadWorkSnapshot(id = "finished-a", generation = "generation-a", isFinished = true),
        )

        assertEquals(
            listOf("stale-a"),
            DownloadReconciliationPolicy.cancellableWorkIds("generation-a", candidates),
        )
        assertFalse(DownloadReconciliationPolicy.hasLiveGeneration("missing", candidates))
    }

    @Test
    fun `legacy reconciliation cancellation excludes tagged replacement work`() {
        val candidates = listOf(
            DownloadWorkSnapshot(id = "legacy", generation = null, isFinished = false),
            DownloadWorkSnapshot(id = "replacement", generation = "generation-b", isFinished = false),
        )

        assertEquals(listOf("legacy"), DownloadReconciliationPolicy.cancellableWorkIds(null, candidates))
        assertEquals(
            "generation-b",
            DownloadWorker.generationFromTags(
                setOf("unrelated", DownloadWorker.generationTag("generation-b")),
            ),
        )
        assertNull(
            DownloadWorker.generationFromTags(
                setOf(
                    DownloadWorker.generationTag("generation-a"),
                    DownloadWorker.generationTag("generation-b"),
                ),
            ),
        )
    }

    @Test
    fun `transfer claim accepts only queued or downloading state`() {
        assertEquals(
            DownloadState.DOWNLOADING,
            DownloadTransferStatePolicy.claim(
                state = DownloadState.QUEUED,
                recordGeneration = "current",
                requestedGeneration = "current",
            ),
        )
        assertEquals(
            DownloadState.DOWNLOADING,
            DownloadTransferStatePolicy.claim(
                state = DownloadState.DOWNLOADING,
                recordGeneration = "current",
                requestedGeneration = "current",
            ),
        )
        assertNull(
            DownloadTransferStatePolicy.claim(
                DownloadState.DOWNLOADING,
                recordGeneration = "new",
                requestedGeneration = "old",
            ),
        )
        assertNull(DownloadTransferStatePolicy.claim(DownloadState.PAUSED, "current", "current"))
        assertNull(DownloadTransferStatePolicy.claim(DownloadState.FAILED, "current", "current"))
        assertNull(DownloadTransferStatePolicy.claim(DownloadState.COMPLETED, "current", "current"))
    }

    @Test
    fun `pause winning completion race remains paused`() {
        val paused = requireNotNull(DownloadTransferStatePolicy.pause(DownloadState.DOWNLOADING))

        assertEquals(DownloadState.PAUSED, paused)
        assertNull(
            DownloadTransferStatePolicy.complete(
                paused,
                recordGeneration = null,
                activeGeneration = null,
                requestedGeneration = "old",
            ),
        )
    }

    @Test
    fun `completion winning pause race remains completed`() {
        var finalizations = 0
        val completed = requireNotNull(
            DownloadTransferStatePolicy.complete(
                DownloadState.DOWNLOADING,
                recordGeneration = "current",
                activeGeneration = "current",
                requestedGeneration = "current",
                onAuthorized = { finalizations += 1 },
            ),
        )

        assertEquals(DownloadState.COMPLETED, completed)
        assertEquals(1, finalizations)
        assertNull(DownloadTransferStatePolicy.pause(completed))
    }

    @Test
    fun `inactive downloading record cannot be completed by a stale worker`() {
        assertNull(
            DownloadTransferStatePolicy.complete(
                DownloadState.DOWNLOADING,
                recordGeneration = "current",
                activeGeneration = null,
                requestedGeneration = "current",
            ),
        )
    }

    @Test
    fun `old worker callbacks cannot cross a pause resume generation boundary`() {
        val oldGeneration = "generation-before-pause"
        val newGeneration = "generation-after-resume"
        var newGenerationProgress = 4_096L

        val oldStillOwns = DownloadTransferStatePolicy.owns(
            recordGeneration = newGeneration,
            activeGeneration = newGeneration,
            requestedGeneration = oldGeneration,
        )
        if (oldStillOwns) newGenerationProgress = 999_999L

        assertFalse(oldStillOwns)
        assertEquals(4_096L, newGenerationProgress)
        assertNull(
            DownloadTransferStatePolicy.complete(
                DownloadState.DOWNLOADING,
                recordGeneration = newGeneration,
                activeGeneration = newGeneration,
                requestedGeneration = oldGeneration,
            ),
        )
    }

    @Test
    fun `old completion cannot run finalizer for the new generation`() {
        var finalized = false
        val completion = DownloadTransferStatePolicy.complete(
            DownloadState.DOWNLOADING,
            recordGeneration = "new",
            activeGeneration = "new",
            requestedGeneration = "old",
            onAuthorized = { finalized = true },
        )

        assertNull(completion)
        assertFalse(finalized)
    }

    @Test
    fun `delayed stale hydration cannot overwrite a live paused mutation`() {
        val gate = OneTimeHydrationGate()
        val loadEntered = CountDownLatch(1)
        val mutationAttempted = CountDownLatch(1)
        val allowLoadToPublish = CountDownLatch(1)
        var state = DownloadState.QUEUED

        val loader = thread {
            gate.hydrate {
                loadEntered.countDown()
                mutationAttempted.await()
                allowLoadToPublish.await()
                state = DownloadState.DOWNLOADING
            }
        }
        loadEntered.await()
        val mutator = thread {
            mutationAttempted.countDown()
            gate.withLock { state = DownloadState.PAUSED }
        }
        mutationAttempted.await()
        allowLoadToPublish.countDown()
        loader.join()
        mutator.join()

        assertEquals(DownloadState.PAUSED, state)
    }

    @Test
    fun `repeated hydration is a no op after live mutation`() {
        val gate = OneTimeHydrationGate()
        var loads = 0
        var state = DownloadState.QUEUED

        gate.hydrate {
            loads += 1
            state = DownloadState.DOWNLOADING
        }
        gate.withLock { state = DownloadState.PAUSED }
        gate.hydrate {
            loads += 1
            state = DownloadState.DOWNLOADING
        }

        assertEquals(1, loads)
        assertEquals(DownloadState.PAUSED, state)
    }

    @Test
    fun `live mutation cannot precede hydration`() {
        val gate = OneTimeHydrationGate()
        val failure = runCatching { gate.withLock { Unit } }.exceptionOrNull()

        assertTrue(failure is IllegalStateException)
        assertEquals("DownloadStore must hydrate before mutation", requireNotNull(failure).message)
    }

    @Test
    fun `transient transport failures retry within the bounded attempt budget`() {
        assertTrue(
            DownloadTransferPolicy.shouldRetry(
                SocketTimeoutException("read timed out"),
                retryCount = 0,
            ),
        )
        assertTrue(
            DownloadTransferPolicy.shouldRetry(
                RuntimeException(EOFException("short body")),
                retryCount = DownloadTransferPolicy.MAX_RETRIES - 1,
            ),
        )
        assertTrue(
            DownloadTransferPolicy.shouldRetry(
                ProtocolException("unexpected end of stream"),
                retryCount = 0,
            ),
        )
    }

    @Test
    fun `transient transport failures stop retrying at the attempt ceiling`() {
        assertFalse(
            DownloadTransferPolicy.shouldRetry(
                SocketTimeoutException("read timed out"),
                retryCount = DownloadTransferPolicy.MAX_RETRIES,
            ),
        )
    }

    @Test
    fun `retryable server status retries but permanent client status does not`() {
        assertTrue(
            DownloadTransferPolicy.shouldRetry(
                DownloadHttpStatusException(503, "unavailable"),
                retryCount = 0,
            ),
        )
        assertTrue(
            DownloadTransferPolicy.shouldRetry(
                DownloadHttpStatusException(429, "rate limited"),
                retryCount = 0,
            ),
        )
        assertFalse(
            DownloadTransferPolicy.shouldRetry(
                DownloadHttpStatusException(404, "not found"),
                retryCount = 0,
            ),
        )
    }

    @Test
    fun `unrelated failures do not enter the network retry loop`() {
        assertFalse(
            DownloadTransferPolicy.shouldRetry(
                IllegalArgumentException("invalid source"),
                retryCount = 0,
            ),
        )
    }
}
