package com.vortx.android.player

import android.content.SharedPreferences
import com.vortx.android.profile.UserProfile
import com.vortx.android.sources.trackViewerScope
import java.security.MessageDigest

private const val READING_PREFIX = "reading.v1."

/** The scope includes the authenticated account, selected profile and that profile's actual account slot. */
private fun readingDigest(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).toHexString()

private fun readingPrefix(owner: String, scope: String, generation: Long) =
    READING_PREFIX + readingDigest(owner) + "." + readingDigest("$generation|$scope") + "."

internal fun readingGlossaryKey(owner: String, scope: String, generation: Long, binding: String): String {
    require(owner.isNotBlank() && scope.isNotBlank() && generation > 0 && binding.isNotBlank())
    return readingPrefix(owner, scope, generation) + readingDigest(binding)
}

/** Only the freshly admitted viewer may retire a superseded link, including a shared parent. */
internal fun retainReadingBinding(file: SharedPreferences, key: String) {
    val prefix = key.substringBeforeLast('.') + "."
    val retired = file.all.keys.filter { it.startsWith(prefix) && it != key }
    if (retired.isNotEmpty()) file.edit().apply { retired.forEach(::remove) }.apply()
}

/** Only a complete, authenticated roster can prune removed, reassigned and newly restricted profiles. */
internal fun retainReadingGlossaries(
    file: SharedPreferences, owner: String, generation: Long, profiles: List<UserProfile>, slot: (UserProfile) -> String,
) {
    if (owner.isBlank() || generation < 1) return
    val prefix = READING_PREFIX + readingDigest(owner) + "."
    val keys = file.all.keys.filter {
        it.startsWith(prefix) || it.startsWith(READING_PREFIX) && '.' !in it.removePrefix(READING_PREFIX)
    }
    if (keys.isEmpty()) return
    val current = profiles.filterNot { it.isKids || it.hasPin }.mapTo(hashSetOf()) {
        readingPrefix(owner, trackViewerScope(owner, it.id, slot(it)), generation)
    }
    // An older key without a binding cannot establish who saved those words.
    val obsolete = keys.filterNot { it.substringBeforeLast('.') + "." in current }
    if (obsolete.isNotEmpty()) file.edit().apply { obsolete.forEach(::remove) }.apply()
}

internal fun clearReadingGlossaries(file: SharedPreferences) {
    val keys = file.all.keys.filter { it.startsWith(READING_PREFIX) }
    if (keys.isNotEmpty()) file.edit().apply { keys.forEach(::remove) }.apply()
}
