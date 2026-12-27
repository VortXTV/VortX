package com.vortx.android.ui.theme

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.roundToInt

/// Parity contract between the shared glass tokens (docs/design/glass-tokens.json) and the Android glass
/// constants, plus checks on the normal and accessible material paths.
class GlassTokensParityTest {
    private val tokens = JSONObject(tokensFile().readText())
    private val android = tokens.getJSONObject("platform").getJSONObject("android")

    @Test
    fun oneProfileTintDistinguishesEverydayControlsSelectionAndPrimaryActions() {
        val glass = VortXGlass
        for (accent in VortXAccents.curated.map { it.base } + Color(0xFF0BA1CE)) {
            val expected = accent.copy(alpha = 0.10f)
            for (alpha in listOf(glass.barFillAlpha, glass.pillFillAlpha, glass.cardFillAlpha, glass.rowFocusFillAlpha,
                glass.panelFillAlpha, glass.badgeFillAlpha, glass.fieldFillAlpha)) {
                assertEquals(0.10f, alpha, 0f)
                assertEquals(expected, glass.control(false, Color.Red, accent, alpha))
            }
            assertEquals(accent.copy(alpha = 0.84f), glass.control(false, Color.Red, accent, glass.chipSelectedAlpha))
            assertEquals(accent.copy(alpha = 0.94f), glass.control(false, Color.Red, accent, glass.prominentTintAlpha))
        }
        for (accent in VortXAccents.curated) {
            assertEquals(accent.base.copy(alpha = 0.10f), vortxColors(accent, oled = false).control)
        }
        assertEquals(0f, glass.sheenTopAlpha, 0f)
    }

    @Test
    fun selectedAndPrimaryLabelsFollowTheActualFillAcrossProfilesAndAccessibilityModes() {
        val glass = VortXGlass
        val accents = VortXAccents.curated.map { it.base } + listOf(
            Color.Black, Color.White, Color.Yellow, Color(0xFF1D356A), Color(0xFF888888),
        )
        for (accent in accents) for (backdrop in listOf(Color.Black, Color(0xFF242426), Color.White)) {
            for (opaque in listOf(false, true)) {
                for (alpha in listOf(glass.primaryFillAlpha, glass.chipSelectedAlpha)) {
                    val action = glass.action(opaque, accent, alpha, backdrop)
                    assertEquals(if (opaque) accent else accent.copy(alpha = alpha), action.fill)
                    val background = action.fill.compositeOver(backdrop).luminance()
                    val label = action.ink.luminance()
                    val contrast = (maxOf(background, label) + 0.05f) / (minOf(background, label) + 0.05f)
                    assertTrue("Contrast $contrast for $accent on $backdrop at $alpha", contrast >= 4.5f)
                }
            }
        }
    }

    @Test
    fun idleArtworkLabelsAndNestedSourceBadgesKeepTheirContrastAcrossFrames() {
        val palette = vortxColors(VortXAccents.default, oled = true)
        val backdrops = listOf(Color.Yellow, Color.White, Color.Black, Color.Blue, Color(0xFFFFDB00))
        val accents = VortXAccents.curated.map { it.base } + listOf(Color.White, Color.Yellow, Color.Black)
        for (alpha in listOf(VortXGlass.pillFillAlpha, VortXGlass.sourceFillAlpha)) {
            var worst = Float.MAX_VALUE
            for (accent in accents) {
                val idle = VortXGlass.artworkControl(false, palette.surface1, accent, alpha)
                assertTrue(idle.alpha > 0f && idle.alpha < 1f)
                assertEquals(palette.surface1, VortXGlass.artworkControl(true, palette.surface1, accent, alpha))
                for (backdrop in backdrops) {
                    val row = idle.compositeOver(backdrop)
                    val badge = VortXGlass.fill(accent, VortXGlass.badgeFillAlpha).compositeOver(row)
                    for (background in listOf(row, badge)) {
                        val ink = palette.textPrimary
                        val ratio = contrast(VortXGlass.Action(background, ink), backdrop)
                        worst = minOf(worst, ratio)
                    }
                    val detail = palette.artworkDetail
                    val quiet = detail.compositeOver(row)
                    worst = minOf(worst, contrast(VortXGlass.Action(row, quiet), backdrop))
                }
            }
            println("idle profile tint $alpha worst label contrast $worst")
            assertTrue("idle profile tint $alpha worst label contrast $worst", worst >= 4.5f)
        }
    }

