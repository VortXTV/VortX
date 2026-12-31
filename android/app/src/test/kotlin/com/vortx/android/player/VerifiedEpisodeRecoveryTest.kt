package com.vortx.android.player

import androidx.compose.runtime.mutableStateOf
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import com.vortx.android.skip.SkipTimeline
import org.junit.Assert.*
import org.junit.Test

class VerifiedEpisodeRecoveryTest {
    private val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
    private val video = Playable("first", "Episode", mountIdentity = Any(), watchPartyVideoId = "episode",
        inheritedAudioIntent = intent, bingeQualityFloor = 1080)
    private val installation = SourceInstallation()
    private fun source(key: String, group: String, size: Int = 1080) = StreamSource(key, "addon", "${size}p",
        url = key, bingeGroup = "team|$group", sourceInstallation = installation, nativePlaybackToken = key)

    @Test fun qualityRecoveryNeedsAFreshVerifiedCopyAndTheSameFloor() {
        val first = source("first", "English")
        val host = PlayerSourceSwitchState(1, video, first)
        val second = source("second", "Multi")
        var active = true
        val ticket = VerifiedEpisodeCopy(host, second) { if (active) listOf(second) else emptyList() }
        assertTrue(host.admitsAutomaticSource(second, ticket))
        fun alternate(candidate: StreamSource, proof: VerifiedEpisodeCopy? = ticket) =
            BingeQualityAdmission.alternate(host, listOf(candidate), 1080, proof)
        assertSame(second, alternate(second))
        assertNull(alternate(second, null))
        assertNull(alternate(second.copy(sourceInstallation = SourceInstallation())))
        val low = source("low", "Multi", 720)
        assertNull(alternate(low, VerifiedEpisodeCopy(host, low) { listOf(low) }))
        val peer = second.copy(isTorrent = true)
        assertNull(alternate(peer, VerifiedEpisodeCopy(host, peer) { listOf(peer) }))
        active = false
        assertNull(alternate(second))
    }

    @Test fun decodedCommentaryCannotBlockTheNextVerifiedCopy() {
        for (engine in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val main = PlayerTrack(2, "Main", "ja", selected = false, fileAudio = true)
            val extra = PlayerTrack(3, "Commentary", "en", selected = true, fileAudio = true)
            val frame = PlayerState(startupEvidence = engine, audioTracks = listOf(main, extra),
                metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 3, audioLanguage = "en", audioCodec = "aac"))
            val admission = PlayerMountAdmission(video, false, mutableStateOf(null))
            val decision = inheritedAudioDecision(intent, frame.audioTracks)
            assertTrue(decision.matches.isEmpty())
            admission.audio = admission.settledAudio(frame, decision)
            assertEquals(MountedAudioVerdict.UNVERIFIED, admission.audio)
            assertTrue(admission.decodedNonMain(frame))
            assertFalse(admission.decodedNonMain(frame.copy(isBuffering = true)))
            assertFalse(admission.decodedNonMain(frame.copy(seekPending = true)))
            assertFalse(admission.decodedNonMain(frame.copy(metadata = frame.metadata.copy(audioTrackId = 2))))
            assertFalse(admission.decodedNonMain(frame.copy(audioTracks = listOf(main.copy(lang = "en"), extra))))
            assertFalse(admission.decodedNonMain(frame.copy(audioTracks = listOf(main.copy(lang = "und"), extra))))
            assertFalse(admission.decodedNonMain(frame.copy(audioTracks = listOf(main, extra.copy(fileAudio = false)))))
            val flexible = intent.copy(allowOtherMain = true)
            assertSame(main, inheritedAudioDecision(flexible, frame.audioTracks).matches.single())
            val playing = frame.copy(audioTracks = listOf(main.copy(selected = true), extra.copy(selected = false)),
                metadata = frame.metadata.copy(audioTrackId = 2, audioLanguage = "ja"))
            val permitted = PlayerMountAdmission(video.copy(inheritedAudioIntent = flexible), false, mutableStateOf(null))
            assertEquals(MountedAudioVerdict.ACCEPTED,
                permitted.settledAudio(playing, inheritedAudioDecision(flexible, playing.audioTracks)))
            assertEquals(MountedAudioVerdict.WRONG,
                admission.settledAudio(playing, inheritedAudioDecision(intent, playing.audioTracks)))
        }
    }

    @Test fun freshPostSeekClosingFramesMayUseTheirOwnFileEndProof() {
        val later = PlayerState(638_500, 650_000, isPaused = false, seekLoad = 2, seekRevision = 3,
            seekLandingMs = 95_000, startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        val previous = later.copy(positionMs = 638_000)
        val end = later.copy(positionMs = 639_000, hasEnded = true, isPaused = true)
        val frames = EpisodeClosingFrames()
        frames.observe(previous, false, 1000)
        frames.observe(later, false, 1500)
        frames.observe(end, false, 2000)
        fun canHandOff(state: PlayerState = end, proof: Boolean = true) =
            frames.canHandoff(state, video, SkipTimeline(emptyList(), 0.0), false, true, 2000) { proof }
        assertTrue(canHandOff())
        assertFalse(canHandOff(proof = false))
        assertFalse(canHandOff(end.copy(seekLandingMs = null)))
        assertFalse(canHandOff(end.copy(seekRevision = 4)))
        assertFalse(canHandOff(end.copy(seekPending = true)))
        assertFalse(canHandOff(end.copy(hasError = true)))
        assertFalse(end.copy(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME).hasEpisodeInputClock())
        frames.observe(later.copy(seekPending = true), false, 2001)
        assertFalse(canHandOff())
    }
}
