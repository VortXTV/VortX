package com.vortx.android.ui

import com.vortx.android.home.HomeLayout
import com.vortx.android.home.applyHomeLayout
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.junit.Assert.*
import org.junit.Test
import java.util.UUID

class HomeFolderProjectionTest {
    private val cw = Catalog("continue", "Continue", emptyList())
    private val first = Catalog("https://example.test/config-a|movie|popular", "Popular", listOf(MetaItem("tt1", MediaType.MOVIE, "Title")))
    private val second = first.copy(id = "https://example.test/config-b|movie|popular", hasNextPage = true, pageGeneration = UUID.randomUUID())
    private val extra = first.copy(id = "https://example.test/config-a|series|new")
    private val group = HomeLayout.folderKey("watch")
    private val layout = HomeLayout().group(group, "Watch", listOf(second, first).map { HomeLayout.rowKey(it.id) }).togglePin(group)

    @Test fun expandAndCollapsePreserveAdmittedRowsAndStableNavigation() {
        val arranged = layout.applyHomeLayout(listOf(cw, extra, first, second))
        assertEquals(listOf(cw, second, first, extra), arranged)
        val base = homeRowsWithHub(arranged, 1)
        val closed = homeRowsWithFolders(base, layout, null)
        assertEquals(HomeRowItem.HubRow, closed[1])
        val header = closed[2] as HomeRowItem.FolderRow
        assertEquals(group, header.folder.id)
        assertFalse(homeRowKey(header).contains("config-"))
        assertEquals(listOf(second, first), header.members)
        val open = homeRowsWithFolders(base, layout, group)
        assertEquals(homeRowKey(header), homeRowKey(open[2]))
        assertSame(second, (open[3] as HomeRowItem.CatalogRow).catalog)
        assertSame(first, (open[4] as HomeRowItem.CatalogRow).catalog)
        assertEquals(closed, homeRowsWithFolders(base, layout, null))
        assertEquals(2, homeFolderReturnIndex(closed, group))
        assertNull(homeFolderReturnIndex(homeRowsWithHub(listOf(cw, extra), null), group))
    }

    @Test fun opaqueUiKeysAndVisibilityHoldEvenWhileTheViewModelRefreshes() {
        val base = homeRowsWithHub(listOf(cw, first, second), null)
        val rows = homeRowsWithFolders(base, layout, group)
        assertTrue(rows.map(::homeRowKey).none { "config-" in it || "://" in it })
        assertEquals(rows.size, rows.map(::homeRowKey).toSet().size)
        assertEquals(listOf(HomeRowItem.CatalogRow(cw)), homeRowsWithFolders(base, layout.toggleHidden(group), group))
        val hidden = HomeLayout().toggleHidden(HomeLayout.rowKey(first.id))
        assertEquals(listOf(cw, second), homeRowsWithFolders(base, hidden, null).map { (it as HomeRowItem.CatalogRow).catalog })
    }

    @Test fun aClosedLastFolderStillLoadsMoreCatalogueRows() {
        val base = homeRowsWithHub(listOf(cw, first, second), null)
        val closed = homeRowsWithFolders(base, layout, null)
        assertEquals(1, homePagingIndex(closed + HomeRowItem.ForYouInvite))
        assertEquals(3, homePagingIndex(homeRowsWithFolders(base, layout, group)))
        assertEquals(-1, homePagingIndex(listOf(HomeRowItem.HubRow)))
    }

    @Test fun policyFilteredRowsCannotReappearThroughAFolder() {
        val hidden = layout.toggleHidden(HomeLayout.rowKey(second.id))
        assertEquals(listOf(cw, first), hidden.applyHomeLayout(listOf(cw, first, second)))
        assertEquals(listOf(cw), layout.toggleHidden(group).applyHomeLayout(listOf(cw, first, second)))
        val only = homeRowsWithFolders(homeRowsWithHub(listOf(first), null), layout, group)
        assertEquals(listOf(first), (only.first() as HomeRowItem.FolderRow).members)
        assertEquals(2, only.size)
    }
}
