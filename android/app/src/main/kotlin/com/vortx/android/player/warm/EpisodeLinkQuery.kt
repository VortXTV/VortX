package com.vortx.android.player.warm

import com.vortx.android.debrid.DebridFileSelection
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.model.PlaybackContext
import okhttp3.HttpUrl

/** Query coordinates can contradict an independently selected file. They never prove its identity. */
internal sealed interface EpisodeLinkQuery {
    data object Absent : EpisodeLinkQuery
    data object Invalid : EpisodeLinkQuery
    data class Numbered(val season: Int, val episode: Int) : EpisodeLinkQuery

    fun agreesWith(season: Int?, episode: Int?): Boolean = when (this) {
        Absent -> true
        Invalid -> false
        is Numbered -> this.season == season && this.episode == episode
    }

    fun agreesWith(context: PlaybackContext?): Boolean {
        val episode = context?.takeIf { it.isSeriesEpisode && it.hasExplicitSeason && it.hasExplicitEpisode }
        return agreesWith(episode?.season, episode?.episode)
    }

    companion object {
        fun isCoordinate(key: String) = key == "s" || key == "season" || key == "e" || key == "episode"

        // A signed delivery timestamp may coexist with the long form of the episode number.
        fun isEpoch(value: String?) = value != null && value.length >= 10 && value.all { it in '0'..'9' } &&
            (value.toLongOrNull() ?: 0L) >= 1_000_000_000L
    }
}

private val opaqueSelector = Regex("""[A-Za-z0-9._~@+/-]+={0,2}""")

internal fun HttpUrl.episodeQuery(): EpisodeLinkQuery {
    var season: Int? = null
    var episode: Int? = null
    var seenE = false
    var opaqueS = false
    for (i in 0 until querySize) {
        val key = queryParameterName(i).lowercase()
        if (!EpisodeLinkQuery.isCoordinate(key)) continue
        val value = queryParameterValue(i) ?: return EpisodeLinkQuery.Invalid
        if (key == "e") {
            if (seenE) return EpisodeLinkQuery.Invalid
            seenE = true
            if (EpisodeLinkQuery.isEpoch(value)) continue
        }
        // Some providers use s for an opaque file identity. It is never a credential or an
        // episode number, and cannot coexist with any other coordinate except a timestamp e.
        if (key == "s" && value.any { it.isLetter() } && opaqueSelector.matches(value)) {
            if (opaqueS) return EpisodeLinkQuery.Invalid
            opaqueS = true
            continue
        }
        if (value.length !in 1..9 || !value.all { it in '0'..'9' }) return EpisodeLinkQuery.Invalid
        val number = value.toInt()
        if (key == "s" || key == "season") {
            if (season != null) return EpisodeLinkQuery.Invalid
            season = number
        } else {
            if (episode != null || number == 0) return EpisodeLinkQuery.Invalid
            episode = number
        }
    }
    if (season == null && episode == null) return EpisodeLinkQuery.Absent
    if (opaqueS || season == null || episode == null) return EpisodeLinkQuery.Invalid
    return EpisodeLinkQuery.Numbered(season, episode)
}

private val numberedFile = Regex("""(?i)(?<![0-9])s(?:eason)?[ ._/\\-]*([0-9]+)[ ._/\\-]*e(?:p(?:isode)?)?[ ._/\\-]*([0-9]+)""")
// Storage sharding can put an alphanumeric ID after a season directory. Only a complete
// directory component is opaque. Episode leaves and multi-episode E02E03 remain claims.
private val storageDirectory = Regex("""(?i)(?:^|[/\\])s[0-9]+[/\\]e[0-9]+[a-df][0-9a-f]+(?=[/\\])""")
internal val namedFileFields = setOf("filename", "file", "path", "name")

