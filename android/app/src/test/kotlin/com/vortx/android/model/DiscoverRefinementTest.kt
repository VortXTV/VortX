package com.vortx.android.model

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.DiscoverDraws
import com.vortx.android.data.SavedDiscoverDraw
import com.vortx.android.engine.EngineState
import com.vortx.android.home.RecommendationMemory
import com.vortx.android.home.RecommendationOwner
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DiscoverRefinementTest {
    private val now = Clock.fixed(Instant.parse("2026-10-01T00:00:00Z"), ZoneOffset.UTC)
    private val item = MetaItem("hidden-key", MediaType.MOVIE, "The Blue   Café", description = "A red moon",
        genres = listOf("Drama"), poster = "https://example.invalid/image", previewRuntimeMinutes = 85)

    @Test fun literalGroupsComposeAcrossVisibleFieldsAndRespectExistingFilters() {
        val rules = DiscoverRefinement(all = "blue cafe\u0301,DRAMA, drama", any = "green, red moon", exclude = "action")
        val query = DiscoverQuery(AdvancedDiscoverFilters(minMinutes = 80), rules)
        assertTrue(query.matches(item, now))
        assertEquals(4, query.activeCount)
        assertFalse(query.matches(item.copy(previewRuntimeMinutes = 72), now))
        assertFalse(rules.matches(item.copy(name = "Blue"), now))
        assertFalse(rules.matches(item.copy(description = "Sky"), now))
        assertFalse(rules.copy(exclude = "RED,green").matches(item, now))
        assertFalse(rules.copy(all = "hidden-key").matches(item, now))
        assertFalse(rules.copy(all = "example.invalid").matches(item, now))
        assertFalse(rules.copy(all = ".*").matches(item, now))
        assertFalse(rules.copy(all = "Café A").matches(item, now))
        assertEquals(0, DiscoverRefinement(all = " , ", any = ",").activeCount)
        assertFalse(DiscoverRefinement(all = "a".repeat(300)).valid)
        assertFalse(DiscoverRefinement(minVotes = -1).valid)
    }

    private fun preview(type: String = "movie", fields: JSONObject.() -> Unit): MetaItem {
        val meta = JSONObject().put("id", "demo").put("type", type).put("name", "Example").apply(fields)
        val entry = JSONObject().put("request", JSONObject().put("path", JSONObject().put("id", "popular").put("type", type)))
            .put("content", JSONObject().put("type", "Ready").put("content", JSONArray().put(meta)))
        return EngineState.parseCatalogWithFilters(JSONObject().put("catalog", JSONArray().put(entry)).toString())
            .single().items.single()
    }

    @Test fun onlyExplicitUnambiguousVotesAndStatusesQualify() {
        val votes = DiscoverRefinement(minVotes = 500)
        assertTrue(votes.matches(preview { put("vote_count", 500) }, now))
        assertTrue(votes.matches(preview { put("links", JSONArray().put(JSONObject().put("category", "Votes").put("name", "500"))) }, now))
        assertTrue(votes.copy(minVotes = 0).matches(preview { put("vote_count", 0) }, now))
        assertFalse(votes.copy(minVotes = 0).matches(preview { put("imdbRating", "8.5") }, now))
        for (invalid in listOf(499, 1000.5, "500 votes", "1e3", -1, "2147483648")) {
            assertFalse(votes.matches(preview { put("voteCount", invalid) }, now))
        }
        assertFalse(votes.matches(preview { put("voteCount", 700).put("vote_count", 500) }, now))
        assertFalse(votes.matches(preview { put("imdb_votes", 200).put("imdbVotes", 800) }, now))
        val returning = DiscoverRefinement(status = DiscoverStatus.RETURNING)
        assertTrue(returning.matches(preview("series") { put("status", "Returning Series") }, now))
        assertFalse(returning.matches(preview { put("status", "Returning Series") }, now))
        assertFalse(returning.matches(preview("series") { put("releaseInfo", "2024-") }, now))
        assertFalse(returning.matches(preview("series") { put("status", "Returning Series").put("seriesStatus", "Ended") }, now))
        val ended = returning.copy(status = DiscoverStatus.ENDED)
        assertTrue(ended.matches(preview("series") { put("seriesStatus", "ended") }, now))
        assertFalse(ended.matches(preview("series") { put("status", "Canceled") }, now))
        assertFalse(ended.matches(preview("series") { put("releaseInfo", "2024-2026") }, now))
    }

    @Test fun releaseStagesUseExactBoundariesAndNeverGuessFromYearOrGenericPastRelease() {
        val announced = DiscoverRefinement(stage = DiscoverStage.ANNOUNCED)
        val cinema = announced.copy(stage = DiscoverStage.THEATRICAL)
        val home = announced.copy(stage = DiscoverStage.HOME)
        val film = preview {
            put("theatricalReleaseDate", "2026-10-01T02:00:00+02:00")
            put("digitalReleaseDate", "2026-10-02")
        }
        val before = Clock.offset(now, java.time.Duration.ofNanos(-1))
        assertTrue(announced.matches(film, before))
        assertTrue(cinema.matches(film, now))
        assertFalse(home.matches(film, now))
        val next = Clock.offset(now, java.time.Duration.ofDays(1))
        assertTrue(home.matches(film, next))
        assertFalse(home.matches(film, next.withZone(ZoneId.of("America/New_York"))))
        assertFalse(cinema.matches(film, next))
        assertTrue(announced.matches(preview { put("status", "Announced") }, now))
        assertTrue(home.matches(preview { put("releaseStage", "Digital") }, now))
        assertFalse(home.matches(preview { put("releaseStage", "Digital").put("digitalReleaseDate", "2027-01-01") }, now))
        for (unknown in listOf(
            preview { put("releaseInfo", "2028") }, preview { put("released", "2026-01-01") },
            preview { put("digitalReleaseDate", "2026-02-30") },
            preview { put("digitalReleaseDate", "2026-02-01T10:00:00") },
            preview { put("releaseStage", "Home").put("release_stage", "Theatrical") },
            preview("series") { put("releaseStage", "Home") },
        )) for (filter in listOf(announced, cinema, home)) assertFalse(filter.matches(unknown, now))
    }

    @Test fun contradictoryReleaseEvidenceFailsClosed() {
        val contradictory = listOf(
            preview { put("status", "Released").put("releaseStage", "Announced") },
            preview { put("releaseInfo", "2020").put("released", "2027-02-03") },
            preview { put("status", "Rumored").put("releaseDate", "2027-01-01") },
            preview { put("status", "Rumoured").put("releaseDate", "2027-01-01") },
            preview { put("status", "In Production").put("releaseStage", "Home") },
            preview { put("digitalReleaseDate", "2025-01-01").put("theatricalReleaseDate", "2025-02-01") },
            preview { put("status", "Announced").put("releaseDate", "2025-04-01") },
            preview { put("status", "Released").put("releaseDate", "2027-04-01") },
            preview { put("releaseStage", "Home").put("theatricalReleaseDate", "2027-01-01") },
            preview { put("releaseStage", "Home").put("released", "2026-02-30") },
            preview { put("releaseStage", "Theatrical").put("released", "2027-02-20") },
            preview { put("digitalReleaseDate", "2025-09-01").put("theatricalReleaseDate", "2027-01-01") },
        )
        contradictory.forEachIndexed { index, item ->
            for (stage in DiscoverStage.entries) assertFalse("conflict $index → $stage",
                DiscoverRefinement(stage = stage).matches(item, now))
        }
        assertTrue(DiscoverRefinement(stage = DiscoverStage.ANNOUNCED).matches(
            preview { put("released", "2027-04-01T00:00:00Z") }, now))
    }

    @Test fun drawsRequireAffirmativeEvidenceForActiveCriteriaEvenForClassicFilters() {
        val permissions = RecommendationMemory({ null }) { _, _ -> }.snapshot(owner())!!
        val sparse = MetaItem("simple", MediaType.MOVIE, "Drama")
        val classic = listOf(AdvancedDiscoverFilters(maxMinutes = 29), AdvancedDiscoverFilters(minSeasons = 1),
            AdvancedDiscoverFilters(minYear = 2020), AdvancedDiscoverFilters(ageRatings = setOf("PG")),
            AdvancedDiscoverFilters(includedGenres = setOf("Drama")), AdvancedDiscoverFilters(upcomingOnly = true))
        for (filter in classic) {
            assertTrue(filter.matches(sparse, 2026))
            val query = DiscoverQuery(filter)
            assertNull(DiscoverDraw(listOf(sparse), query, permissions, { now }) { true }.pick(null))
            assertFalse(query.copy(refinement = DiscoverRefinement(all = "Drama")).matches(sparse, now))
        }
    }

    @Test fun upcomingAndCertificationNeedExactConsistentEvidenceForDraws() {
        val upcoming = DiscoverQuery(AdvancedDiscoverFilters(upcomingOnly = true))
        val today = preview { put("released", "2026-10-01") }
        val later = preview { put("released", "2026-10-01T00:00:01Z") }
        val yearOnly = preview { put("releaseInfo", "2026") }
        assertFalse(upcoming.matches(today, now, strict = true))
        assertFalse(upcoming.matches(yearOnly, now, strict = true))
        assertTrue(upcoming.matches(later, now, strict = true))
        val rated = DiscoverQuery(AdvancedDiscoverFilters(ageRatings = setOf("PG")))
        val conflicting = preview {
            put("links", JSONArray().put(JSONObject().put("category", "Rated").put("name", "PG"))
                .put(JSONObject().put("category", "Certification").put("name", "R")))
        }
        assertFalse(rated.matches(conflicting, now, strict = true))
        assertTrue(rated.matches(preview {
            put("links", JSONArray().put(JSONObject().put("category", "Rated").put("name", "PG")))
        }, now, strict = true))
    }

    @Test fun unknownTypesCannotBecomeMoviesInDrawsAndOtherScreensSkipDiscoverParsing() {
        val recommendations = RecommendationMemory({ null }) { _, _ -> }.snapshot(owner())!!
        for (type in listOf("", "events", "short-video")) {
            val unknown = preview(type) { put("voteCount", 500) }
            assertNull(DiscoverDraw(listOf(unknown), DiscoverQuery(), recommendations, { now }) { true }.pick(null))
        }
        val row = JSONObject().put("request", JSONObject().put("path", JSONObject().put("id", "top").put("type", "movie")))
            .put("content", JSONObject().put("type", "Ready").put("content", JSONArray().put(
                JSONObject().put("type", "movie").put("id", "sample").put("name", "Movie").put("vote_count", 500))))
        val board = JSONObject().put("catalogs", JSONArray().put(JSONArray().put(row))).toString()
        assertNull(EngineState.parseCatalogs(board).single().items.single().discoverFacts)
        assertTrue(DiscoverRefinement(minVotes = 500).matches(
            EngineState.parseDiscoverCatalogs(board).single().items.single(), now))
    }

    @Test fun liveHintsNeverBecomeMovieOrSeriesDrawCandidates() {
        val permissions = RecommendationMemory({ null }) { _, _ -> }.snapshot(owner())!!
        for (type in listOf("movie", "series")) for (key in listOf("live", "isLive", "is_live", "hasScheduledVideos", "has_scheduled_videos")) {
            for (candidate in listOf(preview(type) { put(key, true) },
                preview(type) { put("behaviorHints", JSONObject().put(key, true)) })) {
                assertNull(DiscoverDraw(listOf(candidate), DiscoverQuery(), permissions, { now }) { true }.pick(null))
            }
        }
    }

    private var active = true
    private fun owner(epoch: Long = 1, profile: String = "viewer", binding: String = "linked"): RecommendationOwner {
        val link = JSONObject().put("kind", "own").put("value", binding)
        val user = JSONObject().put("deleted", false).put("account", link).put("parental", JSONObject().put("kids", false))
        val slot = JSONObject().put("activeBinding", JSONObject().put("account", link).put("revision", 1).put("transactionId", "example"))
        val state = JSONObject().put("roster", JSONObject().put("profiles", JSONObject().put(profile, user)))
            .put("nativeSync", JSONObject().put("accountSlots", JSONObject().put(profile, slot)))
        return requireNotNull(RecommendationOwner.capture("acct", epoch, profile,
            ContinueWatchingOwner(profile, "scope", "account.acct", true, 1), state) { active })
    }

    @Test fun drawsRestoreOnlyExplicitQueriesForTheSameViewerAndRejectStaleChanges() {
        val disk = mutableMapOf<String, String>()
        fun store() = DiscoverDraws(disk::get) { key, raw -> if (raw == null) disk.remove(key) else disk[key] = raw }
        val query = DiscoverQuery(AdvancedDiscoverFilters(includedGenres = setOf("Drama"), minMinutes = 50),
            DiscoverRefinement("Café", "one,two", "three", 150, status = DiscoverStatus.ENDED))
        val first = SavedDiscoverDraw("My filters", query)
        val saved = store()
        val viewer = owner()
        assertTrue(saved.save(viewer, emptyList(), first))
        assertFalse(saved.save(viewer, emptyList(), first.copy(name = "Another")))
        assertEquals(listOf(first), store().read(owner()))
        for (changed in listOf(owner(epoch = 2), owner(profile = "other"), owner(binding = "new")))
            assertTrue(store().read(changed).isEmpty())
        assertFalse(disk.toString().contains("hidden-key"))
        assertFalse(disk.toString().contains("viewer"))
        assertFalse(saved.save(viewer, listOf(first), first.copy(name = "https://example.invalid")))
        active = false
        assertFalse(saved.remove(viewer, listOf(first), first))
        assertTrue(saved.read(viewer).isEmpty())
        active = true
        assertTrue(saved.remove(viewer, listOf(first), first))
        assertTrue(disk.isEmpty())
        assertTrue(saved.save(viewer, emptyList(), first))
        saved.retain(disk.keys, emptySet(), "unrelated")
        assertEquals(listOf(first), saved.read(viewer))
        saved.retain(disk.keys, setOf(owner(profile = "replacement").slot), "acct")
        assertTrue(disk.isEmpty())
        assertTrue(saved.read(viewer).isEmpty())
    }

    @Test fun rerollUsesOnlyVisibleTypedTitlesAndNeverOpensARevokedDraw() {
        val who = owner()
        val hidden = item.copy(id = "hidden")
        val series = item.copy(type = MediaType.SERIES)
        var memory: String? = null
        val prefs = RecommendationMemory({ memory }) { _, raw -> memory = raw }
        prefs.hide(prefs.snapshot(who)!!, hidden)
        val permitted = prefs.snapshot(who)!!
        val query = DiscoverQuery(refinement = DiscoverRefinement(all = "Drama"))
        val shown = listOf(hidden, item, item.copy(), series, item.copy(id = "other", genres = listOf("Action")),
            item.copy(id = "private", serverTitleOnly = true), item.copy(id = "live", type = MediaType.TV))
        val single = DiscoverDraw(listOf(item, item.copy()), query, permitted, { now }) { active }
        assertSame(item, single.pick(null))
        assertFalse(single.canReroll(item))
        val draw = DiscoverDraw(shown, query, permitted, { now }) { active && permitted.revision == prefs.revision.value }
        assertTrue(draw.canReroll(item))
        assertSame(series, draw.pick(item))
        assertSame(item, draw.pick(series))
        assertFalse(draw.accepts(item.copy()))
        assertFalse(draw.accepts(hidden))
        prefs.hide(permitted, series)
        assertNull(draw.pick(null))
        assertFalse(draw.accepts(item))
        active = false
        assertNull(draw.pick(series))
    }

    private fun raw(id: String = "tt1000001", type: String = "movie") = JSONObject()
        .put("type", type).put("id", id).put("name", "Example").put("votes", 1000)

    private fun pages(native: Boolean, vararg entries: JSONObject): List<MetaItem> {
        val pages = JSONArray(entries.map { entry ->
            JSONObject().put("request", JSONObject().put("path", JSONObject().put("id", "popular")
                .put("type", entry.optString("type")))).put("content", JSONObject()
                .put("type", "Ready").put("content", JSONArray().put(entry)))
        })
        return if (native) EngineState.parseDiscoverCatalogs(
            JSONObject().put("catalogs", JSONArray().put(pages)).toString()).single().items
        else EngineState.parseCatalogWithFilters(JSONObject().put("catalog", pages).toString()).single().items
    }

    private fun draw(items: List<MetaItem>, query: DiscoverQuery = DiscoverQuery()) =
        DiscoverDraw(items, query, RecommendationMemory({ null }) { _, _ -> }.snapshot(owner())!!, { now }) { active }

    @Test fun privateOrAmbiguousEvidenceVetoesDrawsWithoutRemovingOrdinaryCards() {
        val blocked = listOf(raw().put("private", true), raw().put("hidden", true), raw().put("visible", false),
            raw().put("behaviorHints", JSONObject().put("isPrivate", true)),
            raw().put("behavior_hints", JSONObject().put("is_hidden", true)),
            raw().put("is_live", true), raw().put("has_scheduled_videos", true), raw().put("region_blocked", true),
            raw().put("behaviorHints", JSONObject().put("isAdult", true)),
            raw().put("blockedRegions", JSONArray().put("GB")), raw().put("_id", "tt1000002"),
            raw().put("id", 123), raw().put("id", " "), raw().put("behavior_hints", "malformed"))
        for (native in listOf(true, false)) {
            val public = pages(native, raw().put("private", false).put("visible", true)).single()
            assertSame(public, draw(listOf(public)).pick(null))
            for ((index, entry) in blocked.withIndex()) {
                val card = pages(native, entry).single()
                assertEquals("Example", card.name)
                val selection = draw(listOf(card))
                assertNull("native=$native, blocked=$index", selection.pick(null))
                assertFalse(selection.accepts(card))
            }
        }
    }

    @Test fun laterDuplicatesAndEquivalentPublicRoutesCannotEvadeTheCurrentFilter() {
        val query = DiscoverQuery(refinement = DiscoverRefinement(all = "example", exclude = "forbidden", minVotes = 500))
        for (native in listOf(true, false)) {
            val baseline = pages(native, raw(), raw()).single()
            assertSame(baseline, draw(listOf(baseline), query).pick(null))
            for (bad in listOf(raw().put("isLive", true), raw().put("private", true),
                raw().put("votes", 2), raw().put("description", "Forbidden"),
                raw("imdb:tt1000001").put("is_private", true), raw("imdb:tt1000001").put("votes", 2))) {
                for (entries in listOf(arrayOf(raw(), bad), arrayOf(bad, raw()))) {
                    val cards = pages(native, *entries)
                    val selection = draw(cards, query)
                    assertNull("native=$native $bad", selection.pick(null))
                    assertFalse(cards.any(selection::accepts))
                    val split = entries.flatMap { pages(native, it) }
                    assertNull(draw(split, query).pick(null))
                }
            }
            val aliases = pages(native, raw(), raw("imdb:tt1000001"))
            val selection = draw(aliases, query)
            assertSame(aliases.first(), selection.pick(null))
            assertFalse(selection.canReroll(aliases.first()))
        }
    }

    @Test fun composedCriteriaRequireConsistentEvidenceAndAllowGenuineUpcomingPreviews() {
        fun labels(vararg fields: Pair<String, String>) =
            JSONArray(fields.map { (field, text) -> JSONObject().put("category", field).put("name", text) })
        val classic = AdvancedDiscoverFilters(includedGenres = setOf("Drama"), excludedGenres = setOf("Horror"),
            ageRatings = setOf("PG"), minYear = 2026, maxYear = 2026, maxMinutes = 90, upcomingOnly = true)
        val query = DiscoverQuery(classic, DiscoverRefinement(all = "Example", stage = DiscoverStage.ANNOUNCED, minVotes = 500))
        fun valid() = raw().put("releaseInfo", "2026").put("released", "2026-12-01")
            .put("links", labels("Rated" to "PG", "Runtime" to "85 min", "Genre" to "Drama"))
        val upcoming = pages(true, valid()).single()
        assertTrue(query.matches(upcoming, now))
        assertSame(upcoming, draw(listOf(upcoming), query).pick(null))
        val cases = listOf(valid().put("durationMinutes", 150), valid().put("mpaa_rating", "R"),
            valid().put("year", 2010), valid().put("genres", JSONArray().put("Horror")),
            valid().put("behaviorHints", JSONObject().put("contentRating", "R")),
            valid().put("voteCount", 2), valid().put("release_date", "2024-02-02"))
        for ((index, conflict) in cases.withIndex()) {
            val card = pages(true, conflict).single()
            assertFalse("composed $index", query.matches(card, now))
            assertNull(draw(listOf(card), query).pick(null))
            assertNull(draw(pages(true, valid(), conflict), query).pick(null))
        }
        val seasons = DiscoverQuery(AdvancedDiscoverFilters(maxSeasons = 3), DiscoverRefinement(status = DiscoverStatus.ENDED))
        val series = raw(type = "series").put("status", "Ended").put("links", labels("Seasons" to "2 seasons"))
        assertTrue(seasons.matches(pages(true, series).single(), now))
        assertFalse(seasons.matches(pages(true, series.put("number_of_seasons", 7)).single(), now))
    }

    @Test fun activityAndServerOnlyTwinsCannotEnableAnOpenOrReroll() {
        val public = pages(true, raw()).single()
        for (private in listOf(public.copy(progress = .7f), public.copy(watched = true),
            public.copy(resumeSeconds = 30.0), public.copy(continueWatchingActivityAtMillis = 100L),
            public.copy(serverTitleOnly = true), public.copy(preferredEpisode = PreferredEpisode(1, 1)))) {
            val selection = draw(listOf(public, private))
            assertNull(selection.pick(null))
            assertFalse(selection.accepts(public))
        }
    }

    @Test fun retirementOnlyForgetsTheAuthenticatedAccountGenerationAndProfile() {
        val disk = mutableMapOf<String, String>()
        val saved = DiscoverDraws(disk::get) { key, raw -> if (raw == null) disk.remove(key) else disk[key] = raw }
        val first = SavedDiscoverDraw("Science", DiscoverQuery(refinement = DiscoverRefinement(all = "science")))
        val retired = owner()
        val sibling = owner(profile = "other")
        val next = owner(epoch = 2)
        for (viewer in listOf(retired, sibling, next)) assertTrue(saved.save(viewer, emptyList(), first))
        saved.forget("other", 1, "viewer")
        assertEquals(listOf(first), saved.read(retired))
        saved.forget("acct", 1, "viewer")
        assertTrue(saved.read(owner()).isEmpty())
        assertEquals(listOf(first), saved.read(sibling))
        assertEquals(listOf(first), saved.read(next))
    }

    @Test fun exactMarketAndRepeatedPageEvidenceStillApplyOnOpenAndReroll() {
        val valid = raw().put("allowed_regions", JSONArray().put("GB"))
        val shown = pages(true, valid)
        val permissions = RecommendationMemory({ null }) { _, _ -> }.snapshot(owner())!!
        val query = DiscoverQuery(refinement = DiscoverRefinement(minVotes = 500))
        assertSame(shown.first(), DiscoverDraw(shown, query, permissions, { now }, "gb") { true }.pick(null))
        assertNull(DiscoverDraw(shown, query, permissions, { now }, "DE") { true }.pick(null))
        val blocked = pages(true, raw("imdb:tt1000001").put("votes", 2))
        val merged = mergeDiscoverPreviews(shown + blocked + shown)
        assertEquals(1, merged.size)
        assertNull(DiscoverDraw(merged, query, permissions, { now }, "GB") { true }.pick(null))
        assertTrue(DiscoverQuery().matches(merged.single(), now))
    }

    @Test fun futureStageUnknownDurationAndChangedFilterAreReevaluatedBeforeOpening() {
        val permissions = RecommendationMemory({ null }) { _, _ -> }.snapshot(owner())!!
        val entries = pages(true, raw().put("released", "2026-10-02"))
        val query = DiscoverQuery(AdvancedDiscoverFilters(upcomingOnly = true),
            DiscoverRefinement(all = "example", stage = DiscoverStage.ANNOUNCED))
        var current = now
        var applied = query
        val selection = DiscoverDraw(entries, query, permissions, { current }) { applied == query }
        val chosen = selection.pick(null)!!
        applied = query.copy(refinement = query.refinement.copy(minVotes = 500))
        assertFalse(selection.accepts(chosen))
        assertNull(selection.pick(chosen))
        applied = query
        current = Clock.offset(now, java.time.Duration.ofDays(1))
        assertFalse(selection.accepts(chosen))
        assertNull(selection.pick(chosen))
        val invalid = pages(true, raw().put("links", JSONArray().put(
            JSONObject().put("category", "Runtime").put("name", "10 weeks")))).single()
        val composite = DiscoverQuery(AdvancedDiscoverFilters(maxMinutes = 90), DiscoverRefinement(all = "example"))
        assertFalse(composite.matches(invalid, now, strict = false))
    }

    @Test fun publicRoutesDoNotTransferPermissionToPersonalCataloguesOrOtherMediaTypes() {
        fun allowed(id: String, title: String, type: String) =
            com.vortx.android.home.GroupPool.ordinaryCatalogue("source|$type|$id", title, type)
        assertTrue(allowed("popular", "Popular films", "movie"))
        assertTrue(allowed("new", "New releases", "series"))
        assertFalse(allowed("history", "Popular films", "movie"))
        assertFalse(allowed("popular", "Watchlist", "movie"))
        assertFalse(allowed("popular", "Popular films", "channel"))
        assertFalse(allowed("adult_picks", "Popular films", "series"))
    }

    @Test fun anAllowedMarketMustSatisfyBothTheCatalogueAndTheCardWithoutDroppingItsLimits() {
        val entry = raw().put("allowedRegions", JSONArray().put("GB").put("DE"))
            .put("links", JSONArray().put(JSONObject().put("category", "Rated").put("name", "PG"))
                .put(JSONObject().put("category", "Runtime").put("name", "84 min")))
        val page = JSONObject().put("content", JSONObject().put("type", "Ready").put("content", JSONArray().put(entry)))
        val wire = JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page))).toString()
        val permissions = RecommendationMemory({ null }) { _, _ -> }.snapshot(owner())!!
        val query = DiscoverQuery(AdvancedDiscoverFilters(maxMinutes = 90, ageRatings = setOf("PG")))
        fun accepts(row: JSONObject, market: String): Boolean {
            val evidence = com.vortx.android.home.GroupPreview.from(row)
            val cards = EngineState.parseDiscoverCatalogs(wire, evidence).single().items
            val draw = DiscoverDraw(cards, query, permissions, { now }, market) { true }
            return draw.pick(null)?.let(draw::accepts) == true
        }
        val catalogue = JSONObject().put("id", "popular").put("type", "movie")
        assertTrue(accepts(catalogue, "GB"))
        val denied = catalogue.put("blocked_regions", JSONArray().put("GB"))
        assertFalse(accepts(denied, "GB"))
        assertTrue(accepts(denied, "DE"))
        assertFalse(accepts(denied, "US"))
        assertFalse(accepts(denied.put("private", true), "DE"))
    }
}