    @Test
    fun theSameSelectedAndPrimaryInkWorksOnDarkAndBrightVideoWithoutSamplingFrames() {
        val profiles = listOf(VortXAccents.royal, VortXAccents.crimson) + VortXAccents.curated
        for (profile in profiles.distinct()) for (oled in listOf(true, false)) {
            val colors = vortxColors(profile, oled)
            for (alpha in listOf(VortXGlass.chipSelectedAlpha, VortXGlass.primaryFillAlpha)) {
                // Use the actual default choice once, before drawing any of these frames.
                val action = colors.resolveGlassAction(opaque = false, alpha)
                assertEquals(profile.base.copy(alpha = alpha).alpha, action.fill.alpha, 0f)
                for (film in listOf(Color.White, Color.Black, Color.Yellow, Color.Blue)) {
                    for (layer in listOf(0f, VortXGlass.panelFillAlpha, VortXGlass.playerControlFillAlpha,
                        VortXGlass.navigationFillAlpha)) {
                        val card = profile.base.copy(alpha = layer).compositeOver(film)
                        val ratio = contrast(action, card)
                        assertTrue("${profile.label} oled=$oled alpha=$alpha over $film + $layer had $ratio", ratio >= 4.5f)
                    }
                }
            }
        }
    }

    @Test
    fun mediaKeepsTheExactProfileWhenItAlreadyPassesAndLeavesKnownSurfacesAlone() {
        val colors = vortxColors(VortXAccents.crimson, oled = true)
        for (red in 0..255 step 17) for (green in 0..255 step 17) for (blue in 0..255 step 17) {
            val tint = Color(red, green, blue)
            for (alpha in listOf(VortXGlass.chipSelectedAlpha, VortXGlass.primaryFillAlpha)) {
                val media = colors.resolveGlassAction(false, alpha, tint)
                val fill = tint.copy(alpha = alpha)
                assertEquals(fill.alpha, media.fill.alpha, 0f)
                assertEquals(fill, colors.resolveGlassAction(false, alpha, tint, colors.surface1).fill)
                assertEquals(tint, colors.resolveGlassAction(true, alpha, tint).fill)
                assertTrue(contrast(media, Color.White) >= 4.5f && contrast(media, Color.Black) >= 4.5f)
                if (contrast(VortXGlass.Action(fill, Color.Black), Color.Black) >= 4.5f ||
                    contrast(VortXGlass.Action(fill, Color.White), Color.White) >= 4.5f) {
                    assertEquals(fill, media.fill)
                }
            }
        }
    }

    private fun contrast(action: VortXGlass.Action, backdrop: Color): Float {
        val background = action.fill.compositeOver(backdrop).luminance()
        val label = action.ink.luminance()
        return (maxOf(background, label) + .05f) / (minOf(background, label) + .05f)
    }

