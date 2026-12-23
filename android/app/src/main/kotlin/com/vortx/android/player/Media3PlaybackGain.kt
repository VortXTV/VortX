package com.vortx.android.player

import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Build
import android.os.Looper
import androidx.media3.common.util.Clock
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.Renderer
import androidx.media3.exoplayer.analytics.PlayerId
import androidx.media3.exoplayer.audio.AudioCapabilities
import androidx.media3.exoplayer.audio.AudioOutput
import androidx.media3.exoplayer.audio.AudioOutputProvider
import androidx.media3.exoplayer.audio.AudioSink
import androidx.media3.exoplayer.audio.AudioTrackAudioOutputProvider
import androidx.media3.exoplayer.audio.DefaultAudioSink
import androidx.media3.exoplayer.audio.ForwardingAudioSink
import androidx.media3.exoplayer.text.TextOutput
import androidx.media3.exoplayer.text.TextRenderer
import java.nio.ByteBuffer

/** Stock renderers with single-sample sidecar support and gain on final decoded local PCM writes. */
@UnstableApi
internal class Media3PlaybackGain(
    context: Context,
    private val gain: PlaybackGain,
    private val routedAudio: Media3RoutedAudio,
) : DefaultRenderersFactory(context) {
    @Suppress("DEPRECATION")
    override fun buildTextRenderers(
        context: Context,
        output: TextOutput,
        outputLooper: Looper,
        extensionRendererMode: Int,
        out: ArrayList<Renderer>,
    ) {
        val first = out.size
        super.buildTextRenderers(context, output, outputLooper, extensionRendererMode, out)
        // Each external subtitle has its own data source and headers. SingleSampleMediaSource sends
        // raw text, which Media3 now rejects unless enabled here. Extracted cues keep their normal path.
        for (index in first until out.size) {
            (out[index] as? TextRenderer)?.experimentalSetLegacyDecodingEnabled(true)
        }
    }

    override fun buildAudioSink(context: Context, enableFloatOutput: Boolean, enablePlaybackParameters: Boolean): AudioSink {
        val factory = AudioTrackAudioOutputProvider.Builder(context).build()
        val provider = object : AudioOutputProvider by factory {
            override fun setClock(clock: Clock) = factory.setClock(clock)
            override fun hasPendingReleases() = factory.hasPendingReleases()

            override fun getAudioOutput(config: AudioOutputProvider.OutputConfig): AudioOutput {
                gain.detach()
                routedAudio.clear()
                val output = factory.getAudioOutput(config)
                output.addListener(routedAudio.attach(config, output.audioTrack))
                val channels = limitedPcmChannels(config.encoding, config.channelMask, config.isTunneling, config.isOffload)
                    ?: return output
                val track = output.audioTrack
                if (!runCatching {
                        !output.isOffloadedPlayback && track.audioFormat == AudioFormat.ENCODING_PCM_16BIT &&
                            track.channelCount == channels
                    }.getOrDefault(false)) return output

                val sampleRate = runCatching { track.sampleRate }.getOrDefault(0)
                val limiter = LimitedPcm16(channels, sampleRate)
                gain.attach(track, sampleRate) { localDevice(track) }
                return object : AudioOutput by output {
                    override fun setPlayerId(playerId: PlayerId) = output.setPlayerId(playerId)

                    override fun write(buffer: ByteBuffer, frames: Int, presentationTimeUs: Long): Boolean =
                        gain.write(track, limiter, buffer) { output.write(it, frames, presentationTimeUs) }

                    override fun pause() {
                        gain.invalidate(track)
                        output.pause()
                    }

                    override fun flush() {
                        gain.invalidate(track)
                        output.flush()
                    }

                    override fun release() {
                        gain.detach(track)
                        output.release()
                    }
                }
            }
        }
        val sink = DefaultAudioSink.Builder(context)
            .setEnableFloatOutput(enableFloatOutput)
            .setEnableAudioOutputPlaybackParameters(enablePlaybackParameters)
            .setAudioOutputProvider(provider)
            .build()
        // DefaultAudioSink queries concrete providers for IAMF layout. Preserve this on the wrapped provider.
        return object : ForwardingAudioSink(sink) {
            override fun getAudioCapabilities(): AudioCapabilities? = factory.audioCapabilities
        }
    }

    private fun localDevice(track: AudioTrack): Int? = runCatching {
        if (track.state != AudioTrack.STATE_INITIALIZED || track.playState != AudioTrack.PLAYSTATE_PLAYING) return null
        val device = if (Build.VERSION.SDK_INT >= 36) track.routedDevices.singleOrNull() else track.routedDevice
        if (device == null || !device.isSink) return null
        when (device.type) {
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_HDMI,
            AudioDeviceInfo.TYPE_HDMI_ARC, AudioDeviceInfo.TYPE_HDMI_EARC -> device.id
            else -> null
        }
    }.getOrNull()
}
