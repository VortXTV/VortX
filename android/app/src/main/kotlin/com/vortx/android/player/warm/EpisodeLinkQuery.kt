package com.vortx.android.player.warm

import com.vortx.android.debrid.DebridFileSelection
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.engine.SourceTitleMatch
import com.vortx.android.engine.StreamRanking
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

internal val episodeMarker = Regex("""(?i)(?<![a-z0-9])(?:s[0-9]+[ ._-]*ep?[ ._-]*[0-9]+|[0-9]{1,2}x[0-9]{1,3}|season[ ._-]+[0-9]+[ ._-]+episode[ ._-]+[0-9]+)""")
internal val seasonHeading = Regex(
    """(?i)(?<![a-z0-9])s(?:easons?[ ._-]+)?([0-9]{1,4})(?![a-z0-9])""" +
        """(?:[ ._]*(?:\p{Pd}|to|~)[ ._]*(?:s(?:easons?[ ._-]+)?)?([0-9]{1,4})(?![a-z0-9]))?""",
)
internal val ordinalSeason = Regex("""(?i)(?:^|[ ._-])([0-9]{1,4})(?:st|nd|rd|th)[ ._-]+season(?![a-z0-9])""")
internal val episodeExtra = Regex("""(?i)(?<![\p{L}\p{N}])(?:samples?|trailers?|previews?|featurettes?)\d*(?![\p{L}\p{N}])""")

// Credits can lead a named media member, including the leaf of a delivery URL.
// Inspect the original bracket before any display formatting strips it.
private val bracketEpisode = Regex("""(?i)(?<![a-z0-9])(?:ep(?:isode)?|e)[ ._-]*[0-9]{1,4}(?![a-z0-9])""")
private const val MEMBER_TAG = """\[([\p{L}\p{N} ._-]{1,48})]"""
private val memberTag = Regex(MEMBER_TAG)
private val memberCredit = Regex("""(?<![^/\\])(?:$MEMBER_TAG[ ._-]*){1,8}(?=[\p{L}\p{N}])""")
// "Bonus-Raws" and "PV-Subs" are teams. A stand-alone [Bonus] or [PV] is a clip.
private const val CLIP_WORDS =
    """teasers?|bonus|nc ?ed|nc ?op|digest|making of|gag reels?|deleted scenes?|creditless|openings?|endings?|""" +
    """omakes?|mini anime|picture dramas?|outtakes?|commentary|ova|promo videos?|(?:clean|textless) (?:opening|ending)|""" +
    """special features?|highlights?|promos?|pv|op|ed|extras?|menus?|interviews?|specials?|cm|clips?|recaps?|bloopers?|sp|bts|behind the scenes"""
private val clipTag = Regex("""(?:(?:$CLIP_WORDS)(?: ?\d+)?(?: |$))+""")
private val clipWord = Regex("""(?:^| )(?:$CLIP_WORDS)(?: ?\d+)?(?: |$)""")

private fun String.hasEpisodeTag() = episodeMarker.containsMatchIn(this) || seasonHeading.containsMatchIn(this) ||
    ordinalSeason.containsMatchIn(this) || bracketEpisode.containsMatchIn(this)

private fun String.hasMemberClaim() = memberTag.findAll(this).any { match ->
    val tag = match.groupValues[1]
    episodeExtra.containsMatchIn(tag) && !tag.equals("Trailer-Raws", true) ||
        clipTag.matches(SourceTitleMatch.normalized(tag)) || tag.hasEpisodeTag() || tag.trim().all(Char::isDigit)
}

internal fun String.withoutMemberCredit(): String? {
    if ('[' !in this) return this
    if (memberCredit.findAll(this).any { it.value.hasMemberClaim() }) return null
    return memberCredit.replace(this) { credits ->
        // Before a coordinate the last bracket is the only possible show name,
        // including "[Show] - S04E06" with no leading fansub credit.
        val next = credits.range.last + 1
        if (seasonHeading.matchesAt(this, next) || episodeMarker.matchesAt(this, next) ||
            ordinalSeason.matchesAt(this, next - 1))
            credits.value.substringAfterLast('[').substringBefore(']') + " "
        else ""
    }
}

