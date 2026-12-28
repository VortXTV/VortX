package com.vortx.android.player

import android.content.SharedPreferences
import com.vortx.android.profile.UserProfile
import com.vortx.android.skip.MountedSkipIdentity
import java.security.MessageDigest

private const val PREFIX = "scene.care.v1."
private fun digest(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
    .toHexString()

private fun scenePrefix(account: String, profile: String) = "$PREFIX${digest(account)}.${digest(profile)}."

internal fun hasScenePlans(file: SharedPreferences, account: String, profile: String): Boolean {
    val prefix = scenePrefix(account, profile)
    return file.all.keys.any { it.startsWith(prefix) }
}

internal fun sceneAdultIds(profiles: List<UserProfile>, deleted: Set<String>): Set<String> =
    profiles.filterNot { it.isKids || it.hasPin || it.id.isBlank() || it.id in deleted }.mapTo(hashSetOf()) { it.id }

/** Public roster transitions can retire a viewer before the next playback or picker publication. */
internal fun retiredPlayerProfiles(before: List<UserProfile>, after: List<UserProfile>): Set<String> {
    val previousParent = before.singleOrNull { it.isOwner }
    val nextParent = after.singleOrNull { it.isOwner }
    val parentChanged = previousParent?.id != nextParent?.id || previousParent?.usesOwnAccount != nextParent?.usesOwnAccount
    return before.mapNotNullTo(mutableSetOf()) { profile ->
        val next = after.singleOrNull { it.id == profile.id }
        profile.id.takeIf {
            next == null || next.isKids || next.hasPin || next.usesOwnAccount != profile.usesOwnAccount ||
                next.isOwner != profile.isOwner || parentChanged && !next.isOwner && !next.usesOwnAccount
        }
    }
}

internal fun retainSceneBinding(file: SharedPreferences, account: String, profile: String, slot: String) {
    val prefix = scenePrefix(account, profile)
    val keep = prefix + digest(slot) + "."
    val retired = file.all.keys.filter { it.startsWith(prefix) && !it.startsWith(keep) }
    if (retired.isNotEmpty()) file.edit().apply { retired.forEach(::remove) }.apply()
}

/** Account and profile prefixes permit pruning without retaining cleartext title or viewer IDs. */
internal fun sceneKey(
    account: String, profile: String, slot: String, title: MountedSkipIdentity, durationMs: Long,
): String? {
    if (account.isBlank() || profile.isBlank() || slot.isBlank() || durationMs !in 1..86_400_000L) return null
    val video = listOf(title.metaId, title.videoId, title.season.toString(), title.episode.toString(),
        durationMs.toString()).joinToString("") { "${it.length}:$it" }
    return scenePrefix(account, profile) + digest(slot) + "." + digest(video)
}

internal fun clearSceneCare(file: SharedPreferences): Boolean {
    val keys = file.all.keys.filter { it.startsWith(PREFIX) }
    if (keys.isNotEmpty()) file.edit().apply { keys.forEach(::remove) }.apply()
    return true
}

internal fun retainSceneCare(file: SharedPreferences, account: String, adultIds: Set<String>) {
    if (account.isBlank()) return
    val prefix = PREFIX + digest(account) + "."
    val keys = file.all.keys.filter { it.startsWith(prefix) }
    if (keys.isEmpty()) return
    val keep = adultIds.mapTo(hashSetOf(), ::digest)
    val retired = keys.filter { it.removePrefix(prefix).substringBefore('.') !in keep }
    if (retired.isNotEmpty()) file.edit().apply { retired.forEach(::remove) }.apply()
}

// Neither words nor actions may contain delimiters. Require the canonical form on read.
internal fun ScenePlan.encode() = buildString {
    append(enabled).append('|').append(maskWords).append('|').append(words.sorted().joinToString(","))
    for (range in ranges) append("|${range.startMs},${range.endMs},${range.action.name}")
}

internal fun decodeScenes(raw: String, durationMs: Long): ScenePlan? {
    if (raw.length !in 1..8192) return null
    return runCatching {
        val fields = raw.split('|', limit = 36)
        require(fields.size in 3..35)
        val ranges = fields.drop(3).map {
            val row = it.split(',')
            require(row.size == 3)
            SceneRange(row[0].toLong(), row[1].toLong(), SceneAction.valueOf(row[2]))
        }
        ScenePlan(fields[0].toBooleanStrict(), ranges, fields[1].toBooleanStrict(), requireNotNull(sceneWords(fields[2])))
            .takeIf { it.valid(durationMs) && it.encode() == raw }
    }.getOrNull()
}

/** Only explicit edits write to the player's backup-excluded preferences. Never touch sync settings. */
internal class SceneFile(
    private val file: SharedPreferences,
    private val key: String,
    private val durationMs: Long,
    private val current: () -> Boolean,
) {
    fun read(): ScenePlan? {
        if (!current()) return null
        if (!file.contains(key)) return ScenePlan()
        val raw = runCatching { file.getString(key, null) }.getOrNull() ?: return null
        return decodeScenes(raw, durationMs)
    }

    fun save(expected: ScenePlan, next: ScenePlan): Boolean = synchronized(file) {
        if (!next.valid(durationMs) || read() != expected || !current()) return@synchronized false
        val edit = file.edit()
        if (next.empty) edit.remove(key) else edit.putString(key, next.encode())
        edit.apply()
        true
    }
}
