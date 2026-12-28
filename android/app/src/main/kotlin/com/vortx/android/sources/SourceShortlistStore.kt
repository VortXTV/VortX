package com.vortx.android.sources

import android.content.SharedPreferences
import com.vortx.android.player.CaptionViewer

private fun shortlistKey(owner: String?, profile: String) =
    CaptionViewer.key(owner, profile)?.let { "source-shortlist.v1.$it" }

/** The same account/profile isolation and no-backup file as the other local presentation controls. */
internal class ShortlistStore(
    private val file: SharedPreferences,
    owner: String?,
    profile: String,
    private val current: () -> Boolean,
) {
    private val key = shortlistKey(owner, profile)

    fun read(): ShortlistSettings {
        if (key == null || !current()) return ShortlistSettings()
        return ShortlistSettings.read(runCatching { file.getString(key, null) }.getOrNull())
    }

    fun write(before: ShortlistSettings, next: ShortlistSettings): Boolean = synchronized(file) {
        if (key == null || !current() || read() != before || ShortlistSettings.read(next.encoded) != next) return false
        val editor = file.edit()
        if (next == ShortlistSettings()) editor.remove(key) else editor.putString(key, next.encoded)
        if (!current()) return false
        editor.apply()
        current() && read() == next
    }
}

internal fun forgetSourceShortlist(file: SharedPreferences, profile: String, owner: String?) {
    val key = shortlistKey(owner, profile) ?: return
    synchronized(file) { file.edit().remove(key).apply() }
}
