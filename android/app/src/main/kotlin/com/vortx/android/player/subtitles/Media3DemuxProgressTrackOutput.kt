package com.vortx.android.player.subtitles

import androidx.media3.common.DataReader
import androidx.media3.common.util.ParsableByteArray
import androidx.media3.extractor.TrackOutput

/** Transparent non-subtitle tee: every callback remains delegated unchanged. */
internal class Media3DemuxProgressTrackOutput(
    private val delegate: TrackOutput,
    private val witness: Media3PlaybackEndWitness,
    private val extractor: Any,
) : TrackOutput by delegate {
    // Kotlin delegation does not forward Java interface defaults.
    override fun durationUs(durationUs: Long) = delegate.durationUs(durationUs)
    override fun sampleData(input: DataReader, length: Int, allowEndOfInput: Boolean): Int =
        delegate.sampleData(input, length, allowEndOfInput)
    override fun sampleData(data: ParsableByteArray, length: Int) = delegate.sampleData(data, length)

    override fun sampleMetadata(timeUs: Long, flags: Int, size: Int, offset: Int, cryptoData: TrackOutput.CryptoData?) {
        delegate.sampleMetadata(timeUs, flags, size, offset, cryptoData)
        witness.sampleMetadata(extractor, timeUs)
    }
}
