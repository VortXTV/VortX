package com.vortx.android.player.mpv

import com.vortx.android.player.ReplayCaption
import com.vortx.android.player.ReplayCaptionOwner
import org.json.JSONArray

/** Confined to the player's subtitle gate. No demuxer track change, file mount or frame-rate estimate. */
internal class MpvReplay(
    private val read: (String) -> String?,
    private val write: (String, String) -> Unit,
    private val command: (Array<String>) -> Unit,
    gate: Any,
) {
    private val captions = ReplayCaptionOwner(gate)
    private val steps by lazy {
        runCatching {
            val list = JSONArray(read("command-list") ?: "[]")
            (0 until list.length()).mapNotNull { list.optJSONObject(it)?.optString("name") }.toSet()
        }.getOrDefault(emptySet())
    }

    private fun name(backward: Boolean) = if (backward) "frame-back-step" else "frame-step"

    fun canStep(backward: Boolean) = read("pause") == "yes" && read("seeking") == "no" &&
        read("paused-for-cache") == "no" && (read("vid")?.toIntOrNull() ?: -1) > 0 && name(backward) in steps

    fun step(backward: Boolean): Boolean {
        if (!canStep(backward)) return false
        command(arrayOf(name(backward)))
        return true
    }

    // Off leaves the file's preferred subtitle held but hidden. Reveal that exact track only.
    fun hiddenId(): Int? = if (captions.active || read("sub-visibility") != "no" || read("secondary-sid") != "no") null
        else read("sid")?.toIntOrNull()?.takeIf { it > 0 }

    fun show(track: Int, owns: () -> Boolean): ReplayCaption? {
        if (!owns() || hiddenId() != track) return null
        fun showing() = owns() && read("sid")?.toIntOrNull() == track && read("sub-visibility") == "yes"
        write("sub-visibility", "yes")
        if (!showing()) return null
        return captions.hold(::showing) { if (showing()) write("sub-visibility", "no") }
    }

    val active get() = captions.active
    fun end() = captions.end()
}
