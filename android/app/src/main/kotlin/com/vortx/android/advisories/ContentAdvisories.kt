package com.vortx.android.advisories

import org.json.JSONObject

/** Extract only explicit, attributed facts from the one selected metadata record. Never retain prose. */
@ConsistentCopyVisibility
data class ContentAdvisories private constructor(private val facts: Map<AdvisorySubject, AdvisoryGuide>) {
    internal operator fun get(subject: AdvisorySubject): AdvisoryGuide = facts[subject].orEmpty()
    override fun toString() = "ContentAdvisories"

    internal companion object {
        fun selected(meta: JSONObject): ContentAdvisories? {
            val id = meta.opt("id") as? String ?: return null
            val type = meta.opt("type") as? String ?: return null
            val title = AdvisorySubject.title(type, id) ?: return null
            val facts = mutableMapOf<AdvisorySubject, AdvisoryGuide>()
            guide(meta).takeIf { it.isNotEmpty() }?.let { facts[title] = it }
            val videos = meta.optJSONArray("videos")
            if (type == "series" && videos != null && videos.length() <= 10_000) {
                val ids = mutableSetOf<String>()
                val duplicate = mutableSetOf<String>()
                val episodes = mutableMapOf<String, Pair<AdvisorySubject, AdvisoryGuide>>()
                for (index in 0 until videos.length()) {
                    val video = videos.optJSONObject(index) ?: continue
                    val videoId = video.opt("id") as? String ?: continue
                    if (!ids.add(videoId)) duplicate.add(videoId)
                    if (!video.has("contentAdvisories") && !video.has("links")) continue
                    if (video.has("titleId") && video.opt("titleId") != id ||
                        video.has("seriesId") && video.opt("seriesId") != id ||
                        video.has("episodeId") && video.opt("episodeId") != videoId ||
                        video.has("videoId") && video.opt("videoId") != videoId) continue
                    val values = guide(video)
                    if (values.isEmpty()) continue
                    val target = AdvisorySubject.episode(id, videoId, video.opt("season") as? Int,
                        video.opt("episode") as? Int) ?: continue
                    episodes[videoId] = target to values
                }
                episodes.forEach { (videoId, entry) -> if (videoId !in duplicate) facts[entry.first] = entry.second }
            }
            return if (facts.isEmpty()) null else ContentAdvisories(facts)
        }

        // Scope comes exclusively from the containing title or video. A nested identity or
        // unrecognized spoiler representation cannot override that record or reveal a hidden row.
        private val fields = setOf("category", "severity", "spoiler", "isSpoiler", "source", "description", "note")
        private val linkFields = setOf("category", "name", "url", "spoiler", "isSpoiler")

        private fun spoiler(row: JSONObject, allowed: Set<String>): Boolean? {
            if (row.keys().asSequence().any { it !in allowed }) return null
            val first = if (row.has("spoiler")) row.opt("spoiler") as? Boolean ?: return null else null
            val second = if (row.has("isSpoiler")) row.opt("isSpoiler") as? Boolean ?: return null else null
            if (first != null && second != null && first != second) return null
            return first ?: second ?: false
        }

        private fun guide(row: JSONObject): AdvisoryGuide {
            val result = mutableMapOf<AdvisoryCategory, AdvisoryValue>()
            val conflicts = mutableSetOf<AdvisoryCategory>()
            fun accept(name: String, value: String, spoiler: Boolean) {
                val category = AdvisoryCategory.parse(name) ?: return
                val severity = Severity.entries.singleOrNull { it.name.equals(value, true) } ?: return
                val item = AdvisoryValue(severity, spoiler)
                val previous = result.put(category, item)
                if (previous != null && previous != item) conflicts.add(category)
            }
            row.optJSONArray("contentAdvisories")?.let { list ->
                if (list.length() > 64) return emptyMap()
                for (index in 0 until list.length()) {
                    val item = list.optJSONObject(index) ?: continue
                    val category = item.opt("category") as? String ?: continue
                    val severity = item.opt("severity") as? String ?: continue
                    val spoiler = spoiler(item, fields) ?: continue
                    accept(category, severity, spoiler)
                }
            }
            row.optJSONArray("links")?.let { links ->
                if (links.length() > 512) return emptyMap()
                for (index in 0 until links.length()) {
                    val link = links.optJSONObject(index) ?: continue
                    val kind = link.opt("category") as? String ?: continue
                    if (!kind.equals("Content advisory", true) && !kind.equals("Content advisories", true)) continue
                    val text = link.opt("name") as? String ?: continue
                    if (text.length > 64 || ':' !in text) continue
                    val spoiler = spoiler(link, linkFields) ?: continue
                    accept(text.substringBefore(':').trim(), text.substringAfter(':').trim(), spoiler)
                }
            }
            return result - conflicts
        }
    }
}
