package com.vortx.android.sources

import com.vortx.android.debrid.DebridFileSelection
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.party.partyDirectMedia
import com.vortx.android.player.warm.SourceWarmer
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import java.util.Locale

internal const val SHORTLIST_WAIT_MS = 5_000L
internal const val SHORTLIST_TIER_LIMIT = 3
internal val shortlistCaps = listOf(1, 2, 5, 10, 20)
private val resolutions = listOf(2160, 1440, 1080, 720, 576, 540, 480)
private val shortlistRanges = setOf("DV", "HDR10+", "HDR10", "HDR")
private val codecs = setOf("HEVC", "H.264", "AV1")
private val languages = Locale.getISOLanguages().toSet()
private val supplement = Regex("(?:^|[^a-z0-9])(?:samples?|trailers?|extras?|bonus)(?![a-z0-9])", RegexOption.IGNORE_CASE)
private val junk = setOf("CAM", "TELESYNC", "TELECINE", "SCREENER", "WORKPRINT", "R5", "UPSCALED")

internal enum class ShortlistOrder { RANK, COST, SIZE }
internal enum class ShortlistStep { WAIT, ASK, OFFER }

/** Success is only an offer. Neither the timer nor a new publication can move to another tier. */
internal fun shortlistStep(found: Boolean, complete: Boolean, elapsed: Long) = when {
    found -> ShortlistStep.OFFER
    !complete && elapsed in 0 until SHORTLIST_WAIT_MS -> ShortlistStep.WAIT
    else -> ShortlistStep.ASK
}

internal data class ShortlistTier(
    val height: Int,
    val codec: String? = null,
    val range: String? = null,
    val cached: Boolean = false,
    val audio: String? = null,
    val subtitles: String? = null,
    val maxGB: Int? = null,
) {
    val valid get() = height in resolutions && (codec == null || codec in codecs) &&
        (range == null || range in shortlistRanges) && (audio == null || audio in languages) &&
        (subtitles == null || subtitles in languages) && (maxGB == null || maxGB in shortlistCaps)

    fun accepts(row: ShortlistRow): Boolean = row.height == height &&
        (codec == null || codec == row.codec) && (range == null || range in row.ranges) &&
        (!cached || row.source.isTorrent) && (audio == null || audio in row.audio) &&
        (subtitles == null || subtitles in row.subtitles) &&
        (maxGB == null || row.file?.gbPerHour?.let { it <= maxGB } == true)
}

/** A closed, device-only profile value. No provider, title, source, search or file identity. */
internal data class ShortlistSettings(
    val tiers: List<ShortlistTier> = emptyList(),
    val order: ShortlistOrder = ShortlistOrder.RANK,
    val compact: Boolean = false,
    val showSize: Boolean = true,
    val showFormat: Boolean = true,
    val showTracks: Boolean = true,
) {
    fun replacing(index: Int, tier: ShortlistTier): ShortlistSettings? {
        if (!tier.valid || index !in 0..tiers.size || index >= SHORTLIST_TIER_LIMIT) return null
        val next = tiers.toMutableList()
        if (index == tiers.size) next.add(tier) else next[index] = tier
        return copy(tiers = next).takeIf { next.distinct().size == next.size }
    }

    fun removed(index: Int) = copy(tiers = tiers.filterIndexed { i, _ -> index != i })

    fun movedUp(index: Int): ShortlistSettings {
        if (index !in 1..tiers.lastIndex) return this
        val next = tiers.toMutableList()
        next.add(index - 1, next.removeAt(index))
        return copy(tiers = next)
    }

    /** Only optional details change. Quality, route, cache and warning badges always survive. */
    fun present(input: SourceRowFacts): SourceRowFacts {
        if (showSize && showFormat && showTracks) return input
        val codes = input.languages.joinToString(" ") { it.uppercase(Locale.ROOT) }
        fun keep(fact: String) = (showSize || fact != input.size) && (showTracks || fact != codes) &&
            (showFormat || fact !in codecs && fact != "BluRay" && fact != "WEB" && fact != "Remux")
        return input.copy(
            size = input.size.takeIf { showSize },
            languages = if (showTracks) input.languages else emptyList(),
            pills = if (showFormat) input.pills else input.pills.filter { it in junk },
            facts = input.facts.filter(::keep),
            tvTail = input.tvTail.filter(::keep),
        )
    }

    val encoded: String get() = buildString {
        append("1|").append(order.name).append('|')
        for (flag in listOf(compact, showSize, showFormat, showTracks)) append(if (flag) '1' else '0')
        for (tier in tiers) with(tier) {
            append('|')
            append(listOf(height, codec, range, if (cached) 1 else 0, audio, subtitles, maxGB)
                .joinToString(",") { it?.toString().orEmpty() })
        }
    }

    companion object {
        fun read(raw: String?): ShortlistSettings {
            val off = ShortlistSettings()
            if (raw.isNullOrEmpty() || raw.length > 160) return off
            val parts = raw.split('|')
            if (parts.size !in 3..3 + SHORTLIST_TIER_LIMIT || parts[0] != "1" || parts[2].length != 4) return off
            val order = ShortlistOrder.entries.firstOrNull { it.name == parts[1] } ?: return off
            val flags = parts[2]
            var result = ShortlistSettings(emptyList(), order, flags[0] == '1', flags[1] == '1',
                flags[2] == '1', flags[3] == '1')
            for (part in parts.drop(3)) {
                val fields = part.split(',')
                if (fields.size != 7) return off
                fun field(i: Int) = fields[i].ifEmpty { null }
                val tier = ShortlistTier(fields[0].toIntOrNull() ?: return off, field(1), field(2),
                    fields[3] == "1", field(4), field(5), fields[6].toIntOrNull())
                result = result.replacing(result.tiers.size, tier) ?: return off
            }
            return result.takeIf { it.encoded == raw } ?: off
        }
    }
}

