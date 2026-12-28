package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class DirectLinkDisplayGroupsTest {
    @Test
    fun `direct only removes raw torrents but preserves every resolved and direct row`() {
        val rawTorrent = source("raw", isTorrent = true, infoHash = HASH)
        val resolvedDebrid = source(
            "resolved",
            isTorrent = true,
            infoHash = HASH,
            url = "https://debrid.example/file",
        )
        val direct = source("direct", url = "https://cdn.example/file")
        val externalTorrent = source(
            "external-torrent",
            isTorrent = true,
            infoHash = HASH,
            externalUrl = "https://addon.example/resolve",
        )
        val fakeDirectTorrent = source(
            "fake-direct-torrent",
            isTorrent = true,
            infoHash = HASH,
            url = "magnet:?xt=urn:btih:$HASH",
        )
        val mediaServer = source(
            "server",
            isTorrent = true,
            infoHash = HASH,
            isMediaServer = true,
        )
        val groups = listOf(
            StreamGroup(
                "Provider",
                listOf(rawTorrent, resolvedDebrid, direct, externalTorrent, fakeDirectTorrent, mediaServer),
            ),
        )

        val display = SourceListModel.directLinkDisplayGroups(groups, enabled = true)

        assertEquals(listOf("resolved", "direct", "server"), display.flatMap { it.streams }.map { it.id })
        assertSame(groups, SourceListModel.directLinkDisplayGroups(groups, enabled = false))
    }

    @Test
    fun `smart source ranking input cannot contain a raw torrent`() {
        val rawTorrent = source("raw", isTorrent = true, infoHash = HASH)
        val direct = source("direct", url = "https://cdn.example/file")
        val smartInput = SourceListModel.directLinkDisplayGroups(
            listOf(StreamGroup("Provider", listOf(rawTorrent, direct))),
            enabled = true,
        )

        val picked = StreamRanking.best(smartInput, prefs = SourcePrefsSnapshot.DEFAULT)

        assertFalse(smartInput.flatMap { it.streams }.any { it.id == "raw" })
        assertEquals("direct", picked?.id)
    }

    @Test
    fun `detail immediate paint and smart picks consume the shared filtered input`() {
        val source = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")

        assertTrue(source.contains("val displayContext = lastCtx?.takeIf { it.requestGeneration == request.generation } ?: ctx"))
        // Paint and Smart Source share at most one scan per update. Server-only progress,
        // unchanged rows and unused selection-only replies must not eagerly scan the add-ons.
        assertTrue(source.contains("val displayRaw by lazy(LazyThreadSafetyMode.NONE) { SourceListModel.displayGroups(raw, displayContext) }"))
        assertTrue(source.contains("update.isDirectMovieReply(repo::isSourcePoolPublicationCurrent) && displayRaw.isNotEmpty()"))
        assertTrue(source.contains("_streams.value = UiState.Success(displayRaw)"))
        assertTrue(source.contains("val assembled = sourceModel.awaitSettledTarget("))
        assertTrue("Settled Smart Source pick must observe current publication visibility", settledPickUsesCurrentVisibleGroups(source))
        assertTrue(source.contains("displayRaw,\n                                continuity = null,"))
        assertTrue(source.contains("sticky = sticky,"))
        assertTrue(source.contains("providerPenalty = unhealthy,"))
    }

    @Test
    fun `settled pick source contract rejects visibility and post await admission bypasses`() {
        val source = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        assertTrue(settledPickUsesCurrentVisibleGroups(source))
        listOf(
            "sourcePublicationBridge.visibleGroups(request, state.groups)" to "state.groups",
            "if (rankedGroups === state.groups) state.best else StreamRanking.best(" to "state.best ?: StreamRanking.best(",
            "automaticChoiceForAdvance(episodeId)?.eligible(visible).orEmpty()" to "visible",
            "if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return@collect" to "",
        ).forEach { (before, after) ->
            assertTrue("Negative control must change production source: $before", source.contains(before))
            assertFalse("Unsafe settled pick was accepted: $before", settledPickUsesCurrentVisibleGroups(source.replace(before, after)))
        }
    }

    private fun settledPickUsesCurrentVisibleGroups(source: String): Boolean {
        val await = source.indexOf("val assembled = sourceModel.awaitSettledTarget(")
        val use = source.indexOf("assembled?.let { state ->", await.coerceAtLeast(0))
        if (await < 0 || use <= await) return false
        val admission = source.substring(await, use)
        if (!admission.contains("requestGeneration = request.generation") || !admission.contains("streamId = episodeId") ||
            !admission.contains("if (!sourceRequestFence.accepts(request, sourceSticky.currentProfileId())) return@collect")) return false
        val body = bracedBlock(source, use).content
        val visible = body.indexOf("val visible = sourcePublicationBridge.visibleGroups(request, state.groups)")
        val eligibility = body.indexOf("rankedGroups = if (hint == null) visible else")
        val filter = body.indexOf("automaticChoiceForAdvance(episodeId)?.eligible(visible).orEmpty()")
        val pick = body.indexOf("if (rankedGroups === state.groups) state.best else StreamRanking.best(")
        return visible >= 0 && eligibility > visible && filter > eligibility && pick > filter &&
            body.substring(pick).contains("rankedGroups,") &&
            listOf("continuity = hint?.first", "binge = hint?.second", "pin = currentPin()", "sticky = sticky",
                "providerPenalty = unhealthy", "prefs = ctx.prefs").all { body.substring(pick).contains(it) }
    }

    @Test
    fun `manual sticky write follows accepted ready publication`() {
        val source = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val play = source.substringAfter("private fun play(\n        source: StreamSource,")
            .substringBefore("/**\n     * Resolve an in-player source")
        val accepted = play.indexOf("if (!canPublishPlaybackResolve(resolveLease)) {")
        val staleLeaseClosed = play.indexOf("result.getOrNull()?.playbackLease?.close()")
        val published = play.indexOf("publishPlaybackResolve(resolveLease, nextPlayback, chosen)")
        val readyGate = play.indexOf("if (nextPlayback is Playback.Ready)", published)
        val staged = play.indexOf("stageSourcePresentation(chosen, nextPlayback.playable, stickyWrite, explicit = manualPick,")
        val confirming = source.substringAfter("fun confirmPresentedSource(").substringBefore("fun recordBingeDimensions(")
        val acceptedMount = confirming.indexOf("if (!presentation.confirms(video, progressOwner)) return")
        val persisted = confirming.indexOf("sourceSticky.record(")

        assertTrue(accepted >= 0)
        assertTrue(staleLeaseClosed > accepted)
        assertTrue(published > accepted)
        assertTrue(readyGate > published)
        assertTrue(staged > readyGate)
        assertTrue(!play.contains("sourceSticky.record("))
        assertTrue(acceptedMount >= 0 && persisted > acceptedMount)
    }

    @Test
    fun `profile switch cancels invalidates clears and rebuilds`() {
        val source = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val rebuild = source.substringAfter("private fun rebuildForProfile(profileId: String)")
            .substringBefore("private suspend fun loadSources")
        val cancelResolve = rebuild.indexOf("cancelPlaybackResolveForSourceTargetInvalidation()")
        val invalidateSources = rebuild.indexOf("sourceRequestFence.invalidate(profileId)")

        assertTrue(rebuild.contains("sourceLoadJob?.cancel()"))
        assertTrue(cancelResolve >= 0)
        assertTrue(invalidateSources >= 0)
        assertTrue("Profile rebuild must revoke resolver authority before advancing the source fence", cancelResolve < invalidateSources)
        assertTrue(rebuild.contains("sourceSticky.onProfileChanged()"))
        assertTrue(rebuild.contains("torbox.reset(invalidGeneration, clearCache = true)"))
        assertTrue(rebuild.contains("singularity.reset(invalidGeneration)"))
        assertTrue(rebuild.contains("startSourceLoad(target?.id)"))
    }

    @Test
    fun `source target invalidation revokes resolver before cancellation and generation advance`() {
        val source = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val helper = source.substringAfter("fun abandonPlaybackResolve()")
            .substringBefore("fun abandonPlaybackRoute()")
        val startLoad = source.substringAfter("private fun startSourceLoad")
            .substringBefore("/**\n     * Retire an in-flight detail resolver")

        val acceptedGuard = helper.indexOf("if (playbackResolveFence.invalidateForSourceRequest(request)) {")
        val acceptedResolve = bracedBlock(helper, acceptedGuard)
        val cancel = acceptedResolve.content.indexOf("playbackResolveJob?.cancel()")
        val targetCancel = startLoad.indexOf("cancelPlaybackResolveForSourceTargetInvalidation()")
        val targetAdvance = startLoad.indexOf("sourceRequestFence.begin")

        assertTrue(acceptedGuard >= 0)
        assertTrue(targetCancel >= 0)
        assertTrue(targetAdvance >= 0)
        assertTrue("Cancellation must be owned by the token-matching lease invalidation", cancel >= 0)
        assertTrue("Idle must stay inside the nested Resolving mutation block", resolvingGuardOwnsIdle(helper))
        assertTrue(targetCancel < targetAdvance)
        assertFalse(
            "Idle must not escape the token-matching lease guard",
            helper.removeRange(acceptedGuard, acceptedResolve.endExclusive)
                .contains("_playback.value = Playback.Idle"),
        )
    }

    @Test
    fun `abandon contract rejects idle moved after resolving guard`() {
        val source = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val helper = source.substringAfter("fun abandonPlaybackResolve()")
            .substringBefore("fun abandonPlaybackRoute()")
        val acceptedResolve = bracedBlock(
            helper,
            helper.indexOf("if (playbackResolveFence.invalidateForSourceRequest(request)) {"),
        )
        val resolvingGuard = acceptedResolve.content.indexOf("if (_playback.value is Playback.Resolving) {")
        val resolving = bracedBlock(acceptedResolve.content, resolvingGuard)
        val resolvingSource = acceptedResolve.content.substring(resolvingGuard, resolving.endExclusive)
        val idleOutsideResolving = helper.replace(
            resolvingSource,
            resolvingSource.replace("_playback.value = Playback.Idle", "") +
                "\n        _playback.value = Playback.Idle",
        )

        assertFalse(
            "A later Idle inside the outer token guard is still an escaped Resolving mutation",
            resolvingGuardOwnsIdle(idleOutsideResolving),
        )
    }

    @Test
    fun `every target and dismiss path abandons a stale resolver`() {
        val viewModel = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val phone = readProjectFile("src/main/kotlin/com/vortx/android/ui/VortXApp.kt")
        val tv = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvApp.kt")

        assertTrue(methodBody(viewModel, "fun retryMeta()", "fun selectEpisode").contains("cancelPlaybackResolveForSourceTargetInvalidation()"))
        assertTrue(methodBody(viewModel, "fun clearPlayback()", "fun clearMutationError").contains("abandonPlaybackResolve()"))
        assertTrue(methodBody(viewModel, "private fun startSourceLoad", "/**\n     * Retire").contains("cancelPlaybackResolveForSourceTargetInvalidation()"))

        assertCallbackAbandonsBeforeRoute(phone, "// Hardware/gesture back pops the player overlay", "BackHandler {", "DisposableEffect(historyIdentity, advanceVm)", "advanceVm?.abandonPlaybackRoute()")
        assertCallbackAbandonsBeforeRoute(phone, "PlayerScreen(\n                    playable = playable,", "onBack = {", "onError = {", "advanceVm?.abandonPlaybackRoute()")
        assertCallbackAbandonsBeforeRoute(phone, "PlayerScreen(\n                    playable = playable,", "onError = {", "// Natural end of the stream", "advanceVm?.abandonPlaybackRoute()")
        assertCallbackAbandonsBeforeRoute(phone, "UpNextOverlay(\n                        episode = nextEp,", "onCancel = cancel@{", "},\n                    )", "advanceVm.abandonPlaybackRoute()")
        val cancelNext = bracedBlock(phone, phone.indexOf("onCancel = cancel@{", phone.indexOf("episode = nextEp,")))
        assertTrue("A stale cancel must leave the active episode alone", cancelNext.content.trimStart()
            .startsWith("if (upNext !== nextEp || !ownsReplacement()) return@cancel"))
        assertCallbackAbandonsBeforeRoute(phone, "ManualSourcePickOverlay(\n                            candidates = advanceVm.manualSourceOptions(),", "onClose = {", "},\n                        )", "advanceVm.abandonPlaybackRoute()")
        assertCallbackAbandonsBeforeRoute(phone, "// System Back closes the detail overlay", "BackHandler {", "DetailScreen(", "detailVm.abandonPlaybackRoute()")
        assertCallbackAbandonsBeforeRoute(phone, "DetailScreen(\n                    liveBackups = backups,\n                    viewModel = detailVm,", "onBack = {", "// DetailScreen supplies", "detailVm.abandonPlaybackRoute()")

        // The downloaded Up Next offer only answers its choice. A decline returns false, so the player
        // exits through onBack, which the PlayerScreen onBack check above proves abandons first.
        val downloadedOfferStart = "downloadedUpNext?.let { (next, choice) ->"
        assertEquals("Downloaded Up Next offer must have one call site", 1, phone.split(downloadedOfferStart).size - 1)
        val downloadedOffer = phone.substringAfter(downloadedOfferStart).substringBefore("val nextEp = upNext")
        assertTrue("Downloaded Up Next cancel must only decline the offer", downloadedOffer.contains("onCancel = { choice.complete(null) },"))
        assertFalse("A declined downloaded offer must not route around onBack", downloadedOffer.contains("playing = null"))
        val declinedStart = "if (automatic == null) {"
        assertEquals("Declined downloaded branch must be unique", 1, phone.split(declinedStart).size - 1)
        val declined = bracedBlock(phone, phone.indexOf(declinedStart))
        assertTrue("A declined downloaded offer must hand exit back to the player", declined.content.contains("return@downloadedEnd false"))

        val noArgumentRetirement = bracedBlock(viewModel, viewModel.indexOf("fun abandonPlaybackRoute()"))
        assertTrue(noArgumentRetirement.content.contains("abandonPlaybackRoute(preserveRandomEpisodePick = false)"))
        val routeRetirement = bracedBlock(viewModel,
            viewModel.indexOf("internal fun abandonPlaybackRoute(preserveRandomEpisodePick: Boolean)"))
        assertTrue(routeRetirement.content.contains("pendingAutoPick = false"))
        assertTrue(routeRetirement.content.contains("pendingAdvanceHint = null"))
        // Leaving playback discards the warm next-episode source, directly or through the audio-intent reset.
        val audioReset = methodBody(viewModel, "private fun resetPlaybackAudioIntent", "/** Rank-only refresh")
        assertTrue(
            routeRetirement.content.contains("invalidateWarmNextSource()") ||
                (routeRetirement.content.contains("resetPlaybackAudioIntent()") &&
                    audioReset.contains("invalidateWarmNextSource()")),
        )
        assertTrue(routeRetirement.content.contains("abandonPlaybackResolve()"))
        assertTrue(routeRetirement.content.contains("_playback.value = Playback.Idle"))

        val tvReturnToBrowse = methodBody(tv, "fun returnToBrowse()", "if (playable != null)")
        val tvRevoke = tvReturnToBrowse.indexOf("playerVm?.abandonPlaybackRoute()")
        val tvDismiss = tvReturnToBrowse.indexOf("playing = null")
        assertTrue("TV returnToBrowse must revoke the active resolver", tvRevoke >= 0)
        assertTrue("TV returnToBrowse must dismiss the player", tvDismiss >= 0)
        assertTrue("TV returnToBrowse must revoke before dismissal", tvRevoke < tvDismiss)

        val tvPlayerRoutes = tv.substringAfter("// D-pad Back pops the player")
            .substringBefore("onSourceFailed =")
        assertTrue(tvPlayerRoutes.contains("BackHandler(onBack = ::exitPlayer)"))
        assertTrue(tvPlayerRoutes.contains("onBack = ::exitPlayer"))
        assertTrue(tvPlayerRoutes.contains("onError = ::exitPlayer"))
        assertEquals(3, tvPlayerRoutes.split("::exitPlayer").size - 1)
        val exitPlayer = bracedBlock(tv, tv.indexOf("fun exitPlayer()"))
        assertTrue(exitPlayer.content.contains("cancelPreload()"))
        assertTrue(exitPlayer.content.contains("returnToBrowse()"))
        assertCallbackAbandonsBeforeRoute(
            tv, "TvDetailScreen(\n                        liveBackups = backups,\n                        viewModel = detailVm,",
            "onBack = {", "onOpenCastMatch =", "detailVm.abandonPlaybackRoute()",
            expectedDismissal = "detail = castReturn.pop(current, routeGeneration, detailGeneration)",
        )
    }

    private fun methodBody(source: String, start: String, end: String): String =
        source.substringAfter(start).substringBefore(end)

    private fun resolvingGuardOwnsIdle(helper: String): Boolean {
        val acceptedGuard = helper.indexOf("if (playbackResolveFence.invalidateForSourceRequest(request)) {")
        if (acceptedGuard < 0) return false
        val acceptedResolve = bracedBlock(helper, acceptedGuard)
        val resolvingGuard = acceptedResolve.content.indexOf("if (_playback.value is Playback.Resolving) {")
        if (resolvingGuard < 0) return false
        val resolving = bracedBlock(acceptedResolve.content, resolvingGuard)
        return resolving.content.contains("_playback.value = Playback.Idle") &&
            !acceptedResolve.content.removeRange(resolvingGuard, resolving.endExclusive)
                .contains("_playback.value = Playback.Idle")
    }

    private fun bracedBlock(source: String, guardStart: Int): BracedBlock {
        assertTrue("Missing accepted-resolve guard", guardStart >= 0)
        val openBrace = source.indexOf('{', guardStart)
        assertTrue("Accepted-resolve guard must open a block", openBrace >= 0)
        var depth = 0
        for (index in openBrace until source.length) {
            when (source[index]) {
                '{' -> depth += 1
                '}' -> {
                    depth -= 1
                    if (depth == 0) return BracedBlock(source.substring(openBrace + 1, index), index + 1)
                }
            }
        }
        error("Accepted-resolve guard has no closing brace")
    }

    private data class BracedBlock(val content: String, val endExclusive: Int)

    private fun assertCallbackAbandonsBeforeRoute(
        source: String,
        scopeStart: String,
        callbackStart: String,
        callbackEnd: String,
        abandon: String,
        expectedDismissal: String? = null,
    ) {
        val scopeIndex = source.indexOf(scopeStart)
        assertTrue("Missing callback scope $scopeStart", scopeIndex >= 0)
        assertEquals("Ambiguous callback scope $scopeStart", -1, source.indexOf(scopeStart, scopeIndex + 1))
        val startIndex = source.indexOf(callbackStart, scopeIndex + scopeStart.length)
        assertTrue("Missing callback start $callbackStart after $scopeStart", startIndex >= 0)
        val endIndex = source.indexOf(callbackEnd, startIndex + callbackStart.length)
        assertTrue("Missing callback end $callbackEnd after $callbackStart", endIndex >= 0)
        val body = source.substring(startIndex, endIndex)
        val revoke = body.indexOf(abandon)
        val route = expectedDismissal?.let { body.indexOf(it) }
            ?: body.indexOf("playing = null").takeIf { it >= 0 }
            ?: body.indexOf("openDetail(null)").takeIf { it >= 0 }
            ?: body.indexOf("detail = null")
        assertTrue("Missing $abandon after $callbackStart", revoke >= 0)
        assertTrue("Missing route dismissal after $callbackStart", route >= 0)
        assertTrue("$abandon must precede route dismissal", revoke < route)
    }

    private fun source(
        id: String,
        isTorrent: Boolean = false,
        isMediaServer: Boolean = false,
        infoHash: String? = null,
        url: String? = null,
        externalUrl: String? = null,
    ) = StreamSource(
        id = id,
        addon = "Provider",
        title = "1080p",
        isTorrent = isTorrent,
        isMediaServer = isMediaServer,
        infoHash = infoHash,
        url = url,
        externalUrl = externalUrl,
    )

    private fun readProjectFile(relativePath: String): String {
        val candidates = listOf(File(relativePath), File("app/$relativePath"), File("android/app/$relativePath"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }

    private companion object {
        const val HASH = "abcdef0123456789abcdef0123456789abcdef01"
    }
}
