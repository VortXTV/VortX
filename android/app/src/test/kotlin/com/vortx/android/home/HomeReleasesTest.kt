package com.vortx.android.home

import com.vortx.android.engine.EngineState
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.homePagingIndex
import com.vortx.android.ui.homeRowsWithFolders
import com.vortx.android.ui.homeRowsWithHub
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class HomeReleasesTest {
    private val now = Instant.parse("2026-12-28T03:30:00Z")
    private val zone = ZoneId.of("America/New_York")
    private val first = "alpha|movie|latest"
    private val second = "beta|movie|latest"
    private val shows = "alpha|series|latest"
    private val owner = HomeLayoutStore.Owner("one", "profile", Any(), Any())
    private fun title(n: Int, date: String? = "2026-12-27") =
        MetaItem("tt${1000000 + n}", MediaType.MOVIE, "Title $n", previewRelease = date)
    private fun catalog(key: String, vararg items: MetaItem) =
        Catalog(key, "Titles", items.toList(), type = if (key == shows) "series" else "movie",
            hasNextPage = true, pageGeneration = UUID.randomUUID())
    private fun layout(vararg keys: String) = HomeLayout(releaseSources = keys.mapTo(linkedSetOf(), HomeLayout::rowKey))
    private fun access(layout: HomeLayout, syncedHidden: Set<String> = emptySet()): HomeLayoutAccess {
        val store = HomeLayoutStore({ owner }, { layout.encode() }) { _, _ -> }
        return HomeLayoutAccess(store, owner, 0, syncedHidden)
    }
    private fun board(
        rows: List<Catalog>, layout: HomeLayout = layout(first, second, shows), expanded: String? = null,
        access: HomeLayoutAccess = access(layout), at: Instant = now, inZone: ZoneId = zone,
        currentClock: () -> Clock = { Clock.fixed(at, inZone) },
        current: () -> Boolean = { true }, accepts: (Catalog, MetaItem) -> Boolean = { _, _ -> true },
    ) = projectHomeReleases(homeRowsWithFolders(homeRowsWithHub(rows, null), layout, expanded),
        access, currentClock, "Today", "Yesterday", current, accepts)

    @Test fun previewPreservesActualDatesAndNeverPromotesIngestionTimeOrInferredTypes() {
        val json = """{"catalogs":[[{"request":{"base":"alpha","path":{"type":"movie","id":"latest"}},
            "content":{"type":"Ready","content":[
            {"type":"movie","id":"tt1000001","name":"A","releaseInfo":"2024","released":"2026-12-27T20:31:00Z"},
            {"type":"movie","id":"tt1000002","name":"B","releaseInfo":"2026-12-26"},
            {"type":"movie","id":"tt1000003","name":"C","releaseInfo":"2026","lastModified":"2026-12-27"},
            {"type":"movie","id":"tt1000004","name":"D","releaseInfo":"2026-12-27","released":"2026-12-30"},
            {"type":"movie","id":"tt1000005","name":"E","released":20261227,"releaseInfo":"2026-12-27"},
            {"id":"tt1000006","name":"F","released":"2026-12-27"},
            {"type":"channel","id":"tt1000007","name":"G","released":"2026-12-27"}
        ]}}]]}"""
        val rows = EngineState.parseCatalogs(json)
        assertEquals("2024", rows.single().items.first().year)
        assertEquals(listOf("A", "B"), board(rows).days.flatMap { it.catalog.items }.map { it.name })
    }

    @Test fun completeReleaseDateBeatsAPlaceholderYearWhileExplicitDatesRemainAuthoritative() {
        val json = """{"catalogs":[[{"request":{"base":"alpha","path":{"type":"movie","id":"latest"}},
            "content":{"type":"Ready","content":[
            {"type":"movie","id":"tt1000001","name":"A","released":"2026","releaseDate":"2026-12-27"},
            {"type":"movie","id":"tt1000002","name":"B","releaseDate":"2026-12-28T03:00:00Z"},
            {"type":"movie","id":"tt1000003","name":"C","released":"2026-12-30","releaseDate":"2026-12-27"},
            {"type":"movie","id":"tt1000004","name":"D","released":"2026","releaseDate":"2026-12-30","releaseInfo":"2026-12-27"},
            {"type":"movie","id":"tt1000005","name":"E","released":"2026","releaseInfo":"2026-12-26"},
            {"type":"movie","id":"tt1000006","name":"F","released":"2026","releaseDate":"2026","added":"2026-12-27"},
            {"type":"movie","id":"tt1000007","name":"G","released":2026,"releaseDate":"2026-12-26"}
        ]}}]]}"""
        assertEquals(listOf("B", "A", "E", "G"), board(EngineState.parseCatalogs(json)).days.flatMap { it.catalog.items }.map { it.name })
    }

    @Test fun releaseEditsRevokeReleaseActionsWithoutRestartingThePublishedCatalogueVisit() {
        val store = HomeLayoutStore({ owner }, { null }) { _, _ -> }
        val mount = Any()
        fun session() = HomeLayoutAccess(store, owner, store.revision.value, mounted = mount)
        val initial = session()
        val catalog = catalog(first, title(1))
        val change = initial.prepare(initial.layout.togglePin(HomeLayout.rowKey(first)))
        val revision = store.revision.value
        assertTrue(initial.save(layout(first)))
        assertEquals(revision, store.revision.value)
        assertTrue(initial.admits(mount, owner.profile))
        assertFalse(change())
        assertFalse(initial.save(HomeLayout()))
        val oldPin = initial.layout.togglePin(HomeLayout.rowKey(first))
        assertFalse(initial.save(oldPin))
        assertFalse(initial.prepare(oldPin)())
        assertFalse(initial.isReleaseCurrent())
        val selected = initial.forReleases()
        assertTrue(selected.isReleaseCurrent())
        assertTrue(selected.admits(mount, owner.profile))
        assertFalse(selected.admits(Any(), owner.profile))
        assertEquals(layout(first), selected.layout)
        val day = board(listOf(catalog), access = selected).days.single()
        assertTrue(day.accepts(catalog.items.first()))
        assertTrue(selected.save(HomeLayout()))
        assertTrue(selected.isSnapshotCurrent())
        assertFalse(day.accepts(catalog.items.first()))
        assertTrue(session().save(layout(first)))
        assertFalse(day.accepts(catalog.items.first()))
        assertEquals(revision, store.revision.value)
        assertFalse(selected.prepare(selected.layout.togglePin(HomeLayout.rowKey(first)))())
        val next = session()
        assertTrue(next.save(next.layout.toggleHidden(HomeLayout.rowKey(first))))
        assertFalse(initial.isSnapshotCurrent())
        assertFalse(next.isSnapshotCurrent())
        assertFalse(initial.forReleases().isReleaseCurrent())
        assertEquals(revision + 1, store.revision.value)
    }

    @Test fun dateOnlyIsCivilAndTimestampsUseRealOffsetsAndAnExactFutureCutoff() {
        val row = catalog(first, title(1), title(2, "2026-12-26"), title(3, "2026-12-28T04:00:00+01:00"),
            title(4, "2026-12-27T01:00:00Z"), title(5, "2026-12-28T03:30:00.001Z"),
            title(6, "2026-12-28"), title(7, "2026-12-25"), title(8, "2026-12-27T20:00:00"),
            title(9, "2026-12-27stuff"), title(10, "2026"), title(11, null), title(12, "2026-12-27T21:30:00-06:00"))
        val board = board(listOf(row))
        assertEquals(listOf("Today", "Yesterday"), board.days.map { it.catalog.title })
        assertEquals(listOf(listOf(12, 3, 1), listOf(4, 2)), board.days.map { it.catalog.items.map { it.id.takeLast(2).toInt() } })
        assertEquals(Instant.parse("2026-12-28T03:30:00.001Z"), board.nextChange)
        assertEquals("Title 5", board(listOf(row), at = board.nextChange).days.first().catalog.items.first().name)
    }

    @Test fun queuedActionRechecksZoneClockAndExclusiveDeadlineBeforeAnyRefreshRuns() {
        val item = title(1)
        var clock = Clock.fixed(now, zone)
        val rows = listOf(catalog(first, item))
        val board = board(rows, currentClock = { clock })
        val day = board.days.single()
        clock = Clock.fixed(board.nextChange.minusNanos(1), zone)
        assertTrue(day.accepts(item))
        clock = Clock.fixed(board.nextChange, zone)
        assertFalse(day.accepts(item))
        clock = Clock.fixed(now.minusMillis(1), zone)
        assertFalse(day.accepts(item))
        clock = Clock.fixed(now, ZoneId.of("Asia/Tokyo"))
        assertFalse(day.accepts(item))

        clock = Clock.fixed(now, zone)
        val next = board(listOf(catalog(first, item, title(2, "2026-12-28T03:30:01Z"))), currentClock = { clock })
        assertTrue(next.days.single().accepts(item))
        clock = Clock.fixed(now.plusSeconds(1), zone)
        assertFalse(next.days.single().accepts(item))
    }

    @Test fun midnightReclassifiesWhileOpenAcrossDstAndDateLine() {
        val row = catalog(first, title(1, "2026-03-08"), title(2, "2026-03-07"), title(3, "2026-03-09"))
        val current = board(listOf(row), at = Instant.parse("2026-03-08T05:00:00Z"))
        assertEquals(Instant.parse("2026-03-09T04:00:00Z"), current.nextChange)
        assertEquals(listOf("Title 3", "Title 1"), board(listOf(row), at = current.nextChange).days.map { it.catalog.items.single().name })
        assertTrue(board(listOf(catalog(first, title(1, "2026-02-29"))), at = Instant.parse("2026-03-01T12:00:00Z")).days.isEmpty())
        assertEquals("Yesterday", board(listOf(catalog(first, title(1))), inZone = ZoneId.of("Pacific/Kiritimati")).days.single().catalog.title)
        assertEquals(Instant.parse("2026-11-02T05:00:00Z"),
            board(emptyList(), at = Instant.parse("2026-11-01T04:00:00Z")).nextChange)
    }

    @Test fun recentReleasesAdmitNumericTitlesButNeverTheirEpisodeRoutes() {
        val items = listOf("tmdb:47", "tvdb:47:1:3", "tvdb:47:4", "tvdb:0", "tvdb:movie:47",
            "tvdb:tv:47", "tvdb:47", "tvdb:series:47", "kitsu:7:5", "kitsu:7", "mal:0", "anidb:51:7")
            .map { title(1).copy(type = MediaType.SERIES, id = it) }
        val day = board(listOf(catalog(shows, *items.toTypedArray())), layout(shows)).days.single()
        assertEquals(listOf(items[0], items[5], items[9]), day.catalog.items)
    }

    @Test fun exactTypedIdsDedupAfterDateSortWithHomeRankThenCardRankForTies() {
        val older = title(1, "2026-12-26")
        val a = catalog(first, older, title(2), title(3), title(4).copy(id = "tmdb:movie:47"), title(5).copy(id = "opaque"))
        val b = catalog(second, title(1), title(2).copy(name = "Duplicate"), title(4).copy(id = "tmdb:47"),
            title(6).copy(name = "Title 3"), title(7).copy(id = "tt0000000"))
        val series = title(1).copy(type = MediaType.SERIES)
        val day = board(listOf(a, b, catalog(shows, series)), layout(shows, second, first)).days.single()
        assertEquals(listOf(a.items[1], a.items[2], a.items[3], b.items[0], b.items[3], series), day.catalog.items)
        assertSame(b.items.first(), day.catalog.items[3])
        assertSame(b, day.source(b.items.first()))
        assertNull(day.source(b.items.first().copy()))
        assertFalse(day.catalog.hasNextPage)
        assertNull(day.catalog.pageGeneration)
        assertEquals(HomeCatalogPresentation.RAIL, HomeCatalogLayoutPolicy.presentation(day.catalog, HomeCatalogLayout.WALL))
    }

    @Test fun oldLayoutsKeepTheirSelectionsAndNewLayoutOptOutsSurviveRestarts() {
        val old = JSONObject(HomeLayout().togglePin(HomeLayout.rowKey(first)).encode())
        old.remove("automaticReleases")
        old.remove("hideRepeats")
        val previous = HomeLayout.decode(old.toString())
        assertFalse(previous.releasesEnabled)
        assertFalse(previous.hideRepeats)
        assertFalse(previous.resetLayout().releasesEnabled)
        val manual = previous.toggleReleaseSource(HomeLayout.rowKey(first))
        assertFalse(manual.automaticReleases)
        assertTrue(manual.releasesEnabled)
        assertEquals(manual, HomeLayout.decode(manual.encode()))
        val saved = mutableMapOf<String, String?>()
        fun store() = HomeLayoutStore({ owner }, saved::get) { key, raw -> saved[key] = raw }
        val settings = store()
        val fresh = settings.read(owner)
        assertTrue(fresh.automaticReleases && fresh.hideRepeats)
        assertTrue(settings.save(owner, fresh.copy(automaticReleases = false)))
        assertEquals(0L, settings.revision.value)
        assertEquals(1L, settings.releaseRevision.value)
        val off = fresh.copy(automaticReleases = false, hideRepeats = false)
        assertTrue(settings.save(owner, off))
        assertEquals(off, store().read(owner))
    }

    @Test fun onlySelectedVisibleOpenRowsParticipateAndTheFinalPagingBoundaryDoesNotMoveToTheNewRail() {
        val row = catalog(first, title(1))
        val extra = catalog(second, title(2))
        val selection = layout(first)
        val key = HomeLayout.rowKey(first)
        val folder = HomeLayout.folderKey("folder")
        val grouped = selection.group(folder, "Folder", listOf(key))
        val rows = listOf(row, extra)
        val defaults = HomeLayout.decode(null)
        assertEquals(listOf(title(1), title(2)), board(rows, defaults).days.single().catalog.items)
        assertEquals(listOf(title(2)), board(rows, defaults.toggleHidden(key)).days.single().catalog.items)
        assertTrue(board(rows, defaults.copy(automaticReleases = false)).days.isEmpty())
        assertTrue(board(rows, grouped).days.isEmpty())
        assertTrue(board(rows, grouped.toggleHidden(folder), folder).days.isEmpty())
        assertTrue(board(rows, grouped.toggleHidden(key), folder).days.isEmpty())
        assertTrue(board(rows, grouped, folder, access(grouped, setOf(key))).days.isEmpty())
        assertTrue(board(listOf(catalog(first)), selection).days.isEmpty())
        assertTrue(board(rows, selection, current = { false }).days.isEmpty())
        assertTrue(board(rows, selection, accepts = { _, _ -> false }).days.isEmpty())
        val result = board(rows, grouped, folder)
        assertSame(row.items.single(), result.days.single().catalog.items.single())
        assertSame(extra, (result.rows[homePagingIndex(result.rows)] as HomeRowItem.CatalogRow).catalog)
        assertSame(row, result.rows.filterIsInstance<HomeRowItem.CatalogRow>().first { it.catalog.id == first }.catalog)
    }

    @Test fun actionLeaseIsRevokedByViewerVisibilityAndIndividualRowAdmission() {
        var live = true
        var permitted = true
        val row = catalog(first, title(1))
        val access = access(layout(first))
        val day = board(listOf(row), access = access, current = { live }, accepts = { _, _ -> permitted }).days.single()
        assertTrue(day.accepts(row.items.single()))
        assertFalse(day.accepts(row.items.single().copy()))
        permitted = false
        assertFalse(day.accepts(row.items.single()))
        permitted = true
        live = false
        assertFalse(day.accepts(row.items.single()))
        live = true
        assertTrue(access.save(HomeLayout()))
        assertFalse(day.accepts(row.items.single()))
    }

    @Test fun sourceSelectionStaysLocalAcrossResetSignOutWarmLoadAndAccountChanges() {
        val saved = mutableMapOf<String, String>()
        var viewer: HomeLayoutStore.Owner? = owner
        fun store() = HomeLayoutStore({ viewer }, saved::get) { key, value -> if (value == null) saved.remove(key) else saved[key] = value }
        val store = store()
        val selected = layout(first)
        assertTrue(store.save(owner, selected.copy(watch = HomeWatchOptions(recent = true))))
        val initial = HomeLayoutAccess(store, owner, store.revision.value)
        assertEquals(selected, initial.layout.resetLayout())
        assertFalse(saved.values.single().contains(first))
        viewer = null
        assertFalse(initial.save(HomeLayout()))
        assertTrue(store.read(owner).releaseSources.isEmpty())
        for (candidate in listOf(owner.copy(account = "two"), owner.copy(profile = "two"))) {
            viewer = candidate
            assertTrue(store.read(candidate).releaseSources.isEmpty())
        }
        val returned = owner.copy(mount = Any(), access = Any())
        viewer = returned
        assertFalse(initial.isSnapshotCurrent())
        assertEquals(selected.releaseSources, store().read(returned).releaseSources)
        val malformed = JSONObject(initial.layout.encode()).put("releaseSources", JSONArray(listOf("private"))).toString()
        assertEquals(HomeWatchOptions(recent = true), HomeLayout.decode(malformed).watch)
        assertTrue(HomeLayout.decode(malformed).releaseSources.isEmpty())
        assertTrue(HomeLayout.decode(HomeLayout().encode()).releaseSources.isEmpty())
        store.forget(returned.account, returned.profile)
        assertTrue(store().read(returned).releaseSources.isEmpty())
    }

    @Test fun noPrivateOrClientRowsAndNoHistoryResurrection() {
        for (id in listOf("continue", HOME_RECENT_ID, HomeRail.UPCOMING_MOVIES.catalogId,
            HomeRail.MEDIA_SERVERS.catalogId + ":local", HomeRail.TRAKT_WATCHLIST.catalogId)) {
            assertTrue(board(listOf(catalog(id, title(1))), layout(id)).days.isEmpty())
        }
        val row = catalog(first, title(1), title(2).copy(serverTitleOnly = true), title(3).copy(inferredEditorialType = true),
            title(4).copy(continueWatchingPermit = "other"), title(5).copy(type = MediaType.SERIES))
        val watch = HomeWatchOptions(watched = HomeWatchedVisibility.HIDE)
        val filtered = watch.project(listOf(row), HomeWatchHistory(finished = setOf(MediaType.MOVIE to title(1).id)),
            HomeWatchLabels("Movies", "Shows", "Other", "Recent"))
        assertTrue(board(filtered.rows).days.isEmpty())
    }

    @Test fun syntheticAndAmbiguousRowsCannotBecomeSourcesEvenWithAnImportedKey() {
        for (key in listOf("search", "row-2", "private|series|query", "private|movie|")) {
            assertTrue(board(listOf(catalog(key, title(1))), layout(key)).days.isEmpty())
        }
        val valid = catalog(first, title(2).copy(id = "tmdb:series:551"), title(3).copy(id = "tt1000003:2:3"),
            title(4).copy(name = ""), title(5).copy(name = "https://synthetic.invalid/manifest.json"))
        assertTrue(board(listOf(valid)).days.isEmpty())
    }

    @Test fun overlappingSourcesCannotCrowdOutEligibleYesterdayTitles() {
        val earlier = (1..42).map { title(it, "2026-12-26") }
        val recent = (1..20).map { title(it) }
        val result = board(listOf(catalog(first, *earlier.toTypedArray()), catalog(second, *recent.toTypedArray())))
        assertEquals(listOf(recent, earlier.drop(20).take(20)), result.days.map { it.catalog.items })
    }

    @Test fun revocationDuringALargePageStopsWorkAndPublishesNothing() {
        val items = (1..100).map { title(it) }
        val read = AtomicInteger()
        val result = board(listOf(catalog(first, *items.toTypedArray())), current = { read.get() < 2 },
            accepts = { _, _ -> read.incrementAndGet(); true })
        assertTrue(result.days.isEmpty())
        assertTrue(read.get() <= 2)
    }

    @Test fun staleAndExcessiveSelectionsNeverDisplaceOtherSettings() {
        val initial = layout(first).copy(watch = HomeWatchOptions(recent = true))
        val values = (0..HomeLayout.MAX_RELEASE_SOURCES).map { HomeLayout.rowKey("source-$it") }
        val corrupted = JSONObject(initial.encode()).put("releaseSources", JSONArray(values))
        val restored = HomeLayout.decode(corrupted.toString())
        assertEquals(initial.watch, restored.watch)
        assertTrue(restored.releaseSources.isEmpty())
        val full = HomeLayout(releaseSources = values.dropLast(1).toSet())
        assertEquals(full, full.toggleReleaseSource(values.last()))
        assertEquals(full, full.toggleReleaseSource("unsafe"))
        assertTrue(values.first() !in full.toggleReleaseSource(values.first()).releaseSources)
    }

    @Test fun boundedRowsRetainTheNewestLateCandidateEvenAfterTheLimit() {
        val many = (0..100).map { title(it) } + title(125, "2026-12-28T03:00:00Z")
        val day = board(listOf(catalog(first, *many.toTypedArray()))).days.single()
        assertEquals(20, day.catalog.items.size)
        assertEquals(many.last(), day.catalog.items.first())
        assertEquals(many.take(19), day.catalog.items.drop(1))
    }
}
