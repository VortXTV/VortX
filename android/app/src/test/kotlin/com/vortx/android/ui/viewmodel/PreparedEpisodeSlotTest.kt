package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamSource
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.Episode
import com.vortx.android.data.*
import com.vortx.android.player.*
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.sources.SourceRequestFence
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.ExperimentalCoroutinesApi
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PreparedEpisodeSlotTest {

    @Test fun preparedHandoffsUseTheFreshTargetClockOnlyForPicksAndPreviouslyShownEpisodes() = runBlocking {
        fun context(n: Int) = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "episode-$n",
            "series", 1, n, "Show", null, PlaybackContext.Provenance(null, null, false, null, null), 17)
        for (advance in listOf(true, false)) for (seen in listOf(true, false)) {
            val preparation = Preparation()
            val original = preparation.resolveAction
            preparation.resolveAction = { original().copy(playbackContext = context(2), startPositionMs = 36_000L) }
            val slot = PreparedEpisodeSlot<Long>({ it == 1L })
            val ticket = slot.begin(1L)
            assertTrue(slot.prepare(ticket, "episode-2", preparation, { it.first().streams.first() }))
            val claim = requireNotNull(slot.claim("episode-2"))
            val coordinator = PlayerSourceSwitchCoordinator()
            val outer = coordinator.replaceOuterSession()
            val state = PlayerSourceSwitchState(outer, Playable("https://fixture.invalid/old", "Old",
                playbackContext = context(1), watchPartyVideoId = "episode-1", startPositionMs = 440_000L), null)
            if (seen) state.presentedEpisodes.record(state.playable.copy(playbackContext = context(2),
                watchPartyVideoId = "episode-2"), PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
            var host = beginPlayerEpisodeSwitch(state, Episode("episode-2", "Second", 1, 2),
                requireNotNull(coordinator.beginRequest(outer)), advance = advance)
            val received = claim.episode.playable.copy(watchPartyVideoId = "episode-2", startPositionMs = 83_000L)
            val resolution = preparedEpisodeHandoff(claim.episode, playable = received,
                commitGate = PlayerSourceSwitchCommitGate(), isCurrent = { slot.accepts(ticket) }, install = {}, rollback = {})
            resolveAndApplyPlayerEpisodeSwitch(coordinator, requireNotNull(host.pendingEpisodeSwitch),
                resolver = { Result.success(resolution) }, currentState = { host },
                publishState = { accepted, acknowledge -> host = accepted; acknowledge() })
            assertEquals(1L, host.revision)
            assertEquals(if (advance && !seen) 0L else 83_000L, host.playable.startPositionMs)
            assertEquals(!advance || seen, host.episodeResume?.pending == true)
            assertEquals(0L, host.forEngine(-1L).startPositionMs)
            assertEquals(1, preparation.fetches)
            assertEquals(1, preparation.resolves)
            host.playable.playbackLease?.close()
        }
    }

    private class Preparation : SourcePreparation {
        override val owner = ContinueWatchingOwner("native", "account", "profile", true, 1)
        val source = StreamSource("source", "Fixture", "Prepared", url = "https://fixture.invalid/video")
        override val groups = listOf(StreamGroup("Fixture", listOf(source)))
        var fetches = 0
        var resolves = 0
        var closes = 0
        var leaseCloses = 0
        var adoptions = 0
        var rollbacks = 0
        var current = true
        var adopted = false
        var resolveAction: suspend () -> Playable = {
            Playable("https://fixture.invalid/video", "Prepared", startPositionMs = 999,
                headers = mapOf("X-Fixture" to "prepared"), externalSubtitles = listOf("https://fixture.invalid/subtitle.vtt"),
                playbackLease = AutoCloseable { leaseCloses++ })
        }
        override fun isCurrent() = current
        override fun updates(): Flow<StreamLoadUpdate> = flow {
            fetches++
            emit(StreamLoadUpdate(groups, 1, 1, terminal = true))
        }
        var resolveFor: (suspend (StreamSource) -> Result<Playable>)? = null
        override suspend fun resolve(source: StreamSource): Result<Playable> {
            resolves++
            resolveFor?.let { return it(source) }
            return Result.success(resolveAction())
        }
        override fun adopt(): SourcePreparationAdoption? {
            if (!current || adopted) return null
            adopted = true; adoptions++
            return object : SourcePreparationAdoption {
                override val groups = this@Preparation.groups
                override fun rollback() { rollbacks++; current = false }
            }
        }
        override fun close() { if (!adopted && current) { current = false; closes++ } }
    }

    @Test fun exactAdvanceReusesOneInFlightPreparationAndClaimsItOnlyOnce() = runTest {
        val policy = NextEpisodePreloadPolicy()
        val owner = NextEpisodePreloadTaskOwner(this) { testScheduler.currentTime }
        val target = NextEpisodePreloadPolicy.Target("episode-2", 7)
        val attempt = requireNotNull(policy.evaluate(target, 400_000, 1_000_000, testScheduler.currentTime))
        val preparation = Preparation()
        val slot = PreparedEpisodeSlot<Int>({ it == 1 })
        val ticket = slot.begin(1)
        val resolve = preparation.resolveAction
        preparation.resolveAction = { kotlinx.coroutines.delay(135); resolve() }
        owner.launch(target, prepare = {
            slot.prepare(ticket, target.episodeId, preparation, { preparation.source })
                .also { kotlinx.coroutines.delay(1_000) } // optional post-publication work must not hold up the switch
        }, onComplete = { policy.complete(attempt, it, testScheduler.currentTime) }, attempt = attempt)
        runCurrent()
        val pending = requireNotNull(slot.pendingTicket())
        assertSame(ticket, pending)
        assertNull(slot.claim(target.episodeId))
        assertTrue(owner.handoff(policy, target, pending.publication, 20_000) { slot.accepts(pending) })
        assertEquals(135L, testScheduler.currentTime)
        assertNull(slot.pendingTicket())
        val claim = requireNotNull(slot.claim(target.episodeId))
        assertSame(ticket, claim.ticket)
        assertNull(slot.claim(target.episodeId))
        assertEquals(1, preparation.fetches)
        assertEquals(1, preparation.resolves)
        claim.episode.close()
        runCurrent()
        assertEquals(1, preparation.closes)
    }

    @Test fun speculativeWinnerKeepsMetadataButCannotFallThroughToAProviderOrAnotherChoice() = runTest {
        var owner = 0
        val staged = mutableListOf<Int>()
        repeat(100) { focus ->
            val preparation = Preparation()
            val direct = preparation.source
            preparation.resolveAction = { Playable(requireNotNull(direct.url), direct.title) }
            val candidates = listOf(direct, direct.copy(isTorrent = true, infoHash = "a".repeat(40)),
                direct.copy(infoHash = "hash"), direct.copy(fileIdx = 0), direct.copy(nzbUrl = "nzb"),
                direct.copy(nzbUrls = listOf("nzb")), direct.copy(ytId = "clip"), direct.copy(externalUrl = "link"),
                direct.copy(communityJsTransport = true), direct.copy(usenetKnownHash = "hash"),
                direct.copy(usenetServers = listOf("server")), direct.copy(fileMustInclude = "file"))
            val pick = candidates[focus % candidates.size]
            val slot = PreparedEpisodeSlot<Int>({ it == owner },
                warmTorrent = { error("unexpected torrent warm") },
                transportUserAgent = { "fixture".takeIf { SourceWarmer.canReadMediaBeforePlay } },
                probeTransport = { _, _ -> error("unexpected speculative media read") })
            val ticket = slot.begin(++owner)
            if (focus % 7 == 0) owner++
            val ok = slot.prepare(ticket, "episode", preparation, {
                if (focus % 5 == 0) owner++
                pick.takeIf(SourceWarmer::canStageLocally)
            }, alternates = {
                if (focus % 8 == 0) owner++
                listOf(direct)
            })
            val allowed = focus % 7 != 0 && focus % 5 != 0 && focus % 8 != 0 && pick === direct
            assertEquals(if (focus % 7 == 0) 0 else 1, preparation.fetches)
            assertEquals(allowed, ok)
            assertEquals(if (allowed) 1 else 0, preparation.resolves)
            if (ok) staged += focus
            slot.invalidate()
            assertEquals(1, preparation.closes)
        }
        assertEquals(listOf(12, 36), staged)
    }

    @Test fun instantPlaybackRejectsResolvedPeerBeforeWarmingAndReleasesExactlyOnce() = runTest {
        val preparation = Preparation()
        preparation.resolveAction = { Playable("http://fixture.invalid/resolved", "Claimed cached", isTorrent = true,
            playbackLease = AutoCloseable { preparation.leaseCloses++ }) }
        var warms = 0
        val slot = PreparedEpisodeSlot<Long>({ true }, warmTorrent = { warms++; true })
        assertFalse(slot.prepare(slot.begin(1), "episode-2", preparation, { preparation.source },
            admitResolved = { !it.isTorrent }))
        assertEquals(0, warms)
        assertFalse(slot.hasReady("episode-2"))
        slot.invalidate()
        assertEquals(1, preparation.leaseCloses)
        assertEquals(1, preparation.closes)
    }

    @Test fun anInstantPreparationMovesPastARefusedWatchedHashToTheNextRankedRow() = runTest {
        // The watched release's hash leads the instant binge; the debrid service cannot serve it, so the preparation
        // keeps the next ranked row rather than leaving the next episode to the source list.
        val preparation = Preparation()
        val watchedHash = StreamSource("watched", "Fixture", "Prepared 1080p", isTorrent = true, infoHash = "a".repeat(40))
        val tried = mutableListOf<String>()
        preparation.resolveFor = { source ->
            tried += source.id
            if (source.isTorrent) Result.failure(IllegalStateException("no cached link"))
            else Result.success(Playable("https://fixture.invalid/video", "Prepared",
                playbackLease = AutoCloseable { preparation.leaseCloses++ }))
        }
        val slot = PreparedEpisodeSlot<Long>({ true }, warmTorrent = { error("a direct link is never warmed") })
        assertTrue(slot.prepare(slot.begin(1), "episode-2", preparation, { watchedHash },
            admitResolved = { !it.isTorrent }, alternates = { listOf(watchedHash, preparation.source) }))
        assertEquals(listOf("watched", "source"), tried)
        val claim = requireNotNull(slot.claim("episode-2"))
        assertEquals("source", claim.episode.source.id)
        claim.episode.close()
        assertEquals(1, preparation.leaseCloses)
        // Without alternates the refusal ends the preparation, as before.
        val single = Preparation().also { it.resolveFor = { Result.failure(IllegalStateException("no cached link")) } }
        assertFalse(slot.prepare(slot.begin(2), "episode-2", single, { watchedHash }, admitResolved = { !it.isTorrent }))
        assertEquals(1, single.resolves)
    }

    @Test fun aRawTorrentIsNeverReadyUntilItsExactTransportPassesTheWarm() = runTest {
        for (fast in listOf(true, false)) {
            val preparation = Preparation()
            preparation.resolveAction = { Playable("http://fixture.invalid/file", "Raw", isTorrent = true,
                playbackLease = AutoCloseable { preparation.leaseCloses++ }) }
            var warmed = ""
            val slot = PreparedEpisodeSlot<Long>({ true }, warmTorrent = { warmed = it.url; fast })
            assertEquals(fast, slot.prepare(slot.begin(1), "episode-2", preparation, { preparation.source }))
            assertEquals("http://fixture.invalid/file", warmed)
            assertEquals(fast, slot.hasReady("episode-2"))
            slot.invalidate()
            assertEquals(1, preparation.leaseCloses)
        }
    }

    @Test fun automaticAndManualPreparedHandoffsConsumeOnceWithoutNewProviderOrResolverCalls() = runBlocking {
        for (automatic in listOf(false, true)) {
            val slot = PreparedEpisodeSlot<Long>({ it == 1L })
            val preparation = Preparation()
            val ticket = slot.begin(1L)
            assertTrue(slot.prepare(ticket, "episode-2", preparation, { it.first().streams.first() }))
            val claim = requireNotNull(slot.claim("episode-2"))
            assertNull(slot.claim("episode-2"))
            var installedGroups = emptyList<StreamGroup>()
            var published = 0
            var history = 0
            var outgoingCloses = 0
            val coordinator = PlayerSourceSwitchCoordinator()
            val outer = coordinator.replaceOuterSession()
            val pendingState = beginPlayerEpisodeSwitch(PlayerSourceSwitchState(outer,
                Playable("https://fixture.invalid/old", "Old", playbackLease = AutoCloseable { outgoingCloses++ }), null),
                Episode("episode-2", "Second", 1, 2), requireNotNull(coordinator.beginRequest(outer)), automatic)
            var host = pendingState
            val resolution = preparedEpisodeHandoff(claim.episode, commitGate = PlayerSourceSwitchCommitGate(),
                isCurrent = { slot.accepts(ticket) }, install = { installedGroups = it }, rollback = {},
                onPublished = { published++ })
            resolveAndApplyPlayerEpisodeSwitch(coordinator, requireNotNull(host.pendingEpisodeSwitch),
                resolver = { Result.success(resolution) }, currentState = { host }, publishState = { accepted, acknowledge ->
                    assertEquals("Outgoing intact for automatic=$automatic", 0, outgoingCloses)
                    host = accepted
                    acknowledge()
                    history++
                })
            assertEquals(1L, host.revision)
            assertEquals(0L, host.playable.startPositionMs)
            assertEquals(automatic, requireNotNull(pendingState.pendingEpisodeSwitch).automatic)
            assertEquals(mapOf("X-Fixture" to "prepared"), host.playable.headers)
            assertEquals(listOf("https://fixture.invalid/subtitle.vtt"), host.playable.externalSubtitles)
            assertEquals(1, history)
            assertEquals(preparation.groups, installedGroups)
            assertEquals(1, published)
            assertEquals(1, preparation.fetches)
            assertEquals(1, preparation.resolves)
            assertEquals(1, preparation.adoptions)
            slot.invalidate(); preparation.close(); resolution.discard()
            assertEquals(0, preparation.leaseCloses)
            host.playable.playbackLease!!.close()
            assertEquals(1, preparation.leaseCloses)
        }
    }

    @Test fun claimedPreparationExpiresBeforeHostAcceptanceAndDiscardsOnceWithoutHistoryChange() = runBlocking {
        var now = 0L
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { now }, freshnessMs = 100)
        val preparation = Preparation()
        val ticket = slot.begin(1)
        assertTrue(slot.prepare(ticket, "episode-2", preparation, { it.first().streams.first() }))
        val claim = requireNotNull(slot.claim("episode-2"))
        var installs = 0
        var history = 0
        var outgoingCloses = 0
        val resolution = preparedEpisodeHandoff(claim.episode, commitGate = PlayerSourceSwitchCommitGate(),
            isCurrent = { slot.accepts(ticket) }, install = { installs++ }, rollback = {},
            onPublished = { installs++ })
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val outgoing = Playable("https://fixture.invalid/old", "Old", startPositionMs = 900,
            playbackLease = AutoCloseable { outgoingCloses++ })
        var host = beginPlayerEpisodeSwitch(PlayerSourceSwitchState(outer, outgoing, null),
            Episode("episode-2", "Second", 1, 2), requireNotNull(coordinator.beginRequest(outer)), automatic = true)
        now = 100L
        resolveAndApplyPlayerEpisodeSwitch(coordinator, requireNotNull(host.pendingEpisodeSwitch),
            resolver = { Result.success(resolution) }, currentState = { host }, publishState = { accepted, acknowledge ->
                val previous = host
                host = accepted
                acknowledge()
                if (acceptedEpisodeReplacement(previous, accepted) != null) history++
            })
        resolution.discard(); claim.episode.close(); slot.invalidate()
        assertSame(outgoing, host.playable)
        assertEquals(0L, host.revision)
        assertEquals(0, installs)
        assertEquals(0, history)
        assertEquals(0, outgoingCloses)
        assertEquals(1, preparation.leaseCloses)
        assertEquals(1, preparation.closes)
    }

    @Test fun rejectedPreparedHandoffRetainsOutgoingAndClosesItsOwnLeaseOnce() = runBlocking {
        val slot = PreparedEpisodeSlot<Long>({ it == 1L })
        val preparation = Preparation()
        val ticket = slot.begin(1L)
        slot.prepare(ticket, "episode-2", preparation, { it.first().streams.first() })
        val claim = requireNotNull(slot.claim("episode-2"))
        val gate = PlayerSourceSwitchCommitGate().also { it.invalidate() }
        var installs = 0
        val resolution = preparedEpisodeHandoff(claim.episode, commitGate = gate, isCurrent = { slot.accepts(ticket) },
            install = { installs++ }, rollback = {},
            onPublished = { installs++ })
        assertFalse(resolution.commitIfCurrent { true })
        resolution.discard(); claim.episode.close(); slot.invalidate()
        assertEquals(0, installs)
        assertEquals(0, preparation.adoptions)
        assertEquals(1, preparation.leaseCloses)
        assertEquals(1, preparation.closes)
    }

    @Test fun ownerSourceAudioAndCredentialABARejectLatePreparedPublication() = runBlocking {
        for (dimension in listOf("owner", "profile", "source", "audio", "credential", "debrid", "generation",
            "kids", "pin", "picker", "playbackOwner")) {
            val fence = SourceRequestFence("profile-a")
            val initial = PreparedEpisodeAuthority("episode-2", "profile-a",
                ContinueWatchingOwner("profile-a", "account-a", "principal-a", true, 1),
                fence.begin("profile-a", "episode-1"), 1,
                DebridOwnerToken(DebridOwnerScope.Account("account-a"), 1), 1, 1,
                PreparedEpisodeAccess(PlaybackOwnerToken(), Any(), false, false, null))
            var current = initial
            val slot = PreparedEpisodeSlot<PreparedEpisodeAuthority>({ it.accepts(current) })
            val preparation = Preparation()
            preparation.resolveAction = {
                current = when (dimension) {
                    "kids" -> initial.copy(access = initial.access.copy(kids = true))
                    "pin", "picker" -> initial.copy(access = initial.access.copy(profile = Any()))
                    "playbackOwner" -> initial.copy(access = initial.access.copy(owner = PlaybackOwnerToken()))
                    "owner" -> initial.copy(owner = initial.owner.copy(accountSlot = "account-b", revision = 2))
                    "profile" -> initial.copy(profileId = "profile-b", owner = initial.owner.copy(profileId = "profile-b", revision = 2))
                    "source" -> initial.copy(sourceRequest = fence.begin("profile-a", "episode-9"))
                    "audio" -> initial.copy(audioRevision = 2)
                    "credential" -> initial.copy(credentialRevision = 2)
                    "debrid" -> initial.copy(debridOwner = initial.debridOwner!!.copy(generation = 2))
                    else -> initial.copy(prewarmGeneration = 2)
                }
                assertFalse(initial.accepts(current))
                current = when (dimension) {
                    "kids", "pin", "picker" -> initial.copy(access = initial.access.copy(profile = Any()))
                    "playbackOwner" -> initial.copy(access = initial.access.copy(owner = PlaybackOwnerToken()))
                    "owner", "profile" -> initial.copy(owner = initial.owner.copy(revision = 3))
                    "source" -> initial.copy(sourceRequest = fence.begin("profile-a", "episode-1"))
                    "audio" -> initial.copy(audioRevision = 3)
                    "credential" -> initial.copy(credentialRevision = 3)
                    "debrid" -> initial.copy(debridOwner = initial.debridOwner!!.copy(generation = 3))
                    else -> initial.copy(prewarmGeneration = 3)
                }
                Playable("https://fixture.invalid/late", dimension, playbackLease = AutoCloseable { preparation.leaseCloses++ })
            }
            assertFalse(slot.prepare(slot.begin(initial), "episode-2", preparation, { it.first().streams.first() }))
            assertFalse(slot.hasReady("episode-2"))
            assertEquals(dimension, 1, preparation.leaseCloses)
        }
    }

    @Test fun rejectedPlayableMappingDiscardsWithoutReplacingOriginalFailure() {
        var closes = 0
        val rejection = IllegalStateException("blank URL")
        val result = Result.success(Playable("", "Malformed", playbackLease = AutoCloseable { closes++ }))
            .mapOwnedPlayable<Any> { throw rejection }
        assertSame(rejection, result.exceptionOrNull())
        assertEquals(1, closes)
    }

    @Test fun realAttemptTimerExpiresWithoutAnyPlaybackTicksAndFreshnessCannotExtendIt() = runTest {
        val slot = PreparedEpisodeSlot<Long>({ true }, nowMs = { testScheduler.currentTime }, freshnessMs = 100)
        val stalled = Preparation().also { it.resolveAction = { awaitCancellation() } }
        var complete = false
        val pending = launch { assertFalse(slot.prepare(slot.begin(1), "episode-2", stalled, { it.first().streams.first() })); complete = true }
        runCurrent(); advanceTimeBy(15_000); runCurrent()
        assertTrue(complete); assertTrue(pending.isCompleted); assertEquals(1, stalled.closes)
        val ready = Preparation()
        assertTrue(slot.prepare(slot.begin(2), "episode-2", ready, { it.first().streams.first() }))
        advanceTimeBy(100)
        assertNull(slot.claim("episode-2"))
        assertEquals(1, ready.leaseCloses)
    }
    @Test fun ownerBoundResultDiscardsSuccessfulResourceAfterOwnerChanges() = runBlocking {
        val owner = DebridOwnerToken(DebridOwnerScope.Account("fixture"), 1)
        var current = owner
        var closes = 0
        val result = ownerBoundResult(expectedOwner = owner, currentOwner = { current }, discard = { value: Playable -> value.playbackLease?.close() }) {
            current = owner.copy(generation = 2)
            Result.success(Playable("https://fixture.invalid/prepared", "Prepared", playbackLease = AutoCloseable { closes++ }))
        }
        assertTrue(result.isFailure)
        assertEquals(1, closes)
    }

    @Test fun ownerBoundResultDiscardsNonCooperativeSuccessAfterCancellation() = runBlocking {
        val entered = CompletableDeferred<Unit>(); val release = CompletableDeferred<Unit>()
        var closes = 0
        val job = launch {
            ownerBoundResult(expectedOwner = null, currentOwner = { null }, discard = { value: Playable -> value.playbackLease?.close() }) {
                withContext(NonCancellable) { entered.complete(Unit); release.await() }
                Result.success(Playable("https://fixture.invalid/prepared", "Prepared", playbackLease = AutoCloseable { closes++ }))
            }
        }
        entered.await(); job.cancel(); release.complete(Unit); job.cancelAndJoin()
        assertEquals(1, closes)
    }
}
