package com.vortx.android.debrid

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.AddonUsenetStore
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.UsenetProviderRead
import com.vortx.android.usenet.UsenetProviderServer
import com.vortx.android.usenet.UsenetProviderServerList
import com.vortx.android.usenet.UsenetPlaybackProviders
import com.vortx.android.usenet.NativeNzbRouting
import com.vortx.android.usenet.NativeNzbTransport
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * The TorBox usenet wait: an explicit play follows an uncached NZB's TorBox job with live progress instead of giving
 * up after the bounded half-minute check. Every request goes to a 127.0.0.1 fixture; nothing reaches TorBox.
 */
class TorBoxUsenetWaitTest {
    private val fixture = TorBoxFixture()

    @After
    fun closeFixture() = fixture.close()

    @Test fun soleWrongEpisodeNeedsAnExplicitAddonMapping() = runBlocking {
        fixture.listed = true
        fixture.readyAt = 0
        val resolver = fixture.resolver()
        val episode = DebridResolver.Episode(2, 35)
        assertTrue(runCatching { resolver.resolveUsenet(fixture.nzb, fixture.hash, episode = episode) }.isFailure)
        assertTrue(fixture.paths.none { it.contains("requestdl") })
        assertEquals("https://cdn.fixture.invalid/video.mkv", resolver.resolveUsenet(fixture.nzb, fixture.hash,
            fileMustInclude = "S02E34", episode = episode))
    }

