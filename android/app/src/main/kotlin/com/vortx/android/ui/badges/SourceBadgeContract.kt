package com.vortx.android.ui.badges

import org.json.JSONArray
import org.json.JSONObject

internal data class BadgeSegment(val command: String, val values: List<Float>)
private val arities = mapOf("M" to 2, "L" to 2, "H" to 1, "V" to 1, "C" to 6, "Q" to 4, "Z" to 0)
private val number = Regex("""-?(0|[1-9][0-9]*)(\.[0-9]+)?""")

/** Only the explicit, space-separated absolute commands in source-badges-v1. */
internal fun parseBadgePath(d: String): List<BadgeSegment> {
    val tokens = d.split(' ')
    require(tokens.first() == "M")
    var i = 0
    return buildList {
        while (i < tokens.size) {
            val command = tokens[i++]
            val arity = requireNotNull(arities[command])
            require(i + arity <= tokens.size)
            add(BadgeSegment(command, List(arity) {
                val token = tokens[i++]
                require(number.matches(token))
                token.toFloat().also { require(it.isFinite()) }
            }))
        }
    }
}

internal inline fun JSONArray.objects(block: (JSONObject) -> Unit) {
    for (i in 0 until length()) block(getJSONObject(i))
}

internal data class ResolvedBadge(
    val definition: JSONObject,
    val values: Map<String, String>,
) {
    val id = definition.getString("id")
    val category = definition.getString("category")
    private val suffix = values["channels"]?.let { " $it" }.orEmpty()
    val label = expand(definition.getString("label")) + suffix
    val shortLabel = (definition.opt("shortLabel") as? String)?.plus(suffix)
    val spoken = expand(definition.getString("spoken")) + suffix
    fun expand(template: String) = values.entries.fold(template) { text, (name, value) ->
        text.replace("{$name}", value)
    }
}

/** The packaged data is the drawing subset of the checked-in contract. No row text is parsed as a path. */
internal class BadgeCatalogue(val data: JSONObject) {
    private val definitions = buildMap {
        data.getJSONArray("badges").objects { put(it.getString("id"), it) }
    }
    private val lookup = data.getJSONObject("lookup")
    private val languages = data.getJSONObject("languageNames")
    private val patterns = lookup.getJSONObject("factPatterns")
    private val size = Regex(patterns.getString("size"))
    private val seeds = Regex(patterns.getString("seeders"))
    private val codes = Regex(patterns.getString("languages"))
    private val audio = Regex("""(.+) (5\.1|7\.1)""")

    fun resolve(kind: String, raw: String): ResolvedBadge? {
        val values = mutableMapOf<String, String>()
        val id = when (kind) {
            "quality" -> lookup.getJSONObject("quality").optString(raw, "quality.other").also { values["label"] = raw }
            "cached" -> if (raw == "showsCached on Android TV") "cached.instant" else "cached.cached"
            "pill" -> {
                val channels = audio.matchEntire(raw)
                val key = channels?.groupValues?.get(1) ?: raw
                val badge = lookup.getJSONObject("pills").opt(key) as? String ?: return null
                if (channels != null) {
                    if (!badge.startsWith("audio.")) return null
                    values["channels"] = channels.groupValues[2]
                }
                badge
            }
            "fact" -> lookup.getJSONObject("facts").opt(raw) as? String ?: when {
                size.matches(raw) -> {
                    val (n, unit) = size.matchEntire(raw)!!.destructured
                    values["number"] = n
                    values["unit"] = unit
                    values["unitWord"] = definitions.getValue("size").getJSONObject("unitWords").getString(unit)
                    "size"
                }
                seeds.matches(raw) -> {
                    val (count, word) = seeds.matchEntire(raw)!!.destructured
                    values["count"] = count
                    values["word"] = word
                    "seeders"
                }
                codes.matches(raw) -> {
                    val names = raw.split(' ').map { languages.optString(it.lowercase(), it) }
                    values["codes"] = raw
                    values["names"] = if (names.size == 1) names.first()
                        else names.dropLast(1).joinToString(", ") + " and " + names.last()
                    "languages"
                }
                else -> return null
            }
            else -> return null
        }
        return ResolvedBadge(definitions.getValue(id), values)
    }
}
