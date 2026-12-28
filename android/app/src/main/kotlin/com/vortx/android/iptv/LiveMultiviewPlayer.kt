package com.vortx.android.iptv

import android.app.ActivityManager
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.Uri
import android.view.TextureView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.setValue
import androidx.media3.common.VideoSize
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsDataSourceFactory
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.mediacodec.MediaCodecInfo
import androidx.media3.exoplayer.mediacodec.MediaCodecSelector
import androidx.media3.exoplayer.trackselection.DefaultTrackSelector
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import com.vortx.android.player.DeviceMemoryTier
import java.io.IOException

/** Probe once, off Main, then restrict each renderer to those same decoder components. */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
internal class WallHardware private constructor(
    val capacity: Int, private val video: MediaCodecInfo, private val audio: MediaCodecInfo,
) {
    val selector = MediaCodecSelector { mime, secure, tunneling ->
        when {
            secure || tunneling -> emptyList()
            mime == video.mimeType -> listOf(video)
            mime == audio.mimeType -> listOf(audio)
            else -> emptyList()
        }
    }

    companion object {
        fun probe(context: Context): WallHardware? {
            fun available(mime: String) = MediaCodecSelector.DEFAULT.getDecoderInfos(mime, false, false)
            val video = available(MimeTypes.VIDEO_H264).firstOrNull { it.isVideoSizeAndRateSupported(1280, 720, 30.0) }
                ?: return null
            val audio = available(MimeTypes.AUDIO_AAC).firstOrNull { it.isAudioChannelCountSupported(2) } ?: return null
            val memory = DeviceMemoryTier.safeBufferMb(context)
            val lowRam = context.getSystemService(ActivityManager::class.java)?.isLowRamDevice != false
            val instances = minOf(video.maxSupportedInstances, audio.maxSupportedInstances)
            val limit = wallDecoderLimit(instances, memory, lowRam || !video.hardwareAccelerated)
            return if (limit < 1) null else WallHardware(limit, video, audio)
        }
    }
}

/** All panes share one system focus request. A lost request cannot be revived by a delayed gain. */
internal class WallAudio(context: Context, private val wall: MultiviewSession) : AutoCloseable {
    private val manager = context.getSystemService(AudioManager::class.java)
    private var focus: AudioFocusRequest? = null

    fun request(): Boolean {
        if (focus != null) return true
        lateinit var request: AudioFocusRequest
        request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE).build())
            .setWillPauseWhenDucked(true)
            .setOnAudioFocusChangeListener { change ->
                if (change < 0 && focus === request) {
                    wall.mute(true)
                    close()
                }
            }.build()
        if (runCatching { manager?.requestAudioFocus(request) }.getOrNull() != AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
            return false
        focus = request
        return true
    }

    override fun close() {
        val request = focus ?: return
        focus = null
        try { manager?.abandonAudioFocusRequest(request) } catch (_: RuntimeException) { /* Audio service retired. */ }
    }
}

/** Media3 receives only bytes from this attempt, including on child requests. No default URI routing. */
@UnstableApi
private class WallDataSource(private val reads: WallReads, private val type: Int) : BaseDataSource(true) {
    private var location: Uri? = null
    private var window = byteArrayOf()
    private var offset = 0

    override fun open(dataSpec: DataSpec): Long {
        if (dataSpec.httpMethod != DataSpec.HTTP_METHOD_GET || dataSpec.httpBody != null ||
            dataSpec.position != 0L || dataSpec.length != C.LENGTH_UNSET.toLong() ||
            (type != C.DATA_TYPE_MANIFEST && type != C.DATA_TYPE_MEDIA)) throw IOException("Unsupported channel format")
        transferInitializing(dataSpec)
        window = try {
            reads.media(dataSpec.uri.toString(), type == C.DATA_TYPE_MANIFEST)
        } catch (_: Exception) {
            // Keep provider locations and transport diagnostics out of player error messages.
            throw IOException("Live channel unavailable")
        }
        offset = 0
        location = dataSpec.uri
        transferStarted(dataSpec)
        return window.size.toLong()
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        val count = minOf(length, window.size - this.offset)
        if (count <= 0) return C.RESULT_END_OF_INPUT
        window.copyInto(buffer, offset, this.offset, this.offset + count)
        this.offset += count
        bytesTransferred(count)
        return count
    }

