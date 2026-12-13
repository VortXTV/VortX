package com.vortx.android.ui.badges

import kotlin.math.*

/** Opaque 24-bit sRGB, independent of Android so the shared vectors run on the JVM. */
internal data class BadgeLook(val plate: Int, val ink: Int, val edge: Int, val note: String? = null)

private const val CREAM = 0xF6F1E9
private const val BLACK = 0x0E0C0A
private val quality = BadgeLook(CREAM, BLACK, CREAM)
private val plain = BadgeLook(BLACK, CREAM, 0x464340)
private val warning = BadgeLook(0x3D0F15, 0xFFC9CD, 0xD9434F)
private val slots = listOf("range", "audio", "sourceType", "codec", "size", "seeders", "languages")
private val status = listOf(0xF07A85, 0xDE4856, 0xE0533D, 0xF2A83B, 0x4CC473, 0x7AD48D).map { lch(it).h }
private fun gap(a: Double, b: Double) = abs(a - b).let { min(it, 360.0 - it) }
private fun channel(rgb: Int, shift: Int) = (rgb shr shift and 255) / 255.0
private fun linear(v: Double) = if (v <= .04045) v / 12.92 else ((v + .055) / 1.055).pow(2.4)
private fun luminance(rgb: Int) = .2126 * linear(channel(rgb, 16)) +
    .7152 * linear(channel(rgb, 8)) + .0722 * linear(channel(rgb, 0))

internal fun badgeContrast(a: Int, b: Int): Double {
    val x = luminance(a) + .05
    val y = luminance(b) + .05
    return max(x, y) / min(x, y)
}

internal fun badgeMix(top: Int, alpha: Double, bottom: Int): Int {
    fun mix(i: Int) = ((channel(top, i) * alpha + channel(bottom, i) * (1 - alpha)) * 255).roundToInt()
    return (mix(16) shl 16) or (mix(8) shl 8) or mix(0)
}

private data class Hue(val c: Double, val h: Double)
private fun lch(rgb: Int): Hue {
    val r = linear(channel(rgb, 16))
    val g = linear(channel(rgb, 8))
    val b = linear(channel(rgb, 0))
    val l = Math.cbrt(.4122214708 * r + .5363325363 * g + .0514459929 * b)
    val m = Math.cbrt(.2119034982 * r + .6806995451 * g + .1073969566 * b)
    val s = Math.cbrt(.0883024619 * r + .2817188376 * g + .6299787005 * b)
    val x = 1.9779984951 * l - 2.4285922050 * m + .4505937099 * s
    val y = .0259040371 * l + .7827717662 * m - .8086757660 * s
    val chroma = hypot(x, y)
    return if (chroma < .000001) Hue(0.0, 0.0) else Hue(chroma, (Math.toDegrees(atan2(y, x)) + 360) % 360)
}

private fun rgb(lightness: Double, chroma: Double, hue: Double): Int {
    fun gamma(value: Double): Int {
        val v = value.coerceIn(0.0, 1.0)
        return ((if (v <= .0031308) 12.92 * v else 1.055 * v.pow(1 / 2.4) - .055) * 255).roundToInt()
    }
    var c = chroma
    while (true) {
        val a = c * cos(Math.toRadians(hue))
        val b = c * sin(Math.toRadians(hue))
        val l = (lightness + .3963377774 * a + .2158037573 * b).pow(3)
        val m = (lightness - .1055613458 * a - .0638541728 * b).pow(3)
        val s = (lightness - .0894841775 * a - 1.2914855480 * b).pow(3)
        val red = 4.0767416621 * l - 3.3077115913 * m + .2309699292 * s
        val green = -1.2684380046 * l + 2.6097574011 * m - .3413193965 * s
        val blue = -.0041960863 * l - .7034186147 * m + 1.7076147010 * s
        if (c == 0.0 || (minOf(red, green, blue) >= -.0001 && maxOf(red, green, blue) <= 1.0001)) {
            return (gamma(red) shl 16) or (gamma(green) shl 8) or gamma(blue)
        }
        c = max(0.0, c - .002)
    }
}

private fun ink(plate: Int, preferred: Int) = intArrayOf(preferred, CREAM, 0x0F0D0A, 0xFFFFFF, 0)
    .first { badgeContrast(it, plate) >= 4.5 }

internal class BadgePalette(private val accent: Int) {
    private val h0 = lch(accent).h
    // Cut the status and accent bands out of the wheel, merging overlaps as we walk it.
    private val arcs = buildList {
        val cuts = status.map { it to 25.0 } + (h0 to 20.0)
        var start = 0.0
        for ((lo, hi) in cuts.flatMap { (h, width) ->
            listOf(h - 360, h, h + 360).map { it - width to it + width }
        }.sortedBy { it.first }) {
            if (lo >= 360) break
            if (lo > start) add(start to lo)
            start = max(start, hi)
        }
        if (start < 360) add(start to 360.0)
    }
    private val length = arcs.sumOf { (lo, hi) -> hi - lo }
    private fun angle(category: String): Double {
        val index = slots.indexOf(if (category == "direct") "sourceType" else category)
        require(index >= 0)
        var distance = (h0 / 360.0 * length + ((3 * index) % 7 + .5) * length / 7) % length
        for ((lo, hi) in arcs) {
            if (distance <= hi - lo) return lo + distance
            distance -= hi - lo
        }
        return arcs.first().first
    }

    private fun coloured(h: Double, glass: Boolean, custom: Double?, note: String?): BadgeLook {
        val lightness = if (glass) .25 else .36
        val c = min(custom ?: 1.0, if (glass) .041 else .06)
        var plate = rgb(lightness, c, h)
        if (custom == null) {
            // sRGB rounding can put the actual plate back into a reserved band.
            for (step in 0 until 720) {
                val rounded = lch(plate).h
                if (arcs.any { rounded > it.first && rounded < it.second }) break
                val shift = (1 + step / 2) * if (step % 2 == 0) .5 else -.5
                plate = rgb(lightness, c, h + shift)
            }
        }
        return BadgeLook(plate, ink(plate, rgb(.94, min(.035, c), h)), rgb(.68, min(custom ?: 1.0, .11), h), note)
    }

    fun tint(category: String, glass: Boolean = false): BadgeLook =
        if (category == "quality") quality else coloured(angle(category), glass, null, null)

    fun custom(category: String, value: String, glass: Boolean = false): BadgeLook? {
        if (category !in badgeCategories || !badgeHex.matches(value)) return null
        val (c, h) = lch(value.drop(1).toInt(16))
        val note = when {
            c < .02 -> null
            status.any { gap(h, it) <= 25 } -> "status"
            gap(h, h0) <= 20 -> "vortxColour"
            else -> null
        }
        if (category == "quality") {
            val plate = rgb(.90, min(.07, c), h)
            return BadgeLook(plate, ink(plate, BLACK), plate, note)
        }
        return coloured(h, glass, c, note)
    }

    fun cached(surface: Int): BadgeLook {
        val plate = badgeMix(accent, .22, surface)
        // White or black always clears 4.5 even for a dynamic accent.
        return BadgeLook(plate, intArrayOf(CREAM, 0xFFFFFF, 0x0F0D0A, 0).first { badgeContrast(it, plate) >= 4.5 }, accent)
    }

    fun look(category: String, prefs: BadgePreferences, surface: Int): BadgeLook = when {
        category == "warning" -> warning
        category == "cached" -> cached(surface)
        prefs.style == "tinted" -> prefs.tints[category]?.let { custom(category, it) } ?: tint(category)
        category == "quality" -> quality
        else -> plain
    }
}
