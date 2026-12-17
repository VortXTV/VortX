package com.vortx.android.player.extras

import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.drawscope.CanvasDrawScope
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.DrawStyle
import androidx.compose.ui.graphics.luminance
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SeekBarContrastTest {
    private val accent = Color(0xFF975108)
    private val band = Color(0xFF80D7F9)
    private data class Mark(val color: Color, val center: Offset, val width: Float)

    // Exercise the production canvas code while recording geometry without a GPU or Android display.
    private class Rail : DrawScope by CanvasDrawScope() {
        override val size = Size(1000f, 30f)
        val bars = mutableListOf<Mark>()
        val circles = mutableListOf<Mark>()
        val ticks = mutableListOf<Mark>()
        override fun drawRoundRect(
            color: Color, topLeft: Offset, size: Size, cornerRadius: CornerRadius, style: DrawStyle,
            alpha: Float, colorFilter: ColorFilter?, blendMode: BlendMode,
        ) {
            bars += Mark(color, topLeft + Offset(size.width / 2, size.height / 2), size.width)
        }
        override fun drawCircle(
            color: Color, radius: Float, center: Offset, alpha: Float, style: DrawStyle,
            colorFilter: ColorFilter?, blendMode: BlendMode,
        ) {
            circles += Mark(color, center, 2 * radius)
        }
        override fun drawLine(
            color: Color, start: Offset, end: Offset, strokeWidth: Float, cap: StrokeCap,
            pathEffect: PathEffect?, alpha: Float, colorFilter: ColorFilter?, blendMode: BlendMode,
        ) {
            ticks += Mark(color, (start + end) / 2f, strokeWidth)
        }
    }

    @Test
    fun overlaysKeepTheirPositionsAndTheThumbStaysOnTop() {
        val rail = Rail()
        rail.drawScrubber(SeekBarStyle.CLASSIC, 0.0, .25f, .55f, 100.0, accent,
            listOf(0.0, 75.0, 100.0), listOf(SkipBand(30.0, 40.0, band, "intro")))
        val buffered = rail.bars.single { it.color == Color.White.copy(alpha = .78f) }
        assertEquals(400f, buffered.center.x, .01f)
        assertEquals(300f, buffered.width, .01f)
        val segment = rail.bars.last()
        assertEquals(band.copy(alpha = .90f), segment.color)
        assertEquals(350f, segment.center.x, .01f)
        assertEquals(100f, segment.width, .01f)
        assertEquals(750f, rail.ticks.last().center.x, .01f)
        val thumb = rail.circles.last()
        assertEquals(Color.White, thumb.color)
        assertEquals(Offset(250f, 15f), thumb.center)
        assertTrue(rail.circles.any { it.color.red == 0f && it.width > thumb.width && it.center.y > thumb.center.y })
    }

    @Test
    fun remainingAndPlayedHaveLocalContrastOnBlackAndWhiteFrames() {
        for (profile in listOf(Color.Black, accent, Color.Blue, Color.Yellow, Color.White)) {
            val rail = Rail()
            rail.drawScrubber(SeekBarStyle.CLASSIC, 0.0, .25f, .10f, 100.0, profile, emptyList(), emptyList())
            val lifted = rail.bars.first()
            val played = rail.bars.last()
            val remaining = rail.bars.single { it.color == Color.White.copy(alpha = .52f) }
            assertTrue(lifted.center.y > remaining.center.y)
            assertEquals(250f, played.width, .01f)
            assertTrue(played.color.luminance() >= profile.luminance())
            if (profile == accent) assertTrue(played.color.red > played.color.green && played.color.green > played.color.blue)
            for (background in listOf(Color.Black, Color.White)) {
                val edge = lifted.color.compositeOver(background)
                for (mark in listOf(played, remaining)) {
                    val contrast = (mark.color.compositeOver(edge).luminance() + .05f) / (edge.luminance() + .05f)
                    assertTrue("Rail contrast was $contrast on $background", contrast >= 3f)
                }
            }
        }
    }

    @Test
    fun movingAndDiscreteStylesShareMarkersAndProtectTheRail() {
        for (style in SeekBarStyle.entries - setOf(SeekBarStyle.WAVE, SeekBarStyle.HEARTBEAT,
            SeekBarStyle.RIBBON, SeekBarStyle.GRADIENT)) {
            val rail = Rail()
            rail.drawScrubber(style, 0.0, .25f, 0f, 100.0, accent, emptyList(), emptyList())
            val marks = if (style == SeekBarStyle.DOTS) rail.circles else rail.bars
            val i = marks.indexOfFirst { it.color == Color.White.copy(alpha = .52f) }
            assertTrue("Missing $style rail", i > 0)
            assertTrue(marks[i - 1].center.y > marks[i].center.y)
            assertEquals(Offset(250f, 15f), rail.circles.last().center)
        }
    }
}
