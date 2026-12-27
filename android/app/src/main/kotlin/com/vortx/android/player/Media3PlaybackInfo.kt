package com.vortx.android.player

import android.media.MediaCodecList
import android.os.Build
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal enum class DecoderMode { HARDWARE, SOFTWARE, UNKNOWN }

// Query once, off the playback looper and only if the open sheet has a decoder receipt.
// A supported decoder is not evidence of use. Match the exact component Media3 initialized.
private val platformDecoders by lazy {
    try {
        MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.filterNot { it.isEncoder }.associate { info ->
            info.name to when {
                Build.VERSION.SDK_INT < 29 -> DecoderMode.UNKNOWN
                info.isHardwareAccelerated && !info.isSoftwareOnly -> DecoderMode.HARDWARE
                info.isSoftwareOnly && !info.isHardwareAccelerated -> DecoderMode.SOFTWARE
                else -> DecoderMode.UNKNOWN
            }
        }
    } catch (_: RuntimeException) {
        emptyMap()
    }
}

internal fun media3DecoderRows(
    type: String, name: String?, registry: Map<String, DecoderMode>,
): List<Pair<String, String>> = buildList {
    if (name == null || !validDecoderComponent(name)) return@buildList
    when (registry[name] ?: return@buildList) {
        DecoderMode.HARDWARE -> add("$type decoder mode" to "Hardware")
        DecoderMode.SOFTWARE -> add("$type decoder mode" to "Software")
        DecoderMode.UNKNOWN -> Unit
    }
    add("$type decoder component" to name)
}

internal suspend fun media3DecoderDetails(video: String?, audio: String?): List<Pair<String, String>> {
    if (video == null && audio == null) return emptyList()
    return withContext(Dispatchers.IO) {
        media3DecoderRows("Video", video, platformDecoders) + media3DecoderRows("Audio", audio, platformDecoders)
    }
}
