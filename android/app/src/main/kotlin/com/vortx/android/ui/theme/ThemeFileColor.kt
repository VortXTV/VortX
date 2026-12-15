package com.vortx.android.ui.theme

import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

/** One sRGB colour in whole 0 to 255 channels, the only form a theme file's colours take. */
data class ThemeFileRgb(val r: Int, val g: Int, val b: Int)

/**
 * The colour maths behind the theme file contrast floors. Integers in and integers out, with the rounding spelt out,
 * so every device lands on the same hex digits: the Apple (ThemeFileColor.swift) and web (themeFile.ts) twins do the
 * same sums in the same order, and the shared fixture holds vectors for each step. Plain Kotlin, no android.graphics,
 * so it runs the same in unit tests.
 */
object ThemeFileColor {
    private val SHORT = Regex("#[0-9a-fA-F]{3}")
    private val LONG = Regex("#[0-9a-fA-F]{6}")

    /** `#RGB` or `#RRGGBB` in any case; anything else (names, alpha, spaces) is null. */
    fun parse(value: String): ThemeFileRgb? {
        if (SHORT.matches(value)) {
            val d = value.substring(1).map { Character.digit(it, 16) * 17 }
            return ThemeFileRgb(d[0], d[1], d[2])
        }
        if (!LONG.matches(value)) return null
        return ThemeFileRgb(value.substring(1, 3).toInt(16), value.substring(3, 5).toInt(16), value.substring(5, 7).toInt(16))
    }

    /** `#RRGGBB` in upper case. */
    fun hex(c: ThemeFileRgb): String = "#%02X%02X%02X".format(java.util.Locale.ROOT, c.r, c.g, c.b)

    private fun linear(channel: Int): Double {
        val s = channel / 255.0
        return if (s <= 0.04045) s / 12.92 else ((s + 0.055) / 1.055).pow(2.4)
    }

    private fun luminance(c: ThemeFileRgb) = 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)

    /** The WCAG 2 contrast ratio, 1 to 21. */
    fun contrast(a: ThemeFileRgb, b: ThemeFileRgb): Double {
        val la = luminance(a)
        val lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /** [steps] fiftieths of the way to white (or black), rounded half up in whole numbers. */
    fun mix(c: ThemeFileRgb, towardWhite: Boolean, steps: Int): ThemeFileRgb {
        fun channel(v: Int) = if (towardWhite) v + ((255 - v) * steps + 25) / 50 else v - (v * steps + 25) / 50
        return ThemeFileRgb(channel(c.r), channel(c.g), channel(c.b))
    }

    /** The first colour from [c] itself toward white (or black), in fiftieths, that passes; white (or black) at worst. */
    fun adjust(c: ThemeFileRgb, towardWhite: Boolean, passes: (ThemeFileRgb) -> Boolean): ThemeFileRgb {
        for (steps in 0..50) {
            val candidate = mix(c, towardWhite, steps)
            if (passes(candidate)) return candidate
        }
        return mix(c, towardWhite, 50)
    }

    /**
     * A dark surface at [brightness] (0 to 1) carrying the accent's hue at half its saturation, capped at 0.34: the
     * generator behind the tinted chrome, in plain maths so every device agrees.
     */
    fun tintedDark(accent: ThemeFileRgb, brightness: Double): ThemeFileRgb {
        val (r, g, b) = accent
        val maxChannel = maxOf(r, g, b)
        val delta = maxChannel - minOf(r, g, b)
        val saturation = if (maxChannel == 0) 0.0 else delta.toDouble() / maxChannel
        var hue = 0.0
        if (delta != 0) {
            hue = when (maxChannel) {
                r -> ((g - b).toDouble() / delta).let { if (it < 0) it + 6 else it }
                g -> (b - r).toDouble() / delta + 2
                else -> (r - g).toDouble() / delta + 4
            }
        }
        val chroma = brightness * min(saturation * 0.5, 0.34)
        val x = chroma * (1 - abs(hue - 2 * floor(hue / 2) - 1))
        val m = brightness - chroma
        val sextants = listOf(
            Triple(chroma, x, 0.0), Triple(x, chroma, 0.0), Triple(0.0, chroma, x),
            Triple(0.0, x, chroma), Triple(x, 0.0, chroma), Triple(chroma, 0.0, x),
        )
        val (r1, g1, b1) = sextants[floor(hue).toInt()]
        fun to255(v: Double) = floor((v + m) * 255 + 0.5).toInt()
        return ThemeFileRgb(to255(r1), to255(g1), to255(b1))
    }
}
