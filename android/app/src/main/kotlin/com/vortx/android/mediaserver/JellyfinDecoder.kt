package com.vortx.android.mediaserver

import android.media.MediaCodecInfo.CodecProfileLevel
import android.media.MediaCodecList
import android.media.MediaFormat
import org.json.JSONObject

/** A local decoder indication for one original. It grants neither playback nor an automatic switch. */
internal object JellyfinDecoder {
    data class Input(
        val width: Int, val height: Int, val rate: Double, val profile: Int, val level: Int,
        val channels: Int, val sampleRate: Int,
    )

    fun input(source: JSONObject): Input? {
        if (source.opt("IsRemote") != false || source.opt("Protocol") != "File" ||
            source.has("IsInfiniteStream") && source.opt("IsInfiniteStream") != false ||
            source.has("RequiresClosing") && source.opt("RequiresClosing") != false || !source.isNull("OpenToken") ||
            source.opt("SupportsDirectPlay") != true || source.opt("RequiresOpening") != false ||
            source.opt("Container") !in setOf("mkv", "mp4") || !source.singleServerPart()) return null
        val list = source.optJSONArray("MediaStreams")?.takeIf { it.length() in 2..256 } ?: return null
        val streams = (0 until list.length()).map { list.optJSONObject(it) ?: return null }
        val video = streams.singleOrNull { it.opt("Type") == "Video" } ?: return null
        val audio = streams.singleOrNull { it.opt("Type") == "Audio" } ?: return null
        if (video.opt("Codec") != "h264" || audio.opt("Codec") != "aac" || audio.opt("Profile") != "LC" ||
            audio.opt("IsExternal") != false || video.opt("IsExternal") != false ||
            video.opt("IsInterlaced") != false || video.opt("VideoRange") != "SDR" ||
            video.opt("VideoRangeType") != "SDR" || video.opt("BitDepth") != 8 ||
            video.opt("Index") !is Int || audio.opt("Index") !is Int ||
            video.getInt("Index") < 0 || audio.getInt("Index") < 0 || video.opt("Index") == audio.opt("Index")) return null
        val profile = when (video.opt("Profile")) {
            "Baseline" -> CodecProfileLevel.AVCProfileBaseline
            "Main" -> CodecProfileLevel.AVCProfileMain
            "High" -> CodecProfileLevel.AVCProfileHigh
            else -> return null
        }
        val level = when ((video.opt("Level") as? Number)?.toDouble()) {
            30.0 -> CodecProfileLevel.AVCLevel3
            31.0 -> CodecProfileLevel.AVCLevel31
            32.0 -> CodecProfileLevel.AVCLevel32
            40.0 -> CodecProfileLevel.AVCLevel4
            41.0 -> CodecProfileLevel.AVCLevel41
            42.0 -> CodecProfileLevel.AVCLevel42
            50.0 -> CodecProfileLevel.AVCLevel5
            51.0 -> CodecProfileLevel.AVCLevel51
            52.0 -> CodecProfileLevel.AVCLevel52
            else -> return null
        }
        val rate = (video.opt("RealFrameRate") as? Number)?.toDouble()?.takeIf { it in 1.0..120.0 } ?: return null
        val channels = (audio.opt("Channels") as? Int)?.takeIf { it in 1..2 } ?: return null
        val sampleRate = (audio.opt("SampleRate") as? Int)?.takeIf { it == 44100 || it == 48000 } ?: return null
        return Input(video.serverDimension("Width") ?: return null, video.serverDimension("Height") ?: return null,
            rate, profile, level, channels, sampleRate)
    }

    private val decoders by lazy { MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filterNot { it.isEncoder } }

    fun supported(input: Input): Boolean = runCatching {
        val video = MediaFormat.createVideoFormat("video/avc", input.width, input.height).apply {
            setFloat(MediaFormat.KEY_FRAME_RATE, input.rate.toFloat())
            setInteger(MediaFormat.KEY_PROFILE, input.profile)
            setInteger(MediaFormat.KEY_LEVEL, input.level)
        }
        val audio = MediaFormat.createAudioFormat("audio/mp4a-latm", input.sampleRate, input.channels).apply {
            setInteger(MediaFormat.KEY_PROFILE, CodecProfileLevel.AACObjectLC)
        }
        fun handles(mime: String, format: MediaFormat) = decoders.any { codec ->
            codec.supportedTypes.any { it.equals(mime, true) } &&
                runCatching { codec.getCapabilitiesForType(mime).isFormatSupported(format) }.getOrDefault(false)
        }
        handles("video/avc", video) && handles("audio/mp4a-latm", audio)
    }.getOrDefault(false)
}
