package com.vortx.android.downloads

import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.NativeNzbPlayback
import com.vortx.android.usenet.NativeNzbRouting
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test

class DownloadDiscoveryTest {
    private fun row(i: Int) = StreamSource("$i", "Same label", "Episode $i", url = "https://file.invalid/$i")
    private fun group(source: StreamSource, host: Int) =
        StreamGroup(source.addon, listOf(source), "https://p$host.invalid/instance/${source.id}")

    @Test fun twentyEpisodesKeepProviderOrderWithoutHoldingDiscoveryForTransfers() = runBlocking {
        withTimeout(5_000) {
            val entered = Channel<Int>(Channel.UNLIMITED)
            val gates = List(20) { CompletableDeferred<Unit>() }
            val releaseFiles = CompletableDeferred<Unit>()
            val active = mutableSetOf<Int>()
            val starts = mutableListOf<Int>()
            val transfers = mutableListOf<Int>()
            // Three requests to A precede B. A's waiters must leave a slot for B.
            val hosts = List(20) { if (it < 3) 0 else (it - 2) % 3 }
            val jobs = hosts.mapIndexed { i, host ->
                async(start = CoroutineStart.UNDISPATCHED) {
                    val source = row(i)
                    val resolved = DownloadDiscovery.resolve(source, { listOf(group(source, host)) }, { true }) {
                        assertTrue("provider already busy", active.add(host))
                        assertTrue("global bound", active.size <= 2)
                        starts += i
                        entered.send(i)
                        gates[i].await()
                        active.remove(host)
                        Result.success(Playable(source.url!!, source.title))
                    }
                    assertTrue(resolved?.isSuccess == true)
                    transfers += i
                    releaseFiles.await()
                }
            }
            assertEquals(listOf(0, 3), starts)
            repeat(20) { gates[entered.receive()].complete(Unit) }
            releaseFiles.complete(Unit)
            jobs.awaitAll()
            assertEquals((0 until 20).toList(), transfers.sorted())
            for (host in 0..2) assertEquals(hosts.indices.filter { hosts[it] == host }, starts.filter { hosts[it] == host })
        }
    }

