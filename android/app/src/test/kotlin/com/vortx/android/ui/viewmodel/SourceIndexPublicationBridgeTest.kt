package com.vortx.android.ui.viewmodel

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.SourcePreparationAdoption
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.engine.SourceListModel
import com.vortx.android.engine.SourceListState
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.singularity.SourceIndexClient
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.ui.UiState
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** Pure source-publication fixtures: no native engine, HTTP requests, Android context, or live accounts. */
class SourceIndexPublicationBridgeTest {
    private val ordinary = group("ordinary-1", "Configured add-on", "https://addon.invalid/manifest.json")
    private val ordinaryNamedSingularity = group("own-1", "Singularity", "https://own-addon.invalid/manifest.json")
    private val pooled = group("pooled-1", "Singularity", SourceIndexClient.GROUP_ID)

    @Test fun resumeRequiresTheSameLivePublicationAndRowEvenIfAnOldAssemblyStillShowsIt() {
        var enabled = true
        val bridge = SourceIndexPublicationBridge { enabled }
        val fence = SourceRequestFence("profile")
        val request = fence.begin("profile", "episode")
        val installed = ordinary.copy(streams = listOf(ordinary.streams.single().copy(nativePlaybackToken = "direct")))
        val rows = bridge.accept(request, "mix", listOf(installed, pooled))
        fun allows(group: StreamGroup) = bridge.permitsResume(request, "mix", rows, group.streams.single())
        assertTrue(allows(installed))
        assertTrue(allows(pooled))
        enabled = false
        assertFalse(allows(pooled))
        assertTrue(allows(installed))
        enabled = true
        assertFalse(allows(pooled))
        bridge.accept(request, "mix", listOf(pooled))
        assertFalse(allows(installed))
        assertFalse(allows(pooled))
        bridge.accept(request, "fresh", rows)
        assertFalse(allows(installed))
        assertFalse(allows(pooled))
        val replacement = fence.begin("other", request.targetId)
        bridge.accept(replacement, "mix", rows)
        assertFalse(allows(installed))
        assertFalse(allows(pooled))
        bridge.clear()
        assertFalse(bridge.permitsResume(replacement, "mix", rows, installed.streams.single()))
    }

