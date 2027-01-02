package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.player.PlaybackOwnerEpoch
import java.io.File
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

// Provide the in-memory index only. No local file, transfer, native player or network is needed.
@Suppress("UNCHECKED_CAST")
internal fun withPeerIndexRow(shown: DownloadRecord, test: () -> Unit) {
    val index = DownloadStore::class.java.getDeclaredField("_records").run {
        isAccessible = true
        get(DownloadStore) as MutableStateFlow<List<DownloadRecord>>
    }
    val gate = DownloadStore::class.java.getDeclaredField("hydrationGate").run {
        isAccessible = true
        get(DownloadStore) as OneTimeHydrationGate
    }
    val hydrated = OneTimeHydrationGate::class.java.getDeclaredField("hydrated").apply { isAccessible = true }
    val wasHydrated = hydrated.getBoolean(gate)
    val before = index.value
    try {
        gate.hydrate { }
        index.value = listOf(shown)
        test()
    } finally {
        index.value = before
        hydrated.setBoolean(gate, wasHydrated)
    }
}

class PeerReselectionTest {
    private val row = DownloadRecord(id = "peer", name = "Show", contentId = "tt456", videoId = "tt456:0:2",
        type = "series", season = 0, episode = 2, state = DownloadState.PAUSED, bytesDone = 42,
        localFilename = "peer.mp4", isTorrent = true, remoteURL = PeerDownload.MARKER)

    @Test fun stoppedPeerOffersOnlyFreshSourceSelectionEvenIfPartialDataExists() {
        for (shown in listOf(row, PeerDownload.interrupted(row))) withPeerIndexRow(shown) {
            val action = DownloadStore.retryAction(shown)
            assertEquals("Choose source", action?.label)
            assertFalse(DownloadManager.supportsRowRetry(shown))
            DownloadRetryAction.review(action, action, DownloadDebridOwnerPolicy.Status.CURRENT) {
                fail("A source picker cannot be handed to resume")
            }
            assertSame(shown, DownloadStore.record(shown.id))
        }
    }

    @Test fun staleEqualRowDoesNotAdoptANewMount() = withPeerIndexRow(row) {
        assertNull(DownloadStore.retryAction(row.copy()))
    }

    @Test fun aLateSeasonUpdateCannotReplaceThePausedRowWhileChoosingSources() {
        val series = "tt0123456"
        val boundary = DownloadedSeasonBoundary(series, "$series:1:2", 1, 2, "$series:2:1", 123, series, 102, 201)
        val paused = row.copy(contentId = series, videoId = boundary.originVideoId, season = 1, seasonBoundary = boundary)
        val earlier = paused.copy(state = DownloadState.DOWNLOADING, transferGeneration = "old")
        withPeerIndexRow(paused) {
            val owner = checkNotNull(PlaybackOwnerEpoch.capture())
            val admission = checkNotNull(PeerReselection.open(paused, owner, viewer)?.continueWatchingAdmission)
            DownloadManager.rememberSeasonBoundary(earlier, null) { true }
            assertTrue(admission.isCurrent())
            assertSame(paused, DownloadStore.record(paused.id))
        }
        val ordinary = paused.copy(remoteURL = "https://example.invalid/direct", isTorrent = false)
        withPeerIndexRow(ordinary) {
            DownloadManager.rememberSeasonBoundary(ordinary, null) { true }
            assertNull(DownloadStore.record(ordinary.id)?.seasonBoundary)
        }
    }

    private val viewer = DownloadedPolicyWitness { true }
    private val episode = Episode(row.videoId, "Special", 0, 2)
    private val detail = MetaDetail(row.contentId, MediaType.SERIES, "Show", videos = listOf(
        Episode("tt456:1:1", "One", 1, 1), episode,
    ))

    @Test fun exactSpecialOpensTheOrdinaryPickerWithNoPlayOrResumeRequest() = withPeerIndexRow(row) {
        val item = checkNotNull(PeerReselection.open(row, checkNotNull(PlaybackOwnerEpoch.capture()), viewer))
        val admission = checkNotNull(item.continueWatchingAdmission)
        val target = checkNotNull(admission.peerTarget)
        assertEquals(row.contentId, item.id)
        assertEquals(MediaType.SERIES, item.type)
        assertEquals(PreferredEpisode(0, 2, row.videoId), item.preferredEpisode)
        assertNull(item.resumeSeconds)
        assertNull(admission.downloadedResumeOwner)
        assertNull(admission.renderedDownloadId)
        runBlocking {
            suspend fun resolve(candidate: MetaDetail?) = target.resolve(item.id, item.type,
                item.preferredEpisode, admission::isCurrent) { candidate }
            assertSame(detail, resolve(detail))
            for (wrong in listOf(null, detail.copy(id = "tt457"), detail.copy(type = MediaType.MOVIE),
                detail.copy(videos = detail.videos.take(1)), detail.copy(videos = listOf(episode.copy(id = "other"))),
                detail.copy(videos = listOf(episode.copy(episode = 3))), detail.copy(videos = listOf(episode.copy(season = 1))),
                detail.copy(videos = listOf(episode, episode.copy(season = 1))),
                detail.withEpisodeChoices { listOf(episode) })) assertNull(resolve(wrong))
            assertNull(target.resolve(item.id, item.type, null, admission::isCurrent) { error("lost hint") })
            assertNull(target.resolve(item.id, item.type, target.episode?.copy(upNext = true), admission::isCurrent) {
                error("cannot advance")
            })
        }
        assertSame(row, DownloadStore.record(row.id))
    }

