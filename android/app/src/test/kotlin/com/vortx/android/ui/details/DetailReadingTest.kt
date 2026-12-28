package com.vortx.android.ui.details

import com.vortx.android.catalog.FinancialsClient
import com.vortx.android.engine.EngineState
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.model.DetailInformation
import com.vortx.android.model.MovieMoney
import com.vortx.android.person.CastMember
import com.vortx.android.ratings.EpisodeScores
import com.vortx.android.ui.components.EpisodeFinderIndex
import com.vortx.android.ui.components.EpisodeNavigation
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DetailReadingTest {
    private fun selected(fields: String) = requireNotNull(EngineState.parseMetaDetail(
        """{"metaItems":[{"content":{"type":"Ready","content":{"id":"tt1234567","type":"series",$fields}}}]}"""
    ))

    @Test fun creditsKeepEveryRoleAndOnlyConsolidateAProvenIdentity() {
        val cast = TMDBPersonClient.castSheet(8, JSONObject("""{"id":8,"cast":[
            {"id":9,"name":"Jo Doe","roles":[{"character":"Pilot"},{"character":"Singer"}]},
            {"id":10,"name":"Jo Doe","character":"Twin"},
            {"id":9,"name":"Jo Doe","character":"Singer","roles":[{"character":"Guest"}]}]}"""))
        assertEquals(listOf(9, 10), cast.members.map { it.id })
        assertEquals("Pilot · Singer · Guest", cast.members.first().character)
        val names = selected(""""cast":[{"id":3,"name":"Jo Doe","roles":[{"character":"Actor"},{"character":"Singer"}]},
            {"id":3,"name":"Jo Doe","character":"Twin"}]""").castCredits
        assertEquals(listOf("Actor · Singer", "Twin"), names.map { it.character })
        assertTrue(names.none { it.isTappable || it.profileUrl != null })
    }

    @Test fun structuredRolesKeepTheirLabelsWithoutDuplicatingCrew() {
        val detail = selected(""""cast":[{"name":"Jo","roles":[{"character":null,"role":"Guest"},
            {"character":"Pilot","role":"Voice"}]}],"writers":[{"name":"Lee","role":"Script"},{"name":"Lee"}]""")
        assertEquals("Guest · Pilot · Voice", detail.castCredits.single().character)
        assertEquals(listOf("Lee"), detail.writers)
    }

    @Test fun budgetAndBoxOfficeDoNotClaimProfit() {
        val rendered = requireNotNull(FinancialsClient.financialsText(FinancialsClient.Financials(1_000, 2_000)))
        assertTrue("USD" in rendered)
        assertFalse("Profit" in rendered)
    }

    private val series = """"videos":[
        {"id":"tt1234567:1:1","season":1,"episode":1,"overview":"The ending","guestStars":[
            {"name":"Jo Doe","tmdbId":9,"character":"Narrator","url":"https://example.invalid"},
            {"name":"Pat Lee","id":9,"role":"Doctor","photo":"https://example.invalid"},
            {"name":"Jo Doe","tmdbId":10,"role":"Guard"},
            {"name":"https://example.invalid"}, {"name":"Invalid","job":"Director"}],"imdbRating":8.4},
        {"id":"tt1234567:2:2","season":2,"episode":2,"guest_stars":[
            {"name":"Jo Doe","tmdb_id":9,"roles":[{"character":"Mage"},{"character":"Scout"}]}]},
        {"id":"tt1234567:2:3","season":2,"episode":3,"guestStars":[{"name":"Jo Doe","tmdbId":"9"}]}]"""
    private val performer = CastMember(9, "Jo Doe", "Pilot", null)

    @Test fun episodeReaderKeepsTheRouteButNeverInheritsRestrictedArtworkOrText() {
        val media = """"videos":[{"id":"tt1234567:1:1","season":1,"episode":1,"overview":"Story","thumbnail":"still"}]"""
        val clean = selected(media).videos.single()
        assertEquals("Story", clean.overview)
        assertEquals("still", clean.thumbnail)
        for (flag in listOf(""""hidden":true""", """"behaviorHints":{"ageRestricted":true}""",
            """"links":[{"category":"ageRestricted","name":"yes"}]""", """"certification":"NC-17"""")) {
            for (raw in listOf("$flag,$media", media.replace("{", "{$flag,"))) {
                val row = selected(raw).videos.single()
                assertEquals(clean.id, row.id)
                assertEquals(1, row.episode)
                assertNull(row.overview)
                assertNull(row.thumbnail)
            }
        }
    }

    @Test fun exactTypedGuestIdentityNeedsIndependentCorroborationAndATrulyVisibleEpisode() {
        val detail = selected(series)
        val first = detail.videos.first()
        val information = requireNotNull(detail.information)
        val guests = information.episode(first)!!.guests
        assertEquals(listOf("Jo Doe", "Pat Lee", "Jo Doe"), guests.map { it.name })
        assertNull(guests[0].person(emptyList()))
        assertNull(guests[0].person(listOf(performer.copy(name = "Other"))))
        assertNull(guests[1].person(listOf(performer)))
        assertNull(guests[2].person(listOf(performer)))
        assertEquals(performer, guests[0].person(listOf(performer)))
        val hidden = EpisodeNavigation(detail.videos, 1, true, setOf(first.id))
        assertEquals(listOf(first), detail.appearances(performer, hidden, detail.videos, false))
        assertTrue(detail.appearances(performer, hidden, detail.videos, true).isEmpty())
        val visible = EpisodeNavigation(detail.videos, 1)
        assertEquals(detail.videos.take(2), detail.appearances(performer, visible, detail.videos, false))
        assertEquals(listOf(first), detail.appearances(performer, visible, listOf(first), false))
        assertNull(information.episode(first.copy(season = 9)))
        assertEquals("Mage · Scout", information.episode(detail.videos[1])!!.guests.single().role)
    }

    @Test fun restrictedOrStaleOwnersAndMaskedEpisodesCannotExposeNewCredits() {
        val detail = selected(series)
        val episode = detail.videos.first()
        val members = listOf(performer)
        for (allowed in listOf(false, true)) {
            val hidden = DetailPreferences(hideCast = allowed)
            assertTrue(hidden.episodeCredits(detail, episode, members, allowed, veiled = false).isEmpty())
            assertTrue(hidden.titleCredits(detail, members, allowed).isEmpty())
        }
        assertTrue(DetailPreferences().episodeCredits(detail, episode, members, true, veiled = true).isEmpty())
        assertEquals(performer, DetailPreferences().titleCredits(detail, members, true).single().member)
    }

    @Test fun confirmedEpisodeGuestsKeepAllRolesWithoutConflatingHomonyms() {
        val detail = selected(""""videos":[{"id":"tt1234567:1:1","episode":1,"season":1,"guestStars":[
          {"name":"Jo Doe","tmdbId":9,"role":"Pilot"},
          {"name":"Jo Doe","tmdbId":9,"role":"Singer"},
          {"name":"Jo Doe","tmdbId":9,"role":"Singer"},
          {"name":"Jo Doe","tmdbId":10,"role":"Twin"},
          {"name":"Jo Doe","id":9,"role":"Unknown"}]}]""")
        val second = performer.copy(id = 10)
        val shown = DetailPreferences().episodeCredits(detail, detail.videos.first(), listOf(performer, second), true, false)
        assertEquals(listOf(performer, second, null), shown.map { it.member })
        assertEquals(listOf("Pilot · Singer", "Twin", "Unknown"), shown.map { it.role })
    }

    @Test fun ageFlagsAndRestrictedNestedCreditsStayOutOfEpisodeEvidence() {
        val row = """{"id":"tt1234567:1:1","season":1,"episode":1,"guestStars":["Jo"],"imdbRating":8.3}"""
        for (denial in listOf(""""hidden":true""", """"ageRestricted":true""", """"certification":"NC-17"""",
            """"behaviorHints":{"isAgeRestricted":true}""", """"links":[{"category":"ageRestricted","name":"true"}]""")) {
            val denied = row.dropLast(1) + "," + denial + "}"
            val episode = selected(""""videos":[$denied]""")
            assertNull(episode.information?.episode(episode.videos.first()))
            val guest = row.replace("\"Jo\"", """{"name":"Jo",$denial}""")
            val clean = selected(""""videos":[$guest]""")
            val information = requireNotNull(clean.information?.episode(clean.videos.first()))
            assertTrue(information.guests.isEmpty())
            assertEquals(8.3, information.imdb)
        }
    }

    @Test fun ambiguousOrForeignEpisodeCannotLinkOrAcquireAScore() {
        val row = """{"id":"tt1234567:1:1","season":1,"episode":1,"guestStars":["Jo"],"imdbRating":8.3}"""
        for (bad in listOf("$row,$row", "$row," + row.replace("tt1234567:1:1", "opaque"),
            row.replace("tt1234567", "tt1111111"), row.replace("\"season\":1","\"season\":\"1\""),
            row.replace("\"episode\":1", "\"seriesId\":\"foreign\",\"episode\":1"))) {
            val detail = selected(""""videos":[$bad]""")
            assertNull(detail.information?.episode(detail.videos.first()))
        }
    }

    @Test fun providerVetoAndAliasesRetireGuestCreditsAndRatings() {
        val row = """{"id":"tt1234567:1:1","season":1,"episode":1,"guestStars":[{"name":"Jo Doe","tmdbId":9}],"imdbRating":7}"""
        val alias = """{"id":"other","season":"01","episode":1}"""
        for (rows in listOf(
            row.dropLast(1) + ""","behaviorHints":{"series_id":"foreign"}}""",
            row.dropLast(1) + ""","isLive":true}""",
            "$row,$alias", "$alias,$row",
            "$row," + alias.replace("\"01\"", "1.5"),
        )) {
            val detail = selected(""""videos":[$rows]""")
            val episode = detail.videos.single { it.id == "tt1234567:1:1" }
            val nav = EpisodeNavigation(detail.videos, 1)
            assertNull(rows, detail.information?.episode(episode))
            assertTrue(detail.appearances(performer, nav, detail.videos, false).isEmpty())
            assertNull(detail.readingScores(episode, nav))
        }
    }

    @Test fun synopsisAndCastMasksAreIndependentAndTheEpisodeVeilAlwaysWins() {
        val detail = selected(series)
        val row = detail.videos.first()
        val prefs = DetailPreferences(hideText = true)
        assertNull(prefs.synopsis(row.overview, veiled = false))
        assertEquals(row.overview, prefs.copy(hideText = false, hideCast = true).synopsis(row.overview, false))
        assertNull(DetailPreferences().synopsis(row.overview, true))
        assertFalse(prefs.showCredits(true))
        assertFalse(prefs.copy(hideCast = true).showCredits(false))
        assertTrue(prefs.showCredits(false))
        val nav = EpisodeNavigation(detail.videos, 1, hideSynopsis = true)
        assertTrue(EpisodeFinderIndex(nav).find("ending").isEmpty())
        assertSame(row, EpisodeFinderIndex(nav).find("#1").single())
        assertNull(nav.synopsis(row))
        assertEquals(8.4, detail.readingScores(row, nav)?.imdb)
        assertNull(detail.readingScores(row, EpisodeNavigation(detail.videos, 1, true)))
        assertEquals(9.0, detail.readingScores(row, EpisodeNavigation(detail.videos, 1,
            scores = mapOf(1 to EpisodeScores(imdb = 9.0))))?.imdb)
        assertNull(detail.readingScores(detail.videos.last(), nav))
    }

    @Test fun artworkNeedsAnExplicitMatchingLanguageAndASafeDistinctAsset() {
        val art = """"original_language":"ja","background":"https://image.tmdb.org/t/p/w1280/en.jpg",
            "images":{"backdrops":[{"iso_639_1":"en","file_path":"/en.jpg"},{"iso_639_1":"ja","file_path":"/orig.jpg"}]}"""
        val choice = DetailPreferences(originalArt = true)
        assertEquals("https://image.tmdb.org/t/p/w1280/orig.jpg", choice.artwork(selected(art)))
        assertNull(DetailPreferences().artwork(selected(art)))
        for (bad in listOf(art.replace("/orig.jpg", "/en.jpg"),
            art.replace("\"/en.jpg\"", "\"/orig.jpg\""), art.replace(":\"ja\",\"background",":\"de\",\"background"),
            art.replace("/orig.jpg","/../orig.jpg"), art.replace("/orig.jpg","https://example.invalid/file.jpg"),
            art.replace("/orig.jpg","/file.jpg?key=secret"), art.replace("original_language","language")))
            assertNull(choice.artwork(selected(bad)))
    }

    @Test fun onlyPositiveWholeAmountsWithKnownCurrencyAreShown() {
        fun facts(body: String) = DetailInformation.selected(JSONObject("""{"type":"movie","id":"tt1234567",$body}"""))?.money
        assertNull(facts(""""budget":150"""))
        assertNull(facts(""""budget":150,"currency":"BAD""""))
        assertNull(facts(""""budget":"150","currency":"USD""""))
        assertNull(facts(""""budget":0,"revenue":0.5,"currency":"USD""""))
        val good = facts(""""budget":150000000,"revenue":3300000000,"currency":"GBP"""")!!
        assertEquals("GBP", good.currency)
        assertEquals(3_300_000_000L, good.revenue)
        assertNull(selected(""""budget":150,"currency":"USD"""").information?.money)
        assertNull(FinancialsClient.fromMovie(9, JSONObject("""{"id":8,"budget":9}""")))
        assertNull(FinancialsClient.fromMovie(9, JSONObject("""{"id":9,"budget":"9"}""")))
        assertEquals(9L, FinancialsClient.fromMovie(9, JSONObject("""{"id":9,"budget":9}"""))?.budget)
    }

    @Test fun missingAmountsOnlyUseVerifiedFiguresInTheSameUnits() {
        val fetched = FinancialsClient.Financials(11, 29)
        assertEquals(MovieMoney("USD", 7, 29), mergedMoney(MovieMoney("USD", 7, null), fetched))
        assertEquals(MovieMoney("USD", 11, 9), mergedMoney(MovieMoney("USD", null, 9), fetched))
        assertEquals(MovieMoney("GBP", 7, null), mergedMoney(MovieMoney("GBP", 7, null), fetched))
        assertEquals(MovieMoney("USD", 11, null), mergedMoney(null, FinancialsClient.Financials(11, 0)))
        assertNull(mergedMoney(null, FinancialsClient.Financials(0, -3)))
        assertNull(FinancialsClient.fromMovie(9, JSONObject("""{"id":9,"budget":9,"currency":"GBP"}""")))
        assertNull(FinancialsClient.fromMovie(9, JSONObject("""{"id":9,"budget":9,"media_type":"tv"}""")))
    }

    @Test fun onlyAnUnambiguousTitleLookupCanSupplyMissingText() {
        val row = """{"id":73,"media_type":"tv","overview":"A title story"}"""
        fun overview(rows: String) = TMDBPersonClient.creditOverview(JSONObject("""{"tv_results":[$rows]}"""), "tv")
        assertEquals("A title story", overview(row))
        assertNull(overview("$row,$row"))
        assertNull(overview(row.replace("tv", "movie")))
        assertNull(overview(row.replace("73", "-1")))
        assertNull(overview(row.replace("\"A title story\"", "{}")))
    }

    @Test fun handsetAndTvKeepTheirOwnInitialOrderUntilTheViewerSaves() {
        val tv = DetailPreferences.read(null, tv = true)
        assertEquals(listOf(DetailSection.STORY, DetailSection.EPISODES, DetailSection.CAST,
            DetailSection.PROVIDERS, DetailSection.RELATED), tv.sections)
        val saved = DetailPreferences().move(DetailSection.CAST, -1)
        assertEquals(saved, DetailPreferences.read(saved.encode(), tv = true))
    }

    @Test fun layoutRoundTripsAndKeepsTheActualEpisodeAnchorAcrossMoves() {
        val defaults = DetailPreferences()
        val moved = defaults.move(DetailSection.EPISODES, -1).move(DetailSection.RELATED, -1)
        assertEquals(moved, DetailPreferences.read(moved.encode()))
        assertEquals(defaults, DetailPreferences.read(null))
        assertTrue(DetailPreferences.read("bad").hideCast && DetailPreferences.read("bad").hideText)
        assertEquals(5, defaults.beforeEpisodes(1, 1, 3, 1))
        assertEquals(2, moved.beforeEpisodes(1, 1, 3, 1))
        assertEquals(defaults, defaults.move(DetailSection.STORY, -1))
        assertEquals(defaults, defaults.move(DetailSection.RELATED, 1))
        val above = defaults.move(DetailSection.RELATED, -1)
        assertEquals(6, above.beforeEpisodes(1, 1, 3, 1))
    }

    @Test fun relatedPagingKeepsRemaindersAndClampsAfterFiltering() {
        val all = (1..31).toList()
        val first = relatedPage(all, 0)
        assertEquals((1..12).toList(), first.rows)
        assertEquals(3, first.total)
        assertEquals((25..31).toList(), relatedPage(all, 2).rows)
        assertEquals(0, relatedPage(all.take(1), 2).index)
        assertEquals(0, relatedPage(emptyList<Int>(), 8).total)
        assertEquals(all, (0 until first.total).flatMap { relatedPage(all, it).rows })
    }
}
