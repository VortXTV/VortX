package com.vortx.android.player

import java.nio.ByteBuffer

/** Container signalling only. No frame payload, enhancement type or display behaviour is inferred. */
data class DolbyVisionInput(
    val profile: Int, val level: Int, val base: Boolean? = null, val enhancement: Boolean? = null, val rpu: Boolean? = null,
    val baseCompatibilityId: Int? = null, val metadataCompression: Int? = null,
)

internal fun declaredDolbyVision(profile: Int, level: Int): DolbyVisionInput? =
    if (profile in setOf(4, 5, 7, 8, 9, 10) && level in 1..13) DolbyVisionInput(profile, level) else null

private val videoCodec = Regex("""(dvhe|dvh1|dvav|dva1|dav1)\.([0-9]{2})\.([0-9]{2})""")

internal fun dolbyVisionCodec(codecs: String?): DolbyVisionInput? {
    val values = videoCodec.matchEntire(codecs?.takeIf { it.length == 10 } ?: return null)?.groupValues ?: return null
    val profile = values[2].toInt()
    if (when (profile) {
        9 -> values[1] !in listOf("dvav", "dva1")
        10 -> values[1] != "dav1"
        else -> values[1] !in listOf("dvhe", "dvh1")
    }) return null
    return declaredDolbyVision(profile, values[3].toInt())
}

/**
 * One progressive load. Observe existing MP4 header reads only through the first complete fast-start
 * moov. A seek, replacement extractor, unfamiliar layout or second video track makes the declaration
 * unavailable. Reader-owned arrays never escape a callback. No sample, key or auxiliary data is read.
 */
internal class Mp4DolbyVision {
    private var attached = false
    @Volatile var reading = false
        private set
    private var published: Pair<Int, DolbyVisionInput>? = null
    private var candidate: Pair<Int, DolbyVisionInput>? = null
    private val ids = mutableSetOf<Int>()
    private var track = 0
    private var video = false
    private var handlerSeen = false
    private var descriptionSeen = false
    private val ends = LongArray(6)
    private var depth = 0
    private var next = 0L
    private var consumed = 0L
    private var boxes = 0
    private var payload = ""
    private var payloadLength = 0

    @Synchronized fun attach(mp4: Boolean): Boolean {
        if (attached || !mp4) { retire(); return false }
        attached = true
        reading = true
        return true
    }

    @Synchronized fun retire() {
        attached = true
        reading = false
        published = null
        candidate = null
        ids.clear()
    }

    @Synchronized fun seek(position: Long) {
        if (reading && (next != 0L || position != 0L)) retire()
    }

    @Synchronized fun match(id: String?, codec: DolbyVisionInput): DolbyVisionInput? {
        val (trackId, facts) = published ?: return null
        return facts.takeIf { id == trackId.toString() && codec.profile == facts.profile && codec.level == facts.level }
    }

    @Synchronized fun read(position: Long, bytes: ByteArray, offset: Int, length: Int) {
        if (!reading) return
        try {
            require(length > 0 && ++boxes <= 4096 && position in consumed..next)
            consumed = position
            closeContainers()
            if (!reading) return
            if (position < next) {
                // An ordinary payload (e.g. ftyp) or a child of a skipped container. Never inspect it.
                require(length <= next - position)
                consumed += length
                closeContainers()
                return
            }
            require(length <= 262144)
            val data = ByteBuffer.wrap(bytes, offset, length).slice()
            if (payload.isNotEmpty()) {
                require(length == payloadLength)
                when (payload) {
                    "tkhd" -> {
                        require(track == 0 && ids.size < 128)
                        val version = data.get(0).toInt()
                        require(version == 0 && length == 84 || version == 1 && length == 96)
                        track = data.getInt(if (version == 0) 12 else 20)
                        require(track > 0 && ids.add(track))
                    }
                    "hdlr" -> {
                        require(track > 0 && !handlerSeen && length >= 24 && data.getInt(0) == 0)
                        handlerSeen = true
                        video = data.type(8) == "vide"
                        if (video) require(candidate == null)
                    }
                    "stsd" -> {
                        require(video && !descriptionSeen)
                        descriptionSeen = true
                        candidate = track to description(data)
                    }
                }
                payload = ""
                next += length
            } else {
                require(length == 8)
                val size = data.getInt(0)
                val type = data.type(4)
                val end = next + size
                require(size >= 8 && end <= 32L * 1024L * 1024L && (depth == 0 || end <= ends[depth]))
                if (next == 0L) require(type == "ftyp" && size >= 16)
                when {
                    type == "mdat" || type == "moof" || type == "mvex" -> retire()
                    type == "moov" && depth == 0 || type == "trak" && depth == 1 ||
                        type == "mdia" && depth == 2 || type == "minf" && depth == 3 ||
                        type == "stbl" && depth == 4 -> {
                        require(size >= 16)
                        ends[++depth] = end
                        next += 8
                    }
                    type == "tkhd" && depth == 2 || type == "hdlr" && depth == 3 ||
                        type == "stsd" && depth == 5 && video -> {
                        require(size > 8)
                        payload = type
                        payloadLength = size - 8
                        next += 8
                    }
                    else -> next = end
                }
            }
            consumed = position + length
            closeContainers()
        } catch (_: RuntimeException) { retire() }
    }

