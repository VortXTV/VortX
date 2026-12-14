package com.vortx.android.sources

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.tv.TvSourceItem
import com.vortx.android.ui.tv.tvSourceWindow
import org.junit.Assert.*
import org.junit.Test

class SourcePagesTest {
    private fun group(base: String, size: Int) = StreamGroup("Same", List(size) {
        StreamSource("row-$it", "Same", "Release")
    }, base)

    @Test fun lateOrPartlyVisiblePhoneGroupsGetIndependentPagesWithoutChangingTheFirstBudget() {
        val groups = listOf(group("one", 52), group("two", 170), group("three", 32))
        val initial = SourcePages(60, 60)
        fun plan(limit: SourcePages, groupsToShow: List<StreamGroup> = groups): List<SourcePage> {
            val cursor = limit.cursor()
            return groupsToShow.map { cursor.page(it, false) }
        }
        val first = plan(initial)
        assertEquals(listOf(52, 8, 0), first.map { it.shown })
        assertEquals(162, first[1].remaining)
        assertEquals("Show more · 8 of 170 shown · 162 left", first[1].label)
        val next = initial.expand(first[1])
        assertEquals(listOf(52, 68, 0), plan(next).map { it.shown })
        assertEquals(listOf(52, 68, 32), plan(next.expand(first[2])).map { it.shown })
        assertEquals(listOf(52, 5), plan(next, listOf(groups.first(), group("two", 5))).map { it.shown })
        assertFalse(first[1].toString().contains("two"))
        assertEquals(listOf(52, 8, 0), plan(initial).map { it.shown })
    }

    @Test fun repeatedProviderSectionsHaveIndependentTvFocusFoldingAndPageKeys() {
        val groups = listOf(group("same-provider", 101), group("same-provider", 102))
        val pages = SourcePages(40, 40)
        fun rows(window: SourcePages, collapsed: Set<String> = emptySet()) =
            tvSourceWindow(groups, collapsed, window, null).filterIsInstance<TvSourceItem.More>()
        val more = rows(pages)
        assertEquals(2, more.map { it.key }.distinct().size)
        assertEquals(listOf(40, 0), more.map { it.page.shown })
        assertEquals(listOf(40, 40), rows(pages.expand(more.last().page)).map { it.page.shown })
        assertEquals(more.first().key, rows(pages, setOf(more.last().key)).single().key)
    }

    @Test fun tvAddsOnlyOneBoundedPageForTheExactSectionAndMaintainsLateJumpBudget() {
        val groups = listOf(group("one", 1000), group("two", 3000), group("three", 4))
        val pages = SourcePages(40, 40)
        val first = tvSourceWindow(groups, emptySet(), pages, "two")
        val more = first.filterIsInstance<TvSourceItem.More>()
        assertEquals(3, more.size)
        assertEquals(listOf(40, 40, 0), more.map { it.page.shown })
        val expanded = tvSourceWindow(groups, emptySet(), pages.expand(more[1].page), "two")
        assertEquals(listOf(40, 80, 0), expanded.filterIsInstance<TvSourceItem.More>().map { it.page.shown })
        assertEquals(120, expanded.count { it is TvSourceItem.Row })
        val collapsed = tvSourceWindow(groups, setOf("two"), pages, null)
        assertTrue(collapsed.filterIsInstance<TvSourceItem.More>().none { it.key == "two" })
    }
}
