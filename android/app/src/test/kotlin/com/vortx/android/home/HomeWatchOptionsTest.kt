package com.vortx.android.home

import com.vortx.android.model.Catalog
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.collectionsHubSlot
import com.vortx.android.ui.homeRowsWithFolders
import com.vortx.android.ui.homeRowsWithHub
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class HomeWatchOptionsTest {
    private val labels = HomeWatchLabels("Movies", "Series", "Other", "Recently watched")
    private val movie = MetaItem("shared", MediaType.MOVIE, "Film")
    private val episode = MetaItem("shared", MediaType.SERIES, "Show", watched = true)
    private val unknown = MetaItem("other", MediaType.MOVIE, "Other", watched = true)
    private val source = Catalog("addon|movie|popular", "Popular", listOf(movie, unknown), type = "movie")
    private val hide = HomeWatchOptions(watched = HomeWatchedVisibility.HIDE)
    private fun record(id: String, at: Long, type: String = "movie", video: String = id) =
        JSONObject().put("type", type).put("metaId", id).put("videoId", video).put("watched", true)
            .put("name", "Title $at").put("updatedAt", at).put("offsetMs", 0).put("durationMs", 100)
    private fun playback(vararg records: JSONObject, active: List<JSONObject> = emptyList()) =
        JSONObject().put("history", JSONArray(records.toList())).put("continueWatching", JSONArray(active))
    private val evidence = HomeWatchHistory.from(playback(record("shared", 3),
        record("shared", 4, "series", "shared:1:4")))

    @Test fun genreAndWatchShareSettingsWithoutLosingTheFilteredCursor() {
        val row = HomeLayout.rowKey(source.id)
        val option = HomeLayout.genreKey(row, "demo", "Drama")
        val saved = HomeLayout(watch = hide).selectGenre(row, option)
        val layout = HomeLayout.decode(saved.encode())
        assertEquals(saved, layout)
        assertEquals(option, layout.genres[row])
        val filtered = source.copy(items = listOf(movie), hasNextPage = true, pageGeneration = UUID.randomUUID())
        val shown = layout.applyHomeLayout(listOf(source), mapOf(row to filtered))
        val hidden = layout.watch.project(shown, evidence, labels).rows.single()
        assertTrue(hidden.items.isEmpty())
        assertEquals(CatalogPagePrompt.CONTINUE, hidden.pagePrompt)
        assertEquals(filtered.pageGeneration, hidden.pageGeneration)
        val dim = layout.watch.copy(watched = HomeWatchedVisibility.DIM).project(shown, evidence, labels)
        assertEquals(listOf(movie), dim.rows.single().items)
        assertTrue(dim.dimmed(dim.rows.single(), movie))
        assertEquals(hide, saved.selectGenre(row, null).watch)
    }

    @Test fun legacyLayoutAndInvalidOptionsKeepFoldersAndDefaults() {
        val initial = HomeLayout().togglePin(HomeLayout.rowKey(source.id))
        val raw = JSONObject(initial.encode())
        assertFalse(raw.has("watch"))
        assertSame(source, initial.watch.project(listOf(source), evidence, labels).rows.single())
        val options = hide.copy(split = true, recent = true)
        assertEquals(initial.copy(watch = options), HomeLayout.decode(initial.copy(watch = options).encode()))
        raw.put("watch", JSONObject().put("watched", "unrecognised").put("split", "true").put("recent", 1))
        assertEquals(initial, HomeLayout.decode(raw.toString()))
    }

    @Test fun readsNeverWriteAndRapidProfileReplacementCannotInheritOrChangeOptions() {
        val values = mutableMapOf<String, String?>()
        val first = HomeLayoutStore.Owner("account", "profile", Any(), Any())
        var current: HomeLayoutStore.Owner? = first
        var writes = 0
        val store = HomeLayoutStore({ current }, values::get) { key, value -> writes++; values[key] = value }
        val access = HomeLayoutAccess(store, first, store.revision.value)
        assertTrue(access.save(access.layout.copy(watch = hide)))
        repeat(100) { assertEquals(hide, store.read(first).watch) }
        assertEquals(1, writes)
        current = null
        assertEquals(HomeWatchOptions(), store.read(first).watch)
        current = first.copy(profile = "other")
        assertEquals(HomeWatchOptions(), store.read(current).watch)
        current = first.copy(access = Any())
        assertFalse(access.save(HomeLayout()))
        assertEquals(hide, store.read(current).watch)
        assertTrue(store.save(current, HomeLayout()))
        assertNull(values[first.key])
    }

    @Test fun dimOnlyMarksEligibleCardsWithoutSubstitutingActionOrPagingObjects() {
        val dim = hide.copy(watched = HomeWatchedVisibility.DIM)
        val result = dim.project(listOf(source), evidence, labels)
        assertSame(source, result.rows.single())
        assertTrue(result.dimmed(source, movie))
        assertFalse(result.dimmed(source, unknown))
        assertFalse(result.dimmed(source, episode))
        assertFalse(result.dimmed(source, movie.copy(progress = 0.2f)))
        assertFalse(result.dimmed(source, movie.copy(resumeSeconds = 4.0)))
        assertFalse(result.dimmed(source, movie.copy(preferredEpisode = PreferredEpisode(1, 2, upNext = true))))
        assertFalse(result.dimmed(source, movie.copy(inferredEditorialType = true)))
        assertFalse(movie.watched)
    }

    @Test fun hideOnlyChangesRecommendationsAndOrdinaryCatalogues() {
        val protected = listOf(HomeRail.TRAKT_WATCHLIST, HomeRail.SIMKL_WATCHLIST, HomeRail.MEDIA_SERVERS,
            HomeRail.SMART_COLLECTIONS, HomeRail.UPCOMING_EPISODES, HomeRail.UPCOMING_MOVIES,
            HomeRail.TRAKT_CONTINUE_WATCHING, HomeRail.IMPORTED_LISTS).map {
                source.copy(id = it.catalogId, items = if (it == HomeRail.TRAKT_CONTINUE_WATCHING) listOf(unknown) else source.items)
            } + listOf("live", "series", "unknown").map { source.copy(id = "addon|$it|other", type = it) }
        val eligible = listOf(HomeRail.FOR_YOU, HomeRail.TOP_PICKS, HomeRail.BECAUSE_YOU_WATCHED,
            HomeRail.EDITORIAL_COLLECTIONS).map { source.copy(id = it.catalogId, type = null) } + source
        val rows = hide.project(protected + eligible, evidence, labels).rows
        protected.indices.forEach { assertSame(protected[it], rows[it]) }
        rows.drop(protected.size).forEach { assertSame(unknown, it.items.single()) }
        val continuing = Catalog("continue", "Continue", listOf(movie.copy(progress = 0.4f)), readOnly = true)
        assertEquals(listOf(continuing, source), hide.project(listOf(continuing, source), evidence, labels).rows)
        assertEquals(listOf(source), hide.project(listOf(source), HomeWatchHistory(), labels).rows)
    }

    @Test fun emptyAndUnchangedVisiblePagesKeepAnExplicitCursorIncludingInsideAFolder() {
        val page = source.copy(items = listOf(movie), hasNextPage = true, pageGeneration = UUID.randomUUID(), engineIndex = 7)
        val empty = hide.project(listOf(page), evidence, labels).rows.single()
        assertTrue(empty.items.isEmpty())
        assertEquals(page.pageGeneration, empty.pageGeneration)
        assertEquals(page.engineIndex, empty.engineIndex)
        assertEquals(page.id, empty.id)
        assertEquals(CatalogPagePrompt.CONTINUE, empty.pagePrompt)
        val retry = page.copy(pagePrompt = CatalogPagePrompt.RETRY)
        assertEquals(CatalogPagePrompt.RETRY, hide.project(listOf(retry), evidence, labels).rows.single().pagePrompt)
        val more = page.copy(items = listOf(unknown, movie))
        assertEquals(CatalogPagePrompt.CONTINUE, hide.project(listOf(more), evidence, labels).rows.single().pagePrompt)
        assertTrue(hide.project(listOf(page.copy(hasNextPage = false)), evidence, labels).rows.isEmpty())
        val group = HomeLayout.folderKey("folder")
        val layout = HomeLayout().group(group, "Weekend", listOf(HomeLayout.rowKey(page.id)))
        val rows = homeRowsWithFolders(homeRowsWithHub(listOf(empty), null), layout, group)
        assertSame(empty, (rows.last() as HomeRowItem.CatalogRow).catalog)
    }

    @Test fun splitKeepsExactActionsOrderStatusAndReadOnlyOwnership() {
        val series = episode.copy(preferredEpisode = PreferredEpisode(1, 2, upNext = true), continueWatchingPermit = "p")
        val tv = MetaItem("tv", MediaType.TV, "Station")
        val cw = Catalog("continue", "From service", listOf(series, movie, tv, unknown, movie), readOnly = true)
        val split = HomeWatchOptions(split = true)
        val rows = split.project(listOf(cw, source), evidence, labels).rows
        assertEquals(listOf("From service · Movies", "From service · Series", "From service · Other", "Popular"), rows.map { it.title })
        assertEquals(listOf(movie, unknown), rows[0].items)
        assertSame(series, rows[1].items.single())
        assertSame(tv, rows[2].items.single())
        assertEquals(rows.size, rows.map { it.id }.distinct().size)
        assertTrue(rows.take(3).all { it.readOnly && isHomeContinue(it.id) && !CatalogLayoutPolicy.isAddonCatalog(it) })
        assertEquals(3, collectionsHubSlot(rows, HomeRail.phoneDefaultOrder))
        assertEquals(listOf(source), split.project(listOf(source), evidence, labels).rows)
        val unavailable = cw.copy(items = emptyList(), statusMessage = "Reconnect")
        assertSame(unavailable, split.project(listOf(unavailable), evidence, labels).rows.single())
        assertEquals(1, split.project(listOf(cw.copy(items = listOf(movie))), evidence, labels).rows.size)
    }

    @Test fun recentOnlyUsesConfirmedTypedCompletionsNewestFirstAndRechecksRemovals() {
        val history = HomeWatchHistory.from(playback(
            record("shared", 1), record("shared", 10), record("shared", 13, "series", "shared:2:4"),
            record("partial", 16).put("offsetMs", 20), record("retry", 30),
            record("unknown", 18).removeType(), record("malformed", 17, "unknown"),
            record("ambiguous", 20, "movie", "ambiguous:1:2"), record("removed", 30),
            record("unwatched", 11).put("watched", false), record("noTime", 0),
            record("vortx:internal", 25), record("", 14), record("unsafe", 27).put("name", "https://example.invalid"),
            active = listOf(record("retry", 40), record("same", 40))),
            removedAt = { kind, id -> if (kind == "movie" && id == "removed") 30L else 0L })
        val options = HomeWatchOptions(recent = true)
        val recent = options.project(emptyList(), history, labels).rows.single()
        assertEquals(labels.recent, recent.title)
        assertEquals(listOf(MediaType.SERIES, MediaType.MOVIE), recent.items.map { it.type })
        assertEquals(listOf("Title 13", "Title 10"), recent.items.map { it.name })
        assertEquals("S2 · E4", recent.items.first().caption)
        assertNull(recent.items.first().preferredEpisode)
        assertTrue(recent.items.all { it.resumeSeconds == null && it.progress == null && it.continueWatchingPermit == null })
        assertEquals(listOf(recent), options.project(listOf(recent), history, labels).rows)
        assertTrue(options.project(emptyList(), HomeWatchHistory(), labels).rows.isEmpty())
        assertFalse(CatalogLayoutPolicy.isAddonCatalog(recent))
    }

    @Test fun invalidAddressesForeignUnitsAndFutureEventsAreNotViewingEvidence() {
        val records = playback(
            record("tt1", 100).put("name", "magnet:?xt=synthetic"),
            record("tt2", 100).put("name", "data:text/plain,synthetic"),
            record("magnet:?xt=synthetic", 100),
            record("data:unsafe", 100),
            record("tt3", 99_999_999_999_999L),
            record("tt4", 100, "series", "tt5:1:1"),
            record("tt6", 100).put("offsetMs", 150),
            record("addon:opaque-123", 100).put("name", "Magnet: A Story"))
        val history = HomeWatchHistory.from(records)
        assertEquals(listOf("Magnet: A Story"), history.recent.map { it.name })
        assertEquals(setOf(MediaType.MOVIE to "addon:opaque-123"), history.finished)
        assertEquals(history.finished, HomeWatchHistory.from(records, includeRecent = false).finished)
    }

    @Test fun laterPartialOrClearedHistoryCannotReviveAnOlderCompletedMovie() {
        val history = HomeWatchHistory.from(playback(
            record("shared", 10), record("shared", 14).put("offsetMs", 10),
            record("cleared", 20).put("watched", false), record("cleared", 12),
            record("ambiguous", 19), record("null", 30), record(" padded", 2),
            active = listOf(record("ambiguous", 21).removeType())))
        assertTrue(history.recent.isEmpty())
        assertTrue(history.finished.isEmpty())
    }

    @Test fun hiddenFirstPageCannotExposeADuplicateAndEmptySplitsKeepOnlyStatusOrActions() {
        val first = source.copy(items = listOf(movie))
        val duplicate = source.copy(items = listOf(unknown))
        assertTrue(hide.project(listOf(first, duplicate), evidence, labels).rows.isEmpty())
        val empty = Catalog(HomeRail.CONTINUE_CATALOG_ID, "Continue", emptyList())
        val split = HomeWatchOptions(split = true)
        assertTrue(split.project(listOf(empty), evidence, labels).rows.isEmpty())
        val status = empty.copy(statusMessage = "Sign in")
        assertSame(status, split.project(listOf(status), evidence, labels).rows.single())
        val active = Catalog(HomeRail.TRAKT_CONTINUE_WATCHING.catalogId, "From service", listOf(movie.copy(progress = 0.2f)))
        assertEquals(listOf(active, source), hide.project(listOf(active, source), evidence, labels).rows)
    }

    @Test fun recentIsBoundedAfterRemovingCurrentTitlesWithoutCappingTheWatchedIndex() {
        val history = HomeWatchHistory.from(playback(*Array(25) { record("movie-$it", it + 1L) }))
        val first = movie.copy(id = "movie-24", progress = 0.1f)
        val cw = Catalog("continue", "Continue", listOf(first))
        val oldest = source.copy(items = listOf(movie.copy(id = "movie-0")))
        val result = hide.copy(recent = true).project(listOf(cw, oldest), history, labels).rows
        assertSame(cw, result.first())
        assertEquals(2, result.size)
        assertEquals((23 downTo 4).map { "movie-$it" }, result.last().items.map { it.id })
    }

    @Test fun filtersDoNotRetainMetadataWhenTheRecentRailIsOff() {
        val history = HomeWatchHistory.from(playback(record("shared", 3).put("poster", "https://example.invalid/cover")),
            includeRecent = false)
        assertTrue(history.recent.isEmpty())
        assertEquals(setOf(MediaType.MOVIE to "shared"), history.finished)
        assertEquals(listOf(unknown), hide.project(listOf(source), history, labels).rows.single().items)
    }

    @Test fun largeHistoryKeepsFirstRankedMatchesOnlyAndDoesNotSuppressSeriesByEpisode() {
        val items = List(10_000) { movie.copy(id = "movie-$it") }
        val history = HomeWatchHistory.from(playback(*Array(5_000) { record("movie-${it * 2}", it + 1L) }))
        val filtered = hide.project(listOf(source.copy(items = items)), history, labels).rows.single().items
        assertEquals(items.filterIndexed { index, _ -> index % 2 == 1 }, filtered)
        val series = source.copy(type = "series", items = listOf(episode))
        assertSame(series, hide.project(listOf(series), evidence, labels).rows.single())
    }

    private fun JSONObject.removeType() = apply { remove("type") }
}
