package com.vortx.android.player

import androidx.media3.common.C
import com.vortx.android.R
import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.TrackPreferences.AudioRole
import com.vortx.android.model.TrackPreferences.ForcedPolicy
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.TrackPreferenceViewer
import com.vortx.android.model.trackViewerKey
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteKind
import com.vortx.android.sources.SeriesSubtitleChoice
import com.vortx.android.sync.NativeAccountSyncTest
import org.junit.Assert.*
import org.junit.Test

class TrackPriorityTest {
    private val prefs = TrackPreferences(listOf("en", "fr"), listOf("en", "fr"),
        ForcedPolicy.FORCED, listOf("commentary", "sdh"))
    private val main = PlayerTrack(1, "Main", "eng", selected = true, channels = 8)
    private val described = PlayerTrack(2, "English", "en-US", channels = 2,
        disposition = TrackDisposition(described = true))
    private val hearing = PlayerTrack(3, "English", "eng", channels = 6,
        disposition = TrackDisposition(hearingImpaired = true))
    private val default = PlayerTrack(4, "English", "en", channels = 2,
        disposition = TrackDisposition(containerDefault = true))
    private val receiver = AudioRoute(AudioRouteKind.HDMI, 8)
    private val speaker = AudioRoute(AudioRouteKind.SPEAKER, 2)
    private val plain = PlayerTrack(10, "English", "en")
    private val sdh = PlayerTrack(11, "SDH", "eng", disposition = TrackDisposition(sdh = true))
    private val forced = PlayerTrack(12, "Signs", "en", forced = true)

