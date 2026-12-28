package com.vortx.android.player

import com.vortx.android.cast.CastEligibility
import com.vortx.android.data.PlaybackSessionLifecycle
import com.vortx.android.data.PlaybackSessionToken
import com.vortx.android.downloads.DownloadedMediaCapabilityResolution
import com.vortx.android.downloads.recordForPlayback
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.player.extras.PlayerHandoff
import com.vortx.android.player.warm.NextVideoPlayback
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.skip.MountedSkipIdentity
import com.vortx.android.skip.mountedSkipIdentity
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.sync.RevisionContext
import com.vortx.android.ui.tv.TvPlaybackHistorySession
import com.vortx.android.ui.viewmodel.SourcePresentation
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.*
import org.junit.Test

class PrivatePlaybackSessionTest {
    private val row = StreamSource("one", "Catalog", "Episode", url = "https://media.example.invalid/episode.mp4",
        nativePlaybackToken = "selected")
    private val video = Playable(row.url!!, row.title, startPositionMs = 123_000L,
        mediaRef = MediaRef(false, tmdb = 1), watchPartyVideoId = "ep", mountIdentity = Any())
    private val privateSession = requireNotNull(PrivatePlaybackSession.capture { true })
    private val privateVideo = video.copy(privateSession = privateSession)

