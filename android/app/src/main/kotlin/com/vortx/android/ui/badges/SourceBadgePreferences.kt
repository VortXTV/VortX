package com.vortx.android.ui.badges

import org.json.JSONObject
import java.security.MessageDigest

internal val badgeCategories = listOf("quality", "range", "audio", "sourceType", "codec", "direct", "size", "seeders", "languages")
internal val badgeHex = Regex("#[0-9A-Fa-f]{6}")

internal data class BadgePreferences(
    val style: String = "classic",
    val seen: Boolean = false,
    val tints: Map<String, String> = emptyMap(),
) {
    val tintJson: String get() = tints.toSortedMap().entries.joinToString(",", "{", "}") { (key, value) ->
        "\"$key\":\"$value\""
    }

    fun choose(value: String) = copy(style = styleOrClassic(value), seen = true)

    fun canOffer(hasRows: Boolean, kids: Boolean, blocked: Boolean, playing: Boolean) =
        hasRows && !seen && !kids && !blocked && !playing

    companion object {
        private fun styleOrClassic(raw: Any?) = when (raw) {
            "plain" -> "plain"
            "tinted" -> "tinted"
            else -> "classic"
        }

        fun read(style: Any?, seen: Any?, tints: Any?): BadgePreferences {
            val obj = (tints as? String)?.let { runCatching { JSONObject(it) }.getOrNull() }
            return BadgePreferences(styleOrClassic(style), seen == true, obj?.let(::validTints).orEmpty())
        }

        fun validTints(obj: JSONObject) = badgeCategories.mapNotNull { key ->
            (obj.opt(key) as? String)?.takeIf(badgeHex::matches)?.let { key to it.uppercase() }
        }.toMap()
    }
}

/** Missing fields preserve the existing selection. Only an empty object clears the tint map. */
internal data class BadgePatch(
    val style: String? = null, val seen: Boolean? = null, val tints: Map<String, String>? = null,
) {
    val isEmpty get() = style == null && seen == null && tints == null

    fun appliedTo(old: BadgePreferences) =
        BadgePreferences(style ?: old.style, seen ?: old.seen, tints ?: old.tints)

    companion object {
        fun read(settings: JSONObject) = BadgePatch(
            (settings.opt("badgeStyle") as? String)?.takeIf { it == "classic" || it == "plain" || it == "tinted" },
            settings.opt("badgeStyleChooserSeen") as? Boolean,
            settings.optJSONObject("badgeTints")?.let { raw ->
                BadgePreferences.validTints(raw).takeIf { raw.length() == 0 || it.isNotEmpty() }
            },
        )

        fun change(old: BadgePreferences, next: BadgePreferences) = BadgePatch(
            next.style.takeUnless { old.style == it }, next.seen.takeUnless { old.seen == it },
            next.tints.takeUnless { old.tints == it },
        )
    }
}

/** Never let key repeats close the dialog under a held remote button. */
internal class BadgePress {
    private var held: Int? = null
    fun cancel() { held = null }

    fun activate(code: Int, down: Boolean, repeat: Int): Boolean {
        if (down) {
            if (repeat == 0) held = code
            return false
        }
        val released = held == code
        cancel()
        return released
    }
}

/** Only the selected profile can translate between local backup keys and typed roster fields. */
internal class BadgeKeys private constructor(private val suffix: String) {
    val style = "vortx.streams.badgeStyle.$suffix"
    val seen = "vortx.streams.badgeStyleChooserSeen.$suffix"
    val tints = "vortx.streams.badgeTints.$suffix"
    val names = setOf(style, seen, tints)

    companion object {
        fun forProfile(owner: String?, profile: String): BadgeKeys? {
            if (owner.isNullOrBlank() || profile.isBlank()) return null
            // The default profile id is shared by every account. Do not put account identifiers in a file.
            val scope = "badges|${owner.length}|$owner|$profile"
            val bytes = MessageDigest.getInstance("SHA-256").digest(scope.toByteArray())
            return BadgeKeys(bytes.joinToString("") { "%02x".format(it) })
        }
    }
}
