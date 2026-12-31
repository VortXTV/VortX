package com.vortx.android.player.subtitles

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorInput
import androidx.media3.extractor.ExtractorOutput
import androidx.media3.extractor.ExtractorsFactory
import androidx.media3.extractor.PositionHolder
import androidx.media3.extractor.mp4.Mp4Extractor
import androidx.media3.extractor.TrackOutput
import androidx.media3.extractor.text.DefaultSubtitleParserFactory
import androidx.media3.extractor.text.SubtitleParser
import com.vortx.android.player.ExoMetadataInputs
import com.vortx.android.player.Mp4DolbyVision
import java.io.IOException

/** Inject only into the primary PROGRESSIVE source, never HLS, a sidecar or a merged audio leg. */
@UnstableApi
internal class Media3ReferenceExtractorsFactory private constructor(
    private val capture: Media3EmbeddedReferenceCapture,
    private val delegate: DefaultExtractorsFactory,
) : ExtractorsFactory by delegate {
    constructor(capture: Media3EmbeddedReferenceCapture) : this(capture, DefaultExtractorsFactory())

    override fun createExtractors(): Array<Extractor> = wrap(delegate.createExtractors())

    override fun createExtractors(uri: Uri, responseHeaders: Map<String, List<String>>): Array<Extractor> =
        wrap(delegate.createExtractors(uri, responseHeaders))

    override fun setSubtitleParserFactory(subtitleParserFactory: SubtitleParser.Factory): ExtractorsFactory {
        // Preserve the downstream request while refusing an unreviewed parser as occurrence evidence.
        if (subtitleParserFactory.javaClass != DefaultSubtitleParserFactory::class.java) capture.fail()
        delegate.setSubtitleParserFactory(subtitleParserFactory)
        return this
    }

    private fun wrap(extractors: Array<Extractor>): Array<Extractor> =
        Array(extractors.size) { Media3ReferenceExtractor(extractors[it], capture) }
}

