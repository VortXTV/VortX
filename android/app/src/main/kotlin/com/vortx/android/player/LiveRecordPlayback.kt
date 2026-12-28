package com.vortx.android.player

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.hls.HlsMediaSource
import com.vortx.android.iptv.LiveRecordPlaylist
import com.vortx.android.iptv.LiveRecordStore
import com.vortx.android.iptv.isLiveRecordTransport
import com.vortx.android.iptv.liveRecordSeek
import com.vortx.android.model.Playable
import java.io.IOException
import java.io.InputStream
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private const val LOCAL = "live-buffer://current/"

/** No resolver, file paths, sockets or provider credentials. Only the owner's completed segments exist. */
@UnstableApi
private class LiveRecordReader(private val buffer: LiveRecordStore.Buffer) : BaseDataSource(false) {
    private var stream: InputStream? = null
    private var location: Uri? = null
    private var left = 0L

    override fun getUri() = location

    override fun open(dataSpec: DataSpec): Long {
        transferInitializing(dataSpec)
        val url = dataSpec.uri.toString()
        if (!url.startsWith(LOCAL) || dataSpec.httpMethod != DataSpec.HTTP_METHOD_GET) throw IOException()
        val input = buffer.open(url.removePrefix(LOCAL))
        try {
            val size = input.available().toLong()
            if (dataSpec.position > size || input.skip(dataSpec.position) != dataSpec.position) throw IOException()
            left = size - dataSpec.position
            if (dataSpec.length != C.LENGTH_UNSET.toLong()) left = minOf(left, dataSpec.length)
            stream = input
            location = dataSpec.uri
            transferStarted(dataSpec)
            return left
        } catch (error: Exception) {
            input.close()
            throw error
        }
    }

    override fun read(target: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        if (left == 0L) return C.RESULT_END_OF_INPUT
        val input = stream ?: throw IOException()
        val count = input.read(target, offset, minOf(length.toLong(), left).toInt())
        if (count < 0) throw IOException()
        left -= count
        bytesTransferred(count)
        return count
    }

    override fun close() {
        val input = stream ?: return
        stream = null
        location = null
        try { input.close() } finally { transferEnded() }
    }
}

/** Main-thread handoff. The original decoder and its playback intent remain the only transport controls. */
@UnstableApi
internal class LiveRecordMount private constructor(
    private val player: ExoPlayer, private val load: Any, val seed: LiveRecordPlaylist.Entry,
    val targetSeconds: Int, val current: () -> Boolean, private val reload: () -> Unit,
) {
    private var detached = false
    private var attached = false

    suspend fun detach() {
        check(current() && !detached && player.currentMediaItem?.localConfiguration?.tag === load)
        detached = true
        player.stop()
        player.clearMediaItems()
        // Drain the reader's queued stop before opening the sole replacement connection.
        val barrier = player.createMessage { _, _ -> }.send()
        check(withContext(Dispatchers.IO) { barrier.blockUntilDelivered(4_000) })
        check(current())
    }

    fun attach(buffer: LiveRecordStore.Buffer) {
        check(current() && detached && !attached && player.mediaItemCount == 0)
        val item = MediaItem.Builder().setUri(LOCAL + "index.m3u8").setTag(load).build()
        val source = HlsMediaSource.Factory(DataSource.Factory { LiveRecordReader(buffer) }).createMediaSource(item)
        attached = true
        player.setMediaSource(source)
        player.prepare()
    }

    fun target(delta: Long?): Long? {
        if (!current() || !attached || player.isPlayingAd || player.currentMediaItem?.localConfiguration?.tag !== load ||
            !player.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)) return null
        val timeline = player.currentTimeline
        if (timeline.windowCount != 1) return null
        val window = timeline.getWindow(0, Timeline.Window())
        if (!window.isLive || !window.isSeekable) return null
        return liveRecordSeek(window.durationMs, window.defaultPositionMs, player.currentPosition, delta)
    }

    fun stop() {
        if (!attached || !current()) return
        attached = false
        player.stop()
        player.clearMediaItems()
    }

    fun restore() {
        if (!detached || !current()) return
        stop()
        detached = false
        reload()
    }

    companion object {
        fun offered(player: ExoPlayer, playable: Playable, load: Any, current: () -> Boolean, reload: () -> Unit): LiveRecordMount? {
            if (!playable.isLiveRecordTransport() || player.playbackState != Player.STATE_READY || player.isPlayingAd ||
                player.currentMediaItemIndex != 0 || player.currentTimeline.windowCount != 1 ||
                player.currentTimeline.periodCount != 1) return null
            val window = player.currentTimeline.getWindow(0, Timeline.Window())
            val config = window.mediaItem.localConfiguration ?: return null
            if (!window.isLive || !window.isDynamic || config.tag !== load || config.uri.toString() != playable.url ||
                config.drmConfiguration != null || player.currentTracks.groups.any { group ->
                    (0 until group.length).any { group.getTrackFormat(it).drmInitData != null }
                }) return null
            val manifest = window.manifest as? HlsManifest ?: return null
            val list = manifest.mediaPlaylist
            if (list.baseUri != playable.url || list.hasEndTag || list.protectionSchemes != null ||
                list.mediaSequence < 0 || list.segments.size !in 1..2048 ||
                list.targetDurationUs !in 1_000_000L..30_000_000L || list.targetDurationUs % 1_000_000 != 0L ||
                list.trailingParts.isNotEmpty() || list.segments.any { segment ->
                    segment.drmInitData != null || segment.fullSegmentEncryptionKeyUri != null ||
                        segment.initializationSegment != null || segment.relativeDiscontinuitySequence != 0 ||
                        segment.hasGapTag || segment.parts.isNotEmpty() || segment.byteRangeLength != C.LENGTH_UNSET.toLong() ||
                        LiveRecordPlaylist.segmentUrl(playable.url, segment.url) == null
                }) return null
            val segment = list.segments.last()
            val entry = LiveRecordPlaylist.Entry(list.mediaSequence + list.segments.lastIndex,
                LiveRecordPlaylist.segmentUrl(playable.url, segment.url) ?: return null, segment.durationUs / 1000L,
                if (list.hasProgramDateTime) (list.startTimeUs + segment.relativeStartTimeUs) / 1000L else null)
            return LiveRecordMount(player, load, entry, (list.targetDurationUs / 1_000_000).toInt(), current, reload)
        }
    }
}
