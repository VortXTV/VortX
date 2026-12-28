package com.vortx.android.engine

import java.io.ByteArrayOutputStream
import java.io.FilterInputStream
import java.io.InputStream
import java.io.InputStreamReader
import java.time.Instant
import java.time.LocalDateTime
import java.time.ZoneOffset
import org.json.JSONObject

/** A title and its viewing evidence only. No account, artwork, provider or playback addresses. */
internal object WatchHistoryFile {
    enum class Format(val extension: String, val mime: String) {
        CSV("csv", "text/csv"), JSON("json", "application/json")
    }

    data class Entry(
        val type: String, val metaId: String, val videoId: String, val title: String,
        val watchedAt: Long, val watched: Boolean, val offsetMs: Long, val durationMs: Long, val timesWatched: Int,
    )
    data class Selection(val entries: List<Entry>, val skipped: Int, val duplicates: Int = 0)
    class Limit : IllegalArgumentException()

    private const val MAGIC = "vortx.watch-history"
    private const val MAX_BYTES = 16 * 1024 * 1024
    private const val MAX_ROWS = 50_000
    private const val MAX_MS = 31_536_000_000L
    private val fields = listOf("type", "metaId", "videoId", "title", "watchedAt", "watched",
        "offsetMs", "durationMs", "timesWatched")
    private val timestamp = Regex("""[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?Z""")
    private val identifier = Regex("[A-Za-z0-9][A-Za-z0-9_.:-]{0,255}")
    private val reserved = setOf("__proto__", "prototype", "constructor", "hasOwnProperty", "isPrototypeOf",
        "propertyIsEnumerable", "toLocaleString", "toString", "valueOf", "__defineGetter__",
        "__defineSetter__", "__lookupGetter__", "__lookupSetter__")
    private val schemes = setOf("stremiox", "vortx", "http", "https", "magnet", "file", "data")
    private val caption = Regex("^ +[A-Za-z0-9]")
    private val coordinates = Regex("[0-9]+(?::[0-9]+)?")
    private val order = compareBy<Entry>({ it.watchedAt }, { it.watched }, { it.offsetMs }, { it.timesWatched })

    private fun validId(id: String): Boolean = identifier.matches(id) &&
        id.split(':').none { it.isEmpty() || it in reserved } &&
        id.substringBefore(':').lowercase() !in schemes

    fun validUnit(type: String, metaId: String, videoId: String): Boolean =
        validId(metaId) && validId(videoId) && (videoId == metaId ||
            (type == "series" && videoId.startsWith("$metaId:") && coordinates.matches(videoId.substring(metaId.length + 1))))

    fun validTitle(value: String): Boolean {
        if (value.isBlank() || value.toByteArray().size > 1024 || '\u0000' in value || "://" in value) return false
        val text = value.trimStart()
        val colon = text.indexOf(':')
        // Preserve a title like “Magnet: A Story” while excluding a private resource address.
        return colon < 0 || text.substring(0, colon).lowercase() !in schemes ||
            caption.containsMatchIn(text.substring(colon + 1))
    }

    private fun Entry.checked(now: Long): Entry {
        require(type == "movie" || type == "series")
        require(validUnit(type, metaId, videoId))
        require(validTitle(title) && watchedAt in 1..(now + 86400L))
        require(durationMs in 0..MAX_MS && offsetMs in 0..MAX_MS && (durationMs == 0L || offsetMs <= durationMs))
        require(timesWatched in 0..1_000_000 && (watched || offsetMs > 0))
        return copy(timesWatched = if (watched) maxOf(1, timesWatched) else 0)
    }

    /** An explicit episode link need not link the parent series. A single raw identifier
     * reused for two different titles can never justify the same exception. */
    fun sameUnit(a: Entry, b: Entry, index: NativeResumeIndex?): Boolean {
        if (a.type != b.type) return false
        if (a.videoId == b.videoId) return a.metaId == b.metaId
        if (index == null || index.key(a.videoId) != index.key(b.videoId)) return false
        return index.key(a.metaId) == index.key(b.metaId) ||
            (a.type == "series" && a.videoId != a.metaId && b.videoId != b.metaId)
    }