// Some fansub names put a season before a spaced episode ordinal. Only
// project the coordinate for label checks. Delivery and release facts stay raw.
private val animeExtensions = setOf("mkv", "mp4", "webm")
private val animeSeason = Regex(
    """(?i)(?:^|[ _])(?:s(?:eason[ _]+)?([0-9]{1,3})|([0-9]{1,3})(?:st|nd|rd|th)[ _]+season)[ _]+-[ _]+([0-9]{1,4})(?:v[0-9]{1,2})?""",
)
private val spacedNumber = Regex("""(?i)[ _]-[ _]+([0-9]{1,4})(?:v[0-9]{1,2})?(?![a-z0-9])""")
private const val SIDE_EVENT =
    """(?:(?:web|cast|stage|special|next episode) )?(?:talks?(?: show| event)?|events?|movie|oad|oav|radio(?: drama)?|menus?|specials?|creditless(?: opening| ending)?)"""
internal val specialEvent = Regex("""(?i)$SIDE_EVENT(?: ?\d+)?""")
private val clipBeforeNumber = Regex(
    """(?i) - [\[(]?(?:$CLIP_WORDS|$SIDE_EVENT|samples?|trailers?|previews?|featurettes?)[\]) -]*[0-9]{1,4}(?![a-z0-9])""",
)
private val longSeparators = Regex("""[ _]{2,}""")
private val technicalNumber = Regex("""(?i)(?<![a-z0-9])(?:[hx]\.26[45]|(?:ddp?|e?ac3|aac|dts)?[257]\.[01](?:\.[24])?(?:ch)?)(?![a-z0-9])""")
private val secondNumber = Regex(
    """(?i)(?<![a-z0-9])(?:s|e|ep|episode)?[0-9]{1,4}(?:v[0-9]{1,2}|of[0-9]{1,4})?(?![a-z0-9])""",
)
private val extraPart = Regex("""(?i)(?<![a-z0-9])(?:pt|part|cd|disc|disk)[ ._-]*(?:[0-9]+|[ab]|[ivx]+|one|two|three)(?![a-z0-9])""")
private val timedTitle = Regex("""(?i)^[ _]+-[ _]+[1-9][0-9]?[ _]+(?:seconds?|minutes?|hours?|days?|weeks?|months?|years?)(?![a-z0-9])""")

// A release tag does not decide whether “Show - 06” is a running number.
// A standard coordinate may itself be followed by a title such as “- 3 Days”.
internal data class RunningEpisode(val title: String, val number: Int, val suffixStart: Int)

internal fun String.absoluteAnimeFile(): RunningEpisode? {
    if ('-' !in this || substringAfterLast('.', "").lowercase() !in animeExtensions) return null
    val ordinal = spacedNumber.find(this) ?: return null
    if (episodeMarker.containsMatchIn(this) || seasonHeading.containsMatchIn(this) || ordinalSeason.containsMatchIn(this))
        return null
    val title = take(ordinal.range.first)
    return if (title.isBlank()) null else RunningEpisode(title, ordinal.groupValues[1].toInt(), ordinal.range.last + 1)
}

internal fun String.numberedLabel() = checkedNumberedLabel() ?: this

// Shared by spaced episode ordinals and independently proven pack listings.
internal fun String.hasEpisodeTailConflict(): Boolean {
    val words = SourceTitleMatch.normalized(this)
    return words.hasEpisodeTag() || extraPart.containsMatchIn(this) || episodeExtra.containsMatchIn(this) ||
        clipWord.containsMatchIn(words) || secondNumber.containsMatchIn(technicalNumber.replace(this, " "))
}

