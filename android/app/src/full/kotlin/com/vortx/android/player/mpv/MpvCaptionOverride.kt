package com.vortx.android.player.mpv

import com.vortx.android.player.PlaybackOverride

/** Caller holds the player generation gate. The original value belongs only to this loaded file. */
internal class MpvCaptionOverride(
    private val entry: () -> MpvMetadataLoadIdentity.Read?,
    private val read: (String) -> String?,
    private val write: (String, String) -> Unit,
) {
    private data class Scope(val file: MpvMetadataLoadIdentity.Read, val track: Int, val original: String)
    // A pending write is not an enabled state. Only a live read of "force" can expose Restore.
    private var restore: Scope? = null

    fun offer(): PlaybackOverride? {
        val file = entry() ?: return null
        if (restore?.file != file) restore = null
        val mode = read("sub-ass-override") ?: return null
        if (entry() != file) return null
        if (mode == "force") {
            // An earlier app change can always be undone on this file, even with captions now hidden.
            return restore?.let { PlaybackOverride(true, it) }
        }
        if (mode !in listOf("yes", "no", "scale")) return null
        restore = null
        if (read("sub-visibility") != "yes") return null
        val track = read("sid")?.toIntOrNull()?.takeIf { it > 0 } ?: return null
        if (read("current-tracks/sub/id")?.toIntOrNull() != track ||
            read("current-tracks/sub/codec") !in listOf("ass", "ssa") ||
            read("sid")?.toIntOrNull() != track || entry() != file) return null
        return PlaybackOverride(false, Scope(file, track, mode))
    }

    fun toggle(shown: PlaybackOverride): Boolean {
        val scope = shown.scope as? Scope ?: return false
        if (offer() != shown) return false
        val target = if (shown.enabled) scope.original else "force"
        // File-local libass styling preserves the script and its inline tags. Never use "strip".
        restore = scope
        write("file-local-options/sub-ass-override", target)
        if (entry() != scope.file) return false
        val observed = read("sub-ass-override") ?: return false
        if (entry() != scope.file) return false
        if (observed in listOf("yes", "no", "scale")) restore = null
        return observed == target
    }
}
