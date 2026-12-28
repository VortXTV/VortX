package com.vortx.android.player.mpv

import com.vortx.android.downloads.DownloadedPlaybackAdmission
import com.vortx.android.downloads.DownloadedSelection
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class MpvVideoStartupProbeTest {
    private val opening = PlayerState(isBuffering = true, startupEvidence = PlaybackStartupEvidence.AWAITING)
    private val h264 = """{"type":"video","id":3,"selected":true,"codec":"h264","title":"private-title"}"""

    private val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "episode",
        "series", 1, 2, "show", null, PlaybackContext.Provenance("source", "HD", false, null, null),
        nativeSessionRevision = 21L)
    private val remote = Playable("https://example.invalid/episode", "fixture",
        playbackContext = context, mountIdentity = Any())

    @Test fun `owned remote and prepared streams can report while an expired owner cannot`() = runTest {
        val owner = PlaybackOwnerToken()
        val lines = mutableListOf<String>()
        var playing = remote
        val probe = MpvVideoStartupProbe(this, {
            opening.takeIf { owner.isActive && playing.isVideoStartupProbeSource() }
        }, lines::add)
        val sources = listOf(remote, remote.copy(transportUrl = "https://example.invalid/prepared"),
            remote.copy(url = "http://127.0.0.1:3412/play", viaStreamingServer = true))
        for ((i, source) in sources.withIndex()) {
            playing = source
            probe.loaded(i.toLong())
            probe.tracks(i.toLong(), true)
            advanceUntilIdle()
            assertEquals(i + 1, lines.size)
        }
        probe.loaded(20)
        owner.retire()
        advanceUntilIdle()
        assertEquals(sources.size, lines.size)
        assertTrue(lines.none { it.contains("viewer") || it.contains("episode") || it.contains("example.invalid") })
    }

    @Test fun `file and downloaded routes remain excluded independently of source identity`() {
        val saved = DownloadRecord(id = "saved", contentId = "show", videoId = "episode", type = "series",
            name = "fixture", season = 1, episode = 2, remoteURL = remote.url,
            localFilename = "episode.mp4", state = DownloadState.COMPLETED)
        val access = Any()
        val selection = DownloadedSelection(PlaybackOwnerToken(), context.owner, access) { access }
        val download = DownloadedPlaybackAdmission(saved.id, selection, saved.playbackContext(context.owner), null)
        val plain = remote.copy(playbackContext = null)
        assertTrue(plain.isVideoStartupProbeSource())
        for (excluded in listOf(saved.localPlayable("file:///saved.mp4", context.owner),
            plain.copy(url = "file:///saved.mp4"), plain.copy(url = "content://fixture/episode"),
            remote.copy(url = "file:///saved.mp4"), plain.copy(downloadedPlaybackAdmission = download),
            plain.copy(playbackLease = AutoCloseable {}), remote.copy(playbackLease = AutoCloseable {}),
            plain.copy(isLive = true), plain.copy(isDolbyVision = true), plain.copy(isTrailer = true))) {
            assertFalse(excluded.isVideoStartupProbeSource())
        }
    }

    @Test fun `command and event identity must agree before diagnosing the load`() {
        val gate = MpvMetadataLoadIdentity()
        val id = Int.MAX_VALUE + 51L
        gate.begin(2)
        gate.commandReturned(2, null, clockFallback = id)
        gate.started(id)
        gate.loaded()
        assertTrue(gate.acceptsClock(2))
        assertFalse(gate.ownsLoadedEvent(2))
        gate.commandReturned(2, id)
        assertTrue(gate.ownsLoadedEvent(2))
        assertFalse(gate.ownsLoadedEvent(1))
        gate.started(id + 1)
        gate.loaded()
        assertFalse(gate.ownsLoadedEvent(2))
        gate.queueOverflow()
        gate.started(id)
        gate.loaded()
        assertFalse(gate.ownsLoadedEvent(2))
    }

    @Test fun `selected H264 needs a single moving picture witness and exact track identity`() {
        fun selected(tracks: String, id: Int? = 3) = requireNotNull(parseMpvTrackSnapshot("[$tracks]", id)).selectedH264
        assertTrue(selected(h264))
        assertTrue(selected("""{"id":4,"type":"video","selected":false},$h264"""))
        assertFalse(selected(h264, 4))
        assertFalse(selected(h264, null))
        for (other in listOf(h264.replace("h264", "hevc"), h264.replace("video", "audio"),
            h264.replace("true", "false"), h264.replace("true", "\"true\""),
            h264.replace("true", "true,\"image\":true"), h264.replace("true", "true,\"albumart\":true"),
            h264.replace("true", "true,\"dolby-vision-profile\":9"), h264.replace(":3", ":3.0"),
            "$h264,$h264", "$h264," + h264.replace(":3", ":4"))) assertFalse(other, selected(other))
    }

    @Test fun `preload audio notifications cannot masquerade as post-load evidence and silence reports once`() = runTest {
        val lines = mutableListOf<String>()
        val probe = MpvVideoStartupProbe(this, { opening }, lines::add)
        // The direct path ends after START_FILE, AUDIO_RECONFIG twice, FILE_LOADED.
        for (id in listOf(6, 18, 18, 8)) {
            probe.event(id)
            if (id == MPVLib.Event.FILE_LOADED) probe.loaded(42)
        }
        probe.tracks(42, requireNotNull(parseMpvTrackSnapshot("[$h264]", 3)).selectedH264)
        advanceTimeBy(3_999)
        assertTrue(lines.isEmpty())
        probe.loaded(42)
        advanceTimeBy(1)
        runCurrent()
        assertEquals(listOf("startup token=42 windowMs=4000 restart=unobserved video=h264 " +
            "hwdecRequested=mediacodec videoReconfig=false audioReconfig=false"), lines)
        probe.loaded(42)
        advanceUntilIdle()
        assertEquals(1, lines.size)
    }

    @Test fun `a blocked callback can report missing track evidence without claiming a codec`() = runTest {
        val lines = mutableListOf<String>()
        val probe = MpvVideoStartupProbe(this, { opening }, lines::add)
        probe.loaded(2)
        probe.event(MPVLib.Event.VIDEO_RECONFIG)
        probe.event(MPVLib.Event.AUDIO_RECONFIG)
        advanceUntilIdle()
        assertTrue(lines.single().contains("video=unobserved"))
        assertTrue(lines.single().endsWith("videoReconfig=true audioReconfig=true"))
    }

    @Test fun `restart seek lost events cache pause and software choice revoke even at deadline`() = runTest {
        val lines = mutableListOf<String>()
        val probe = MpvVideoStartupProbe(this, { opening }, lines::add)
        val stop: List<() -> Unit> = listOf(
            { probe.event(MPVLib.Event.PLAYBACK_RESTART) }, { probe.event(MPVLib.Event.SEEK) },
            { probe.event(MPVLib.Event.QUEUE_OVERFLOW) }, { probe.event(MPVLib.Event.SHUTDOWN) },
            { probe.retire() }, { probe.cachePaused(true) }, { probe.hardwareRequested(false) },
        )
        for ((i, cancel) in stop.withIndex()) {
            probe.cachePaused(false)
            probe.loaded(i.toLong())
            probe.tracks(i.toLong(), true)
            advanceTimeBy(4_000)
            cancel()
            runCurrent()
        }
        probe.loaded(10)
        advanceUntilIdle()
        assertTrue(lines.isEmpty())
    }

    @Test fun `ineligible playback and an interrupted owner never produce a stall verdict`() = runTest {
        val lines = mutableListOf<String>()
        var state: PlayerState? = opening
        val probe = MpvVideoStartupProbe(this, { state }, lines::add)
        val excluded = listOf(null, opening.copy(isPaused = true), opening.copy(hasEnded = true),
            opening.copy(hasError = true), opening.copy(positionMs = 30), opening.copy(seekPending = true),
            opening.copy(seekRevision = 4), opening.copy(startupEvidence = PlaybackStartupEvidence.AUDIO_ONLY),
            opening.copy(startupEvidence = PlaybackStartupEvidence.SAME_MEDIA_REMOUNT))
        for ((i, next) in excluded.withIndex()) {
            state = opening
            probe.loaded(i.toLong())
            state = next
            advanceUntilIdle()
        }
        state = opening
        probe.loaded(100)
        probe.tracks(100, false)
        probe.tracks(100, true)
        advanceUntilIdle()
        probe.cachePaused(true)
        probe.loaded(101)
        probe.cachePaused(false)
        advanceUntilIdle()
        assertTrue(lines.isEmpty())
    }

    @Test fun `replacement discards stale work and old track reads cannot relabel the current generation`() = runTest {
        val lines = mutableListOf<String>()
        val probe = MpvVideoStartupProbe(this, { opening }, lines::add)
        probe.loaded(7)
        probe.tracks(7, true)
        advanceTimeBy(3_000)
        probe.loaded(8)
        probe.tracks(7, false)
        probe.tracks(8, true)
        advanceTimeBy(1_500)
        assertTrue(lines.isEmpty())
        advanceUntilIdle()
        assertTrue(lines.single().contains("token=8 "))
    }
}
