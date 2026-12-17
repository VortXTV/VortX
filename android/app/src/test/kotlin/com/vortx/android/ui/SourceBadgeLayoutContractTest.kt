package com.vortx.android.ui

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SourceBadgeLayoutContractTest {
    private fun read(relative: String): String =
        listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .first(File::isFile).readText()

    private val ui = "src/main/kotlin/com/vortx/android/ui/"

    @Test
    fun `badge cluster wraps inside the width left by the play icon without losing badges`() {
        val source = read(ui + "components/SourceRow.kt")
        val cluster = source.substringAfter("FlowRow(").substringBefore("if (facts.isNotEmpty())")
        assertTrue(source.contains("modifier = Modifier.weight(1f)"))
        assertTrue(cluster.contains("verticalArrangement = Arrangement.spacedBy(4.dp)"))
        val order = listOf(
            "Badge(\"Pinned\")",
            "quality?.let { Badge(it, style = BadgeStyle.Quality) }",
            "Badge(addon)",
            "Badge(\"Torrent\")",
            "Badge(\"⚡ Cached\", style = BadgeStyle.Status)",
            "pills.forEach { Badge(it) }",
        )
        order.forEach { assertTrue("Missing badge: $it", cluster.contains(it)) }
        assertTrue("Badges keep the spec order", order.map(cluster::indexOf).zipWithNext().all { (a, b) -> a < b })
        val facts = source.substringAfter("text = facts.joinToString").substringBefore("} else {")
        assertTrue("Active facts are bright and disabled metadata stays muted",
            facts.contains("color = if (enabled) colors.textPrimary else colors.artworkDetail") &&
                read(ui + "theme/VortXGlass.kt").contains("artworkDetail: Color get() = textPrimary.copy(alpha = .86f)"))
    }

    @Test
    fun `status and quality badges read cream on clear glass and only quality carries an edge`() {
        val badge = read(ui + "components/Poster.kt").substringAfter("fun Badge(").substringBefore("\n}\n")
        assertTrue("All badges use the bright label", badge.contains("color = colors.textPrimary"))
        assertTrue("Status remains legible without another fill",
            badge.contains("shadow = if (style == BadgeStyle.Status) VortXGlass.inkShadow else null"))
        assertTrue(badge.contains("val tint = colors.control"))
        assertTrue(badge.contains("BadgeStyle.Status -> Modifier.background(tint, VortXShapes.pill)"))
        assertTrue(badge.contains(".border(1.dp, colors.accent, VortXShapes.pill)"))
        assertFalse("No accent text on clear glass", badge.contains("color = if (prominent) accent"))
    }

    @Test fun checkedCountMemoizationResumesWithLiveCredentialsOnBothListsAndTheTvPreview() {
        val phone = read(ui + "screens/DetailScreen.kt")
        val tv = read(ui + "tv/TvSourceList.kt")
        for (surface in listOf(phone, tv)) {
            assertTrue(surface.contains("val countRevision = rememberSourceCountRevision(currentCacheRevision)"))
            assertTrue(surface.contains("remember(source, reading, countRevision)"))
        }
        assertTrue(tv.contains("remember(firstRow, reading, countRevision)"))
        assertTrue(tv.contains("countRevision = countRevision"))
        val helper = read(ui + "components/SourceRow.kt").substringAfter("fun rememberSourceCountRevision(").substringBefore("\n}")
        assertTrue(helper.contains("LifecycleEventEffect(Lifecycle.Event.ON_RESUME)"))
        assertTrue(helper.contains("remember(cacheRevision"))
        assertTrue(helper.contains("preparedPlaybackChanges?.collectAsStateWithLifecycle()"))
    }

    @Test
    fun `android TV row puts quality on the meta line and keeps pill shape on a focused row`() {
        val list = read(ui + "tv/TvSourceList.kt")
        val best = list.substringAfter("private fun TvBestSourceRow(").substringBefore("\n}\n")
        assertTrue("Your own server is not a cache", best.contains("&& !source.isMediaServer"))
        val row = list.substringAfter("private fun TvSourceDepthRow(").substringBefore("DropdownMenu(")
        val meta = row.substringAfter("val metaLine = listOfNotNull(").substringBefore(").joinToString")
        assertFalse("Quality is a pill, not meta text", meta.contains("quality"))
        assertTrue(meta.contains("StreamRanking.seedersText(it)"))
        assertTrue(row.contains("edge = colors.accent"))
        assertTrue(row.contains("FlowRow("))
        assertTrue(row.contains("tint = colors.control"))
        assertFalse(row.contains("tint = if (focused) colors.canvas else colors.surface3"))
        assertTrue(row.contains("text = facts.tvTailLine"))
        assertFalse(row.contains("flavorTags.take(3)"))
        assertFalse("No textTertiary on TV rows", row.contains("textTertiary"))
        assertTrue(list.contains(".border(1.5.dp, edge, VortXShapes.pill)"))
    }

    @Test
    fun `android TV depth row speaks the formats spelled out and draws Instant cream on clear glass`() {
        val list = read(ui + "tv/TvSourceList.kt")
        val row = list.substringAfter("private fun TvSourceDepthRow(").substringBefore("DropdownMenu(")
        assertTrue("The label spells the formats out", row.contains("StreamRanking.spokenRowFacts(facts)"))
        assertTrue(
            "Phone and TV rows share one label wording",
            row.contains("sourceRowSpokenLabel(source.addon, sourceAuthoredText(source.title, source.description)"),
        )
        assertTrue("The row Surface carries the label", row.contains("contentDescription = spokenLabel"))
        assertTrue("Instant and Pinned stay a state", row.contains("stateDescription = spokenState"))
        assertTrue(
            "Instant reads cream on clear glass with no edge",
            row.contains("TvSourceBadge(text = \"Instant\", tint = colors.control, onTint = colors.textPrimary)"),
        )
        assertFalse("No light ink on the bright accent fill", row.contains("text = \"Instant\", tint = colors.accentBright"))
        val phone = read(ui + "components/SourceRow.kt")
        assertTrue(phone.contains("contentDescription = sourceRowSpokenLabel(addon, sourceAuthoredText(title, description), spokenFacts)"))
        assertTrue(phone.substringAfter("text = sourceAuthoredText(title, description)").contains("clearAndSetSemantics {}"))
        assertTrue(row.substringAfter("text = releaseText").contains("clearAndSetSemantics {}"))
    }
}
