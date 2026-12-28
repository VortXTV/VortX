package com.vortx.android.sources

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import java.util.Locale

/** Local list presentation, never a source/ranking preference or a playback capability. */
internal enum class SourceCacheFacet(val label: String) {
    ALL("All"), CONFIRMED("Confirmed cached"), UNKNOWN("Unknown"),
}

internal enum class SourceRangeFacet(val label: String) {
    DOLBY_VISION("Dolby Vision"), HDR10_PLUS("HDR10+"), HDR10("HDR10"), HLG("HLG"),
    HDR("HDR"), SDR("SDR"), UNKNOWN("Unknown"),
}

internal enum class SourceCodecFacet(val label: String) {
    HEVC("HEVC / H.265"), AVC("AVC / H.264"), AV1("AV1"), VP9("VP9"),
    MPEG2("MPEG-2"), UNKNOWN("Unknown"),
}

internal data class SourceQuickFilters(
    val cache: SourceCacheFacet = SourceCacheFacet.ALL,
    val range: SourceRangeFacet? = null,
    val codec: SourceCodecFacet? = null,
    /** The typed source search: a list filter like the chips, so Reset clears it, and never remembered. */
    val search: SourceSearchQuery = SourceSearchQuery.EMPTY,
    val comparison: SourceFileComparison? = null,
) {
    val active: Boolean get() = comparison != null || cache != SourceCacheFacet.ALL || range != null || codec != null || search.isActive

    /** The chips alone, without the search: what Remember filters may keep for the next title. */
    val pills: SourceQuickFilters get() = copy(search = SourceSearchQuery.EMPTY, comparison = null)

    internal fun acceptsCache(confirmedCached: Boolean): Boolean =
        (cache == SourceCacheFacet.ALL ||
            (cache == SourceCacheFacet.CONFIRMED && confirmedCached) ||
            (cache == SourceCacheFacet.UNKNOWN && !confirmedCached))

    internal fun accepts(facts: SourceQuickFilterFacts, confirmedCached: Boolean): Boolean =
        acceptsCache(confirmedCached) &&
            (range == null || range in facts.ranges) &&
            (codec == null || codec in facts.codecs)
}

/** A comparison belongs to this snapshot. Equal IDs and copied sources carry no authority. */
internal class SourceFileComparison(val first: StreamSource, rows: List<StreamSource>) {
    private val members = java.util.IdentityHashMap<StreamSource, Boolean>().apply { rows.forEach { put(it, true) } }
    val count: Int get() = members.size
    operator fun contains(row: StreamSource): Boolean = members.containsKey(row)
}

/** Only compare explicit indexed torrent files from distinct installations. Release
 * text and hints may veto a match, never prove it. No merged stream is produced. */
internal fun sourceFileComparisons(groups: List<StreamGroup>): List<SourceFileComparison> {
    data class Key(val hash: String, val index: Int, val labels: List<String?>, val size: Long?)
    val matches = linkedMapOf<Key, MutableList<Pair<String, StreamSource>>>()
    for (group in groups) {
        if (group.base.isEmpty()) continue
        for (row in group.streams) {
            val index = row.indexedTorrentEvidence ?: continue
            val hash = row.infoHash ?: continue
            if (!row.isTorrent || row.isMediaServer || row.vortxProvider != null || row.communityJsTransport ||
                row.url != null || row.ytId != null || row.externalUrl != null || row.fileIdx != index ||
                row.nzbUrl != null || row.nzbUrls.isNotEmpty() || row.usenetServers.isNotEmpty() ||
                row.usenetKnownHash != null || row.fileMustInclude != null || row.requestHeaders.isNotEmpty() ||
                row.externalSubtitles.isNotEmpty() || row.externalSubtitleTracks.isNotEmpty() || row.notWebReady == true ||
                hash.length != 40 || hash.all { it == '0' } || hash.any { it !in "0123456789abcdefABCDEF" }) continue
            val key = Key(hash.lowercase(Locale.ROOT), index, listOf(row.title, row.description, row.quality,
                row.filename, row.bingeGroup, row.videoHash), row.videoSize)
            matches.getOrPut(key) { mutableListOf() }.add(group.base to row)
        }
    }
    return matches.values.mapNotNull { pairs ->
        val first = pairs.first()
        if (pairs.none { it.first != first.first && it.second !== first.second }) null
        else SourceFileComparison(first.second, pairs.map { it.second })
    }
}

/** Only an open menu holds these rows. Replaced sources can compare equal but
 * no longer belong to the original identity-based comparison. */
internal class SourceComparisonPages(private val groups: List<StreamGroup>) {
    val choices = sourceFileComparisons(groups)
    private val pageSize = 12
    val lastPage = choices.lastIndex.coerceAtLeast(0) / pageSize