// Unknown technical tags and captions are not evidence against a clear season and episode.
// A second coordinate, ordinal, clip or split file still invalidates the whole claim.
private fun String.checkedNumberedLabel(): String? {
    if ('-' !in this) return this
    val leaf = substringAfterLast('/').substringAfterLast('\\')
    if (leaf.substringAfterLast('.', "").lowercase() !in animeExtensions || " -" !in leaf && "_-" !in leaf)
        return this
    val label = longSeparators.replace(leaf, " ")
    val episode = animeSeason.find(label)
    val bare = spacedNumber.find(label)
    if (episode == null) {
        val marker = episodeMarker.find(label)
        if (marker != null) return if (bare != null && bare.range.first < marker.range.first) null else this
        if (clipBeforeNumber.containsMatchIn(label.replace('_', ' ').replace('.', ' '))) return null
        if (bare == null) return this
        if (label.withoutMemberCredit() == null || seasonHeading.containsMatchIn(label) ||
            ordinalSeason.containsMatchIn(label)) return null
    }
    val coordinate = episode ?: bare ?: return this
    val name = label.take(coordinate.range.first)
    val suffix = label.drop(coordinate.range.last + 1)
    if (name.hasMemberClaim() || name.hasEpisodeTag() || spacedNumber.containsMatchIn(name) ||
        suffix.firstOrNull()?.isLetterOrDigit() == true) return null
    val tail = suffix.substringBeforeLast('.')
    if (timedTitle.replaceFirst(tail, "").hasEpisodeTailConflict()) return null
    if (episode == null) {
        if (coordinate.groupValues[1].toInt() == 0 || name.isBlank() ||
            tail.count { it == '(' } != tail.count { it == ')' } || tail.count { it == '[' } != tail.count { it == ']' }) return null
        return dropLast(leaf.length) + label
    }
    val (season, ordinal, number) = episode.destructured
    val series = season.ifEmpty { ordinal }
    if (series.toInt() == 0 || number.toInt() == 0) return null
    return dropLast(leaf.length) + name + " S" + series + "E" + number + suffix
}

// A spaced dash can introduce a numbered title or a zero-padded absolute number
// followed by a title. Leave standalone/range continuations for the strict parser.
private val numberInTitle = Regex(
    """(?i)(s[0-9]{1,4}e[0-9]{1,4}) +- +(?=(?:[1-9][0-9]? +(?:seconds?|minutes?|hours?|days?|weeks?|months?|years?)(?![a-z0-9])|0[0-9]{2} +- +(?!ep(?:isode)?[ ._-]*[0-9])\p{L}{2}))""",
)

// A second ordinal may be separated from the first by punctuation instead of
// a range dash. Require a standalone number and leave picture tags and title prose alone.
private val extraNumberedMember = Regex("""(?i)s[0-9]+e[0-9]+[ ._]+(?:[0-9]{1,4}[ ._-]+e[0-9]+|e[0-9]+e[0-9]+)""")
private val additionalOrdinal = Regex(
    """(?i)s[0-9]+e([0-9]+)(?:[ ._]+([0-9]{2})(?=[ ._]+(?:[0-9]{3,4}[pi]|4k|uhd|web|blu|hevc|[xh]26[45]|mkv|mp4))|[ ._]*[,~(][ ._]*e(?:p(?:isode)?)?[ ._]*([0-9]{1,4})(?![a-z0-9]))""",
)

// "S02E04 - Episode 4" is a title. Only strip the immediate, identical ordinal.
// Leave a range, another coordinate or a different number for the strict parser.
private val repeatedTitle = Regex("""(?i)(s[0-9]+e([0-9]+))[ ._\p{Pd}]+ep(?:isode)?[ ._]*([0-9]{1,4})(?=e[0-9]|[^a-z0-9]|$)""")
private val shortEpisode = Regex("""(?i)(?<![a-z0-9])ep(?:isode)?[ ._-]*([0-9]{1,4})(?![a-z0-9])""")

