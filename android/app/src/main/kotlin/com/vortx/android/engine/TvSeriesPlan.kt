package com.vortx.android.engine

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import org.json.JSONObject

/** A confirmation (or its one inverse) is valid only against the exact inventory and playback receipt. */
internal class TvSeriesPlan private constructor(
    val owner: VortxNativeOwner,
    val title: String,
    private val inventory: List<Video>,
    private val before: Progress,
    val ids: List<String>,
    val mark: Boolean,
) {
    private data class Video(val id: String, val season: Int, val number: Int, val release: String?)
    private data class Resume(val offset: Long, val duration: Long, val stamp: Long)
    private data class Progress(
        val watched: Set<String>,
        val completed: Map<String, Long>,
        val partial: Map<String, Resume>,
    )

    fun requireCurrent(current: VortxNativeOwner, detail: MetaDetail, proof: JSONObject) {
        check(current == owner && detail.id == title && inventory(detail) == inventory)
        check(progress(owner, title, inventory, proof) == before)
    }

    fun verifyCandidate(proof: JSONObject): TvSeriesPlan {
        val after = progress(owner, title, inventory, proof)
        val changed = ids.toSet()
        check(after.watched == if (mark) before.watched + changed else before.watched - changed)
        check(after.partial == before.partial)
        check(after.completed - changed == before.completed - changed)
        check(ids.all { (it in after.completed) == mark })
        return TvSeriesPlan(owner, title, inventory, after, ids, !mark)
    }

    companion object {
        fun preview(owner: VortxNativeOwner, detail: MetaDetail, proof: JSONObject, now: Instant): TvSeriesPlan {
            val inventory = inventory(detail)
            val before = progress(owner, detail.id, inventory, proof)
            check(before.watched == detail.watchedVideoIds)
            val today = now.atOffset(ZoneOffset.UTC).toLocalDate()
            val ids = detail.videos.filter {
                val aired = it.releasedDate?.let { date -> date <= now }
                    ?: it.released?.let { raw -> runCatching { LocalDate.parse(raw.trim()) < today }.getOrDefault(false) }
                it.season > 0 && it.episode > 0 && aired == true &&
                    it.id !in before.watched && it.id !in before.completed && it.id !in before.partial
            }.map { it.id }
            return TvSeriesPlan(owner, detail.id, inventory, before, ids, true)
        }

        private fun inventory(detail: MetaDetail): List<Video> {
            check(detail.type == MediaType.SERIES && !detail.hasEpisodeChoices && detail.id.isNotBlank())
            val seen = hashSetOf<String>()
            val numbers = hashSetOf<Pair<Int, Int>>()
            check(detail.videos.size in 1..10_000)
            return detail.videos.map {
                check(it.id.isNotBlank() && it.id != detail.id && seen.add(it.id))
                check(it.season >= 0 && it.episode >= 0 && numbers.add(it.season to it.episode))
                val coordinates = it.id.split(':')
                if (coordinates.size >= 3 && coordinates.last().toIntOrNull() != null &&
                    coordinates[coordinates.lastIndex - 1].toIntOrNull() != null) {
                    check(it.id == "${detail.id}:${it.season}:${it.episode}")
                }
                Video(it.id, it.season, it.episode, it.released)
            }
        }

        private fun progress(owner: VortxNativeOwner, title: String, inventory: List<Video>, proof: JSONObject): Progress {
            check(proof.getString("profileId") == owner.profileID)
            val marks = proof.getJSONObject("watchedVideoIdsByTitle")
            val ids = inventory.mapTo(hashSetOf()) { it.id }
            val titles = proof.getJSONObject("watchedTitles")
            check(ids.none { titles.has(it) || marks.has(it) })
            val watched = mutableSetOf<String>()
            for (key in marks.keys()) {
                val list = marks.getJSONArray(key)
                repeat(list.length()) {
                    val id = list.getString(it)
                    if (key == title) check(watched.add(id)) else check(id !in ids)
                }
            }
            // Continue Watching has only the newest resume per title. The per-video map also
            // protects older and dismissed pauses that would otherwise disappear on mark/reset.
            val resumes = proof.getJSONObject("resumeById")
            check(resumes.isNull(title))
            val partial = mutableMapOf<String, Resume>()
            ids.filterNot(resumes::isNull).forEach { id ->
                val point = resumes.getJSONObject(id)
                partial[id] = Resume(point.getLong("offsetMs"), point.optLong("durationMs"), point.optLong("updatedAt"))
            }
            val completed = mutableMapOf<String, Long>()
            for (key in listOf("history", "continueWatching")) {
                val rows = proof.getJSONArray(key)
                repeat(rows.length()) {
                    val row = rows.getJSONObject(it)
                    val id = row.optString("videoId")
                    if (row.getString("metaId") != title) {
                        check(id !in ids && row.getString("metaId") !in ids)
                    } else if (key == "history") {
                        check(completed.put(id, row.getLong("updatedAt")) == null)
                    } else if (row.getLong("offsetMs") > 0) {
                        check(id in ids)
                        partial.putIfAbsent(id, Resume(row.getLong("offsetMs"), row.optLong("durationMs"), row.optLong("updatedAt")))
                    }
                }
            }
            return Progress(watched, completed, partial)
        }
    }
}