internal class ShortlistFile(val bytes: Long, val height: Int, val gbPerHour: Double?)

private fun StreamSource.pureServer() =
    isMediaServer && !vortxProvider.isNullOrBlank() && !isTorrent && infoHash == null && fileIdx == null &&
        url == null && externalUrl == null && ytId == null && nzbUrl == null && nzbUrls.isEmpty() &&
        usenetServers.isEmpty() && usenetKnownHash == null && fileMustInclude == null && !communityJsTransport &&
        sourceInstallation == null && archive == null

/** The server issued this measurement for a single identified part. Nothing advertised or title-wide
 * can fill a missing size or runtime. Ticks are 100 ns, and the display uses decimal GB. */
internal fun StreamSource.exactShortlistFile(): ShortlistFile? {
    val file = measurement as? SourceMeasurement.File ?: return null
    if (!pureServer() || id.isBlank() || file.provider != vortxProvider || file.sourceId != id ||
        file.type !in setOf("movie", "episode") || file.bytes <= 0 || file.height <= 0) return null
    val ticks = file.durationTicks
    val ms = file.durationMs
    val seconds = when {
        ticks != null && ms != null && ms != ticks / 10_000L -> null
        ticks != null -> ticks / 10_000_000.0
        ms != null -> ms / 1_000.0
        else -> null
    }
    val rate = seconds?.takeIf { it in 1.0..86_400.0 }?.let { file.bytes / 1e9 * 3600.0 / it }
    return ShortlistFile(file.bytes, file.height, rate)
}

internal class ShortlistRow(
    val source: StreamSource,
    val badges: SourceRowFacts,
    val height: Int,
    val file: ShortlistFile?,
    val audio: List<String>,
    val subtitles: List<String>,
    val groupNumber: Int,
    val rowNumber: Int,
    private val instance: String,
    internal val continuity: Int,
    internal val keepsRelease: Boolean,
) {
    val codec = badges.facts.firstOrNull { it in codecs }
    val ranges = badges.pills.filter { it in shortlistRanges }

    /** Never re-resolve a provider name, handle or equal data-class copy into a current play. */
    fun inPublication(groups: List<StreamGroup>): Boolean {
        var found = false
        for (group in groups) for (row in group.streams) {
            if (row === source) {
                if (found || group.sourceInstanceId != instance) return false
                found = true
            }
        }
        return found
    }
}

/** A fresh assessment belongs to this exact row. Unknown capability is not a known rejection. */
internal fun SourceGuideIndex.permitsShortlist(row: StreamSource): Boolean = when (get(row)?.fit) {
    SourceFit.MATCH, SourceFit.UNKNOWN -> true
    else -> false
}

private fun SourceRowFacts.height(): Int? =
    if (quality == "4K") 2160 else quality?.removeSuffix("p")?.toIntOrNull()?.takeIf { it in resolutions }

private val transferWarning = Regex(
    """(?:un|non)[ ._-]*cached|not[ ._-]+(?:cached|instant|ready|available)|cached[\s:=._()\[\]-]+false|❌|⏳|⬇|🎟|\[(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\s+download\]""",
)

/** Use only local parsing. A locator can veto an offer but never establish its quality or episode. */
private fun StreamSource.shortlistMediaName(): String? {
    if (!SourceWarmer.canStageLocally(this) || !partyDirectMedia()) return null
    val link = url?.toHttpUrlOrNull() ?: return null
    if (link.pathSegments.any { path -> path.any { it == '/' || it == '\\' || it == '%' || it.isISOControl() } }) return null
    return link.pathSegments.last()
}

