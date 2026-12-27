package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MimeTypes
import androidx.media3.common.Timeline
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.audio.AudioSink.AudioTrackConfig
import androidx.media3.exoplayer.source.MediaSource.MediaPeriodId
import com.vortx.android.player.audio.AudioRouteKind

/** Application-looper-owned, bounded input facts. A URL, READY state or display cannot admit facts. */
@UnstableApi
internal class ExoMetadataInputs {
    class Load internal constructor() {
        val dolby = Mp4DolbyVision()
    }
    data class Context(val load: Load, val period: MediaPeriodId)
    private data class Input(val context: Context, val format: Format)
    private data class Output(val context: Context, val atMs: Long, val device: Int?, val config: AudioTrackConfig,
                              val route: Media3RoutedAudio.Binding?, val fresh: Boolean = true)
    // Identity matters even if a renderer is replaced by another with the same component name.
    class Decoder(val context: Context, val name: String)
    private var videoDecoder: Decoder? = null
    private var audioDecoder: Decoder? = null
    private var output: Output? = null
    val routeProbe: Media3RoutedAudio.Binding? get() = output?.route
    private var load: Load? = null
    private var current: Context? = null
    private var video: Input? = null
    private var audio: Input? = null
    var isReleased: Boolean = false
        private set

    fun begin(): Load {
        val next = Load()
        fail()
        if (!isReleased) load = next
        return next
    }
    fun fail() {
        load?.dolby?.retire()
        load = null; current = null; video = null; audio = null; output = null
        videoDecoder = null; audioDecoder = null
    }

    fun dolbyVision(input: Format, tracks: Tracks): DolbyVisionInput? {
        val active = current ?: return null
        if (!accepts(active) || video?.context != active || video?.format !== input ||
            input.sampleMimeType != MimeTypes.VIDEO_DOLBY_VISION ||
            input.cryptoType != C.CRYPTO_TYPE_NONE || input.drmInitData != null) return null
        val codec = dolbyVisionCodec(input.codecs) ?: return null
        if (input.id.isNullOrBlank() || input.width <= 0 || input.height <= 0) return null
        if (tracks.groups.size > 256) return null
        var formatsRemaining = 512
        var matched = false
        for (group in tracks.groups) {
            if (group.length > formatsRemaining) return null
            formatsRemaining -= group.length
            if (group.type != C.TRACK_TYPE_VIDEO) continue
            for (index in 0 until group.length) {
                val format = group.getTrackFormat(index)
                val selected = group.isTrackSelected(index)
                if (format.id != input.id && !selected) continue
                if (matched || !selected || format.id != input.id || format.sampleMimeType != input.sampleMimeType ||
                    format.codecs != input.codecs || format.width != input.width || format.height != input.height ||
                    format.cryptoType != C.CRYPTO_TYPE_NONE || format.drmInitData != null)
                    return null
                matched = true
            }
        }
        if (!matched) return null
        return active.load.dolby.match(input.id, codec) ?: codec
    }

    fun release() { isReleased = true; fail() }
    private fun accepts(context: Context?): Boolean =
        !isReleased && load != null && context != null && context.load === load &&
            !context.period.isAd && context.period.windowSequenceNumber >= 0L

    fun observeCurrent(context: Context?) {
        if (context != current) {
            output = null
            if (videoDecoder?.context == current) videoDecoder = null
            if (audioDecoder?.context == current) audioDecoder = null
        }
        if (context == null) current = null
        else if (accepts(context)) current = context
    }
    fun decoder(context: Context?, video: Boolean, name: String) {
        if (context == null || !accepts(context)) return
        val decoder = Decoder(context, name)
        if (video) videoDecoder = decoder else audioDecoder = decoder
    }
    fun releaseDecoder(context: Context?, video: Boolean, name: String) {
        val decoder = (if (video) videoDecoder else audioDecoder) ?: return
        if ((context == null || context == decoder.context) && decoder.name == name) {
            if (video) videoDecoder = null else audioDecoder = null
        }
    }
    fun decoderFor(video: Boolean): Decoder? =
        (if (video) videoDecoder else audioDecoder)?.takeIf { it.context == current && accepts(current) }

