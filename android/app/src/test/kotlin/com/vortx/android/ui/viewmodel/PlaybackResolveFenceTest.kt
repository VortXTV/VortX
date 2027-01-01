package com.vortx.android.ui.viewmodel

import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.model.Playable
import com.vortx.android.engine.NativeSourceSelection
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import com.vortx.android.model.StreamGroup
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.cancel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackResolveFenceTest {
    @Test fun readyCanRepeatOnlyAnExpiredLiveSelectionAndOnlyOnce() {
        var admitted = true
        var provider = true
        var selection = true
        var attempts = 0
        val ready = Playback.Ready(Playable("https://media.example.org/2.mkv", "Show",
            providerAdmission = { provider }, selectionAdmission = { selection })) { admitted }
        ready.repeatSelection = { attempts++; true }
        assertFalse(ready.refreshIfExpired(ready))
        selection = false
        assertFalse(ready.refreshIfExpired(Playback.Idle))
        assertFalse(ready.refreshIfExpired(ready.copy()))
        admitted = false
        assertFalse(ready.refreshIfExpired(ready))
        admitted = true
        provider = false
        assertFalse(ready.refreshIfExpired(ready))
        assertEquals(0, attempts)
        provider = true
        assertTrue(ready.refreshIfExpired(ready))
        assertFalse(ready.refreshIfExpired(ready))
        assertEquals(1, attempts)
        assertFalse(ready.isAdmitted())
    }

    @Test fun reloadOnlyForANewSourceGenerationOfThisExactViewerAndMount() {
        val session = Any()
        val owner = VortxNativeOwner(VortxAccountScope("fixture", "adult"), "adult", 7)
        fun proof(snapshot: VortxNativeOwner, account: Any = session) = NativeSourceSelection(account, snapshot)
        val before = proof(owner)
        val changed = owner.copy(selectionRevision = 1)
        assertTrue(changedSourceSelection(before, proof(changed)))
        assertTrue(changedSourceSelection(before, proof(changed.copy(installationRevision = 1))))
        assertFalse(changedSourceSelection(before, proof(owner.copy(editRevision = 1))))
        assertFalse(changedSourceSelection(proof(changed), proof(changed)))
        assertFalse(changedSourceSelection(before, proof(changed, Any())))
        assertFalse(changedSourceSelection(before, proof(changed.copy(profileID = "kids"))))
        assertFalse(changedSourceSelection(before, proof(changed.copy(revision = 9))))
        assertFalse(changedSourceSelection(before, null))
        assertFalse(changedSourceSelection(null, proof(changed)))
    }

    @Test fun aDirectFileCanRebindWithoutAnActivePoolButAnExpiredPoolRowCannot() {
        val bridge = SourceIndexPublicationBridge { false }
        val request = SourceRequestFence("profile").begin("profile", "episode")
        val direct = StreamSource("row", "Fixture", "Show S01E02", url = "https://media.example.org/2.mkv",
            sourceInstallation = SourceInstallation(), nativePlaybackToken = "first", filename = "Show.S01E02.mkv")
        val refreshed = direct.copy(nativePlaybackToken = "fresh")
        val pool = direct.copy(id = "pool", url = "https://pool.example.org/2.mkv", nativePlaybackToken = "pool")
        val rows = listOf(StreamGroup("Fixture", listOf(refreshed), "fixture"),
            StreamGroup("Pool", listOf(pool), com.vortx.android.singularity.SourceIndexClient.GROUP_ID))
        bridge.accept(request, "active", rows)
        assertTrue(bridge.isRevoked(request))
        assertTrue(refreshed === bridge.rebound(request, direct, rows))
        assertNull(bridge.rebound(request, pool, rows))
        assertNull(bridge.rebound(request, direct, emptyList()))
        bridge.accept(request, "next", emptyList())
        assertNull(bridge.rebound(request, direct, rows))
    }

    @Test fun refreshedChoiceNeedsTheSameUniqueVisibleInstallationFileAndTransportWithoutANewGrant() {
        val old = StreamSource("row", "Fixture", "Show S01E02", url = "https://media.example.org/2.mkv",
            sourceInstallation = SourceInstallation(), nativePlaybackToken = "first", filename = "Show.S01E02.mkv")
        val fresh = old.copy(nativePlaybackToken = "fresh")
        fun rows(vararg picks: StreamSource) = listOf(StreamGroup("Fixture", picks.toList(), "fixture"))
        assertTrue(fresh === old.reboundDirectSelection(rows(fresh), rows(fresh)))
        assertNull(old.reboundDirectSelection(emptyList(), rows(fresh)))
        assertNull(old.reboundDirectSelection(rows(fresh), rows(fresh, fresh)))
        assertNull(old.reboundDirectSelection(rows(fresh), rows(fresh, fresh.copy(url = "https://media.example.org/3.mkv"))))
        for (other in listOf(fresh.copy(sourceInstallation = SourceInstallation()), fresh.copy(nativePlaybackToken = null),
            fresh.copy(filename = "Show.S01E03.mkv"), fresh.copy(quality = "720p"), fresh.copy(bingeGroup = "other"),
            fresh.copy(url = "https://media.example.org/3.mkv"), fresh.copy(fileIdx = 1))) {
            assertNull(old.reboundDirectSelection(rows(other), rows(other)))
        }
        for (unsafe in listOf(old.copy(isTorrent = true), old.copy(url = null, nzbUrl = "fixture"),
            old.copy(url = "https://127.0.0.1/2.mkv"), old.copy(url = "https://viewer@media.example.org/2.mkv"),
            old.copy(sourceInstallation = null), old.copy(liveEvidence = true),
            old.copy(isMediaServer = true), old.copy(requestHeaders = mapOf("Referer" to "fixture")),
            old.copy(communityJsTransport = true))) {
            assertFalse(unsafe.canRepeatDirectSelection())
        }
    }

    @Test fun aLateBadgeCannotInvalidateAContinueChoiceBeforeHandoff() = runBlocking {
        val selected = "a".repeat(40)
        val unrelated = "b".repeat(40)
        val request = SourceRequestFence("viewer").begin("viewer", "episode")
        val fence = PlaybackResolveFence()
        for (hit in listOf(selected, unrelated)) {
            val raw = listOf(StreamGroup("Fixture", listOf(selected, unrelated).map {
                StreamSource(it, "Fixture", "[AD+] Show S01E02", isTorrent = true, infoHash = it)
            }))
            var published = raw
            val state = MutableStateFlow<Playback>(Playback.Resolving)
            val resolving = kotlinx.coroutines.Job()
            val failed = fence.begin(request) { published === raw }
            fence.holdContinueRows(request, resolving)
            val probe = launch(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) {
                val decorated = com.vortx.android.sources.markAccountConfirmedCache(raw, setOf(hit), 9L)
                fence.awaitContinueHandoff(request, state)
                published = decorated
            }
            assertTrue(fence.accepts(failed))
            state.value = Playback.Failed("First copy failed")
            fence.finish(failed)
            kotlinx.coroutines.yield()
            assertTrue(probe.isActive)
            state.value = Playback.Resolving
            val lease = fence.begin(request) { published === raw }
            assertTrue(fence.accepts(lease))
            val ready = Playback.Ready(Playable("https://media.example.org/2.mkv", "Show"),
                admission = lease.readyAdmission({ it === request }, { true }))
            state.value = ready
            fence.finish(lease)
            resolving.complete()
            kotlinx.coroutines.yield()
            assertTrue(ready.isAdmitted())
            assertTrue(probe.isActive)
            state.value = Playback.Idle
            kotlinx.coroutines.withTimeout(2000) { probe.join() }
            assertEquals(9L, published.single().streams.single { it.infoHash == hit }.accountConfirmedCacheRevision)
        }
    }

    @Test fun failedContinueAndOtherRequestsDoNotHoldBadges() = runBlocking {
        val sources = SourceRequestFence("viewer")
        val request = sources.begin("viewer", "episode")
        val other = sources.begin("viewer", "next")
        val fence = PlaybackResolveFence()
        val state = MutableStateFlow<Playback>(Playback.Resolving)
        kotlinx.coroutines.withTimeout(2000) {
            for (cancelled in listOf(true, false)) {
                val resolving = kotlinx.coroutines.Job()
                fence.holdContinueRows(request, resolving)
                fence.awaitContinueHandoff(other, state)
                state.value = Playback.Failed("No copy")
                if (cancelled) resolving.cancel() else resolving.complete()
                fence.awaitContinueHandoff(request, state)
                state.value = Playback.Resolving
                fence.awaitContinueHandoff(request, state)
            }
        }
    }

    @Test fun aProviderCanCheckTheExactAttemptWithoutReadingTheScreen() {
        val request = SourceRequestFence("a").begin("a", "episode")
        val fence = PlaybackResolveFence()
        var reads = 0
        val first = fence.begin(request) { reads++; true }
        assertTrue(fence.ownsAttempt(first))
        val next = fence.begin(request) { reads++; true }
        assertFalse(fence.ownsAttempt(first))
        fence.finish(first)
        assertTrue(fence.ownsAttempt(next))
        assertTrue(fence.invalidateForSourceRequest(request))
        assertFalse(fence.ownsAttempt(next))
        assertEquals(0, reads)
    }

    @Test fun stopIsRestrictedToTheDisplayedManualWatch() {
        val source = SourceRequestFence("a").begin("a", "movie")
        val fence = PlaybackResolveFence()
        val old = fence.begin(source)
        assertNull(fence.usenetWait.value)
        assertFalse(fence.stopWaiting(old) { error("not a manual wait") })
        fence.allowStop(old)
        val displayed = requireNotNull(fence.usenetWait.value)
        val latest = fence.begin(source)
        assertNull(fence.usenetWait.value)
        fence.allowStop(latest)
        fence.allowStop(old)
        assertFalse(fence.stopWaiting(displayed) { error("stale button") })
        fence.finish(old)
        assertTrue(fence.usenetWait.value === latest)
        assertTrue(fence.accepts(latest))
        var cancelled = 0
        assertTrue(fence.stopWaiting(latest) {
            assertFalse("revoke before cancelling", fence.accepts(latest))
            assertNull(fence.usenetWait.value)
            cancelled++
        })
        assertFalse(fence.stopWaiting(latest) { cancelled++ })
        assertEquals(1, cancelled)
    }

    @Test fun stopCannotAffectReadyOrAReplacedTarget() {
        val source = SourceRequestFence("a").begin("a", "episode")
        val fence = PlaybackResolveFence()
        val first = fence.begin(source)
        fence.allowStop(first)
        fence.finish(first)
        assertNull(fence.usenetWait.value)
        assertFalse(fence.stopWaiting(first) { error("already playing") })
        val second = fence.begin(source)
        fence.allowStop(second)
        assertTrue(fence.invalidateForSourceRequest(source))
        assertNull(fence.usenetWait.value)
        assertFalse(fence.stopWaiting(second) { error("retired target") })
    }

    @Test fun onlyManualUsenetWatchOffersStop() {
        val model = detailViewModelSource()
        val hero = model.substringAfter("private fun playBest(").substringBefore("private suspend fun resolveBestViaFailover(")
        assertTrue("if (userPlay && best.isUsenet) playbackResolveFence.allowStop(resolveLease)" in hero)
        assertEquals(1, model.split("playbackResolveFence.allowStop(").lastIndex)
        val stop = model.substringAfter("internal fun stopWaitingForUsenet(").substringBefore("/// Re-find sources")
        assertTrue("if (_playback.value !is Playback.Resolving) return false" in stop)
        assertTrue("return playbackResolveFence.stopWaiting(lease)" in stop)
        assertTrue("val pending = playbackResolveJob" in stop)
        assertTrue("pending?.cancel()" in stop)
    }

    @Test fun onlyAnExplicitRestartOrValidLinkCanSkipTheSavedPositionLookup() {
        assertEquals(0L, requestedServerStart(true, true, 42000L))
        assertEquals(42000L, requestedServerStart(true, false, 42000L))
        assertEquals(0L, requestedServerStart(true, false, 0L))
        assertNull(requestedServerStart(true, false, null))
        assertNull(requestedServerStart(true, false, -1L))
        assertNull(requestedServerStart(false, false, 42000L))
        assertNull(requestedServerStart(false, true, 42000L))
    }

    @Test fun savedProviderTimeCannotReplaceAVerifiedServerTimeOrAConfirmedZero() {
        val priorProviderPosition = 42000L
        val requestedStart = requestedServerStart(false, false, priorProviderPosition)
        for (verified in listOf(0L, 20001L)) {
            assertEquals(verified, selectedPlaybackStartPosition(true, verified, 90000L, requestedStart))
        }
        assertEquals(priorProviderPosition, selectedPlaybackStartPosition(true, 20001L, 90000L, priorProviderPosition))
    }

    @Test fun serverPositionFailureRevealsThePickerOnlyForTheCurrentPlaybackAttempt() {
        val unavailable = Playback.Failed(com.vortx.android.engine.ServerPositionUnavailable())
        assertTrue(unavailable.retryServerVersion)
        assertFalse(Playback.Failed(IllegalStateException(unavailable.message)).retryServerVersion)
        val source = detailViewModelSource()
        assertEquals(2, source.split("Playback.Failed(it)").size - 1)
        val path = "src/main/kotlin/com/vortx/android/ui/screens/DetailScreen.kt"
        val screen = listOf(File(path), File("app/$path"), File("android/app/$path")).first(File::isFile).readText()
        val recovery = screen.substringAfter("if ((playback as? Playback.Failed)?.retryServerVersion == true", "")
            .substringBefore("LaunchedEffect(episodeBrowseAnchor")
        assertTrue("viewModel.playback.value === playback" in recovery)
        assertTrue("viewModel.isRouteAdmissionCurrent()" in recovery)
        assertTrue("sourcesOpen = true" in recovery)
        assertTrue("detailListState.requestScrollToItem(" in recovery)
        assertFalse("playBest(" in recovery || "resolveExplicitPick(" in recovery)
    }

    @Test fun aTransferredPlayerSurvivesVmClearAndAnUncollectedPlayerClosesOnce() {
        var closed = 0
        val ready = Playback.Ready(Playable("https://example.invalid/video", "Episode",
            playbackLease = AutoCloseable { closed++ }))
        val state = MutableStateFlow<Playback>(ready)
        state.discardUntransferredReady()
        state.discardUntransferredReady()
        assertEquals(Playback.Idle, state.value)
        assertEquals(1, closed)
        state.value = ready.copy(playable = ready.playable.copy(playbackLease = AutoCloseable { closed++ }))
        state.value = Playback.Idle
        state.discardUntransferredReady()
        assertEquals(1, closed)
    }

    @Test fun onlyAnActiveParentMayRetireItsChildCancellation() = runBlocking {
        var retired = 0
        assertNull(resolveOrRetireOnChildCancel<String>({ retired++ }) { throw CancellationException() })
        assertEquals(1, retired)
        val parent = launch {
            resolveOrRetireOnChildCancel<String>({ retired++ }) {
                cancel()
                throw CancellationException()
            }
        }
        parent.join()
        assertTrue(parent.isCancelled)
        assertEquals(1, retired)
    }

    @Test fun clearingTheViewModelMustRetireAStillOwnedReadyAndOnlyItsOwnResolve() {
        val model = detailViewModelSource()
        val clear = model.substringAfter("override fun onCleared()").substringBefore("super.onCleared()")
        assertTrue(clear.contains("_playback.discardUntransferredReady()"))
        assertTrue(model.contains("resolveOrRetireOnChildCancel({ retireRejectedPlaybackResolve(resolveLease) })"))
    }

    @Test
    fun `play then re-find revokes old resolver before refreshed source generation begins`() {
        val sources = SourceRequestFence("profile-a")
        val resolving = sources.begin("profile-a", "episode-10")
        val playback = PlaybackResolveFence()
        val resolveLease = playback.begin(resolving)

        assertTrue(playback.invalidateForSourceRequest(resolving))
        val refreshed = sources.beginRefresh("profile-a", "episode-10")!!

        assertFalse("The stale pre-refresh resolver cannot publish Ready after it returns", playback.accepts(resolveLease))
        assertFalse("The resolver belongs to the old generation", sources.accepts(resolving, "profile-a"))
        assertFalse(playback.invalidateForSourceRequest(refreshed))
    }

    @Test
    fun `play then episode switch revokes episode A resolver before episode B begins`() {
        val sources = SourceRequestFence("profile-a")
        val episodeA = sources.begin("profile-a", "episode-10")
        val playback = PlaybackResolveFence()
        val episodeALease = playback.begin(episodeA)

        assertTrue(playback.invalidateForSourceRequest(episodeA))
        val episodeB = sources.begin("profile-a", "episode-11")

        assertFalse("A late episode A completion must not replace the new target", playback.accepts(episodeALease))
        assertTrue("Episode B owns the current source request", sources.accepts(episodeB, "profile-a"))
        assertFalse("No resolver is accidentally granted episode B authority", playback.invalidateForSourceRequest(episodeB))
    }

    @Test
    fun `abandoned resolve result has no publication authority`() {
        val sources = SourceRequestFence("profile-a")
        val request = sources.begin("profile-a", "episode-10")
        val playback = PlaybackResolveFence()
        val resolveLease = playback.begin(request)
        val delayedResult = Result.success("resolved-url")

        assertTrue(playback.invalidateForSourceRequest(request))
        val mayPublish = delayedResult.isSuccess && playback.accepts(resolveLease)

        assertFalse("A cancelled resolver result must not reopen the player", mayPublish)
    }

    @Test
    fun `same source token does not reauthorize an abandoned attempt`() {
        val sources = SourceRequestFence("profile-a")
        val request = sources.begin("profile-a", "episode-10")
        val playback = PlaybackResolveFence()
        val attemptA = playback.begin(request)

        assertTrue(playback.invalidateForSourceRequest(request))
        val attemptB = playback.begin(request)

        assertFalse("Attempt A stays revoked after attempt B starts on the same source token", playback.accepts(attemptA))
        assertTrue("Attempt B alone owns publication", playback.accepts(attemptB))
        playback.finish(attemptA)
        assertTrue("Finishing stale A cannot revoke active B", playback.accepts(attemptB))
        playback.finish(attemptB)
        assertFalse("A completed active attempt releases its own authority", playback.accepts(attemptB))
    }

    @Test
    fun `trailer resolver publishes only through its own playback lease`() {
        val trailer = resolverBody("fun playTrailer()", "/// The hero Watch/Resume action")

        assertResolverUsesItsOwnLease(trailer, expectedPublicationCount = 1)
    }

    @Test
    fun `best source resolver publishes only through its own playback lease`() {
        val best = resolverBody(
            "private fun playBest(\n",
            "/// Race the account-confirmed-cached",
        )

        assertResolverUsesItsOwnLease(best, expectedPublicationCount = 2)
    }

    @Test
    fun `best source resolver rejects a publication through a different lease`() {
        val best = resolverBody(
            "private fun playBest(\n",
            "/// Race the account-confirmed-cached",
        )
        val oneDifferentLease = best.replaceFirst(
            "publishPlaybackResolve(resolveLease",
            "publishPlaybackResolve(differentLease",
        )

        assertFalse(publicationsUseExactLease(oneDifferentLease, expectedPublicationCount = 2))
    }

    @Test
    fun queuedAdmissionRemainsBoundToTheActualResolver() {
        val sources = SourceRequestFence("profile-a")
        val request = sources.begin("profile-a", "episode-10")
        val playback = PlaybackResolveFence()
        var admitted = true
        val lease = playback.begin(request) { admitted }
        assertTrue(playback.accepts(lease))
        admitted = false
        assertFalse(playback.accepts(lease))
        assertTrue(sources.accepts(request, "profile-a"))
    }

    @Test
    fun readyKeepsItsImmutableAdmissionAfterTheResolverFinishes() {
        val sources = SourceRequestFence("profile-a")
        val request = sources.begin("profile-a", "episode-10")
        val playback = PlaybackResolveFence()
        var admitted = true
        var routeCurrent = true
        val lease = playback.begin(request) { admitted }
        val ready = Playback.Ready(
            Playable("https://example.invalid/video", "Episode"),
            lease.readyAdmission({ sources.accepts(it, "profile-a") }, { routeCurrent }),
        )
        playback.finish(lease)
        assertFalse(playback.accepts(lease))
        assertTrue(ready.isAdmitted())
        admitted = false
        assertFalse(ready.isAdmitted())
        admitted = true
        routeCurrent = false
        assertFalse(ready.isAdmitted())
        routeCurrent = true
        sources.begin("profile-a", "episode-11")
        assertFalse(ready.isAdmitted())
    }

    @Test
    fun rejectedAttemptRetiresOnlyItsOwnResolvingState() {
        val sources = SourceRequestFence("profile-a")
        val request = sources.begin("profile-a", "episode-10")
        val playback = PlaybackResolveFence()
        val old = playback.begin(request) { false }
        val current = playback.begin(request)
        var state: Playback = Playback.Resolving
        assertFalse(playback.retireIfOwned(old) { state = Playback.Idle })
        assertTrue(state is Playback.Resolving)
        assertTrue(playback.accepts(current))
        assertTrue(playback.retireIfOwned(current) { state = Playback.Idle })
        assertTrue(state is Playback.Idle)
        assertFalse(playback.accepts(current))
    }

    @Test
    fun ordinaryReadyRetainsItsDefaultAdmission() {
        assertTrue(Playback.Ready(Playable("https://example.invalid/video", "Episode")).isAdmitted())
        assertFalse(Playback.Ready(Playable("https://example.invalid/video", "Episode")) { error("retired") }.isAdmitted())
    }

    private fun assertResolverUsesItsOwnLease(body: String, expectedPublicationCount: Int) {
        val cancel = body.indexOf("playbackResolveJob?.cancel()")
        val begin = Regex("val resolveLease = playbackResolveFence\\.begin\\(request(?:,|\\))")
            .find(body)?.range?.first ?: -1
        val launch = body.indexOf("playbackResolveJob = viewModelScope.launch")
        val publisher = detailViewModelSource()
            .substringAfter("private fun publishPlaybackResolve(lease: PlaybackResolveFence.Lease, state: Playback, source: StreamSource? = null): Boolean")
            .substringBefore("/// Re-find sources")
        val publicationGuard = publisher.indexOf("if (!canPublishPlaybackResolve(lease)) {")
        val publication = publisher.indexOf("_playback.value = if (state is Playback.Ready)")
        val finish = publisher.indexOf("playbackResolveFence.finish(lease)")

        assertTrue("The prior resolver must be cancelled before replacing its lease", cancel >= 0)
        assertTrue("Every resolver must capture a new lease", begin > cancel)
        assertTrue("The resolver coroutine must close over its captured lease", launch > begin)
        assertTrue(
            "Every Ready or Failed result must publish through the resolver's exact lease",
            publicationsUseExactLease(body, expectedPublicationCount),
        )
        assertFalse("Resolver bodies may not bypass the lease for Ready", body.contains("_playback.value = Playback.Ready"))
        assertFalse("Resolver bodies may not bypass the lease for Failed", body.contains("_playback.value = Playback.Failed"))
        assertTrue("Publication must first validate its exact lease", publicationGuard >= 0)
        assertTrue("Publication must mutate only after that exact lease validates", publication > publicationGuard)
        assertTrue("Publication must finish that same lease after mutation", finish > publication)
        assertTrue(
            "A rejected admission must return before any Ready or Failed state publication",
            publisher.substring(publicationGuard, publication).contains("return false"),
        )
    }

    private fun publicationsUseExactLease(body: String, expectedPublicationCount: Int): Boolean {
        val publicationLeases = Regex("publishPlaybackResolve\\(\\s*([^,]+)\\s*,")
            .findAll(body)
            .map { it.groupValues[1].trim() }
            .toList()
        return publicationLeases.size == expectedPublicationCount && publicationLeases.all { it == "resolveLease" }
    }

    private fun resolverBody(start: String, end: String): String =
        detailViewModelSource().substringAfter(start).substringBefore(end)

    private fun detailViewModelSource(): String {
        val relativePath = "src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt"
        val candidates = listOf(File(relativePath), File("app/$relativePath"), File("android/app/$relativePath"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }
}
