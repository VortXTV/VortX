package com.vortx.android.singularity

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.VerifiedTrackFacts
import com.vortx.android.sources.playedAudioKey

/**
 * What a title's sources say about its languages, before the community and TMDB weigh in.
 *
 * A source's name is a CLAIM ("English", "VOSTFR", "Korean ESubs"), split into audio and subtitle claims exactly as
 * Apple's `audioSubCodes(fromNames:)` splits it. A source whose exact file this device has played is a FACT: its
 * verified tracks ([VerifiedTrackFacts], the batch 2 store) replace what its name claims, so a release named
 * "English" that played with Korean audio adds Korean, not English. Verified wins over claimed.
 *
 * All codes are folded ([LanguageIndexClient.foldLanguage]), sorted, each once.
 */
internal data class TitleLanguageObservations(
    val claimedAudio: List<String>,
    val claimedSub: List<String>,
    val verifiedAudio: List<String>,
    val verifiedSub: List<String>,
) {
    /** Whether the sources say anything at all. */
    val isEmpty: Boolean
        get() = claimedAudio.isEmpty() && claimedSub.isEmpty() && verifiedAudio.isEmpty() && verifiedSub.isEmpty()

    /**
     * One listed source as the title row remembers it: the exact file it names, if any, and the folded codes its
     * name and description claim. Small and comparable, so a page can keep every source it has listed and still
     * read a file played later through its verified tracks.
     */
    data class SourceClaim(val fileKey: VerifiedTrackFacts.FileKey?, val audio: List<String>, val sub: List<String>)

    companion object {
        val NONE = TitleLanguageObservations(emptyList(), emptyList(), emptyList(), emptyList())

        /**
         * Read every listed source: the facts of a played file when [facts] knows it, otherwise the claims in its
         * name and description. [facts] is a lookup into one store snapshot, so a whole page reads one view.
         */
        fun from(
            groups: List<StreamGroup>,
            facts: (VerifiedTrackFacts.FileKey) -> VerifiedTrackFacts?,
        ): TitleLanguageObservations = from(claims(groups), facts)

        /** [from] for sources already reduced to their [SourceClaim]s. */
        fun from(
            claims: Collection<SourceClaim>,
            facts: (VerifiedTrackFacts.FileKey) -> VerifiedTrackFacts?,
        ): TitleLanguageObservations {
            val claimedAudio = sortedSetOf<String>()
            val claimedSub = sortedSetOf<String>()
            val heardAudio = sortedSetOf<String>()
            val heardSubs = sortedSetOf<String>()
            for (claim in claims) {
                val verified = claim.fileKey?.let(facts)
                if (verified != null) {
                    verified.audioLanguages.mapNotNullTo(heardAudio, LanguageIndexClient::foldLanguage)
                    verified.subtitleLanguages.mapNotNullTo(heardSubs, LanguageIndexClient::foldLanguage)
                    // Hearing one audio track says nothing about the file's subtitle inventory.
                    if (verified.subtitleLanguages.isEmpty()) claimedSub += claim.sub
                } else {
                    claimedAudio += claim.audio
                    claimedSub += claim.sub
                }
            }
            return TitleLanguageObservations(
                claimedAudio = claimedAudio.toList(),
                claimedSub = claimedSub.toList(),
                verifiedAudio = heardAudio.toList(),
                verifiedSub = heardSubs.toList(),
            )
        }

        /**
         * Each listed source as a [SourceClaim], each distinct one once. A source that names no exact file and
         * claims nothing says nothing, now or later, so it is left out.
         */
        fun claims(groups: List<StreamGroup>): List<SourceClaim> {
            val out = LinkedHashSet<SourceClaim>()
            for (group in groups) {
                for (source in group.streams) {
                    val codes = LanguageIndexClient.audioSubCodes(claimTexts(source))
                    val claim = SourceClaim(fileKey(source), folded(codes.audio), folded(codes.sub))
                    if (claim.fileKey != null || claim.audio.isNotEmpty() || claim.sub.isNotEmpty()) out += claim
                }
            }
            return out.toList()
        }

        private fun folded(codes: List<String>): List<String> =
            codes.mapNotNull(LanguageIndexClient::foldLanguage).distinct().sorted()

        /**
         * The exact file a source names, in the store's key form: a torrent with its file index, or an NZB by the
         * md5 its add-on names. A torrent without a file index (a season pack) names no single file.
         */
        fun fileKey(source: StreamSource): VerifiedTrackFacts.FileKey? {
            if (!source.infoHash.isNullOrBlank()) return source.playedAudioKey()
            return source.usenetKnownHash?.takeIf { it.isNotBlank() }?.let(VerifiedTrackFacts.FileKey::nzb)
        }

        /**
         * The texts that describe the file: the stream's name and its description. When the add-on gave no name
         * and no description the row falls back to the add-on's own label, which describes the add-on, not the
         * file, so it claims nothing.
         */
        private fun claimTexts(source: StreamSource): List<String> = buildList {
            if (source.title.isNotBlank() && source.title != source.addon) add(source.title)
            source.description?.takeIf { it.isNotBlank() && it != source.title }?.let(::add)
        }
    }
}