/** One real extraction context. Sniff-only candidates never initialize or retire the witness. */
@UnstableApi
internal class Media3ReferenceExtractor(
    private val delegate: Extractor,
    private val capture: Media3EmbeddedReferenceCapture,
) : Extractor by delegate {
    private class Tee(val downstream: TrackOutput, val output: Media3ReferenceTrackOutput)
    private class DemuxTee(val downstream: TrackOutput, val output: Media3DemuxProgressTrackOutput)
    private val extractorIdentity = Any()
    private var dolby: Mp4DolbyVision? = null
    private val textOutputs = LinkedHashMap<Int, Tee>()
    private val demuxOutputs = LinkedHashMap<Int, DemuxTee>()
    private var initialized = false

    override fun getUnderlyingImplementation(): Extractor = delegate.underlyingImplementation

    override fun init(output: ExtractorOutput) {
        dolby = (capture.loadIdentity as? ExoMetadataInputs.Load)?.dolby
            ?.takeIf { it.attach(delegate is Mp4Extractor ||
                try { delegate.underlyingImplementation is Mp4Extractor } catch (_: RuntimeException) { false }) }
        // A subtitle parser may be unusable before init. The original audio/video
        // extractor can still prove its own end, but a replacement never can.
        val text = capture.initialize(extractorIdentity)
        val playback = capture.playbackEndWitness.initialize(extractorIdentity)
        if (!playback) capture.playbackEndWitness.fail()
        if (!text && !playback) {
            capture.fail()
            delegate.init(output)
            return
        }
        initialized = true
        val observingOutput = object : ExtractorOutput by output {
            override fun seekMap(map: androidx.media3.extractor.SeekMap) {
                output.seekMap(map)
                capture.playbackEndWitness.seekMap(extractorIdentity, map.durationUs)
            }

            override fun track(id: Int, type: Int): TrackOutput {
                val downstream = output.track(id, type)
                if (type != C.TRACK_TYPE_TEXT) {
                    if (textOutputs.containsKey(id)) capture.failTransport()
                    if (type != C.TRACK_TYPE_AUDIO && type != C.TRACK_TYPE_VIDEO) return downstream
                    val existingDemux = demuxOutputs[id]
                    if (existingDemux != null) {
                        if (existingDemux.downstream === downstream) return existingDemux.output
                        capture.failTransport()
                        return downstream
                    }
                    return Media3DemuxProgressTrackOutput(downstream, capture.playbackEndWitness,
                        extractorIdentity).also { demuxOutputs[id] = DemuxTee(downstream, it) }
                }
                if (demuxOutputs.containsKey(id)) capture.failTransport()
                val existing = textOutputs[id]
                if (existing != null) {
                    if (existing.downstream === downstream) return existing.output
                    capture.fail()
                    return downstream
                }
                val track = capture.track(extractorIdentity, id) ?: return downstream
                return Media3ReferenceTrackOutput(downstream, capture, track).also {
                    textOutputs[id] = Tee(downstream, it)
                }
            }
        }
        try {
            delegate.init(observingOutput)
        } catch (error: RuntimeException) {
            capture.failTransport()
            throw error
        }
    }

    override fun read(input: ExtractorInput, seekPosition: PositionHolder): Int {
        val startPosition = input.position
        capture.beginRead(extractorIdentity, startPosition)
        val startLength = runCatching { input.length }.getOrDefault(C.LENGTH_UNSET.toLong())
        if (initialized) capture.playbackEndWitness.beginRead(extractorIdentity, input, startPosition, startLength)
        val observer = dolby?.takeIf { it.reading }
        val result = try {
            delegate.read(if (observer == null) input else DolbyHeaderInput(input, observer), seekPosition)
        } catch (error: IOException) {
            dolby?.retire()
            capture.failTransport()
            throw error
        } catch (error: RuntimeException) {
            dolby?.retire()
            capture.failTransport()
            throw error
        }
        if (observer?.reading == true) {
            try { observer.consumedThrough(input.position) } catch (_: RuntimeException) { observer.retire() }
            if (observer.reading && result != Extractor.RESULT_CONTINUE) observer.retire()
        }
        val capturedResult = when (result) {
            Extractor.RESULT_CONTINUE -> Media3EmbeddedReferenceCapture.ReadResult.CONTINUE
            Extractor.RESULT_SEEK -> Media3EmbeddedReferenceCapture.ReadResult.SEEK_REQUIRED
            Extractor.RESULT_END_OF_INPUT -> {
                textOutputs.values.forEach { it.output.endOfInput() }
                Media3EmbeddedReferenceCapture.ReadResult.END_OF_INPUT
            }
            else -> { capture.fail(); Media3EmbeddedReferenceCapture.ReadResult.CONTINUE }
        }
        val length = runCatching { input.length }.getOrDefault(C.LENGTH_UNSET.toLong())
        val endPosition = input.position
        if (initialized) {
            capture.playbackEndWitness.endRead(extractorIdentity, input, endPosition, result,
                seekPosition.position, length)
        }
        capture.endRead(extractorIdentity, endPosition, capturedResult, length)
        return result
    }

    override fun seek(position: Long, timeUs: Long) {
        dolby?.seek(position)
        if (initialized) capture.seek(extractorIdentity, position, timeUs)
        if (initialized) capture.playbackEndWitness.seek(extractorIdentity, position, timeUs)
        capture.transport { delegate.seek(position, timeUs) }
    }

    override fun release() {
        dolby?.retire()
        if (initialized) {
            capture.retire()
            textOutputs.values.forEach { it.output.release() }
            textOutputs.clear()
            demuxOutputs.clear()
        }
        delegate.release()
    }
}

/** Read-through only. Never request, seek, peek, modify, log or retain any additional bytes. */
@UnstableApi
internal class DolbyHeaderInput(
    private val input: ExtractorInput,
    private val observation: Mp4DolbyVision,
) : ExtractorInput by input {
    private fun observationPosition(): Long {
        if (!observation.reading) return -1
        return try { input.position } catch (_: RuntimeException) { observation.retire(); -1 }
    }

    override fun readFully(target: ByteArray, offset: Int, length: Int) {
        val start = observationPosition()
        input.readFully(target, offset, length)
        if (observation.reading) observation.read(start, target, offset, length)
    }

    override fun readFully(target: ByteArray, offset: Int, length: Int, allowEndOfInput: Boolean): Boolean {
        val start = observationPosition()
        val success = input.readFully(target, offset, length, allowEndOfInput)
        if (success && observation.reading) observation.read(start, target, offset, length)
        return success
    }
}
