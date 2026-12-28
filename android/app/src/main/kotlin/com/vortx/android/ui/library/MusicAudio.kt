package com.vortx.android.ui.library

import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaPlayer
import android.net.Uri
import android.os.CancellationSignal
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.Os
import android.system.OsConstants
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.FileDescriptor
import kotlinx.coroutines.*

internal fun musicPicker() = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
    addCategory(Intent.CATEGORY_OPENABLE)
    putExtra(Intent.EXTRA_LOCAL_ONLY, true)
    putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
    type = "audio/*"
}

@Suppress("DEPRECATION")
private fun Context.localTrack(uri: Uri, signal: CancellationSignal): MusicTrack {
    signal.throwIfCanceled()
    val authority = requireNotNull(uri.authority)
    val id = DocumentsContract.getDocumentId(uri)
    require(musicDocument(authority, id) && DocumentsContract.buildDocumentUri(authority, id) == uri)
    val provider = requireNotNull(packageManager.resolveContentProvider(authority, 0))
    require(provider.applicationInfo.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0)
    val columns = arrayOf(Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE, Document.COLUMN_FLAGS)
    return contentResolver.query(uri, columns, null, null, null, signal).use { row ->
        require(row != null && row.count == 1 && row.moveToFirst())
        val name = requireNotNull(row.getString(0))
        require(musicFile(name, requireNotNull(row.getString(1))) && row.getInt(2) and Document.FLAG_VIRTUAL_DOCUMENT == 0)
        MusicTrack(uri.toString(), name)
    }
}

/** Only a local descriptor reaches the decoder. No URL, playlist resolver, stored grant or media session. */
internal class MusicAudio(
    private val app: Context, private val scope: CoroutineScope, private val current: () -> Boolean,
    private val close: () -> Unit,
) {
    var queue by mutableStateOf(MusicQueue())
        private set
    var reading by mutableStateOf(false)
        private set
    var invalid by mutableStateOf(false)
        private set
    private val manager = app.getSystemService(AudioManager::class.java)
    private var focus: AudioFocusRequest? = null
    private var player: MediaPlayer? = null
    private var job: Job? = null
    private var signal: CancellationSignal? = null
    private var startedAt = 0L

    private fun release() {
        job?.cancel()
        signal?.cancel()
        job = null
        signal = null
        val old = player
        player = null
        try { old?.release() } finally {
            focus?.let { manager?.abandonAudioFocusRequest(it) }
            focus = null
        }
        reading = false
    }

    fun clear() {
        queue = MusicQueue()
        invalid = false
        release()
    }

    fun exit() { clear(); close() }

    fun readSelection(data: Intent?) {
        if (!current() || reading || queue.ticket != null) return
        val cancel = CancellationSignal().also { signal = it }
        reading = true
        invalid = false
        job = scope.launch {
            try {
                val files = withContext(Dispatchers.IO) {
                    val clip = data?.clipData
                    val uris = if (clip == null) listOf(requireNotNull(data?.data)) else {
                        require(clip.itemCount in 1..128)
                        List(clip.itemCount) { requireNotNull(clip.getItemAt(it).uri) }
                            .also { require(data.data == null || data.data in it) }
                    }
                    uris.distinct().map { ensureActive(); app.localTrack(it, cancel) }
                }
                if (current()) queue = queue.add(files)
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { if (signal === cancel) invalid = true }
            finally { if (signal === cancel) reading = false }
        }
    }

    fun change(next: MusicQueue) {
        if (!current() || reading) return
        val old = queue.ticket
        queue = next
        if (old === next.ticket) return
        release()
        val attempt = next.ticket ?: return
        invalid = false
        val cancel = CancellationSignal().also { signal = it }
        startedAt = SystemClock.elapsedRealtime()
        job = scope.launch {
            try {
                withContext(Dispatchers.IO) {
                    val track = requireNotNull(next.selected)
                    val uri = Uri.parse(track.uri)
                    require(app.localTrack(uri, cancel).name == track.name)
                    requireNotNull(app.contentResolver.openFileDescriptor(uri, "r", cancel)).use { file ->
                        require(OsConstants.S_ISREG(Os.fstat(file.fileDescriptor).st_mode) && file.statSize > 0)
                        withContext(Dispatchers.Main.immediate) { prepare(attempt, file.fileDescriptor) }
                    }
                }
            } catch (e: CancellationException) { throw e }
            catch (_: Exception) { finish(attempt, false) }
        }
    }

    private fun finish(attempt: Any, success: Boolean) {
        if (queue.ticket !== attempt) return
        if (current()) change(queue.end(attempt, success)) else exit()
    }

    private fun prepare(attempt: Any, file: FileDescriptor) {
        fun valid() = queue.ticket === attempt && current()
        if (!valid()) return finish(attempt, false)
        val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
        val output = MediaPlayer().also { player = it }
        var started = false
        output.setAudioAttributes(attributes)
        output.setDataSource(file)
        output.setOnErrorListener { _, _, _ -> finish(attempt, false); true }
        output.setOnCompletionListener { finish(attempt, started) }
        output.setOnPreparedListener {
            try {
                check(valid())
                val tracks = it.trackInfo
                require(it.duration > 0 && tracks.any { t -> t.trackType == MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_AUDIO } &&
                    tracks.none { t -> t.trackType == MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_VIDEO })
                val request = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(attributes).setWillPauseWhenDucked(true)
                    .setOnAudioFocusChangeListener { event ->
                        if (event != AudioManager.AUDIOFOCUS_GAIN && queue.ticket === attempt) exit()
                    }.build()
                focus = request
                check(manager?.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED && valid())
                queue = queue.copy(duration = it.duration)
                if (queue.position > 0) it.seekTo(queue.position)
                it.start()
                started = true
            } catch (_: Exception) { finish(attempt, false) }
        }
        output.prepareAsync()
    }

    fun tick() {
        val attempt = queue.ticket ?: return
        if (focus != null) runCatching { queue = queue.seek(checkNotNull(player).currentPosition) }
            .onFailure { finish(attempt, false) }
        else if (SystemClock.elapsedRealtime() - startedAt >= 15_000) finish(attempt, false)
    }

    fun seek(ms: Int) {
        if (!current() || reading) return
        queue = queue.seek(ms)
        val attempt = queue.ticket ?: return
        if (focus != null) runCatching { player?.seekTo(queue.position) }.onFailure { finish(attempt, false) }
    }
}