    private class Table(private val index: NativeResumeIndex? = null) {
        private fun key(id: String) = index?.key(id) ?: id
        private val byVideo = mutableMapOf<String, Entry>()
        private val kinds = mutableMapOf<String, String>()
        var skipped = 0
        fun add(entry: Entry) {
            val unit = key(entry.videoId)
            val previous = byVideo[unit]
            require(kinds.getOrPut(key(entry.metaId)) { entry.type } == entry.type)
            if (previous != null) {
                require(sameUnit(previous, entry, index))
                if (previous.videoId == entry.videoId) skipped++
                val comparison = order.compare(entry, previous)
                if (comparison < 0 || (comparison == 0 && (previous.videoId == unit ||
                    (entry.videoId != unit && previous.videoId <= entry.videoId)))) return
            }
            byVideo[unit] = entry
        }
        fun keys(): Set<String> = byVideo.keys.toSet()
        fun finish() = Selection(byVideo.values.toList(), skipped)
    }

    /** Apply only the destination profile's links. A file cannot declare its own aliases. */
    fun linkedRows(entries: List<Entry>, index: NativeResumeIndex, traktLibrary: JSONObject? = null): List<Entry> {
        if (traktLibrary != null) {
            // Direct links must already be stable. A chain or cycle could hide
            // a retirement recorded under the final unit or its parent.
            val aliases = traktLibrary.optJSONObject("resumeVault")?.optJSONObject("aliases")
            if (aliases != null) for (raw in aliases.keys()) {
                val target = aliases.getString(raw)
                require(target.isNotBlank() && index.key(target) == target)
            }
            for (entry in entries) {
                val unit = index.key(entry.videoId)
                require(index.key(unit) == unit)
            }
        }
        val table = Table(index)
        entries.forEach(table::add)
        val rows = table.finish().entries
        // Each tracker row already combines all plays of one exact unit.
        // Collapsing two of these via a local alias would discard evidence.
        require(traktLibrary == null || rows.size == entries.size)
        return rows
    }

    fun project(projection: JSONObject, now: Long = Instant.now().epochSecond, library: JSONObject? = null): Selection {
        val resume = NativeResumeIndex(library)
        val table = Table(resume)
        val contexts = library?.optJSONObject("watchContexts")
        val log = library?.optJSONObject("watchLog")
        val saved = mutableMapOf<String, JSONObject>()
        val ambiguous = mutableSetOf<String>()
        library?.optJSONArray("items")?.let { items ->
            repeat(items.length()) { index ->
                val item = items.getJSONObject(index)
                if (item.getString("kind") != "standard") return@repeat
                val id = item.getString("id")
                if (saved.put(id, item) != null) ambiguous += id
            }
        }
        val series = mutableSetOf<String>()
        if (contexts != null) for (unit in contexts.keys()) {
            val context = contexts.getJSONObject(unit)
            val id = context.getString("metaId")
            if (unit != id || context.optString("type") == "series") series += id
        }
        fun include(row: JSONObject, id: String, unit: String, at: Long, watched: Boolean, count: Int) {
            val context = contexts?.optJSONObject(unit)
            require(id !in ambiguous && (context == null || context.getString("metaId") == id))
            val item = saved[id]
            val type = row.opt("type") as? String ?: context?.opt("type") as? String
                ?: item?.opt("type") as? String ?: if (unit != id || id in series) "series" else "movie"
            fun name(source: JSONObject?) = (source?.opt("name") as? String)?.takeIf { it != id && validTitle(it) }
            val title = name(row) ?: name(context) ?: name(item) ?: name(contexts?.optJSONObject(id)) ?: id
            val duration = row.optLong("durationMs").takeIf { it > 0 } ?: context?.optLong("durationMs") ?: 0L
            // Completed rows display zero progress. Preserve a portable offset only if the same
            // unit's completion and playhead share this exact event, never a later rewatch.
            val displayed = row.getLong("offsetMs")
            val offset = if (watched && displayed == 0L) log?.optJSONObject(unit)
                ?.takeIf { it.optLong("watched_at") == at && it.optLong("resume_at") == at }
                ?.optLong("resume_ms")?.takeIf { it in 1..MAX_MS && (duration == 0L || it <= duration) }
                ?: 0L else displayed
            table.add(Entry(type, id, unit, title, at, watched, offset, duration, count).checked(now))
        }
        for (key in listOf("history", "continueWatching")) {
            val rows = projection.getJSONArray(key)
            repeat(rows.length()) { index ->
                try {
                    val row = rows.getJSONObject(index)
                    val watched = row.getBoolean("watched")
                    // Completed episodes can appear a second time as Up Next placeholders.
                    if (key == "continueWatching" && (watched || row.getLong("offsetMs") == 0L)) return@repeat
                    val id = row.getString("metaId")
                    include(row, id, row.opt("videoId") as? String ?: id, row.getLong("updatedAt"),
                        watched, Math.toIntExact(row.getLong("timesWatched")))
                } catch (_: Exception) {
                    table.skipped++
                }
            }
        }

        // The visible rail contains a single resume per title. The active profile's per-unit
        // inventory retains older episodes, but can also retain pauses hidden by a dismissal.
        val points = projection.optJSONObject("resumeById") ?: return table.finish()
        val represented = table.keys()
        for (unit in points.keys()) {
            if (resume.key(unit) in represented) continue
            val point = points.optJSONObject(unit) ?: continue
            if (point.optLong("offsetMs") <= 0L) continue
            try {
                val context = contexts?.optJSONObject(unit)
                // Never split an arbitrary addon id to infer the owning series or episode.
                val id = context?.getString("metaId") ?: saved[unit]?.getString("id") ?: error("Missing resume identity")
                require((context?.opt("videoId") as? String ?: id) == unit)
                val at = resume.retainedAt(point, id, unit) ?: continue
                require(at > 0)
                include(point, id, unit, at, false, 0)
            } catch (_: Exception) {
                table.skipped++
            }
        }
        return table.finish()
    }