    @Test fun staleContributorRowsAndRevokedPoolOriginsCannotResumeUnderAnAddonLabel() {
        val request = SourceRequestFence("profile").begin("profile", "epoch")
        val bridge = SourceIndexPublicationBridge()
        val legacy = pooled.copy(base = "", pinOrigin = SourcePinOrigin.local(SourceIndexClient.GROUP_ID))
        val rows = listOf(ordinary, ordinaryNamedSingularity, legacy)
        bridge.accept(request, "epoch", rows)
        bridge.revoke("epoch")
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), bridge.visibleGroups(request, rows))
        assertFalse(bridge.permitsResume(request, "epoch", rows, legacy.streams.single()))
        assertTrue(bridge.permitsResume(request, "epoch", rows, ordinaryNamedSingularity.streams.single()))
        bridge.accept(request, "epoch", emptyList())
        assertFalse(bridge.permitsResume(request, "epoch", rows, ordinary.streams.single()))
        assertFalse(bridge.permitsResume(request, "epoch", rows, ordinaryNamedSingularity.streams.single()))
    }

    @Test fun emptyAssemblyFromBeforeAReplyCannotClearItsRowsOrItsQualityMenu() {
        val bridge = SourceIndexPublicationBridge()
        val fence = SourceRequestFence("profile")
        val request = fence.begin("profile", "movie")
        val ctx = SourceListModel.Context(requestGeneration = request.generation, streamId = request.targetId)
        val original = StreamRanking.reading()
        try {
            val empty = SourceListModel.assemble(emptyList(), emptyList(), emptyList(), emptyList(), emptyList(), ctx)
            assertNull(bridge.rowsAheadOfAssembly(request, empty, listOf(ordinary)))
            val rows = bridge.accept(request, "current", listOf(ordinary))
            assertSame(rows, bridge.rowsAheadOfAssembly(request, empty, rows))
            val options = checkNotNull(bridge.playerQualityOptions(request, empty, rows))
            assertFalse(options.isInitialized())
            assertSame(ordinary.streams.single(), options.value.single().second)
            assertNull(bridge.rowsAheadOfAssembly(request, empty.copy(groups = rows), rows))

            val filtered = SourceListModel.assemble(rows, emptyList(), emptyList(), emptyList(), emptyList(),
                ctx.copy(disabledAddons = setOf(ordinary.addon)))
            assertTrue(filtered.groups.isEmpty())
            assertNull(bridge.rowsAheadOfAssembly(request, filtered, rows))
            assertTrue(checkNotNull(bridge.playerQualityOptions(request, filtered, rows)).value.isEmpty())
            bridge.accept(request, "next", emptyList())
            assertNull(bridge.rowsAheadOfAssembly(request, empty, rows))
            bridge.accept(request, "pool", listOf(pooled))
            bridge.revoke("pool")
            assertNull(bridge.rowsAheadOfAssembly(request, empty, rows))
            bridge.accept(request, "last", rows)
            assertNull(bridge.rowsAheadOfAssembly(fence.begin("profile", "movie"), empty, rows))
        } finally {
            StreamRanking.installReading(original)
        }
    }

    @Test fun earlyQualityChoicesKeepRequestPreferencesWhenAnotherTitleAssembles() {
        val bridge = SourceIndexPublicationBridge()
        val request = SourceRequestFence("profile").begin("profile", "movie")
        val first = source("first", "Provider").copy(title = "Movie 1080p WEB")
        val second = source("second", "Provider").copy(title = "Movie 1080p WEB alternate")
        val rows = listOf(ordinary.copy(streams = listOf(first, second)))
        val ctx = SourceListModel.Context(
            requestGeneration = request.generation, streamId = request.targetId,
            prefs = SourcePrefsSnapshot.DEFAULT.copy(preferTerms = listOf("alternate")),
        )
        val original = StreamRanking.reading()
        try {
            val empty = SourceListModel.assemble(emptyList(), emptyList(), emptyList(), emptyList(), emptyList(), ctx)
            bridge.accept(request, "current", rows)
            StreamRanking.installReading(SourcePrefsSnapshot.DEFAULT)
            val options = checkNotNull(bridge.playerQualityOptions(request, empty, rows))
            assertFalse(options.isInitialized())
            assertSame(second, options.value.single().second)
        } finally {
            StreamRanking.installReading(original)
        }
    }

    @Test fun retainingEarlyRowsAppliesLivePoolRevocationBeforeTheNotificationArrives() {
        var active = true
        val bridge = SourceIndexPublicationBridge { active }
        val request = SourceRequestFence("profile").begin("profile", "movie")
        val state = SourceListState(requestGeneration = request.generation, streamId = request.targetId)
        val rows = bridge.accept(request, "mix", listOf(ordinary, pooled))
        assertSame(rows, bridge.rowsAheadOfAssembly(request, state, rows))
        active = false
        assertEquals(listOf(ordinary), bridge.rowsAheadOfAssembly(request, state, rows))
        val options = checkNotNull(bridge.playerQualityOptions(request, state, rows))
        assertSame(ordinary.streams.single(), options.value.single().second)
    }

    @Test fun queuedMovieReceivesTheLatestVisibleRowsBeforeItsFirstDraw() = runTest {
        val request = SourceRequestFence("profile").begin("profile", "movie")
        val first = UiState.Success(listOf(ordinary))
        val refreshed = UiState.Success(listOf(ordinary.copy(streams = listOf(ordinary.streams.single().copy(id = "new")))))
        val replies = directMovieReplies()
        // Subscribe now, then hold delivery until both offers have run on the same dispatcher turn.
        val waiting = async(start = CoroutineStart.UNDISPATCHED) { withTimeout(1_000) { replies.first() } }
        assertTrue(replies.tryEmit(request to first))
        assertTrue(replies.tryEmit(request to refreshed))
        val (token, visible) = waiting.await()
        assertSame(request, token)
        assertSame(refreshed, visible)
        assertTrue(replies.replayCache.isEmpty())
    }

    @Test fun laterWatchDoesNotReceiveAnEarlierMovieReply() = runTest {
        val fence = SourceRequestFence("profile")
        val replies = directMovieReplies()
        val visible = UiState.Success(listOf(ordinary))
        replies.tryEmit(fence.begin("profile", "old") to visible)
        val waiting = async(start = CoroutineStart.UNDISPATCHED) { withTimeout(1_000) { replies.first() } }
        val current = fence.begin("profile", "new")
        assertTrue(replies.tryEmit(current to visible))
        assertSame(current, waiting.await().first)
    }

    @Test fun directMovieWakeRequiresAllSourcesAndNoPendingPool() {
        val ready = StreamLoadUpdate(listOf(ordinary), 1, 1, terminal = false, selectionReady = true, sourcePublicationId = "movie")
        // Optional metadata can still be pending when the last ordinary stream group arrives.
        assertTrue(ready.isDirectMovieReply { false })
        assertTrue(ready.copy(terminal = true).isDirectMovieReply { false })
        assertFalse(ready.isDirectMovieReply { it == "movie" })
        for (partial in listOf(
            ready.copy(selectionReady = false), ready.copy(selectionOnly = true), ready.copy(timedOut = true),
            ready.copy(total = 2), ready.copy(loaded = 0, total = 0), ready.copy(sourcePublicationId = null),
            ready.copy(groups = emptyList()), ready.copy(groups = listOf(ordinary.copy(streams = emptyList()))),
            ready.copy(groups = listOf(ordinary, ordinaryNamedSingularity)), ready.copy(groups = listOf(pooled)),
        )) assertFalse(partial.isDirectMovieReply { false })
    }

    @Test fun mixedDirectGroupsKeepTheUsualWatchPath() {
        val row = ordinary.streams.single()
        fun snapshot(second: StreamSource) = StreamLoadUpdate(
            listOf(ordinary.copy(streams = listOf(row, second))), 1, 1, terminal = true, sourcePublicationId = "movie",
        )
        assertTrue(snapshot(row.copy(url = "http://fixture.invalid/m")).isDirectMovieReply { false })
        for (other in listOf(
            row.copy(url = null), row.copy(url = "magnet:fixture"), row.copy(isMediaServer = true),
            row.copy(isTorrent = true), row.copy(infoHash = "fixture"), row.copy(communityJsTransport = true),
            row.copy(usenetKnownHash = "fixture"), row.copy(nzbUrl = "nzb"), row.copy(nzbUrls = listOf("nzb")), row.copy(usenetServers = listOf("fixture")),
            row.copy(externalUrl = "fixture"), row.copy(ytId = "fixture"), row.copy(archive = StreamSource.Archive(0, null, listOf(256L))),
        )) assertFalse(snapshot(other).isDirectMovieReply { false })
    }

    @Test fun qualityFallbackDefersTheScanButKeepsTheRowsAndPreferencesAtHandoff() {
        val bridge = SourceIndexPublicationBridge()
        val request = SourceRequestFence("profile").begin("profile", "episode-1")
        val first = source("first", "Provider").copy(title = "Movie 1080p WEB")
        val second = source("second", "Provider").copy(title = "Movie 1080p WEB alternate")
        val groups = listOf(ordinary.copy(streams = listOf(first, second)))
        val state = SourceListState()
        val original = StreamRanking.reading()
        try {
            StreamRanking.installReading(SourcePrefsSnapshot.DEFAULT.copy(preferTerms = listOf("alternate")))
            val options = checkNotNull(bridge.playerQualityOptions(request, state, groups))
            val expected = StreamRanking.resolutionOptions(groups)
            assertSame(second, expected.single().second)
            assertFalse(options.isInitialized())

            StreamRanking.installReading(SourcePrefsSnapshot.DEFAULT)
            val replacement = checkNotNull(bridge.playerQualityOptions(request, state, groups))
            assertSame(first, replacement.value.single().second)
            assertFalse(options.isInitialized())
            assertEquals(expected, options.value)
            assertSame(options.value, options.value)
        } finally {
            StreamRanking.installReading(original)
        }
    }

    @Test fun assembledMenuIsLazyAcrossStateComparisonAndKeepsItsOwnPreferenceSnapshot() {
        val request = SourceRequestFence("profile").begin("profile", "episode-1")
        val bridge = SourceIndexPublicationBridge()
        val first = ordinary.streams.single().copy(title = "1080p WEB")
        val second = pooled.streams.single().copy(title = "1080p WEB alternate")
        val groups = mutableListOf(ordinary.copy(streams = listOf(first)), pooled.copy(streams = listOf(second)))
        fun prefs(prefer: List<String>) = SourcePrefsSnapshot.DEFAULT.copy(
            useAddonOrder = true, preferTerms = prefer, keywordsAreRegex = true, excludeRegex = Regex("diagnostics"),
        )
        val original = StreamRanking.reading()
        fun assemble(reading: SourcePrefsSnapshot) = SourceListModel.assemble(
            groups, emptyList(), emptyList(), emptyList(), emptyList(), SourceListModel.Context(
                requestGeneration = request.generation, streamId = request.targetId, prefs = reading,
            ),
        )
        try {
            bridge.accept(request, "current", groups)
            val state = assemble(prefs(listOf("alternate")))
            val choices = checkNotNull(bridge.playerQualityOptions(request, state, null))
            val equivalent = assemble(prefs(listOf("alternate")))
            assertEquals(state, equivalent)
            assertEquals(state.hashCode(), equivalent.hashCode())
            assertEquals(state, state.copy())
            val next = assemble(prefs(emptyList()))
            assertEquals(state.groups, next.groups)
            assertSame(first, next.best)
            assertSame(first, state.best)
            assertFalse(state == next)
            assertFalse(choices.isInitialized())
            assertSame(choices, bridge.playerQualityOptions(request, state, null))
            groups.clear()
            assertEquals(listOf("1080p"), state.tiers)
            assertFalse(choices.isInitialized())
            assertSame(second, choices.value.single().second)
            assertSame(choices.value, state.resolutionOptions)
            assertSame(first, next.resolutionOptions.single().second)
            assertEquals(state, equivalent)
            val unpublished = checkNotNull(bridge.playerQualityOptions(request, equivalent, null))
            bridge.revoke("current")
            val filtered = checkNotNull(bridge.playerQualityOptions(request, equivalent, equivalent.groups))
            assertSame(first, filtered.value.single().second)
            assertFalse(unpublished.isInitialized())
        } finally {
            StreamRanking.installReading(original)
        }
    }

    @Test fun playerQualitiesReuseOnlyMatchingActivePublicationsAndStripRevokedPoolRows() {
        val bridge = SourceIndexPublicationBridge()
        val request = SourceRequestFence("profile").begin("profile", "episode-1")
        val groups = listOf(ordinary, pooled)
        bridge.accept(request, "current", groups)
        val state = SourceListState(requestGeneration = request.generation, streamId = request.targetId, groups = listOf(pooled))
        val choices = state.resolutionOptions
        assertSame(pooled.streams.single(), choices.single().second)
        assertNull(bridge.playerQualityOptions(null, state, groups))
        assertSame(choices, bridge.playerQualityOptions(request, state, null)?.value)
        assertNull(bridge.playerQualityOptions(request, state.copy(streamId = "episode-2"), null))
        val pending = bridge.playerQualityOptions(request, state.copy(requestGeneration = -1), listOf(ordinary))
        assertSame(ordinary.streams.single(), pending?.value?.single()?.second)

        bridge.revoke("current")
        val fallback = checkNotNull(bridge.playerQualityOptions(request, state, groups))
        assertFalse(fallback.isInitialized())
        assertSame(ordinary.streams.single(), fallback.value.single().second)
        val updated = checkNotNull(bridge.playerQualityOptions(request, state, listOf(ordinaryNamedSingularity, pooled)))
        assertSame(ordinaryNamedSingularity.streams.single(), updated.value.single().second)
    }

    @Test fun replayBeforeFirstSnapshotStripsOnlyPoolAndKeepsLaterOrdinaryPartials() {
        val bridge = SourceIndexPublicationBridge()
        val request = SourceRequestFence("profile").begin("profile", "episode-1")
        assertNull(bridge.revoke("context-1"))
        val initial = StreamLoadUpdate(listOf(ordinary, ordinaryNamedSingularity, pooled), 1, 2,
            terminal = false, sourcePublicationId = "context-1")
        val shown = bridge.accept(request, initial.sourcePublicationId, initial.groups)
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), shown)
        assertSame(ordinaryNamedSingularity, shown.last())

        val newerOrdinary = ordinary.copy(streams = ordinary.streams + source("ordinary-2", ordinary.addon))
        val terminal = initial.copy(groups = listOf(newerOrdinary, ordinaryNamedSingularity, pooled),
            loaded = 2, terminal = true)
        assertEquals(listOf(newerOrdinary, ordinaryNamedSingularity),
            bridge.accept(request, terminal.sourcePublicationId, terminal.groups))
        assertSame(newerOrdinary, requireNotNull(bridge.currentGroups(request)).first())
    }

    @Test fun invalidationAfterTerminalUsesNewestRawAndRejectsCoalescerAndCacheReappearance() {
        val bridge = SourceIndexPublicationBridge()
        val request = SourceRequestFence("profile").begin("profile", "episode-1")
        bridge.accept(request, "context-1", listOf(ordinary, pooled))
        val newerOrdinary = ordinary.copy(streams = ordinary.streams + source("ordinary-2", ordinary.addon))
        val latest = listOf(newerOrdinary, ordinaryNamedSingularity, pooled)
        bridge.recordDecoration(request, latest)

        assertSame(request, bridge.revoke("context-1"))
        assertEquals(listOf(newerOrdinary, ordinaryNamedSingularity), bridge.currentGroups(request))
        assertEquals(listOf(newerOrdinary, ordinaryNamedSingularity), bridge.visibleGroups(request, latest))
        assertEquals(listOf(newerOrdinary, ordinaryNamedSingularity), bridge.recordDecoration(request, latest))
        assertTrue(bridge.isRevoked(request))
    }

    @Test fun revokedUuidCannotAttachToAnotherRequestProfileOrTarget() {
        val fence = SourceRequestFence("profile")
        val bridge = SourceIndexPublicationBridge()
        val first = fence.begin("profile", "episode-1")
        bridge.accept(first, "context-1", listOf(ordinary, pooled))
        val rankingOnly = fence.begin("profile", "episode-1")
        bridge.transferRankingRequest(first, rankingOnly)
        assertEquals("context-1", bridge.publicationId(rankingOnly))
        assertSame(rankingOnly, bridge.revoke("context-1"))

        val otherTarget = fence.begin("profile", "episode-2")
        bridge.transferRankingRequest(rankingOnly, otherTarget)
        assertNull(bridge.publicationId(otherTarget))
        assertNull(bridge.revoke("context-1"))
        val newRows = listOf(ordinary, pooled)
        assertSame(newRows, bridge.accept(otherTarget, "context-2", newRows))
        assertFalse(bridge.isRevoked(otherTarget))

        val otherProfile = fence.begin("other-profile", "episode-2")
        bridge.transferRankingRequest(otherTarget, otherProfile)
        assertNull(bridge.publicationId(otherProfile))
        bridge.clear()
        assertNull(bridge.currentGroups(otherProfile))
        // Clearing accepted ownership does not erase an early revocation that may precede adoption.
        assertEquals(listOf(ordinary), bridge.accept(otherProfile, "context-1", listOf(ordinary, pooled)))
    }

    @Test fun exactPreparedAuthoritySeedsIdBeforeRowsAndStillObservesPostAdoptionRevocation() {
        for (replayedBeforeAdoption in listOf(false, true)) {
            val bridge = SourceIndexPublicationBridge()
            val fence = SourceRequestFence("profile")
            val request = fence.begin("profile", "episode-2")
            val preparation = FixturePreparation(listOf(ordinary, pooled), "prepared-context")
            val prepared = PreparedEpisode("episode-2", ordinary.streams.first(),
                Playable("https://fixture.invalid/playable", "Prepared"), preparation)
            if (replayedBeforeAdoption) assertNull(bridge.revoke(preparation.sourcePublicationId))
            var shown = emptyList<StreamGroup>()
            val handoff = preparedEpisodeHandoff(prepared, commitGate = PlayerSourceSwitchCommitGate(),
                isCurrent = { true }, install = {
                    assertEquals(1, preparation.adoptions)
                    shown = bridge.accept(request, preparation.sourcePublicationId, preparation.groups)
                }, rollback = {})

            assertTrue(handoff.commitIfCurrent { true })
            assertEquals("prepared-context", bridge.publicationId(request))
            if (replayedBeforeAdoption) assertEquals(listOf(ordinary), shown)
            assertSame(request, bridge.revoke("prepared-context"))
            assertEquals(listOf(ordinary), bridge.currentGroups(request))
            assertEquals(1, preparation.adoptions)
        }
    }

    @Test fun retiredPreparationGetterBeatsCachedHandoffRowsBeforeInvalidationOrIoCleanup() {
        val bridge = SourceIndexPublicationBridge()
        val request = SourceRequestFence("profile").begin("profile", "episode-2")
        val cached = listOf(ordinary, pooled)
        val preparation = FixturePreparation(cached, "prepared-context")
        val prepared = PreparedEpisode("episode-2", ordinary.streams.first(),
            Playable("https://fixture.invalid/playable", "Prepared ordinary source"), preparation)
        // The scalar witness retires immediately. Cache cleanup and the replayed invalidation remain queued.
        preparation.poolRetired = true
        var shown = emptyList<StreamGroup>()
        val handoff = preparedEpisodeHandoff(prepared, commitGate = PlayerSourceSwitchCommitGate(),
            isCurrent = { true }, install = { staleHandoffRows ->
                assertSame(cached, staleHandoffRows)
                val publicationId = preparation.sourcePublicationId
                shown = bridge.accept(request, publicationId, preparation.groups)
            }, rollback = {})

        assertTrue(handoff.commitIfCurrent { true })
        assertEquals(listOf(ordinary), shown)
        assertEquals(listOf(ordinary), bridge.currentGroups(request))
        assertFalse(bridge.isRevoked(request))
        assertEquals(1, preparation.adoptions)
    }

    @Test fun rejectedPreparedBRestoresCachedAThroughCurrentScalarWitnessBeforeQueuedCleanup() {
        val currentIds = mutableSetOf("context-A", "context-B")
        val bridge = SourceIndexPublicationBridge { it in currentIds }
        val fence = SourceRequestFence("profile")
        var displayedRequest = fence.begin("profile", "episode-A")
        val cachedPreviousRows = listOf(ordinary, ordinaryNamedSingularity, pooled)
        var shown = bridge.accept(displayedRequest, "context-A", cachedPreviousRows)
        val previousId = bridge.publicationId(displayedRequest)
        val preparation = FixturePreparation(listOf(ordinary, pooled), "context-B")
        val prepared = PreparedEpisode("episode-B", ordinary.streams.first(),
            Playable("https://fixture.invalid/prepared-B", "Prepared ordinary B"), preparation)
        val rejection = IllegalStateException("B rejected before host acknowledgment")
        val handoff = preparedEpisodeHandoff(prepared, commitGate = PlayerSourceSwitchCommitGate(),
            isCurrent = { true }, install = {
                displayedRequest = fence.begin("profile", "episode-B")
                shown = bridge.accept(displayedRequest, preparation.sourcePublicationId, preparation.groups)
            }, rollback = {
                displayedRequest = fence.begin("profile", "episode-A")
                shown = bridge.accept(displayedRequest, previousId, cachedPreviousRows)
            })

        val result = runCatching {
            handoff.commitIfCurrent(hostAuthorityIsCurrent = { true }) {
                // A's epoch is retired synchronously; its cached rows and invalidation are still queued.
                currentIds.remove("context-A")
                throw rejection
            }
        }
        assertSame(rejection, result.exceptionOrNull())
        assertEquals("context-A", bridge.publicationId(displayedRequest))
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), shown)
        assertEquals(shown, bridge.currentGroups(displayedRequest))
        assertTrue(bridge.isRevoked(displayedRequest))
        assertSame(ordinaryNamedSingularity, shown.last())
    }

    @Test fun boundedPendingEventsCannotEraseCurrentRevocationAndUnknownContextsStayPoolFree() {
        val validIds = setOf("current-context", "last-pending", "fresh-context")
        val bridge = SourceIndexPublicationBridge { it in validIds }
        val fence = SourceRequestFence("profile")
        val request = fence.begin("profile", "episode-1")
        val groups = listOf(ordinary, ordinaryNamedSingularity, pooled)
        bridge.accept(request, "current-context", groups)
        assertSame(request, bridge.revoke("current-context"))
        // Only the latest pending id is retained. The current publication's own revoked bit survives.
        repeat(512) { bridge.revoke("unrelated-old-context-$it") }
        assertEquals(listOf(ordinary, ordinaryNamedSingularity),
            bridge.accept(request, "current-context", groups))
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), bridge.visibleGroups(request, groups))
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), bridge.recordDecoration(request, groups))

        bridge.clear()
        assertNull(bridge.revoke("last-pending"))
        val next = fence.begin("profile", "episode-2")
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), bridge.accept(next, "last-pending", groups))
        assertSame(groups, bridge.accept(next, "fresh-context", groups))
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), bridge.accept(next, "unknown-context", groups))
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), bridge.accept(next, null, groups))
    }

    @Test fun repositoryPoolBaseNeverRecontributesButConfiguredSingularityAddonDoes() {
        val captured = SourceListModel.contributionGroups(
            listOf(ordinary, ordinaryNamedSingularity, pooled), emptyList(), emptySet())
        assertEquals(listOf(ordinary, ordinaryNamedSingularity), captured)
        assertSame(ordinaryNamedSingularity, captured.last())
        val displayed = SourceListModel.assemble(listOf(ordinary, ordinaryNamedSingularity, pooled),
            emptyList(), emptyList(), emptyList(), emptyList(), SourceListModel.Context()).groups
        assertTrue(displayed.any { it.base == SourceIndexClient.GROUP_ID })
        assertTrue(displayed.any { it.base == ordinaryNamedSingularity.base })
    }

    private fun source(id: String, addon: String) =
        StreamSource(id, addon, "Fixture", url = "https://fixture.invalid/$id")

    private fun group(id: String, addon: String, base: String) =
        StreamGroup(addon, listOf(source(id, addon)), base = base)

    private class FixturePreparation(
        private val cachedGroups: List<StreamGroup>,
        override val sourcePublicationId: String,
    ) : SourcePreparation {
        override val owner = ContinueWatchingOwner("profile", "account", "principal", true, 1)
        var poolRetired = false
        override val groups: List<StreamGroup>
            get() = if (poolRetired) cachedGroups.filterNot { it.base == SourceIndexClient.GROUP_ID } else cachedGroups
        var adoptions = 0
        override fun isCurrent() = true
        override fun updates(): Flow<StreamLoadUpdate> = flowOf(StreamLoadUpdate(groups, 1, 1,
            terminal = true, sourcePublicationId = sourcePublicationId))
        override suspend fun resolve(source: StreamSource): Result<Playable> =
            Result.failure(IllegalStateException("No resolve is needed for this handoff fixture"))
        override fun adopt(): SourcePreparationAdoption? {
            if (adoptions != 0) return null
            adoptions++
            return object : SourcePreparationAdoption {
                // Deliberately stale fixture: install must reread the preparation after actual adoption.
                override val groups = cachedGroups
                override val sourcePublicationId = this@FixturePreparation.sourcePublicationId
                override fun rollback() = Unit
            }
        }
        override fun close() = Unit
    }
}
