package com.vortx.android.ui.library

import java.security.MessageDigest

internal enum class MixMode { ORDERED, SHUFFLE, UNWATCHED }

internal data class MixPoint(val season: Int, val number: Int) : Comparable<MixPoint> {
    val regular get() = season > 0 && number > 0
    override fun compareTo(other: MixPoint) = compareValuesBy(this, other, MixPoint::season, MixPoint::number)
}

internal data class MixShow(val key: String, val mode: MixMode = MixMode.ORDERED, val last: MixPoint? = null) {
    init {
        require(key.length == 64 && key.all { it in '0'..'9' || it in 'a'..'f' })
        require(last?.regular != false)
    }
}

internal data class SeriesMix(val name: String, val shows: List<MixShow>, val lastShow: String? = null) {
    init {
        require(validName(name) && shows.size in 2..LIMIT)
        require(shows.distinctBy { it.key }.size == shows.size)
        require(lastShow == null || shows.any { it.key == lastShow })
    }

    fun edited(name: String, members: List<MixShow>) =
        SeriesMix(name, members, lastShow?.takeIf { key -> members.any { it.key == key } })

    companion object {
        const val LIMIT = 20
        const val NAME_LIMIT = 60
        fun validName(value: String) = value == value.trim() && value.safeText(NAME_LIMIT)
    }
}

internal fun List<SeriesMix>.replaceMix(before: SeriesMix?, after: SeriesMix?): List<SeriesMix> {
    val index = if (before != null) indexOf(before) else size
    require(index >= 0 && (before != null || after != null))
    require(after == null || none { it != before && it.name.equals(after.name, ignoreCase = true) })
    return toMutableList().apply {
        if (before != null) removeAt(index)
        if (after != null) add(index, after)
        require(size <= SeriesMix.LIMIT)
    }
}

// Only a digest of an admitted series ID enters local storage. Titles and video IDs are session-only.
internal data class MixSeries(val id: String, val title: String) {
    val key: String by lazy { MessageDigest.getInstance("SHA-256").digest(id.toByteArray()).toHexString() }
    fun eligible() = id.safeCatalogId() && title.safeText(512)
}

private fun String.safeText(limit: Int) = length in 1..limit && isNotBlank() && "://" !in this &&
    !startsWith("magnet:", ignoreCase = true) && none {
        it.isISOControl() || it == '\u061c' || it in '\u200e'..'\u200f' ||
            it in '\u2028'..'\u202e' || it in '\u2066'..'\u2069'
    }

private fun String.safeCatalogId() = safeText(1024) && none { it.isWhitespace() || it in "/?#@&=\\" }

internal data class MixEpisode(
    val id: String,
    val point: MixPoint,
    val watched: Boolean = false,
    val available: Boolean = true,
)

// A provider may use another catalogue's episode addresses for this series. Compare heads
// within a known namespace, but always compare encoded episode coordinates, even for aliases.
private val seriesHead = Regex("""^(?:(?:imdb:)?(tt[0-9]+)|(tmdb|tvdb|kitsu|anidb|anilist|mal):(?:(?:tv|series):)?([0-9]+))(?=:|$)""",
    RegexOption.IGNORE_CASE)
private val reservedHead = Regex("""^(?:imdb|tmdb|tvdb|kitsu|anidb|anilist|mal):""", RegexOption.IGNORE_CASE)
private val numberedSuffix = Regex(""":([+-]?[0-9]+):([+-]?[0-9]+)$""")

private fun MatchResult.catalogue() = groupValues[2].ifEmpty { "imdb" }.lowercase()
private fun MatchResult.titleNumber() = groupValues[1].ifEmpty { groupValues[3] }.lowercase()

internal fun MixEpisode.addresses(seriesId: String): Boolean {
    if (!point.regular || !id.safeCatalogId() || id.equals(seriesId, ignoreCase = true)) return false
    val video = seriesHead.find(id)
    if (video != null) {
        val series = seriesHead.find(seriesId)
        if (series != null && series.catalogue() == video.catalogue() && series.titleNumber() != video.titleNumber()) return false
        val suffix = id.removePrefix(video.value)
        if (video.catalogue() == "kitsu" && point.season == 1 && suffix == ":${point.number}") return true
        if (!numberedSuffix.matches(suffix)) return false
    } else if (reservedHead.containsMatchIn(id)) return false
    val numbers = numberedSuffix.find(id)?.groupValues ?: return true
    return numbers[1].toIntOrNull() == point.season && numbers[2].toIntOrNull() == point.number
}

/** Check for conflicts before filtering. A future or malformed twin cannot justify an ambiguous play. */
internal fun List<MixEpisode>.eligibleFor(mode: MixMode, seriesId: String): List<MixEpisode> {
    if (size !in 1..10_000) return emptyList()
    val ids = groupingBy { it.id }.eachCount()
    val points = groupingBy { it.point }.eachCount()
    return filter {
        it.available && it.addresses(seriesId) && ids[it.id] == 1 && points[it.point] == 1 &&
            (mode != MixMode.UNWATCHED || !it.watched)
    }.sortedBy { it.point }
}

internal data class MixPreview(val mix: SeriesMix, val series: MixSeries, val episode: MixEpisode) {
    private val show = mix.shows.single { it.key == series.key }

    fun matches(titleId: String, selectedId: String?, episodes: List<MixEpisode>): Boolean =
        series.id == titleId && episode.id == selectedId && episodes.eligibleFor(show.mode, series.id).any {
            it.id == episode.id && it.point == episode.point
        }

    fun advanced() = mix.copy(lastShow = show.key, shows = mix.shows.map {
        if (it == show) it.copy(last = episode.point) else it
    })
}
