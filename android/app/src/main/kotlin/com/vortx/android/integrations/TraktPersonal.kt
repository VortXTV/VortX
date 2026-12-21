package com.vortx.android.integrations

import com.vortx.android.engine.OHJson
import com.vortx.android.model.MediaType
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicBoolean

/** Account-bound personal actions and opted-in Home reads. No shared cache, retry queue or logs. */
internal object TraktPersonal {
    private const val PAGE_SIZE = 50
    private const val MAX_PAGES = 200
    const val MAX_BYTES = 1_048_576
    sealed interface Result
    object Saved : Result
    object Removed : Result
    object Unavailable : Result
    object Rejected : Result

    /** Only the transport can attest that this status came from the exact submitted request. */
    fun failure(status: Int): Result = if (status == 401) Rejected else Unavailable

    class Rating(val score: Int) : Result
    class Lists(val entries: List<PersonalList>) : Result
    class Titles(val entries: List<Entry>, val more: Boolean) : Result
    class Entry(val name: String, val series: Boolean)
    class PersonalList(val id: Long, val name: String, val privateList: Boolean) {
        fun open(page: Int): Request? {
            if (id <= 0 || page !in 1..MAX_PAGES) return null
            return Request("/users/me/lists/$id/items/movie,show?page=$page&limit=$PAGE_SIZE") { status, bytes ->
                require(status == 200)
                val rows = OHJson.array(bytes)
                require(rows.size <= PAGE_SIZE)
                Titles(rows.map {
                    val row = OHJson.Obj(it)
                    val type = row.text("type")
                    require(type == "movie" || type == "show")
                    Entry(label(row.obj(type).text("title")), type == "show")
                }, rows.size == PAGE_SIZE && page < MAX_PAGES)
            }
        }
    }

    private fun label(raw: String): String = raw.trim().also { text ->
        require(text.length in 1..180 && text.none { it.isISOControl() || it in '\u202a'..'\u202e' || it in '\u2066'..'\u2069' })
    }

    fun lists() = Request("/users/me/lists") { status, bytes ->
        require(status == 200)
        val rows = OHJson.array(bytes)
        require(rows.size <= 500)
        val ids = mutableSetOf<Long>()
        Lists(rows.map {
            val row = OHJson.Obj(it)
            val id = OHJson.integer(row.obj("ids").raw("trakt"))
            require(id > 0 && ids.add(id))
            PersonalList(id, label(row.text("name")), row.text("privacy") == "private")
        })
    }

    fun viewerProof(roster: AdmittedPickerRoster?, profiles: List<UserProfile>, active: UserProfile?, needsPicker: Boolean): Any? {
        if (active == null || active.isKids || active.usesOwnAccount || !active.isOwner || profiles.singleOrNull { it.isOwner } !== active ||
            profiles.count { it.id == active.id } != 1) return null
        return roster?.comparisonAccess(profiles, active, needsPicker, active.id)
    }

    fun title(type: MediaType, id: String): Title? {
        if (type != MediaType.MOVIE && type != MediaType.SERIES) return null
        val series = type == MediaType.SERIES
        val bucket = if (series) "shows" else "movies"
        if (id.matches(Regex("tt[0-9]{6,12}")) && id.any { it in '1'..'9' }) return Title(bucket, id, null)
        val prefix = if (series) "tv" else "movie"
        val number = Regex("tmdb:(?:$prefix:)?([1-9][0-9]{0,9})").matchEntire(id)?.groupValues?.get(1)
            ?.toIntOrNull() ?: return null
        return Title(bucket, null, number)
    }

    private const val MOVIE_PLAYBACK = "/sync/playback/movies?extended=full"
    private const val EPISODE_PLAYBACK = "/sync/playback/episodes?extended=full"
    class Pause(val positionMs: Long, val pausedAt: java.time.Instant, val playbackId: Long? = null,
                val progress: String? = null) : Result

    class Title(private val bucket: String, private val imdb: String?, private val tmdb: Int?) {
        /** Trakt records a percentage for a title, never an edition-bound file position. */
        fun playback(season: Int?, episode: Int?, durationMs: Long): Request? {
            val series = bucket == "shows"
            if (durationMs <= 0) return null
            if (series && ((season ?: -1) < 0 || (episode ?: 0) <= 0)) return null
            if (!series && (season != null || episode != null)) return null
            return Request(if (series) EPISODE_PLAYBACK else MOVIE_PLAYBACK) { status, bytes ->
                require(status == 200)
                val rows = OHJson.array(bytes).map(::playbackRow)
                val match = rows.singleOrNull { row ->
                    val ids = row.obj(if (series) "show" else "movie").obj("ids")
                    val sameTitle = if (imdb != null) ids["imdb"]?.let { OHJson.utf8(it) != "null" && OHJson.text(it) == imdb } == true
                    else ids["tmdb"]?.let { OHJson.utf8(it) != "null" && OHJson.integer(it) == tmdb?.toLong() } == true
                    sameTitle && (!series || row.obj("episode").let {
                        OHJson.integer(it.raw("season")) == season?.toLong() &&
                            OHJson.integer(it.raw("number")) == episode?.toLong()
                    })
                } ?: return@Request Unavailable
                val raw = OHJson.utf8(match.raw("progress"))
                require(raw.length <= 24 && raw.all { it in '0'..'9' || it == '.' })
                val percent = raw.toBigDecimal()
                require(percent.signum() > 0 && percent < 95.toBigDecimal())
                val position = percent.movePointLeft(2).multiply(durationMs.toBigDecimal()).toLong()
                require(position in 1L until durationMs)
                val pausedAt = match.text("paused_at")
                require(pausedAt.length in 20..40)
                // Older responses still offer a one-time seek, but cannot be recognised as the same pause later.
                fun pauseId(row: OHJson.Obj) = row["id"]?.let { runCatching { OHJson.integer(it) }.getOrNull() }
                val playbackId = pauseId(match)?.takeIf { id -> id > 0 && rows.count { pauseId(it) == id } == 1 }
                val instant = java.time.Instant.parse(pausedAt).also { it.toEpochMilli() }
                Pause(position, instant, playbackId, percent.stripTrailingZeros().toPlainString())
            }
        }

