package com.vortx.android.player

import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsModifier
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.unit.dp
import com.vortx.android.ui.theme.VortXAccents
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.resolveGlassAction
import com.vortx.android.ui.theme.vortxColors
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PlayerSourceCardTest {
    @Test fun rowsHaveAVisibleIdleEdgeAndContrastOnBrightAndDarkVideo() {
        val palette = vortxColors(VortXAccents.default, oled = true)
        val accents = VortXAccents.curated.map { it.base } + listOf(Color.Black, Color.White, Color.Yellow, Color.Gray)
        for (accent in accents) for (opaque in listOf(false, true)) {
            val colors = palette.copy(accent = accent)
            val selection = colors.resolveGlassAction(opaque, VortXGlass.chipSelectedAlpha)
            for (active in listOf(null, selection)) {
                val idle = playerSourceCard(colors, opaque, active, focused = false)
                val focus = playerSourceCard(colors, opaque, active, focused = true)
                assertEquals(idle.fill, focus.fill)
                assertTrue(idle.width >= 1.dp && focus.width >= 3.dp && focus.width > idle.width)
                if (opaque) assertEquals(1f, idle.fill.alpha)
                if (active != null) assertEquals(selection.fill, idle.fill)
                for (video in listOf(Color.Black, Color.White, Color.Yellow)) {
                    val panel = Color.Black.copy(alpha = VortXGlass.playerPanelShade).compositeOver(video)
                    val face = idle.fill.compositeOver(panel)
                    val label = active?.ink ?: Color.White
                    val detail = active?.ink ?: Color.White.copy(alpha = .94f)
                    assertTrue(contrast(label, face) >= 4.5f)
                    if (active == null) assertTrue(contrast(label.copy(alpha = .65f).compositeOver(face), face) >= 4.5f)
                    assertTrue(contrast(detail.compositeOver(face), face) >= 4.5f)
                    assertTrue(contrast(idle.edge.compositeOver(face), face) >= 3f)
                    assertTrue(contrast(focus.edge.compositeOver(face), face) >= 4.5f)
                }
            }
        }
        fun tint(accent: Color) = playerSourceCard(palette.copy(accent = accent), false, null, false).fill
        assertNotEquals(tint(Color.Blue), tint(Color.Red))
    }

    @Test fun directionalPagingOverlapsTextAndYieldsToRowNavigationAtBothEnds() {
        fun page(top: Int, down: Boolean, height: Int = 720, viewport: Int = 300) =
            playerSourcePage(top, height, viewport, down)
        assertEquals(0, page(0, false))
        assertEquals(0, page(-420, true))
        assertEquals(0, page(48, true, height = 280))
        assertEquals(0, page(-48, false, height = 300))
        assertEquals(0, page(0, true, viewport = 0))
        assertEquals(20, page(-400, true))
        assertEquals(-20, page(-20, false))
        var top = 0
        for (down in listOf(true, false)) {
            repeat(6) {
                val step = page(top, down)
                assertTrue(if (down) step in 0..299 else step in -299..0)
                top -= step
            }
            assertEquals(if (down) -420 else 0, top)
        }
    }

    @Test fun unavailableSourcesExposeACombinedInertRadioChoiceOnTouchAndTv() {
        for (tv in listOf(false, true)) for (current in listOf(false, true)) {
            val modifier = Modifier.disabledPlayerSource(current, tv)
            val node = modifier.foldIn(emptyList<SemanticsModifier>()) { nodes, element ->
                if (element is SemanticsModifier) nodes + element else nodes
            }.single().semanticsConfiguration
            assertTrue(node.isMergingSemanticsOfDescendants && !node.isClearingSemantics)
            assertEquals(Role.RadioButton, node[SemanticsProperties.Role])
            assertEquals(current, node[SemanticsProperties.Selected])
            assertTrue(SemanticsProperties.Disabled in node)
            assertTrue(SemanticsActions.OnClick !in node)
        }
    }

    @Test fun onlySourceChoicesGetCardsAndRetainDisabledSelectionAndSpokenMetadata() {
        val chrome = File("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt").readText()
        val row = chrome.substringAfter("val optionRow:").substringBefore("if (episodeMenu != null && episodeScroll != null)")
        assertTrue("val sourceRow = option.releaseText != null" in row)
        assertTrue("if (sourceRow)" in row && "playerSourceCard(" in row)
        assertTrue("sourceRow && isTvPlayer" in row && "playerSourcePage(" in row)
        assertTrue("Modifier.selectable(" in row && "option.enabled && option.isChoice" in row)
        assertTrue("Modifier.disabledPlayerSource(option.selected, isTvPlayer)" in row)
        assertTrue("SourceFactBadges(art, read())" in row && "text = release" in row)
        assertTrue("stringResource(R.string.player_current_selection)" in row)
    }

    private fun contrast(a: Color, b: Color) =
        (maxOf(a.luminance(), b.luminance()) + .05f) / (minOf(a.luminance(), b.luminance()) + .05f)
}
