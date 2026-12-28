package com.vortx.android.ui.search

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.home.HiddenRecommendation
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.home.RecommendationSnapshot
import com.vortx.android.engine.EngineState
import com.vortx.android.model.distinctSearchTitles
import com.vortx.android.person.CastMember
import org.json.JSONArray
import org.json.JSONObject
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import org.junit.Assert.*
import org.junit.Test

class SearchTitleIntentTest {
    @Test fun sameIdDoesNotIdentifyAnEditionOrProviderOrEpisodeNumbering() {
        val first = MetaItem("shared", MediaType.SERIES, "Blue", year = "2025",
            preferredEpisode = PreferredEpisode(1, 3, "shared:1:3"), liveSource = "one")
        val choices = listOf(first, first.copy(year = "1991"), first.copy(name = "Blue · Long cut"),
            first.copy(liveSource = "two"), first.copy(preferredEpisode = PreferredEpisode(0, 4, "special")))
        val displayed = searchResultSections(choices).single().items
        assertEquals(choices.size, displayed.size)
        choices.forEachIndexed { index, item -> assertSame(item, displayed[index]) }
    }

    private fun results(vararg previews: String, transport: String = "https://first.invalid/manifest.json"): List<MetaItem> {
        val page = JSONObject().put("request", JSONObject().put("base", transport)
            .put("path", JSONObject().put("type", "series").put("id", "top")))
            .put("content", JSONObject().put("type", "Ready").put("content", JSONArray(previews.map(::JSONObject))))
        val json = JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page))).toString()
        return EngineState.parseSearchCatalogs(json, mapOf("$transport|series|top" to "Fixture")).flatMap { it.items }
    }

    private val show = """{"id":"shared","type":"series","name":"Blue","releaseInfo":"2023–2026",
        "original_name":"青","alternative_titles":[{"title":"Bleu"}],"transliteration":"Aó",
        "origin_country":["JP"],"edition":"Festival","videos":[{"season":0,"episode":1},{"season":4,"episode":2}]}"""

    @Test fun titleEvidenceComesOnlyFromItsOwnPreviewAndNeverReplacesTheRoute() {
        val rows = results(show, show.replace("Festival", "Broadcast"),
            """{"id":"other","type":"movie","name":"Blue","description":"Bleu JP 2023"}""")
        assertEquals(3, rows.size)
        val target = rows.first()
        val facts = requireNotNull(target.searchFacts)
        assertEquals(setOf("青", "Bleu", "Aó"), facts.aliases.toSet())
        assertEquals(setOf(0, 4), facts.seasons)
        assertEquals(2023, facts.year)
        assertEquals("Fixture", facts.provider)
        assertEquals("Festival", facts.edition)
        val line = requireNotNull(searchEditionLine(target, "Saved"))
        assertTrue("Festival" in line && "Fixture" in line && "2023" in line && "JP" in line)
        assertFalse("first.invalid" in line || "Saved" in line)
        assertFalse(facts.toString().contains("first.invalid"))
        val filters = SearchTitleFilter(type = MediaType.SERIES, year = 2023, region = "JP", season = 4, title = "ao", edition = "Festival")
        assertSame(target, rows.filter(filters::matches).single())
        assertTrue(filters.copy(title = "青").matches(target))
        assertTrue(filters.copy(title = "BLEU").matches(target))
        assertTrue(filters.copy(season = 0).matches(target))
        assertFalse(filters.copy(season = 1).matches(target))
        assertFalse(filters.copy(year = 2026).matches(target))
        assertFalse(filters.copy(region = "US").matches(target))
        assertFalse(filters.copy(type = MediaType.MOVIE).matches(target))
        assertEquals(rows, rows.filter(SearchTitleFilter()::matches))
        assertFalse(SearchTitleFilter(region = "JP").matches(rows.last()))
        assertFalse(SearchTitleFilter(title = "Bleu").matches(rows.last()))
    }

    @Test fun onlyAnExactRepeatFromTheSameInstallationCanCollapseAcrossMorePages() {
        val samePage = results(show, show, show.replace("Festival", "Other"),
            show.replace("\"episode\":2", "\"episode\":3"))
        val another = results(show, transport = "https://second.invalid/manifest.json").single()
        val first = samePage.first()
        val kept = distinctSearchTitles(samePage + another + results(show))
        assertEquals(4, kept.size)
        assertSame(first, kept.first())
        assertSame(another, kept.last())
        assertEquals(4, kept.map(::searchResultItemKey).distinct().size)
        assertFalse(searchResultItemKey(first).contains("first.invalid"))
        assertEquals(4, searchResultSections(kept).single().items.size)
    }

    @Test fun explicitMetadataIsBoundedAndContradictionsDoNotCreateMatches() {
        val raw = """{"id":"x","type":"series","name":"Alias","year":2022,"releaseInfo":"2020",
            "seasons":6,"aliases":["Bleu","https://secret.invalid/",{"id":"wrong"}],
            "links":[{"category":"Country","name":"France"},{"category":"AKA","name":"The Sea"},
                     {"category":"Trailer","name":"unrelated"}],"description":"Region Italy","language":"EN"}"""
        val item = results(raw).single()
        val facts = requireNotNull(item.searchFacts)
        assertEquals(setOf("Bleu", "The Sea"), facts.aliases.toSet())
        assertNull(facts.year)
        assertEquals(setOf("France"), facts.regions)
        assertTrue(facts.seasons.isEmpty()) // A count does not prove a particular season number.
        assertTrue(results(raw.replace("\"id\":", "\"hidden\":true,\"id\":")).isEmpty())
        assertTrue(results(raw.replace("\"id\":", "\"private\":true,\"id\":")).isEmpty())
        assertFalse(SearchTitleFilter(season = 1).matches(item))
        val many = JSONArray(List(2_000) { "Alias $it" })
        val bounded = results(JSONObject(raw).put("aliases", many).toString()).single()
        assertTrue(requireNotNull(bounded.searchFacts).aliases.size <= 24)
        assertFalse(SearchTitleFilter(title = "Alias 1999").matches(bounded))
    }

    @Test fun nearbyPeopleNeedExactlyOneConfidentMatchAndAnExplicitTarget() {
        val person = CastMember(12, "Amélie Stone", null, null)
        fun near(query: String, people: List<CastMember> = listOf(person)) = nearbySearchPerson(query, people)
        for (query in listOf("Ameli Stone", "Amelie Stonne", "Amelie Sfone", "Amelie Stnoe")) {
            assertSame(person, near(query))
        }
        assertNull(near("amelie STONE"))
        assertNull(near("amee Stome"))
        assertNull(near("Abcd", listOf(person.copy(name = "Abcde"))))
        assertNull(near("Amelie Stnoe", listOf(person, person.copy(id = 15))))
        assertNull(near("Amelie Stnoe", listOf(person.copy(id = 0))))
        assertNull(near("Amelie Stnoe", listOf(person, person.copy(id = 34, name = "Amelie Stnoe"))))
        assertNull(near("x".repeat(500)))
        assertNull(near("Amelie Stone", List(80) { person.copy(id = it + 1) }))
    }

    @Test fun editingAndCancellationAreReversibleAndPagingRetainsSelections() {
        val base = results(show)
        val extra = results(show.replace("Festival", "Archive"))
        val saved = base.single().copy(id = "saved", searchFacts = base.single().searchFacts!!.copy(saved = true, key = null))
        val state = SearchTitleRefinement()
        state.edit()
        state.change(SearchTitleFilter(edition = "Archive"))
        assertSame(base, state.display(base, listOf(saved)))
        state.cancel()
        assertFalse(state.applied.active)
        state.edit()
        state.change(SearchTitleFilter(edition = "Archive"))
        state.apply()
        assertTrue(state.display(base, listOf(saved)).isEmpty())
        assertSame(extra.single(), state.display(base + extra, listOf(saved)).single())
        state.edit()
        state.change(SearchTitleFilter(includeSaved = true, title = "Bleu", season = 0))
        state.apply()
        assertEquals(base + saved, state.display(base, listOf(saved)))
        state.reset()
        assertSame(base, state.display(base, listOf(saved)))
        assertNull(state.draft)
    }

    @Test fun hiddenNestedAlternatesAndRestrictedHintsCannotSuggestTitlesOrSeasons() {
        val raw = """{"id":"one","type":"series","name":"Visible","aliases":[{"name":"Hidden","hidden":true},
            {"name":"Retired","available":false},{"title":"Adult","ageRestricted":true},"Known"],
            "videos":[{"season":1,"episode":1,"restricted":true},{"season":4,"episode":1}],
            "links":[{"category":"AKA","name":"Blocked","isHidden":true}]}"""
        val facts = requireNotNull(results(raw).single().searchFacts)
        assertEquals(setOf("Known"), facts.aliases)
        assertEquals(setOf(4), facts.seasons)
        for (flag in listOf("isHidden", "restricted", "ageRestricted", "private", "isAdult", "blocked")) {
            assertTrue(results(JSONObject(raw).put("behaviorHints", JSONObject().put(flag, true)).toString()).isEmpty())
        }
    }

    @Test fun theUnfilteredLaunchSetDetectsCollisionsWithoutBlockingOrdinaryProvidersOrExactEpisodeTargets() {
        val first = results(show).single()
        val peer = results(show, transport = "https://other.invalid/manifest.json").single()
        val other = results(show.replace("Festival", "Broadcast")).single()
        val identity = first.preferredEpisode
        assertNull(identity)
        val all = listOf(first, peer, other)
        val state = SearchTitleRefinement()
        state.edit()
        state.change(SearchTitleFilter(edition = "Broadcast"))
        state.apply()
        val visible = state.display(all, emptyList()).single()
        var opened: MetaItem? = null
        state.activate(visible, all) { opened = it }
        assertNull(opened)
        assertTrue(state.conflict)
        state.dismissConflict()
        state.activate(peer, listOf(first, peer)) { opened = it }
        assertSame(peer, opened)
        assertFalse(state.conflict)
        val withTarget = other.copy(preferredEpisode = PreferredEpisode(2, 1, "specific:2:1"))
        state.activate(withTarget, listOf(first, withTarget)) { opened = it }
        assertSame(withTarget, opened)
        val a = results(show.replace("\"season\":4", "\"id\":\"episode\",\"season\":4")).single()
        val b = results(show.replace("\"season\":4", "\"id\":\"episode\",\"season\":3")).single()
        state.activate(a, listOf(a, b)) { fail("Must not launch a conflicting episode map") }
        assertTrue(state.conflict)
        state.dismissConflict()
        val distinct = other.copy(id = "specific-provider:movie")
        state.activate(distinct, listOf(first, distinct)) { opened = it }
        assertSame(distinct, opened)
    }

    @Test fun hiddenTitlesAndAlternateSpellingsNeverFeedTheLocalEditorEvenWhenSaved() {
        val rows = results(show).single()
        val hidden = rows.copy(id = "tmdb:tv:124")
        val alternate = rows.copy(id = "tmdb:124")
        val record = JSONObject("""{"roster":{"profiles":{"owner":{"account":{"kind":"local_only"},
            "deleted":false,"parental":{"kids":false}}}}}""")
        var live = true
        val owner = requireNotNull(RecommendationOwner.capture("fixture", 1, "owner",
            ContinueWatchingOwner("owner", "slot", "account.fixture", true, 3), record) { live })
        val snapshot = RecommendationSnapshot(owner, 1, listOf(requireNotNull(HiddenRecommendation.from(hidden))))
        val all = listOf(rows, hidden, alternate)
        assertSame(rows, eligibleSearchTitles(all, snapshot).single())
        assertTrue(eligibleSearchTitles(all, null).isEmpty())
        live = false
        assertTrue(eligibleSearchTitles(all, snapshot).isEmpty())
    }

    @Test fun namedEditionRecordsCanDistinguishCutsByNumericIdentity() {
        fun entry(id: Number) = JSONObject(show).put("edition", JSONObject().put("name", "Same").put("id", id)).toString()
        for (pair in listOf(2 to 3, 9000000000L to 9000000001L)) {
            val choices = results(entry(pair.first), entry(pair.second))
            val state = SearchTitleRefinement()
            state.activate(choices.first(), choices) { fail("Conflicting numeric edition IDs") }
            assertTrue(state.conflict)
        }
    }

    @Test fun seasonRecordsAcceptExplicitNumbersWithoutTurningAnEpisodeNumberIntoASeason() {
        val season = """{"id":"known","name":"Series","type":"series","seasons":[{"number":2},
            {"seasonNumber":4},{"season_number":5},{"number":7,"hidden":true}],"videos":[{"number":11}]}"""
        val facts = requireNotNull(results(season).single().searchFacts)
        assertEquals(setOf(2, 4, 5), facts.seasons)
    }

    @Test fun opaqueCutIdsAreRouteEvidenceAndNeverLabels() {
        val choices = results(JSONObject(show).put("cutId", "first-id").toString(),
            JSONObject(show).put("cutId", "second-id").toString())
        val state = SearchTitleRefinement()
        state.activate(choices.first(), choices) { fail("Ambiguous cut") }
        assertTrue(state.conflict)
        assertFalse(requireNotNull(searchEditionLine(choices.first(), "Saved")).contains("first-id"))
    }

    @Test fun languageEditionAndReleaseCutCanDescribeTheSamePlayableRow() {
        fun result(flags: String) = """{"id":"shared","name":"River","type":"series",$flags}"""
        val one = result(""""edition":"Hindi","cut":"Extended","editionId":"H","cutId":"E"""")
        val other = result(""""cut":"Extended","cutId":"E"""")
        val state = SearchTitleRefinement()
        for (choices in listOf(results(one), results(one, other), results(other, one))) {
            var opened = false
            state.activate(choices.first(), choices) { opened = true }
            assertTrue(opened)
        }
    }

    @Test fun equivalentRouteKeysAndRepeatedHintsCannotOverwriteAConflict() {
        for ((one, two) in listOf(
            "\"edition\":\"Festival\"" to "\"cut\":\"Extended\"",
            "\"version_name\":\"Broadcast\"" to "\"edition\":\"Theatrical\"",
            "\"season_number\":1" to "\"season\":2",
            "\"defaultVideoId\":\"a\"" to "\"behaviorHints\":{\"featuredVideoId\":\"b\"}",
            "\"cut\":\"First\",\"behaviorHints\":{\"cut\":\"Other\"}" to "\"cut\":\"Other\"",
        )) {
            fun result(fields: String) = """{"id":"shared","name":"River","type":"series",$fields}"""
            val choices = results(result(one), result(two))
            assertEquals(2, choices.size)
            val state = SearchTitleRefinement()
            for (item in choices) {
                state.activate(item, choices) { fail("Conflicting values supplied under different keys") }
                assertTrue(state.conflict)
            }
        }
    }

    @Test fun incompatibleCutsAlsoBlockAnAmbiguousBareListingOfTheSameTitle() {
        val bare = """{"id":"shared","name":"River","type":"movie"}"""
        for (field in listOf("cut", "editionName", "version", "edition")) {
            fun row(name: String): String {
                val entry = JSONObject(bare)
                if (field == "cut") entry.put("edition", "English")
                return entry.put(field, if (field == "edition") JSONObject().put("name", name) else name).toString()
            }
            val choices = results(bare, row("First"), row("Second"))
            val state = SearchTitleRefinement()
            for (item in choices) {
                state.activate(item, choices) { fail("Ambiguous $field") }
                assertTrue(state.conflict)
                state.dismissConflict()
            }
            assertTrue(choices[1].searchFacts?.edition.orEmpty().contains("First"))
        }
    }
}
