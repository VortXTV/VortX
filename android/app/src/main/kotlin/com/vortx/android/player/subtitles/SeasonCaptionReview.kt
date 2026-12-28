package com.vortx.android.player.subtitles

import java.io.InputStream

/** Catalogue identities only. Never derive an episode from its position in a list. */
@ConsistentCopyVisibility
internal data class CaptionEpisode private constructor(
    val series: String, val season: Int, val number: Int, val video: String,
) {
    override fun toString() = "CaptionEpisode"

    companion object {
        private val full = Regex("""(tt[0-9]+|tmdb:(?:tv:)?[0-9]+|kitsu:[0-9]+|mal:[0-9]+):([0-9]+):([0-9]+)""")
        private fun safe(id: String) = id.length in 1..256 && id.none {
            it.isWhitespace() || it.isISOControl() || it in "/\\?#"
        }

        fun create(series: String, season: Int, number: Int, video: String): CaptionEpisode? {
            if (!safe(series) || !safe(video) || series == video || season !in 0..1000 || number !in 1..10000) return null
            val canonical = series.replaceFirst("tmdb:tv:", "tmdb:")
            val match = full.matchEntire(video)
            if (match == null && (video.startsWith("tt") && ':' in video || video.startsWith("tmdb:"))) return null
            if (match != null && (match.groupValues[1].replaceFirst("tmdb:tv:", "tmdb:") != canonical ||
                    match.groupValues[2].toIntOrNull() != season || match.groupValues[3].toIntOrNull() != number)) return null
            return CaptionEpisode(canonical, season, number, video)
        }

        /** Remove both sides of any ambiguous mapping, including an id repeated at another number. */
        fun catalogue(active: CaptionEpisode, rows: List<CaptionEpisode>): List<CaptionEpisode> {
            val videos = rows.groupingBy { it.video }.eachCount()
            val season = rows.filter { it.series == active.series && it.season == active.season }
            val numbers = season.groupingBy { it.number }.eachCount()
            val valid = season.filter { videos[it.video] == 1 && numbers[it.number] == 1 }
            return if (active in valid) valid.sortedBy { it.number } else emptyList()
        }
    }
}

/** The byte budget is shared across documents, including unreadable files and misleading declared sizes. */
internal class SeasonCaptionBudget(private var remaining: Int = MAX_BYTES) {
    fun read(declared: Long, input: InputStream): ByteArray? {
        val limit = minOf(remaining, SubtitleTimingContract.VIEWER_FILE_MAX_BYTES)
        if (limit <= 0 || declared > limit) return null
        remaining -= limit
        val bytes = ViewerSubtitleFile.readCapped(input, limit) ?: return null
        remaining += limit - bytes.size
        return bytes
    }

    companion object {
        const val MAX_FILES = 50
        const val MAX_BYTES = 16 * 1024 * 1024
        fun acceptsCount(count: Int) = count in 1..MAX_FILES
        private val providers = setOf("com.android.externalstorage.documents", "com.android.providers.downloads.documents")

        fun local(scheme: String?, authority: String?, segments: List<String>) =
            scheme == "content" && authority in providers && segments.size == 2 &&
                segments.first() == "document" && segments.last().isNotBlank()
    }
}

/** Names are ephemeral review hints. Keep only plain subtitle bytes, never a URI or a provider path. */
internal class SeasonCaptionDocument private constructor(
    val name: String, val tracks: List<Track>, val failure: ViewerSubtitleFile.Failure?,
) {
    class Track(val title: String, val bytes: ByteArray)
    val size get() = tracks.sumOf { it.bytes.size }

    companion object {
        private val unsafe = Regex("""[\\/\p{Cc}\p{Cf}]""")

        fun parse(name: String, bytes: ByteArray): SeasonCaptionDocument {
            val safe = name.takeIf { it.length <= 256 && !unsafe.containsMatchIn(it) }.orEmpty()
            val loaded = when (val result = ViewerSubtitleFile.load(bytes, safe)) {
                is ViewerSubtitleFile.Result.Loaded -> listOf(result)
                is ViewerSubtitleFile.Result.Choices -> result.tracks
                is ViewerSubtitleFile.Result.Refused -> return SeasonCaptionDocument(safe, emptyList(), result.failure)
            }
            return SeasonCaptionDocument(safe, loaded.map { Track(it.title, it.srtBytes()) }, null)
        }

        fun refused(failure: ViewerSubtitleFile.Failure) = SeasonCaptionDocument("", emptyList(), failure)
    }
}

