package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Label
import com.vortx.android.R
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferences.AudioRole
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteKind
import org.junit.Assert.*
import org.junit.Test

class Media3HearingAudioTest {
    private val prefs = TrackPreferences(listOf("en", "fr"), emptyList(), TrackPreferences.ForcedPolicy.FORCED,
        listOf("commentary"), audioRole = AudioRole.HEARING_IMPAIRED)
    private val route = AudioRoute(AudioRouteKind.HDMI, 8)

    private fun role(label: String?, labels: List<Label> = emptyList(), type: Int = C.TRACK_TYPE_AUDIO,
                     support: Int = C.FORMAT_HANDLED, flags: Int = 0): TrackDisposition =
        media3TrackDisposition(type, flags, C.SELECTION_FLAG_DEFAULT).withHearingLabel(type, support, label, labels)

    @Test fun onlyExplicitSupportedAudioLabelsIdentifyHearingSupport() {
        for (name in listOf("Hearing impaired", "English [HEARING-IMPAIRED]", "en (hard of hearing)",
            "English - Hearing Impaired Audio", "Audio for the hearing impaired")) {
            assertTrue(name, role(name).hearingImpaired)
            assertTrue(role(name).containerDefault)
            assertFalse(role(name, type = C.TRACK_TYPE_TEXT).hearingImpaired)
            assertFalse(role(name, support = C.FORMAT_UNSUPPORTED_SUBTYPE).hearingImpaired)
        }
        assertTrue(role("English", listOf(Label("en", "Hard of hearing"))).hearingImpaired)
    }

    @Test fun noGuessFromHindiSdhCommentaryDialogAudioDescriptionOrNegation() {
        for (name in listOf(null, "HI", "hi-IN", "English [HI]", "SDH", "Closed Captions", "English commentary",
            "Not hearing impaired", "Hearing impaired? No", "English - Not hard of hearing", "Hearing Impairedness",
            "Enhanced dialogue", "x".repeat(1000) + " [Hearing impaired]")) {
            assertFalse(name, role(name, flags = C.ROLE_FLAG_ENHANCED_DIALOG_INTELLIGIBILITY).hearingImpaired)
        }
        assertFalse(role(null, flags = C.ROLE_FLAG_DESCRIBES_VIDEO).hearingImpaired)
    }

    @Test fun explicitRoleRefinesOnlyThePreferredLanguageAndCannotBeatManualOrCommentaryRules() {
        val regular = PlayerTrack(1, "Main", "eng", selected = true, channels = 8)
        val accessible = PlayerTrack(2, "English [Hearing impaired]", "en-US", channels = 2,
            disposition = role("English [Hearing impaired]"))
        val french = accessible.copy(id = 3, lang = "fr")
        val commentary = accessible.copy(id = 4, disposition = role("Hearing impaired", flags = C.ROLE_FLAG_COMMENTARY))
        val tracks = listOf(french, commentary, regular, accessible)
        val selected = TrackSelector.select(tracks, emptyList(), prefs, route = route)
        assertEquals(2, selected.audioId)
        assertEquals(R.string.track_reason_hearing, selected.audioReason)
        assertEquals(1, TrackSelector.select(tracks.dropLast(1), emptyList(), prefs).audioId)
        assertEquals(1, TrackSelector.select(listOf(regular, accessible), emptyList(),
            prefs.copy(audioRole = AudioRole.ANY), route = route).audioId)
        assertTrue(regular.selected)
    }
}
