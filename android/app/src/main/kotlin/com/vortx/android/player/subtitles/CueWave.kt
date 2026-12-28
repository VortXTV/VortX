package com.vortx.android.player.subtitles

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs

/** A viewer-chosen, seekable 16-bit PCM WAV starting at video zero. Read at most a 64 KiB header
 * and ten seconds of real samples. No media player, microphone, network or decoder is involved. */
internal object CueWave {
    const val BINS = 200
    private const val MAX_HEADER = 65_536L
    private const val MILLIS_PER_BIN = CueWindow.LENGTH_MS / BINS

    fun read(
        window: CueWindow, length: Long, current: () -> Boolean,
        readAt: (Long, ByteBuffer) -> Int,
    ): FloatArray? {
        if (window.startMs !in 0L..SubtitleReferencePresentationCore.maximumEndMs ||
            length !in 44L..0xffff_ffffL + 8) return null
        val buffer = ByteBuffer.allocate(8192).order(ByteOrder.LITTLE_ENDIAN)
        fun fetch(offset: Long, bytes: Int): Boolean {
            buffer.clear().limit(bytes)
            while (buffer.hasRemaining()) {
                if (!current() || readAt(offset + buffer.position(), buffer) <= 0) return false
            }
            buffer.flip()
            return true
        }
        fun u32(index: Int) = buffer.getInt(index).toLong() and 0xffff_ffffL
        if (!fetch(0, 12) || buffer.getInt(0) != 0x46464952 || u32(4) + 8 != length ||
            buffer.getInt(8) != 0x45564157) return null // RIFF … WAVE
        var pos = 12L
        var rate = 0
        var frame = 0
        var data = 0L
        var size = 0L
        while (pos + 8 <= minOf(length, MAX_HEADER)) {
            if (!fetch(pos, 8)) return null
            val tag = buffer.getInt(0)
            val bytes = u32(4)
            pos += 8
            if (pos + bytes > length) return null
            when (tag) {
                0x20746d66 -> { // fmt
                    if (rate != 0 || bytes !in 16L..40L || pos + bytes > MAX_HEADER || !fetch(pos, 16)) return null
                    if (buffer.getShort(0).toInt() != 1 || buffer.getShort(14).toInt() != 16) return null
                    val channels = buffer.getShort(2).toInt()
                    frame = channels * 2
                    rate = buffer.getInt(4)
                    if (channels !in 1..2 || rate !in 8_000..96_000 || buffer.getInt(8) != rate * frame ||
                        buffer.getShort(12).toInt() != frame) return null
                }
                0x61746164 -> { // data
                    if (rate == 0 || bytes % frame != 0L) return null
                    data = pos
                    size = bytes
                    break
                }
            }
            pos += bytes + (bytes and 1L)
        }
        if (data == 0L || size == 0L || !current()) return null
        val first = window.startMs * rate / 1000
        val frames = minOf(size / frame - first, CueWindow.LENGTH_MS * rate / 1000)
        if (frames <= 0) return null
        val peaks = FloatArray(BINS)
        var done = 0L
        while (done < frames) {
            val count = minOf(frames - done, buffer.capacity().toLong() / frame).toInt()
            if (!fetch(data + (first + done) * frame, count * frame)) return null
            repeat(count) {
                val bin = ((done + it) * 1000 / (rate * MILLIS_PER_BIN)).toInt()
                var peak = abs(buffer.short.toInt())
                if (frame == 4) peak = maxOf(peak, abs(buffer.short.toInt()))
                peaks[bin] = maxOf(peaks[bin], peak / 32768f)
            }
            done += count
        }
        return peaks.takeIf { current() }
    }
}
