package com.vortx.android.player

import kotlin.math.abs

internal enum class PictureOutput { COLOUR, SHADE }

internal enum class PicturePreset {
    ORIGINAL, CINEMA, VIVID, NIGHT;

    fun values(output: PictureOutput): PictureValues = when (this) {
        ORIGINAL -> PictureValues()
        CINEMA -> if (output == PictureOutput.COLOUR) PictureValues(-3, 9, -4) else PictureValues(6, 9)
        VIVID -> if (output == PictureOutput.COLOUR) PictureValues(3, 12, 17) else PictureValues(0, -10)
        NIGHT -> if (output == PictureOutput.COLOUR) PictureValues(-16, -7, -10) else PictureValues(28, 14)
    }
}

/** Native colour controls or a separate dim/warmth layer under Media3 captions, never both. */
internal data class PictureValues(val first: Int = 0, val second: Int = 0, val third: Int = 0) {
    fun bounded(output: PictureOutput) = when (output) {
        PictureOutput.COLOUR -> PictureValues(first.coerceIn(-25, 25), second.coerceIn(-25, 25), third.coerceIn(-25, 25))
        PictureOutput.SHADE -> PictureValues(first.coerceIn(0, 40), second.coerceIn(-20, 20))
    }

    /** Compose a black dimmer over the requested filter into one translucent ARGB colour. */
    fun shade(): Int {
        val (dim, warmth) = bounded(PictureOutput.SHADE)
        val tint = abs(warmth) * (100 - dim)
        val alpha = dim * 100 + tint
        if (alpha == 0) return 0
        fun channel(value: Int) = value * tint / alpha
        val red = channel(if (warmth >= 0) 255 else 54)
        val green = channel(if (warmth >= 0) 145 else 155)
        val blue = channel(if (warmth >= 0) 45 else 255)
        return ((alpha * 255 / 10_000) shl 24) or (red shl 16) or (green shl 8) or blue
    }
}

internal class PictureVisit(
    val output: PictureOutput, private val current: () -> Boolean, private val write: (PictureValues) -> Boolean,
) {
    var values = PictureValues()
        private set
    private var closed = false
    private var needsConfirmation = false

    fun change(next: PictureValues): Boolean {
        if (closed || !current()) return false
        val safe = next.bounded(output)
        if (safe == values && !needsConfirmation) return true
        // A rejected write may also fail to roll back. Retry even an apparently unchanged reset.
        needsConfirmation = !write(safe)
        if (needsConfirmation) return false
        values = safe
        return true
    }

    fun close() {
        if (closed) return
        closed = true
        if ((values != PictureValues() || needsConfirmation) && write(PictureValues())) values = PictureValues()
    }
}

/** Only these three numeric properties are writable. On rejection roll back even partial writes. */
internal class NativePicture(
    private val read: (String) -> Int?, private val write: (String, Int) -> Unit,
) {
    private val names = listOf("brightness", "contrast", "saturation")
    private var original: List<Int>? = null

    private fun snapshot(): List<Int>? = runCatching { names.map { read(it) ?: return null } }.getOrNull()
    private fun set(values: List<Int>): Boolean {
        var written = true
        names.forEachIndexed { i, name ->
            try { write(name, values[i]) } catch (_: Exception) { written = false }
        }
        return written && snapshot() == values
    }

    fun apply(values: PictureValues): Boolean {
        if (values == PictureValues()) {
            // A disappearing decoder can lose read-back before its properties stop accepting writes.
            val restore = original ?: return true
            if (!set(restore)) return false
            original = null
            return true
        }
        val prior = snapshot() ?: return false
        val target = values.bounded(PictureOutput.COLOUR).run { listOf(first, second, third) }
        if (!set(target)) {
            if (!set(prior) && original == null) original = prior
            return false
        }
        if (original == null) original = prior
        return true
    }
}
