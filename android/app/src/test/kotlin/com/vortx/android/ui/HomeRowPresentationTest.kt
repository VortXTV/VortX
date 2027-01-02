package com.vortx.android.ui

import com.vortx.android.home.GroupPreview
import com.vortx.android.home.withGroupEvidence
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeLayoutStore
import com.vortx.android.home.HomeRank
import com.vortx.android.home.HomeRowStyle
import com.vortx.android.home.HomeRail
import com.vortx.android.home.applyHomeLayout
import com.vortx.android.model.Catalog
import com.vortx.android.model.CatalogPagePrompt
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.ui.tv.focusedItem
import com.vortx.android.ui.tv.initialTvHomeFocusState
import com.vortx.android.ui.tv.reconcileTvHomeFocus
import com.vortx.android.ui.tv.withFocused
import java.util.UUID
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class HomeRowPresentationTest {
    private val a = Catalog("source|movie|one", "First", emptyList(), type = "movie")
    private val b = a.copy(id = "other|movie|two", title = "Second")
    private val first = HomeLayout.rowKey(a.id)
    private val second = HomeLayout.rowKey(b.id)

    private fun edited() = HomeLayout.decode(JSONObject(HomeLayout().encode())
        .put("hideRepeats", true)
        .put("rowStyles", JSONObject().put(first, JSONObject().put("rank", "LATEST").put("landscape", true)))
        .toString())

    @Test fun localChoicesPersistBehindTheProfileAndDoNotRetireGenrePages() {
        val owner = HomeLayoutStore.Owner("family", "adult", Any(), Any())
        var viewer: HomeLayoutStore.Owner? = owner
        val saved = mutableMapOf<String, String?>()
        val store = HomeLayoutStore({ viewer }, saved::get) { key, value -> saved[key] = value }
        val original = HomeLayoutAccess(store, owner, 0)
        assertTrue(original.save(edited()))
        val raw = requireNotNull(saved[owner.key])
        assertFalse(raw.contains("source"))
        assertTrue(JSONObject(raw).getBoolean("hideRepeats"))
        assertTrue(JSONObject(raw).getJSONObject("rowStyles").getJSONObject(first).getBoolean("landscape"))
        assertTrue(original.isSnapshotCurrent())
        assertFalse(original.save(HomeLayout()))
        viewer = owner.copy(profile = "other")
        assertEquals(HomeLayout(), store.read(viewer))
        viewer = owner.copy(account = "other")
        assertEquals(HomeLayout(), store.read(viewer))
        viewer = null
        assertEquals(HomeLayout(), store.read(owner))
        assertFalse(store.save(owner, edited()))
        viewer = owner.copy(access = Any())
        assertEquals(edited(), store.read(viewer))
        assertFalse(original.isCurrent())
    }

    private val one = MetaItem("A", MediaType.MOVIE, "Same name", year = "2019")
    private val two = one.copy(id = "B", previewRelease = "2021-10-20")
    private val folder = HomeLayout.folderKey("group")

    private fun rows(layout: HomeLayout, vararg catalogs: Catalog, expanded: String? = null): List<HomeRowItem> {
        val base = homeRowsWithHub(normalizeHomeCatalogs(layout.applyHomeLayout(catalogs.toList())), null)
        return projectHomeRows(homeRowsWithFolders(base, layout, expanded), layout)
    }

    private fun List<HomeRowItem>.catalogs() = filterIsInstance<HomeRowItem.CatalogRow>().map { it.catalog }

    @Test fun stableRankingUsesReleaseThenYearKeepsUndatedLastAndDoesNotMutateOriginals() {
        val unknown = one.copy(id = "unknown", year = "soon", previewRelease = "2021-02-29")
        val missing = one.copy(id = "nil", year = null)
        val old = one.copy(id = "old", type = MediaType.SERIES, year = "2016–2020")
        val sameDay = two.copy(id = "tie", previewRelease = "2021-10-20T18:30:00Z")
        val newer = two.copy(id = "recent", previewRelease = "2021-11-01")
        val original = listOf(unknown, two, old, missing, one, sameDay, newer)
        val catalog = a.copy(items = original, hasNextPage = true, pageGeneration = UUID.randomUUID(), engineIndex = 7)
        val defaults = rows(HomeLayout(), catalog).single() as HomeRowItem.CatalogRow
        assertSame(catalog, defaults.catalog)
        // Repeat filtering keeps See All on the projected rows without changing order or poster shape.
        assertEquals(HomeRowStyle(), defaults.style)
        assertNull((rows(HomeLayout(hideRepeats = false), catalog).single() as HomeRowItem.CatalogRow).style)
        val latest = rows(edited(), catalog).single() as HomeRowItem.CatalogRow
        assertEquals(listOf(newer, two, sameDay, one, old, unknown, missing), latest.catalog.items)
        assertSame(two, latest.catalog.items[1])
        assertTrue(latest.style?.landscape == true)
        assertEquals(catalog.pageGeneration, latest.catalog.pageGeneration)
        assertEquals(7, latest.catalog.engineIndex)
        val portrait = edited().setRowStyle(first, HomeRowStyle(HomeRank.EARLIEST, false))
        val oldest = rows(HomeLayout.decode(portrait.encode()), catalog).single() as HomeRowItem.CatalogRow
        assertEquals(listOf(old, one, two, sameDay, newer, unknown, missing), oldest.catalog.items)
        assertTrue(oldest.style?.landscape == false)
        assertSame(original, catalog.items)
        assertSame(catalog, rows(portrait.resetRowStyles(), catalog).catalogs().single())
    }

    @Test fun onlyAlreadyAdmittedVisibleCatalogueRowsCanClaimAnIdentity() {
        val duplicate = one.copy(name = "Translated")
        val series = one.copy(type = MediaType.SERIES)
        val case = one.copy(id = "a")
        val eligible = b.copy(items = listOf(duplicate, two, series, case))
        val lead = a.copy(items = listOf(one))
        val special = listOf("continue", "vortx.home.continue.movies", "vortx.home.releases.today",
            HomeRail.TRAKT_WATCHLIST.catalogId, HomeRail.TOP_PICKS.catalogId).map { lead.copy(id = it) } +
            listOf(lead.copy(id = "remote", readOnly = true), lead.copy(id = "live", type = "channel"),
                lead.copy(id = "pending", items = emptyList(), pageLoading = true),
                lead.copy(id = "filtered", items = listOf(one.copy(serverTitleOnly = true))))
        assertSame(eligible, rows(edited(), *special.toTypedArray(), eligible).catalogs().last())
        assertSame(eligible, rows(edited().toggleHidden(first), lead, eligible).catalogs().single())
        val grouped = edited().group(folder, "Weekend", listOf(first))
        assertSame(eligible, rows(grouped, lead, eligible).catalogs().single())
        assertEquals(listOf(two, series, case), rows(grouped, lead, eligible, expanded = folder).catalogs().last().items)
        assertEquals(listOf(eligible), rows(grouped.toggleHidden(folder), lead, eligible, expanded = folder).catalogs())
        assertEquals(listOf(two, series, case), rows(HomeLayout(), lead, eligible).catalogs().last().items)
        assertSame(eligible, rows(HomeLayout(hideRepeats = false), lead, eligible).catalogs().last())
        assertSame(eligible, rows(edited().togglePin(second), lead, eligible).catalogs().single())
    }

    @Test fun laterPagesRetainRetryAndContinuationEvenWhenTheVisibleTailDoesNotAdvance() {
        val lead = a.copy(items = listOf(one))
        val next = b.copy(items = listOf(one), hasNextPage = true, pageGeneration = UUID.randomUUID(), engineIndex = 5)
        val projected = rows(edited(), lead, next).catalogs().last()
        assertTrue(projected.items.isEmpty())
        assertEquals(next.copy(items = emptyList(), pagePrompt = CatalogPagePrompt.CONTINUE), projected)
        val retry = next.copy(pagePrompt = CatalogPagePrompt.RETRY)
        assertEquals(CatalogPagePrompt.RETRY, rows(edited(), lead, retry).catalogs().last().pagePrompt)
        val tail = next.copy(items = listOf(two, one))
        assertEquals(tail.copy(items = listOf(two), pagePrompt = CatalogPagePrompt.CONTINUE), rows(edited(), lead, tail).catalogs().last())
        val completed = next.copy(hasNextPage = false)
        assertEquals(listOf(lead), rows(edited(), lead, completed).catalogs())
        assertEquals(listOf(lead, completed.copy(items = listOf(two))), rows(edited(), lead, completed.copy(items = listOf(one, two))).catalogs())
    }

    @Test fun aNewPageMovesTheCardButKeepsTheExactTvFocusAndProviderCursor() {
        val style = edited()
        val source = a.copy(items = listOf(one, two), pageGeneration = UUID.randomUUID(), hasNextPage = true)
        val other = b.copy(items = listOf(one, two.copy(id = "unique")))
        val firstPage = rows(style, source, other).catalogs()
        val focused = initialTvHomeFocusState(firstPage).withFocused(source.id, one)
        val later = two.copy(id = "page-2", previewRelease = "2023-04-02")
        val next = source.copy(items = source.items + later, pageGeneration = UUID.randomUUID())
        val nextPage = rows(style, next, other).catalogs()
        assertEquals(listOf(later, two, one), nextPage.first().items)
        assertEquals(next.pageGeneration, nextPage.first().pageGeneration)
        val kept = reconcileTvHomeFocus(focused, nextPage)
        assertNull(kept.recovery)
        assertSame(one, kept.state.focusedItem())
        val promoted = rows(style.togglePin(second), next, other).catalogs()
        val replaced = reconcileTvHomeFocus(kept.state, promoted)
        assertEquals(source.id, replaced.recovery?.key?.rowId)
        assertSame(two, replaced.state.focusedItem())
    }

    @Test fun aFilteredSlotCannotBorrowItsUnfetchedSourceOrClaimItsPoster() {
        val visible = one.copy(poster = "https://images.example.test/visible.jpg")
        val upstream = a.copy(items = listOf(visible), hasNextPage = true)
        val later = b.copy(items = listOf(visible))
        val filtered = edited().selectGenre(first, HomeLayout.genreKey(first, "source", "Comedy"))
            .group(folder, "Filtered", listOf(first))
        val pending = rows(filtered, upstream, later, expanded = folder)
        assertTrue(homeFolderCovers((pending.first() as HomeRowItem.FolderRow).members).isEmpty())
        assertTrue(pending.catalogs().first().items.isEmpty())
        assertFalse(pending.catalogs().first().hasNextPage)
        assertSame(later, pending.catalogs().last())
    }

    @Test fun resetAndMalformedChoicesLeaveUnrelatedLocalSettingsAlone() {
        val base = HomeLayout().group(folder, "Films", listOf(first)).togglePin(folder).toggleReleaseSource(second)
        val style = HomeRowStyle(HomeRank.LATEST, false)
        val changed = base.setRowStyle(first, style).copy(hideRepeats = false)
        assertEquals(base, changed.resetRowStyles())
        assertEquals(base.resetLayout(), changed.resetLayout())
        assertEquals(base, base.setRowStyle(first, style).setRowStyle(first, HomeRowStyle()))
        assertEquals(base, base.setRowStyle(folder, style))
        val corrupt = JSONObject(base.encode()).put("hideRepeats", "true")
            .put("rowStyles", JSONObject().put("cleartext", JSONObject().put("landscape", false))
                .put(first, JSONObject().put("rank", "???").put("landscape", "true")))
        assertEquals(base.copy(hideRepeats = false), HomeLayout.decode(corrupt.toString()))
        assertEquals(changed.rowStyles, changed.importFolders(listOf(HomeLayout.Folder(folder, "Films", listOf(first))),
            emptySet())?.rowStyles)
    }

    @Test fun folderCoversUseOnlyBoundedDistinctSafePostersFromVisibleMembers() {
        val cover = one.copy(poster = "https://images.example.test/a.jpg")
        val next = two.copy(poster = "https://images.example.test/b.jpg")
        val third = one.copy(id = "C", poster = "https://images.example.test/c.jpg")
        val fourth = one.copy(id = "D", poster = "https://images.example.test/d.jpg")
        val blocked = listOf(one.copy(background = "https://images.example.test/scene.jpg"),
            cover.copy(id = "server", serverTitleOnly = true), cover.copy(id = "episode", preferredEpisode = PreferredEpisode(1, 2)),
            cover.copy(id = "file", poster = "file:///local.jpg"), cover.copy(id = "credential", poster = "https://u:p@images.example.test/a.jpg"),
            cover.copy(id = "live", liveEvidence = true), cover.copy(id = "still", posterShape = "landscape"),
            cover.copy(id = "bad-label", name = "https://private.example.test/manifest.json"))
        assertTrue(homeFolderCovers(listOf(a.copy(items = blocked))).isEmpty())
        val firstRow = a.copy(items = listOf(cover, cover.copy(id = "same"), third, fourth))
        val secondRow = b.copy(items = listOf(next))
        assertEquals(listOf(cover, next, third), homeFolderCovers(listOf(firstRow, secondRow)))
        val grouped = edited().group(folder, "Covers", listOf(first, second)).toggleHidden(first)
        val head = rows(grouped, firstRow, secondRow).single() as HomeRowItem.FolderRow
        assertEquals(listOf(next), homeFolderCovers(head.members))
    }

    @Test fun deniedPreviewsDoNotClaimAnIdOrSupplyFolderArtWhenTheRegionIsUnknown() {
        val allowed = one.copy(poster = "https://images.example.test/film.jpg")
        val later = b.copy(items = listOf(allowed))
        val sensitive = GroupPreview.from(JSONObject("""{"type":"movie","id":"A","sensitive":true}"""))
        val restricted = GroupPreview.from(JSONObject("""{"type":"movie","id":"A","allowedRegions":["GB"]}"""))
        val age = GroupPreview.from(JSONObject("""{"type":"movie","id":"A","ageRestricted":true}"""))
        val linked = GroupPreview.from(JSONObject("""{"type":"movie","id":"A","links":[{"category":"ageRestricted","name":"true"}]}"""))
        val hinted = GroupPreview.from(JSONObject("""{"type":"movie","id":"A","behaviorHints":{"is_age_restricted":true}}"""))
        for (preview in listOf(sensitive, restricted, age, linked, hinted)) {
            val denied = allowed.copy(groupPreview = preview)
            val mixed = denied.withGroupEvidence(allowed.copy(name = "Different name"))
            val earlier = a.copy(items = listOf(denied, mixed))
            assertSame(later, rows(edited(), earlier, later).catalogs().last())
            assertTrue(homeFolderCovers(listOf(earlier)).isEmpty())
        }
    }

    @Test fun changingRegionReleasesTheTitleAndRemovesTheCoverWithoutChangingTheSource() {
        val evidence = GroupPreview.from(JSONObject("""{"type":"movie","id":"A","blockedRegions":["US"]}"""))
        val film = one.copy(poster = "https://images.example.test/gb.jpg", groupPreview = evidence)
        val lead = a.copy(items = listOf(film))
        val later = b.copy(items = listOf(one))
        val layout = edited().group(folder, "Weekend", listOf(first))
        val base = homeRowsWithFolders(homeRowsWithHub(listOf(lead, later), null), layout, folder)
        val permitted = projectHomeRows(base, layout, "GB")
        assertEquals(listOf(lead), permitted.catalogs())
        assertEquals(listOf(film), (permitted.first() as HomeRowItem.FolderRow).covers)
        val restricted = projectHomeRows(base, layout, "US")
        assertSame(later, restricted.catalogs().last())
        assertTrue((restricted.first() as HomeRowItem.FolderRow).covers.isEmpty())
        assertEquals(listOf(lead, later), base.catalogs())
    }

    @Test fun specialItemsKeepTheirSlotsAndUnrecognisedCatalogueTypesKeepTheirOwnOrder() {
        val unavailable = one.copy(id = "waiting", year = null, continueWatchingUnavailableMessage = "Unavailable")
        val episode = one.copy(id = "episode", year = "2025", preferredEpisode = PreferredEpisode(1, 1))
        val restricted = one.copy(id = "blocked", year = "2026", groupPreview = GroupPreview(null, null, true))
        val mixed = a.copy(items = listOf(one, unavailable, episode, restricted, two))
        assertEquals(listOf(two, unavailable, episode, restricted, one), rows(edited(), mixed).catalogs().single().items)
        val unknown = a.copy(id = "source|other|one", items = listOf(one, two), type = "other")
        val layout = edited().setRowStyle(HomeLayout.rowKey(unknown.id), HomeRowStyle(HomeRank.LATEST, true))
        val visible = b.copy(items = listOf(one))
        assertEquals(listOf(unknown, visible), rows(layout, unknown, visible).catalogs())
    }

    @Test fun folderArtworkRejectsAliasedBackdropsLogosStillsAndNonCanonicalAddresses() {
        val url = "https://images.example.test/art.jpg"
        val poster = one.copy(poster = url)
        for (unsafe in listOf(
            poster.copy(background = url), poster.copy(logo = url),
            poster.copy(background = "$url?resize=small"), poster.copy(logo = "$url#mark"),
            poster.copy(poster = "$url?signature=x"), poster.copy(poster = "$url#scene"),
            poster.copy(poster = "https://images.example.test/episode/3.jpg"),
            poster.copy(poster = "https://images.example.test/STILLS/a.jpg"),
            poster.copy(poster = "https://images.example.test/%65pisodes/cover.jpg"),
        )) assertTrue(homeFolderCovers(listOf(a.copy(items = listOf(unsafe)))).isEmpty())
        assertEquals(listOf(poster), homeFolderCovers(listOf(a.copy(items = listOf(poster)))))
    }
}