    @Test fun directTicksPauseExitEofAndEngineFallbackCannotPublishOrOpenATracker() {
        val history = mutableListOf<PlayerProgressSnapshot>()
        var trackerOpens = 0
        fun run(video: Playable, evidence: PlaybackStartupEvidence) {
            val live = PlayerState(positionMs = 910_000L, durationMs = 1_000_000L, startupEvidence = evidence)
            val timeline = PlayerProgressTimeline("mounted", privateSession.owner, { true },
                { pos, dur -> canReportPlayerProgress(video, pos, dur) }, { history += it }, mountedState = { live })
            timeline.tracker = lazy { trackerOpens++; null }
            timeline.observePresentation(live, rejected = false)
            timeline.updateTracker()
            timeline.local(live.positionMs, live.durationMs)
            timeline.finish(live.durationMs, live.durationMs)
            timeline.exit(live, video, viewerExit = true)
            timeline.close()
        }
        run(privateVideo, PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        privateSession.close()
        run(privateVideo.copy(startPositionMs = 910_000L, mountIdentity = Any()), PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        assertTrue(history.isEmpty())
        assertEquals(0, trackerOpens)
        run(video, PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        assertTrue(history.isNotEmpty())
        assertEquals(1, trackerOpens)
    }

    @Test fun directExitWithAnOtherwiseOpenSinkCannotCommitAFallbackOrAClosedSession() {
        val writes = mutableListOf<PlayerProgressSnapshot>()
        val state = PlayerState(positionMs = 85_000L, durationMs = 200_000L,
            startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        fun exit(video: Playable) {
            val timeline = PlayerProgressTimeline("fallback", privateSession.owner, { true },
                { _, _ -> true }, { writes += it }, mountedState = { state })
            timeline.exit(state, video, viewerExit = true)
            timeline.close()
        }
        exit(privateVideo)
        privateSession.close()
        exit(privateVideo.copy(mountIdentity = Any()))
        assertTrue(writes.isEmpty())
        exit(video)
        assertEquals(1, writes.size)
    }

    @Test fun privateLegacyDownloadRechecksTheIndexedFileWithoutWritingDetectedCapabilities() {
        val indexed = DownloadRecord(id = "row", contentId = "movie", videoId = "movie", type = "movie",
            name = "Movie", qualityText = "HD", remoteURL = video.url, localFilename = "local.mkv",
            state = DownloadState.COMPLETED, isDolbyVision = null, isAtmos = null)
        val detected = indexed.copy(isDolbyVision = true, isAtmos = false)
        val result = DownloadedMediaCapabilityResolution(detected, shouldPersist = true)
        var writes = 0
        var stored = indexed
        fun read(privatePlay: Boolean) = result.recordForPlayback(indexed,
            persist = if (privatePlay) null else { next -> writes++; next.also { stored = it } },
            available = { stored == it })
        assertEquals(detected, read(true))
        assertEquals(indexed, stored)
        assertEquals(0, writes)
        stored = indexed.copy(localFilename = "new.mkv")
        assertNull(read(true))
        stored = indexed
        assertEquals(detected, read(false))
        assertEquals(detected, stored)
        assertEquals(1, writes)
    }

    @Test fun directMemoryAndPrefetchCallsDoNotAcceptAPrivateFile() {
        val identity = requireNotNull(MountedSkipIdentity.create("series", "tt0000123", "tt0000123:1:1", 1, 1, false))
        val ordinary = video.copy(mediaRef = MediaRef(true, imdb = "tt0000123", season = 1, episode = 1),
            watchPartyVideoId = identity.videoId, skipIdentity = identity)
        val file = ordinary.copy(privateSession = privateSession)
        assertNotNull(seriesSubtitleKey(ordinary))
        assertNotNull(ordinary.mountedSkipIdentity())
        assertTrue(NextVideoPlayback.eligible(ordinary))
        assertNull(seriesSubtitleKey(file))
        assertNull(file.mountedSkipIdentity())
        assertFalse(NextVideoPlayback.eligible(file))
    }

    @Test fun directTvHistoryCallsKeepThePreviousResumeAndDoNotAffectTheNextSession() = runBlocking {
        var saved = 17_000L
        val writes = mutableListOf<String>()
        val sessions = PlaybackSessionLifecycle(this,
            beginSession = { _, _ -> writes += "begin"; PlaybackSessionToken(1L) },
            reportSession = { _, pos, _ -> writes += "report"; saved = pos },
            endSession = { _, pos, _ -> writes += "end"; saved = pos; null })
        suspend fun invoke(file: Playable) {
            val host = TvPlaybackHistorySession(PlayerEpisodeHistoryIdentity(file), sessions, null)
            host.begin()
            yield()
            host.report(990_000L, 1_000_000L)
            yield()
            host.end()
            yield()
        }
        invoke(privateVideo)
        assertEquals(emptyList<String>(), writes)
        assertEquals(17_000L, saved)
        invoke(video)
        assertEquals(listOf("begin", "report", "end"), writes)
        assertEquals(990_000L, saved)
    }

    @Test fun lastStreamStoreKeepsThePriorPositionAndIgnoresLatePrivateDecoderReceipts() {
        val context = RevisionContext()
        LastStreamStore.resetOwnerForTest()
        try {
            LastStreamStore.activateAccount("fixture")
            val store = LastStreamStore(context) { "viewer" }
            fun save(video: Playable, source: StreamSource, owner: String, position: Long) {
                store.saveReady("tt0000123", MediaType.MOVIE, video, source, null, null, owner)
                store.saveProgress("tt0000123", owner, position, force = true)
            }
            save(video, row, "first", 12_000L)
            val before = requireNotNull(store.load())
            assertEquals(12_000L, before.positionMs)
            save(privateVideo, row.copy(title = "Different"), "private", 89_000L)
            privateSession.close()
            save(privateVideo.copy(mountIdentity = Any()), row.copy(isMediaServer = true), "decoder", 94_000L)
            assertEquals(before, store.load())
            store.saveProgress("tt0000123", "first", 13_000L, force = true)
            assertEquals(13_000L, store.load()?.positionMs)
            save(video, row, "later", 21_000L)
            assertEquals(21_000L, store.load()?.positionMs)
        } finally {
            LastStreamStore.resetOwnerForTest()
        }
    }

    @Test fun noSourceReceiptCanBeLearnedByAMismatchedOrPrivateMount() {
        val request = SourceRequestFence("viewer").begin("viewer", "ep")
        fun stage(file: Playable) = SourcePresentation(row, file, null, true, false, null, request) { true }
        for ((expected, actual) in listOf(privateVideo to privateVideo, video to privateVideo, privateVideo to video)) {
            val sink = stage(expected)
            assertFalse(sink.confirms(actual, "owner"))
            assertFalse(sink.dimensions(actual, 1920, 1080))
            assertNull(sink.pendingSize)
            assertNull(sink.progressOwner)
        }
        assertTrue(stage(video).confirms(video, "owner"))
    }

    @Test fun mixedOrRetiredPrivateMountsCannotAdmitAPublicFallbackClock() {
        val host = PlayerSourceSwitchCoordinator()
        val session = host.replaceOuterSession()
        val ordinary = PlayerSourceSwitchState(session, video, row).sessionKey
        val hidden = PlayerSourceSwitchState(session, privateVideo, row).sessionKey
        val frame = PlaybackStartupEvidence.SAME_MEDIA_REMOUNT
        assertTrue(ServerSwitchHistory.admits(ordinary, ordinary, true, frame))
        assertFalse(ServerSwitchHistory.admits(ordinary, hidden, true, frame))
        assertFalse(ServerSwitchHistory.admits(hidden, ordinary, true, frame))
        privateSession.close()
        assertFalse(ServerSwitchHistory.admits(hidden, hidden, true, frame))
    }

    @Test fun directCallsCannotCastHandOffOrRollIntoOtherSourcesAndEpisodes() {
        assertFalse(PlayerHandoff.canRouteExternally(privateVideo))
        assertFalse(CastEligibility.isCastable(privateVideo))
        assertTrue(PlayerHandoff.canRouteExternally(video))
        assertTrue(CastEligibility.isCastable(video))
        val host = PlayerSourceSwitchCoordinator()
        val state = PlayerSourceSwitchState(host.replaceOuterSession(), privateVideo, row)
        val ticket = requireNotNull(host.beginRequest(state.outerSessionId))
        val episode = Episode("next", "Next", 1, 2)
        assertNull(host.beginEpisodeRequest(state, episode))
        assertSame(state, beginPlayerSourceSwitch(state, row.copy(id = "two"), ticket, automatic = true))
        assertSame(state, beginPlayerEpisodeSwitch(state, episode, ticket, automatic = true))
    }

    @Test fun unsupportedRoutesNeverAcquireAndAnExpiredTapCannotRetarget() = runBlocking {
        var calls = 0
        for (unsupported in listOf(row.copy(isMediaServer = true), row.copy(vortxProvider = "test"),
            row.copy(isTorrent = true), row.copy(infoHash = "hash"), row.copy(nzbUrl = "fixture"),
            row.copy(ytId = "clip"), row.copy(url = "magnet:invalid"), row.copy(url = "file:/test"),
            row.copy(externalUrl = "handoff"), row.copy(communityJsTransport = true), row.copy(url = null))) {
            val session = requireNotNull(PrivatePlaybackSession.capture { true })
            assertNull(session.acquire(unsupported) { calls++; video })
        }
        assertNull(PrivatePlaybackSession.capture { false })
        privateSession.close()
        assertNull(privateSession.acquire(row) { calls++; video })
        assertEquals(0, calls)
    }

    @Test fun changedViewerCancelledStartupOrChangedTransportCannotReopenOrKeepALease() = runBlocking {
        var access = true
        val session = requireNotNull(PrivatePlaybackSession.capture { access })
        var releases = 0
        assertNull(session.acquire(row) {
            access = false
            video.copy(playbackLease = AutoCloseable { releases++ })
        })
        access = true
        assertFalse(session.current())
        assertEquals(1, releases)
        assertNull(privateSession.acquire(row) { video.copy(url = "https://media.example.invalid/other") })
        assertNull(privateSession.acquire(row) { error("reused tap") })
        val retired = requireNotNull(PrivatePlaybackSession.capture { true })
        assertNull(retired.acquire(row) { retired.close(); video })
        val old = requireNotNull(PrivatePlaybackSession.capture { true })
        assertNull(old.acquire(row) { PlaybackOwnerEpoch.invalidate(); video })
        assertFalse(old.current())
    }

    @Test fun cancellationWhileResolvingPermanentlyRetiresTheTap() = runBlocking {
        val entered = CompletableDeferred<Unit>()
        val job = launch(start = CoroutineStart.UNDISPATCHED) {
            privateSession.acquire(row) {
                entered.complete(Unit)
                CompletableDeferred<Playable>().await()
            }
        }
        assertTrue(entered.isCompleted)
        job.cancelAndJoin()
        assertFalse(privateSession.current())
        assertNull(privateSession.acquire(row) { error("late retry") })
    }

    @Test fun directResolutionCannotSubstituteHeadersOrOpenASecondTransport() = runBlocking {
        for (changed in listOf(video.copy(headers = mapOf("Referer" to "different")),
            video.copy(audioUrl = "https://media.example.invalid/separate"), video.copy(isLive = true),
            video.copy(isTrailer = true), video.copy(viaStreamingServer = true))) {
            val request = requireNotNull(PrivatePlaybackSession.capture { true })
            assertNull(request.acquire(row) { changed })
        }
        assertNull(privateSession.acquire(null) { video.copy(url = "file:/not-a-download") })
    }

    @Test fun authenticatedPlaysAreOneShotAndCarryNoReportingIdentityAcrossFallback() = runBlocking {
        val original = video.copy(isAtmos = true, headers = mapOf("Referer" to "fixture"))
        val item = requireNotNull(privateSession.acquire(row.copy(requestHeaders = original.headers)) { original })
        assertSame(privateSession, item.privateSession)
        assertEquals(0L, item.startPositionMs)
        assertNull(item.mediaRef)
        assertNull(item.playbackContext)
        assertNull(item.watchPartyVideoId)
        assertNull(item.skipIdentity)
        assertTrue(item.isAtmos)
        assertEquals(original.headers, item.headers)
        assertNull(privateSession.acquire(row) { error("second resolver") })
        assertSame(privateSession, item.copy(startPositionMs = 4_000L).privateSession)
        assertEquals(123_000L, original.startPositionMs)
        assertNull(original.privateSession)
    }

    @Test fun staleResolversCannotEvenTryToAcquireAFallback() = runBlocking {
        val coordinator = PlayerSourceSwitchCoordinator()
        val id = coordinator.replaceOuterSession()
        val state = PlayerSourceSwitchState(id, privateVideo, null)
        var attempts = 0
        val pick = PendingPlayerSourceSwitch(requireNotNull(coordinator.beginRequest(id)), row, false)
        resolveAndApplyPlayerSourceSwitch(coordinator, pick, { attempts++; Result.failure(IllegalStateException()) },
            { state.copy(pendingSwitch = pick) }, { 0L }) { _, _ -> }
        val next = PendingPlayerEpisodeSwitch(requireNotNull(coordinator.beginRequest(id)),
            Episode("e2", "Next", 1, 2), automatic = true)
        resolveAndApplyPlayerEpisodeSwitch(coordinator, next, { attempts++; Result.failure(IllegalStateException()) },
            { state.copy(pendingEpisodeSwitch = next) }) { _, _ -> }
        assertEquals(0, attempts)
    }
}
