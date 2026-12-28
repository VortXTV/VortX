package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.singularity.SourceIndexClient
import com.vortx.android.singularity.SourceIndexServeSource
import com.vortx.android.torbox.TorBoxSearch
import com.vortx.android.torbox.TorBoxSearchSource
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.system.measureTimeMillis
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SourceListTargetSettlementTest {

    @Test
    fun changingOnlyTemporaryAudioReprojectsTheSameSourceRequest() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val torbox = TorBoxSearchSource(scope = scope, fetchStreams = { _, _, _, _ ->
            TorBoxSearch.Result(emptyList(), rateLimited = false, transportError = false)
        })
        val singularity = SourceIndexServeSource(scope = scope, fetchStreams = { _, _ -> emptyList() }, testMarker = Unit)
        val model = SourceListModel(scope, coalesceMs = 0L)
        val prefs = SourceListModel.Context().prefs.copy(useAddonOrder = true, audioLanguages = listOf("ja"))
        val context = SourceListModel.Context(streamId = "tt1234567:1:3", requestGeneration = 9L, prefs = prefs)
        val english = direct("en", "Raw").copy(title = "Title.720p.English.WEB")
        val japanese = direct("ja", "Raw").copy(title = "Title.1080p.Japanese.WEB")
        try {
            model.setContext(context)
            model.setRawGroups(listOf(StreamGroup("Raw", listOf(english, japanese))))
            model.bind(torbox, singularity)
            suspend fun awaitFirst(row: StreamSource) {
                withTimeout(3_000) {
                    model.state.first { state ->
                        state.requestGeneration == 9L &&
                            com.vortx.android.sources.SourceSortPolicy.addonGroups(state.groups)
                                .firstOrNull()?.streams?.firstOrNull() === row
                    }
                }
            }
            awaitFirst(english)
            model.setContext(context.copy(sourceAudioHint = "ja"))
            awaitFirst(japanese)
            model.setContext(context)
            awaitFirst(english)
        } finally {
            model.close()
            torbox.close()
            singularity.close()
        }
    }

    @Test
    fun contributorSnapshotRetriesOldRowsPairedWithNewEpoch() {
        val epoch = AtomicInteger(0)
        val streams = AtomicReference(listOf("old"))
        val firstReadCaptured = CountDownLatch(1)
        val releaseFirstRead = CountDownLatch(1)
        val readCount = AtomicInteger(0)
        val executor = Executors.newSingleThreadExecutor()

        try {
            val result = executor.submit<SourceListModel.ContributorSnapshot<List<String>>> {
                SourceListModel.stableContributorSnapshot(
                    readEpoch = epoch::get,
                    readStreams = {
                        val captured = streams.get()
                        if (readCount.getAndIncrement() == 0) {
                            firstReadCaptured.countDown()
                            assertTrue(releaseFirstRead.await(2, TimeUnit.SECONDS))
                        }
                        captured
                    },
                )
            }

            assertTrue(firstReadCaptured.await(2, TimeUnit.SECONDS))
            streams.set(listOf("new"))
            epoch.incrementAndGet()
            releaseFirstRead.countDown()

            val snapshot = result.get(2, TimeUnit.SECONDS)
            assertEquals(listOf("new"), snapshot.streams)
            assertEquals(1, snapshot.epoch)
            assertTrue(readCount.get() >= 2)
        } finally {
            releaseFirstRead.countDown()
            executor.shutdownNow()
        }
    }

    @Test
    fun emptyContributorSettlementDoesNotBurnTheOuterDeadline() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val torbox = TorBoxSearchSource(
            scope = scope,
            fetchStreams = { _, _, _, _ ->
                TorBoxSearch.Result(emptyList(), rateLimited = false, transportError = false)
            },
        )
        val singularity = SourceIndexServeSource(
            scope = scope,
            fetchStreams = { _, _ -> emptyList() },
            testMarker = Unit,
        )
        val model = SourceListModel(scope, coalesceMs = 0L)
        val generation = 8L
        val target = "tt1234567:1:3"
        var settled: SourceListState? = null

        try {
            model.bind(torbox, singularity)
            model.setContext(
                SourceListModel.Context(
                    streamId = target,
                    requestGeneration = generation,
                    contentId = target,
                ),
            )
            model.setRawGroups(listOf(StreamGroup("Raw", listOf(direct("raw", "Raw")))))
            torbox.refresh("tt1234567", 1, 3, generation)
            singularity.refresh(target, isSignedIn = true, requestGeneration = generation)

            val elapsedMs = measureTimeMillis {
                settled = model.awaitSettledTarget(generation, target, deadlineMs = 2_000L)
            }
            assertNotNull(settled)
            assertTrue("settlement burned the deadline: ${elapsedMs}ms", elapsedMs < 1_500L)
        } finally {
            model.close()
            torbox.close()
            singularity.close()
        }
    }

    @Test
    fun waitingForPlaybackBypassesTheDisplayDelayAndStillRequiresFreshContributors() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val pending = CompletableDeferred<Unit>()
        val torbox = TorBoxSearchSource(scope = scope, fetchStreams = { _, _, _, _ ->
            pending.await()
            TorBoxSearch.Result(emptyList(), rateLimited = false, transportError = false)
        })
        val singularity = SourceIndexServeSource(scope = scope, fetchStreams = { _, _ -> emptyList() }, testMarker = Unit)
        // Deliberately longer than the outer deadline. A display-only timer must not hold the pick.
        val model = SourceListModel(scope, coalesceMs = 60_000)
        val target = "tt1234567:1:3"
        val generation = 9L
        try {
            model.setContext(SourceListModel.Context(requestGeneration = 8L, streamId = "tt1234567:1:2"))
            model.setRawGroups(listOf(StreamGroup("Earlier", listOf(direct("earlier", "Earlier")))))
            model.bind(torbox, singularity)
            withTimeout(2_000) { model.state.first { it.requestGeneration == 8L } }
            torbox.refresh("tt1234567", 1, 3, generation)
            singularity.reset(generation)
            model.setRawGroups(listOf(StreamGroup("Current", listOf(direct("current", "Current")))))
            model.setContext(SourceListModel.Context(requestGeneration = generation, streamId = target, contentId = target))
            val pick = async { model.awaitSettledTarget(generation, target, deadlineMs = 5_000) }
            withTimeout(2_000) { model.state.first { it.requestGeneration == generation } }
            assertTrue("An unfinished contributor must still hold the decision", !pick.isCompleted)
            pending.complete(Unit)
            val result = withTimeout(2_000) { requireNotNull(pick.await()) }
            assertTrue(model.observationSettled(result))
            assertEquals(listOf("Current"), result.groups.map { it.addon })
        } finally {
            pending.complete(Unit)
            model.close()
            torbox.close()
            singularity.close()
        }
    }

    @Test
    fun singularityRejectsLateCanceledTargetPublication() = runBlocking {
        val dispatcher = Executors.newFixedThreadPool(2).asCoroutineDispatcher()
        val firstStarted = CompletableDeferred<Unit>()
        val secondStarted = CompletableDeferred<Unit>()
        val releaseFirst = CompletableDeferred<Unit>()
        val releaseSecond = CompletableDeferred<Unit>()
        val first = torrent("a".repeat(40), SourceIndexClient.GROUP_ADDON)
        val second = torrent("b".repeat(40), SourceIndexClient.GROUP_ADDON)
        val source = SourceIndexServeSource(
            scope = CoroutineScope(SupervisorJob() + dispatcher),
            fetchStreams = { contentId, _ ->
                if (contentId.endsWith(":1:1")) {
                    firstStarted.complete(Unit)
                    withContext(NonCancellable) { releaseFirst.await() }
                    listOf(first)
                } else {
                    secondStarted.complete(Unit)
                    releaseSecond.await()
                    listOf(second)
                }
            },
            testMarker = Unit,
        )

        try {
            source.refresh("tt1234567:1:1", isSignedIn = true, requestGeneration = 1L)
            withTimeout(2_000L) { firstStarted.await() }
            source.refresh("tt1234567:1:2", isSignedIn = true, requestGeneration = 2L)
            withTimeout(2_000L) { secondStarted.await() }
            releaseFirst.complete(Unit)
            releaseSecond.complete(Unit)

            withTimeout(2_000L) {
                while (source.settlement.value != SourceContributorSettlement(2L, settled = true)) {
                    kotlinx.coroutines.yield()
                }
            }
            assertEquals("b".repeat(40), source.streams.value.single().infoHash)
        } finally {
            releaseFirst.complete(Unit)
            releaseSecond.complete(Unit)
            source.close()
            dispatcher.close()
        }
    }

    @Test
    fun targetSettlementRanksRawTorboxSingularityAndMediaServerTogether() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val torboxStream = torrent("b".repeat(40), "TorBox Search")
        val singularityStream = torrent("c".repeat(40), SourceIndexClient.GROUP_ADDON)
        // Only the repository supplies a bound pool row. The frontend fetch below must settle separately.
        val boundPool = torrent("d".repeat(40), SourceIndexClient.GROUP_ADDON)
            .copy(nativePlaybackToken = "00000000-0000-4000-8000-000000000001")
        val torbox = TorBoxSearchSource(
            scope = scope,
            fetchStreams = { _, _, _, _ ->
                TorBoxSearch.Result(listOf(torboxStream), rateLimited = false, transportError = false)
            },
        )
        val singularity = SourceIndexServeSource(
            scope = scope,
            fetchStreams = { _, _ -> listOf(singularityStream) },
            testMarker = Unit,
        )
        val model = SourceListModel(scope, coalesceMs = 0L)
        val generation = 7L
        val target = "tt1234567:1:2"
        val raw = listOf(
            StreamGroup("Raw Add-on", listOf(direct("raw", "Raw Add-on"))),
            StreamGroup(SourceIndexClient.GROUP_ADDON, listOf(boundPool), SourceIndexClient.GROUP_ID),
        )
        val media = listOf(StreamGroup("Media Server", listOf(direct("media", "Media Server"))))

        model.bind(torbox, singularity)
        model.setContext(
            SourceListModel.Context(
                metaId = "tt1234567",
                streamId = target,
                requestGeneration = generation,
                contentId = target,
            ),
        )
        model.setRawGroups(raw)
        model.setMediaServerGroups(media)
        torbox.refresh("tt1234567", 1, 2, generation)
        singularity.refresh(target, isSignedIn = true, requestGeneration = generation)

        val settled = model.awaitSettledTarget(generation, target, deadlineMs = 2_000L)
        assertNotNull(settled)
        assertEquals(generation, settled!!.requestGeneration)
        assertEquals(target, settled.streamId)
        val addons = settled.groups.map { it.addon }.toSet()
        assertTrue("Raw Add-on" in addons)
        assertTrue(TorBoxSearch.GROUP_ADDON in addons)
        assertTrue(SourceIndexClient.GROUP_ADDON in addons)
        assertTrue("Media Server" in addons)
        assertEquals(listOf(singularityStream), singularity.streams.value)
        assertEquals(singularity.epoch, settled.singularityEpoch)
        assertEquals(listOf(boundPool), settled.groups.single { it.base == SourceIndexClient.GROUP_ID }.streams)
        assertTrue(settled.groups.none { group -> group.streams.any { it.infoHash == singularityStream.infoHash } })

        model.close()
        torbox.close()
        singularity.close()
    }

    @Test
    fun directHttpAddonRowsSurviveDirectLinksOnlyDisplayFiltering() {
        val http = StreamSource(
            id = "http-row",
            addon = "HTTP Add-on",
            title = "HTTP stream",
            url = "http://stream.example/live.m3u8",
        )
        val rawTorrent = StreamSource(
            id = "torrent-row",
            addon = "Torrent Add-on",
            title = "Torrent stream",
            isTorrent = true,
            infoHash = "a".repeat(40),
        )

        val displayed = SourceListModel.directLinkDisplayGroups(
            listOf(
                StreamGroup("HTTP Add-on", listOf(http)),
                StreamGroup("Torrent Add-on", listOf(rawTorrent)),
            ),
            enabled = true,
        )

        assertEquals(listOf("HTTP Add-on"), displayed.map { it.addon })
        assertEquals("http://stream.example/live.m3u8", displayed.single().streams.single().url)
    }

    private fun direct(id: String, addon: String) = StreamSource(
        id = id,
        addon = addon,
        title = "1080p WEB-DL",
        url = "https://example.invalid/$id",
    )

    private fun torrent(hash: String, addon: String) = StreamSource(
        id = hash,
        addon = addon,
        title = "1080p WEB-DL",
        infoHash = hash,
    )
}