// Older add-ons put an episode ordinal immediately before a release tag or at the
// end of a short media filename. These can veto a mismatch, never prove a release.
private val ordinalBeforeFormat = Regex(
    """(?i)(?:^|[ ._\[\]-])(?:(s[0-9]{1,3}|cap|folge|part)[ ._-]+)?([0-9]{1,3})(?:v[0-9]{1,2}|of[0-9]{1,3})?(?=[ ._\[\](-]+(?:[0-9]{3,4}[pi]|4k|uhd|web|bluray)(?![a-z0-9]))""",
)
private val leadingOrdinal = Regex("""(?i)^([0-9]{1,3}) +[-–] +\p{L}.*""")
private val spacedOrdinal = Regex("""(?i)^(?:.*?[ _]+)?(?:(?:s|season[ _]+)([0-9]{1,3})[ _]+)?-[ _]+([0-9]{1,4})(?:v[0-9]{1,2})?(?:[ _]+(?:\[.*]|\(.*\)))?$""")
private val trailingOrdinal = Regex("""(?i)^[a-z][a-z0-9 ._]{1,95}[-_ ]([0-9]{1,3})$""")

private fun String.ordinalDisagrees(target: DebridResolver.Episode): Boolean {
    if (target.episode < 1 || substringAfterLast('.', "").lowercase() !in mediaExtensions) return false
    val stem = substringBeforeLast('.')
    leadingOrdinal.matchEntire(stem)?.let { return it.groupValues[1].toInt() != target.episode }
    spacedOrdinal.matchEntire(stem)?.let {
        val season = it.groups[1]?.value?.toInt()
        return season != null && season != target.season || it.groupValues[2].toInt() != target.episode
    }
    val numbered = ordinalBeforeFormat.find(stem)
    if (numbered == null)
        return trailingOrdinal.matchEntire(stem)?.groupValues?.get(1)?.toInt()?.let { it != target.episode } == true
    val prefix = numbered.groupValues[1]
    val number = numbered.groupValues[2].toInt()
    if (prefix.startsWith("s", true) && prefix.drop(1).toInt() != target.season) return true
    val compact = number > 100 && (prefix.equals("cap", true) ||
        prefix.isEmpty() && numbered.value.startsWith('.') && stem.getOrNull(numbered.range.last + 1) == '.')
    return if (compact) number / 100 != target.season || number % 100 != target.episode else number != target.episode
}

// A half-episode special is not its preceding episode. Keep numbered titles
// such as "9" and "5 Days" and channel layouts such as "5.1" distinct.
private val fractionalEpisode = Regex(
    """(?i)(?<![a-z0-9])(?:s[0-9]{1,4}[ ._-]*ep?[ ._-]*[0-9]{1,4}|[0-9]{1,2}x[0-9]{1,3})\.5(?![0-9])""" +
        """(?=[ ._-]*(?:[\[(]|$|(?:[0-9]{3,4}[pi]|4k|uhd|web|blu|bd|hdtv|hevc|[xh]\.?26[45]|av1|amzn|atvp|nf|dsnp|cr|mkv|mp4|webm)(?![a-z0-9])))""",
)

