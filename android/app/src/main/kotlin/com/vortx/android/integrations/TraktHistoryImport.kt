package com.vortx.android.integrations

import com.vortx.android.engine.OHJson
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** One complete, read-only Home snapshot. No title, timestamp or watch mutation is stored on disk. */
internal object TraktHistoryImport {
    private const val PAGE_SIZE = 50
    private const val MAX_PAGES = 200
    private const val MAX_BYTES = 32 * 1024 * 1024
    private const val MAX_EPISODES = 100_000
    private val imdb = Regex("tt[0-9]{6,12}")
    private val pagePath = Regex("/sync/watched/(movies|shows)[?]page=([1-9][0-9]{0,2})&limit=$PAGE_SIZE(&extended=progress)?")

    fun accepts(path: String): Boolean {
        val match = pagePath.matchEntire(path) ?: return false
        return match.groupValues[2].toInt() in 1..MAX_PAGES &&
            (match.groupValues[1] == "shows") == match.groupValues[3].isNotEmpty()
    }

    enum class Mark { WATCHED, EPISODES }

    class Snapshot(
        private val movies: Set<String>,
        private val shows: Map<String, Set<Pair<Int, Int>>>,
    ) {
        fun mark(item: MetaItem): Mark? {
            if (item.watched || item.serverTitleOnly || item.inferredEditorialType ||
                item.continueWatchingPermit != null || item.continueWatchingAdmission != null ||
                item.continueWatchingUnavailableMessage != null) return null
            val target = item.preferredEpisode
            if (item.type == MediaType.MOVIE) return Mark.WATCHED.takeIf { target == null && item.id in movies }
            if (item.type != MediaType.SERIES) return null
            val episodes = shows[item.id]?.takeIf { it.isNotEmpty() } ?: return null
            // A watched episode never implies completion of a whole show.
            if (target == null) return Mark.EPISODES
            if (target.upNext || (target.videoIdentity != null &&
                    target.videoIdentity != "${item.id}:${target.season}:${target.episode}")) return null
            return Mark.WATCHED.takeIf { (target.season to target.episode) in episodes }
        }
    }

    private class Page(val rows: List<ByteArray>, val bytes: Int) : TraktPersonal.Result

    private fun request(series: Boolean, page: Int): TraktPersonal.Request {
        val kind = if (series) "shows" else "movies"
        val path = "/sync/watched/$kind?page=$page&limit=$PAGE_SIZE" + if (series) "&extended=progress" else ""
        return TraktPersonal.Request(path) { status, data ->
            require(status == 200)
            val rows = OHJson.array(data)
            require(rows.size <= PAGE_SIZE)
            Page(rows, data.size)
        }
    }

    private fun aliases(ids: OHJson.Obj, series: Boolean) = buildList {
        ids["imdb"]?.takeUnless { OHJson.utf8(it) == "null" }?.let {
            val value = OHJson.text(it)
            if (value.isNotEmpty()) {
                require(imdb.matches(value) && value.any { digit -> digit in '1'..'9' })
                add(value)
            }
        }
        ids["tmdb"]?.takeUnless { OHJson.utf8(it) == "null" }?.let {
            val id = OHJson.integer(it)
            require(id in 1L..Int.MAX_VALUE.toLong())
            add("tmdb:$id")
            add(if (series) "tmdb:tv:$id" else "tmdb:movie:$id")
        }
    }

    /** Only an empty page terminates a leg. A short page may still have successors. */
    suspend fun load(
        current: () -> Boolean,
        read: suspend (TraktPersonal.Request) -> TraktPersonal.Result,
    ): Snapshot? {
        val context = currentCoroutineContext()
        val movies = mutableSetOf<String>()
        val shows = mutableMapOf<String, Set<Pair<Int, Int>>>()
        var bytes = 0
        var episodeCount = 0
        try {
            for (series in listOf(false, true)) {
                val seen = mutableSetOf<Long>()
                var complete = false
                for (page in 1..MAX_PAGES) {
                    context.ensureActive()
                    if (!current()) return null
                    val result = read(request(series, page))
                    context.ensureActive()
                    if (!current() || result !is Page) return null
                    bytes += result.bytes
                    require(bytes <= MAX_BYTES)
                    if (result.rows.isEmpty()) {
                        complete = true
                        break
                    }
                    for (raw in result.rows) {
                        context.ensureActive()
                        val row = OHJson.Obj(raw)
                        val ids = row.obj(if (series) "show" else "movie").obj("ids")
                        val id = OHJson.integer(ids.raw("trakt"))
                        require(id > 0 && seen.add(id))
                        val keys = aliases(ids, series)
                        if (!series) {
                            keys.forEach { require(movies.add(it)) }
                            continue
                        }
                        val episodes = mutableSetOf<Pair<Int, Int>>()
                        for (seasonBytes in OHJson.array(row.raw("seasons"))) {
                            val season = OHJson.Obj(seasonBytes)
                            val number = OHJson.integer(season.raw("number"))
                            require(number in 0L..Int.MAX_VALUE.toLong())
                            for (episodeBytes in OHJson.array(season.raw("episodes"))) {
                                context.ensureActive()
                                val episode = OHJson.integer(OHJson.Obj(episodeBytes).raw("number"))
                                require(episode in 1L..Int.MAX_VALUE.toLong())
                                require(episodes.add(number.toInt() to episode.toInt()))
                                require(++episodeCount <= MAX_EPISODES)
                            }
                        }
                        keys.forEach { require(shows.put(it, episodes) == null) }
                    }
                }
                if (!complete) return null
            }
            context.ensureActive()
            return if (current()) Snapshot(movies, shows) else null
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return null
        }
    }
}
