package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import java.util.IdentityHashMap

/** Video only. A declared decoder and display mode cannot prove playback or audio output. */
internal enum class SourceFit { MATCH, UNKNOWN, NO_DECODER, SIZE_LIMIT, DISPLAY_LIMIT }

internal class SourceVideoSupport(
    private val ranges: Set<SourceRangeFacet>?,
    private val decoder: (SourceCodecFacet, Int) -> SourceFit,
) {
    fun fit(source: StreamSource, facts: SourceQuickFilterFacts = sourceQuickFilterFacts(source)): SourceFit {
        if (!source.isFeatureCandidate || source.externalUrl != null) return SourceFit.UNKNOWN
        val codec = facts.codecs.singleOrNull()?.takeUnless { it == SourceCodecFacet.UNKNOWN } ?: return SourceFit.UNKNOWN
        val range = facts.ranges.singleOrNull() ?: return SourceFit.UNKNOWN
        val height = StreamRanking.knownResolution(source) ?: return SourceFit.UNKNOWN
        val decoded = decoder(codec, if (height == 4000) 2160 else height)
        if (decoded != SourceFit.MATCH) return decoded
        return when {
            range == SourceRangeFacet.SDR -> SourceFit.MATCH
            range == SourceRangeFacet.HDR || range == SourceRangeFacet.UNKNOWN || ranges == null -> SourceFit.UNKNOWN
            range !in ranges -> SourceFit.DISPLAY_LIMIT
            // An HEVC base layer and a DV display do not establish support for the DV profile.
            range == SourceRangeFacet.DOLBY_VISION -> SourceFit.UNKNOWN
            else -> SourceFit.MATCH
        }
    }
}

internal enum class SourceRoute { DIRECT, SERVER, USENET, TORRENT, REPORTED_CACHE, OTHER }
internal enum class SourceWeight { ADDON_ORDER, PREFERRED, AVOID, NORMAL }
internal enum class SourceAudio { LANGUAGE_HINT, OTHER_LANGUAGE, UNKNOWN, NONE }

internal data class SourceAssessment(
    val fit: SourceFit,
    val route: SourceRoute,
    val confirmedCache: Boolean,
    val weight: SourceWeight,
    val audio: SourceAudio,
    val subtitlesListed: Boolean,
)

/** Use the exact ranking factors. Never put a provider field, preference term or locator in a reason. */
internal fun sourceAssessment(
    row: StreamSource, prefs: SourcePrefsSnapshot, device: SourceVideoSupport, revision: Long,
): SourceAssessment {
    val facts = sourceQuickFilterFacts(row, revision)
    val text = StreamRanking.signature(row)
    val adjustment = if (prefs.useAddonOrder) 0 else StreamRanking.chipScoreOffset(text, prefs)
    return SourceAssessment(
        fit = device.fit(row, facts),
        route = when {
            row.isMediaServer -> SourceRoute.SERVER
            row.isUsenet -> SourceRoute.USENET
            row.url != null -> SourceRoute.DIRECT
            row.isTorrent && StreamRanking.isCachedSource(row) -> SourceRoute.REPORTED_CACHE
            row.isTorrent -> SourceRoute.TORRENT
            else -> SourceRoute.OTHER
        },
        confirmedCache = facts.confirmedCached,
        weight = when {
            prefs.useAddonOrder -> SourceWeight.ADDON_ORDER
            adjustment > 0 -> SourceWeight.PREFERRED
            adjustment < 0 -> SourceWeight.AVOID
            else -> SourceWeight.NORMAL
        },
        audio = when {
            prefs.audioLanguages.isEmpty() -> SourceAudio.NONE
            !prefs.useAddonOrder && StreamRanking.languageScore(row, text, prefs) < 0 -> SourceAudio.OTHER_LANGUAGE
            StreamRanking.audioLanguageCodes(row).any { it in prefs.audioLanguages } -> SourceAudio.LANGUAGE_HINT
            else -> SourceAudio.UNKNOWN
        },
        subtitlesListed = row.streamSubtitles.isNotEmpty() || row.externalSubtitles.isNotEmpty() ||
            row.externalSubtitleTracks.isNotEmpty(),
    )
}

/** The map lives only for the current publication. Equal labels and repeated handles are not identities. */
internal class SourceGuideIndex(
    rows: List<StreamSource>, prefs: SourcePrefsSnapshot, device: SourceVideoSupport, revision: Long,
    checkpoint: () -> Unit = {},
) {
    private val entries = IdentityHashMap<StreamSource, SourceAssessment>(rows.size)

    init {
        for (row in rows) {
            checkpoint()
            if (row !in entries) entries[row] = sourceAssessment(row, prefs, device, revision)
        }
    }

    operator fun get(row: StreamSource): SourceAssessment? = entries[row]

    // Keep empty slots so TV focus, jump leases and add-on order retain their original coordinates.
    fun filter(groups: List<StreamGroup>, compatibleOnly: Boolean): List<StreamGroup> =
        if (!compatibleOnly) groups else groups.map { group ->
            group.copy(streams = group.streams.filter { entries[it]?.fit == SourceFit.MATCH })
        }
}

internal fun sourceProviderCount(groups: List<StreamGroup>): Int =
    groups.asSequence().filter { it.streams.isNotEmpty() }.map { it.sourceInstanceId }.distinct().count()