internal fun episodeFileClaim(name: String, target: DebridResolver.Episode): Boolean? {
    // A film may have a bracketed year or a sequel number. Do not turn a
    // failed fansub projection into a veto, but still check explicit coordinates.
    val film = target.season < 0 && target.episode < 0
    if (!film && fractionalEpisode.containsMatchIn(name)) return false
    val projected = name.checkedNumberedLabel() ?: if (film) name else return false
    val leaf = projected.substringAfterLast('/').substringAfterLast('\\')
    val running = if (film) null else leaf.absoluteAnimeFile()
    if ((projected != name || running != null) && projected != leaf) {
        for (part in projected.dropLast(leaf.length).split('/', '\\')) {
            val season = standaloneSeason.matchEntire(part)?.groupValues?.get(1)?.toInt()
            val episode = standaloneEpisode.matchEntire(part)?.groupValues?.get(1)?.toInt()
            if (season != null && season != target.season || episode != null && episode != target.episode) return false
        }
    }
    val coordinates = numberedFile.replace(storageDirectory.replace(projected, "/"), "S$1E$2")
    if (repeatedTitle.findAll(coordinates).any { it.groupValues[2].toIntOrNull() != it.groupValues[3].toInt() })
        return false
    val normalized = repeatedTitle.replace(coordinates, "$1")
    // A metadata-only “S01E02 (E12)” can report an absolute number. A second
    // coordinate in the selected media filename is a conflicting member claim.
    if (name.substringAfterLast('.', "").lowercase() in mediaExtensions) {
        if (extraNumberedMember.containsMatchIn(normalized)) return false
        if (additionalOrdinal.findAll(normalized).any {
                val first = it.groupValues[1].toIntOrNull() ?: return@any true
                val second = (it.groups[2] ?: it.groups[3])?.value?.toIntOrNull() ?: return@any true
                // A non-adjacent bare number can be the title ("99"). An explicit
                // second episode code or a consecutive double file still contradicts.
                if (it.groups[3] != null) second != first else kotlin.math.abs(second - first) == 1
            }) return false
    }
    if (target.episode > 0 && shortEpisode.findAll(normalized).any { it.groupValues[1].toInt() != target.episode })
        return false
    val standard = DebridFileSelection.episodeClaim(numberInTitle.replace(normalized, "$1 "), target)
    if (standard == false) return false
    if (running != null) return target.season == 1 && running.number == target.episode
    return if (standard == null && leaf.ordinalDisagrees(target)) false else standard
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

internal fun HttpUrl.episodePathLabels(): List<String> {
    val leaf = pathSegments.last()
    // Only the known opaque fields of a named playback/proxy route can contain
    // arbitrary labels, including a complete SxxEyy between two separators.
    val start = when {
        leaf.substringAfterLast('.', "").lowercase() !in mediaExtensions || !numberedFile.containsMatchIn(leaf) -> -1
        pathSegments.take(4) == listOf("api", "v1", "debrid", "playback") -> 4
        pathSegments.take(3) == listOf("api", "v1", "proxy") && pathSegments.size == 5 &&
            pathSegments[3].startsWith("e.") -> 3
        else -> -1
    }
    return pathSegments.mapIndexed { index, part ->
        if (start < 0 || index < start || index == pathSegments.lastIndex) part.episodeRouteLabel()
        else part.split('.').joinToString(".") { field ->
            if (deliveryCode.matches(field)) "q" else field.episodeRouteLabel()
        }
    }
}

// Check isolated episode components as well as combined SxxEyy names. The last numeric
// component can be an episode, while earlier numbers can be pack indexes and longer IDs opaque.
private val standaloneSeason = Regex("""(?i)s(?:eason)?[ ._-]*([0-9]{1,4})""")
private val standaloneEpisode = Regex("""(?i)e(?:p(?:isode)?)?[ ._-]*([0-9]{1,4})""")

private val catalogueEpisode = Regex("""(?i)[a-z][a-z0-9._:-]*:([0-9]{1,4}):([0-9]{1,4})""")
private val imdbSeries = Regex("""(?i)tt[0-9]{1,14}""")

private val playbackHash = Regex("""[0-9a-fA-F]{40}""")
private val playbackNumber = Regex("""[0-9]+""")

// IMDb, MediaFusion and Comet put the season and episode at the end of these routes,
// optionally followed by a named member. Earlier indexes and untyped folders stay opaque.
private fun List<String>.hasPlaybackPair(end: Int): Boolean {
    if (end < 2 || !playbackNumber.matches(this[end - 1]) || !playbackNumber.matches(this[end])) return false
    return imdbSeries.matches(this[end - 2]) ||
        end >= 4 && this[end - 4].equals("playback", true) && playbackHash.matches(this[end - 2]) &&
            StreamRanking.provider(this[end - 3].lowercase()) != StreamRanking.ServiceProvider.UNKNOWN ||
        end >= 5 && this[end - 5].equals("playback", true) && playbackHash.matches(this[end - 4]) &&
            playbackNumber.matches(this[end - 3]) && playbackNumber.matches(this[end - 2])
}

private val deliveryId = Regex("""(?i)[0-9]{1,4}|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}""")

// Only inspect a resolver-issued account link this way, never the published row.
// Keep named files (including 06.mkv), query fields and structured coordinates.
internal fun HttpUrl.episodeDeliveryLabels(): HttpUrl {
    val last = pathSegments.lastIndex
    if (!deliveryId.matches(pathSegments.last()) || pathSegments.hasPlaybackPair(last)) return this
    val prior = pathSegments.getOrNull(last - 1)
    if (prior != null && (standaloneSeason.matches(prior) || prior.lowercase() in setOf("episode", "ep", "e")))
        return this
    return newBuilder().setPathSegment(last, "delivery").build()
}

private fun String.episodeOrdinal() = standaloneEpisode.matchEntire(this)?.groupValues?.get(1)?.toInt()
    ?: takeIf { length in 1..4 && all { c -> c in '0'..'9' } }?.toInt()

internal fun HttpUrl.namesEpisode(target: DebridResolver.Episode): Boolean {
    val leaf = episodePathLabels().lastOrNull(String::isNotEmpty) ?: return false
    val stem = if (leaf.substringAfterLast('.', "").lowercase() in mediaExtensions) leaf.substringBeforeLast('.') else leaf
    return stem.episodeOrdinal() == target.episode || episodeFileClaim(leaf, target) == true
}

private fun HttpUrl.pathCoordinatesAgree(season: Int, episode: Int): Boolean {
    val last = pathSegments.indexOfLast(String::isNotEmpty)
    val pair = if (last >= 0 && pathSegments[last].substringAfterLast('.', "").lowercase() in mediaExtensions)
        last - 1 else last
    if (pathSegments.hasPlaybackPair(pair) &&
        (pathSegments[pair - 1].toIntOrNull() != season || pathSegments[pair].toIntOrNull() != episode)) return false
    return pathSegments.withIndex().all { (index, part) ->
        val value = if (index == last && part.substringAfterLast('.', "").lowercase() in mediaExtensions)
            part.substringBeforeLast('.') else part
        val catalogue = catalogueEpisode.matchEntire(value)
        val series = standaloneSeason.matchEntire(value)?.groupValues?.get(1)?.toInt()
            ?: catalogue?.groupValues?.get(1)?.toInt()
            ?: value.toIntOrNull()?.takeIf { index == last - 1 && index > 0 && imdbSeries.matches(pathSegments[index - 1]) }
        val number = catalogue?.groupValues?.get(2)?.toInt()
            ?: if (index == last) value.episodeOrdinal() else standaloneEpisode.matchEntire(value)?.groupValues?.get(1)?.toInt()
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

internal fun HttpUrl.episodeLinkAgrees(context: PlaybackContext?, watchedSeries: String? = null): Boolean {
    val episode = context?.takeIf { it.isSeriesEpisode && it.hasExplicitSeason && it.hasExplicitEpisode }
    if (!episodeLinkAgrees(episode?.season, episode?.episode)) return false
    if (episode == null) return true
    // An ordinal can be checked against the mounted show at every redirect.
    // Keep the actual URL and all named fields, including repeated parameters.
    fun agreesWithShow(value: String): Boolean {
        val leaf = value.substringAfterLast('/').substringAfterLast('\\')
        val projected = leaf.numberedLabel()
        val bracketTitle = memberCredit.matchAt(leaf, 0)?.let { numberedFile.matchesAt(leaf, it.range.last + 1) } == true
        if (projected == leaf && !bracketTitle && leaf.absoluteAnimeFile() == null) return true
        val label = projected.withoutMemberCredit() ?: return false
        val name = numberedFile.find(label)?.let { label.take(it.range.first) }
            ?: label.absoluteAnimeFile()?.title ?: return false
        val show = SourceTitleMatch.normalized(name)
        // bindSource uses the content ID until metadata arrives. It is not a title claim.
        if (episode.title == episode.contentId) return watchedSeries == null || show == watchedSeries
        return show == watchedSeries || show == SourceTitleMatch.normalized(episode.title)
    }
    return agreesWithShow(pathSegments.last()) && (0 until querySize).all { index ->
        queryParameterName(index).lowercase() !in namedFileFields || agreesWithShow(queryParameterValue(index).orEmpty())
    }
}

internal val mediaExtensions = setOf("mkv", "mp4", "m4v", "webm", "mov", "avi", "ts", "m2ts", "m3u8", "mpd")
