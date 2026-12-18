package com.vortx.android.ui.theme

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.roundToInt

/// The ink drawn on an accent fill: the BEST and Instant pills sit on the bright accent and the Pinned
/// pill on the base accent, so the ink has to read at 4.5:1 or better on both, for every accent.
class AccentInkContrastTest {
    @Test
    fun dialogControlsStayReadableOnTheActiveCanvas() {
        assertEquals(0.50f, VortXGlass.dialogItemAlpha)
        for (accent in VortXAccents.curated) for (oled in listOf(false, true)) {
            // Android's HSVToColor is a stub in JVM tests. Resolve Warm with the theme file's HSV implementation.
            fun warm(brightness: Double): Color {
                val (r, g, b) = ThemeFileColor.tintedDark(rgb(accent.base), brightness)
                return Color(r, g, b)
            }
            val palette = vortxColors(accent, oled)
            val colors = if (oled) palette else palette.copy(canvas = warm(0.085), surface1 = warm(0.130))
            val idle = colors.resolveDialogControl(opaque = false)
            val solid = colors.resolveDialogControl(opaque = true)
            assertEquals(colors.accent.copy(alpha = 0.50f).compositeOver(colors.canvas), idle.fill)
            assertEquals(colors.surface1, solid.fill)
            for (control in listOf(idle, solid)) {
                assertEquals(1f, control.fill.alpha)
                assertTrue("Dialog label on ${accent.id}, OLED $oled", contrast(control.ink, control.fill) >= 4.5)
            }
        }
    }

    @Test
    fun `every curated accent ink reads at 4_5 to 1 or better on the base and the bright accent`() {
        for (accent in VortXAccents.curated) {
            val ink = vortxColors(accent, oled = false).onAccent
            val onBase = contrast(ink, accent.base)
            val onBright = contrast(ink, accent.bright)
            assertTrue("${accent.label} ink on the accent reads ${"%.2f".format(onBase)}:1", onBase >= 4.5)
            assertTrue("${accent.label} ink on the bright accent reads ${"%.2f".format(onBright)}:1", onBright >= 4.5)
        }
    }

    @Test
    fun `Crimson takes the dark ink`() {
        assertEquals(DARK_INK, vortxColors(VortXAccents.crimson, oled = false).onAccent)
    }

    @Test
    fun `VortX and Ember keep their own brand inks`() {
        assertEquals(Color(0xFF0F0D0A), vortxColors(VortXAccents.vortx, oled = false).onAccent)
        assertEquals(Color(0xFF1B110B), vortxColors(VortXAccents.ember, oled = true).onAccent)
    }

    @Test
    fun `an accent without a brand ink takes whichever ink reads better`() {
        val light = VortXAccent(VortXAccents.MATERIAL_YOU_ID, "Material You", Color(0xFFE24F5B), Color(0xFFFB6B76))
        val dark = VortXAccent(VortXAccents.MATERIAL_YOU_ID, "Material You", Color(0xFF2F4A8A), Color(0xFF3D5DA8))
        assertEquals(DARK_INK, vortxColors(light, oled = false).onAccent)
        assertEquals(LIGHT_INK, vortxColors(dark, oled = false).onAccent)
    }

    private fun contrast(a: Color, b: Color): Double = ThemeFileColor.contrast(rgb(a), rgb(b))

    private fun rgb(c: Color) = ThemeFileRgb((c.red * 255).roundToInt(), (c.green * 255).roundToInt(), (c.blue * 255).roundToInt())

    private companion object {
        val DARK_INK = Color(0xFF1A1A1C)
        val LIGHT_INK = Color(0xFFF7F7F5)
    }
}