    @Test fun upgradedStoreKeepsLegacyPicksAndRetainsOptInsAcrossLanguageChanges() {
        val context = NativeAccountSyncTest.TestContext()
        val old = context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, 0)
        old.edit().putString(TrackPreferencesStore.KEY_AUDIO, "en,fr")
            .putString(TrackPreferencesStore.KEY_SUBTITLE, "en,fr").apply()
        val viewer = TrackPreferenceViewer(trackViewerKey("one", "profile"), 1, Any())
        val store = TrackPreferencesStore(context, false) { viewer }
        assertEquals(prefs, store.current)
        val enabled = prefs.copy(audioRole = AudioRole.HEARING_IMPAIRED, preferSdh = true,
            preferDefaultAudio = true, followPlayingAudio = true)
        store.save(enabled)
        val next = TrackPreferencesStore(context, false) { viewer }
        assertEquals(enabled, next.current)
        next.save(next.current.copy(audioLanguages = listOf("ja")))
        assertEquals(enabled.copy(audioLanguages = listOf("ja")), store.current)
    }

    @Test fun optInsAreLocalAndRetiredScreensCannotWriteAfterProfileOrAccountChanges() {
        val context = NativeAccountSyncTest.TestContext()
        fun profile(owner: String, id: String) = TrackPreferenceViewer(trackViewerKey(owner, id), 1, Any())
        var viewer: TrackPreferenceViewer? = profile("first", "a")
        fun store() = TrackPreferencesStore(context, false) { viewer }
        val a = store()
        val enabled = prefs.copy(audioRole = AudioRole.DESCRIPTION, preferSdh = true,
            preferDefaultAudio = true, followPlayingAudio = true)
        a.save(enabled)
        val flat = context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, 0)
        assertEquals(setOf(TrackPreferencesStore.KEY_AUDIO, TrackPreferencesStore.KEY_SUBTITLE,
            TrackPreferencesStore.KEY_FORCED, TrackPreferencesStore.KEY_REJECT), flat.all.keys)
        viewer = profile("first", "b")
        assertEquals(prefs, store().current)
        assertFalse(a.canEditPriorities)
        val b = prefs.copy(audioRole = AudioRole.HEARING_IMPAIRED)
        store().save(b)
        viewer = profile("first", "a")
        a.save(prefs)
        assertEquals(enabled, store().current)
        viewer = null
        assertFalse(store().canEditPriorities)
        assertEquals(prefs, store().current)
        viewer = profile("second", "a")
        assertEquals(prefs, store().current)
        store().save(b)
        TrackPreferencesStore.forgetPriorities(context, "first", "a")
        assertEquals(b, store().current)
        viewer = profile("first", "a")
        assertEquals(prefs, store().current)
        viewer = profile("first", "b")
        assertEquals(b, store().current)
        val local = context.getSharedPreferences(TrackPreferencesStore.PRIORITIES_FILE, 0)
        assertTrue(local.all.keys.all { it.matches(Regex("[0-9a-f]{64}")) })
    }

    @Test fun languageThenTaggedRoleThenContainerThenRoute() {
        val french = described.copy(id = 5, lang = "fr", channels = 8)
        val commentary = described.copy(id = 6, channels = 8, disposition = described.disposition.copy(commentary = true))
        val tracks = listOf(french, commentary, main, described, hearing, default)
        for (order in listOf(tracks, tracks.reversed())) for (route in listOf(speaker, receiver)) {
            fun pick(role: AudioRole) = TrackSelector.select(order, emptyList(),
                prefs.copy(audioRole = role, preferDefaultAudio = true), route = route)
            assertEquals(2, pick(AudioRole.DESCRIPTION).audioId)
            assertEquals(3, pick(AudioRole.HEARING_IMPAIRED).audioId)
            assertEquals(4, pick(AudioRole.ANY).audioId)
            assertEquals(R.string.track_reason_description, pick(AudioRole.DESCRIPTION).audioReason)
            assertEquals(R.string.track_reason_hearing, pick(AudioRole.HEARING_IMPAIRED).audioReason)
            assertEquals(R.string.track_reason_default, pick(AudioRole.ANY).audioReason)
        }
        val missing = TrackSelector.select(listOf(french, main.copy(title = "Description"), default), emptyList(),
            prefs.copy(audioRole = AudioRole.DESCRIPTION), route = receiver)
        assertEquals(1, missing.audioId)
        assertNotEquals(R.string.track_reason_description, missing.audioReason)
        val handoff = PlaybackAudioIntent.fromTrack(hearing)
        assertEquals(listOf(hearing), handoff.matchingTracks(tracks))
        assertEquals(listOf(main, default), PlaybackAudioIntent.fromTrack(main).matchingTracks(tracks))
    }

    @Test fun noOptInKeepsRouteAndLanguageFallback() {
        val tracks = listOf(default, main)
        val pick = TrackSelector.select(tracks, emptyList(), prefs, route = receiver)
        assertEquals(1, pick.audioId)
        assertEquals(R.string.track_reason_route, pick.audioReason)
        assertEquals(4, TrackSelector.select(tracks, emptyList(), prefs, route = speaker).audioId)
        assertEquals(R.string.track_reason_english,
            TrackSelector.select(tracks, emptyList(), prefs.copy(audioLanguages = listOf("ja"))).audioReason)
        assertNull(TrackSelector.select(listOf(main.copy(lang = null)), emptyList(), prefs).audioId)
        assertEquals(ForcedPolicy.FORCED, prefs.forcedPolicy)
        assertEquals(AudioRole.ANY, prefs.audioRole)
        assertFalse(prefs.preferSdh || prefs.preferDefaultAudio || prefs.followPlayingAudio)
    }

    @Test fun taggedSdhOverrideIsNarrowAndNeverPromotesAForcedTrackOrAnUnrelatedLanguage() {
        val full = prefs.copy(forcedPolicy = ForcedPolicy.ALWAYS)
        val enabled = full.copy(preferSdh = true)
        for (order in listOf(listOf(plain, sdh), listOf(sdh, plain))) {
            val rows = listOf(sdh.copy(id = 13, lang = "fr"), sdh.copy(id = 14, title = "SDH commentary")) + order
            assertEquals(10, TrackSelector.select(listOf(main), rows, full).subtitleId)
            val pick = TrackSelector.select(listOf(main), rows, enabled)
            assertEquals(11, pick.subtitleId)
            assertEquals(R.string.track_reason_sdh, pick.subtitleReason)
            assertFalse(TrackSelector.wantsExternalSubtitle(listOf(main), listOf(sdh), enabled))
            assertEquals(10, TrackSelector.select(listOf(main),
                listOf(sdh.copy(forced = true), plain), enabled).subtitleId)
            assertEquals(12, TrackSelector.select(listOf(main), rows + forced, prefs.copy(preferSdh = true)).subtitleId)
            val off = SeriesSubtitleChoice(false, "en", SeriesSubtitleChoice.Kind.EMBEDDED, false, 0.0)
            val choice = SeriesSubtitleContinuity.decide(listOf(main), rows, enabled, off)
            assertFalse(choice.visible)
            assertEquals(SeriesSubtitleContinuity.External.None, choice.external)
        }
    }

    @Test fun actualAudioFollowsOnlyConfirmedSelectionAndPreservesExplicitPolicies() {
        val policy = prefs.copy(followPlayingAudio = true, preferSdh = true)
        val french = main.copy(id = 30, lang = "fr")
        val rows = listOf(forced, sdh, plain)
        val foreign = listOf(french, main.copy(selected = false))
        assertEquals(11, TrackSelector.select(foreign, rows, policy).subtitleId)
        assertTrue(TrackSelector.wantsExternalSubtitle(foreign, emptyList(), policy))
        assertEquals(12, TrackSelector.select(listOf(main), rows, policy).subtitleId)
        assertFalse(TrackSelector.wantsExternalSubtitle(listOf(main), emptyList(), policy, true))
        assertEquals(12, TrackSelector.select(foreign, rows, prefs).subtitleId)
        assertEquals(TrackSelector.SUBTITLE_OFF, TrackSelector.select(listOf(main), rows, policy.copy(forcedPolicy = ForcedPolicy.OFF)).subtitleId)
        assertEquals(11, TrackSelector.select(listOf(main), rows, policy.copy(forcedPolicy = ForcedPolicy.ALWAYS)).subtitleId)
        for (inventory in listOf(listOf(main, french), emptyList(),
            listOf(main.copy(lang = "und"), main.copy(selected = false, id = 44)), listOf(main.copy(selected = false)))) {
            assertNull(TrackSelector.playingAudioMatches(inventory, policy))
            assertEquals(11, TrackSelector.select(inventory, rows, policy).subtitleId)
            assertTrue(TrackSelector.wantsExternalSubtitle(inventory, emptyList(), policy))
        }
    }

    @Test fun onlyConfirmedChangesReopenAutomaticChoicesAndNeverAnExplicitPick() {
        val applied = TrackSelectionPhases().apply(AutomaticTrackDefaults(true, true)).copy(audioMatch = false)
        assertEquals(applied, applied.followAudio(null))
        assertEquals(applied, applied.followAudio(false))
        for (phase in listOf(applied, applied.recordAddonSelection(), applied.recordPoolSelection())) {
            assertTrue(phase.followAudio(true).automaticDefaults(true, true).selectSubtitle)
            assertFalse(phase.followAudio(true).automaticDefaults(true, true).selectAudio)
            val manual = phase.holdSubtitle()
            assertEquals(manual, manual.followAudio(true))
        }
    }

    @Test fun switchingFromMatchingAudioToUntaggedAndBackChangesOnlyAutomaticCaptions() {
        val policy = prefs.copy(followPlayingAudio = true)
        val original = TrackSelectionPhases().apply(AutomaticTrackDefaults(true, true)).copy(audioMatch = true)
        fun TrackSelectionPhases.follow(vararg tracks: PlayerTrack) =
            followAudio(TrackSelector.suppressFullCaptions(tracks.toList(), policy))
        val unknown = main.copy(id = 99, lang = "und")
        assertEquals(original, original.follow(main, unknown))
        assertEquals(original, original.follow())
        val full = original.follow(unknown)
        assertTrue(full.automaticDefaults(true, true).selectSubtitle)
        val applied = full.apply(AutomaticTrackDefaults(false, true))
        assertTrue(applied.follow(main).automaticDefaults(true, true).selectSubtitle)
        assertEquals(original.holdSubtitle(), original.holdSubtitle().follow(unknown))
    }

    @Test fun optInCaptionFallbackSkipsTaggedCommentaryAndKeepsLookingForFullCaptions() {
        val foreign = listOf(main.copy(lang = "fr"))
        val policy = prefs.copy(followPlayingAudio = true, preferSdh = true)
        val commentary = sdh.copy(title = "English", disposition = sdh.disposition.copy(commentary = true))
        val pick = TrackSelector.select(foreign, listOf(commentary, plain), policy)
        assertEquals(plain.id, pick.subtitleId)
        assertNotEquals(R.string.track_reason_sdh, pick.subtitleReason)
        assertTrue(TrackSelector.wantsExternalSubtitle(foreign, listOf(commentary), policy))
        for (signs in listOf(forced, forced.copy(forced = false, title = "Forced English"))) {
            assertEquals(plain.id, TrackSelector.select(foreign, listOf(signs, plain), policy).subtitleId)
            assertEquals(signs.id, TrackSelector.select(foreign, listOf(signs), policy).subtitleId)
            assertTrue(TrackSelector.wantsExternalSubtitle(foreign, listOf(signs), policy))
            assertFalse(TrackSelector.wantsExternalSubtitle(listOf(main), listOf(signs), policy))
            assertFalse(TrackSelector.wantsExternalSubtitle(foreign, listOf(signs),
                prefs.copy(forcedPolicy = ForcedPolicy.ALWAYS)))
        }
    }

    @Test fun mediaRolesDoNotInferAccessibilityFromSelectedStatusLanguageOrDialogProcessing() {
        val roles = C.ROLE_FLAG_DESCRIBES_VIDEO or C.ROLE_FLAG_DESCRIBES_MUSIC_AND_SOUND or C.ROLE_FLAG_TRANSCRIBES_DIALOG
        val audio = media3TrackDisposition(C.TRACK_TYPE_AUDIO, roles, C.SELECTION_FLAG_DEFAULT)
        assertTrue(audio.described && audio.containerDefault)
        assertFalse(audio.sdh || audio.hearingImpaired)
        val text = media3TrackDisposition(C.TRACK_TYPE_TEXT, roles, 0)
        assertTrue(text.sdh)
        assertFalse(text.described || text.containerDefault || text.hearingImpaired)
        assertFalse(media3TrackDisposition(C.TRACK_TYPE_TEXT, C.ROLE_FLAG_SUBTITLE, 0).sdh)
        assertTrue(media3TrackDisposition(C.TRACK_TYPE_AUDIO, C.ROLE_FLAG_COMMENTARY, 0).commentary)
        assertFalse(media3TrackDisposition(C.TRACK_TYPE_AUDIO, C.ROLE_FLAG_ENHANCED_DIALOG_INTELLIGIBILITY, 0).hearingImpaired)
    }

    @Test fun bothShellsReachSharedSettingsStoredChoicesAndTheMountedPlayerMenus() {
        fun source(path: String) = java.io.File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        val phone = source("ui/VortXApp")
        val tv = source("ui/tv/TvApp")
        val tvSettings = source("ui/tv/TvSettingsScreen")
        assertTrue("PlayerScreen(" in phone && "PlaybackSettingsScreen(" in phone)
        assertTrue("isTvPlayer = true" in tv.substringAfter("PlayerScreen("))
        assertTrue("route = TvSettingsRoute.PLAYBACK" in tvSettings)
        assertTrue("PlaybackSettingsScreen(" in tvSettings.substringAfter("if (route == TvSettingsRoute.PLAYBACK)"))
        val settings = source("ui/screens/PlaybackSettingsScreen")
        for (field in listOf("audioRole", "preferSdh", "preferDefaultAudio", "followPlayingAudio")) {
            assertTrue(field, "updateTracks(trackPrefs.copy($field =" in settings)
        }
        val screen = source("player/PlayerScreen")
        assertTrue("TrackSelector.suppressFullCaptions(audioTracks, trackPreferences)" in screen)
        assertTrue("trackSelectionPhases.followAudio(match)" in screen)
        assertTrue("pick.audioId?.let { engine.selectAudioTrack(it) }" in screen)
        assertTrue("trackChoices = trackSelectionPhases" in screen.substringAfter("PlayerChrome("))
        val chrome = source("player/PlayerChrome")
        assertTrue("trackChoices.audioChoice" in chrome.substringAfter("ControlSheet.AUDIO -> ControlSelectionSheet("))
        assertTrue("trackChoices.subtitleChoice" in chrome.substringAfter("ControlSheet.SUBTITLE -> ControlSelectionSheet("))
        assertTrue("media3TrackDisposition(group.type, format.roleFlags, format.selectionFlags)" in source("player/ExoPlayerEngine"))
        assertTrue("TrackPreferencesStore.forgetPriorities(appContext, priorityOwner, profile.id)" in source("profile/ProfileStore"))
    }
}
