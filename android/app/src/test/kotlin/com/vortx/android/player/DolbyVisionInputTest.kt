package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.TrackGroup
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import androidx.media3.extractor.ExtractorInput
import com.vortx.android.player.subtitles.DolbyHeaderInput
import java.io.IOException
import java.lang.reflect.Proxy
import java.nio.ByteBuffer
import org.junit.Assert.*
import org.junit.Test

@UnstableApi
class DolbyVisionInputTest {
    private val codec = DolbyVisionInput(7, 6)
    private val dual = codec.copy(base = true, enhancement = true, rpu = true)

    // Header/payload boundaries and destination offsets match Mp4Extractor.readAtomHeader / readAtomPayload.
    private fun box(type: String, payload: List<ByteArray>): List<ByteArray> {
        val header = ByteBuffer.allocate(8).putInt(8 + payload.sumOf { it.size })
            .put(type.toByteArray(Charsets.US_ASCII)).array()
        return listOf(header) + payload
    }
    private fun leaf(type: String, payload: ByteArray) = box(type, listOf(payload))
    private val prefix = leaf("ftyp", "isom0000".toByteArray())
    private fun track(id: Int = 3, flags: Int = 7, coding: String = "dvh1", profile: Int = 7,
        extra: ByteArray = byteArrayOf(), version: Int = 0): List<ByteArray> {
        val header = ByteBuffer.allocate(if (version == 0) 84 else 96).put(0, version.toByte())
            .putInt(if (version == 0) 12 else 20, id)
        val handler = ByteBuffer.allocate(24).apply { position(8); put("vide".toByteArray()) }
        val desc = ByteBuffer.allocate(94 + 32 + extra.size).apply {
            putInt(0); putInt(1); putInt(capacity() - 8); put(coding.toByteArray()); putShort(22, 1)
            position(94)
            putInt(32); put((if (profile <= 7) "dvcC" else "dvvC").toByteArray())
            putShort(0x100); putShort(((profile shl 9) or (6 shl 3) or flags).toShort())
            position(126); put(extra)
        }
        val description = box("minf", box("stbl", leaf("stsd", desc.array())))
        return box("trak", leaf("tkhd", header.array()) +
            box("mdia", leaf("hdlr", handler.array()) + description))
    }

    private fun observe(parts: List<ByteArray>, observer: Mp4DolbyVision = Mp4DolbyVision()): Mp4DolbyVision {
        assertTrue(observer.attach(true))
        var offset = 0L
        for (part in parts) {
            observer.read(offset, part, 0, part.size)
            offset += part.size
        }
        return observer
    }

