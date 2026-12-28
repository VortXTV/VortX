package com.vortx.android.model

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.DiscoverDraws
import com.vortx.android.data.SavedDiscoverDraw
import com.vortx.android.engine.EngineState
import com.vortx.android.foryou.ForYouEra
import com.vortx.android.foryou.ForYouGenre
import com.vortx.android.foryou.ForYouInterests
import com.vortx.android.home.GroupPreview
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.RecommendationMemory
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.home.projectDiscoverShelves
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.homePagingIndex
import com.vortx.android.ui.homeRowKey
import com.vortx.android.ui.viewmodel.DiscoverPaginationState
import java.time.Clock
import java.time.Instant
import java.time.ZoneOffset
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class DiscoverShelfTest {
    private var active = true
    private val clock = Clock.fixed(Instant.parse("2026-09-01T00:00:00Z"), ZoneOffset.UTC)
    private val memory = RecommendationMemory({ hidden }) { _, value -> hidden = value }
    private var hidden: String? = null
    private fun viewer(profile: String = "viewer", account: String = "example", epoch: Long = 1): RecommendationOwner {
        val link = JSONObject().put("kind", "own").put("value", "linked")
        val user = JSONObject().put("account", link).put("deleted", false).put("parental", JSONObject().put("kids", false))
        val slot = JSONObject().put("activeBinding", JSONObject().put("account", link).put("revision", 1).put("transactionId", "fixture"))
        val state = JSONObject().put("roster", JSONObject().put("profiles", JSONObject().put(profile, user)))
            .put("nativeSync", JSONObject().put("accountSlots", JSONObject().put(profile, slot)))
        return requireNotNull(RecommendationOwner.capture(account, epoch, profile,
            ContinueWatchingOwner(profile, "scope", "account.$account", true, 1), state) { active })
    }

    private fun raw(id: String = "tt1234567", type: String = "series", vararg genres: String): JSONObject {
        val links = JSONArray()
        for (genre in genres) links.put(JSONObject().put("category", "Genres").put("name", genre))
        return JSONObject().put("id", id).put("type", type).put("name", "Winter sky")
            .put("releaseInfo", "2024").put("votes", 1000).put("status", "Ended")
            .put("links", links.put(JSONObject().put("category", "imdb").put("name", "7.5")))
    }

    private fun board(vararg titles: JSONObject, discover: Boolean = false): Catalog {
        val page = JSONObject().put("request", JSONObject().put("base", "https://example.invalid/manifest.json")
            .put("path", JSONObject().put("id", "popular").put("type", titles.first().getString("type"))))
            .put("content", JSONObject().put("type", "Ready").put("content", JSONArray(titles.toList())))
        val json = JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page))).toString()
        return (if (discover) EngineState.parseDiscoverCatalogs(json) else EngineState.parseCatalogs(json))
            .single().copy(title = "Popular")
    }

    private fun query(taste: DiscoverTaste) = DiscoverQuery(refinement = DiscoverRefinement(taste = taste))
    private val complete = DiscoverShortcut.FINISHED.query
    private val acclaimed = query(DiscoverTaste(acclaimed = true))
    private val shelf = SavedDiscoverDraw("Finished shows", complete, home = true)

    @Test fun localShortcutsAreEditableExactAndNeverInterpretUnknownFields() {
        val item = board(raw("tt1234567", "series", "Science Fiction", "Anime", "Anthology"), discover = true).items.single()
        val every = DiscoverTaste(kind = MediaType.SERIES, mood = DiscoverMood.IMAGINATIVE, acclaimed = true,
            anime = GenreFilterState.INCLUDE, anthology = GenreFilterState.INCLUDE,
            likes = setOf(ForYouGenre.SCIFI), dislikes = setOf(ForYouGenre.DRAMA))
        assertTrue(query(every).matches(item, clock))
        assertFalse(query(every.copy(kind = MediaType.MOVIE)).matches(item, clock))
        assertFalse(query(every.copy(anime = GenreFilterState.EXCLUDE)).matches(item, clock))
        assertFalse(query(every.copy(anthology = GenreFilterState.EXCLUDE)).matches(item, clock))
        assertTrue(complete.matches(item, clock))
        assertFalse(complete.matches(board(raw().put("status", "Canceled"), discover = true).items.single(), clock))
        assertFalse(complete.matches(board(raw().put("status", JSONObject.NULL), discover = true).items.single(), clock))
        for (genre in listOf("Animation", "Anime-inspired", "Anti-anthology", "Dramatic")) {
            val near = board(raw("tt1234567", "series", genre).put("description", "Anime anthology"), discover = true).items.single()
            assertFalse(query(DiscoverTaste(anime = GenreFilterState.INCLUDE)).matches(near, clock))
            assertFalse(query(DiscoverTaste(anthology = GenreFilterState.INCLUDE)).matches(near, clock))
            assertFalse(query(DiscoverTaste(mood = DiscoverMood.HEARTFELT)).matches(near, clock))
        }
        val noTags = board(raw(), discover = true).items.single()
        assertFalse(query(DiscoverTaste(anime = GenreFilterState.EXCLUDE)).matches(noTags, clock))
        assertFalse(query(DiscoverTaste(dislikes = setOf(ForYouGenre.HORROR))).matches(noTags, clock))
        for (invalid in listOf(raw().put("votes", 999), raw().put("votes", JSONObject.NULL),
            raw().put("imdbRating", "6.0"), raw().put("links", JSONArray()), raw().put("votes", "1e3"))) {
            assertFalse(acclaimed.matches(board(invalid, discover = true).items.single(), clock))
        }
        assertFalse(DiscoverTaste(likes = setOf(ForYouGenre.ACTION), dislikes = setOf(ForYouGenre.ACTION)).valid)
        assertFalse(DiscoverTaste(kind = MediaType.TV).valid)
        assertEquals(DiscoverTaste(), DiscoverTaste().cycle(ForYouGenre.ACTION).cycle(ForYouGenre.ACTION).cycle(ForYouGenre.ACTION))
        assertEquals(DiscoverReason.ACCLAIM, acclaimed.reason(item, clock))
        assertNull(acclaimed.reason(board(raw().put("votes", JSONObject.NULL), discover = true).items.single(), clock))
    }

    @Test fun interestsUseOnlySelectedGenresAndExactErasWithoutFillingYearGaps() {
        val interests = ForYouInterests(genres = listOf("drama", "unknown"), eras = listOf("classics", "recent"), decided = true)
        val taste = DiscoverTaste.from(interests)
        assertEquals(setOf(ForYouGenre.DRAMA), taste.likes)
        assertEquals(setOf(ForYouEra.CLASSICS, ForYouEra.RECENT), taste.eras)
        val query = query(taste)
        fun match(year: String?) = query.matches(board(raw("tt1234567", "series", "Drama").put("releaseInfo", year),
            discover = true).items.single(), clock)
        assertTrue(match("1979"))
        assertTrue(match("2022"))
        assertFalse(match("2021"))
        assertFalse(match("1985"))
        assertFalse(match("premiered in 1975"))
        assertFalse(match(null))
        assertFalse(query.matches(board(raw("tt1234567", "series", "Drama").put("year", 2008), discover = true).items.single(), clock))
    }

    @Test fun admittedDiscoverCardReusesTheSameParsedEvidence() {
        val item = board(raw(), discover = true).items.single()
        assertNotNull(item.discoverFacts)
        assertSame(item.discoverFacts, item.groupPreview?.shelfFacts)
        val home = board(raw()).items.single()
        assertNull(home.discoverFacts)
        assertEquals(item.discoverFacts, home.groupPreview?.shelfFacts)
    }

    @Test fun explicitYearsAlsoWorkWithoutADisplayRangeAndRejectContradictions() {
        fun title(year: String, label: String? = null) = board(
            raw().put("year", year).put("releaseInfo", label), discover = true).items.single()
        val recent = query(DiscoverTaste(eras = setOf(ForYouEra.RECENT)))
        assertTrue(recent.matches(title("2024"), clock))
        assertFalse(recent.matches(title("2024", "2023"), clock))
        assertFalse(recent.matches(title("2024", "almost 2024"), clock))
        assertFalse(recent.matches(title("2024 junk"), clock))
    }

    @Test fun savedRowsKeepExistingPresetsAndMoveAmongVisibleShelvesForOneViewerOnly() {
        val disk = mutableMapOf<String, String>()
        val saved = DiscoverDraws(disk::get) { key, value -> if (value == null) disk.remove(key) else disk[key] = value }
        val who = viewer()
        val older = SavedDiscoverDraw("Older filter", DiscoverQuery(AdvancedDiscoverFilters(minYear = 2000)))
        assertFalse(older.encode().has("home"))
        assertFalse(older.encode().has("taste"))
        assertEquals(older, SavedDiscoverDraw.decode(older.encode()))
        val extra = SavedDiscoverDraw("Friday", query(DiscoverTaste(mood = DiscoverMood.TENSE, acclaimed = true,
            likes = setOf(ForYouGenre.MYSTERY), dislikes = setOf(ForYouGenre.HORROR), eras = setOf(ForYouEra.RECENT),
            anime = GenreFilterState.EXCLUDE, anthology = GenreFilterState.INCLUDE)), home = true)
        assertTrue(saved.save(who, emptyList(), shelf))
        assertTrue(saved.save(who, saved.read(who), older))
        assertTrue(saved.save(who, saved.read(who), extra))
        val before = listOf(extra, older, shelf)
        assertEquals(before, saved.read(who))
        val revision = saved.revision.value
        assertFalse(saved.move(who, before, extra, -1))
        assertTrue(saved.move(who, before, extra, 1))
        assertTrue(saved.revision.value > revision)
        assertFalse(saved.setHome(who, before, extra, false))
        assertEquals(listOf(shelf, older, extra), saved.read(who))
        assertTrue(saved.setHome(who, saved.read(who), shelf, false))
        assertFalse(saved.read(who).first().home)
        assertTrue(saved.setHome(who, saved.read(who), older, true))
        assertTrue(saved.remove(who, saved.read(who), extra))
        assertFalse(saved.save(who, saved.read(who), shelf.copy(name = "a ".repeat(25).trim())))
        assertFalse(saved.save(who, saved.read(who), shelf.copy(name = "fInished Shows")))
        for (other in listOf(viewer("another"), viewer(account = "other"), viewer(epoch = 2))) {
            assertTrue(saved.read(other).isEmpty())
        }
        val expected = saved.read(who)
        active = false
        assertFalse(saved.setHome(who, expected, expected.first(), true))
        assertTrue(saved.read(who).isEmpty())
        assertFalse(disk.toString().contains("tt1234567"))
        assertFalse(disk.toString().contains("viewer"))
        for (bad in listOf(extra.encode().put("home", "true"),
            extra.encode().apply { getJSONObject("taste").put("mood", "unknown") })) {
            assertTrue(runCatching { SavedDiscoverDraw.decode(bad) }.isFailure)
        }
    }

    @Test fun shelvesReprojectPagesWithoutChangingOrderSourceActionsOrFocusKeys() {
        val viewer = viewer()
        val snapshot = memory.snapshot(viewer)!!
        val first = board(raw(), raw("tt1234568").put("status", "Running")).copy(pageGeneration = UUID.randomUUID())
        val original = HomeRowItem.CatalogRow(first)
        val presets = listOf(shelf, SavedDiscoverDraw("Great ratings", acclaimed, home = true))
        var live = true
        fun project(rows: List<HomeRowItem>, selected: List<SavedDiscoverDraw> = presets) =
            projectDiscoverShelves(rows, selected, snapshot, "GB", { clock }, { true }, { live }) { row, item ->
                row.items.any { it === item }
            }
        val rows = project(listOf(original))
        assertEquals(listOf("Finished shows", "Great ratings", "Popular"), rows.map { (it as HomeRowItem.CatalogRow).catalog.title })
        assertSame(original, rows.last())
        assertEquals(2, homePagingIndex(rows))
        val row = rows.first() as HomeRowItem.CatalogRow
        assertSame(first.items.first(), row.catalog.items.single())
        assertFalse(row.catalog.hasNextPage)
        assertNull(row.catalog.engineIndex)
        assertNull(row.catalog.pageGeneration)
        assertSame(first, row.releases!!.source(row.catalog.items.single()))
        assertEquals(viewer.native, row.releases.discoveryOwner)
        assertFalse(row.releases.accepts(row.catalog.items.single().copy()))
        val refreshed = HomeRowItem.CatalogRow(board(raw("tt7654321"), raw(), raw("tt1234568")))
        val later = project(listOf(refreshed), presets.reversed())
        assertEquals(homeRowKey(row), homeRowKey(later[1]))
        assertFalse(homeRowKey(row).contains("Finished shows"))
        assertEquals(listOf("tt7654321", "tt1234567", "tt1234568"),
            (later[1] as HomeRowItem.CatalogRow).catalog.items.map { it.id })
        assertSame(refreshed, project(listOf(refreshed), emptyList()).single())
        live = false
        assertFalse(row.releases.accepts(first.items.first()))
        assertSame(original, project(listOf(original)).single())
    }

    @Test fun blockedUncertainPrivateAndHiddenRowsNeverBecomeNewDiscoveries() {
        val who = viewer()
        val page = board(raw())
        val hidden = board(raw("tt1234568")).items.single()
        memory.hide(memory.snapshot(who)!!, hidden)
        val snapshot = memory.snapshot(who)!!
        fun project(catalog: Catalog, visible: Boolean = true): List<HomeRowItem> = projectDiscoverShelves(
            listOf(HomeRowItem.CatalogRow(catalog)), listOf(shelf), snapshot, "GB", { clock }, { visible }, { true }
        ) { _, _ -> true }
        assertEquals(1, project(page, visible = false).size)
        for (row in listOf(page.copy(readOnly = true), page.copy(title = "My Watchlist"), page.copy(engineIndex = null),
            page.copy(items = listOf(hidden)), page.copy(items = listOf(page.items.first().copy(serverTitleOnly = true))),
            board(raw("private-token")), board(raw().put("adult", true)), board(raw().put("hidden", true)),
            board(raw().put("private", true)), board(raw().put("isLive", true)), board(raw().put("spoiler", true)),
            board(raw().put("blockedRegions", JSONArray().put("GB"))), board(raw(), raw().put("status", "Returning")),
            board(raw(), raw("imdb:tt1234567").put("adult", true)))) assertEquals(1, project(row).size)
        val allowed = project(page).first() as HomeRowItem.CatalogRow
        active = false
        assertFalse(allowed.releases!!.accepts(page.items.single()))
        assertEquals(1, project(page).size)
    }

    @Test fun sharePreviewIsExplicitAndContainsOnlyCanonicalTypedImdbIds() {
        val who = viewer()
        val title = board(raw(), discover = true).items.single()
        val shown = listOf(title, title.copy(id = "tt1234568", serverTitleOnly = true),
            title.copy(id = "tt7654321", watched = true), title.copy(id = "tt0000000"),
            title.copy(id = "tt1234567?token=private"), title.copy(id = "tmdb:12345"),
            title.copy(id = "tt1234567:2:1"), title.copy(id = "tt12345678901"),
            board(raw("tt2222222").put("private", true), discover = true).items.single())
        val draw = DiscoverDraw(shown, complete, memory.snapshot(who)!!, { clock }, "GB") { active }
        assertEquals("series:tt1234567", draw.sharePreview())
        assertFalse(draw.sharePreview().contains(title.name))
        active = false
        assertEquals("", draw.sharePreview())
    }

    @Test fun localFiltersLeaveTheSelectedProviderAndManualPaginationAlone() {
        val page = DiscoverPaginationState()
        val chips = listOf(DiscoverCatalogOption("Chosen", true, "opaque-selection"))
        val token = page.begin(1)
        val first = board(raw().put("status", "Running"), discover = true).items.single()
        val last = board(raw("tt7654321"), discover = true).items.single()
        val source = DiscoverResult(listOf(first, last), DiscoverFilters(catalogs = chips, hasNextPage = true, pageGeneration = UUID.randomUUID()))
        val result = page.settle(token, source)!!
        assertSame(source, result)
        assertEquals(listOf(last), result.items.filter { complete.matches(it, clock) })
        assertSame(chips, result.filters.catalogs)
        assertTrue(result.filters.hasNextPage)
        page.reset()
        assertNull(page.settle(token, source))
    }

    private fun projected(catalog: Catalog): List<HomeRowItem> = projectDiscoverShelves(
        listOf(HomeRowItem.CatalogRow(catalog)), listOf(shelf), memory.snapshot(viewer())!!,
        "GB", { clock }, { true }, { true }
    ) { _, _ -> true }

    @Test fun configuredAndPrivateManifestCoordinatesCannotGeneratePublicRows() {
        val public = board(raw())
        assertEquals(2, projected(public).size)
        for (source in listOf("https://example.invalid/manifest.json?key=x", "https://example.invalid/user-a/manifest.json",
            "https://example.invalid/manifest.json#config", "https://127.0.0.1/manifest.json",
            "http://example.invalid/manifest.json", "https://server.local/manifest.json", "https://server.home.arpa/manifest.json",
            "https://example.invalid/%2Fmanifest.json")) {
            assertEquals(source, 1, projected(public.copy(id = "$source|series|popular")).size)
        }
    }

    @Test fun homeCatalogueLimitsStayWithTheExactRowAndKeepTheOriginalBoardCard() {
        val row = board(raw())
        val page = JSONObject().put("request", JSONObject().put("base", "https://example.invalid/manifest.json")
            .put("path", JSONObject().put("id", "popular").put("type", "series")))
            .put("content", JSONObject().put("type", "Ready").put("content", JSONArray().put(raw())))
        val json = JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page))).toString()
        fun source() = JSONObject().put("id", "popular").put("type", "series")
        fun home(limits: JSONObject): Catalog = EngineState.parseHomeCatalogs(json,
            mapOf(row.id to GroupPreview.from(limits)), mapOf(row.id to row.title)).single()
        assertEquals(2, projected(home(source())).size)
        assertEquals(2, projected(home(source().put("blockedRegions", JSONArray().put("DE")))).size)
        for (record in listOf(source().put("private", true), source().put("spoiler", true),
            source().put("blockedRegions", JSONArray().put("GB")))) {
            val board = home(record)
            assertEquals("tt1234567", board.items.single().id)
            assertEquals(1, projected(board).size)
        }
    }

    @Test fun decodedDiscoveryLabelsCannotBypassFiltersOrChangeTheOriginalCard() {
        val neutral = board(raw().put("name", "Tea &amp; Co"))
        val shelf = (projected(neutral).first() as HomeRowItem.CatalogRow).catalog
        assertSame(neutral.items.single(), shelf.items.single())
        assertEquals("Tea &amp; Co", shelf.items.single().name)
        assertEquals(1, projected(neutral.copy(title = "My Watchl&#105;st")).size)
        for (sample in listOf(raw().put("name", "Ad&#117;lts only"), raw().put("name", "key&amp;#61;example"),
            raw().put("genres", JSONArray().put("Ad&#117;lt")), raw().put("keyword", "Ad&#117;lt"),
            raw().put("behaviourHints", JSONObject().put("isHidden", true)),
            raw().put("behaviour_hints", JSONObject().put("keywords", JSONArray().put("Ad&#117;lt"))))) {
            assertEquals(1, projected(board(sample)).size)
            val draw = DiscoverDraw(board(sample, discover = true).items, complete,
                memory.snapshot(viewer())!!, { clock }, "GB") { true }
            assertEquals("", draw.sharePreview())
            assertTrue(draw.tasteResults().isEmpty())
        }
    }

    @Test fun selectedGenreAndCatalogueBothNeedPublicEvidence() {
        val row = board(raw())
        fun permitted(genre: String?) = com.vortx.android.home.publicDiscoverCatalogue(row.id, row.title, row.type, genre)
        assertTrue(permitted("Comedy"))
        assertFalse(permitted("My Watchlist"))
        assertFalse(permitted("My Watchl&#105;st"))
        assertFalse(permitted("Adult"))
        assertFalse(permitted("https://example.invalid/private"))
    }

    @Test fun hiddenTvdbTitleBlocksEveryMatchingTypedAlias() {
        val who = viewer()
        val title = board(raw("tvdb:series:12")).items.single()
        memory.hide(memory.snapshot(who)!!, title)
        for (alias in listOf("tvdb:12", "tvdb:series:12", "tvdb:tv:12", "tvdb:show:12")) {
            assertEquals(alias, 1, projected(board(raw(alias))).size)
        }
    }

    @Test fun unsafeMetadataVetoesBothShelvesAndSharing() {
        fun nested(category: String, label: String): JSONObject = raw().apply {
            getJSONArray("links").put(JSONObject().put("category", category).put("name", label))
        }
        for (sample in listOf(raw().put("keywords", JSONArray().put("hentai")), raw().put("keyword", "xxx"),
            nested("keywords", "adult"), nested("genre", "nsfw"), raw().put("keywords", JSONArray().put("https://example.invalid/")),
            nested("keyword", "pornography"), raw().put("behaviorHints", JSONObject().put("genres", JSONArray().put("Hentai"))),
            raw().put("behaviorHints", JSONObject().put("keywords", JSONArray().put("adult"))))) {
            assertEquals(1, projected(board(sample)).size)
            val draw = DiscoverDraw(board(sample, discover = true).items, complete,
                memory.snapshot(viewer())!!, { clock }, "GB") { true }
            assertEquals("", draw.sharePreview())
        }
    }

    @Test fun catalogueRestrictionsAreNeverLostOnTheWayToReview() {
        val title = board(raw(), discover = true).items.single()
        val neutral = JSONObject().put("id", "popular").put("type", "series")
        fun review(row: JSONObject): String {
            val card = title.copy(groupPreview = title.groupPreview!!.withinCatalogue(GroupPreview.from(row)))
            return DiscoverDraw(listOf(card), complete, memory.snapshot(viewer())!!, { clock }, "GB") { true }.sharePreview()
        }
        assertEquals("series:tt1234567", review(neutral))
        assertEquals("", review(JSONObject(neutral.toString()).put("spoiler", true)))
        assertEquals("", review(JSONObject(neutral.toString()).put("keyword", "adult")))
    }

    @Test fun everyGenreOrKeywordObjectRetainsItsOwnRestrictions() {
        val flag = JSONObject().put("name", "Comedy").put("category", "Genres")
        val records = listOf("spoiler" to true, "isPrivate" to true, "visible" to false, "blockedRegions" to JSONArray().put("GB"))
        for ((field, value) in records) {
            val tag = JSONObject(flag.toString()).put(field, value)
            for (sample in listOf(raw().apply { getJSONArray("links").put(tag) }, raw().put("keywords", JSONArray().put(tag)))) {
                assertEquals(field, 1, projected(board(sample)).size)
                val draw = DiscoverDraw(board(sample, discover = true).items, complete,
                    memory.snapshot(viewer())!!, { clock }, "GB") { true }
                assertEquals("", draw.sharePreview())
            }
        }
    }

    @Test fun tasteRejectsUnsafeTitlesEvenWhenTheirOtherEvidenceMatches() {
        for (sample in listOf(raw("tt1234567", "series", "nsfw"), raw().put("genre", "Hentai"),
            raw().put("name", "Adults only"), raw().put("spoiler", true))) {
            val title = board(sample, discover = true).items.single()
            assertFalse(complete.matches(title, clock))
            assertNull(complete.reason(title, clock))
        }
    }

    @Test fun literalKeywordMetadataCanSatisfyAndVetoIncludingAcrossPages() {
        fun entry(keyword: String) = raw().put("keywords", JSONArray().put(keyword))
        val source = board(entry("Anthology"), discover = true).items.single()
        assertTrue(DiscoverRefinement(all = "anthology").matches(source, clock))
        assertFalse(DiscoverRefinement(exclude = "anthology").matches(source, clock))
        assertTrue(query(DiscoverTaste(anthology = GenreFilterState.INCLUDE)).matches(source, clock))
        val conflict = board(entry("Anthology"), entry("Drama"), discover = true).items.single()
        assertFalse(query(DiscoverTaste(anthology = GenreFilterState.INCLUDE)).matches(conflict, clock))
    }

    @Test fun tasteGridKeepsEligiblePageOrderWithoutReviewCapOrHiddenAliases() {
        val who = viewer()
        val title = board(raw(), discover = true).items.single()
        val titles = List(27) { title.copy(id = "tt${it + 1000000}") }
        memory.hide(memory.snapshot(who)!!, titles[2].copy(id = "imdb:" + titles[2].id))
        val denied = board(raw("tt6543210").put("blockedRegions", JSONArray().put("GB")), discover = true).items.single()
        val draw = DiscoverDraw(titles + denied, complete, memory.snapshot(who)!!, { clock }, "GB") { active }
        val grid = draw.tasteResults()
        assertEquals(titles - titles[2], grid)
        assertSame(titles.last(), grid.last())
        assertEquals(20, draw.publicMatches().size)
        active = false
        assertTrue(draw.tasteResults().isEmpty())
    }

    @Test fun publicRowsWaitForTheReleaseOrAnExplicitFutureRequest() {
        val audience = memory.snapshot(viewer())!!
        fun visible(sample: JSONObject, query: DiscoverQuery, now: Clock = clock): Boolean {
            val page = board(sample)
            val rows = projectDiscoverShelves(listOf(HomeRowItem.CatalogRow(page)), listOf(shelf.copy(query = query)),
                audience, "GB", { now }, { true }, { true }) { _, _ -> true }
            val preview = DiscoverDraw(board(sample, discover = true).items, query, audience, { now }, "GB") { true }
            assertEquals(rows.size == 2, preview.sharePreview().isNotEmpty())
            return rows.size == 2
        }
        val movie = raw("tt1234567", "movie").put("releaseInfo", "2026")
        val announced = DiscoverQuery(refinement = DiscoverRefinement(stage = DiscoverStage.ANNOUNCED))
        val upcoming = DiscoverQuery(filters = AdvancedDiscoverFilters(upcomingOnly = true))
        assertFalse(visible(movie.put("status", "Announced"), acclaimed))
        assertTrue(visible(movie, announced))
        movie.remove("status")
        movie.put("released", "2026-09-01T00:03:00Z")
        assertTrue(acclaimed.matches(board(movie, discover = true).items.single(), clock))
        assertFalse(visible(movie, acclaimed))
        assertTrue(visible(movie, upcoming))
        assertTrue(visible(movie, acclaimed, Clock.offset(clock, java.time.Duration.ofMinutes(3))))
        assertFalse(visible(raw().put("releaseInfo", "2027"), complete))
        assertFalse(visible(raw().put("status", "Planned"), acclaimed))
        assertTrue(visible(raw().put("status", "Planned"), DiscoverQuery(refinement = DiscoverRefinement(status = DiscoverStatus.PLANNED))))
    }

    @Test fun shareListIsBoundedToTheSameFirstTwentyTitlesAsItsReview() {
        val source = board(raw(), discover = true).items.single()
        val shown = List(20) { source.copy(id = "tmdb:${it + 1}") } + source
        assertEquals("", DiscoverDraw(shown, complete, memory.snapshot(viewer())!!, { clock }, "GB") { true }.sharePreview())
    }
}
