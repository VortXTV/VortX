package com.vortx.android.player

import com.vortx.android.engine.LocalTorrentObservation
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sources.VerifiedTrackFactsStore
import com.vortx.android.sources.playedAudioKey
import com.vortx.android.sources.playedAudioLabel
import com.vortx.android.sources.trackViewerScope
import com.vortx.android.ui.components.PlayedTracks
import kotlinx.coroutines.sync.Mutex
import org.junit.Assert.*
import org.junit.Test

class PlayedAudioEvidenceTest {
    private val hash = "a".repeat(40)
    private val base = "http://127.0.0.1:3412"
    private val owner = PlaybackOwnerToken()
    private var current = true
    private val grant = LocalTorrentObservation.bind(base, hash, 2, owner, Mutex()) { current }
    private val row = StreamSource("row", "addon", "English Atmos", isTorrent = true, infoHash = hash,
        fileIdx = 2, nativePlaybackToken = "reference").withDeclaredIndex(2)
    private val play = Playable("$base/$hash/2", "English Atmos", viaStreamingServer = true,
        isTorrent = true, mountIdentity = Any(), torrentObservation = grant, watchPartyVideoId = "episode",
        playbackContext = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "episode",
            "series", 1, 2, "show", null, PlaybackContext.Provenance(null, null, false, null, null), 2))
    private val selected = PlayerTrack(1, "private track title", "jpn", selected = true, channels = 2, fileAudio = true)
    private val state = PlayerState(positionMs = 10_000, durationMs = 2_700_000,
        startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
        metadata = PlaybackMetadata(width = 1920, height = 1080, audioSelected = true, audioTrackId = 1,
            audioLanguage = "ja", audioChannels = 2, audioCodec = "audio/aac"),
        audioTracks = listOf(selected, PlayerTrack(2, "unavailable", "en")),
        subtitleTracks = listOf(PlayerTrack(3, "sidecar", "de", selected = true)))

    private fun read(p: Playable = play, s: StreamSource = row, frame: PlayerState = state,
                     profile: String = "viewer", token: PlaybackOwnerToken = owner) =
        playedAudioEvidence(p, s, frame, profile, token)

    @Test fun selectedAudioFromExactFile() {
        val evidence = requireNotNull(read())
        assertEquals(row.playedAudioKey(), evidence.key)
        assertEquals("ja", evidence.reading.audio.single().language)
        assertEquals(2, evidence.reading.audio.single().channels)
        assertNull(evidence.reading.audio.single().immersive)
        assertTrue(evidence.reading.subtitleLanguages.isEmpty())
        assertNull(evidence.reading.dolbyVisionProfile)
        assertEquals(evidence, read(frame = state.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)))
        val movie = play.copy(watchPartyVideoId = "movie", playbackContext = play.playbackContext!!.copy(
            type = "movie", contentId = "movie", videoId = "movie", season = null, episode = null))
        assertNotNull(read(movie))
    }

    @Test fun copiedRouteOrAmbiguousSourceCannotProveFile() {
        assertNull(read(s = row.copy()))
        assertNull(read(s = row.copy(fileIdx = null)))
        assertNull(read(s = row.copy(fileIdx = 0).withDeclaredIndex(0)))
        assertNull(read(s = row.copy(infoHash = "b".repeat(40)).withDeclaredIndex(2)))
        assertNull(read(s = row.copy(url = "direct").withDeclaredIndex(2)))
        assertNull(read(s = row.copy(fileMustInclude = "episode").withDeclaredIndex(2)))
        assertNull(read(s = row.copy(isMediaServer = true).withDeclaredIndex(2)))
        assertNull(read(s = row.copy(usenetServers = listOf("other")).withDeclaredIndex(2)))
        assertNull(read(s = row.copy().withDeclaredIndex(2.0)))
        assertNull(read(play.copy(torrentObservation = null)))
        assertNull(read(play.copy(url = "$base/$hash/1")))
        assertNull(read(play.copy(watchPartyVideoId = "other")))
        assertNull(read(play.copy(mountIdentity = null)))
        assertNull(read(play.copy(isLive = true)))
        assertNull(read(play.copy(isTrailer = true)))
        assertNull(read(play.copy(audioUrl = "external")))
        assertNull(read(play.copy(transportUrl = "replacement")))
        assertNull(read(play.copy(providerAdmission = { false })))
    }

    @Test fun retirementClosesReceipt() {
        assertNull(read(profile = "other"))
        assertNull(read(token = PlaybackOwnerToken()))
        current = false
        assertNull(read())
        current = true
        owner.retire()
        assertNull(read())
    }

    @Test fun unreadyOrUnsupportedTracksNeverBecomeObservations() {
        for (frame in listOf(
            state.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
            state.copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE),
            state.copy(durationMs = 5000), state.copy(isBuffering = true), state.copy(isPaused = true),
            state.copy(hasEnded = true), state.copy(hasError = true), state.copy(metadata = PlaybackMetadata()),
            state.copy(engineFallbackReason = EngineFallbackReason.AUDIO_OUTPUT_FAILED),
            state.copy(metadata = state.metadata.copy(audioTrackId = 4)),
            state.copy(metadata = state.metadata.copy(audioLanguage = "fr")),
            state.copy(audioTracks = listOf(selected.copy(fileAudio = false))),
            state.copy(audioTracks = listOf(selected.copy(lang = "und"))),
            state.copy(audioTracks = listOf(selected.copy(lang = "ja-private-note"))),
            state.copy(audioTracks = listOf(selected.copy(channels = 6))),
            state.copy(audioTracks = listOf(selected, selected.copy(id = 3))),
        )) assertNull(read(frame = frame))
    }

    @Test fun scopeAndFileFenceVisualAndStoredEvidence() {
        val storage = object : VerifiedTrackFactsStore.Storage {
            var saved: String? = null
            override fun read() = saved
            override fun write(value: String?) { saved = value }
        }
        val original = trackViewerScope("account", "viewer", "slot")
        var active = original
        val store = VerifiedTrackFactsStore(storage, owner = { active })
        val evidence = requireNotNull(read())
        assertTrue(store.record(evidence.reading, evidence.key))
        assertFalse(storage.saved!!.contains("private track"))
        assertFalse(storage.saved!!.contains("viewer"))
        assertFalse(storage.saved!!.contains("account"))
        assertFalse(storage.saved!!.contains(base))
        val restored = VerifiedTrackFactsStore(storage, owner = { active }).snapshot()
        assertEquals("Played audio · Japanese (2 ch)", restored.playedAudioLabel(row))
        val viewer = TrackViewer(owner, Any(), "viewer", original, "synthetic")
        var now = viewer
        val shown = PlayedTracks(viewer, restored) { viewer.retainedBy(now) }
        assertEquals("Played audio · Japanese (2 ch)", shown.label(row))
        assertFalse(viewer.retainedBy(null))
        now = viewer.copy(profileId = "other")
        assertNull(shown.label(row))
        now = viewer.copy(scope = trackViewerScope("account", "viewer", "other-slot"))
        assertNull(shown.label(row))
        now = viewer.copy(access = Any())
        assertNull(shown.label(row))
        now = viewer.copy(epoch = PlaybackOwnerToken())
        assertNull(shown.label(row))
        now = viewer
        owner.retire()
        assertNull(shown.label(row))
        assertNull(restored.playedAudioLabel(row.copy(fileIdx = 3).withDeclaredIndex(3)))
        assertNull(restored.playedAudioLabel(row.copy()))
        assertNotEquals(original, trackViewerScope("account", "viewer", "other"))
        assertNotEquals(original, trackViewerScope("new", "viewer", "slot"))
        active = trackViewerScope("account", "another", "slot")
        val before = storage.saved
        assertFalse(store.record(evidence.reading, evidence.key, expectedOwner = original))
        assertEquals(0, store.snapshot(expectedOwner = original).size)
        assertEquals(before, storage.saved)
        assertNull(store.snapshot().playedAudioLabel(row))
        active = original
        assertNull(store.snapshot().playedAudioLabel(row))
    }
}
