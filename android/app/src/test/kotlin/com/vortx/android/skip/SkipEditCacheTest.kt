package com.vortx.android.skip

import com.vortx.android.player.extras.SkipEditPolicy.Submission
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.CoroutineContext

class SkipEditCacheTest {
    @get:Rule val directory = TemporaryFolder()
    private val edit = Submission(true, "tt1234567", 0, 3, "intro", 1_000, 22_000, 3_604_987, videoId = "tt1234567:0:3")
    private val providers = SkipDBClient.Destinations("fixture", "https://MIRROR.example:443", null)
    private val digest = "7cc0415210b60de6525a77b98f125543e08b38e6513a1bcd0ba866b275cb4f3d"
    private val worker = "vortx:v2:tt1234567:0:3:3604987"
    private val community = "skipdb:v3:tt1234567:0:3:3604:3604987"
    private val custom = "customskip:v3:$digest:tt1234567:0:3:3604:3604987"
    private val old = SkipTimestampStore.Entry(System.currentTimeMillis(),
        listOf(StoredSpan("intro", 500, 16000, 0.9)), 15500)

    @Test fun retireOnlyAcceptedDestinationsForTheEditedCutEvenAfterRestart() = runBlocking {
        val edited = listOf(worker, community, custom)
        val unrelated = listOf("vortx:v2:tt1234567:0:3:3604988", "skipdb:v3:tt1234567:0:3:3604:3604988",
            "customskip:v3:$digest:tt1234567:0:3:3604:3604988", "vortx:v2:tt1234567:0:4:3604987", "skipdb:v3:tt1234567:0:3:3605:3605000",
            "skipdb:v3:tt1234567:1:3:3604:3604987", "skipdb:v3:tt1234567:none:none:3604:3604987",
            "customskip:v3:elsewhere:tt1234567:0:3:3604:3604987")
        for (mask in 0..<8) {
            val file = directory.newFile()
            val cache = SkipTimestampStore(file)
            for (key in edited + unrelated) cache.store(old, key)
            val result = SkipDBClient.submit(edit, providers, { true }, { providers }, cache = cache) { url, _, _, _ ->
                val bit = when {
                    url.startsWith("https://skip.vortx.tv/") -> 1
                    url.startsWith("https://api.skipdb.tv/") -> 2
                    else -> 4
                }
                if ((mask and bit) != 0) SkipHttp.Result(201, """{"status":"approved"}""")
                else SkipHttp.Result(429, "")
            }
            assertEquals((mask and 1) != 0, result.stored)
            val reopened = SkipTimestampStore(file)
            for ((index, key) in edited.withIndex()) {
                val expected = old.takeIf { mask and (1 shl index) == 0 }
                assertEquals(expected, cache.entry(key))
                assertEquals(expected?.introEstimateMs, reopened.introEstimate(key))
            }
            for (key in unrelated) assertEquals(old.introEstimateMs, reopened.introEstimate(key))
        }
    }

    @Test fun oneSubmissionCanHaveTwoReadKeysAtTheSamePublicEndpoint() = runBlocking {
        val file = directory.newFile()
        val cache = SkipTimestampStore(file)
        val alias = SkipDBClient.Destinations("fixture", "https://api.skipdb.tv", null)
        val otherKey = requireNotNull(SkipTimestampService.directCacheKey("tt1234567", 0, 3, 3604.987, alias.customBase))
        for (key in listOf(worker, community, otherKey)) cache.store(old, key)
        val result = SkipDBClient.submit(edit, alias, { true }, { alias }, cache = cache) { url, _, _, _ ->
            if (url.startsWith("https://skip.vortx.tv/")) SkipHttp.Result(429, "")
            else SkipHttp.Result(409, """{"status":"already_approved"}""")
        }
        assertEquals(listOf(SkipDBClient.Outcome.LIMITED, SkipDBClient.Outcome.DUPLICATE), result.receipts.map { it.outcome })
        val reopened = SkipTimestampStore(file)
        assertNull(reopened.entry(community))
        assertNull(reopened.entry(otherKey))
        assertEquals(old.introEstimateMs, reopened.introEstimate(worker))
    }