// Any explicit serial marker contradicts a movie. No emitted season or episode can match this pair.
private val movie = DebridResolver.Episode(-1, -1)

/** Same conservative MiB floors as StreamRanking.implausibleForResolution. The selected
 * title determines the threshold. A size hint may veto a claim but cannot establish a rate. */
private fun StreamSource.tooSmallForTier(height: Int, episode: Boolean, file: ShortlistFile?): Boolean {
    val minimum = when (height) {
        2160 -> if (episode) 700 else 1800
        1080 -> if (episode) 150 else 600
        else -> return false
    }
    val bytes = minimum * 1_048_576L
    if ((videoSize ?: 0L) in 1L until bytes || (file?.bytes ?: 0L) in 1L until bytes) return true
    val advertised = StreamRanking.sizeForSort(this) * 1024
    return advertised > 0 && advertised < minimum
}

private fun StreamSource.conflicts(height: Int, episode: DebridResolver.Episode?, leaf: String?): Boolean {
    val file = leaf?.let {
        if (leaf.length > 4096) return true
        val name = leaf.lowercase(Locale.ROOT)
        val mark = StreamRanking.knownResolution(name)?.let { if (it == 4000) 2160 else it }
        if (mark != null && mark != height || transferWarning.containsMatchIn(name) ||
            StreamRanking.junkClass(name.substringBeforeLast('.')) != null) return true
        // Parse separately so a long label cannot crowd out the leaf or turn it into badge evidence.
        sourceQuickFilterFacts(StreamSource(id = "", addon = "", title = name))
    }
    val reports = sourceQuickFilterFacts(this)
    val formats = (reports.codecs + file?.codecs.orEmpty()) - SourceCodecFacet.UNKNOWN
    val ranges = (reports.ranges + file?.ranges.orEmpty()) - SourceRangeFacet.UNKNOWN
    if (formats.size > 1 || ranges.size > 1 && SourceRangeFacet.SDR in ranges) return true
    val fields = listOfNotNull(title, description, filename, quality, leaf)
    for (field in fields) {
        if (field.length > 4096 || DebridFileSelection.episodeClaim(field, episode ?: movie) == false) return true
        if ((field == filename || field == leaf) &&
            supplement.containsMatchIn(field.substringAfterLast('/').substringAfterLast('\\'))) return true
        val fileHeight = StreamRanking.mediaFileTags(field, direct = field == leaf).height
        if (fileHeight != null && fileHeight != height) return true
    }
    val reading = measurement as? SourceMeasurement.File ?: return false
    if (reading.type != (if (episode == null) "movie" else "episode")) return true
    val measured = exactShortlistFile() ?: return true
    if (measured.height == height) return false
    // A single-part server row carries a width-aware quality class. A cropped image may
    // have fewer lines, but a provider label alone can never promote a different rung.
    return quality != "${height}p" || measured.height >= height || measured.height in resolutions ||
        measured.height < height * 2 / 3
}

/** Eligibility is the intersection of the current filtered rows and the existing playback policy.
 * A reported cache badge is display text. A torrent needs both this viewer's live route and a file.
 * Declared subtitle URLs and audio tags are never promoted to embedded track evidence. */
