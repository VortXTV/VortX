package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.Tracks
import androidx.media3.common.TrackGroup
import androidx.media3.common.util.UnstableApi
import com.vortx.android.model.*
import com.vortx.android.sources.SeriesSubtitleChoice
import com.vortx.android.sync.NativeAccountSyncTest
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class RegionalSettingsTest {
    private val normal = TrackPreferences(listOf("de"), listOf("fr"),
        TrackPreferences.ForcedPolicy.FORCED, listOf("commentary", "sdh"))
    private val local = RegionalTrackPreferences(audio = "pt-br", captions = "en-gb",
        anime = true, animeAudio = "ja", animeCaptions = "es-419", animeFull = true, avoidSdh = true)
    private val configured = normal.copy(regional = local)
    private val anime = Playable("file:///fixture", "Episode", trackFacts = TrackTitleFacts(anime = true))
    private val film = Playable("file:///fixture", "Anime Dub", trackFacts = TrackTitleFacts(original = "fr-ca"))
    private val audio = listOf(PlayerTrack(1, "Main", "pt-PT"), PlayerTrack(2, "Main", "pob"),
        PlayerTrack(3, "Main", "jpn"), PlayerTrack(4, "Main", "fr"), PlayerTrack(5, "Main", "fre-CA"))
    private val subs = listOf(PlayerTrack(1, "British", "en-GB"), PlayerTrack(2, "Spain", "es-ES"),
        PlayerTrack(3, "Mexico", "es-419"), PlayerTrack(4, "French", "fr-FR"), PlayerTrack(5, "French", "fr-CA"))

    @Test fun viewerOnlySettingsNeverTouchSyncOrWriteAfterOwnerChanges() {
        val context = NativeAccountSyncTest.TestContext()
        fun owner(name: String) = TrackPreferenceViewer(trackViewerKey(name, "a"), 1, Any())
        var viewer: TrackPreferenceViewer? = owner("first")
        fun store() = TrackPreferencesStore(context, false) { viewer }
        val original = store()
        original.save(normal)
        val shared = context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, 0)
        val before = shared.all.toMap()
        original.savePriorities(configured)
        assertEquals(before, shared.all)
        assertEquals(configured, store().current)
        viewer = owner("second")
        assertEquals(normal, store().current)
        original.savePriorities(normal)
        viewer = owner("first")
        assertEquals(configured, store().current)
        TrackPreferencesStore.forgetPriorities(context, "first", "a")
        assertEquals(normal, store().current)
        viewer = null
        store().savePriorities(configured)
        assertEquals(normal, store().current)
    }

    @Test fun preferredAudioPressOverridesTheHeardTrackAndCarriesIntoTheNextEpisode() {
        val played = Playable("https://cdn.invalid/s1e2", "Episode 2", mediaRef = MediaRef(true),
            inheritedAudioIntent = PlaybackAudioIntent("ja", PlaybackAudioIntent.Role.MAIN))
        val rows = listOf(PlayerTrack(7, "Main", "jpn"), PlayerTrack(9, "Main", "eng"))
        for (local in listOf(true, false)) {
            val prefs = normal.copy(audioLanguages = listOf("ja"))
            val opening = prefs.forTitle(played, false, rows).preferences
            assertEquals(7, TrackSelector.select(rows, subs, opening).audioId)
            val next = prefs.withPreferredLanguage(played, captions = false, code = "en", local = local)
            val effective = next.forTitle(played, false, rows).preferences
            val chosen = TrackSelector.preferredAudioId(rows, effective)
            assertEquals(9, chosen)
            val intent = PlaybackAudioIntent.fromTrack(rows.single { it.id == chosen })
            val series = com.vortx.android.ui.viewmodel.PlaybackBingeAudioPreference()
            series.select(intent.variant ?: intent.language, intent.role)
            assertEquals("en", series.language)
            val following = played.copy(url = "https://cdn.invalid/s1e3", inheritedAudioIntent = series.inherited("ja", stableRelease = true))
            val nextRows = listOf(PlayerTrack(2, "Main", "jpn"), PlayerTrack(4, "Main", "eng"))
            val atOpening = prefs.forTitle(following, false, nextRows).preferences
            assertEquals(4, TrackSelector.select(nextRows, subs, atOpening).audioId)
        }
    }

    @Test fun aCaptionPolicyPressDoesNotReapplyThePreviousEpisodesDub() {
        val episode = Playable("https://fixture.invalid/e2", "Episode 2", mediaRef = MediaRef(true),
            inheritedAudioIntent = PlaybackAudioIntent("ja", PlaybackAudioIntent.Role.MAIN))
        val captions = listOf(PlayerTrack(20, "Full", "eng"), PlayerTrack(21, "Signs", "eng", forced = true))
        val prefs = normal.copy(audioLanguages = listOf("en"), subtitleLanguages = listOf("en"))
        for (english in listOf(false, true)) for (linked in listOf(false, true)) {
            val rows = listOf(PlayerTrack(7, "Main", "jpn", selected = !english),
                PlayerTrack(9, "Main", "eng", selected = english))
            fun effective(policy: TrackPreferences.ForcedPolicy) =
                prefs.withSubtitlePolicy(episode, policy).forTitle(episode, linked, rows).preferences
            val off = effective(TrackPreferences.ForcedPolicy.OFF)
            val signs = effective(TrackPreferences.ForcedPolicy.FORCED)
            assertEquals(20, TrackSelector.select(rows, captions, off, linked).subtitleId)
            assertNull(TrackSelector.subtitlePolicyId(rows, captions, off, linked))
            assertEquals(21, TrackSelector.subtitlePolicyId(rows, captions, signs, linked))
            assertNull(TrackSelector.subtitlePolicyId(rows, captions.take(1), signs, linked))
            assertEquals(if (english) 21 else 20,
                TrackSelector.subtitlePolicyId(rows, captions, signs.copy(followPlayingAudio = true), linked))
            assertEquals(20, TrackSelector.subtitlePolicyId(rows, captions, effective(TrackPreferences.ForcedPolicy.ALWAYS), linked))
        }
    }

    @Test fun aSeriesDubIsAnOpeningChoiceAndDoesNotSilenceTheViewersCaptions() {
        val series = Playable("https://cdn.invalid/episode", "Episode", mediaRef = MediaRef(true),
            inheritedAudioIntent = PlaybackAudioIntent("ja", PlaybackAudioIntent.Role.MAIN))
        val prefs = normal.copy(audioLanguages = listOf("en", "fr"), subtitleLanguages = listOf("en"))
            .forTitle(series, false).preferences
        val english = PlayerTrack(1, "Main", "eng")
        val japanese = PlayerTrack(2, "Main", "jpn")
        val french = PlayerTrack(3, "Main", "fra")
        val captions = listOf(PlayerTrack(4, "Full", "eng"), PlayerTrack(5, "Signs", "eng", forced = true))
        for (tracks in listOf(listOf(english, japanese), listOf(japanese))) {
            val pick = TrackSelector.select(tracks, captions, prefs)
            assertEquals(2, pick.audioId)
            assertEquals(4, pick.subtitleId)
            assertTrue(TrackSelector.wantsExternalSubtitle(tracks, captions.drop(1), prefs))
            assertFalse(TrackSelector.wantsExternalSubtitle(tracks, captions, prefs))
        }
        for (own in listOf(english, french)) {
            val pick = TrackSelector.select(listOf(own), captions, prefs)
            assertEquals(own.id, pick.audioId)
            assertEquals(5, pick.subtitleId)
            assertFalse(TrackSelector.wantsExternalSubtitle(listOf(own), emptyList(), prefs))
        }
        assertNull(normal.forTitle(series.copy(userForcedSource = true), false).preferences.episodeAudio)
    }

    @Test fun onlyRecognisedAnimeUsesOverridesAndFullCaptionsRequireConsent() {
        fun choose(playable: Playable, preferences: TrackPreferences) = preferences.forTitle(playable, true).let {
            TrackSelector.select(audio, subs, it.preferences, it.matchAudioSub)
        }
        val pick = choose(anime, configured)
        assertEquals(3, pick.audioId)
        assertEquals(3, pick.subtitleId)
        val noConsent = configured.copy(regional = local.copy(animeFull = false))
        assertEquals(TrackSelector.SUBTITLE_OFF, choose(anime, noConsent).subtitleId)
        val off = SeriesSubtitleChoice(false, "en", SeriesSubtitleChoice.Kind.EMBEDDED, false, 0.0)
        val forAnime = configured.forTitle(anime, false).preferences
        assertFalse(SeriesSubtitleContinuity.decide(audio, subs, forAnime, off).visible)
        assertFalse(configured.forTitle(anime.copy(isLive = true), false).preferences == forAnime)
        assertFalse(configured.forTitle(anime.copy(isTrailer = true), false).preferences == forAnime)
        assertEquals(2, TrackSelector.select(audio, subs, configured.forTitle(film, false).preferences).audioId)
        assertTrue(configured.forTitle(film, true).matchAudioSub)
        assertEquals(TrackPreferences.ForcedPolicy.FORCED, configured.forTitle(film, false).preferences.forcedPolicy)
        assertFalse(TrackTitleFacts.from(JSONObject("""{"name":"Anime","language":"ja","type":"series"}"""),
            listOf("Animation")).anime)
        for (json in listOf("""{"id":"kitsu:123"}""", """{"type":"anime"}""")) {
            assertTrue(TrackTitleFacts.from(JSONObject(json), emptyList()).anime)
        }
        assertTrue(TrackTitleFacts.from(JSONObject(), listOf("Anime")).anime)
        assertFalse(TrackTitleFacts.from(JSONObject("""{"id":"mal:12x"}"""), emptyList()).anime)
    }

    @Test fun originalLanguageIsExplicitTitleEvidenceAndFallsBackToUsualLists() {
        val original = configured.copy(regional = local.copy(audio = "original", captions = "original"),
            forcedPolicy = TrackPreferences.ForcedPolicy.ALWAYS)
        val pick = TrackSelector.select(audio, subs, original.forTitle(film, false).preferences)
        assertEquals(5, pick.audioId)
        assertEquals(5, pick.subtitleId)
        val anonymous = Playable("file:///fixture", "French Canadian")
        assertEquals(normal.audioLanguages, original.forTitle(anonymous, false).preferences.audioLanguages)
        assertEquals(normal.subtitleLanguages, original.forTitle(anonymous, false).preferences.subtitleLanguages)
        assertNull(TrackTitleFacts.from(JSONObject("""{"original_language":"ja","originalLanguage":"en"}"""), emptyList()).original)
        assertEquals("fr-ca", TrackTitleFacts.from(JSONObject("""{"original_language":"fre_CA"}"""), emptyList()).original)
    }

    @Test fun originalAudioLabelIsBoundedAndAlsoSuppliesTheCaptionLanguage() {
        val prefs = normal.copy(forcedPolicy = TrackPreferences.ForcedPolicy.ALWAYS,
            regional = RegionalTrackPreferences(audio = "original", captions = "original"))
        val anonymous = Playable("file:///fixture", "Anonymous")
        val rows = listOf(PlayerTrack(1, "Main", "de"), PlayerTrack(2, "Dub", "en-gb"),
            PlayerTrack(3, "English (Original)", "en-gb"))
        val exact = prefs.forTitle(anonymous, false, rows).preferences
        val pick = TrackSelector.select(rows, subs, exact)
        assertEquals(3, pick.audioId)
        assertEquals(1, pick.subtitleId)
        for (name in listOf("file.mkv (Original)", "Original commentary", "Not original")) {
            val unverified = rows.take(2) + rows.last().copy(title = name)
            assertEquals(listOf("de"), prefs.forTitle(anonymous, false, unverified).preferences.audioLanguages)
        }
        val conflict = rows + PlayerTrack(4, "Original audio", "de")
        assertEquals(listOf("fr"), prefs.forTitle(anonymous, false, conflict).preferences.subtitleLanguages)
        assertEquals("fr-ca", prefs.forTitle(film, false, rows).preferences.audioLanguages.first())
    }

    @Test fun manualPolicyDisablesTheSeparateFullSubtitleOverrideOnlyForAnime() {
        val explicit = configured.withSubtitlePolicy(anime, TrackPreferences.ForcedPolicy.OFF)
        assertFalse(explicit.regional.animeFull)
        assertEquals(TrackPreferences.ForcedPolicy.OFF, explicit.forTitle(anime, true).preferences.forcedPolicy)
        assertTrue(configured.withSubtitlePolicy(film, TrackPreferences.ForcedPolicy.OFF).regional.animeFull)
    }

    @Test fun excludedCommentaryFlagDoesNotDisplaceTheOrdinaryMix() {
        val main = PlayerTrack(1, "Main", "en")
        val commentary = PlayerTrack(2, "Main", "en-GB", disposition = TrackDisposition(commentary = true))
        val prefs = normal.copy(audioLanguages = listOf("en-GB"))
        assertEquals(1, TrackSelector.select(listOf(commentary, main), emptyList(), prefs).audioId)
        assertNull(TrackSelector.select(listOf(commentary), emptyList(), prefs).audioId)
        assertEquals(2, TrackSelector.select(listOf(commentary), emptyList(), prefs.copy(rejectTerms = emptyList())).audioId)
    }

    @Test fun avoidAndPreferOnlyBreakTiesWithinTheBestVariant() {
        val sdh = PlayerTrack(1, "English [SDH]", "en-GB")
        val plain = PlayerTrack(2, "English", "en-GB")
        val reject = sdh.copy(id = 3, title = "Commentary [SDH]")
        val different = PlayerTrack(4, "English", "en-US")
        val avoid = configured.copy(subtitleLanguages = listOf("en-gb"))
        val prefer = avoid.copy(preferSdh = true, regional = local.copy(avoidSdh = false))
        val auto = prefer.copy(preferSdh = false)
        fun chosen(p: TrackPreferences, vararg rows: PlayerTrack) = TrackSelector.preferredCaption(rows.toList(), p)?.id
        assertEquals(2, chosen(avoid, sdh, plain))
        assertEquals(1, chosen(avoid, different, sdh))
        assertEquals(1, chosen(prefer, reject, plain, sdh))
        assertNull(chosen(auto, sdh))
        assertEquals(2, chosen(avoid, sdh.copy(title = "English [CC]"), plain))
        assertEquals(2, chosen(prefer, plain, sdh.copy(title = "SDHextra")))
        val files = listOf("English.SDH", "Dialogue").map {
            AddonSubtitle(it, "https://fixture.invalid/a", "eng_GB", "Fixture", it)
        }
        assertSame(files.last(), AutomaticCaptionChoice.localDialogue(files, listOf("en-GB"), avoid))
        assertSame(files.first(), AutomaticCaptionChoice.localDialogue(files, listOf("en-GB"), prefer))
        assertSame(files.first(), AutomaticCaptionChoice.localDialogue(files.take(1), listOf("en-GB"), avoid))
    }

    @Test fun installedAndPooledSelectionRespectTheChosenVariantRoleAndTitle() {
        fun offer(tag: String, title: String) = AddonSubtitle(title, "https://fixture.invalid/a", tag, "Fixture", title)
        val choices = listOf(offer("en-US", "Dialect"), offer("en", "English CC"), offer("en", "Dialogue"))
        assertSame(choices.last(), AutomaticCaptionChoice.installedDialogue(choices, listOf("en-GB"), configured))
        val preferred = configured.copy(regional = local.copy(avoidSdh = false), preferSdh = true)
        assertSame(choices[1], AutomaticCaptionChoice.installedDialogue(choices, listOf("en-GB"), preferred))
        fun pooled(id: Int, key: String, tag: String) = com.vortx.android.player.subtitles.SubtitlePoolClient
            .PooledSubtitle(id, key, tag, "srt", "fixture", 0, "https://fixture.invalid/a")
        val pool = listOf(pooled(1, "B", "en-GB"), pooled(2, "A", "en"), pooled(3, "A", "eng_GB"))
        assertSame(pool.last(), AutomaticCaptionChoice.pooledDialogue(pool, listOf("en-GB"), "A"))
        assertNull(AutomaticCaptionChoice.pooledDialogue(pool, listOf("en-GB"), "C"))
    }

    @Test fun rememberedLanguageUsesTheConfiguredCaptionRoleWithinTheChosenVariant() {
        val memory = SeriesSubtitleChoice(true, "en-GB", SeriesSubtitleChoice.Kind.EMBEDDED, false, 0.0)
        val plain = PlayerTrack(2, "English", "en-GB")
        val cc = PlayerTrack(3, "English [CC]", "en-GB")
        val prefer = configured.copy(regional = local.copy(avoidSdh = false), preferSdh = true)
        assertEquals(2, SeriesSubtitleContinuity.decide(audio, listOf(cc, plain), configured, memory).track)
        assertEquals(3, SeriesSubtitleContinuity.decide(audio, listOf(plain, cc), prefer, memory).track)
        val different = cc.copy(lang = "en-US")
        assertEquals(2, TrackSelector.preferredCaption(listOf(plain, different), prefer, listOf("en"))?.id)
    }

    @Test fun anIncompatibleForcedScriptIsNeverTheOnlyAutomaticFallback() {
        val prefs = normal.copy(subtitleLanguages = listOf("zh-Hant", "zh", "en"))
        val signs = PlayerTrack(8, "Signs", "zh-Hans", forced = true)
        val voices = listOf(PlayerTrack(1, "Deutsch", "de"))
        assertEquals(TrackSelector.SUBTITLE_OFF, TrackSelector.select(voices, listOf(signs), prefs).subtitleId)
        assertEquals(8, TrackSelector.select(voices, listOf(signs.copy(lang = "und")), prefs).subtitleId)
        val external = AddonSubtitle("sub", "https://fixture.invalid/a", "zh-Hans", "Fixture", "Dialogue")
        assertNull(AutomaticCaptionChoice.localDialogue(listOf(external), prefs.subtitleLanguages, prefs))
    }

    @Test fun changedInventoriesReopenOnlyAutomaticChoices() {
        val applied = TrackSelectionPhases().observing(audio.take(1), subs.take(1))
            .apply(AutomaticTrackDefaults(true, true))
        assertEquals(applied, applied.observing(listOf(audio.first().copy(selected = true, fileAudio = true)), subs.take(1)))
        assertTrue(applied.observing(audio, subs).automaticDefaults(true, true).selectAudio)
        assertTrue(applied.observing(audio, subs).automaticDefaults(true, true).selectSubtitle)
        val held = applied.holdAudio().holdSubtitle().observing(audio, subs)
        assertTrue(held.automaticDefaults(true, true).isEmpty)
        for (external in listOf(applied.recordPoolSelection(), applied.recordAddonSelection())) {
            assertFalse(external.observing(audio, subs).automaticDefaults(true, true).selectSubtitle)
        }
    }

    @UnstableApi
    @Test fun mixedInventoriesKeepTheRealIdAfterUnsupportedFormatsAndGroupChanges() {
        fun group(mime: String, language: String, mixed: Boolean): Tracks.Group {
            val first = Format.Builder().setId("1").setSampleMimeType(mime).setLanguage(language).build()
            val second = first.buildUpon().setId("2").build()
            return if (mixed) Tracks.Group(TrackGroup(first, second), false,
                intArrayOf(C.FORMAT_UNSUPPORTED_SUBTYPE, C.FORMAT_HANDLED), booleanArrayOf(false, true))
            else Tracks.Group(TrackGroup(first), false, intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(false))
        }
        val base = group(MimeTypes.AUDIO_AAC, "pt", false)
        val exact = group(MimeTypes.AUDIO_AAC, "pt-BR", true)
        val english = group(MimeTypes.TEXT_VTT, "en-GB", true)
        fun verify(groups: List<Tracks.Group>, audioId: Int, captionId: Int) {
            val rows = mapMedia3Tracks(Tracks(groups), serverFile = false)
            assertTrue(rows.unsupportedAudio && rows.unsupportedSubs)
            assertEquals(2, rows.audio.size)
            assertEquals(1, rows.subs.size)
            val active = configured.copy(forcedPolicy = TrackPreferences.ForcedPolicy.ALWAYS).forTitle(film, false)
            val pick = TrackSelector.select(rows.audio, rows.subs, active.preferences)
            assertEquals(audioId, pick.audioId)
            assertEquals(captionId, pick.subtitleId)
            assertTrue(rows.audio.single { it.id == audioId }.selected)
        }
        verify(listOf(base, exact, english), 1001, 2001)
        verify(listOf(english, base, exact), 2001, 1)
    }

    @Test fun idAndSupportComeFromTheActualGroupAndIndex() {
        assertEquals(3002, media3SelectableTrackId(3, 2, C.FORMAT_HANDLED))
        assertEquals(0, media3SelectableTrackId(0, 0, C.FORMAT_HANDLED))
        for (support in listOf(C.FORMAT_UNSUPPORTED_TYPE, C.FORMAT_UNSUPPORTED_SUBTYPE,
            C.FORMAT_UNSUPPORTED_DRM, C.FORMAT_EXCEEDS_CAPABILITIES)) {
            assertNull(media3SelectableTrackId(3, 2, support))
        }
        assertNull(media3SelectableTrackId(3, 1000, C.FORMAT_HANDLED))
        assertNull(media3SelectableTrackId(Int.MAX_VALUE, 1, C.FORMAT_HANDLED))
        assertNull(media3SelectableTrackId(-1, 0, C.FORMAT_HANDLED))
    }
}