// A leading crew, a separate episode ordinal and a resolution tag distinguish these
// first-season anime members from arbitrary numbers, release years and pack ranges.
internal val absoluteAnimeFile = Regex(
    """(?i)^(\[[\p{L}\p{N}][\p{L}\p{N} ._-]{0,47}][ _]+[\p{L}\p{N}][\p{L}\p{N} ._'-]{0,120}?)[ _]+-[ _]+([0-9]{1,4})(?:v[0-9]{1,2})?[ _]+\[(?:2160|1080|720)p](?:[ _]*\[(?:[hx]\.?26[45]|hevc|av1|[a-f0-9]{8})]){0,4}\.(?:mkv|mp4|webm)$""",
)
// A spaced dash can introduce a numbered title or a zero-padded absolute number
// followed by a title. Leave standalone/range continuations for the strict parser.
private val numberInTitle = Regex(
    """(?i)(s[0-9]{1,4}e[0-9]{1,4}) +- +(?=(?:[1-9][0-9]? +(?:seconds?|minutes?|hours?|days?|weeks?|months?|years?)(?![a-z0-9])|0[0-9]{2} +- +(?!ep(?:isode)?[ ._-]*[0-9])\p{L}{2}))""",
)

internal fun episodeFileClaim(name: String, target: DebridResolver.Episode): Boolean? {
    val normalized = numberedFile.replace(storageDirectory.replace(name, "/"), "S$1E$2")
    val standard = DebridFileSelection.episodeClaim(numberInTitle.replace(normalized, "$1 "), target)
    if (standard == false) return false
    val anime = absoluteAnimeFile.matchEntire(name.substringAfterLast('/').substringAfterLast('\\')) ?: return standard
    return target.season == 1 && anime.groupValues[2].toInt() == target.episode
}

internal fun episodeLabelAgrees(name: String, season: Int?, episode: Int?): Boolean =
    episodeFileClaim(name, DebridResolver.Episode(season ?: -1, episode ?: -1)) != false

// Check isolated episode components as well as combined SxxEyy names. The last numeric
// component can be an episode, while earlier numbers can be pack indexes and longer IDs opaque.
private val standaloneSeason = Regex("""(?i)s(?:eason)?[ ._-]*([0-9]{1,4})""")
private val standaloneEpisode = Regex("""(?i)e(?:p(?:isode)?)?[ ._-]*([0-9]{1,4})""")

private fun HttpUrl.pathCoordinatesAgree(season: Int, episode: Int): Boolean {
    val last = pathSegments.indexOfLast(String::isNotEmpty)
    return pathSegments.withIndex().all { (index, part) ->
        val value = if (index == last && part.substringAfterLast('.', "").lowercase() in mediaExtensions)
            part.substringBeforeLast('.') else part
        val series = standaloneSeason.matchEntire(value)?.groupValues?.get(1)?.toInt()
        val number = standaloneEpisode.matchEntire(value)?.groupValues?.get(1)?.toInt()
            ?: value.takeIf { index == last && it.length in 1..4 && it.all { c -> c in '0'..'9' } }?.toInt()
        (series == null || series == season) && (number == null || number == episode)
    }
}

/** Only fields naming a file can contradict the selected episode. A token or directory is opaque. */
internal fun HttpUrl.episodeLinkAgrees(season: Int?, episode: Int?): Boolean {
    if (!episodeQuery().agreesWith(season, episode) ||
        season != null && episode != null && !pathCoordinatesAgree(season, episode)) return false
    val leaf = pathSegments.last().substringAfterLast('/').substringAfterLast('\\')
    if (leaf.substringAfterLast('.', "").lowercase() in mediaExtensions &&
        !episodeLabelAgrees(leaf, season, episode)) return false
    return (0 until querySize).all { i ->
        queryParameterName(i).lowercase() !in namedFileFields ||
            episodeLabelAgrees(queryParameterValue(i).orEmpty(), season, episode)
    }
}

internal fun HttpUrl.episodeLinkAgrees(context: PlaybackContext?): Boolean {
    val episode = context?.takeIf { it.isSeriesEpisode && it.hasExplicitSeason && it.hasExplicitEpisode }
    return episodeLinkAgrees(episode?.season, episode?.episode)
}

internal val mediaExtensions = setOf("mkv", "mp4", "m4v", "webm", "mov", "avi", "ts", "m2ts", "m3u8", "mpd")