    @Test fun explicitEpisodeMappingCanTargetTheProviderPathOrShortName() = runBlocking {
        fixture.listed = true
        fixture.readyAt = 1
        fixture.path = "Group/Show - 027.mkv"
        for (pattern in listOf("/^Group/Show - 027[.]mkv$/i", "^Show - 027[.]mkv$")) {
            val link = fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash, fileMustInclude = pattern,
                episode = DebridResolver.Episode(2, 35))
            assertEquals("https://cdn.fixture.invalid/video.mkv", link)
        }
    }

    @Test fun completedFlagsDoNotOverrideARejectedUsenetJob() = runBlocking {
        fixture.listed = true
        fixture.readyAt = 0
        fixture.jobState = "failed"
        assertTrue(runCatching { fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash) }.isFailure)
        assertTrue(fixture.paths.none { it.contains("requestdl") })
    }

    @Test fun disconnectedCreateStaysSingleDispatch() = runBlocking {
        fixture.createStatus = 0
        assertTrue(runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash) }.isFailure)
        assertEquals(1, fixture.paths.count { it.startsWith("createusenetdownload?") })
    }

    @Test fun providerCooldownUsesOnlyTheBoundedHintOnRateLimitedResponses() = runBlocking {
        for ((status, hint, delay) in listOf(
            Triple(429, "12", 12_000L),
            Triple(429, Long.MAX_VALUE.toString(), ProviderCircuitBreaker.MAX_COOLDOWN_MS),
            Triple(429, "unusable", null),
            Triple(503, "18", 18_000L),
            Triple(422, "44", null),
        )) {
            fixture.reset()
            fixture.createStatus = status
            fixture.createRetryAfter = hint
            assertTrue(runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash) }.isFailure)
            val failure = ProviderCircuitBreaker.shared.status(DebridService.TOR_BOX.id, fixture.hash).lastFailure
            assertEquals(ProviderCircuitBreaker.FailureReason.HttpStatus(status), failure?.reason)
            assertEquals(delay, failure?.retryAfterMs)
            assertEquals(1, fixture.paths.count { it.startsWith("createusenetdownload?") })
        }
    }

    @Test fun anExplicitDelayOnAPollKeepsTheJobAndStopsEvenDuringOfflineGrace() = runBlocking {
        for (status in listOf(429, 503)) {
            fixture.reset()
            fixture.readyAt = 3
            fixture.blips = setOf(2)
            fixture.blipStatus = status
            fixture.pollRetryAfter = "14"
            val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
            val resolver = fixture.resolver()
            suspend fun play() = resolver.resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(updates))
            assertTrue(runCatching { play() }.isFailure)
            val failure = ProviderCircuitBreaker.shared.status(DebridService.TOR_BOX.id, fixture.hash).lastFailure
            assertEquals(ProviderCircuitBreaker.FailureReason.HttpStatus(status), failure?.reason)
            assertEquals(14_000L, failure?.retryAfterMs)
            assertTrue(runCatching { play() }.isFailure)
            assertEquals(2, fixture.looks.get())
            assertEquals(1, fixture.paths.count { it.startsWith("createusenetdownload?") })
        }
    }

    @Test fun redirectOrImmediateServiceRetryCannotReplayACreate() = runBlocking {
        for (status in listOf(302, 307, 308, 408, 503)) {
            fixture.reset()
            fixture.createStatus = status
            assertTrue(runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash) }.isFailure)
            assertEquals("one exchange at $status", 1, fixture.paths.count { it.startsWith("createusenetdownload?") })
            assertTrue(fixture.paths.none { it.startsWith("unexpected?") })
        }
    }

    @Test fun uncertainSubmissionHoldsAcrossASecondGestureButOwnedPlaybackStillWorks() = runBlocking {
        fixture.createStatus = 0
        repeat(2) {
            assertTrue(runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash) }.isFailure)
        }
        assertEquals(1, fixture.paths.count { it.startsWith("createusenetdownload?") })
        fixture.listed = true
        fixture.readyAt = 0
        assertEquals("https://cdn.fixture.invalid/video.mkv", fixture.resolver().resolveUsenet(fixture.nzb, fixture.hash))
        assertEquals(1, fixture.paths.count { it.startsWith("createusenetdownload?") })
    }

    @Test fun exactUsenetRenewalRejectsAReplacementBeforeRequestingTheLink() = runBlocking {
        fixture.listed = true
        fixture.readyAt = 0
        val resolver = fixture.resolver()
        val proof = withProviderSource({ true }, "profile") {
            resolver.resolveUsenet(fixture.nzb, fixture.hash)
            checkNotNull(kotlinx.coroutines.currentCoroutineContext()[ProviderSource]?.renewal)
        }
        fixture.paths.clear()
        withProviderSource({ true }, "profile") {
            assertEquals("https://cdn.fixture.invalid/video.mkv",
                resolver.renewPlaying(proof, true, listOf(fixture.hash), null, null, null))
            val original = fixture.hash
            fixture.hash = "b".repeat(32)
            assertTrue(runCatching { resolver.renewPlaying(proof, true, listOf(original), null, null, null) }.isFailure)
        }
        assertEquals(1, fixture.paths.count { it.startsWith("requestdl?") })
        assertEquals(2, fixture.paths.count { it.startsWith("mylist?id=42") })
        assertEquals(0, fixture.creates.get())
    }

    // ---- progress ----

    @Test
    fun progressReadsTorBoxStatePercentAndTimeLeft() {
        val downloading = TorBoxUsenetProgress.observe("Downloading", 0.256, 125.0, ready = false)
        assertEquals(TorBoxUsenetProgress.Stage.DOWNLOADING, downloading.stage)
        assertEquals(25, downloading.percent)
        assertEquals(125, downloading.secondsRemaining)
        for (state in listOf("queued", "fetching", "paused")) {
            assertEquals(state, TorBoxUsenetProgress.Stage.QUEUED, TorBoxUsenetProgress.observe(state, null, null, false).stage)
        }
        for (state in listOf("verifying", "repairing", "extracting", "processing", "completed")) {
            assertEquals(state, TorBoxUsenetProgress.Stage.FINISHING, TorBoxUsenetProgress.observe(state, 1.0, null, false).stage)
        }
        val ready = TorBoxUsenetProgress.observe("cached", 0.2, 40.0, ready = true)
        assertEquals(TorBoxUsenetProgress.Stage.READY, ready.stage)
        assertEquals(100, ready.percent)
        assertNull(ready.secondsRemaining)
    }

    @Test
    fun everyTorBoxFailureStateEndsTheWait() {
        for (state in listOf("failed", "failed (encrypted)", "failed (uploading)", "missing", "reported missing", "error", "cancelled")) {
            assertTrue(state, TorBoxUsenetProgress.isTerminalFailure(state))
            assertEquals(state, TorBoxUsenetProgress.Stage.FAILED, TorBoxUsenetProgress.observe(state, 0.5, 30.0, false).stage)
        }
        assertFalse(TorBoxUsenetProgress.isTerminalFailure("downloading"))
        assertFalse(TorBoxUsenetProgress.isTerminalFailure(null))
    }

    @Test
    fun progressComparesFractionValuesAndHashesEqualWaitsTogether() {
        fun progress(fraction: Double?) =
            TorBoxUsenetProgress.of(TorBoxUsenetProgress.Stage.DOWNLOADING, fraction, 45)

        val first = progress(0.256)
        val same = progress("0.256".toDouble())
        assertEquals(first, same)
        assertEquals(first.hashCode(), same.hashCode())
        assertFalse(first == progress(0.257))
        assertFalse(first == progress(null))
        assertEquals(progress(null), progress(Double.NaN))
        assertEquals(progress(-0.0), progress(0.0))
        assertEquals(progress(-0.0).hashCode(), progress(0.0).hashCode())
    }

    @Test
    fun odditiesAreClampedOrLeftOut() {
        assertEquals(100, TorBoxUsenetProgress.observe("downloading", 1.7, null, false).percent)
        assertEquals(0, TorBoxUsenetProgress.observe("downloading", -0.2, null, false).percent)
        assertNull(TorBoxUsenetProgress.observe("downloading", Double.NaN, null, false).fraction)
        for (eta in listOf(0.0, -4.0, 9_000_000.0)) {
            assertNull("eta $eta", TorBoxUsenetProgress.observe("downloading", 0.1, eta, false).secondsRemaining)
        }
        assertEquals(TorBoxUsenetProgress.Stage.DOWNLOADING, TorBoxUsenetProgress.observe("something new", 0.3, null, false).stage)
        assertEquals(TorBoxUsenetProgress.Stage.QUEUED, TorBoxUsenetProgress.observe(null, null, null, false).stage)
    }

    // ---- board ----

    @Test
    fun boardShowsProgressThenReadyAndIgnoresStaleWaits() {
        val board = TorBoxUsenetWaitBoard()
        val owner = "owner-a"
        val key = TorBoxUsenetWait.key("https://indexer.invalid/get/1", "Fixture-Hash")
        assertEquals("fixture-hash", key)
        assertEquals("717fcb83be64de10c3453acf1bce296f", TorBoxUsenetWait.key("https://indexer.invalid/get/1", null))
        assertEquals("09209693f5e2c35bab6c0c1efc31a316", TorBoxUsenetWait.key("https://indexer.invalid/α/雪?x=1+2", null))
        val first = board.begin(key, owner)
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status(key, owner))
        val progress = TorBoxUsenetProgress.observe("downloading", 0.4, 60.0, false)
        first.onUpdate(TorBoxUsenetWait.Update.Progress(progress))
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(progress), board.status(key, owner))
        assertTrue(board.isWaiting(key, owner))
        first.onUpdate(TorBoxUsenetWait.Update.Ready)
        assertEquals(TorBoxUsenetWaitBoard.Status.Ready, board.status(key, owner))
        first.onUpdate(TorBoxUsenetWait.Update.Progress(progress))
        assertEquals("a late progress line never takes the offer away", TorBoxUsenetWaitBoard.Status.Ready, board.status(key, owner))
        first.onUpdate(TorBoxUsenetWait.Update.Ended)
        assertEquals("an ended wait keeps its final word", TorBoxUsenetWaitBoard.Status.Ready, board.status(key, owner))
        board.stop(key, owner)
        assertEquals("Back after ready keeps the offer to play", TorBoxUsenetWaitBoard.Status.Ready, board.status(key, owner))

        val second = board.begin(key, owner)
        assertTrue("a new wait for the same release replaces the old one", first.token.isStopped)
        first.onUpdate(TorBoxUsenetWait.Update.Failed)
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status(key, owner))
        board.stop(key, owner)
        assertTrue(second.token.isStopped)
        assertEquals(TorBoxUsenetWaitBoard.Status.Stopped, board.status(key, owner))
        second.onUpdate(TorBoxUsenetWait.Update.Ready)
        assertEquals("a stopped wait cannot publish", TorBoxUsenetWaitBoard.Status.Stopped, board.status(key, owner))
        board.begin(key, owner)
        board.clear(key, owner)
        assertNull(board.status(key, owner))
        assertFalse(board.isWaiting(key, owner))
    }

    @Test
    fun boardKeepsEveryFinalWordThroughBackAndForgetsAWaitThatEndedWithoutOne() {
        val board = TorBoxUsenetWaitBoard()
        val owner = "owner-a"
        val last = TorBoxUsenetProgress.observe("downloading", 0.3, null, false)
        for ((update, status) in listOf(
            TorBoxUsenetWait.Update.StillPreparing(last) to TorBoxUsenetWaitBoard.Status.StillPreparing(last),
            TorBoxUsenetWait.Update.Failed to TorBoxUsenetWaitBoard.Status.Failed,
        )) {
            val wait = board.begin("release", owner)
            wait.onUpdate(update)
            board.stop("release", owner)
            assertEquals("Back keeps $status", status, board.status("release", owner))
            wait.onUpdate(TorBoxUsenetWait.Update.Ended)
            assertEquals("an end keeps $status", status, board.status("release", owner))
        }
        val ended = board.begin("release", owner)
        ended.onUpdate(TorBoxUsenetWait.Update.Ended)
        assertNull("a wait that ended without a word from TorBox is forgotten", board.status("release", owner))
    }

    @Test
    fun boardNeverShowsOneAccountsWaitToAnother() = runBlocking {
        val board = TorBoxUsenetWaitBoard()
        val a = "owner-a"
        val b = "owner-b"
        val first = board.begin("release", a)
        assertNull(board.status("release", b))
        assertFalse(board.isWaiting("release", b))
        board.stop("release", b)
        board.clear("release", b)
        assertFalse("another account can neither stop nor clear it", first.token.isStopped)
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status("release", a))
        assertEquals(emptyMap<String, TorBoxUsenetWaitBoard.Status>(), board.statuses(b).first())
        assertEquals(mapOf("release" to TorBoxUsenetWaitBoard.Status.Waiting(null)), board.statuses(a).first())

        val other = board.begin("another", b)
        assertTrue("a wait under another account forgets the earlier account's waits", first.token.isStopped)
        assertNull(board.status("release", a))
        first.onUpdate(TorBoxUsenetWait.Update.Ready)
        assertNull(board.status("release", a))
        assertEquals(TorBoxUsenetWaitBoard.Status.Waiting(null), board.status("another", b))
        board.clearAll()
        assertTrue(other.token.isStopped)
        assertNull(board.status("another", b))

        val owner = DebridOwnerToken(DebridOwnerScope.Account("account-a"), generation = 3)
        assertEquals("account:account-a#3", TorBoxUsenetWaitBoard.ownerTag(owner))
    }

    private suspend fun DebridResolver.resolveAsUser(
        nzb: String, hash: String, allowCreate: Boolean = true, wait: TorBoxUsenetWait? = null,
        onCreateAcknowledged: () -> Unit = {},
    ) = withProviderPlay({ true }) {
        resolveUsenet(nzb, hash, allowCreate = allowCreate, wait = wait, onCreateAcknowledged = onCreateAcknowledged)
    }

    private fun installedCandidate(servers: List<String> = emptyList()) = DebridCoordinator.DebridCandidate(
        nzbUrl = fixture.nzb, usenetKnownHash = fixture.hash,
        source = StreamSource("row", "Same", "Movie", nzbUrl = fixture.nzb, usenetServers = servers,
            sourceInstallation = SourceInstallation("slot")),
    )

    private val savedProviders = object : UsenetPlaybackProviders {
        override fun snapshot(owner: DebridOwnerToken?) = UsenetProviderRead.Available(requireNotNull(owner),
            UsenetProviderServerList(servers = listOf(UsenetProviderServer(name = "Primary", host = "own.invalid",
                port = 563, username = "fixture", password = "fixture", maxConnections = 2, useSSL = true))), 1L)
        override fun isCurrent(owner: DebridOwnerToken, expectedRevision: Long) = expectedRevision == 1L
    }

    @Test fun disabledRoutesCannotProbeFallbackOrCreateEvenWithACacheHint() = runBlocking {
        for (mask in 0..7) for (cached in listOf(true, false)) {
            fixture.reset()
            val routes = AddonUsenetRoutes((mask and 1) != 0, (mask and 2) != 0, (mask and 4) != 0)
            val store = AddonUsenetStore({ routes.encode() }, { _, _ -> false })
            val localAttempts = AtomicInteger()
            val transport = NativeNzbTransport(serverBase = { localAttempts.incrementAndGet(); null })
            val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys, usenetProviderStore = savedProviders,
                nzbTransport = transport, protectedRuntime = null, addonRoutes = store)
            val candidate = installedCandidate(listOf("nntps://addon.invalid:563/4"))
            val result = runCatching {
                withProviderPlay({ true }) {
                    coordinator.resolvePlaybackRef(candidate, confirmedUsenetURLs = if (cached) setOf(fixture.nzb) else null,
                        permitsUsenetFallbackCreate = true)
                }
            }.getOrNull()
            assertNull(result)
            assertEquals(listOf(routes.addon, routes.saved).count { it }, localAttempts.get())
            assertEquals(routes.torBox, fixture.paths.isNotEmpty())
            assertEquals(0, fixture.creates.get())
        }
    }

    @Test fun legacyCloudAndNormalRenewalNeverBypassDisabledOrReplacedRoutes() = runBlocking {
        for (native in listOf(true, false)) {
            fixture.reset()
            fixture.listed = true
            fixture.readyAt = 0
            var setting = AddonUsenetRoutes().encode()
            val store = AddonUsenetStore({ setting }) { _, value -> setting = value; true }
            val resolver = fixture.resolver()
            val coordinator = DebridCoordinator(resolver, fixture.keys, nativeUsenetEnabled = native,
                protectedRuntime = null, addonRoutes = store)
            val (ref, proof) = withProviderSource({ true }, "profile") {
                val result = requireNotNull(coordinator.resolvePlaybackRef(installedCandidate()))
                result to requireNotNull(kotlinx.coroutines.currentCoroutineContext()[ProviderSource]?.renewal)
            }
            fixture.paths.clear()
            withProviderSource({ true }, "profile") {
                assertTrue(runCatching {
                    resolver.renewPlaying(proof, true, listOf(fixture.hash), null, null, null, "other")
                }.isFailure)
            }
            assertTrue(store.save(requireNotNull(store.capture("slot")), AddonUsenetRoutes(torBox = false)))
            assertTrue(coordinator.resumePlaybackURL(ref, ref.url, null).url.isEmpty())
            assertNull(runCatching { coordinator.resolvePlaybackRef(installedCandidate()) }.getOrNull())
            assertTrue(store.save(requireNotNull(store.capture("slot")), AddonUsenetRoutes()))
            withProviderSource({ true }, "profile") {
                assertTrue(runCatching {
                    resolver.renewPlaying(proof, true, listOf(fixture.hash), null, null, null, "slot")
                }.isFailure)
            }
            assertTrue(fixture.paths.isEmpty())
            ref.progressiveSession?.close()
        }
    }

    @Test fun anOldTapCannotInheritAnEnabledCloudRouteOrReviveAfterTheSettingReturns() = runBlocking {
        for (native in listOf(true, false)) {
            fixture.reset()
            var setting = "110"
            val store = AddonUsenetStore({ setting }) { _, value -> setting = value; true }
            val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys, nativeUsenetEnabled = native,
                protectedRuntime = null, addonRoutes = store)
            val disabledTap = requireNotNull(store.capture("slot"))
            assertTrue(store.save(disabledTap, AddonUsenetRoutes()))
            val oldEnabled = requireNotNull(store.capture("slot"))
            assertTrue(store.save(oldEnabled, disabledTap.routes))
            assertTrue(store.save(requireNotNull(store.capture("slot")), AddonUsenetRoutes()))
            val other = requireNotNull(store.capture("another"))
            for (tap in listOf(disabledTap, oldEnabled, other)) {
                kotlinx.coroutines.withContext(tap) {
                    withProviderPlay({ true }) {
                        assertNull(runCatching { coordinator.resolvePlaybackRef(installedCandidate(),
                            permitsUsenetFallbackCreate = true) }.getOrNull())
                    }
                }
            }
            assertTrue(fixture.paths.isEmpty())
            assertEquals(0, fixture.creates.get())
        }
    }

    @Test fun changedRulesDuringCloudReadCannotIssueTheNextRequest() = runBlocking {
        fixture.listed = true
        fixture.readyAt = 0
        var value = "111"
        val store = AddonUsenetStore({ value }) { _, next -> value = next; true }
        val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys, protectedRuntime = null, addonRoutes = store)
        fixture.beforeResponse = {
            store.save(requireNotNull(store.capture("slot")), AddonUsenetRoutes(torBox = false))
        }
        assertNull(runCatching { coordinator.resolvePlaybackRef(installedCandidate()) }.getOrNull())
        assertEquals(1, fixture.paths.size)
        assertFalse(fixture.paths.any { it.startsWith("requestdl") || it.startsWith("create") })
    }

    @Test fun blockedAddonLoginCannotTurnExplicitPlayOrACacheHintIntoANewJob() = runBlocking {
        for (native in listOf(true, false)) {
            fixture.reset()
            val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys, nativeUsenetEnabled = native)
            val candidate = DebridCoordinator.DebridCandidate(nzbUrl = fixture.nzb, usenetKnownHash = fixture.hash,
                usenetServers = listOf("nntp://viewer:secret@old.invalid:119/4"))
            fixture.readyAt = 1
            for (cached in listOf(null, setOf(fixture.nzb))) {
                val outcome = runCatching {
                    withProviderPlay({ true }) {
                        coordinator.resolvePlaybackRef(candidate, confirmedUsenetURLs = cached, permitsUsenetFallbackCreate = true)
                    }
                }
                assertNull(outcome.getOrNull())
                val error = outcome.exceptionOrNull() as? NativeNzbTransport.Unavailable
                assertEquals("secure_login_required", error?.reason)
                assertFalse(fixture.paths.any { it.startsWith("create") || it.startsWith("requestdl") })
            }
            fixture.listed = true
            val existing = withProviderPlay({ true }) {
                coordinator.resolvePlaybackRef(candidate, confirmedUsenetURLs = setOf(fixture.nzb), permitsUsenetFallbackCreate = true)
            }
            assertEquals("https://cdn.fixture.invalid/video.mkv", existing?.url)
            assertEquals(0, fixture.creates.get())
        }
    }

    @Test fun omittedAddonOnLegacyAndUnavailableNativeAreReuseOnlyEvenOnExplicitPlay() = runBlocking {
        for (native in listOf(false, true)) for (cached in listOf(false, true)) {
            fixture.reset()
            val candidate = DebridCoordinator.DebridCandidate(nzbUrl = fixture.nzb, usenetKnownHash = fixture.hash,
                usenetServers = listOf("nntps://news.invalid:563/4"))
            val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys, nativeUsenetEnabled = native)
            suspend fun explicit() = withProviderPlay({ true }) {
                coordinator.resolvePlaybackRef(candidate, confirmedUsenetURLs = if (cached) setOf(fixture.nzb) else null,
                    permitsUsenetFallbackCreate = true)
            }
            fixture.readyAt = 1
            assertNull(runCatching { explicit() }.getOrNull())
            assertEquals(0, fixture.creates.get())
            fixture.listed = true
            assertEquals("https://cdn.fixture.invalid/video.mkv", explicit()?.url)
            assertEquals(0, fixture.creates.get())
        }
    }

    @Test fun cloudOnlyExplicitPlayStillStartsExactlyOneJob() = runBlocking {
        for (native in listOf(false, true)) {
            fixture.reset()
            val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys, nativeUsenetEnabled = native)
            val candidate = DebridCoordinator.DebridCandidate(nzbUrl = fixture.nzb, usenetKnownHash = fixture.hash)
            fixture.readyAt = 1
            val play = withProviderPlay({ true }) { coordinator.resolvePlaybackRef(candidate,
                confirmedUsenetURLs = setOf(fixture.nzb), permitsUsenetFallbackCreate = true) }
            assertEquals("https://cdn.fixture.invalid/video.mkv", play?.url)
            assertEquals(1, fixture.creates.get())
        }
    }

    @Test fun automaticCloudPicksOnlyReuseAnExistingJobEvenWithACacheHint() = runBlocking {
        val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys)
        val candidate = DebridCoordinator.DebridCandidate(nzbUrl = fixture.nzb, usenetKnownHash = fixture.hash)
        fixture.readyAt = 1
        for (cached in listOf(null, setOf(fixture.nzb))) {
            val attempt = runCatching { coordinator.resolvePlaybackRef(candidate, confirmedUsenetURLs = cached) }
            assertNull(attempt.getOrNull())
            assertEquals(0, fixture.creates.get())
            assertFalse(fixture.paths.any { it.startsWith("create") || it.startsWith("requestdl") })
        }
        fixture.listed = true
        assertEquals("https://cdn.fixture.invalid/video.mkv", coordinator.resolvePlaybackRef(candidate)?.url)
        assertEquals(0, fixture.creates.get())
    }

    @Test fun aSecondPlayReusesTheJobAndAnUnmatchedPatternNeverMintsALink() = runBlocking {
        fixture.readyAt = 1
        val resolver = fixture.resolver()
        repeat(2) { assertEquals("https://cdn.fixture.invalid/video.mkv", resolver.resolveAsUser(fixture.nzb, fixture.hash)) }
        assertEquals(1, fixture.creates.get())
        val result = runCatching { resolver.resolveUsenet(fixture.nzb, fixture.hash, fileMustInclude = "S09E99") }
        assertTrue(result.exceptionOrNull() === DebridResolver.DebridException.NoMatchingFile)
        assertEquals(2, fixture.paths.count { it.startsWith("requestdl") })
    }

    // ---- resolver ----

    @Test
    fun waitOutlastsTheBoundedPollPublishesProgressAndCallsReadyOnce() = runBlocking {
        fixture.readyAt = 15
        fixture.progress = 0.25
        fixture.eta = 120
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val url = fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(updates))
        assertEquals("https://cdn.fixture.invalid/video.mkv", url)
        assertEquals(15, fixture.looks.get())
        assertEquals(1, fixture.creates.get())
        val first = updates.filterIsInstance<TorBoxUsenetWait.Update.Progress>().first().progress
        assertEquals(TorBoxUsenetProgress.Stage.DOWNLOADING, first.stage)
        assertEquals(25, first.percent)
        assertEquals(120, first.secondsRemaining)
        assertEquals(1, updates.count { it == TorBoxUsenetWait.Update.Ready })
        assertEquals(TorBoxUsenetWait.Update.Ready, updates.last())
    }

    @Test
    fun textAndDecimalNumbersAreRead() = runBlocking {
        fixture.readyAt = 2
        fixture.progress = "0.5"
        fixture.eta = 12.6
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(updates))
        val first = updates.filterIsInstance<TorBoxUsenetWait.Update.Progress>().first().progress
        assertEquals(50, first.percent)
        assertEquals(13, first.secondsRemaining)
    }

    @Test
    fun backStopsTheWaitAtOnceAndKeepsTheTorBoxJob() = runBlocking {
        fixture.progress = 0.1
        val token = TorBoxUsenetWaitToken()
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val resolver = fixture.resolver()
        val waiting = async {
            runCatching {
                resolver.resolveAsUser(fixture.nzb, fixture.hash,
                    wait = TorBoxUsenetWait(token, schedule = TorBoxUsenetWait.Schedule(30_000, 10, 30_000)) { updates += it })
            }
        }
        withTimeout(5_000) { while (fixture.looks.get() == 0) delay(1) }
        val stoppedAt = System.nanoTime()
        token.stop()
        val outcome = withTimeout(5_000) { waiting.await() }
        assertTrue((System.nanoTime() - stoppedAt) < 5_000_000_000L)
        assertTrue(outcome.exceptionOrNull() === DebridResolver.DebridException.WaitStopped)
        assertEquals("Back sends nothing more", 1, fixture.looks.get())
        assertFalse("Back never removes the TorBox job", fixture.paths.any { it.contains("control") })
        assertFalse(updates.contains(TorBoxUsenetWait.Update.Ready))
        // The next play continues the same TorBox job.
        fixture.readyAt = 0
        resolver.resolveAsUser(fixture.nzb, fixture.hash)
        assertTrue(fixture.paths.last().contains("usenet_id=42"))

        val early = TorBoxUsenetWaitToken().apply { stop() }
        val before = fixture.paths.size
        val result = runCatching { resolver.resolveAsUser(fixture.nzb, fixture.hash, wait = TorBoxUsenetWait(early) {}) }
        assertTrue("Back before the wait reached TorBox claims nothing about a TorBox job",
            result.exceptionOrNull() === DebridResolver.DebridException.WaitStoppedBeforeJob)
        assertEquals("a wait stopped before it starts sends nothing", before, fixture.paths.size)
    }

    @Test
    fun theLimitSaysStillPreparingAndKeepsTheJob() = runBlocking {
        fixture.progress = 0.5
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val started = System.nanoTime()
        val result = runCatching {
            fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash,
                wait = TorBoxUsenetWait(limitMs = 60, schedule = TorBoxUsenetWait.Schedule(5, 10, 5)) { updates += it })
        }
        assertTrue(result.exceptionOrNull() === DebridResolver.DebridException.NotReady)
        assertTrue((System.nanoTime() - started) < 5_000_000_000L)
        val last = updates.last() as TorBoxUsenetWait.Update.StillPreparing
        assertEquals(50, last.last?.percent)
        assertEquals(1, fixture.creates.get())
        assertEquals("the owner's wait is ten minutes", 600_000L, TorBoxUsenetWait.STANDARD_LIMIT_MS)
    }

    @Test
    fun failureStatesEndTheWaitAndTheBoundedCheckAtOnce() = runBlocking {
        for (state in listOf("failed (encrypted)", "missing", "reported missing")) {
            fixture.reset()
            fixture.jobState = state
            val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
            val waited = runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(updates)) }
            assertEquals(state, "provider error: TorBox Usenet job failed", waited.exceptionOrNull()?.message)
            assertEquals(state, 1, fixture.looks.get())
            assertEquals(state, TorBoxUsenetWait.Update.Failed, updates.last())
            fixture.reset()
            fixture.jobState = state
            val bounded = runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash) }
            assertEquals(state, "provider error: TorBox Usenet job failed", bounded.exceptionOrNull()?.message)
            assertEquals("$state ends an unattended check too", 1, fixture.looks.get())
        }
    }

    @Test
    fun aRefusedCreateIsAnErrorNotAPendingJob() = runBlocking {
        fixture.createSuccess = false
        val result = runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait()) }
        assertEquals("provider error: TorBox rejected the Usenet create request", result.exceptionOrNull()?.message)
        assertEquals("a refused create is never polled", 0, fixture.looks.get())
    }

    @Test
    fun aWaitRidesOutASpellOfflineEndsALongOneAsStillPreparingAndEndsAtOnceOnARefusedKey() = runBlocking {
        for (status in listOf(0, 503)) {
            fixture.reset()
            fixture.readyAt = 11
            // A dropped connection may be retried once by the HTTP stack, so eight unanswered requests are at
            // least four failed looks in a row either way.
            fixture.blips = (2..9).toSet()
            fixture.blipStatus = status
            val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
            fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(updates))
            assertEquals("a run of failed looks ($status) does not end a wait", TorBoxUsenetWait.Update.Ready, updates.last())
        }

        fixture.reset()
        fixture.progress = 0.3
        fixture.blips = (2..10_000).toSet()
        fixture.blipStatus = 0
        val offline = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val outage = runCatching {
            fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash,
                wait = TorBoxUsenetWait(schedule = TorBoxUsenetWait.Schedule(5, 10, 5, offlineGraceMs = 80)) { offline += it })
        }
        assertTrue("a long spell offline ends as still preparing", outage.exceptionOrNull() === DebridResolver.DebridException.NotReady)
        assertEquals(30, (offline.last() as TorBoxUsenetWait.Update.StillPreparing).last?.percent)
        assertFalse("a spell offline is never TorBox's failure", offline.contains(TorBoxUsenetWait.Update.Failed))
        fixture.blips = emptySet()
        fixture.readyAt = 0
        fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash)
        assertTrue("the next play continues the same job", fixture.paths.last().contains("usenet_id=42"))

        fixture.reset()
        fixture.blips = setOf(2)
        fixture.blipStatus = 401
        val refusedUpdates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val refused = runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(refusedUpdates)) }
        assertTrue(refused.exceptionOrNull() === DebridResolver.DebridException.InvalidKey)
        assertEquals(2, fixture.looks.get())
        assertEquals(TorBoxUsenetWait.Update.Failed, refusedUpdates.last())
    }

    @Test
    fun onlyTorBoxsOwnVerdictReportsAFailure() = runBlocking {
        for (status in listOf(0, 503)) {
            fixture.reset()
            fixture.createStatus = status
            val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
            val result = runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(updates)) }
            assertTrue(result.isFailure)
            assertEquals("a create that never reached TorBox ($status) just ends", listOf(TorBoxUsenetWait.Update.Ended), updates.toList())
        }
        fixture.reset()
        fixture.createSuccess = false
        val refused = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(refused)) }
        assertEquals(listOf(TorBoxUsenetWait.Update.Failed), refused.toList())
    }

    @Test
    fun anAccountChangeEndsTheWaitWithoutATorBoxVerdict() = runBlocking {
        fixture.progress = 0.2
        fixture.retireOwnerAtLook = 2
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val result = runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, wait = quickWait(updates)) }
        assertTrue(result.exceptionOrNull() === DebridResolver.DebridException.OwnerChanged)
        assertEquals(TorBoxUsenetWait.Update.Ended, updates.last())
        assertFalse(updates.contains(TorBoxUsenetWait.Update.Failed))
    }

    @Test
    fun aJobStillPreparingOrAStoppedWaitNeverOpensTheBreaker() = runBlocking {
        fixture.progress = 0.2
        val resolver = fixture.resolver()
        repeat(ProviderCircuitBreaker.CONSECUTIVE_FAILURE_THRESHOLD + 1) { round ->
            val result = runCatching {
                resolver.resolveAsUser(fixture.nzb, fixture.hash,
                    wait = TorBoxUsenetWait(limitMs = 20, schedule = TorBoxUsenetWait.Schedule(5, 10, 5)) {})
            }
            assertTrue("round $round is still preparing", result.exceptionOrNull() === DebridResolver.DebridException.NotReady)
        }
        val token = TorBoxUsenetWaitToken()
        val looked = fixture.looks.get()
        val waiting = async {
            runCatching {
                resolver.resolveAsUser(fixture.nzb, fixture.hash,
                    wait = TorBoxUsenetWait(token, schedule = TorBoxUsenetWait.Schedule(30_000, 10, 30_000)) {})
            }
        }
        withTimeout(5_000) { while (fixture.looks.get() == looked) delay(1) }
        token.stop()
        assertTrue(withTimeout(5_000) { waiting.await() }.exceptionOrNull() === DebridResolver.DebridException.WaitStopped)
        assertTrue("preparing and Back are healthy TorBox work",
            ProviderCircuitBreaker.shared.shouldAttempt(DebridService.TOR_BOX.id, fixture.hash))
        fixture.readyAt = 0
        val sent = fixture.paths.size
        assertEquals("https://cdn.fixture.invalid/video.mkv", resolver.resolveAsUser(fixture.nzb, fixture.hash))
        assertTrue("the next play reaches TorBox", fixture.paths.size > sent)
    }

    @Test
    fun aTorBoxKeyChangeForgetsEveryWait() {
        val board = TorBoxUsenetWaitBoard.shared
        board.clearAll()
        val tag = TorBoxUsenetWaitBoard.ownerTag(fixture.keys.ownerToken()!!)
        val wait = board.begin("release", tag)
        assertTrue(fixture.keys.setKey(DebridService.REAL_DEBRID, "another-service"))
        assertTrue("another service's key leaves TorBox waits alone", board.isWaiting("release", tag))
        assertTrue(fixture.keys.setKey(DebridService.TOR_BOX, " fixture-key "))
        assertTrue("saving the same TorBox key again leaves its waits alone", board.isWaiting("release", tag))
        assertTrue(fixture.keys.setKey(DebridService.TOR_BOX, "another-torbox-account"))
        assertTrue(wait.token.isStopped)
        assertNull("another TorBox key is another TorBox account", board.status("release", tag))
    }

    @Test
    fun anAccountChangeForgetsEveryWait() {
        val board = TorBoxUsenetWaitBoard.shared
        val tag = TorBoxUsenetWaitBoard.ownerTag(fixture.keys.ownerToken()!!)
        val wait = board.begin("release", tag)
        wait.onUpdate(TorBoxUsenetWait.Update.Ready)
        fixture.keys.ownerToken()
        assertEquals("the same account keeps its waits", TorBoxUsenetWaitBoard.Status.Ready, board.status("release", tag))
        fixture.retireOwner()
        fixture.keys.ownerToken()
        assertNull("no wait outlives the account that began it", board.status("release", tag))
        wait.onUpdate(TorBoxUsenetWait.Update.Ready)
        assertNull("nothing a retired account's wait sends reaches the board", board.status("release", tag))
    }

    @Test
    fun aWaitTorBoxWasNeverAskedAboutReportsNoTorBoxFailure() = runBlocking {
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val result = runCatching {
            fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, allowCreate = false, wait = quickWait(updates))
        }
        assertTrue(result.exceptionOrNull() === DebridResolver.DebridException.NotCached)
        assertEquals("the wait just ends", listOf(TorBoxUsenetWait.Update.Ended), updates.toList())
        assertEquals(0, fixture.creates.get())
    }

    @Test
    fun aWaitFollowsAJobTorBoxAlreadyHoldsWhenNoNewDownloadMayStart() = runBlocking {
        fixture.listed = true
        fixture.readyAt = 4
        val updates = CopyOnWriteArrayList<TorBoxUsenetWait.Update>()
        val url = fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, allowCreate = false, wait = quickWait(updates))
        assertEquals("https://cdn.fixture.invalid/video.mkv", url)
        assertEquals("no new download is started", 0, fixture.creates.get())
        assertEquals(TorBoxUsenetWait.Update.Ready, updates.last())
    }

    @Test
    fun anAcknowledgedCreateIsReported() = runBlocking {
        fixture.readyAt = 1
        var acknowledged = 0
        fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, onCreateAcknowledged = { acknowledged++ })
        assertEquals(1, acknowledged)
        fixture.reset()
        fixture.createSuccess = false
        var refusedAcknowledged = 0
        runCatching { fixture.resolver().resolveAsUser(fixture.nzb, fixture.hash, onCreateAcknowledged = { refusedAcknowledged++ }) }
        assertEquals(0, refusedAcknowledged)
    }

    @Test
    fun theCoordinatorEndsEveryWaitItIsGiven() = runBlocking {
        val board = TorBoxUsenetWaitBoard()
        val owner = fixture.keys.ownerToken()!!
        val tag = TorBoxUsenetWaitBoard.ownerTag(owner)
        val coordinator = DebridCoordinator(fixture.resolver(), fixture.keys)
        val candidate = DebridCoordinator.DebridCandidate(nzbUrl = fixture.nzb, usenetKnownHash = fixture.hash)
        fixture.readyAt = 2
        val wait = board.begin(fixture.hash, tag, schedule = TorBoxUsenetWait.Schedule(0, 10, 0))
        val ref = withProviderPlay({ true }) {
            coordinator.resolvePlaybackRef(candidate, usenetWait = wait, permitsUsenetFallbackCreate = true)
        }
        assertEquals("https://cdn.fixture.invalid/video.mkv", ref?.url)
        assertEquals("the ready offer stays", TorBoxUsenetWaitBoard.Status.Ready, board.status(fixture.hash, tag))

        val unasked = board.begin("unasked", tag)
        val stale = DebridOwnerToken(owner.scope, owner.generation + 1)
        assertNull(coordinator.resolvePlaybackRef(candidate, expectedOwner = stale, usenetWait = unasked))
        assertNull("a play that never reached TorBox leaves no row waiting", board.status("unasked", tag))
        assertEquals(TorBoxUsenetWaitBoard.Status.Ready, board.status(fixture.hash, tag))
    }

    @Test
    fun aViewersWaitWidensTheRouteBudgetByItsOwnLimit() {
        assertEquals(NativeNzbRouting.DEFAULT_TIMEOUT_MS, usenetRouteTimeoutMs(null))
        assertEquals(
            "own providers keep their budget and TorBox gets its full ten minutes on top",
            NativeNzbRouting.DEFAULT_TIMEOUT_MS + 600_000L,
            usenetRouteTimeoutMs(TorBoxUsenetWait {}),
        )
    }

    @Test
    fun routingGivesTheClaimBackWhenTheTorBoxLegFails() = runBlocking {
        val released = CopyOnWriteArrayList<String>()
        val result = runCatching {
            withProviderPlay({ true }) {
                NativeNzbRouting.resolve(
                    mirrors = listOf("https://indexer.invalid/get/1"), addonServers = emptyList(),
                    savedServers = listOf("nntps://news.invalid:563/4"), confirmedCached = null, torBoxConfigured = true,
                    isCurrent = { true },
                    local = { _, _ -> throw NativeNzbTransport.engineFailure(502,
                        JSONObject().put("error", "missing_on_every_provider").put("postHash", fixture.hash.repeat(2)), true) },
                    torBox = { _, allowCreate ->
                        assertTrue(allowCreate)
                        throw DebridResolver.DebridException.Provider("TorBox rejected the Usenet create request")
                    },
                    claimFallbackCreate = { true },
                    releaseFallbackCreate = { url -> released += url },
                )
            }
        }
        assertTrue(result.isFailure)
        assertEquals(listOf("https://indexer.invalid/get/1"), released)

        released.clear()
        NativeNzbRouting.resolve(
            mirrors = listOf("https://indexer.invalid/get/2"), addonServers = emptyList(),
            savedServers = listOf("nntps://news.invalid:563/4"), confirmedCached = null, torBoxConfigured = true,
            isCurrent = { true },
            local = { _, _ -> throw NativeNzbTransport.Unavailable("provider_timeout") },
            torBox = { _, _ -> "https://cdn.fixture.invalid/video.mkv" },
            claimFallbackCreate = { false },
            releaseFallbackCreate = { url -> released += url },
        )
        assertTrue("nothing to give back without a claim", released.isEmpty())
    }

    private fun quickWait(updates: MutableList<TorBoxUsenetWait.Update> = CopyOnWriteArrayList()) =
        TorBoxUsenetWait(schedule = TorBoxUsenetWait.Schedule(0, 10, 0)) { updates += it }

    /** A 127.0.0.1 TorBox usenet API: one job, id 42, ready from look [readyAt] on. */
    private class TorBoxFixture : AutoCloseable {
        private val server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
        // A fresh release per test and per reset, so the shared provider breaker (three failures in a row open it)
        // never carries one case's failures into another.
        @Volatile var hash = freshHash()
        val nzb: String get() = "https://indexer.invalid/get/$hash"
        @Volatile var readyAt = Int.MAX_VALUE
        @Volatile var path = "Show.S02E34.mkv"
        @Volatile var jobState: String? = null
        @Volatile var progress: Any? = null
        @Volatile var eta: Any? = null
        @Volatile var createSuccess = true
        @Volatile var listed = false
        @Volatile var blips: Set<Int> = emptySet()
        /** The HTTP status of a failed look; 0 drops the connection without a reply. */
        @Volatile var blipStatus = 503
        /** The create's HTTP status; 0 drops the connection without a reply. */
        @Volatile var createStatus = 200
        @Volatile var createRetryAfter: String? = null
        @Volatile var pollRetryAfter: String? = null
        /** The look that signs the account out and back in, retiring the owner a resolve began under. */
        @Volatile var retireOwnerAtLook = Int.MAX_VALUE
        @Volatile private var ownerGeneration = 1L
        val looks = AtomicInteger()
        val creates = AtomicInteger()
        val paths = CopyOnWriteArrayList<String>()
        @Volatile var beforeResponse: () -> Unit = {}
        val keys = DebridKeys(InMemoryStore(), DebridAccountOwnerBinding().apply {
            bind { DebridAccountOwnerState.Account("account-a", generation = ownerGeneration) }
        }).also { check(it.setKey(DebridService.TOR_BOX, "fixture-key")) }

        init {
            server.executor = Executors.newCachedThreadPool()
            server.createContext("/") { exchange -> exchange.use { handle(it) } }
            server.start()
        }

        /** Signs the account out and back in: every resolve begun before now belongs to a retired owner. */
        fun retireOwner() { ownerGeneration = 2 }

        fun resolver() = DebridResolver(keys, usenetBase = "http://127.0.0.1:${server.address.port}/v1/api/usenet")

        private fun freshHash() = UUID.randomUUID().toString().replace("-", "")

        fun reset() {
            hash = freshHash()
            readyAt = Int.MAX_VALUE; jobState = null; progress = null; eta = null; createSuccess = true
            listed = false; blips = emptySet(); blipStatus = 503; createStatus = 200; retireOwnerAtLook = Int.MAX_VALUE
            createRetryAfter = null; pollRetryAfter = null
            looks.set(0); creates.set(0); paths.clear()
        }

        override fun close() {
            server.stop(0)
            (server.executor as java.util.concurrent.ExecutorService).shutdownNow()
        }

        private fun handle(exchange: HttpExchange) {
            val path = exchange.requestURI.path.substringAfterLast("/")
            val query = exchange.requestURI.rawQuery.orEmpty()
            paths += "$path?$query"
            beforeResponse()
            when (path) {
                "createusenetdownload" -> {
                    exchange.requestBody.readBytes()
                    if (createStatus == 0) return
                    if (createStatus in 300..399) exchange.responseHeaders.add("Location", "/unexpected")
                    val retry = createRetryAfter ?: "0".takeIf { createStatus == 503 }
                    retry?.let { exchange.responseHeaders.add("Retry-After", it) }
                    if (createStatus != 200) { reply(exchange, createStatus, JSONObject()); return }
                    if (!createSuccess) {
                        reply(exchange, 200, JSONObject().put("success", false).put("error", "fixture refusal").put("data", JSONObject.NULL))
                    } else {
                        creates.incrementAndGet()
                        reply(exchange, 200, JSONObject().put("success", true).put("data", JSONObject().put("usenetdownload_id", 42)))
                    }
                }
                "mylist" -> {
                    if (!query.contains("id=")) {
                        val list = if (listed || creates.get() > 0) JSONArray().put(item(looks.incrementAndGet())) else JSONArray()
                        reply(exchange, 200, JSONObject().put("success", true).put("data", list))
                        return
                    }
                    val look = looks.incrementAndGet()
                    if (look >= retireOwnerAtLook) ownerGeneration = 2
                    if (look in blips) {
                        pollRetryAfter?.let { exchange.responseHeaders.add("Retry-After", it) }
                        if (blipStatus != 0) reply(exchange, blipStatus, JSONObject())
                        return
                    }
                    reply(exchange, 200, JSONObject().put("success", true).put("data", item(look)))
                }
                "requestdl" -> reply(exchange, 200, JSONObject().put("success", true).put("data", "https://cdn.fixture.invalid/video.mkv"))
                else -> reply(exchange, 404, JSONObject())
            }
        }

        private fun item(look: Int): JSONObject {
            val ready = look >= readyAt
            return JSONObject()
                .put("id", 42).put("hash", hash)
                .put("download_finished", ready).put("download_present", ready)
                .put("download_state", jobState ?: if (ready) "completed" else "downloading")
                .put("progress", if (ready) 1 else progress ?: JSONObject.NULL)
                .put("eta", if (ready) 0 else eta ?: JSONObject.NULL)
                .put("files", if (!ready) JSONArray() else JSONArray().put(
                    JSONObject().put("id", 7).put("name", path).put("short_name", path.substringAfterLast('/')).put("size", 1_000_000),
                ))
        }

        private fun reply(exchange: HttpExchange, status: Int, body: JSONObject) {
            val bytes = body.toString().toByteArray()
            exchange.responseHeaders.add("Content-Type", "application/json")
            exchange.sendResponseHeaders(status, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
    }

    private class InMemoryStore : DebridKeyValueStore {
        private val values = mutableMapOf<String, String>()
        private var claim: LegacyOwnerReservation = LegacyOwnerReservation.Missing

        override fun snapshot(vararg keys: String): DebridStorageSnapshot =
            DebridStorageSnapshot(DebridStorageAvailability.AVAILABLE, keys.distinct().associateWith { values[it] })

        override fun write(values: Map<String, String?>): Boolean {
            values.forEach { (key, value) -> if (value == null) this.values.remove(key) else this.values[key] = value }
            return true
        }

        override fun legacyOwnerReservation(): LegacyOwnerReservation = claim

        override fun claimLegacyOwner(owner: String): Boolean {
            val existing = claim
            if (existing is LegacyOwnerReservation.Claimed) return existing.owner == owner
            claim = LegacyOwnerReservation.Claimed(owner)
            return true
        }
    }
}