    private fun needsEscape(value: String) = value.firstOrNull() in listOf('\r', '\n', '\t') ||
        value.firstOrNull { !it.isWhitespace() }?.let { it in "'=+-@" } == true

    private fun csvCell(raw: String): String {
        val value = if (needsEscape(raw)) "'$raw" else raw
        if (value.none { it in "\",\r\n" }) return value
        return "\"" + value.replace("\"", "\"\"") + "\""
    }

    fun encode(entries: List<Entry>, format: Format, now: Long = Instant.now().epochSecond): ByteArray {
        if (entries.size > MAX_ROWS) throw Limit()
        val out = ByteArrayOutputStream()
        fun append(value: String) {
            val bytes = value.toByteArray()
            if (bytes.size > MAX_BYTES - out.size()) throw Limit()
            out.write(bytes)
        }
        val csv = format == Format.CSV
        append(if (csv) fields.joinToString(",") + "\r\n" else """{"format":"$MAGIC","version":1,"entries":[""")
        entries.forEachIndexed { index, raw ->
            val e = raw.checked(now)
            val date = Instant.ofEpochSecond(e.watchedAt).toString()
            if (csv) {
                append(listOf(e.type, e.metaId, e.videoId, csvCell(e.title), date, e.watched, e.offsetMs,
                    e.durationMs, e.timesWatched).joinToString(",") + "\r\n")
            } else {
                if (index != 0) append(",")
                append(JSONObject().put("type", e.type).put("metaId", e.metaId).put("videoId", e.videoId)
                    .put("title", e.title).put("watchedAt", date).put("watched", e.watched)
                    .put("offsetMs", e.offsetMs).put("durationMs", e.durationMs)
                    .put("timesWatched", e.timesWatched).toString())
            }
        }
        if (!csv) append("]}")
        return out.toByteArray()
    }

    private fun seconds(date: String): Long {
        require(timestamp.matches(date))
        return LocalDateTime.parse(date.dropLast(1)).toEpochSecond(ZoneOffset.UTC)
    }

    /** Parse incrementally and stop at the first excessive byte, row or field. An invalid tail
     * invalidates the whole preview. The caller owns the stream and no row is applied here.
     */
    fun read(input: InputStream, now: Long = Instant.now().epochSecond): Selection {
        val table = Table()
        val cursor = Cursor(input)
        cursor.take('\uFEFF')
        cursor.space()
        var rows = 0
        fun add(values: List<String>) {
            if (++rows > MAX_ROWS) throw Limit()
            val at = seconds(values[4])
            fun number(i: Int): Long {
                val n = values[i]
                require(n.isNotEmpty() && n.all { it in '0'..'9' })
                return n.toLong()
            }
            table.add(Entry(values[0], values[1], values[2], values[3], at, values[5].toBooleanStrict(),
                number(6), number(7), Math.toIntExact(number(8))).checked(now))
        }
        if (cursor.take('{')) cursor.json(::add) else cursor.csv(::add)
        require(cursor.end)
        return table.finish().also { require(it.entries.isNotEmpty()) }
    }

