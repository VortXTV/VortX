package com.vortx.android.singularity

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.VerifiedTrackFacts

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

    companion object {
        val NONE = TitleLanguageObservations(emptyList(), emptyList(), emptyList(), emptyList())

        /**
         * Read every listed source: the facts of a played file when [facts] knows it, otherwise the claims in its
         * name and description. [facts] is a lookup into one store snapshot, so a whole page reads one view.
         */
        fun from(
            groups: List<StreamGroup>,
            facts: (VerifiedTrackFacts.FileKey) -> VerifiedTrackFacts?,
        ): TitleLanguageObservations {
            val names = ArrayList<String>()
            val heardAudio = sortedSetOf<String>()
            val heardSubs = sortedSetOf<String>()
            for (group in groups) {
                for (source in group.streams) {
                    val verified = fileKey(source)?.let(facts)
                    if (verified != null) {
                        verified.audioLanguages.mapNotNullTo(heardAudio, LanguageIndexClient::foldLanguage)
                        verified.subtitleLanguages.mapNotNullTo(heardSubs, LanguageIndexClient::foldLanguage)
                    } else {
                        names += claimTexts(source)
                    }
                }
            }
            val claims = LanguageIndexClient.audioSubCodes(names)
            return TitleLanguageObservations(
                claimedAudio = claims.audio.mapNotNull(LanguageIndexClient::foldLanguage).distinct().sorted(),
                claimedSub = claims.sub.mapNotNull(LanguageIndexClient::foldLanguage).distinct().sorted(),
                verifiedAudio = heardAudio.toList(),
                verifiedSub = heardSubs.toList(),
            )
        }

        /**
         * The exact file a source names, in the store's key form: a torrent with its file index, or an NZB by the
         * md5 its add-on names. A torrent without a file index (a season pack) names no single file.
         */
        fun fileKey(source: StreamSource): VerifiedTrackFacts.FileKey? {
            source.infoHash?.takeIf { it.isNotBlank() }?.let { hash ->
                return VerifiedTrackFacts.FileKey.torrent(hash, source.fileIdx)
            }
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