    @Test
    fun onlyExpandedChatGets65PercentTintAndTheRoomLayerCountsOnce() {
        val glass = VortXGlass
        assertEquals(0.65f, glass.partyChatFillAlpha, 0f)
        assertEquals(0.80f, glass.partyChatControlAlpha, 0f)
        assertEquals(3f / 7f, glass.nestedChatControlAlpha, 0.000001f)
        assertEquals(0.10f, glass.sidebarAlpha(expanded = false), 0f)
        assertEquals(0.65f, glass.sidebarAlpha(expanded = true), 0f)
        for (accent in VortXAccents.curated.map { it.base } + listOf(Color.White, Color.Yellow, Color(0xFF17EAFE))) {
            val room = glass.fill(accent, glass.panelFillAlpha)
            val inline = glass.fill(accent, glass.inlineChatFillAlpha).compositeOver(room)
            val sidebar = glass.fill(accent, glass.sidebarAlpha(expanded = true))
            assertEquals(accent.copy(alpha = 0.65f), sidebar)
            // Alpha is quantized independently for each sRGB layer.
            fun withinOneStep(a: Float, b: Float) =
                kotlin.math.abs((a * 255).roundToInt() - (b * 255).roundToInt()) <= 1
            assertTrue(withinOneStep(sidebar.alpha, inline.alpha))
            assertTrue(withinOneStep(sidebar.red, inline.red))
            assertTrue(withinOneStep(sidebar.green, inline.green))
            assertTrue(withinOneStep(sidebar.blue, inline.blue))
            for (layer in listOf(inline, sidebar)) {
                val control = glass.fill(accent, glass.nestedChatControlAlpha).compositeOver(layer)
                assertTrue(withinOneStep(0.80f, control.alpha))
                assertTrue(withinOneStep(accent.red, control.red))
                assertTrue(withinOneStep(accent.green, control.green))
                assertTrue(withinOneStep(accent.blue, control.blue))
                val background = control.compositeOver(Color.Black).luminance()
                val label = glass.chatInk(accent, opaque = false, control = true).luminance()
                assertTrue((maxOf(background, label) + 0.05f) / (minOf(background, label) + 0.05f) >= 4.5f)
                val light = layer.compositeOver(Color.Black).luminance()
                val ink = glass.chatInk(accent, opaque = false).luminance()
                assertTrue((maxOf(light, ink) + 0.05f) / (minOf(light, ink) + 0.05f) >= 4.5f)
            }
        }
        assertEquals(Color.Black, glass.chatInk(Color.White, opaque = false))
        assertEquals(Color.White, glass.chatInk(Color.White, opaque = true))
        assertEquals(Color.White, glass.chatInk(Color.White, opaque = true, control = true))
        // The same accent can require different label colors on the panel and its controls.
        val gray = Color(0xFFA0A0A0)
        assertEquals(Color.White, glass.chatInk(gray, opaque = false))
        assertEquals(Color.Black, glass.chatInk(gray, opaque = false, control = true))
    }

    @Test
    fun highContrastAndEffectsOffHaveIndependentSolidFallbacks() {
        val panel = Color(0xFF1C1B19)
        val accent = Color(0xFF168BE1)
        for (contrast in listOf(false, true)) for (enabled in listOf(false, true)) {
            val opaque = VortXGlass.opaque(contrast, enabled)
            assertEquals(contrast || !enabled, opaque)
            for (alpha in listOf(VortXGlass.pillFillAlpha, VortXGlass.partyChatFillAlpha,
                VortXGlass.navigationFillAlpha, VortXGlass.sourceFillAlpha, VortXGlass.playerControlFillAlpha,
                VortXGlass.inlineChatFillAlpha, VortXGlass.nestedChatControlAlpha)) {
                assertEquals(if (contrast || !enabled) panel else accent.copy(alpha = alpha),
                    VortXGlass.control(opaque, panel, accent, alpha))
            }
        }
    }

    @Test
    fun sharedFillAlphasMatch() {
        val alpha = tokens.getJSONObject("alpha")
        assertAlpha(alpha, "bar", VortXGlass.barFillAlpha)
        assertAlpha(alpha, "navigation", VortXGlass.navigationFillAlpha)
        assertAlpha(alpha, "source", VortXGlass.sourceFillAlpha)
        assertAlpha(alpha, "playerControl", VortXGlass.playerControlFillAlpha)
        assertAlpha(alpha, "playerPanel", VortXGlass.playerPanelShade)
        assertAlpha(alpha, "episodeShade", VortXGlass.episodeShadeAlpha)
        assertAlpha(alpha, "seekBuffered", VortXGlass.seekBufferedAlpha)
        assertAlpha(alpha, "seekRemaining", VortXGlass.seekRemainingAlpha)
        assertAlpha(alpha, "seekSegment", VortXGlass.seekSegmentAlpha)
        assertAlpha(alpha, "primary", VortXGlass.primaryFillAlpha)
        assertAlpha(alpha, "pill", VortXGlass.pillFillAlpha)
        assertAlpha(alpha, "card", VortXGlass.cardFillAlpha)
        assertAlpha(alpha, "rowFocus", VortXGlass.rowFocusFillAlpha)
        assertAlpha(alpha, "panel", VortXGlass.panelFillAlpha)
        assertAlpha(alpha, "partyChat", VortXGlass.partyChatFillAlpha)
        assertAlpha(alpha, "partyChatControl", VortXGlass.partyChatControlAlpha)
        assertAlpha(alpha, "badge", VortXGlass.badgeFillAlpha)
        assertAlpha(alpha, "field", VortXGlass.fieldFillAlpha)
        assertAlpha(alpha, "chipSelected", VortXGlass.chipSelectedAlpha)
        assertAlpha(android.getJSONObject("alpha"), "prominentTint", VortXGlass.prominentTintAlpha)
    }