    /** Offline Trakt history v1 is an explicit import option. The standard reader
     * still accepts only portable files. Validate the entire array before preview. */
    fun readTrakt(input: InputStream, now: Long = Instant.now().epochSecond): Selection {
        val cursor = Cursor(input)
        cursor.take('\uFEFF')
        cursor.space()
        require(cursor.take('['))
        val claims = mutableMapOf<Long, String>()
        val counted = mutableSetOf<Long>()
        val seconds = mutableSetOf<String>()
        val identified = mutableSetOf<String>()
        val plays = mutableMapOf<String, Int>()
        val table = Table()
        var rows = 0
        var duplicates = 0
        var skipped = 0
        do {
            if (++rows > MAX_ROWS) throw Limit()
            cursor.space()
            val event = cursor.traktEvent(now, claims)
            cursor.space()
            if (event == null) { skipped++; continue }
            val (id, entry) = event
            val second = entry.videoId + "|" + entry.watchedAt
            if (id != null && !counted.add(id)) { duplicates++; continue }
            // Distinct IDs are separate plays. Never count an ID-less copy
            // of a play in that same second as an extra completion.
            val distinct = seconds.add(second) || (id != null && second in identified)
            if (id != null) identified.add(second)
            if (!distinct) { duplicates++; continue }
            plays[entry.videoId] = (plays[entry.videoId] ?: 0) + 1
            table.add(entry)
        } while (cursor.take(','))
        require(cursor.take(']'))
        cursor.space()
        require(cursor.end)
        val units = table.finish().entries.map { it.copy(timesWatched = plays.getValue(it.videoId)) }
            .sortedWith(compareByDescending<Entry> { it.watchedAt }.thenBy { it.videoId })
        return Selection(units, skipped, duplicates)
    }

    private data class Subject(
        var title: String? = null, var imdb: String? = null, var season: Long? = null, var number: Long? = null,
    )
    private val imdb = Regex("tt[0-9]{6,12}")
    private val slug = Regex("[A-Za-z0-9_-]{1,256}")
    private val tag = Regex("[a-z][a-z0-9_]{0,31}")
    private val unsafe = Regex(
        """[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]|[<>\\]|//|www\.|(?:https?|magnet|file|data|javascript|mailto|vortx|stremiox):\S|\b(?:bearer\s+\S|(?:auth(?:orization)?|access|session|cookie|(?:(?:access|refresh|auth|id)[_-]?)?token|password|(?:client[_-]?)?secret|(?:api[_-]?)?key|credentials?)\s*[:=])|[a-z0-9_-]{32,}|\S+@\S+\.\S+""",
        RegexOption.IGNORE_CASE,
    )

    private class Cursor(input: InputStream) {
        private val reader = InputStreamReader(object : FilterInputStream(input) {
            private var remaining = MAX_BYTES
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                val n = super.read(b, off, minOf(len, remaining + 1))
                if (n > 0) remaining -= n
                if (remaining < 0) throw Limit()
                return n
            }
        }, Charsets.UTF_8.newDecoder()).buffered()
        private var current = reader.read()
        val end get() = current == -1
        private fun next(): Char {
            require(!end)
            return current.toChar().also { current = reader.read() }
        }
        fun take(c: Char): Boolean {
            if (current != c.code) return false
            next()
            return true
        }
        fun space() { while (!end && current.toChar() in " \r\n\t") next() }

        private fun csvValue(): String {
            val quoted = take('"')
            val value = buildString {
                while (true) {
                    if (length > 1025) throw Limit()
                    if (quoted) {
                        if (take('"')) {
                            if (!take('"')) break
                            append('"')
                        } else append(next())
                    } else {
                        if (end || current.toChar() in ",\r\n") break
                        require(current != '"'.code)
                        append(next())
                    }
                }
            }
            if (!value.startsWith("'")) return value
            val rest = value.drop(1)
            return if (needsEscape(rest)) rest else value
        }

        fun csv(add: (List<String>) -> Unit) {
            var header = true
            while (!end) {
                val row = List(fields.size) { i ->
                    if (i > 0) require(take(','))
                    csvValue()
                }
                if (!end) {
                    take('\r')
                    require(take('\n'))
                }
                if (header) require(row == fields) else add(row)
                header = false
            }
        }

        // The framework JSON object reader coerces types and accepts duplicate names.
        // Read exactly the flat v1 schema, using the shared strict JSON string decoder.
        private fun quoted(): String {
            require(take('"'))
            val token = buildString {
                append('"')
                while (true) {
                    if (length > 8192) throw Limit()
                    val c = next()
                    append(c)
                    if (c == '"') break
                    if (c == '\\') append(next())
                }
            }
            return OHJson.text(token.toByteArray())
        }

        private fun obj(consume: (String) -> Unit) {
            val seen = mutableSetOf<String>()
            do {
                space()
                val key = quoted()
                require(seen.add(key))
                space()
                require(take(':'))
                space()
                consume(key)
                space()
            } while (take(','))
            require(take('}'))
        }

        private fun number(): String = buildString {
            require(!end && current.toChar() in '0'..'9')
            if (take('0')) append('0') else {
                while (!end && current.toChar() in '0'..'9') {
                    require(length < 20)
                    append(next())
                }
            }
        }

