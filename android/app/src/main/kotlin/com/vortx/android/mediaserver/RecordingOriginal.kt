package com.vortx.android.mediaserver

import java.nio.ByteBuffer

/**
 * Supported recording subset: fast-start ISO BMFF with one self-contained, non-fragmented mdat.
 * Walk every track and its actual sample description, never a substring search or a file extension.
 * No encrypted entries, external references, sample groups, auxiliary encryption tables or unknown tracks.
 */
internal object RecordingOriginal {
    const val PREFIX_LIMIT = 2 * 1024 * 1024

    fun clear(prefix: ByteArray, size: Long, durationMs: Long): Boolean {
        if (size <= 0 || prefix.size !in 1..PREFIX_LIMIT || prefix.size > size || durationMs !in 1..86_400_000L) return false
        return runCatching { Reader(ByteBuffer.wrap(prefix)).inspect(size, durationMs) }.getOrDefault(false)
    }

    private class Box(val type: String, val start: Int, val end: Int) {
        val length get() = end - start
    }

    private class Reader(val data: ByteBuffer) {
        private var remaining = 256
        private fun word(at: Int) = data.getInt(at).toLong() and 0xffff_ffffL
        private fun tag(at: Int) = String(data.array(), at, 4, Charsets.US_ASCII)

        private fun box(at: Int, end: Int): Box {
            check(--remaining >= 0 && end - at >= 8)
            val length = word(at)
            check(length in 8L..(end - at).toLong())
            return Box(tag(at + 4), at + 8, at + length.toInt())
        }

        private fun Box.children(skip: Int, vararg allowed: String): List<Box> {
            check(skip in 0..length)
            var position = start + skip
            val children = mutableListOf<Box>()
            while (position < end) {
                val child = box(position, end)
                check(child.type in allowed)
                children.add(child)
                position = child.end
            }
            return children
        }

        private fun List<Box>.one(type: String) = single { it.type == type }

        fun inspect(size: Long, durationMs: Long): Boolean {
            val brand = box(0, data.limit())
            check(brand.type == "ftyp" && brand.length >= 8 && brand.length % 4 == 0 &&
                tag(brand.start) in setOf("isom", "mp41", "mp42", "iso2", "iso6"))
            var at = brand.end
            var movie: Box? = null
            while (tag(at + 4) != "mdat") {
                val next = box(at, data.limit())
                when (next.type) {
                    "free" -> Unit
                    "moov" -> { check(movie == null); movie = next }
                    else -> return false
                }
                at = next.end
            }
            val wide = word(at) == 1L
            val payload = at + if (wide) 16 else 8
            check(payload < size && (if (wide) data.getLong(at + 8) else word(at)) == size - at)
            val children = checkNotNull(movie).children(0, "mvhd", "trak", "udta", "free")
            val header = children.one("mvhd")
            check(header.length >= 100 && word(header.start) == 0L)
            val scale = word(header.start + 12)
            check(scale > 0 && word(header.start + 16) * 1000 == durationMs * scale)
            val tracks = children.filter { it.type == "trak" }
            check(tracks.size in 1..8)
            return tracks.map { track(it, payload.toLong(), size) }.count { it == "vide" } == 1
        }

        private fun track(track: Box, payload: Long, size: Long): String {
            val boxes = track.children(0, "tkhd", "mdia", "edts", "udta")
            check(boxes.one("tkhd").length >= 84)
            val media = boxes.one("mdia").children(0, "mdhd", "hdlr", "minf")
            check(media.one("mdhd").length >= 24)
            val handler = media.one("hdlr")
            check(handler.length >= 24)
            val kind = tag(handler.start + 8)
            check(kind == "vide" || kind == "soun")
            val info = media.one("minf").children(0, "vmhd", "smhd", "dinf", "stbl")
            info.one(if (kind == "vide") "vmhd" else "smhd")
            val refs = info.one("dinf").children(0, "dref").single()
            val reference = singleEntry(refs)
            check(reference.type == "url " && reference.length == 4 && word(reference.start) == 1L)
            val table = info.one("stbl").children(0, "stsd", "stts", "ctts", "stss", "stsc", "stsz", "stco", "co64", "sdtp")
            val entry = singleEntry(table.one("stsd"))
            check(entry.length >= 10 && data.getShort(entry.start + 6).toInt() == 1)
            if (kind == "vide") {
                check(entry.type == "avc1")
                val avc = entry.children(78, "avcC", "pasp", "btrt", "colr", "clap").one("avcC")
                check(avc.length >= 7 && data.get(avc.start).toInt() == 1)
            } else {
                check(entry.type == "mp4a" && data.getShort(entry.start + 8).toInt() == 0)
                check(entry.children(28, "esds", "btrt").one("esds").length >= 8)
            }
            // A sole allowed description is meaningful only if every chunk selects it.
            val mapping = table.one("stsc")
            checkEntries(mapping, 12)
            check(word(mapping.start + 8) == 1L)
            for (at in mapping.start + 8 until mapping.end step 12) check(word(at + 8) == 1L && word(at + 4) > 0)
            val chunks = table.single { it.type == "stco" || it.type == "co64" }
            val width = if (chunks.type == "stco") 4 else 8
            checkEntries(chunks, width)
            val sizes = table.one("stsz")
            check(sizes.length >= 12 && word(sizes.start) == 0L)
            val fixed = word(sizes.start + 4)
            val total = word(sizes.start + 8)
            check(total in 1L..2_000_000L && sizes.length.toLong() == 12L + (if (fixed == 0L) 4 * total else 0L))
            val timing = table.one("stts")
            checkEntries(timing, 8)
            var timed = 0L
            for (at in timing.start + 8 until timing.end step 8) {
                check(word(at) > 0 && word(at + 4) > 0)
                timed += word(at)
            }
            check(timed == total)
            var map = mapping.start + 8
            var sample = 0L
            var lower = payload
            var index = 1L
            for (at in chunks.start + 8 until chunks.end step width) {
                if (index > 1 && map + 12 < mapping.end && word(map + 12) == index) map += 12
                if (map + 12 < mapping.end) check(word(map + 12) > index)
                val position = if (width == 4) word(at) else data.getLong(at)
                val count = word(map + 4)
                check(position in lower until size && count <= total - sample)
                var bytes = fixed * count
                if (fixed == 0L) for (i in sample until sample + count) {
                    val length = word(sizes.start + 12 + i.toInt() * 4)
                    check(length > 0L)
                    bytes += length
                }
                check(bytes <= size - position)
                lower = position + bytes
                sample += count
                index++
            }
            check(map + 12 == mapping.end && sample == total)
            return kind
        }

        private fun checkEntries(box: Box, stride: Int) {
            check(box.length >= 8 + stride && word(box.start) == 0L &&
                word(box.start + 4) * stride == (box.length - 8).toLong())
        }

        private fun singleEntry(parent: Box): Box {
            check(parent.length >= 16 && word(parent.start) == 0L && word(parent.start + 4) == 1L)
            return box(parent.start + 8, parent.end).also { check(it.end == parent.end) }
        }
    }
}
