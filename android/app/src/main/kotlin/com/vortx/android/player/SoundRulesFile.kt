package com.vortx.android.player

import android.content.SharedPreferences

/** One slot in the local, backup-excluded caption/sound file. The viewer key is already opaque. */
internal class SoundRulesFile(private val file: SharedPreferences, viewerKey: String) {
    val key = "sound.rules.v1.$viewerKey"

    fun read() = SoundRules.decode(try { file.getString(key, null) } catch (_: ClassCastException) { null })

    // The caller holds the profile gate. Reject a stale settings page, including a return to the same viewer.
    fun replace(expected: SoundRules, next: SoundRules, current: () -> Boolean): Boolean {
        if (!current() || read() != expected || next == expected) return false
        val edit = file.edit()
        if (next == SoundRules()) edit.remove(key) else edit.putString(key, next.encode())
        edit.apply()
        return true
    }
}
