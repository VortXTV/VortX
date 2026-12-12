package com.vortx.android.ui.theme

import androidx.compose.ui.graphics.Color
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File
import kotlin.math.roundToInt

/// Parity contract between the shared glass tokens (docs/design/glass-tokens.json) and the Android glass
/// constants. It fails when a value drifts from the shared file. It does not render anything, and the
/// Android glass rendering is unchanged by it.
class GlassTokensParityTest {
    private val tokens = JSONObject(tokensFile().readText())
    private val android = tokens.getJSONObject("platform").getJSONObject("android")

    @Test
    fun sharedFillAlphasMatch() {
        val alpha = tokens.getJSONObject("alpha")
        assertAlpha(alpha, "bar", VortXGlass.barFillAlpha)
        assertAlpha(alpha, "pill", VortXGlass.pillFillAlpha)
        assertAlpha(alpha, "card", VortXGlass.cardFillAlpha)
        assertAlpha(alpha, "rowFocus", VortXGlass.rowFocusFillAlpha)
        assertAlpha(alpha, "panel", VortXGlass.panelFillAlpha)
        assertAlpha(alpha, "badge", VortXGlass.badgeFillAlpha)
        assertAlpha(alpha, "field", VortXGlass.fieldFillAlpha)
        assertAlpha(alpha, "chipSelected", VortXGlass.chipSelectedAlpha)
        assertAlpha(android.getJSONObject("alpha"), "prominentTint", VortXGlass.prominentTintAlpha)
    }

    @Test
    fun scrimInkAndRimColoursMatch() {
        val color = tokens.getJSONObject("color")
        assertEquals("scrim", color.getString("scrim").uppercase(), hex(VortXGlass.fillColor))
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