    fun indices(page: Int): IntRange {
        if (page !in 0..lastPage) return IntRange.EMPTY
        val start = page * pageSize
        return start until (start + pageSize).coerceAtMost(choices.size)
    }

    fun current(rows: List<StreamGroup>): Boolean = groups === rows ||
        (groups.size == rows.size && groups.indices.all { index ->
            val from = groups[index]
            val to = rows[index]
            from === to || (from.base == to.base && from.addon == to.addon &&
                from.streams.size == to.streams.size && from.streams.indices.all { from.streams[it] === to.streams[it] })
        })
}

internal data class SourceQuickFilterFacts(
    val confirmedCached: Boolean,
    val ranges: Set<SourceRangeFacet>,
    val codecs: Set<SourceCodecFacet>,
)

/**
 * Parse on demand. Each entry belongs to one row of an immutable group, so duplicate provider
 * IDs with different handles and metadata remain distinct. Group slots and order (including newly
 * empty groups) stay intact so TV's existing base/index
 * focus and collapse identities do not shift. No rank, deduplication, preference, fetch or play occurs.
 *
 * [searchFacts] adds the platform's parsed facts to each row's searched words (the screens pass
 * `sourceSearchFacts`: the quality label and tags); the add-on name and release text are always searched.
 */
internal class SourceQuickFilterIndex(
    private val groups: List<StreamGroup>,
    private val searchFacts: (StreamSource) -> List<String> = { emptyList() },
) {
    // The screen serialises workers for one snapshot. Keep completed rows when a new keystroke
    // cancels a pass, without requiring an abandoned query to finish the remaining documents.
    private val entries by lazy { groups.map { arrayOfNulls<SourceQuickFilterFacts>(it.streams.size) } }
    private val documents by lazy { groups.map { arrayOfNulls<SourceSearchDocument>(it.streams.size) } }

    /** A cache acknowledgement can replace just one row. Reuse words, never matches, and only if
     * the same immutable source still occupies the same slot under the same add-on label. */
    internal fun reuseDocuments(previous: SourceQuickFilterIndex, checkpoint: () -> Unit) {
        groups.forEachIndexed { groupIndex, group ->
            val old = previous.groups.getOrNull(groupIndex) ?: return@forEachIndexed
            if (group.addon != old.addon) return@forEachIndexed
            val from = previous.documents[groupIndex]
            val to = documents[groupIndex]
            for (row in 0 until minOf(from.size, to.size)) {
                checkpoint()
                if (group.streams[row] === old.streams[row]) to[row] = from[row]
            }
        }
    }

    fun matchingGroups(
        filters: SourceQuickFilters,
        currentCacheRevision: Long = -1L,
        checkpoint: () -> Unit = {},
    ): List<StreamGroup> {
        if (!filters.active) return groups
        return groups.mapIndexed { index, group ->
            val found = searchMatches(filters.search, index)
            // All and cache-only never parse provider metadata. Format facts are lazy/cached per snapshot.
            val sources = if (filters.range == null && filters.codec == null) {
                group.streams.filterIndexed { row, it ->
                    checkpoint()
                    found(row) && filters.acceptsCache(sourceConfirmedCacheIsCurrent(it, currentCacheRevision))
                }
            } else {
                val formats = entries[index]
                group.streams.filterIndexed { row, source ->
                    checkpoint()
                    if (!found(row)) return@filterIndexed false
                    val facts = formats[row] ?: sourceQuickFilterFacts(source).also { formats[row] = it }
                    filters.accepts(facts, sourceConfirmedCacheIsCurrent(source, currentCacheRevision))
                }
            }
            val shown = filters.comparison?.let { comparison -> sources.filter { it in comparison } } ?: sources
            if (shown.size == group.streams.size) group else group.copy(streams = shown)
        }
    }

    /** Search reads words built once per snapshot, and only once a search is typed. */
    private fun searchMatches(query: SourceSearchQuery, index: Int): (Int) -> Boolean {
        if (!query.isActive) return { true }
        val group = groups[index]
        val rows = documents[index]
        return { row ->
            val source = group.streams[row]
            val document = rows[row] ?: sourceSearchDocument(group.addon, source, searchFacts(source)).also { rows[row] = it }
            query.matches(document)
        }
    }
}

/** Actual cache-check observations only; Unknown means NOT CONFIRMED, not known-uncached. */
internal fun markAccountConfirmedCache(
    groups: List<StreamGroup>,
    hashes: Set<String>,
    credentialEventRevision: Long,
): List<StreamGroup> {
    var changed = false
    val confirmed = groups.map { group ->
        var groupChanged = false
        val sources = group.streams.map { source ->
            val hash = source.infoHash?.trim()?.lowercase(Locale.ROOT)
            val proof = credentialEventRevision.takeIf {
                it >= 0 && !source.isUsenet && !source.isMediaServer && !source.isYouTubeTrailer &&
                    !hash.isNullOrEmpty() && hash in hashes
            }
            if (source.accountConfirmedCacheRevision != proof) {
                changed = true
                groupChanged = true
                source.copy(accountConfirmedCacheRevision = proof)
            } else source
        }
        if (groupChanged) group.copy(streams = sources) else group
    }
    return if (changed) confirmed else groups
}