        private fun playbackRow(raw: ByteArray) = OHJson.Obj(raw).also { row ->
            if (bucket == "shows") require(row.text("type") == "episode" && "movie" !in row.keys)
            else require(row.text("type") == "movie" && "show" !in row.keys && "episode" !in row.keys)
        }

        /** Read one exact title from the existing ratings response. Absence cannot prove removal. */
        fun rating() = Request("/sync/ratings") { status, bytes ->
            require(status == 200)
            val type = if (bucket == "shows") "show" else "movie"
            val match = OHJson.array(bytes).asSequence().map { OHJson.Obj(it) }.singleOrNull { row ->
                if (row.text("type") != type) return@singleOrNull false
                require("episode" !in row.keys && "season" !in row.keys &&
                    (if (type == "show") "movie" else "show") !in row.keys)
                val ids = row.obj(type).obj("ids")
                val id = ids[if (imdb != null) "imdb" else "tmdb"] ?: return@singleOrNull false
                if (OHJson.utf8(id) == "null") return@singleOrNull false
                if (imdb != null) OHJson.text(id) == imdb else OHJson.integer(id) == tmdb?.toLong()
            } ?: return@Request Unavailable
            val score = OHJson.integer(match.raw("rating"))
            require(score in 1L..10L)
            Rating(score.toInt())
        }

        fun rate(score: Int) = if (score in 1..10) submit(score) else null
        fun remove() = submit(null)

        private fun submit(score: Int?): Request {
            val ids = if (imdb != null) JSONObject().put("imdb", imdb) else JSONObject().put("tmdb", tmdb)
            val row = JSONObject().put("ids", ids)
            if (score != null) row.put("rating", score)
            val body = JSONObject().put(bucket, JSONArray().put(row)).toString()
            val remove = score == null
            return Request(if (remove) "/sync/ratings/remove" else "/sync/ratings", body) { status, bytes ->
                require(status == if (remove) 200 else 201)
                val receipt = OHJson.Obj(bytes)
                val missing = receipt.obj("not_found")
                require(bucket in missing.keys && missing.keys.all { OHJson.array(missing.raw(it)).isEmpty() })
                var confirmed = false
                for (action in receipt.keys - "not_found") {
                    require(action in setOf("added", "updated", "deleted", "existing"))
                    val counts = receipt.obj(action)
                    for (kind in counts.keys) {
                        val count = OHJson.integer(counts.raw(kind))
                        if (count == 0L) continue
                        require(!confirmed && count == 1L && kind == bucket)
                        require(if (remove) action == "deleted" else action == "added" || action == "updated")
                        confirmed = true
                    }
                }
                require(confirmed)
                if (remove) Removed else Saved
            }
        }
    }

    class Request internal constructor(
        val path: String,
        val body: String? = null,
        private val parse: (Int, ByteArray) -> Result,
    ) {
        init {
            if (body != null) require(path == "/sync/ratings" || path == "/sync/ratings/remove")
            else require(path == MOVIE_PLAYBACK || path == EPISODE_PLAYBACK || path == "/users/me/lists" ||
                path == "/sync/ratings" || TraktHistoryImport.accepts(path) ||
                path.matches(Regex("/users/me/lists/[1-9][0-9]*/items/movie,show[?]page=[1-9][0-9]*&limit=$PAGE_SIZE")))
        }

        fun read(status: Int, response: String): Result = try {
            require(response.length in 1..MAX_BYTES)
            val bytes = OHJson.literal(response)
            require(bytes.size <= MAX_BYTES)
            parse(status, bytes)
        } catch (_: Exception) { Unavailable }
    }

    /** A discarded dialog or a once-lost owner can never regain an old request, even after A → B → A. */
    class Gate(private val admitted: () -> Boolean) {
        private val retired = AtomicBoolean()
        private val busy = AtomicBoolean()
        fun retire() { retired.set(true) }
        fun current(): Boolean {
            if (retired.get()) return false
            val allowed = try { admitted() } catch (_: Exception) { false }
            if (allowed && !retired.get()) return true
            retire()
            return false
        }

        suspend fun run(send: suspend (() -> Boolean) -> Result, publish: (Result) -> Unit) {
            if (!current() || !busy.compareAndSet(false, true)) return
            try {
                currentCoroutineContext().ensureActive()
                val result = try { send(::current) }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (_: Exception) { Unavailable }
                currentCoroutineContext().ensureActive()
                if (current()) {
                    // A stale second confirmation cannot repeat a completed write before recomposition.
                    if (result == Saved || result == Removed) retire()
                    publish(result)
                }
            } finally { busy.set(false) }
        }
    }
}