    @Test fun cancellationAndProviderFailureFreeEvenPartiallyAcquiredSlots() = runBlocking {
        withTimeout(5_000) {
            val active = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.run<Unit>("one", { true }) { awaitCancellation() }
            }
            val waiting = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.run<Unit>("one", { true }) { error("cancelled waiter issued a request") }
            }
            val allProviders = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.run<Unit>(isCurrent = { true }) { error("exclusive search overlapped another request") }
            }
            waiting.cancelAndJoin()
            allProviders.cancelAndJoin()
            assertEquals(42, DownloadDiscovery.run("two", { true }) { 42 })
            active.cancelAndJoin()
            val failure = IllegalStateException("offline")
            assertSame(failure, runCatching { DownloadDiscovery.run<Unit>("one", { true }) { throw failure } }.exceptionOrNull())
            var discarded = 0
            val late = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.run(isCurrent = { true }, discard = { _: Int -> discarded++ }) {
                    try { awaitCancellation() } catch (_: CancellationException) { 1 }
                }
            }
            late.cancelAndJoin()
            assertEquals(1, discarded)
            assertEquals(7, DownloadDiscovery.run(isCurrent = { true }) { 7 })
        }
    }

    @Test fun staleOwnerOrMissingExactRowCannotStartAndLateLeasesAreClosed() = runBlocking {
        withTimeout(5_000) {
            val source = row(1)
            assertNull(DownloadDiscovery.resolve(source, { listOf(group(source, 1), group(source, 2)) },
                { true }) { error("ambiguous installation") })
            var visible = listOf(group(source, 1))
            var calls = 0
            var closed = 0
            var owner = 1
            val first = CompletableDeferred<Unit>()
            val running = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.resolve(source, { visible }, { owner == 1 }) {
                    calls++
                    first.await()
                    Result.success(Playable(source.url!!, source.title, playbackLease = AutoCloseable { closed++ }))
                }
            }
            val queued = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.resolve(source, { visible }, { owner == 1 }) { error("stale request") }
            }
            owner++
            first.complete(Unit)
            assertNull(running.await())
            assertNull(queued.await())
            assertEquals(1, calls)
            assertEquals(1, closed)
            val held = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.run<Unit>(isCurrent = { true }) { awaitCancellation() }
            }
            val changed = async(start = CoroutineStart.UNDISPATCHED) {
                DownloadDiscovery.resolve(source, { visible }, { true }) { error("retired source") }
            }
            visible = listOf(group(source.copy(nativePlaybackToken = "replacement"), 1))
            held.cancelAndJoin()
            assertNull(changed.await())
        }
    }

    @Test fun competingDebridRowsDoNotBecomeIndependentProvidersByChangingAddon() = runBlocking {
        withTimeout(5_000) {
            val torrents = row(1).copy(isTorrent = true, url = null)
            val usenet = row(2).copy(nzbUrl = "https://nzb.invalid", url = null)
            val gate = CompletableDeferred<Unit>()
            var starts = 0
            val tasks = listOf(torrents, usenet).mapIndexed { i, source ->
                async(start = CoroutineStart.UNDISPATCHED) {
                    DownloadDiscovery.resolve(source, { listOf(group(source, i)) }, { true }) {
                        starts++
                        gate.await()
                        Result.failure(IllegalStateException("unavailable"))
                    }
                }
            }
            assertEquals(1, starts)
            gate.complete(Unit)
            assertTrue(tasks.awaitAll().all { it?.isFailure == true })
            assertEquals(2, starts)
        }
    }

    @Test fun temporaryPlaybackNeverReachesNewDuplicateOrCompletedTransferHandling() = runBlocking {
        val source = row(1).copy(url = null, nzbUrl = "https://index.invalid/one.nzb")
        val groups = listOf(group(source, 1))
        var enqueued = 0
        var closed = 0
        for (address in listOf("http://127.0.0.1:1/nzb/stream?key=private", "https://cdn.invalid/leased")) {
            val result = DownloadDiscovery.resolve(source, { groups }, { true }) {
                Result.success(Playable(address, "Episode", playbackLease = AutoCloseable { closed++ }))
            }
            result?.onSuccess { enqueued++ }
            val explanation = result?.exceptionOrNull()?.message.orEmpty()
            assertTrue(explanation.contains("playback session"))
            assertFalse(explanation.contains(address))
        }
        assertEquals(0, enqueued)
        assertEquals(2, closed)
        for (address in listOf("https://127.0.0.1/stream", "file:///local/media.mkv")) {
            assertTrue(DownloadDiscovery.resolve(source, { groups }, { true }) {
                Result.success(Playable(address, "Episode"))
            }?.isFailure == true)
        }
        val cancelled = async(start = CoroutineStart.UNDISPATCHED) {
            DownloadDiscovery.resolve(source, { groups }, { true }) {
                try { awaitCancellation() } catch (_: CancellationException) {
                    Result.success(Playable("http://127.0.0.1/late", "Episode",
                        playbackLease = AutoCloseable { closed++ }))
                }
            }?.onSuccess { enqueued++ }
        }
        cancelled.cancelAndJoin()
        assertEquals(0, enqueued)
        assertEquals(3, closed)
    }

    @Test fun realUsenetRoutesDistinguishBothCloudRepliesFromLocalAndKeepDirectFiles() = runBlocking {
        val mirror = "https://index.invalid/one.nzb"
        val source = row(1).copy(url = null, nzbUrl = mirror)
        val file = "https://cdn.invalid/episode.mkv"
        val eligible = listOf(group(source, 1))
        var closed = 0
        var cloudChecks = 0
        for (mode in listOf("cached", "existing", "local")) {
            val result = DownloadDiscovery.resolve(source, { eligible }, { true }) {
                val route = requireNotNull(NativeNzbRouting.resolve(
                    listOf(mirror), listOf("nntps://host.invalid:563/2"), emptyList(),
                    setOf(mirror).takeIf { mode == "cached" }, true, isCurrent = { true },
                    local = { _, _ ->
                        if (mode != "local") throw com.vortx.android.usenet.NativeNzbTransport.Unavailable()
                        NativeNzbPlayback("http://127.0.0.1:1/stream", AutoCloseable { closed++ })
                    },
                    torBox = { _, create -> assertFalse(create); cloudChecks++; file }))
                Result.success(Playable(route.url, "Episode", playbackLease = route.lease))
            }
            if (mode == "local") assertTrue(result?.isFailure == true) else {
                val admitted = requireNotNull(result).getOrThrow()
                assertEquals(file, admitted.url)
                assertNull(admitted.playbackLease)
            }
        }
        assertEquals(1, closed)
        assertEquals(2, cloudChecks)
        val direct = row(2)
        val original = Playable(direct.url!!, "Episode", headers = mapOf("Test" to "retained"))
        assertSame(original, DownloadDiscovery.resolve(direct, { listOf(group(direct, 1)) }, { true }) {
            Result.success(original)
        }?.getOrThrow())
        assertEquals(file, DownloadDiscovery.resolve(source, { eligible }, { true }) {
            Result.success(Playable(file, "Episode"))
        }?.getOrThrow()?.url)
    }

    @Test fun bothDetailScreensUseOnlyTheBoundedDownloadPath() {
        fun read(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen"))
            assertTrue(read(path).contains("onDownload = viewModel::download"))
        val body = read("ui/viewmodel/DetailViewModel").substringAfter("fun download(source: StreamSource)")
            .substringBefore("private fun downloadNoticeFor(")
        for (guard in listOf("PlaybackOwnerEpoch.isCurrent(boundaryOwner)", "sourceRequestFence.accepts(request",
                "request.targetId == _selectedEpisodeId.value", "isActionOwnerCurrent(actionOwner)",
                "DebridKeys.credentialRevision.value == revision", "DownloadDiscovery.resolve(source, ::visiblePlayerGroups"))
            assertTrue(guard, body.contains(guard))
        val resolved = body.indexOf("DownloadDiscovery.resolve(")
        val accepted = body.indexOf("resolved.fold(")
        val enqueue = body.indexOf("DownloadManager.download(")
        assertTrue(resolved >= 0 && accepted > resolved && enqueue > accepted)
        assertTrue(body.substring(accepted, enqueue).contains("onSuccess = { playable ->"))
        val failure = body.indexOf("onFailure = { failure ->", startIndex = enqueue)
        val question = body.indexOf("if (failure is PeerDownloadOffer)", startIndex = failure)
        val check = body.indexOf("if (!admitted()) return@fold", startIndex = question)
        val offer = body.indexOf("_peerDownload.value = PeerDownloadPrompt(", startIndex = check)
        val ordinaryFailure = body.indexOf("} else if (current()) _downloadNotice.value = failure.message", startIndex = offer)
        assertTrue(failure > enqueue && question > failure && check > question && offer > check && ordinaryFailure > offer)
        assertTrue(body.substring(question, check).contains("peerChoice === peerRequest && current()"))
        assertFalse(body.substring(failure).contains("DownloadManager.startPeer("))
        for (path in listOf("downloads/DownloadWorker", "downloads/DownloadManager", "player/PlayerScreen"))
            assertFalse(read(path).contains("DownloadDiscovery."))
    }
}