/** These are provider-REPORTED facets. Neither a filename nor a tag verifies decoded/output media. */
internal fun sourceQuickFilterFacts(source: StreamSource, currentCacheRevision: Long = -1L): SourceQuickFilterFacts {
    val text = sourceFacetText(source)
    val ranges = linkedSetOf<SourceRangeFacet>()
    if (reported(text, "dolby[ ._-]?vision|dovi|dv(?:hdr)?|bl[+]?rpu")) ranges += SourceRangeFacet.DOLBY_VISION
    if (reported(text, "hdr[ ._-]?10(?:[+]|plus|p)")) ranges += SourceRangeFacet.HDR10_PLUS
    if (reported(text, "hdr[ ._-]?10(?![+]|plus)")) ranges += SourceRangeFacet.HDR10
    if (reported(text, "hlg")) ranges += SourceRangeFacet.HLG
    if (reported(text, "hdr(?![ ._-]?10)")) ranges += SourceRangeFacet.HDR
    if (reported(text, "sdr")) ranges += SourceRangeFacet.SDR
    if (ranges.isEmpty()) ranges += SourceRangeFacet.UNKNOWN

    val codecs = linkedSetOf<SourceCodecFacet>()
    if (reported(text, "hevc|[xh][ ._-]?265")) codecs += SourceCodecFacet.HEVC
    if (reported(text, "avc|[xh][ ._-]?264")) codecs += SourceCodecFacet.AVC
    if (reported(text, "av[ ._-]?1")) codecs += SourceCodecFacet.AV1
    if (reported(text, "vp[ ._-]?9")) codecs += SourceCodecFacet.VP9
    if (reported(text, "mpeg[ ._-]?2")) codecs += SourceCodecFacet.MPEG2
    if (codecs.isEmpty()) codecs += SourceCodecFacet.UNKNOWN
    return SourceQuickFilterFacts(sourceConfirmedCacheIsCurrent(source, currentCacheRevision), ranges, codecs)
}

private fun sourceConfirmedCacheIsCurrent(source: StreamSource, currentRevision: Long): Boolean =
    currentRevision >= 0 && source.accountConfirmedCacheRevision == currentRevision &&
        !source.isUsenet && !source.isMediaServer && !source.isYouTubeTrailer && !source.infoHash.isNullOrBlank()

// Fixed bounded input and precompiled, simple token patterns; no URL/header/credential or id parsing.
private fun sourceFacetText(source: StreamSource): String {
    val text = buildString {
        for (field in listOf(source.title, source.description, source.quality, source.filename)) {
            if (length >= SOURCE_FACET_TEXT_LIMIT) break
            if (field != null) {
                append(field.take((SOURCE_FACET_TEXT_LIMIT - length - 1).coerceAtLeast(0)))
                append(' ')
            }
        }
    }.lowercase(Locale.ROOT).replace("\uFE0F", "")
    var cleaned = text
    repeat(4) { cleaned = SOURCE_FACET_TEMPLATE.replace(cleaned, " ") }
    return cleaned
}

private val SOURCE_FACET_TOKENS = listOf(
    "dolby[ ._-]?vision|dovi|dv(?:hdr)?|bl[+]?rpu", "hdr[ ._-]?10(?:[+]|plus|p)",
    "hdr[ ._-]?10(?![+]|plus)", "hlg", "hdr(?![ ._-]?10)", "sdr", "hevc|[xh][ ._-]?265",
    "avc|[xh][ ._-]?264", "av[ ._-]?1", "vp[ ._-]?9", "mpeg[ ._-]?2",
).associateWith { Regex("(?<![a-z0-9])(?:$it)(?![a-z0-9])") }
private val SOURCE_FACET_NEGATION = Regex("(?:^|[^a-z0-9])(?:no|not|without|non)[ ._-]*$")
private val SOURCE_FACET_TEMPLATE = Regex("\\{[^{}]*\\}")
private const val SOURCE_FACET_TEXT_LIMIT = 16_384

private fun reported(text: String, pattern: String): Boolean =
    requireNotNull(SOURCE_FACET_TOKENS[pattern]).findAll(text).any { match ->
        !SOURCE_FACET_NEGATION.containsMatchIn(text.substring((match.range.first - 24).coerceAtLeast(0), match.range.first))
    }
