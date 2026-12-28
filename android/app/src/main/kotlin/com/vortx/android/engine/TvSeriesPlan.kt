package com.vortx.android.engine

import com.vortx.android.model.Episode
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
    val prefix: Prefix? = null,
    private val protection: Protection? = null,
) {
    class Prefix(val endpoint: String, val gaps: Boolean, val eligibleAt: Instant)

    private data class Protection(val title: String, val units: Map<String, String>, val held: Set<String>)

    private data class Video(val id: String, val season: Int, val number: Int, val release: String?, val explicit: Boolean) {
        constructor(row: Episode) : this(row.id, row.season, row.episode, row.released,
            row.hasExplicitSeason && row.hasExplicitEpisode)

        // A catalogue may supply an opaque ID. Never repair an address or infer a part from a suffix.
        fun eligibleAt(title: String): Instant? {
            if (!explicit || season <= 0 || number <= 0 || id.equals(title, true) || id.equals("null", true) ||
                !WatchHistoryFile.validUnit("series", id, id)) return null
            if (':' in id && id != "$title:$season:$number" || ambiguousId.matches(id)) return null
            val raw = release?.trim()?.takeIf { it.length in 10..48 } ?: return null
            if (raw.length != 10 && !releaseTimestamp.matches(raw)) return null
            return runCatching {
                // A date without a time is confirmed only after that UTC day has ended.
                if (raw.length == 10) LocalDate.parse(raw).plusDays(1).atStartOfDay(ZoneOffset.UTC).toInstant()
                else java.time.OffsetDateTime.parse(raw).toInstant()
            }.getOrNull()
        }
    }

    /** Narrow the authorized batch only. The complete inventory and all saved positions still
     * have to match when the user confirms, including episodes beyond the endpoint. */
    fun throughEpisode(episode: Episode, now: Instant): TvSeriesPlan? {
        val target = Video(episode)
        if (!mark || prefix != null || target !in inventory || !canMarkThrough(title, episode, now)) return null
        val protected = protection ?: return null
        val admitted = ids.toHashSet().apply { removeAll(protected.held) }
        val selected = mutableListOf<String>()
        var gaps = false
        var latest = Instant.MIN
        var previousSeason = 0
        var previousNumber = 0
        for (row in inventory.sortedWith(compareBy(Video::season, Video::number))) {
            if (row.season <= 0 || row.number <= 0) continue
            if (row.season == previousSeason) {
                if (row.number != previousNumber + 1) gaps = true
            } else if (row.season != previousSeason + 1 || row.number != 1) gaps = true
            previousSeason = row.season
            previousNumber = row.number
            val release = row.eligibleAt(title)
            if (release == null || release > now) gaps = true
            else if (row.id in admitted || row == target) {
                if (row.id in admitted) selected += row.id
                latest = maxOf(latest, release)
            }
            if (row == target) break
        }
        return TvSeriesPlan(owner, title, inventory, before, selected, true, Prefix(target.id, gaps, latest), protected)
    }

    // The display model omits provider flags. Recheck the raw rows inside the existing mutation.
    fun requireRawPrefix(raw: JSONObject) {
        val through = checkNotNull(prefix)
        check(raw.seriesMixMetadata(title))
        val expected = ids.toHashSet().apply { add(through.endpoint) }
        fun validFlags(row: JSONObject, id: String) =
            row.onDemandEpisode(title) &&
                (row.isNull("parentId") || row.opt("parentId") == title) &&
                (row.isNull("videoId") || row.opt("videoId") == id) &&
                (row.isNull("special") || row.opt("special") == false) &&
                (row.isNull("isSpecial") || row.opt("isSpecial") == false) &&
                (row.isNull("isTrailer") || row.opt("isTrailer") == false) &&
                (row.isNull("isReleased") || row.opt("isReleased") == true) &&
                row.isNull("partId") && row.isNull("partNumber")
        val videos = raw.getJSONArray("videos")
        repeat(videos.length()) {
            val row = videos.getJSONObject(it)
            val id = row.getString("id")
            if (expected.remove(id)) {
                check(validFlags(row, id) && row.optJSONObject("behaviorHints")?.let { validFlags(it, id) } != false)
            }
        }
        check(expected.isEmpty())
    }

    private data class Resume(val offset: Long, val duration: Long, val stamp: Long)
    private data class Progress(
        val watched: Set<String>,
        val completed: Map<String, Long>,
        val partial: Map<String, Resume>,
    )

    fun requireCurrent(current: VortxNativeOwner, detail: MetaDetail, proof: JSONObject, library: JSONObject? = null) {
        check(current == owner && detail.id == title && inventory(detail) == inventory)
        if (prefix != null) {
            check(Instant.now() >= prefix.eligibleAt)
            check(protection == protection(title, inventory, proof, checkNotNull(library)))
        }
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
        private val imdb = Regex("""(?:imdb:)?(tt[0-9]+)(:[0-9]+:[0-9]+)?""", RegexOption.IGNORE_CASE)
        private val numbered = Regex("""(tmdb|tvdb):(?:(?:tv|series):)?([0-9]+)(:[0-9]+:[0-9]+)?""", RegexOption.IGNORE_CASE)
        private val ambiguousId = Regex("""(?:tt[0-9]+|(?:.*[-_.])?part[-_.]?[0-9]+)""", RegexOption.IGNORE_CASE)
        private val releaseTimestamp = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?(?:Z|[+-][0-9]{2}:[0-9]{2})""")

        fun canMarkThrough(title: String, episode: Episode, now: Instant = Instant.now()): Boolean =
            WatchHistoryFile.validUnit("series", title, title) && Video(episode).eligibleAt(title)?.let { it <= now } == true

        fun preview(owner: VortxNativeOwner, detail: MetaDetail, proof: JSONObject, now: Instant,
                    library: JSONObject? = null): TvSeriesPlan {
            val inventory = inventory(detail)
            val before = progress(owner, detail.id, inventory, proof)
            check(before.watched == detail.watchedVideoIds)
            if (library != null) detail.libraryItem?.takeIf { it.timeOffsetMs > 0 }?.let { saved ->
                check(before.partial[saved.videoId]?.offset == saved.timeOffsetMs)
            }
            val today = now.atOffset(ZoneOffset.UTC).toLocalDate()
            val ids = detail.videos.filter {
                val aired = it.releasedDate?.let { date -> date <= now }
                    ?: it.released?.let { raw -> runCatching { LocalDate.parse(raw.trim()) < today }.getOrDefault(false) }
                it.season > 0 && it.episode > 0 && aired == true &&
                    it.id !in before.watched && it.id !in before.completed && it.id !in before.partial
            }.map { it.id }
            return TvSeriesPlan(owner, detail.id, inventory, before, ids, true,
                protection = library?.let { protection(detail.id, inventory, proof, it) })
        }

        // A reset, removal or old pause can disappear from the visible projection. Keep only
        // matching IDs, including linked spellings, never another title’s history or metadata.
        private fun protection(title: String, inventory: List<Video>, proof: JSONObject, library: JSONObject): Protection {
            val index = NativeResumeIndex(library)
            // Equivalent provider spellings may veto a write. Only the original ID can authorize one.
            fun comparable(id: String): String {
                val raw = index.key(id)
                imdb.matchEntire(raw)?.groupValues?.let { return it[1].lowercase() + it[2] }
                numbered.matchEntire(raw)?.groupValues?.let { return it[1].lowercase() + ":" + it[2] + it[3] }
                return raw
            }
            val parent = comparable(title)
            val units = inventory.associate { comparable(it.id) to it.id }
            check(units.size == inventory.size && parent !in units)
            val held = hashSetOf<String>()
            fun hold(id: String) { units[comparable(id)]?.let(held::add) }
            fun holdKeys(table: JSONObject?) {
                if (table != null) for (id in table.keys()) hold(id)
            }
            val log = library.optJSONObject("watchLog")
            if (log != null) for (key in log.keys()) {
                val unit = comparable(key)
                if (unit == parent) {
                    val signal = log.getJSONObject(key)
                    if (signal.optLong("reset_at") > 0 || signal.optLong("removed_at") > 0) held.addAll(units.values)
                } else units[unit]?.let(held::add)
            }
            for (key in listOf("watchContexts", "watched", "resume")) holdKeys(library.optJSONObject(key))
            holdKeys(library.optJSONObject("resumeVault")?.optJSONObject("entries"))
            val contexts = library.optJSONObject("watchContexts")
            if (contexts != null) for (key in contexts.keys()) {
                val row = contexts.getJSONObject(key)
                hold(row.optString("videoId"))
                hold(row.optString("metaId"))
            }
            library.optJSONArray("items")?.let { items ->
                repeat(items.length()) { hold(items.getJSONObject(it).optString("id")) }
            }
            val resumes = proof.getJSONObject("resumeById")
            for (key in resumes.keys()) {
                if (resumes.isNull(key)) continue
                val unit = comparable(key)
                check(unit != parent)
                units[unit]?.let(held::add)
            }
            holdKeys(proof.getJSONObject("watchedTitles"))
            val marks = proof.getJSONObject("watchedVideoIdsByTitle")
            for (key in marks.keys()) {
                hold(key)
                val rows = marks.getJSONArray(key)
                repeat(rows.length()) { hold(rows.getString(it)) }
            }
            for (key in listOf("history", "continueWatching")) {
                val rows = proof.getJSONArray(key)
                repeat(rows.length()) {
                    val row = rows.getJSONObject(it)
                    hold(row.getString("metaId"))
                    if (key == "history" || row.optLong("offsetMs") > 0) hold(row.optString("videoId"))
                }
            }
            return Protection(parent, units, held)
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
                Video(it)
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