    @Test
    fun scrimInkAndRimColoursMatch() {
        val color = tokens.getJSONObject("color")
        assertEquals("scrim", color.getString("scrim").uppercase(), hex(VortXGlass.scrimColor))
        val ink = vortxColors(VortXAccents.vortx, oled = true)
        assertEquals("inkPrimary", color.getString("inkPrimary").uppercase(), hex(ink.textPrimary))
        assertEquals("inkSecondary", android.getString("inkSecondary").uppercase(), hex(ink.textSecondary))
        val bottom = color.getJSONArray("rimBottom")
        assertEquals(bottom.getDouble(0), VortXGlass.rimBottom.red.toDouble(), CHANNEL)
        assertEquals(bottom.getDouble(1), VortXGlass.rimBottom.green.toDouble(), CHANNEL)
        assertEquals(bottom.getDouble(2), VortXGlass.rimBottom.blue.toDouble(), CHANNEL)
    }

    @Test
    fun rimAndSheenMatch() {
        val rim = tokens.getJSONObject("rim")
        assertEquals(rim.getDouble("defaultTop"), VortXGlass.rimTopAlpha.toDouble(), EPSILON)
        assertEquals(rim.getDouble("bottomFactor"), VortXGlass.rimBottomFactor.toDouble(), EPSILON)
        assertEquals(android.getDouble("sheenTop"), VortXGlass.sheenTopAlpha.toDouble(), EPSILON)
    }

    @Test
    fun shadowsMatch() {
        val alpha = tokens.getJSONObject("shadowAlpha")
        val elevation = android.getJSONObject("shadowElevationDp")
        val presets = mapOf(
            "bar" to VortXGlass.Shadow.bar,
            "pill" to VortXGlass.Shadow.pill,
            "disc" to VortXGlass.Shadow.disc,
            "card" to VortXGlass.Shadow.card,
            "panel" to VortXGlass.Shadow.panel,
            "toast" to VortXGlass.Shadow.toast,
        )
        assertEquals("every shared shadow has an Android preset", alpha.keys().asSequence().toSet(), presets.keys)
        for ((name, spec) in presets) {
            assertEquals("$name alpha", alpha.getDouble(name), spec.color.alpha.toDouble(), CHANNEL)
            assertEquals("$name elevation", elevation.getDouble(name), spec.elevation.value.toDouble(), EPSILON)
        }
    }

    @Test
    fun radiiMatch() {
        val radius = tokens.getJSONObject("radius")
        assertEquals(radius.getDouble("card"), VortXRadius.card.value.toDouble(), EPSILON)
        assertEquals(radius.getDouble("chip"), VortXRadius.chip.value.toDouble(), EPSILON)
        assertEquals(radius.getDouble("control"), VortXRadius.control.value.toDouble(), EPSILON)
        assertEquals(android.getDouble("radiusPill"), VortXRadius.pill.value.toDouble(), EPSILON)
    }

    private fun assertAlpha(section: JSONObject, name: String, actual: Float) =
        assertEquals(name, section.getDouble(name), actual.toDouble(), EPSILON)

    private fun hex(color: Color): String = "#%02X%02X%02X".format(
        (color.red * 255).roundToInt(),
        (color.green * 255).roundToInt(),
        (color.blue * 255).roundToInt(),
    )

    private fun tokensFile(): File = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
        .map { File(it, "docs/design/glass-tokens.json") }
        .firstOrNull(File::isFile) ?: error("Shared glass tokens are unavailable")

    private companion object {
        const val EPSILON = 0.0005
        // One 8-bit step: Compose stores sRGB channels and alpha at 8 bits, so 0.50 reads back as 128/255.
        const val CHANNEL = 1.0 / 255.0
    }
}