internal class SourceShortlistIndex(
    groups: List<StreamGroup>,
    best: StreamSource?,
    prefs: SourcePrefsSnapshot,
    revision: Long,
    tracks: VerifiedTrackFactsStore.Snapshot,
    confirmed: (StreamSource) -> Boolean,
    blocked: (StreamSource) -> Boolean = { false },
    episode: DebridResolver.Episode? = null,
    checkpoint: () -> Unit = {},
) {
    val rows: List<ShortlistRow> = buildList {
        if (best == null || prefs.isKids) return@buildList
        val baseline = StreamRanking.episodeFile(best)
        val measuredFloor = best.exactShortlistFile()?.height ?: 0
        val floor = maxOf(measuredFloor, baseline.height ?: 0,
            StreamRanking.knownResolution(best)?.let { if (it == 4000) 2160 else it } ?: 0)
        val heard = best.playedAudioKey()?.let(tracks::facts)?.audio
            ?.mapNotNull { it.language?.takeIf(languages::contains) }.orEmpty()
        val baselineAudio = heard.ifEmpty { StreamRanking.audioLanguageCodes(best) }
        val requiredAudio = prefs.audioLanguages.firstOrNull { it in baselineAudio }
        for ((groupIndex, group) in groups.withIndex()) for ((index, row) in group.streams.withIndex()) {
            checkpoint()
            if (row.id.isBlank() || row.nativePlaybackToken.isNullOrBlank() || !row.isFeatureCandidate || row.communityJsTransport ||
                blocked(row) || StreamRanking.isNonVideo(row) || !StreamRanking.passesUserFilters(row, prefs)) continue
            val trackKey = row.playedAudioKey()
            var leaf: String? = null
            when {
                row.isMediaServer -> if (!row.pureServer()) continue
                row.sourceInstallation == null || row.vortxProvider != null -> continue
                row.isTorrent -> if (revision < 0 || row.accountConfirmedCacheRevision != revision ||
                    trackKey == null || !confirmed(row)) continue
                else -> leaf = row.shortlistMediaName() ?: continue
            }
            val text = StreamRanking.signature(row)
            if (transferWarning.containsMatchIn(text) || StreamRanking.languageScore(row, text, prefs) < 0 ||
                StreamRanking.chipScoreOffset(text, prefs) < 0) continue
            val badges = StreamRanking.badgeFacts(row, prefs, showSwarm = false)
            val height = badges.height() ?: continue
            val exact = row.exactShortlistFile()
            val release = StreamRanking.episodeFile(row)
            if (height < floor || exact != null && exact.height < measuredFloor ||
                row.tooSmallForTier(height, episode != null, exact) || row.conflicts(height, episode, leaf) ||
                badges.pills.any { it in junk } ||
                baseline.grade != null && (release.grade ?: Int.MIN_VALUE) < baseline.grade) continue
            val played = trackKey?.let(tracks::facts)
            val audio = played?.audio?.mapNotNull { it.language?.takeIf(languages::contains) }?.distinct().orEmpty()
            val subtitles = played?.subtitleLanguages?.filter(languages::contains)?.distinct().orEmpty()
            val availableAudio = audio.ifEmpty { badges.languages }
            if (requiredAudio != null && requiredAudio !in availableAudio ||
                audio.isNotEmpty() && prefs.audioLanguages.isNotEmpty() && audio.none { it in prefs.audioLanguages }) continue
            val sameOrigin = if (best.isMediaServer) best.vortxProvider == row.vortxProvider
                else best.sourceInstallation != null && best.sourceInstallation === row.sourceInstallation
            val sameRelease = sameOrigin && (!best.bingeGroup.isNullOrBlank() && best.bingeGroup == row.bingeGroup ||
                baseline.team != null && baseline.team == release.team)
            val priority = when {
                row === best -> 0
                sameRelease -> 1
                sameOrigin -> 2
                else -> 3
            }
            add(ShortlistRow(row, badges, height, exact, audio, subtitles, groupIndex + 1, index + 1,
                group.sourceInstanceId, priority, sameRelease))
        }
    }

    // Keep the native row preview useful even when this title has only manual choices.
    val preview: SourceRowFacts? = rows.firstOrNull()?.badges ?: groups.asSequence().flatMap { it.streams }
        .firstOrNull { it.isFeatureCandidate && !prefs.isKids }
        ?.let { StreamRanking.badgeFacts(it, prefs, showSwarm = false) }

    val heights = rows.mapTo(mutableSetOf()) { it.height }.sortedDescending()

    /** Keep the best five in stable order. Filtering, edits and sorting reuse the same parsed evidence. */
    fun matches(settings: ShortlistSettings, tier: Int): List<ShortlistRow> {
        val wanted = settings.tiers.getOrNull(tier)?.takeIf { it.valid } ?: return emptyList()
        val first = compareByDescending<ShortlistRow> { it.keepsRelease }
        val comparison = when (settings.order) {
            ShortlistOrder.RANK -> compareBy<ShortlistRow> { it.continuity }
            ShortlistOrder.COST -> first.thenBy { it.file?.gbPerHour ?: Double.MAX_VALUE }.thenBy { it.continuity }
            ShortlistOrder.SIZE -> first.thenBy { it.file?.bytes ?: Long.MAX_VALUE }.thenBy { it.continuity }
        }
        val window = mutableListOf<ShortlistRow>()
        for (row in rows) {
            if (!wanted.accepts(row)) continue
            val before = window.indexOfFirst { comparison.compare(row, it) < 0 }
            if (before >= 0) window.add(before, row) else if (window.size < 5) window.add(row)
            if (window.size > 5) window.removeAt(5)
        }
        return window
    }
}

/** The only bridge from an explicit confirmation to the manual resolver. A replacement
 * publication or ordinary winner requires another review, even when labels compare equal. */
internal class ShortlistPick(
    private val row: ShortlistRow,
    private val best: StreamSource,
    val current: () -> Boolean,
) {
    private var used = false

    fun claim(groups: List<StreamGroup>, winner: StreamSource?): StreamSource? {
        if (used) return null
        used = true
        return row.source.takeIf { winner === best && current() && row.inPublication(groups) }
    }
}
