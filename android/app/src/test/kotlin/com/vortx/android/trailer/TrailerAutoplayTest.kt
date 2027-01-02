package com.vortx.android.trailer

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.TrackPreferenceViewer
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.trackViewerKey
import com.vortx.android.sync.NativeAccountSyncTest
import com.vortx.android.ui.home.PhoneHeroPolicy
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TrailerAutoplayTest {
    private val movie = MetaItem("tmdb:42", MediaType.MOVIE, "Film", trailerYouTubeId = "manual00001")
    private val oldest = TrailerAutoplay(order = TrailerAutoplayOrder.OLDEST)
    private val latest = TrailerAutoplay(order = TrailerAutoplayOrder.LATEST)
    private val teasers = TrailerAutoplay(teasersOnly = true)

    private fun video(id: String, date: String? = null, name: String = "Official Trailer", type: String = "Trailer") =
        JSONObject().put("site", "YouTube").put("key", id).put("type", type)
            .put("name", name).put("published_at", date)

    private fun videos(vararg rows: JSONObject) = JSONObject().put("results", JSONArray(rows.toList()))

    @Test fun activeViewersDefaultToAutoplayAndIdleSoundWhileKeepingSavedOff() {
        val context = NativeAccountSyncTest.TestContext()
        fun viewer(owner: String, profile: String) = TrackPreferenceViewer(trackViewerKey(owner, profile), 1, Any())
        var active: TrackPreferenceViewer? = viewer("owner", "a")
        fun mounted() = TrackPreferencesStore(context, false) { active }
        val first = mounted()
        assertTrue(first.autoplayTrailers)
        val defaults = TrailerAutoplay()
        assertEquals(defaults, first.trailerAutoplay)
        assertTrue(defaults.sound && defaults.phoneEnabled)
        assertFalse(defaults.teasersOnly)
        assertEquals(0f, previewVolume(true, false, true, defaults.sound, false, 75.0))
        assertEquals(0.75f, previewVolume(true, true, true, defaults.sound, false, 75.0))
        first.trailerAutoplay = defaults.copy(sound = false, phoneEnabled = false)
        assertEquals(TrailerAutoplay.DISABLED, mounted().trailerAutoplay)
        assertEquals(TrailerAutoplay.DISABLED, TrailerAutoplay.decode("{"))
        assertEquals("any", defaults.order.storageValue)
        first.autoplayTrailers = false
        val chosen = oldest.copy(sound = true, teasersOnly = true, phoneEnabled = true,
            delay = PreviewDelay.TEN, framing = PreviewFraming.ZOOM, focal = PreviewFocal.BOTTOM)
        first.trailerAutoplay = chosen
        assertFalse(mounted().autoplayTrailers)
        assertEquals(chosen, mounted().trailerAutoplay)
        val local = context.getSharedPreferences(TrackPreferencesStore.TRAILER_AUTOPLAY_FILE, 0)
        val raw = JSONObject(local.getString(active!!.key, null)!!)
        assertEquals("oldest", raw.getString("trailerAutoplayOrder"))
        assertTrue(raw.getBoolean("trailerAutoplaySound"))
        assertTrue(raw.getBoolean("trailerAutoplayTeasersOnly"))
        active = viewer("owner", "b")
        assertEquals(TrailerAutoplay.DISABLED, first.trailerAutoplay)
        assertEquals(defaults, mounted().trailerAutoplay)
        mounted().trailerAutoplay = latest
        active = viewer("other", "a")
        assertEquals(defaults, mounted().trailerAutoplay)
        active = viewer("owner", "a")
        first.trailerAutoplay = defaults
        assertEquals(chosen, mounted().trailerAutoplay)
        TrackPreferencesStore.forgetPriorities(context, "owner", "a")
        assertEquals(defaults, mounted().trailerAutoplay)
        active = viewer("owner", "b")
        assertEquals(latest, mounted().trailerAutoplay)
        local.edit().putString(active.key, """{"trailerAutoplaySound":"true","trailerAutoplayOrder":"final"}""").apply()
        assertEquals(defaults.copy(sound = false), mounted().trailerAutoplay)
        active = null
        mounted().trailerAutoplay = chosen
        assertEquals(TrailerAutoplay.DISABLED, mounted().trailerAutoplay)
    }

    @Test fun anyPreservesTheExistingIdWithoutARequestEvenWithSound() = runBlocking {
        for (option in listOf(TrailerAutoplay(sound = false), TrailerAutoplay())) {
            assertEquals("manual00001", autoplayTrailerId(movie, option, "en") { error("unexpected lookup") })
            assertNull(autoplayTrailerId(movie.copy(trailerYouTubeId = null), option, "en") { error("unexpected lookup") })
        }
    }

    @Test fun dateOrderUsesActualInstantsBeforeUnknownDatesAndKeepsTiesStable() = runBlocking {
        val rows = videos(
            video("unknown0001", "2026-02-30"),
            video("latest00002", "2025-12-31T23:30:00Z"),
            video("oldest00001", "2026-01-01T00:00:00+02:00"),
            video("sametime001", "2025-12-31T22:00:00Z"),
            video("unknown0002"),
        )
        assertEquals("oldest00001", autoplayTrailerId(movie, oldest, "en") { rows })
        assertEquals("latest00002", autoplayTrailerId(movie, latest, "en") { rows })
        val undated = videos(video("undated0001"), video("undated0002", "yesterday"))
        for (mode in listOf(oldest, latest)) {
            assertEquals("undated0001", autoplayTrailerId(movie, mode, "en") { undated })
            assertNull(autoplayTrailerId(movie, mode, "en") { null })
        }
    }

    @Test fun teaserFilterCombinesWithEitherOrderAndExcludesShortsAdvertsAndClips() = runBlocking {
        val adverts = listOf("Official Teaser #Shorts", "Vertical Teaser", "Teaser 9:16", "Teaser Promo",
            "Teaser - Tickets Out", "Watch in IMAX Teaser", "Teaser TV Spot", "Teaserama")
        val rows = videos(
            *adverts.mapIndexed { n, name -> video("advert0000$n", "2020-01-01", name) }.toTypedArray(),
            video("final000001", "2026-02-01"),
            video("notclip0001", "2020-01-01", "Teaser", "Clip"),
            video("notsite0001", "2020-01-01", "Teaser").put("site", "Vimeo"),
            video("bad/route", "2020-01-01", "Teaser"),
            video("named000001", "2024-03-01", "Official TEASER Trailer"),
            video("typed000001", "2025-01-01", "First Look", "Teaser"),
        )
        assertEquals("named000001", autoplayTrailerId(movie, teasers, "en") { rows })
        assertEquals("named000001", autoplayTrailerId(movie, oldest.copy(teasersOnly = true), "en") { rows })
        assertEquals("named000001", autoplayTrailerId(movie, latest.copy(teasersOnly = true), "en") { rows })
        assertEquals("final000001", autoplayTrailerId(movie, latest, "en") { rows })
        assertNull(autoplayTrailerId(movie, teasers, "en") { videos(video("final000001")) })
        assertNull(autoplayTrailerId(movie, teasers, "en") { null })
    }

    @Test fun teasersOnlyRequiresTheTrailerCategoryAndAWholeWordBeforeApplyingDateOrder() = runBlocking {
        val portrait = video("portrait001", "2027-01-01", "Official Teaser", "Teaser")
        val noMatch = videos(
            portrait, video("regular0001", name = "Nonteaser"), video("suffix00001", name = "TeaserÉ"),
            video("ignore00001", name = "Vertical_Teaser_2"), video("ignore00002", name = "Social_Teaser_9x16"),
            video("ignore00003", name = "Watch_IMAX_Teaser"),
        )
        for (order in TrailerAutoplayOrder.entries) {
            assertNull(autoplayTrailerId(movie, teasers.copy(order = order), "en") { noMatch })
        }
        val matches = videos(
            portrait, video("early000001", "2025-01-01", "Official TEASER Trailer"),
            video("later000001", "2026-01-01", "Official_Teaser_2"),
        )
        assertEquals("early000001", autoplayTrailerId(movie, oldest.copy(teasersOnly = true), "en") { matches })
        assertEquals("later000001", autoplayTrailerId(movie, latest.copy(teasersOnly = true), "en") { matches })
        assertEquals("portrait001", autoplayTrailerId(movie, latest, "en") { matches })
    }

    @Test fun standaloneSpotIsAnAdvertButSpotlightIsNot() = runBlocking {
        for (mode in listOf(teasers, oldest, latest)) {
            assertNull(autoplayTrailerId(movie, mode, "en") {
                videos(video("advert00001", name = "Teaser \u2013 Spot"))
            })
            assertEquals("genuine0001", autoplayTrailerId(movie, mode, "en") {
                videos(video("genuine0001", name = "Spotlight Teaser"))
            })
        }
    }

    @Test fun aGenuineImaxTrailerIsDifferentFromAnAdvert() = runBlocking {
        val names = listOf("Book Now Teaser", "Now Playing Teaser", "Teaser - See it in IMAX",
            "Experience IMAX Teaser", "Teaser | IMAX only", "Social Teaser")
        for (name in names) {
            assertNull(name, autoplayTrailerId(movie, teasers, "en") { videos(video("advert00001", name = name)) })
        }
        assertEquals("imaxfilm001", autoplayTrailerId(movie, teasers, "en") {
            videos(video("imaxfilm001", name = "IMAX Official Teaser"))
        })
    }

    @Test fun languageBreaksDateTiesAndMissingPhonePreviewsCanUseTheCatalogue() = runBlocking {
        val rows = videos(
            video("english0001", "2026-02-02").put("iso_639_1", "en"),
            video("german00001", "2026-02-02").put("iso_639_1", "de"),
            video("later000001", "2026-02-03").put("iso_639_1", "en"),
        )
        assertEquals("german00001", autoplayTrailerId(movie, oldest, "de") { rows })
        assertEquals("later000001", autoplayTrailerId(movie, latest, "de") { rows })
        val phone = movie.copy(trailerYouTubeId = null)
        assertEquals("german00001", autoplayTrailerId(phone, TrailerAutoplay(), "de", discoverMissing = true) { rows })
    }

    @Test fun publicDetailDiscoveryAcceptsTypedSeriesButRejectsRestrictedAndPrivateRows() = runBlocking {
        val detail = MetaDetail("tmdb:series:22", MediaType.SERIES, "Series", releaseInfo = "2026-")
        val card = requireNotNull(detail.publicTrailerCard())
        assertEquals("2026", card.year)
        assertEquals("series00001", catalogueTrailerId(card, "en", { true }) {
            assertTrue(it.startsWith("/tv/22/videos"))
            videos(video("series00001"))
        })
        assertEquals("series00001", detail.copy(trailerYouTubeId = "series00001").publicTrailerCard()?.trailerYouTubeId)
        for (invalid in listOf(detail.copy(type = MediaType.MOVIE), detail.copy(id = "private:1"),
            detail.copy(liveEvidence = true), detail.copy(queueBlocked = true), detail.copy(id = "tt0000000"))) {
            assertNull(invalid.publicTrailerCard())
        }
    }

    @Test fun lookupUsesOnlyTypedTitleIdsAndStopsBeforeAnyPrivateOrUnsupportedLookup() = runBlocking {
        val series = movie.copy(id = "tt1234567", type = MediaType.SERIES, trailerYouTubeId = null)
        val paths = mutableListOf<String>()
        val selected = autoplayTrailerId(series, oldest, "de") { path ->
            paths += path
            if (path.startsWith("/find/")) JSONObject("""{"movie_results":[{"id":91}],"tv_results":[{"id":22}]}""")
            else videos(video("series00001"))
        }
        assertEquals("series00001", selected)
        assertEquals("/find/tt1234567?external_source=imdb_id", paths.first())
        assertTrue(paths.last().startsWith("/tv/22/videos") && "de" in paths.last())
        assertEquals(2, paths.size)
        assertEquals("series00001", autoplayTrailerId(series.copy(id = "tmdb:tv:22"), oldest, "en") {
            assertTrue(it.startsWith("/tv/22/videos"))
            videos(video("series00001"))
        })
        for (bad in listOf(movie.copy(id = "tt123/extra"), movie.copy(id = "tmdb:tv:42"),
            movie.copy(id = "tmdb:-1"), movie.copy(id = "kitsu:1"), movie.copy(type = MediaType.CHANNEL),
            movie.copy(serverTitleOnly = true), movie.copy(continueWatchingPermit = "opaque"))) {
            assertNull(autoplayTrailerId(bad, oldest, "en") { error("unexpected lookup") })
        }
    }

    @Test fun aMalformedOrRestrictedInlineIdNeverBecomesAPlayerRequest() = runBlocking {
        for (item in listOf(movie.copy(trailerYouTubeId = "../private?key"),
                movie.copy(continueWatchingUnavailableMessage = "Unavailable"), movie.copy(inferredEditorialType = true))) {
            assertNull(autoplayTrailerId(item, TrailerAutoplay(), "en") { error("lookup") })
        }
    }

    @Test fun discoveringAClipDoesNotReinterpretInvalidProviderKeysOrPublicIds() = runBlocking {
        val invalid = listOf(movie.copy(trailerYouTubeId = "../bad"),
            movie.copy(trailerYouTubeId = null, id = "tt0000000"),
            movie.copy(trailerYouTubeId = null, id = "tt9999999999999"))
        for (item in invalid) {
            val calls = mutableListOf<String>()
            assertNull(autoplayTrailerId(item, TrailerAutoplay(), "en", discoverMissing = true) {
                calls += it
                null
            })
            assertTrue("Unexpected public request for invalid metadata", calls.isEmpty())
        }
    }

    @Test fun titleOrProfileChangesCancelTheSecondCatalogueLookup() = runBlocking {
        var active = true
        val item = movie.copy(id = "tt1234567", trailerYouTubeId = null)
        val requests = mutableListOf<String>()
        val key = autoplayTrailerId(item, TrailerAutoplay(), "en", discoverMissing = true, current = { active }) {
            requests += it
            active = false
            JSONObject("""{"movie_results":[{"id":42}]}""")
        }
        assertNull(key)
        assertEquals(listOf("/find/tt1234567?external_source=imdb_id"), requests)
    }

    @Test fun theExistingPlayerMuteAndVolumeLimitEveryAudiblePreview() {
        assertEquals(0f, ambientTrailerVolume(sound = true, visible = true, muted = true, volume = 85.0))
        assertEquals(0f, ambientTrailerVolume(sound = true, visible = true, muted = false, volume = 0.0))
        assertEquals(0.25f, ambientTrailerVolume(sound = true, visible = true, muted = false, volume = 25.0))
        assertEquals(0f, ambientTrailerVolume(sound = true, visible = true, muted = false, volume = Double.NaN))
    }

    @Test fun scrollingAHeroOutOfViewAndLosingItsFirstFrameKeepItSilent() {
        assertTrue(PhoneHeroPolicy.trailerVisible(100, 400, 0, 900))
        assertFalse(PhoneHeroPolicy.trailerVisible(-301, 400, 0, 900))
        assertFalse(PhoneHeroPolicy.trailerVisible(901, 400, 0, 900))
        assertFalse(PhoneHeroPolicy.trailerVisible(0, 0, 0, 900))
        assertEquals(0f, ambientTrailerVolume(sound = false, visible = true))
        assertEquals(0f, ambientTrailerVolume(sound = true, visible = false))
        assertEquals(1f, ambientTrailerVolume(sound = true, visible = true))
    }
}
