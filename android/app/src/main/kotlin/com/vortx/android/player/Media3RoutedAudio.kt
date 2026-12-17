package com.vortx.android.player

import android.media.AudioTrack
import android.os.Build
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.audio.AudioOutput
import androidx.media3.exoplayer.audio.AudioOutputProvider.OutputConfig
import androidx.media3.exoplayer.audio.AudioSink.AudioTrackConfig
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.player.audio.AudioRouteKind
import java.lang.ref.WeakReference
import java.util.concurrent.atomic.AtomicReference

@UnstableApi
internal fun AudioTrackConfig.matchesTrack(other: AudioTrackConfig): Boolean =
    encoding == other.encoding && sampleRate == other.sampleRate && channelConfig == other.channelConfig &&
        tunneling == other.tunneling && offload == other.offload && bufferSize == other.bufferSize

/** Read the actual playing AudioTrack only while the sound or information sheet is visible.
 * Provider and application callbacks run on different threads. A replacement invalidates old reads
 * even if the new track has exactly the same format. Avoid holding a released platform track alive. */
@UnstableApi
internal class Media3RoutedAudio {
    private class Entry(val config: AudioTrackConfig, val device: () -> Pair<Int, AudioRouteKind>?)
    private val installed = AtomicReference<Entry?>()

    fun clear() { installed.set(null) }

    fun attach(config: OutputConfig, track: AudioTrack): AudioOutput.Listener {
        val reference = WeakReference(track)
        return attach(AudioTrackConfig(config.encoding, config.sampleRate, config.channelMask, config.isTunneling,
            config.isOffload, config.bufferSize)) {
            val playing = reference.get() ?: return@attach null
            if (playing.state != AudioTrack.STATE_INITIALIZED || playing.playState != AudioTrack.PLAYSTATE_PLAYING)
                return@attach null
            val device = if (Build.VERSION.SDK_INT >= 36) playing.routedDevices.singleOrNull() else playing.routedDevice
            device?.let { AudioRoute.reportedSink(it.id, it.type, it.isSink) }
        }
    }

    fun attach(config: AudioTrackConfig, read: () -> Pair<Int, AudioRouteKind>?): AudioOutput.Listener {
        val entry = Entry(config, read)
        installed.set(entry)
        // AudioTrack teardown is asynchronous. A release can arrive after an identical replacement.
        return object : AudioOutput.Listener {
            override fun onReleased() { installed.compareAndSet(entry, null) }
            override fun onPositionAdvancing(playoutStartSystemTimeMs: Long) = Unit
            override fun onOffloadDataRequest() = Unit
            override fun onOffloadPresentationEnded() = Unit
            override fun onUnderrun() = Unit
        }
    }

    class Binding(val current: () -> Boolean, private val device: () -> Pair<Int, AudioRouteKind>?) {
        operator fun invoke(): AudioRouteKind? = runCatching {
            if (!current()) return null
            val first = device() ?: return null
            if (first == device() && current()) first.second else null
        }.getOrNull()
    }

    fun bind(config: AudioTrackConfig): Binding? {
        val entry = installed.get()?.takeIf { it.config.matchesTrack(config) } ?: return null
        return Binding({ installed.get() === entry }, entry.device)
    }
}
