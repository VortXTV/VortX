package com.vortx.android.ui.components

import android.media.MediaCodecList
import android.view.Display
import com.vortx.android.sources.SourceCodecFacet
import com.vortx.android.sources.SourceFit
import com.vortx.android.sources.SourceRangeFacet
import com.vortx.android.sources.SourceVideoSupport

/** Declaration lookup only, on a worker thread. No decoder is opened and no media is read. */
@Suppress("DEPRECATION")
internal fun sourceDeviceVideo(display: Display?): SourceVideoSupport {
    val modes = runCatching {
        display?.takeIf { it.isValid }?.hdrCapabilities?.supportedHdrTypes?.toList()?.mapNotNull {
            when (it) {
                Display.HdrCapabilities.HDR_TYPE_DOLBY_VISION -> SourceRangeFacet.DOLBY_VISION
                Display.HdrCapabilities.HDR_TYPE_HDR10 -> SourceRangeFacet.HDR10
                Display.HdrCapabilities.HDR_TYPE_HDR10_PLUS -> SourceRangeFacet.HDR10_PLUS
                Display.HdrCapabilities.HDR_TYPE_HLG -> SourceRangeFacet.HLG
                else -> null
            }
        }?.toSet()
    }.getOrNull()
    val decoders = runCatching {
        MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filterNot { it.isEncoder }
    }.getOrNull()
    val cache = mutableMapOf<Pair<SourceCodecFacet, Int>, SourceFit>()
    return SourceVideoSupport(modes) { codec, height ->
        cache.getOrPut(codec to height) {
            val mime = when (codec) {
                SourceCodecFacet.AVC -> "video/avc"
                SourceCodecFacet.HEVC -> "video/hevc"
                SourceCodecFacet.AV1 -> "video/av01"
                SourceCodecFacet.VP9 -> "video/x-vnd.on2.vp9"
                SourceCodecFacet.MPEG2 -> "video/mpeg2"
                else -> return@getOrPut SourceFit.UNKNOWN
            }
            val width = when (height) {
                2160 -> 3840
                1080 -> 1920
                720 -> 1280
                576, 480 -> 720
                else -> return@getOrPut SourceFit.UNKNOWN
            }
            if (decoders.isNullOrEmpty()) return@getOrPut SourceFit.UNKNOWN
            runCatching {
                val matching = decoders.filter { info -> info.supportedTypes.any { it.equals(mime, true) } }
                when {
                    matching.isEmpty() -> SourceFit.NO_DECODER
                    matching.any { it.getCapabilitiesForType(mime).videoCapabilities?.isSizeSupported(width, height)
                        ?: return@getOrPut SourceFit.UNKNOWN } -> SourceFit.MATCH
                    else -> SourceFit.SIZE_LIMIT
                }
            }.getOrDefault(SourceFit.UNKNOWN)
        }
    }
}