    @Test fun headerInputDelegatesExactlyOnceWithoutChangingBytesOrReadingMore() {
        val records = prefix + box("moov", track())
        val observer = Mp4DolbyVision()
        assertTrue(observer.attach(true))
        var position = 0L
        var calls = 0
        val failure = IOException("fixture")
        val upstream = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(ExtractorInput::class.java)) { _, method, args ->
            when (method.name) {
                "getPosition" -> position
                "readFully" -> {
                    requireNotNull(args)
                    val record = records.getOrNull(calls++)
                    if (record == null) {
                        if (args.size == 4 && args[3] == true) false else throw failure
                    } else {
                        assertEquals(record.size, args[2])
                        record.copyInto(args[0] as ByteArray, args[1] as Int)
                        position += record.size
                        if (args.size == 4) true else null
                    }
                }
                else -> error("Unexpected extra call " + method.name)
            }
        } as ExtractorInput
        val input = DolbyHeaderInput(upstream, observer)
        for ((index, record) in records.withIndex()) {
            val buffer = ByteArray(record.size + 16) { -1 }
            if (record.size == 8) assertTrue(input.readFully(buffer, 8, record.size, true))
            else input.readFully(buffer, 8, record.size)
            assertArrayEquals(record, buffer.copyOfRange(8, 8 + record.size))
            assertEquals(-1, buffer.first().toInt())
            assertEquals(-1, buffer.last().toInt())
            buffer.fill(0)
            if (index != records.lastIndex) assertNull(observer.match("3", codec))
        }
        assertFalse(observer.reading)
        assertEquals(dual, observer.match("3", codec))
        assertFalse(input.readFully(ByteArray(1), 0, 1, true))
        assertSame(failure, runCatching { input.readFully(ByteArray(1), 0, 1) }.exceptionOrNull())
        assertEquals(records.size + 2, calls)
    }

    @Test fun sameTrackNumbersAcrossPlayersNeverShareEvidenceOrInferItFromTheProfile() {
        val a = observe(prefix + box("moov", track()))
        val b = observe(prefix + box("moov", track(flags = 1, version = 1)))
        assertEquals(dual, a.match("3", codec))
        assertEquals(codec.copy(base = true, enhancement = false, rpu = false), b.match("3", codec))
        assertNull(a.match("03", codec))
        assertNull(a.match("3", codec.copy(level = 5)))
        assertNull(a.match("3", codec.copy(profile = 8)))
        assertFalse(a.attach(true))
        assertNull(a.match("3", codec))
        assertNotNull(b.match("3", codec))
        b.retire()
        assertNull(b.match("3", codec))
        val single = observe(prefix + box("moov", track(profile = 8, flags = 5)))
        assertEquals(DolbyVisionInput(8, 6, true, false, true), single.match("3", DolbyVisionInput(8, 6)))
    }

    @Test fun noSignatureSearchOrPartialFlagsOnAmbiguousProtectedOrUnsupportedInput() {
        val extra = ByteBuffer.allocate(8).putInt(8).put("sinf".toByteArray()).array()
        val entries = listOf(track() + track(), track() + track(id = 4), track(id = 0),
            track(coding = "encv"), track(extra = extra), track(coding = "av01"),
            track(extra = track().last().copyOfRange(94, 126)), track() + leaf("mvex", ByteArray(8)),
            track().also { it.last()[99] = 0 }, track().also { it.last()[102] = 2 },
            track().also { it.last()[125] = 1 }, track().also { it.last()[7] = 2 },
            track().also { ByteBuffer.wrap(it.last()).putInt(94, Int.MAX_VALUE) })
        for (entry in entries) assertNull(observe(prefix + box("moov", entry)).match("3", codec))
        assertNull(observe(prefix + box("mdat", track()) + box("moov", track())).match("3", codec))
        val partial = observe(prefix + box("moov", track()).dropLast(1))
        assertNull(partial.match("3", codec))
        partial.seek(0)
        assertFalse(partial.reading)
        val unsupported = Mp4DolbyVision()
        assertFalse(unsupported.attach(false))
        assertFalse(unsupported.attach(true))
        val oversized = observe(prefix + listOf(ByteBuffer.allocate(8).putInt(Int.MAX_VALUE).put("moov".toByteArray()).array()))
        assertFalse(oversized.reading)
    }

    @Test fun anUnconsumedLastLeafOrARewindCannotSupplyEvidence() {
        val records = prefix + box("moov", track() + leaf("free", ByteArray(16)))
        val end = records.sumOf { it.size.toLong() }
        val partial = observe(records.dropLast(1))
        assertNull(partial.match("3", codec))
        partial.consumedThrough(end - 1)
        assertNull(partial.match("3", codec))
        partial.consumedThrough(end)
        assertEquals(dual, partial.match("3", codec))
        val rewound = observe(records.dropLast(1))
        rewound.read(0, prefix.first(), 0, 8)
        rewound.consumedThrough(end)
        assertNull(rewound.match("3", codec))
        val overrun = observe(records.dropLast(1))
        overrun.consumedThrough(end + 1)
        assertNull(overrun.match("3", codec))
    }

    @Test fun onlyTheCurrentTaggedPeriodAndOneClearSelectedFormatCanSupplyFlags() {
        val inputs = ExoMetadataInputs()
        val load = inputs.begin()
        observe(prefix + box("moov", track()), load.dolby)
        val context = ExoMetadataInputs.Context(load, MediaPeriodId("A", 1L))
        val video = Format.Builder().setId("3").setSampleMimeType(MimeTypes.VIDEO_DOLBY_VISION)
            .setWidth(1920).setHeight(1080).setCodecs("dvhe.07.06").build()
        fun group(format: Format, selected: Boolean) = Tracks.Group(TrackGroup(format), false,
            intArrayOf(C.FORMAT_HANDLED), booleanArrayOf(selected))
        val tracks = Tracks(listOf(group(video, true)))
        inputs.video(context, video)
        assertNull(inputs.dolbyVision(video, tracks))
        inputs.observeCurrent(context)
        assertEquals(dual, inputs.dolbyVision(video, tracks))
        assertNull(inputs.dolbyVision(video, Tracks(listOf(group(video, false)))))
        assertNull(inputs.dolbyVision(video, Tracks(List(257) { group(video, it == 0) })))
        assertNull(inputs.dolbyVision(video, Tracks(listOf(group(video, true), group(video, false)))))
        assertNull(inputs.dolbyVision(video, Tracks(listOf(group(video.buildUpon().setHeight(720).build(), true)))))
        val drm = video.buildUpon().setCryptoType(C.CRYPTO_TYPE_FRAMEWORK).build()
        inputs.video(context, drm)
        assertNull(inputs.dolbyVision(drm, Tracks(listOf(group(drm, true)))))
        inputs.video(context, video)
        inputs.disableVideo(context)
        assertNull(inputs.dolbyVision(video, tracks))
        val second = ExoMetadataInputs.Context(inputs.begin(), MediaPeriodId("A", 2L))
        assertNull(load.dolby.match("3", codec))
        inputs.observeCurrent(second)
        inputs.video(context, video)
        assertNull(inputs.dolbyVision(video, tracks))
        inputs.video(second, video)
        assertEquals(codec, inputs.dolbyVision(video, tracks))
        inputs.fail()
        assertNull(inputs.dolbyVision(video, tracks))
    }

    @Test fun strictCodecAndPanelSeparateDeclarationsFromActualMappingAndOutput() {
        assertEquals(codec, dolbyVisionCodec("dvhe.07.06"))
        assertEquals(DolbyVisionInput(10, 5), dolbyVisionCodec("dav1.10.05"))
        for (text in listOf(null, "dvhe.07.00", "dvhe.07.14", "dvav.07.06", "dvhe.07.06,other", "FEL")) {
            assertNull(dolbyVisionCodec(text))
        }
        fun rows(facts: DolbyVisionInput?, width: Int = 1920): Map<String, String> {
            val state = PlayerState(metadata = PlaybackMetadata(width, 1080, PlaybackDynamicRange.DOLBY_VISION,
                dolbyVision = facts))
            return samplePlaybackInfo({ true }, state, { state }, null, SoundPanelFacts(), { null }, { emptyList() }).toMap()
        }
        val info = rows(dual)
        assertEquals("Profile 7 · Level 6", info["Dolby Vision input"])
        assertEquals("Base and enhancement declared", info["Dolby Vision layer"])
        assertEquals("Declared in track configuration", info["Dolby Vision RPU metadata"])
        assertEquals("Unknown", info["Enhancement type (MEL/FEL)"])
        assertEquals("Unknown", info["Dolby Vision content mapping"])
        assertEquals("Unknown", info["Display HDR output"])
        assertEquals("Unknown", rows(codec)["Dolby Vision layer"])
        assertEquals("Unknown", rows(codec)["Dolby Vision RPU metadata"])
        assertEquals("Unknown", rows(null)["Dolby Vision layer"])
        assertEquals("Unknown", rows(dual, 0)["Dolby Vision layer"])
    }

    @Test fun compatibilityAndCompressionRequireAnExactConfigurationAndNeverMeasureDisplayOutput() {
        fun read(config: Int, flags: Int = 5, profile: Int = 8, id: String = "3"): Map<String, String> {
            val entry = track(profile = profile, flags = flags).also { it.last()[106] = config.toByte() }
            val measured = observe(prefix + box("moov", entry)).match(id, DolbyVisionInput(profile, 6))
            val state = PlayerState(metadata = PlaybackMetadata(1920, 1080, PlaybackDynamicRange.DOLBY_VISION,
                dolbyVision = measured))
            return samplePlaybackInfo({ true }, state, { state }, null, SoundPanelFacts(), { null }, { emptyList() }).toMap()
        }
        val pq = read(0x14)
        assertEquals("HDR10 compatible · declared", pq["Dolby Vision base layer"])
        assertEquals("Limited · declared", pq["RPU compression"])
        assertEquals("Unknown", pq["Display HDR output"])
        assertEquals("Unknown", pq["Dolby Vision content mapping"])
        assertEquals("HLG compatible · declared", read(0x4c)["Dolby Vision base layer"])
        assertEquals("Extended · declared", read(0x4c)["RPU compression"])
        for (incomplete in listOf(read(0x14, id = "9"), read(0x14, flags = 2), read(0x15), read(0x14, profile = 5))) {
            assertNull(incomplete["Dolby Vision base layer"])
        }
        assertNull(read(0x14, flags = 1)["RPU compression"])
        assertNull(read(0x18)["RPU compression"])
        assertNull(read(0xf0)["Dolby Vision base layer"])
    }

    @Test fun aReportedDisplayRatioIsNotProofOfVideoHdrOutputOrMapping() {
        val state = PlayerState(metadata = PlaybackMetadata(1920, 1080, PlaybackDynamicRange.DOLBY_VISION,
            dolbyVision = dual))
        var active = true
        fun rows(ratio: Float?, change: () -> Unit = {}) =
            samplePlaybackInfo({ active }, state, { state }, null, SoundPanelFacts(), { "Mode" }, { emptyList() },
                { change(); ratio }).toMap()
        for (missing in listOf(null, Float.NaN, Float.POSITIVE_INFINITY, -1f, 0.99f))
            assertNull(rows(missing)["Display HDR/SDR ratio"])
        assertEquals("1.00×", rows(1f)["Display HDR/SDR ratio"])
        assertEquals("2.50×", rows(2.5f)["Display HDR/SDR ratio"])
        assertEquals("Unknown", rows(2.5f)["Display HDR output"])
        assertEquals("Unknown", rows(2.5f)["Dolby Vision content mapping"])
        assertTrue(rows(2.5f) { active = false }.isEmpty())
    }
}
