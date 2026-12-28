package com.vortx.android.ui.badges

import com.vortx.android.engine.OHJson
import org.json.JSONArray
import org.json.JSONObject

internal enum class BadgePreset { All, Essentials, Technical }

internal data class PresentedBadge(val kind: String, val raw: String, val spoken: String)
internal data class BadgeImport(val pack: BadgePack, val projected: Int = 0, val skipped: Int = 0)

/** A presentation override only. It owns no source text, matchers, account fields or ranking data. */
internal data class BadgePack(
    val style: String = "classic",
    val order: List<String> = badgeCategories,
    val hidden: Set<String> = emptySet(),
    val tints: Map<String, String> = emptyMap(),
) {
    init {
        require(style in setOf("classic", "plain", "tinted"))
        require(order.size == badgeCategories.size && order.containsAll(badgeCategories))
        require(hidden.all { it in badgeCategories })
        require(tints.all { (id, value) -> id in badgeCategories && badgeHex.matches(value) })
    }

    fun preferences() = BadgePreferences(style, seen = true, tints)
    fun toggle(id: String) = copy(hidden = if (id in hidden) hidden - id else hidden + id)

    fun move(id: String, direction: Int): BadgePack {
        val from = order.indexOf(id)
        val to = from + direction
        if (from < 0 || to !in order.indices || direction !in setOf(-1, 1)) return this
        return copy(order = order.toMutableList().apply { add(to, removeAt(from)) })
    }

    fun preset(preset: BadgePreset): BadgePack = when (preset) {
        BadgePreset.All -> copy(order = badgeCategories, hidden = emptySet())
        BadgePreset.Essentials -> copy(order = badgeCategories, hidden = setOf("sourceType", "codec", "direct", "seeders"))
        BadgePreset.Technical -> copy(order = listOf("quality", "codec", "range", "audio", "sourceType",
            "direct", "size", "seeders", "languages"), hidden = emptySet())
    }

    /** Preserve order within a category. Warnings and unrecognised facts stay visible and outside the editor. */
    fun arrange(catalog: BadgeCatalogue, quality: String?, pills: List<String>, facts: List<String>): List<PresentedBadge> {
        val items = mutableListOf<Pair<Int, PresentedBadge>>()
        fun add(kind: String, raw: String) {
            val resolved = catalog.resolve(kind, raw)
            if (resolved?.category in hidden) return
            val index = resolved?.category?.let(order::indexOf) ?: -1
            items += index to PresentedBadge(kind, raw, resolved?.spoken ?: raw)
        }
        quality?.let { add("quality", it) }
        pills.forEach { add("pill", it) }
        facts.forEach { add("fact", it) }
        return items.sortedBy { it.first }.map { it.second }
    }

    fun json(): String = JSONObject().put("version", 1).put("style", style)
        .put("order", JSONArray(order)).put("hidden", JSONArray(order.filter { it in hidden }))
        .put("tints", JSONObject(tints)).toString()

    companion object {
        const val MAX_BYTES = 64 * 1024
        private val fields = setOf("version", "style", "order", "hidden", "tints")

        fun from(prefs: BadgePreferences) = BadgePack(prefs.style, tints = prefs.tints)

        private fun parse(text: String): OHJson.Obj {
            require(text.length <= MAX_BYTES)
            val bytes = text.encodeToByteArray(throwOnInvalidSequence = true)
            require(bytes.size <= MAX_BYTES)
            return OHJson.Obj(bytes)
        }

        private fun read(obj: OHJson.Obj): BadgePack {
            require(obj.keys == fields && OHJson.integer(obj.raw("version")) == 1L)
            fun categories(field: String): List<String> {
                val items = OHJson.array(obj.raw(field))
                require(items.size <= badgeCategories.size)
                return items.map(OHJson::text).also { require(it.distinct().size == it.size) }
            }
            val tints = obj.obj("tints")
            require(tints.keys.all { it in badgeCategories })
            return BadgePack(obj.text("style"), categories("order"), categories("hidden").toSet(),
                tints.keys.associateWith { tints.text(it).also { hex -> require(badgeHex.matches(hex)) }.uppercase() })
        }

        fun decode(text: String): BadgePack? = try { read(parse(text)) } catch (_: Exception) { null }

        fun preview(text: String, base: BadgePack): BadgeImport? = try {
            val obj = parse(text)
            if ("filters" in obj.keys && obj.keys.none { it in fields }) project(obj, base)
            else BadgeImport(read(obj))
        } catch (_: Exception) { null }

        /** Only exact familiar names are portable. Never interpret patterns, group IDs, URLs or artwork. */
        private fun project(obj: OHJson.Obj, base: BadgePack): BadgeImport {
            val rows = OHJson.array(obj.raw("filters"))
            val mapped = linkedSetOf<String>()
            val hidden = mutableSetOf<String>()
            val tints = mutableMapOf<String, String>()
            for (raw in rows) {
                val row = OHJson.Obj(raw)
                val name = row.text("name").lowercase().replace(" ", "").replace("-", "").replace("_", "")
                val enabled = when (OHJson.utf8(row.raw("isEnabled"))) {
                    "true" -> true
                    "false" -> false
                    else -> error("Invalid visibility")
                }
                // Validate field types even on ignored rows. Only the first match supplies a category colour.
                val hex = row["tagColor"]?.takeUnless { OHJson.utf8(it) == "null" }?.let(OHJson::text)
                val id = when (name) {
                    "quality", "resolution", "4k", "2160p", "1080p", "720p" -> "quality"
                    "range", "dynamicrange", "hdr", "hdr10", "hdr10+", "dv", "dolbyvision" -> "range"
                    "audio", "audiocodec", "audioformat", "atmos", "dolbyatmos", "dts", "truehd" -> "audio"
                    "sourcetype", "source", "remux", "bluray", "web", "webdl" -> "sourceType"
                    "codec", "videocodec", "hevc", "av1", "h264", "h.264", "h265", "h.265" -> "codec"
                    "direct" -> "direct"
                    "size", "filesize" -> "size"
                    "seeders", "seeds" -> "seeders"
                    "language", "languages", "audiolanguages" -> "languages"
                    else -> continue
                }
                if (!mapped.add(id)) continue
                if (!enabled) hidden += id
                if (hex != null) {
                    require(badgeHex.matches(hex))
                    tints[id] = hex.uppercase()
                }
            }
            require(mapped.isNotEmpty())
            val pack = base.copy(style = "tinted", order = mapped.toList() + badgeCategories.filterNot { it in mapped },
                hidden = hidden, tints = tints)
            return BadgeImport(pack, mapped.size, rows.size - mapped.size)
        }
    }
}
