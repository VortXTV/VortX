package com.vortx.android.player.subtitles

import java.util.Locale

/**
 * A subtitle file dropped onto the player from another app on an Android tablet, a foldable, a Chromebook or a
 * phone in split screen (design S6). Which drags the player offers itself to, which dropped items it looks at, and
 * which one it takes. Reading the file, and every check on its content, belongs to [ViewerSubtitleFile], exactly as
 * for a file picked from the subtitle list. Nothing here touches the network or storage.
 */
internal object SubtitleFileDrop {
    /** The subtitle formats [ViewerSubtitleFile.load] reads, including local SAMI sidecars. */
    val EXTENSIONS: Set<String> = setOf("srt", "vtt", "ass", "ssa", "smi", "sami")

    /** The most dropped items looked at; the first one named like a subtitle file is taken. */
    const val MAX_ITEMS = 8

    /**
     * The types a drag announces before its items arrive. Subtitle files travel under their own types, or under a
     * generic one when the sharing app does not know the ending; a picture, a video, a page or an app link never
     * holds a subtitle file, so the player does not light up for it.
     */
    private val MAY_BE_SUBTITLE_TYPES = setOf(
        "application/x-subrip", "application/srt", "text/srt", "text/x-srt", "text/vtt",
        "text/x-ssa", "text/x-ass", "application/x-ssa", "application/x-ass",
        "application/x-sami", "application/sami", "application/x-smi", "text/sami", "text/x-sami", "text/smi",
        "application/octet-stream", "text/plain", "text/uri-list",
    )

    /**
     * Whether a drop takes the item named [name]: a subtitle file, by its name (Apple `takesDrop(named:)`). Only the
     * last part of a path counts, and a name that is only an ending, such as ".srt", is no file name.
     */
    fun takes(name: String?): Boolean {
        val file = name?.substringAfterLast('/') ?: return false
        val dot = file.lastIndexOf('.')
        return dot > 0 && file.substring(dot + 1).lowercase(Locale.ROOT) in EXTENSIONS
    }

    /** Whether a drag announcing [mimeTypes] may hold a subtitle file; its names arrive only with the drop. */
    fun mayCarry(mimeTypes: Collection<String>): Boolean =
        mimeTypes.any { it.substringBefore(';').trim().lowercase(Locale.ROOT) in MAY_BE_SUBTITLE_TYPES }

    /**
     * The dropped addresses worth asking for a name: documents another app shares (`content:`), in drop order and
     * at most [MAX_ITEMS]. A file path from another app is unreadable here and a web address is never fetched.
     */
    fun candidates(addresses: List<String?>): List<String> =
        addresses.filterNotNull().filter { it.substringBefore(':', "").equals("content", ignoreCase = true) }
            .take(MAX_ITEMS)

    /**
     * Reads the first of [items] whose name says it is a subtitle file, and nothing else; null when none is, so the
     * drop takes nothing and says nothing. [release] gives the drop's read grant back once, whatever happens.
     */
    fun <T> readFirst(
        items: List<T>,
        nameOf: (T) -> String?,
        read: (T) -> ViewerSubtitleFile.Result,
        release: () -> Unit,
    ): ViewerSubtitleFile.Result? = try {
        items.firstOrNull { takes(nameOf(it)) }?.let(read)
    } finally {
        release()
    }
}
