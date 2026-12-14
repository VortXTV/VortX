package com.vortx.android.engine

import com.vortx.android.model.TrackPreferences
import com.vortx.android.model.StreamSource
import java.util.Locale

/**
 * What one source row shows besides the add-on's own text, read once from [StreamRanking.flavorTags]: the
 * quality pill, the range and audio pills (or a plain junk word), and the quiet facts line. Display only;
 * ranking, sort and the filters never read it. The shared fixture `test/fixtures/source-row-facts-v1.json`
 * pins the same values on every platform.
 */
data class SourceRowFacts(
    /** The quality pill ("4K", "1080p"), or null when the quality is unknown: no pill, never a guess. */
    val quality: String?,
    /** Up to two range pills (DV, then HDR10+ or HDR10 or HDR), then the junk word or the audio pill. */
    val pills: List<String>,
    /** Source class, codec, Direct, size, seeders (torrents only) and advertised audio language codes. */
    val facts: List<String>,
    /** [facts] without size and seeders, which the Android TV meta line already carries. */
    val tvTail: List<String>,
    /** The row draws its cached pill: an instant source that is not the viewer's own media server. */
    val showsCached: Boolean,
    /** Advertised audio language codes, the viewer's language first, then the rest in order. */
    val languages: List<String> = emptyList(),
    /** The same readings used in [facts], also shown separately on TV. */
    val size: String? = null,
    val seeders: Int? = null,
) {
    val factsLine: String get() = facts.joinToString(SEPARATOR)
    val tvTailLine: String get() = tvTail.joinToString(SEPARATOR)

    companion object {
        private val TORRENT_HASH = Regex("[a-fA-F0-9]{40}")

        /** Display only. A past cache hit is a reason to withhold a swarm count, never evidence
         * to mark a source cached or to change a ranking or playback decision. */
        internal fun rawSwarm(source: StreamSource): Boolean = source.isTorrent &&
            source.url == null && source.ytId == null && source.externalUrl == null &&
            source.nzbUrl == null && source.nzbUrls.isEmpty() && source.usenetServers.isEmpty() &&
            source.usenetKnownHash == null && source.fileMustInclude == null &&
            !source.isMediaServer && source.vortxProvider == null && source.accountConfirmedCacheRevision == null &&
            TORRENT_HASH.matches(source.infoHash.orEmpty())

        /** The facts separator every platform draws (a middle dot with spaces, not a dash). */
        const val SEPARATOR = " · "

        private val CLASSES = setOf("Remux", "BluRay", "WEB")
        private val RANGES = listOf("HDR10+", "HDR10", "HDR")
        private val AUDIO_FORMATS = setOf("Atmos", "TrueHD", "DTS-HD MA", "DTS-HD", "DTS", "DD+", "DD", "AAC")
        private val CHANNELS = listOf("7.1", "5.1")
        private val CODECS = setOf("HEVC", "AV1", "H.264")
        private const val DIRECT = "Direct"
        private const val CACHED = "Cached"

        /** The junk classes [StreamRanking.flavorTags] emits, in the plain words a row draws. */
        private val JUNK_WORDS = mapOf(
            "CAM" to "CAM", "TS" to "TELESYNC", "TC" to "TELECINE", "SCR" to "SCREENER",
            "Workprint" to "WORKPRINT", "R5" to "R5", "Upscaled" to "UPSCALED",
        )

        /** How a screen reader should say a pill; anything not listed is read as drawn. */
        private val SPOKEN_WORDS = mapOf(
            "DV" to "Dolby Vision", "HDR10+" to "HDR10 plus", "ATMOS" to "Dolby Atmos", "TRUEHD" to "Dolby TrueHD",
            "DTS-HD MA" to "DTS-HD Master Audio", "DD+" to "Dolby Digital Plus", "DD" to "Dolby Digital",
            "CAM" to "Cam recording", "TELESYNC" to "Telesync", "TELECINE" to "Telecine", "SCREENER" to "Screener",
            "WORKPRINT" to "Workprint", "UPSCALED" to "Upscaled",
        )
        private val SPOKEN_SIZE = Regex("""^([0-9]+(?:\.[0-9]+)?) ?(GB|MB)$""")

        /** Builds a row's facts from one [StreamRanking.flavorTags] reading and the row's other readings. */
        internal fun from(
            tags: List<String>,
            qualityLabel: String,
            size: String?,
            seeders: Int?,
            languageCodes: List<String>,
            viewerLanguages: List<String>,
        ): SourceRowFacts {
            val sourceClass = tags.firstOrNull { it in CLASSES }
            val codec = tags.firstOrNull { it in CODECS }
            val direct = DIRECT.takeIf { it in tags }
            val ranges = listOfNotNull("DV".takeIf { it in tags }, tags.firstOrNull { it in RANGES })
            val junk = tags.firstNotNullOfOrNull { JUNK_WORDS[it] }
            val audio = tags.firstOrNull { it in AUDIO_FORMATS }?.let { format ->
                listOfNotNull(format.uppercase(Locale.ROOT), tags.firstOrNull { it in CHANNELS }).joinToString(" ")
            }
            val languages = viewerFirst(languageCodes, viewerLanguages)
            val codes = languages.takeIf { it.isNotEmpty() }?.joinToString(" ") { it.uppercase(Locale.ROOT) }
            return SourceRowFacts(
                quality = qualityLabel.takeIf { it != "Other" },
                pills = ranges + listOfNotNull(junk ?: audio),
                facts = listOfNotNull(sourceClass, codec, direct, size, seeders?.let(::seedersText), codes),
                tvTail = listOfNotNull(sourceClass, codec, direct, codes),
                showsCached = CACHED in tags,
                languages = languages,
                size = size,
                seeders = seeders,
            )
        }

        /** "1 seeder", "1,402 seeders": en-US grouping on every device so all platforms print the same text. */
        fun seedersText(count: Int): String =
            String.format(Locale.US, "%,d", count) + if (count == 1) " seeder" else " seeders"

        /** The quality, pills and facts with formats and sizes spelled out, for a screen reader. */
        fun spoken(facts: SourceRowFacts): String {
            val codes = facts.languages.takeIf { it.isNotEmpty() }?.joinToString(" ") { it.uppercase(Locale.ROOT) }
            val names = TrackPreferences.commonLanguages.toMap()
            val parts = listOfNotNull(facts.quality) +
                facts.pills.map(::spokenPill) +
                facts.facts.filter { it != codes }.map(::spokenFact) +
                facts.languages.map { names[it] ?: it.uppercase(Locale.ROOT) }
            return parts.joinToString(", ")
        }

        private fun spokenPill(pill: String): String {
            SPOKEN_WORDS[pill]?.let { return it }
            val channel = CHANNELS.firstOrNull { pill.endsWith(" $it") } ?: return pill
            val format = pill.removeSuffix(" $channel")
            return "${SPOKEN_WORDS[format] ?: format} $channel"
        }

        private fun spokenFact(fact: String): String {
            val match = SPOKEN_SIZE.matchEntire(fact) ?: return fact
            val unit = if (match.groupValues[2] == "GB") "gigabytes" else "megabytes"
            return "${match.groupValues[1]} $unit"
        }

        /** The viewer's audio languages first, in the viewer's order, then the rest as given (sorted). */
        private fun viewerFirst(codes: List<String>, viewer: List<String>): List<String> {
            val lead = viewer.map { it.trim().lowercase(Locale.ROOT) }.distinct().filter { it in codes }
            return lead + codes.filter { it !in lead }
        }
    }
}