    override fun getUri() = location

    override fun close() {
        window = byteArrayOf()
        if (location != null) {
            location = null
            transferEnded()
        }
    }
}

/** Shared by Full and Play. No media session, history, downloads, track sidecars or independent audio focus. */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
internal class WallDecoder(
    context: Context, hardware: WallHardware, private val reads: WallReads,
    private val wall: MultiviewSession, private val attempt: WallAttempt,
) : WallPlayer, Player.Listener {
    private var closed = false
    private val volumeLimit = com.vortx.android.player.currentSoundRules(context).ceiling / 100f
    private var frame = false
    var aspect by mutableFloatStateOf(16f / 9f)
        private set

    override fun onVideoSizeChanged(videoSize: VideoSize) {
        if (videoSize.width > 0 && videoSize.height > 0 && videoSize.pixelWidthHeightRatio > 0)
            aspect = videoSize.width * videoSize.pixelWidthHeightRatio / videoSize.height
    }
    private val player = ExoPlayer.Builder(context, DefaultRenderersFactory(context).setMediaCodecSelector(hardware.selector))
        .setUsePlatformDiagnostics(false)
        .setHandleAudioBecomingNoisy(true)
        .setTrackSelector(DefaultTrackSelector(context).apply {
            setParameters(buildUponParameters().setExceedRendererCapabilitiesIfNecessary(false)
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true))
        })
        .setLoadControl(DefaultLoadControl.Builder().setBufferDurationsMsForStreaming(3000, 12000, 1200, 2200)
            .setTargetBufferBytes(12 * 1024 * 1024).build())
        .build()

    fun start(url: String) {
        val factory = HlsDataSourceFactory { type -> WallDataSource(reads, type) }
        val source = HlsMediaSource.Factory(factory).setLoadErrorHandlingPolicy(DefaultLoadErrorHandlingPolicy(0))
            .createMediaSource(MediaItem.fromUri(url))
        player.addListener(this)
        player.setMediaSource(source)
        if (attempt.retired || closed) return
        if (!wall.admitted()) return wall.close()
        if (!wall.permitted(attempt)) return wall.failed(attempt, WallIssue.PROVIDER)
        player.prepare()
        player.play()
    }

    fun display(view: TextureView) {
        if (!closed) player.setVideoTextureView(view)
    }

    fun detach(view: TextureView) {
        if (!closed) player.clearVideoTextureView(view)
    }

    override fun onRenderedFirstFrame() { frame = true }

    override fun onEvents(player: Player, events: Player.Events) {
        if (closed || attempt.retired) return
        if (!wall.admitted()) return wall.close()
        if (!wall.permitted(attempt)) return wall.failed(attempt, WallIssue.PROVIDER)
        if (player.playerError != null || player.playbackState == Player.STATE_ENDED ||
            player.playbackState == Player.STATE_READY && !player.playWhenReady) return wall.failed(attempt)
        if (!player.isPlaying || !frame) return wall.buffering(attempt)
        val playlist = (player.currentManifest as? HlsManifest)?.mediaPlaylist
        val video = this.player.videoFormat
        if (playlist == null || playlist.hasEndTag || playlist.protectionSchemes != null ||
            playlist.segments.isEmpty() || !player.isCurrentMediaItemLive || !player.isCurrentMediaItemDynamic ||
            video?.sampleMimeType != MimeTypes.VIDEO_H264 || video.drmInitData != null ||
            this.player.audioFormat?.drmInitData != null) return wall.failed(attempt)
        wall.ready(attempt)
    }

    override fun audio(enabled: Boolean) {
        if (!closed) player.volume = if (enabled && wall.permitted(attempt)) volumeLimit else 0f
    }

    override fun close() {
        if (closed) return
        closed = true
        reads.close()
        player.removeListener(this)
        player.release()
    }
}
