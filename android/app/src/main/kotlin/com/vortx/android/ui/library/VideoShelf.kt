package com.vortx.android.ui.library

import com.vortx.android.profile.ContinueWatchingOwnerGate

internal enum class VideoSection { NEXT, SAVED, CHANNELS, PLAYLISTS }

internal enum class VideoKind(val pattern: Regex, val path: String, val section: VideoSection) {
    VIDEO(Regex("[A-Za-z0-9_-]{11}"), "watch?v=", VideoSection.SAVED),
    CHANNEL(Regex("UC[A-Za-z0-9_-]{22}"), "channel/", VideoSection.CHANNELS),
    HANDLE(Regex("@[A-Za-z0-9_.-]{3,30}"), "", VideoSection.CHANNELS),
    PLAYLIST(Regex("PL[A-Za-z0-9_-]{10,62}"), "playlist?list=", VideoSection.PLAYLISTS),
}

internal data class SavedVideo(val kind: VideoKind, val id: String, val label: String, val queued: Boolean = false, val pinned: Boolean = false) {
    init {
        require(kind.pattern.matches(id) && (!queued || kind == VideoKind.VIDEO && !pinned))
        require(label.length <= 80 && label == label.trim() && label.toByteArray().decodeToString() == label &&
            !unsafeLabel.containsMatchIn(label))
    }

    val section get() = if (queued) VideoSection.NEXT else kind.section
    val url get() = "https://www.youtube.com/${kind.path}$id"
    val key get() = if (kind == VideoKind.HANDLE) id.lowercase() else id

    companion object {
        private val unsafeLabel = Regex(
            """(?i)[\p{Cc}\p{Cf}\u2028\u2029/\\<>]|www\.|(?:data|file|magnet|javascript):|(?:token|password|key|auth)[\s\p{Z}]*=""",
        )
        private val route = Regex("""https://((?:(?:www|m)\.)?youtube\.com|youtu\.be)/([^?#]+)(?:\?([^#]+))?""")
        private val sharing = Regex("""(?:si|feature|t|start|pp|ab_channel|utm_(?:source|medium|campaign|content|term))=[A-Za-z0-9_.-]{1,256}""")

        /** Match the whole input before dropping tracking. Never decode escapes or forward the input. */
        fun parse(raw: String, label: String = ""): SavedVideo? {
            if (raw.length !in 1..1024 || raw.any { it.code !in 33..126 }) return null
            val name = label.trim { it.category == CharCategory.SPACE_SEPARATOR }
            fun row(kind: VideoKind, id: String) = try { SavedVideo(kind, id, name) } catch (_: IllegalArgumentException) { null }
            if (VideoKind.VIDEO.pattern.matches(raw)) return row(VideoKind.VIDEO, raw)
            val (host, path, query) = route.matchEntire(raw)?.destructured ?: return null
            val parameters = if (query.isEmpty()) emptyList() else query.split('&')
            if (parameters.distinctBy { it.substringBefore('=') }.size != parameters.size) return null
            val ids = parameters.filterNot(sharing::matches)
            if (host == "youtu.be") return if (ids.isEmpty()) row(VideoKind.VIDEO, path) else null
            if (ids.isNotEmpty()) {
                val field = ids.singleOrNull() ?: return null
                return when {
                    path == "watch" && field.startsWith("v=") -> row(VideoKind.VIDEO, field.drop(2))
                    path == "playlist" && field.startsWith("list=") -> row(VideoKind.PLAYLIST, field.drop(5))
                    else -> null
                }
            }
            return when {
                path.startsWith("shorts/") || path.startsWith("live/") -> row(VideoKind.VIDEO, path.substringAfter('/'))
                path.startsWith("channel/") -> row(VideoKind.CHANNEL, path.substringAfter('/'))
                else -> row(VideoKind.HANDLE, path)
            }
        }
    }
}

internal data class VideoShelf(val rows: List<SavedVideo> = emptyList()) {
    init { require(rows.size <= LIMIT && rows.distinctBy { it.key }.size == rows.size) }

    fun search(text: String) = rows.filter { it.label.contains(text.trim(), true) || it.id.contains(text.trim(), true) }
        .sortedByDescending { it.pinned }
    fun pin(row: SavedVideo) = if (row.queued) this
        else VideoShelf(rows.map { if (it == row) it.copy(pinned = !it.pinned) else it })
    fun remove(row: SavedVideo) = VideoShelf(rows - row)
    fun queue(row: SavedVideo) = if (row !in rows || row.kind != VideoKind.VIDEO) this
        else VideoShelf(rows - row + row.copy(queued = !row.queued, pinned = false))

    fun move(row: SavedVideo, direction: Int): VideoShelf {
        val group = rows.filter { it.section == row.section && it.pinned == row.pinned }
        val index = group.indexOf(row)
        if (index < 0 || direction !in listOf(-1, 1)) return this
        val other = group.getOrNull(index + direction) ?: return this
        return VideoShelf(rows.map { when (it) { row -> other; other -> row; else -> it } })
    }

    fun encode() = rows.joinToString("\n") { "${it.kind}\t${it.id}\t${if (it.queued) 1 else 0}\t${if (it.pinned) 1 else 0}\t${it.label}" }

    companion object {
        const val LIMIT = 100

        fun decode(raw: String?): VideoShelf? {
            if (raw == null) return VideoShelf()
            if (raw.length !in 1..16384) return null
            return try {
                VideoShelf(raw.split('\n', limit = LIMIT + 1).map { line ->
                    val fields = line.split('\t', limit = 6)
                    require(fields.size == 5 && fields[2] in listOf("0", "1") && fields[3] in listOf("0", "1"))
                    // Older shelves allowed queue pins. Preserve arrival order and discard only that flag.
                    val queued = fields[2] == "1"
                    SavedVideo(VideoKind.valueOf(fields[0]), fields[1], fields[4], queued, !queued && fields[3] == "1")
                })
            } catch (_: IllegalArgumentException) { null }
        }
    }
}

/** The opaque viewer slot includes the account generation, profile and parent binding. */
internal class VideoShelfAccess(
    scope: String, private val current: () -> Boolean,
    private val admit: (() -> Boolean) -> Boolean,
    private val get: (String) -> String?, private val put: (String, String?) -> Unit,
) {
    companion object {
        private const val SUFFIX = ".videos.v1"
        private val viewerSlot = Regex("""advisories[.]v1[.][0-9a-f]{64}[.][0-9a-f]{64}""")
        fun isShelfKey(key: String) = key.endsWith(SUFFIX) && viewerSlot.matches(key.removeSuffix(SUFFIX))
    }

    private val key = "$scope$SUFFIX"

    private fun <T> authorized(action: () -> T?): T? = ContinueWatchingOwnerGate.serialized {
        var result: T? = null
        if (admit {
            if (!current()) return@admit false
            result = action()
            current()
        }) result else null
    }

    private fun load() = try { VideoShelf.decode(get(key)) } catch (_: ClassCastException) { null }
    fun read() = authorized(::load)
    fun save(before: VideoShelf?, after: VideoShelf) = authorized {
        if (before == null && after.rows.isNotEmpty() || load() != before || !current()) return@authorized false
        put(key, after.encode().takeIf { it.isNotEmpty() })
        true
    } == true

    fun openLink(row: SavedVideo) = authorized { load()?.rows?.singleOrNull { it == row }?.url }
}
