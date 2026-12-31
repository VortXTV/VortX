package com.vortx.android.player.warm

import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class NextVideoSlotTest {
    private val installed = "https://installed.example/viewer-configuration/manifest.json"
    private val origin = EpisodeOrigin().apply {
        redirect = "https://media.example/m/Show.S01E02.mkv?signature=hidden"
    }
    private val nowPlaying = Playable("https://addon.example/e1", "Episode one", mountIdentity = Any(),
        watchPartyVideoId = "e1")
    private val selected = Playable("https://addon.example/Show.S01E02.mkv?token=private", "Two",
        playbackContext = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "e2", "series", 1, 2,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null)))
    private val incoming = selected.copy(mountIdentity = Any(), watchPartyVideoId = "e2")
    private var clock = 123L
    private var current = true
    private fun slot(value: Playable = selected) = NextVideoSlot("e2", value, 128, installed, nowMs = { clock },
        connection = { _, valid -> origin.connection(valid) })
    private fun NextVideoSlot.start(scope: CoroutineScope, pos: Long = 180_000, dur: Long = 540_000,
        source: Playable = nowPlaying, enabled: Boolean = true) =
        start(scope, source, pos, dur, "VortX", enabled) { current }

    @Test fun onlyTheMatchingSeasonOrdinalCanStartAPreload() = runBlocking {
        val context = selected.playbackContext!!.copy(title = "Dr. Stone", season = 4, episode = 6)
        fun candidate(member: String) = selected.copy(playbackContext = context, url = "https://addon.example/m/" +
            java.net.URLEncoder.encode(member, "UTF-8").replace("+", "%20"))
        val file = "[SubsPlease] Dr. Stone S4 - 06 (1080p) [AB12CD34].mkv"
        origin.redirect = null
        origin.edit = { code(404) } // Inspect the request without creating a playback reader.
        for (bad in listOf(file.replace("S4", "S3"), file.replace("06", "07"), file.replace("Dr. Stone", "Wrong"),
            file.replace(" S4", ""), file.replace("S4", "S3-S4"), file.replace("SubsPlease", "Teaser"),
            file.replace("06", "06-07"), file.replace("AB12CD34", "07"))) {
            slot(candidate(bad)).use { assertNull(bad, it.start(this)) }
        }
        assertTrue(origin.requests.isEmpty())
        slot(candidate(file)).use { requireNotNull(it.start(this)).join() }
        assertEquals(file, origin.requests.single().url.pathSegments.last())
    }

    @Test fun aWatchedTranslationSurvivesPreloadingAndAConflictingRedirectStillBlocksTheLink() = runBlocking {
        val context = selected.playbackContext!!.copy(title = "Frieren Beyond Journey's End", season = 2, episode = 6)
        val name = "Sousou%20no%20Frieren%20S2%20-%2006%20(1080p).mkv"
        val value = incoming.copy(url = "https://addon.example/m/$name", playbackContext = context)
        for (destination in listOf(name, name.replace("06", "07"), name.replace("Frieren", "Other"))) {
            origin.requests.clear()
            origin.redirect = "https://media.example/m/$destination"
            val redirects = EpisodeRedirectConflicts()
            NextVideoSlot("e2", value, 128, installed, watchedSeries = "sousou no frieren",
                connection = { _, valid -> origin.connection(valid) }).use { slot ->
                requireNotNull(slot.start(this, nowPlaying, 180_000, 540_000, "VortX", true,
                    redirects = redirects) { current }).join()
                assertEquals(destination, destination == name, redirects.permits("e2"))
                assertEquals(if (destination == name) 2 else 1, origin.requests.size)
                val lease = slot.adopt(value, true)?.playbackLease
                if (destination == name) requireNotNull(lease).close() else assertNull(lease)
            }
        }
    }

    @Test fun justInsideSixMinutesStartsOnceAndOnlyTheRightMountGetsTheResult() = runBlocking {
        val slot = slot()
        assertNull(slot.start(this, pos = 179_999))
        assertNull(slot.start(this, pos = 0, dur = 90_000))
        assertNull(slot.start(this, dur = 0))
        assertNull(slot.start(this, dur = 180_000))
        assertNull(slot.start(this, source = nowPlaying.copy(watchPartyVideoId = "e2")))
        assertNull(slot.start(this, source = nowPlaying.copy(mountIdentity = null)))
        assertNull(slot.start(this, enabled = false))
        assertEquals(0, origin.requests.size)
        requireNotNull(slot.start(this)).join()
        assertNull(slot.start(this, pos = 181_000))
        assertNull(slot.start(this, pos = 200_000))
        assertEquals(2, origin.requests.size)
        slot.pauseLoading() // A completed buffer is already local.
        val adopted = requireNotNull(slot.adopt(incoming, true))
        val relay = adopted.playbackLease as NextVideoPlayback
        try {
            assertTrue(relay.matches(adopted))
            assertEquals(selected.url, adopted.url)
            assertSame(incoming, slot.adopt(incoming, true))
            slot.close()
            assertTrue(relay.matches(adopted))
            current = false
            assertFalse(relay.matches(adopted))
        } finally { relay.close() }
    }

    @Test fun ownerTurnoverOrMismatchedResolutionNeverAdopts() = runBlocking {
        for (other in listOf(incoming.copy(url = "https://addon.example/other.mkv"),
                incoming.copy(watchPartyVideoId = "e3"), incoming.copy(playbackLease = AutoCloseable {}),
                incoming.copy(isLive = true), incoming.copy(headers = mapOf("Cookie" to "no")),
                incoming.copy(mountIdentity = null), incoming.copy(transportUrl = "https://example.org/"))) {
            val slot = slot()
            requireNotNull(slot.start(this)).join()
            assertSame(other, slot.adopt(other, true))
            assertSame(incoming, slot.adopt(incoming, true))
        }
        val slot = slot()
        requireNotNull(slot.start(this)).join()
        current = false
        assertSame(incoming, slot.adopt(incoming, true))
        current = true
        val disabled = slot()
        requireNotNull(disabled.start(this)).join()
        assertSame(incoming, disabled.adopt(incoming, false))
    }

    @Test fun expiryAllowsOneNewReadAndNeverReplaysLate() = runBlocking {
        val slot = slot()
        requireNotNull(slot.start(this)).join()
        clock += PreparedTransportPolicy.MAX_AGE_MS
        requireNotNull(slot.start(this)).join()
        clock += PreparedTransportPolicy.MAX_AGE_MS
        assertNull(slot.start(this))
        assertSame(incoming, slot.adopt(incoming, true))
        assertEquals(4, origin.requests.size)
    }

    @Test fun refreshOrExitDiscardsUnadoptedVideo() = runBlocking {
        val slot = slot()
        requireNotNull(slot.start(this)).join()
        slot.close()
        assertNull(slot.start(this))
        assertSame(incoming, slot.adopt(incoming, true))
    }

    @Test fun inFlightAdvanceDoesNotWaitForOrResurrectSlowResolver() = runBlocking {
        val opened = CountDownLatch(1)
        val gate = CountDownLatch(1)
        origin.body = { data -> opened.countDown(); gate.await(5, TimeUnit.SECONDS); data }
        val slot = slot()
        val warm = requireNotNull(slot.start(this))
        try {
            assertTrue(opened.await(3, TimeUnit.SECONDS))
            assertSame(incoming, slot.adopt(incoming, true))
        } finally { gate.countDown() }
        warm.join()
        assertNull(slot.start(this))
        assertSame(incoming, slot.adopt(incoming, true))
    }

    @Test fun unsafeRoutesDoNotStartAndFailureCannotPoisonTheSelectedEpisode() = runBlocking {
        for (candidate in listOf(selected.copy(url = "http://addon.example/"),
                selected.copy(isTrailer = true), selected.copy(isTorrent = true), selected.copy(communityJsTransport = true),
                selected.copy(playbackLease = AutoCloseable {}), selected.copy(audioUrl = "https://audio.example/"),
                selected.copy(headers = mapOf("Auth" to "no")), selected.copy(userAgent = "custom"))) {
            assertNull(slot(candidate).start(this))
        }
        assertEquals(0, origin.requests.size)
        origin.edit = { code(404) }
        val slot = slot()
        requireNotNull(slot.start(this)).join()
        assertNull(slot.start(this))
        assertSame(incoming, slot.adopt(incoming, true))
        assertEquals(2, origin.requests.size)
    }

    @Test fun unknownOrActionLinksWaitForPlayAtTheFirstHopAndEveryRedirect() = runBlocking {
        val media = "Show.S01E02.mkv"
        val code = "aY2elURIYQa8xZ2J_hGkta4X9-7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5"
        for (held in listOf("https://addon.example/api/v1/proxy/e.$code.$code/$media",
            "https://addon.example/api/v1/debrid/playback/$code/-/$code/$code/$media",
            "https://addon.example/api/v1/engine/stream/$code", "https://addon.example/resolve/abc/2?token=1", "https://addon.example/playback/hash2",
            "https://addon.example/resolve/realdebrid/key/0/$media", "https://addon.example/play/key/$media",
            "https://addon.example/config/playback/rd/$media", "https://addon.example/queue/transfer/$media",
            "https://addon.example/one-time/abc/$media", "https://addon.example/opaque2",
            "https://addon.example/m/$media?action=play", "https://addon.example/m/$media?apikey=secret",
            "https://addon.example/m/$media?redirect=true",
            "https://addon.example/v1/api/torrents/requestdl?token=k&torrent_id=77&file_id=2",
            "https://addon.example/m/$media?redirect=elsewhere", "https://addon.example/m/%2Fresolve%2F$media",
            "https://addon.example/debrid/$media", "https://real-debrid.example/$media",
            "https://installed.example/m/$media", "https://installed.example:8443/m/$media",
            "https://installed.example/rd/key/0/$media", "https://installed.example/other/key/$media",
            "https://addon.example/m/viewer-configuration.$media", "https://cdn.example/$media?token=viewer-configuration",
            "https://resolve.example/m/$media", "https://playback.example/m/$media",
            "https://192.168.1.5:3000/$media", "http://nas.local:8096/m/$media")) {
            val redirects = EpisodeRedirectConflicts()
            val waiting = incoming.copy(url = held)
            origin.requests.clear()
            slot(waiting).use {
                assertNull(held, it.start(this, nowPlaying, 180_000, 540_000, "VortX", true, redirects = redirects) { true })
                assertTrue(held, origin.requests.isEmpty())
                assertTrue(redirects.permits("e2"))
                assertSame(waiting, it.adopt(waiting, true))
            }
            origin.redirect = held
            slot().use {
                requireNotNull(it.start(this, nowPlaying, 180_000, 540_000, "VortX", true, redirects = redirects) { true }).join()
                assertEquals(held, listOf(selected.url), origin.requests.map { r -> r.url.toString() })
                assertTrue(held, redirects.permits("e2"))
                assertSame(held, incoming, it.adopt(incoming, true))
            }
        }
    }

    @Test fun aFreshDeliveryHostAndNewQueryFlagsWaitUntilPlay() = runBlocking {
        for (link in listOf("https://rotated.example/m/Show.S01E02.mkv", "https://addon.example:8443/m/Show.S01E02.mkv",
            "https://addon.example/m/Show.S01E02.mkv?download", "https://addon.example/m/Show.S01E02.mkv?name=&key=abc",
            "https://addon.example/v/abc/master.m3u8", "https://addon.example/play/98765432")) {
            val waiting = incoming.copy(url = link)
            slot(waiting).use {
                assertNull(link, it.start(this))
                assertTrue(origin.requests.isEmpty())
                assertSame(waiting, it.adopt(waiting, true))
            }
        }
    }

    @Test fun withoutTheCurrentInstallationBaseOnlyTheActualAdvanceCanOpenTheLink() = runBlocking {
        for (base in listOf(null, "", "stored-identity", "unrecognised://origin")) {
            NextVideoSlot("e2", selected, 128, base, connection = { _, valid -> origin.connection(valid) }).use {
                assertNull(it.start(this))
                assertTrue(origin.requests.isEmpty())
                assertSame(incoming, it.adopt(incoming, true))
            }
        }
    }

    @Test fun aContradictoryRedirectBlocksTheOriginalDecoderRouteToo() = runBlocking {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "e2", "series", 1, 2,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null))
        val target = incoming.copy(url = "https://addon.example/Show.S01E02.mp4?s=1&e=2", playbackContext = context)
        for (destination in listOf("file?s=1&e=3", "file?s=1&e=2&filename=Show.S01E03.mp4",
            "file?file=Show.S01E02.mp4&FILE=Show.S01E03.mp4", "file?path=Show%20Season%201%20Episode%203.mp4",
            "Show.S01E03.mp4", "Show.S01.E03.mp4", "Show.S01EP03.mp4", "S01/E03.mkv", "S01E02/E03.mkv", "resolve/id/3", "file?episode=3")) {
            origin.requests.clear()
            origin.redirect = "https://media.example/$destination"
            val pending = slot(target)
            val redirects = EpisodeRedirectConflicts()
            requireNotNull(pending.start(this, nowPlaying, 180_000, 540_000, "VortX", true,
                redirects = redirects) { current }).join()
            assertFalse(destination, redirects.permits("e2"))
            assertTrue(redirects.permits("e3"))
            val retry = slot(target)
            assertNull(retry.start(this, nowPlaying, 180_000, 540_000, "VortX", true,
                redirects = redirects) { current })
            assertNull(destination, retry.adopt(target, true))
            assertNull(destination, pending.adopt(target, true))
            assertNull(destination, pending.adopt(target, false))
            assertEquals(destination, 1, origin.requests.size)
        }
        assertNull(slot(target).adopt(target.copy(transportUrl = "https://media.example/file?s=1&e=3"), true))
        origin.redirect = "https://media.example/file?s=1&e=2&filename=Show.S01E02.mp4"
        origin.edit = { code(503) }
        val miss = slot(target)
        requireNotNull(miss.start(this)).join()
        assertSame(target, miss.adopt(target, true))
    }

    @Test fun anAdvanceCannotRaceTheClosureOfAKnownContradictoryRedirect() = runBlocking {
        val closing = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "e2", "series", 1, 2,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null))
        val target = incoming.copy(playbackContext = context)
        origin.redirect = "https://media.example/file?s=1&e=3"
        val client = okhttp3.OkHttpClient.Builder().addInterceptor { chain ->
            val response = origin.client.interceptors.single().intercept(chain)
            val body = response.body
            response.newBuilder().body(object : okhttp3.ResponseBody() {
                override fun contentType() = body.contentType()
                override fun contentLength() = body.contentLength()
                override fun source() = body.source()
                override fun close() {
                    closing.countDown()
                    finished.await(5, TimeUnit.SECONDS)
                    body.close()
                }
            }).build()
        }.build()
        val pending = NextVideoSlot("e2", target, 128, installed, connection = { _, valid ->
            NextVideoRequests("test", client, valid)
        })
        val job = requireNotNull(pending.start(this))
        try {
            assertTrue(closing.await(3, TimeUnit.SECONDS))
            pending.pauseLoading()
            assertNull(pending.adopt(target, true))
        } finally { finished.countDown(); job.join() }
    }

    @Test fun childCancellationAbortsThePendingResolverAndNeverFollowsItsRedirect() = cancelRead(false)
    @Test fun goingOfflineStopsAnUnclaimedRead() = cancelRead(true)

    private fun cancelRead(offline: Boolean) = runBlocking {
        val entered = CountDownLatch(1)
        val cancelled = CountDownLatch(1)
        var count = 0
        val client = okhttp3.Call.Factory { request ->
            count++
            val call = origin.client.newCall(request)
            object : okhttp3.Call by call {
                override fun clone(): okhttp3.Call = call.clone()
                override fun execute(): okhttp3.Response {
                    entered.countDown()
                    cancelled.await(5, TimeUnit.SECONDS)
                    return call.execute()
                }
                override fun cancel() {
                    call.cancel()
                    cancelled.countDown()
                }
            }
        }
        val slot = NextVideoSlot("e2", selected, 128, installed, connection = { _, valid ->
            NextVideoRequests("test", client, valid)
        })
        val job = requireNotNull(slot.start(this))
        try {
            assertTrue(entered.await(3, TimeUnit.SECONDS))
            if (offline) slot.pauseLoading() else job.cancel()
            assertTrue("the blocked call must be cancelled before completing", cancelled.await(1, TimeUnit.SECONDS))
            job.join()
            assertEquals(1, count)
            assertSame(incoming, slot.adopt(incoming, true))
        } finally { slot.close() }
    }

    @Test fun aShortSignedLinkUsesItsLastRefreshNearTheHandoff() = runBlocking {
        for (lifetime in listOf(150_000L, 180_000L)) {
            val large = EpisodeOrigin((9 shl 20) + 128)
            var wall = 1_750_000_000_000L
            val slot = NextVideoSlot("e2", selected, null, installed, nowMs = { clock }, wallMs = { wall },
                connection = { _, valid -> large.connection(valid) })
            large.redirect = "https://media.example/Show.S01E02.mkv?expires=${wall + lifetime}"
            requireNotNull(slot.start(this)).join()
            wall += 240_000
            clock += 240_000
            assertNull("don't spend the only renewal too early", slot.start(this, pos = 420_000))
            wall += 100_000
            clock += 100_000
            large.redirect = "https://media.example/Show.S01E02.mkv?expires=${wall + lifetime}"
            requireNotNull(slot.start(this, pos = 520_000)).join()
            clock += 20_000
            wall += 20_000
            val mounted = requireNotNull(slot.adopt(incoming, true))
            assertTrue(mounted.playbackLease is NextVideoPlayback)
            mounted.playbackLease?.close()
            assertEquals(2, large.requests.count { it.url.host == "addon.example" })
        }
    }

    @Test fun deviceSleepCountsTowardMaximumAgeEvenWhenElapsedClockStandsStill() = runBlocking {
        var wall = 1_750_000_000_000L
        val slot = NextVideoSlot("e2", selected, null, installed, nowMs = { clock }, wallMs = { wall },
            connection = { _, valid -> origin.connection(valid) })
        requireNotNull(slot.start(this)).join()
        wall += PreparedTransportPolicy.MAX_AGE_MS
        assertSame(incoming, slot.adopt(incoming, true))
    }

    @Test fun pendingAccessIsCheckedAcrossTheRedirectAndDetachedAfterAdoption() = runBlocking {
        var pending = true
        val failed = NextVideoSlot("e2", selected, null, installed, connection = { _, valid ->
            val client = okhttp3.OkHttpClient.Builder()
            val responder = origin.client.interceptors.single()
            client.addInterceptor { chain ->
                responder.intercept(chain).also { pending = false }
            }
            NextVideoRequests("test", client.build(), valid)
        })
        requireNotNull(failed.start(this, nowPlaying, 180_000, 540_000, "VortX", true, { pending }) { true }).join()
        assertSame(incoming, failed.adopt(incoming, true))
        assertEquals(1, origin.requests.size)
        pending = true
        val next = slot()
        requireNotNull(next.start(this, nowPlaying, 180_000, 540_000, "VortX", true, { pending }) { current }).join()
        val player = requireNotNull(next.adopt(incoming, true))
        pending = false
        val lease = player.playbackLease as NextVideoPlayback
        try {
            assertTrue(lease.matches(player))
            current = false
            assertFalse(lease.matches(player))
        } finally { lease.close() }
    }

    @Test fun anotherEpisodeCannotPreloadTheExactCurrentlyPlayingFile() = runBlocking {
        val pending = slot()
        try {
            assertNull(pending.start(this, source = nowPlaying.copy(url = selected.url)))
            assertTrue(origin.requests.isEmpty())
        } finally { pending.close() }
    }

    @Test fun partialThirtySecondLinkLeavesThePlayerOnItsOriginalRoute() = runBlocking {
        val large = EpisodeOrigin((9 shl 20) + 128)
        var wall = 1_750_000_000_000L
        val slot = NextVideoSlot("e2", selected, null, installed, nowMs = { clock }, wallMs = { wall },
            connection = { _, valid -> large.connection(valid) })
        for (remaining in 360_000L downTo 5_000L step 5_000L) {
            large.redirect = "https://media.example/Show.S01E02.mkv?expires=${wall + 30_000L}"
            slot.start(this, pos = 540_000L - remaining)?.join()
            clock += 5_000L
            wall += 5_000L
        }
        clock += 6_000L
        wall += 6_000L
        val accepted = requireNotNull(slot.adopt(incoming, true))
        try {
            assertSame(incoming, accepted)
            assertNull(accepted.transportUrl)
            assertEquals(1, large.requests.count { it.url.host == "addon.example" })
        } finally { accepted.playbackLease?.close() }
    }

    @Test fun aSameLengthDifferentEditionCannotReplaceThePreloadedFileOnRenewal() = runBlocking {
        for (changed in listOf("validator", "prefix", "suffix")) {
            val large = EpisodeOrigin((9 shl 20) + 128)
            var wall = 1_750_000_000_000L
            val slot = NextVideoSlot("e2", selected, null, installed, nowMs = { clock }, wallMs = { wall },
                connection = { _, valid -> large.connection(valid) })
            large.redirect = "https://media.example/Show.S01E02.mkv?expires=${wall + 180_000L}"
            requireNotNull(slot.start(this)).join()
            wall += 340_000
            clock += 340_000
            when (changed) {
                "validator" -> large.edit = { header("ETag", "\"different\"") }
                "prefix" -> large.data[35]++
                "suffix" -> large.data[large.data.lastIndex]++
            }
            large.redirect = "https://media.example/Show.S01E02.mkv?expires=${wall + 180_000L}"
            requireNotNull(slot.start(this, pos = 520_000)).join()
            val next = requireNotNull(slot.adopt(incoming, true))
            try {
                assertSame(incoming, next)
                assertNull(next.transportUrl)
                assertEquals(2, large.requests.count { it.url.host == "addon.example" })
            } finally { next.playbackLease?.close() }
        }
    }
}