    // A skipped leaf can end the moov. Its header alone is never a receipt for the declared end.
    @Synchronized fun consumedThrough(position: Long) {
        if (!reading) return
        try {
            require(position in consumed..next)
            consumed = position
            closeContainers()
        } catch (_: RuntimeException) { retire() }
    }

    private fun closeContainers() {
        if (consumed != next) return
        while (reading && depth > 0 && next == ends[depth]) {
            if (depth == 2) {
                require(track > 0 && handlerSeen && (!video || descriptionSeen))
                track = 0
                handlerSeen = false
                video = false
                descriptionSeen = false
            }
            if (--depth == 0) {
                published = candidate
                reading = false
                ids.clear()
            }
        }
    }

    /** ISO BMFF stsd payload. One clear visual entry, and exactly one complete Dolby configuration. */
    private fun description(data: ByteBuffer): DolbyVisionInput {
        require(data.getInt(0) == 0 && data.getInt(4) == 1 && data.getInt(8) == data.limit() - 8)
        require(data.getShort(22).toInt() == 1) // only the first data reference is understood
        val coding = data.type(12)
        require(coding in listOf("hvc1", "hev1", "dvh1", "dvhe", "avc1", "avc3", "dvav", "dva1", "av01", "dav1"))
        var at = 8 + 86 // entry count/header, then the full VisualSampleEntry including its size and fourcc
        var result: DolbyVisionInput? = null
        var children = 0
        while (at < data.limit()) {
            val size = data.getInt(at)
            require(size in 8..(data.limit() - at) && ++children <= 64)
            when (val type = data.type(at + 4)) {
                "sinf", "dvwC" -> error("unsupported entry")
                "dvcC", "dvvC" -> {
                    require(result == null && size == 32 && data.getShort(at + 8).toInt() == 0x100)
                    val flags = data.getShort(at + 10).toInt() and 65535
                    val declaration = requireNotNull(declaredDolbyVision(flags ushr 9, (flags ushr 3) and 63))
                    val expectsDvcC = declaration.profile <= 7
                    require((type == "dvcC") == expectsDvcC)
                    require(when (declaration.profile) {
                        9 -> coding in listOf("avc1", "avc3", "dvav", "dva1")
                        10 -> coding in listOf("av01", "dav1")
                        else -> coding in listOf("hvc1", "hev1", "dvh1", "dvhe")
                    })
                    // dvcC/dvvC carries a four-bit base signal ID and a two-bit metadata compression
                    // field. Neither of these identifies an enhancement type or a mapping version.
                    val signalling = data.get(at + 12).toInt() and 255
                    require((signalling and 3) == 0 && (13..31).all { data.get(at + it).toInt() == 0 })
                    val base = (flags and 1) != 0
                    val rpu = (flags and 4) != 0
                    result = declaration.copy(base = base, enhancement = (flags and 2) != 0, rpu = rpu,
                        baseCompatibilityId = (signalling ushr 4).takeIf { base && it != 0 },
                        metadataCompression = ((signalling ushr 2) and 3).takeIf { rpu && (it == 1 || it == 3) })
                }
            }
            at += size
        }
        return requireNotNull(result)
    }

    private fun ByteBuffer.type(at: Int): String {
        require(at >= 0 && at <= limit() - 4)
        return String(array(), arrayOffset() + at, 4, Charsets.US_ASCII)
    }
}