    @Test fun closingEditorOnReturnFromNetworkRetiresOnlyTheAcceptedCut() = runBlocking {
        val primary = SkipDBClient.Destinations(null, null, null)
        for (accepted in listOf(true, false)) {
            val file = directory.newFile()
            val cache = SkipTimestampStore(file)
            for (key in listOf(worker, community)) cache.store(old, key)
            val editor = Job(coroutineContext.job)
            val responseRead = AtomicBoolean()
            val ui = object : CoroutineDispatcher() {
                override fun dispatch(context: CoroutineContext, block: Runnable) {
                    // Simulate disposal while the IO completion is queued for the original dispatcher.
                    if (responseRead.compareAndSet(true, false)) editor.cancel()
                    Dispatchers.Default.dispatch(context, block)
                }
            }
            val action = launch(ui + editor) {
                SkipDBClient.submit(edit, primary, { editor.isActive }, { primary }, cache) { _, _, _, _ ->
                    withContext(Dispatchers.IO) {
                        val result = if (accepted) SkipHttp.Result(201, """{"status":"approved"}""")
                            else SkipHttp.Result(403, "")
                        responseRead.set(true)
                        result
                    }
                }
                error("disposed editor received a report")
            }
            action.join()
            assertTrue(action.isCancelled)
            assertTrue(editor.isCancelled)
            val reopened = SkipTimestampStore(file)
            assertEquals(old.takeUnless { accepted }, cache.entry(worker))
            assertEquals(old.introEstimateMs.takeUnless { accepted }, reopened.introEstimate(worker))
            assertEquals(old.introEstimateMs, reopened.introEstimate(community))
        }
    }

    @Test fun disposalBeforeBodyPreventsPostAndDisposalAfterBodyPreservesApproval() = runBlocking {
        val primary = SkipDBClient.Destinations(null, null, null)
        for (early in listOf(true, false)) {
            val file = directory.newFile()
            val cache = SkipTimestampStore(file)
            cache.store(old, worker)
            val editor = Job(coroutineContext.job)
            val output = ByteArrayOutputStream()
            val action = launch(editor) {
                SkipDBClient.submit(edit, primary, { true }, { primary }, cache) { _, headers, body, allowed ->
                    SkipHttp.requestOnIO("POST", "https://fixture.invalid/skip", headers, body,
                        submissionAllowed = allowed) { url ->
                        object : HttpURLConnection(url) {
                            override fun connect() {}
                            override fun usingProxy() = false
                            override fun getOutputStream(): ByteArrayOutputStream {
                                if (early) editor.cancel()
                                return output
                            }
                            override fun getResponseCode() = 201
                            override fun getInputStream() = ByteArrayInputStream("""{"status":"approved"}""".toByteArray())
                            override fun disconnect() { if (!early) editor.cancel() }
                        }
                    }
                }
                error("disposed editor received a report")
            }
            action.join()
            assertTrue(action.isCancelled)
            assertTrue(editor.isCancelled)
            assertEquals(early, output.size() == 0)
            assertEquals(old.takeIf { early }, cache.entry(worker))
            assertEquals(old.introEstimateMs.takeIf { early }, SkipTimestampStore(file).introEstimate(worker))
        }
    }

    @Test fun olderResponseCannotResurrectAnEditOrDiscardANeighbor() = runBlocking {
        val file = directory.newFile()
        val cache = SkipTimestampStore(file)
        val before = cache.revision(community)
        val neighbor = cache.revision(custom)
        cache.invalidate(community)
        assertFalse(cache.store(old, community, before))
        assertTrue(cache.store(old, custom, neighbor))
        assertNull(SkipTimestampStore(file).entry(community))
        assertEquals(old, SkipTimestampStore(file).entry(custom))
        assertTrue(cache.store(old, community, cache.revision(community)))
    }
}