        private fun isNull(): Boolean {
            if (!take('n')) return false
            require(take('u') && take('l') && take('l'))
            return true
        }

        private fun integer(range: LongRange = 1L..9_007_199_254_740_991L): Long? =
            if (isNull()) null else number().toLong().also { require(it in range) }

        private fun subject(episode: Boolean = false): Subject? {
            if (isNull()) return null
            require(take('{'))
            val value = Subject()
            space()
            if (!take('}')) obj { key ->
                when (key) {
                    "title" -> if (!isNull()) value.title = quoted().also {
                        require(it.toByteArray().size <= 1024 && !unsafe.containsMatchIn(it))
                    }
                    "ids" -> if (!isNull()) {
                        require(take('{'))
                        space()
                        if (!take('}')) obj { id ->
                            when (id) {
                                "imdb" -> if (!isNull()) value.imdb = quoted().also { require(it.isEmpty() || imdb.matches(it)) }
                                    .takeIf { text -> text.any { it in '1'..'9' } }
                                "slug" -> if (!isNull()) require(slug.matches(quoted()))
                                "trakt", "tmdb", "tvdb", "tvrage" -> integer()
                                else -> error("Unknown history identifier")
                            }
                        }
                    }
                    "year" -> { require(!episode); integer(0L..9999L) }
                    "season" -> { require(episode); value.season = integer(0L..9999L) }
                    "number" -> { require(episode); value.number = integer(1L..99999L) }
                    else -> error("Unknown history subject field")
                }
            }
            return value
        }

        fun traktEvent(now: Long, claims: MutableMap<Long, String>): Pair<Long?, Entry>? {
            require(take('{'))
            var id: Long? = null
            var type: String? = null
            var action: String? = null
            var time: Long? = null
            var fraction = ""
            var movie: Subject? = null
            var show: Subject? = null
            var episode: Subject? = null
            obj { key ->
                when (key) {
                    "id" -> id = integer()
                    "type" -> type = quoted().also { require(tag.matches(it)) }
                    "action" -> if (!isNull()) action = quoted().also { require(tag.matches(it)) }
                    "watched_at" -> {
                        val raw = quoted()
                        time = seconds(raw).also { require(it in 1..(now + 86400L)) }
                        fraction = raw.dropLast(1).substringAfter('.', "").trimEnd('0')
                    }
                    "movie" -> movie = subject()
                    "show" -> show = subject()
                    "episode" -> episode = subject(episode = true)
                    else -> error("Unknown history event field")
                }
            }
            val at = requireNotNull(time)
            val kind = requireNotNull(type)
            require((movie == null && kind != "movie") || (show == null && episode == null))
            require(kind != "episode" || movie == null)
            // Validate all event IDs at source precision, including unavailable rows.
            id?.let { key ->
                val claim = listOf(kind, movie?.imdb, show?.imdb, episode?.season, episode?.number, at, fraction).joinToString("|")
                val prior = claims.put(key, claim)
                require(prior == null || prior == claim)
            }
            if (action != null && action !in listOf("watch", "scrobble", "checkin")) return null
            val reference = when (kind) {
                "movie" -> movie
                "episode" -> show
                else -> null
            } ?: return null
            val meta = reference.imdb ?: return null
            val title = reference.title?.takeIf { it.isNotBlank() && it.trim() != meta } ?: return null
            val unit = if (kind == "movie") meta else {
                val season = episode?.season ?: return null
                val number = episode?.number ?: return null
                "$meta:$season:$number"
            }
            return id to Entry(if (kind == "movie") "movie" else "series", meta, unit, title, at, true, 0, 0, 1).checked(now)
        }

        fun json(add: (List<String>) -> Unit) {
            var version = false
            var format = false
            obj { key ->
                when (key) {
                    "format" -> format = quoted() == MAGIC
                    "version" -> version = number() == "1"
                    "entries" -> {
                        require(take('['))
                        do {
                            space()
                            require(take('{'))
                            val row = MutableList(fields.size) { "" }
                            obj { name ->
                                val index = fields.indexOf(name)
                                row[index] = when (index) {
                                    in 0..4 -> quoted()
                                    5 -> (if (current == 't'.code) "true" else "false").also { value ->
                                        for (c in value) require(take(c))
                                    }
                                    in 6..8 -> number()
                                    else -> error("Unknown history field")
                                }
                            }
                            add(row)
                            space()
                        } while (take(','))
                        require(take(']'))
                    }
                    else -> error("Unknown history header")
                }
            }
            require(format && version)
            space()
        }
    }
}
