package com.vortx.android.advisories

import com.vortx.android.player.PlaybackStartupEvidence
import java.security.MessageDigest

internal enum class AdvisoryCategory(val label: String) {
    VIOLENCE("violence"), SEX("sex and nudity"), LANGUAGE("language"),
    SUBSTANCES("substances"), FRIGHTENING("frightening scenes");

    companion object {
        fun parse(token: String) = entries.singleOrNull { it.name.equals(token, true) || it.label.equals(token, true) }
    }
}

internal enum class Severity(val code: Char) { MILD('l'), MODERATE('m'), SEVERE('s') }
internal data class AdvisoryValue(val severity: Severity, val spoiler: Boolean = false)
internal typealias AdvisoryGuide = Map<AdvisoryCategory, AdvisoryValue>
internal data class AdvisoryRow(
    val category: AdvisoryCategory, val severity: Severity?, val personal: Boolean, val hidden: Boolean,
)

private fun digest(vararg components: String): String {
    val hash = MessageDigest.getInstance("SHA-256")
    components.forEach {
        hash.update("${it.length}:".toByteArray())
        hash.update(it.toByteArray())
    }
    return hash.digest().toHexString()
}

internal fun advisoryPrefix(account: String, profile: String) = "advisories.v1." + digest(account, profile) + "."

internal fun advisorySlot(account: String, generation: Long, profile: String, binding: String): String? {
    if (account.isBlank() || generation < 1 || profile.isBlank() || binding.isBlank()) return null
    return advisoryPrefix(account, profile) + digest(generation.toString(), binding)
}

/** No title, provider identifier, URL, free text or playback history belongs in the local guide. */
@ConsistentCopyVisibility
internal data class AdvisorySubject private constructor(val key: String) {
    fun encode(values: AdvisoryGuide) = key + "." + AdvisoryCategory.entries.joinToString("") { category ->
        val value = values[category] ?: return@joinToString "-"
        val letter = value.severity.code
        (if (value.spoiler) letter.uppercaseChar() else letter).toString()
    }

    fun decode(encoded: String?): AdvisoryGuide {
        if (encoded == null || !encoded.startsWith("$key.") ||
            encoded.length != key.length + 1 + AdvisoryCategory.entries.size) return emptyMap()
        val result = mutableMapOf<AdvisoryCategory, AdvisoryValue>()
        AdvisoryCategory.entries.forEachIndexed { index, category ->
            val code = encoded[key.length + 1 + index]
            if (code != '-') {
                val level = Severity.entries.singleOrNull { code == it.code || code == it.code.uppercaseChar() }
                    ?: return emptyMap()
                result[category] = AdvisoryValue(level, code.isUpperCase())
            }
        }
        return result
    }

    companion object {
        private fun valid(id: String) = id.length in 1..4096 && id.isNotBlank() && id == id.trim() &&
            id.none(Char::isISOControl) && id.toByteArray().decodeToString() == id

        fun title(type: String, id: String): AdvisorySubject? =
            if ((type == "movie" || type == "series") && valid(id)) AdvisorySubject(digest(type, id)) else null

        fun episode(id: String, video: String, season: Int?, number: Int?): AdvisorySubject? {
            if (!valid(id) || !valid(video) || video == id || season == null || season < 0 ||
                number == null || number <= 0) return null
            return AdvisorySubject(digest("episode", id, video, season.toString(), number.toString()))
        }
    }
}

internal data class AdvisorySettings(
    val enabled: Boolean = false,
    val categories: Set<AdvisoryCategory> = AdvisoryCategory.entries.toSet(),
    val seconds: Int = 10,
    val spoilers: Boolean = false,
) {
    val atStart get() = enabled && categories.isNotEmpty() && seconds in durations && seconds > 0

    fun present(metadata: AdvisoryGuide, personal: AdvisoryGuide): List<AdvisoryRow> {
        if (!enabled) return emptyList()
        return AdvisoryCategory.entries.filter { it in categories }.map { category ->
            val value = personal[category] ?: metadata[category]
            val hidden = value?.spoiler == true && !spoilers
            AdvisoryRow(category, value?.severity?.takeUnless { hidden }, category in personal, hidden)
        }
    }

    fun encode(): String = "$enabled|$seconds|$spoilers|" +
        AdvisoryCategory.entries.joinToString("") { if (it in categories) "1" else "0" }

    companion object {
        val durations = listOf(0, 5, 10, 15)
        fun read(value: String?): AdvisorySettings {
            if (value == null || value.length > 32) return AdvisorySettings()
            val parts = value.split('|')
            if (parts.size != 4) return AdvisorySettings()
            val seconds = parts[1].toIntOrNull()?.takeIf(durations::contains) ?: return AdvisorySettings()
            val selected = AdvisoryCategory.entries.filterIndexed { index, _ -> parts[3].getOrNull(index) == '1' }.toSet()
            val parsed = AdvisorySettings(parts[0] == "true", selected, seconds, parts[2] == "true")
            return if (parsed.encode() == value) parsed else AdvisorySettings()
        }
    }
}

/** Owned by the player visit, outside source, engine, load, seek and chapter keys. No disk writes. */
internal class AdvisoryStarts {
    private val shown = mutableSetOf<AdvisorySubject>()

    fun claim(subject: AdvisorySubject, evidence: PlaybackStartupEvidence, ready: Boolean): Boolean =
        ready && (evidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME ||
            evidence == PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK) && shown.add(subject)
}

internal fun playbackAdvisorySubject(
    viewer: String?, owner: String, bound: Boolean, privateSession: Boolean, type: String, id: String,
    video: String, selected: String?, season: Int?, number: Int?,
): AdvisorySubject? {
    if (viewer.isNullOrBlank() || viewer != owner || !bound || privateSession ||
        selected != null && selected != video) return null
    return when (type) {
        "movie" -> AdvisorySubject.title(type, id)?.takeIf { video == id && season == null && number == null }
        "series" -> AdvisorySubject.episode(id, video, season, number)
        else -> null
    }
}

internal data class AdvisorySnapshot(val settings: AdvisorySettings, val guides: Map<AdvisorySubject, AdvisoryGuide>) {
    fun permits(live: AdvisorySnapshot?, next: AdvisorySnapshot, current: Boolean): Boolean =
        current && live == this && guides.keys == next.guides.keys && next.settings.seconds in AdvisorySettings.durations &&
            (!next.settings.enabled || next.settings.categories.isNotEmpty())
}