    fun video(context: Context?, format: Format) {
        if (accepts(context)) video = Input(requireNotNull(context), format)
    }
    fun audio(context: Context?, format: Format) {
        if (accepts(context)) audio = Input(requireNotNull(context), format)
    }
    fun disableVideo(context: Context?) {
        // Input events describe the reading period; disable describes the playing period.
        // A same-load disable retires even a prebuffered successor's decoder input.
        if (context == null || accepts(context)) {
            video = null
            videoDecoder = null
        }
    }
    fun disableAudio(context: Context?) {
        if (context == null || accepts(context)) {
            audio = null
            audioDecoder = null
            output = null
        }
    }
    // Media3 only reports a format on its analytics release. The provider's exact output listener
    // wins when a late release describes the same format as a track that is still in use.
    fun clearOutput(context: Context?, released: AudioTrackConfig? = null) {
        val observed = output ?: return
        if (context != null && context != observed.context) return
        if (released != null && (observed.route?.current() == true || !observed.config.matchesTrack(released))) return
        output = null
    }
    fun output(context: Context?, atMs: Long, device: Int?, config: AudioTrackConfig,
               activeRoute: Media3RoutedAudio.Binding? = null) {
        if (context == null || context != current || !accepts(context)) return
        if (atMs < (output?.atMs ?: 0L)) return
        output = Output(context, atMs, device, config, activeRoute)
    }
    fun audioOutput(actualTag: Any?, period: Any?, routeChangedAtMs: Long, mediaDeviceId: Int?,
                    live: AudioRouteKind? = routeProbe?.invoke()): AudioOutputReading? {
        val observed = output ?: return null
        if (observed.route?.current() == false || !acceptsPresentation(observed.context, current, actualTag, period)) {
            output = null
            return null
        }
        // A route change invalidates the old hint permanently. The same AudioTrack can continue
        // over a different output, so a fresh direct read can still show where it is routed.
        val fresh = observed.fresh && observed.atMs > routeChangedAtMs && observed.device == mediaDeviceId
        if (!fresh && observed.fresh) output = if (observed.route == null) null else observed.copy(fresh = false)
        val format = media3AudioReading(observed.config.encoding, observed.config.channelConfig, observed.config.sampleRate)
        if (observed.route != null && live != null) return (format ?: AudioOutputReading()).copy(activeRoute = live)
        return format.takeIf { fresh }
    }
    /** Event, playing period and actual tagged item must all identify this exact physical load. */
    fun acceptsPresentation(event: Context?, playing: Context?, actualTag: Any?, actualPeriodUID: Any?): Boolean =
        event != null && accepts(event) && event == playing && event == current && actualTag === load &&
            actualPeriodUID != null && event.period.periodUid == actualPeriodUID
    fun snapshot(actualTag: Any?, actualPeriodUID: Any?): Pair<Format?, Format?> {
        val active = current ?: return null to null
        if (!accepts(active) || actualTag !== load || actualPeriodUID == null ||
            active.period.periodUid != actualPeriodUID) return null to null
        return video?.takeIf { it.context == active }?.format to
            audio?.takeIf { it.context == active }?.format
    }
}

@UnstableApi
internal fun exoMetadataEventContext(time: AnalyticsListener.EventTime): ExoMetadataInputs.Context? =
    exoMetadataContext(time.timeline, time.windowIndex, time.mediaPeriodId)

@UnstableApi
internal fun exoMetadataCurrentContext(time: AnalyticsListener.EventTime): ExoMetadataInputs.Context? =
    exoMetadataContext(time.currentTimeline, time.currentWindowIndex, time.currentMediaPeriodId)

@UnstableApi
internal fun exoMetadataContext(timeline: Timeline, windowIndex: Int,
    id: MediaPeriodId?): ExoMetadataInputs.Context? {
    if (id == null || id.isAd || id.windowSequenceNumber < 0L ||
        windowIndex !in 0 until timeline.windowCount) return null
    val index = timeline.getIndexOfPeriod(id.periodUid)
    if (index == C.INDEX_UNSET) return null
    if (timeline.getPeriod(index, Timeline.Period()).windowIndex != windowIndex) return null
    val tag = timeline.getWindow(windowIndex, Timeline.Window()).mediaItem.localConfiguration?.tag
        as? ExoMetadataInputs.Load ?: return null
    return ExoMetadataInputs.Context(tag, id)
}