/** Suggestions are editable and never persisted until an explicit confirmation. */
internal class SeasonCaptionReview private constructor(
    val catalogue: List<CaptionEpisode>, val rows: List<Row>,
) {
    class Row(val document: SeasonCaptionDocument, val episode: CaptionEpisode?, val track: Int?) {
        val ready get() = episode != null && track != null
    }

    fun assign(index: Int, episode: CaptionEpisode?): SeasonCaptionReview {
        val row = rows.getOrNull(index) ?: return this
        if (row.document.tracks.isEmpty() || episode == row.episode ||
            episode != null && (episode !in catalogue || rows.any { it.episode == episode })) return this
        return replace(index, Row(row.document, episode, row.track))
    }

    fun selectTrack(index: Int, track: Int): SeasonCaptionReview {
        val row = rows.getOrNull(index) ?: return this
        if (track !in row.document.tracks.indices) return this
        return replace(index, Row(row.document, row.episode, track))
    }

    private fun replace(index: Int, row: Row) = SeasonCaptionReview(catalogue, rows.toMutableList().apply { this[index] = row })

    fun approved(): Map<CaptionEpisode, ByteArray> = rows.filter { it.ready }.associate {
        checkNotNull(it.episode) to it.document.tracks[checkNotNull(it.track)].bytes
    }

    companion object {
        private val marker = Regex("""(?i)(?<![\p{L}\p{N}])(?:s([0-9]{1,4})e([0-9]{1,5})|([0-9]{1,4})x([0-9]{1,5}))(?![\p{L}\p{N}])""")
        private val otherEpisode = Regex("""(?i)^[^\p{L}\p{N}]*(?:(?:to|through|thru|and)[^\p{L}\p{N}]*)?(?:e|x)?[0-9]+(?![\p{L}\p{N}])""")
        private val extraMarker = Regex("""(?i)(?<![\p{L}\p{N}])[es][0-9]+(?![\p{L}\p{N}])""")
        private val tags = Regex("""(?i)(?:\.(?:[a-z]{2,3}(?:-[a-z]{2,4})?|forced|sdh|cc))*""")
        private val imdb = Regex("""(?i)(?<![\p{L}\p{N}])tt[0-9]+(?![\p{L}\p{N}])""")

        private val sourceId = Regex(
            """(?i)(?<![\p{L}\p{N}])(imdb|tmdb|tvdb|kitsu|mal)[ ._#:=\p{Pd}]*(?:(?:tv|id)[ ._#:=\p{Pd}]*)?(?:tt)?([0-9]+)(?![\p{L}\p{N}])""",
        )

        private fun suggest(name: String, catalogue: List<CaptionEpisode>): CaptionEpisode? {
            val series = catalogue.firstOrNull()?.series ?: return null
            if (imdb.findAll(name).any { !it.value.equals(series, true) }) return null
            for (hint in sourceId.findAll(name)) {
                val (_, source, id) = hint.groupValues
                val candidate = if (source.equals("imdb", true)) "tt$id" else "${source.lowercase()}:$id"
                if (candidate != series) return null
            }
            val stem = name.substringBeforeLast('.')
            if (':' in stem) return catalogue.singleOrNull {
                stem.startsWith(it.video) && tags.matches(stem.removePrefix(it.video)) &&
                    it.video.replaceFirst("tmdb:tv:", "tmdb:").startsWith("$series:")
            }
            if (extraMarker.containsMatchIn(stem)) return null
            val token = marker.findAll(stem).singleOrNull() ?: return null
            if (otherEpisode.containsMatchIn(stem.substring(token.range.last + 1))) return null
            val (_, s, e, x, n) = token.groupValues
            val season = (s.ifEmpty { x }).toIntOrNull()
            val number = (e.ifEmpty { n }).toIntOrNull()
            return catalogue.singleOrNull { it.season == season && it.number == number }
        }

        fun start(catalogue: List<CaptionEpisode>, documents: List<SeasonCaptionDocument>): SeasonCaptionReview {
            require(SeasonCaptionBudget.acceptsCount(documents.size))
            require(documents.sumOf { it.size.toLong() } <= SeasonCaptionBudget.MAX_BYTES)
            val guesses = documents.map { if (it.tracks.isEmpty()) null else suggest(it.name, catalogue) }
            val counts = guesses.groupingBy { it }.eachCount()
            return SeasonCaptionReview(catalogue, documents.mapIndexed { index, document ->
                Row(document, guesses[index]?.takeIf { counts[it] == 1 }, document.tracks.indices.singleOrNull())
            })
        }
    }
}
