package com.vortx.android.ui.viewmodel

import com.vortx.android.engine.AutomaticAccess
import com.vortx.android.model.Playable
import com.vortx.android.model.TrackPreferences
import com.vortx.android.player.*
import com.vortx.android.sources.SourcePrefsSnapshot
import org.junit.Assert.*
import org.junit.Test

class ContinueWatchingAudioTest {
    private val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"), preferredAudioOnly = false)
    private val file = Playable("file", "Saved", mountIdentity = Any())

    @Test fun upNextStartsAtZeroEvenWithAStaleResolvedPosition() {
        for (offset in listOf(0L, 80_000L)) {
            val target = ContinueWatchingStart(null, offset)
            assertEquals(offset, selectedPlaybackStartPosition(true, 300_000, 417_000, explicitOverride = target.offsetMs))
        }
        assertFalse(continueWatchingPositionMatches(0, 300_000))
    }

    @Test fun aSavedCopyOrTheWatchedTeamMayPlayItsOnlyOtherMain() {
        val preferences = TrackPreferences(listOf("en"), listOf("en"), TrackPreferences.ForcedPolicy.OFF, emptyList())
        for (saved in listOf(false, true)) for (language in listOf("de", "ja")) {
            val tracks = listOf(PlayerTrack(1, "Main", language, selected = true, fileAudio = true))
            assertTrue(knownWrongAutomaticAudio(tracks, preferences, false))
            val voice = requireNotNull(continueWatchingAudioIntent(saved, !saved, "eng", prefs))
            assertEquals("en", voice.language)
            assertTrue(voice.mayUseOtherMain)
            assertNull(continueWatchingAudioIntent(saved, !saved, "ja", prefs.copy(preferredAudioOnly = true)))
            for (engine in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
                val frame = PlayerState(startupEvidence = engine, audioTracks = tracks,
                    metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = language, audioCodec = "aac"))
                val admission = PlayerMountAdmission(file.copy(inheritedAudioIntent = voice), false,
                    androidx.compose.runtime.mutableStateOf(null))
                val engineKey = Any()
                assertTrue(admission.initialMute(false))
                val decision = inheritedAudioDecision(voice, frame.audioTracks)
                assertTrue(decision.differentMain)
                admission.audio = admission.settledAudio(frame, decision)
                assertEquals(MountedAudioVerdict.ACCEPTED, admission.audio)
                assertFalse(admission.decoded(frame.copy(audioTracks = listOf(tracks.single().copy(title = "Commentary")))))
                assertFalse(admission.decoded(frame.copy(audioTracks = tracks +
                    PlayerTrack(2, "Main", "en", selected = false, fileAudio = true))))
                admission.checkedAudio(engineKey, tracks)
                // A saved file without a picture floor still requires a renderer receipt and decoded main audio.
                assertFalse(admission.reveal(engineKey, frame.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
                    false, false) { fail() })
                assertTrue(admission.reveal(engineKey, frame, false, false) { assertFalse(it) })
            }
        }
        assertNull(continueWatchingAudioIntent(false, false, "en", prefs))
        assertEquals("ja", continueWatchingAudioIntent(false, true, "jpn", prefs)?.language)
        assertEquals("en", continueWatchingAudioIntent(true, false, null, prefs)?.language)
    }

    @Test fun theCompromiseIsNeverStoredAsTheUsersChoice() {
        val owner = AutomaticAccess(Any(), 2, "en", 3)
        val inherited = file.copy(inheritedAudioIntent = continueWatchingAudioIntent(false, true, "en", prefs))
        assertEquals("en", owner.dialogueForRecord(owner, inherited, "de"))
        assertNull(owner.dialogueForRecord(owner, file, "de"))
        assertEquals("en", owner.dialogueForRecord(owner, file, "eng"))
        val selected = owner.copy(audioRevision = 3, language = "de")
        assertEquals("de", owner.dialogueForRecord(selected, inherited, "ger"))
        assertNull(owner.dialogueForRecord(selected, inherited, "en"))
        assertNull(owner.dialogueForRecord(owner.copy(profile = Any()), inherited, "en"))
    }
}