    @Test fun aMovieRequiresItsOwnIdAndNoEpisodeFields() {
        val movie = PeerDownload.interrupted(row.copy(type = "movie", videoId = row.contentId, season = null, episode = null))
        withPeerIndexRow(movie) {
            val item = checkNotNull(PeerReselection.open(movie, checkNotNull(PlaybackOwnerEpoch.capture()), viewer))
            val target = checkNotNull(item.continueWatchingAdmission?.peerTarget)
            assertNull(item.preferredEpisode)
            assertEquals(MediaType.MOVIE, item.type)
            assertTrue(target.accepts(MetaDetail(movie.contentId, item.type, "Test")))
            assertFalse(target.accepts(detail))
            assertFalse(PeerReselection.supports(movie.copy(videoId = "other")))
            assertFalse(PeerReselection.supports(movie.copy(season = 0)))
        }
    }

    @Test fun aPendingLookupCannotCrossRemovalViewerChangeOrAccountReturn() = withPeerIndexRow(row) {
        val owner = checkNotNull(PlaybackOwnerEpoch.capture())
        var permitted = false
        val access = DownloadedPolicyWitness { permitted }
        assertNull(PeerReselection.open(row, owner, access))
        permitted = true
        assertNull(PeerReselection.open(row.copy(), owner, access))
        val admission = checkNotNull(PeerReselection.open(row, owner, access)?.continueWatchingAdmission)
        val target = checkNotNull(admission.peerTarget)
        runBlocking {
            assertNull(target.resolve(target.id, target.type, target.episode, admission::isCurrent) {
                permitted = false
                detail
            })
            permitted = true
            withPeerIndexRow(row.copy(state = DownloadState.COMPLETED)) { assertFalse(admission.isCurrent()) }
            assertNull(target.resolve(target.id, target.type, target.episode, admission::isCurrent) {
                PlaybackOwnerEpoch.invalidate()
                detail
            })
            assertNull(target.resolve(target.id, target.type, target.episode, admission::isCurrent) { error("stale") })
        }
        assertNull(PeerReselection.open(row, owner, access))
        assertFalse(admission.isCurrent())
    }

    @Test fun unrelatedMalformedAndRunningRowsCannotEnterThePeerRoute() {
        for (bad in listOf(row.copy(contentId = "other"), row.copy(videoId = "tt456:1:2"),
            row.copy(videoId = "https://example.invalid/path"), row.copy(contentId = ".."),
            row.copy(transferGeneration = "g"), row.copy(headers = mapOf("a" to "b")),
            row.copy(isTorrent = false), row.copy(season = null), row.copy(episode = 0), row.copy(type = "tv"),
            row.copy(debridOwnerGeneration = 1), row.copy(debridOwnerIdentity = "owner"),
            row.copy(remoteURL = "https://example.invalid/file"), row.copy(localFilename = "different.mp4"),
            row.copy(state = DownloadState.DOWNLOADING), row.copy(state = DownloadState.QUEUED),
            row.copy(state = DownloadState.COMPLETED))) assertFalse(PeerReselection.supports(bad))
    }

    @Test fun bothShellsUseTheSameSourcePickerAndOrdinaryFreshPeerConsent() {
        fun ui(path: String) = File("src/main/kotlin/com/vortx/android/ui/$path.kt").readText()
        val phone = ui("VortXApp")
        for (fromQueue in listOf(true, false))
            assertTrue(phone.contains("onChooseSource = { chooseDownloadSource(it, fromQueue = $fromQueue) }"))
        assertTrue(phone.contains("val persistentItem = item.takeIf { liveDetailAdmission?.peerTarget == null }"))
        assertEquals(2, ui("tv/TvShell").lines().count { "TvDownloadsScreen(" in it && "onChooseSource = onItem" in it })
        for (surface in listOf("screens/DownloadsScreen", "screens/DownloadQueueScreen", "tv/TvDownloadsScreen"))
            assertTrue(ui(surface).contains("rememberDownloadRetryAction(record, onChooseSource)"))
        val vm = ui("viewmodel/DetailViewModel")
        val peerStart = vm.indexOf("if (peer != null) {\n            _meta.value")
        assertTrue(peerStart >= 0)
        val peerEnd = vm.indexOf("\n        }", peerStart)
        assertTrue(peerEnd > peerStart)
        val open = vm.substring(peerStart, peerEnd)
        assertTrue(open.trimEnd().endsWith("startSourceLoad(_selectedEpisodeId.value)\n            return"))
        assertTrue(open.contains("peer.resolve("))
        assertTrue(open.contains("pendingAutoPick = false"))
        assertTrue(open.contains("startSourceLoad(_selectedEpisodeId.value)"))
        assertFalse(open.contains("play("))
        assertFalse(open.contains("download("))
        for (surface in listOf("screens/DetailScreen", "tv/TvDetailScreen")) {
            assertTrue(ui(surface).contains("viewModel.choosingDownloadSource"))
            assertTrue(ui(surface).contains("PeerDownloadConfirmation(viewModel)"))
        }
    }
}
