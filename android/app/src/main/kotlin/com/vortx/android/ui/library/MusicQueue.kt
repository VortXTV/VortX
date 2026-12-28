package com.vortx.android.ui.library

import com.vortx.android.downloads.DownloadExport

private val audioExtensions = setOf("mp3", "m4a", "aac", "flac", "wav", "ogg", "oga", "opus", "amr")
private val audioTypes = setOf("mpeg", "mp3", "mp4", "m4a", "x-m4a", "aac", "x-aac", "flac", "x-flac",
    "wav", "x-wav", "wave", "vnd.wave", "ogg", "opus", "amr", "amr-wb", "vorbis")

internal fun musicDocument(authority: String, id: String) = when (authority) {
    "com.android.externalstorage.documents" -> DownloadExport.allowedFolder(id) &&
        id.substringAfterLast('.').lowercase() in audioExtensions
    "com.android.providers.media.documents" -> id.matches(Regex("audio:[1-9][0-9]{0,18}"))
    "com.android.providers.downloads.documents" -> id.matches(Regex("(msf:)?[1-9][0-9]{0,18}"))
    else -> false
}

internal fun musicFile(name: String, mime: String) = name.length in 1..255 && name.substringBeforeLast('.').isNotBlank() &&
    name.none { it.isISOControl() || it.category == CharCategory.FORMAT || it == '/' || it == '\\' } &&
    name.substringAfterLast('.', "").lowercase() in audioExtensions &&
    mime.startsWith("audio/") && mime.substringAfter('/') in audioTypes

internal class MusicTrack(val uri: String, val name: String)

/** Each play has a fresh callback identity, including a resume of the same document. */
internal data class MusicQueue(
    val rows: List<MusicTrack> = emptyList(), val index: Int = 0,
    val ticket: Any? = null, val position: Int = 0, val duration: Int = 0, val failed: Boolean = false,
) {
    val selected get() = rows.getOrNull(index)
    fun add(files: List<MusicTrack>) = copy(rows = (rows + files).distinctBy { it.uri })
    fun search(query: String) = rows.filter { it.name.contains(query.trim(), ignoreCase = true) }
    fun play(track: MusicTrack): MusicQueue = when {
        selected === track -> copy(ticket = Any(), failed = false, position = if (position == duration) 0 else position)
        track in rows -> MusicQueue(rows, rows.indexOf(track), Any())
        else -> this
    }
    fun pause() = copy(ticket = null)
    fun seek(ms: Int) = copy(position = ms.coerceIn(0, duration))
    fun skip(delta: Int) = rows.getOrNull(index + delta)?.let(::play) ?: this
    fun end(attempt: Any, success: Boolean): MusicQueue = when {
        ticket !== attempt -> this
        !success || duration <= 0 -> copy(ticket = null, position = 0, failed = true)
        index == rows.lastIndex -> copy(ticket = null, position = 0)
        else -> skip(1)
    }
    fun remove(track: MusicTrack): MusicQueue {
        val left = rows - track
        return if (track === selected) MusicQueue(left, index.coerceAtMost(left.lastIndex).coerceAtLeast(0))
        else copy(rows = left, index = left.indexOf(selected).coerceAtLeast(0))
    }
}
