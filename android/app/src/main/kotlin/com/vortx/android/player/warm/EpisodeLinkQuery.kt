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

private val shortEpisode = Regex("""(?i)(?<![a-z0-9])ep(?:isode)?[ ._-]*([0-9]{1,4})(?![a-z0-9])""")

internal fun episodeFileClaim(name: String, target: DebridResolver.Episode): Boolean? {
    val normalized = numberedFile.replace(storageDirectory.replace(name, "/"), "S$1E$2")
    if (target.episode > 0 && shortEpisode.findAll(normalized).any { it.groupValues[1].toInt() != target.episode })
        return false
    val standard = DebridFileSelection.episodeClaim(numberInTitle.replace(normalized, "$1 "), target)
    if (standard == false) return false
    val anime = absoluteAnimeFile.matchEntire(name.substringAfterLast('/').substringAfterLast('\\')) ?: return standard
    return target.season == 1 && anime.groupValues[2].toInt() == target.episode
}

internal fun episodeLabelAgrees(name: String, season: Int?, episode: Int?): Boolean =
    episodeFileClaim(name, DebridResolver.Episode(season ?: -1, episode ?: -1)) != false

// Signed playback and proxy paths contain long base64url components. A chance "4x9"
// inside one is neither evidence for nor against an episode. Only project those components
// for label parsing. Credentials, selector checks, deduplication and requests use the raw URL.
private val deliveryCode = Regex("""[a-zA-Z0-9_+=-]{20,}""")
private val component = Regex("""[a-zA-Z0-9]+""")
private val structuredEpisode = Regex("""(?i)s[0-9]{2,}(?:e[0-9]{2,})+""")
private val separateLabel = Regex(
    """(?i)(?:s[0-9]{1,4})?(?:e[0-9]{1,4})*|[0-9]{1,4}(?:x[0-9]{1,4})?|(?:season|episode|ep|samples?|trailers?|previews?|featurettes?)[0-9]{0,4}|[0-9]{3,4}[pi]|4k|uhd|web|webrip|bluray|remux""",
)

private fun String.isDeliveryCode(): Boolean {
    var previous = 0
    var changes = 0
    for (c in this) {
        val kind = when (c) {
            in 'a'..'z' -> 1
            in 'A'..'Z' -> 2
            in '0'..'9' -> 3
            else -> 0
        }
        // A capital at the start of a word and punctuation are not evidence of a code.
        if (kind != 0 && previous != 0 && previous != kind && !(previous == 2 && kind == 1)) changes++
        previous = kind
    }
    return changes * 100 >= (length - 1) * 28
}

internal fun String.episodeRouteLabel(): String = if (length < 20) this else deliveryCode.replace(this) { run ->
    if (!run.value.isDeliveryCode()) run.value else component.replace(run.value) { word ->
        // Keep all separators, standalone ordinals and every full SxxEyy, including ranges.
        // A neutral letter prevents joining two digits or creating a new label across a gap.
        val part = word.value
        if (separateLabel.matches(part) || part.length >= 4 && part.all(Char::isLetter)) part
        else structuredEpisode.findAll(part).joinToString("", prefix = "q") { " ${it.value} q" }
    }
}

internal fun HttpUrl.episodePathLabels(): List<String> = pathSegments.map { it.episodeRouteLabel() }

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
    val projected = episodePathLabels().last()
    val leaf = projected.substringAfterLast('/').substringAfterLast('\\')
    if ((projected != pathSegments.last() || leaf.substringAfterLast('.', "").lowercase() in mediaExtensions) &&
        !episodeLabelAgrees(leaf, season, episode)) return false
    return (0 until querySize).all { i ->
        queryParameterName(i).lowercase() !in namedFileFields ||
            episodeLabelAgrees(queryParameterValue(i).orEmpty().episodeRouteLabel(), season, episode)
    }
}

internal fun HttpUrl.episodeLinkAgrees(context: PlaybackContext?): Boolean {
    val episode = context?.takeIf { it.isSeriesEpisode && it.hasExplicitSeason && it.hasExplicitEpisode }
    return episodeLinkAgrees(episode?.season, episode?.episode)
}

internal val mediaExtensions = setOf("mkv", "mp4", "m4v", "webm", "mov", "avi", "ts", "m2ts", "m3u8", "mpd")
