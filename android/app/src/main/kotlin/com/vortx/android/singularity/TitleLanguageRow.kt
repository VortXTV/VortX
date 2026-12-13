package com.vortx.android.singularity

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope

/**
 * The decisions behind a title page's "Also available in" row, kept out of Compose so they are tested: when the
 * two witnesses are asked, which sources the row reads, what it shows and what it tells the index. The detail pages
 * ([com.vortx.android.ui.components.rememberTitleLanguageChips]) only schedule these calls.
 */
internal object TitleLanguageRow {

    /** Past this many distinct sources a page remembers no more (see [SeenSources]). */
    const val MAX_REMEMBERED_SOURCES = 4_096

    /** What TMDB and the community said about one title, asked once per title. */
    data class Witnesses(val availability: LanguageIndexClient.LanguageAvailability?, val spoken: Set<String>?)

    /** What a page tells the index: the codes its sources' names claim, with the provenance the worker weighs. */
    data class Contribution(val audio: List<String>, val sub: List<String>, val provenance: String)

    /** The row, and what to tell the index about it (null: nothing to tell). */
    data class Outcome(val chips: List<LanguageIndexClient.Chip>, val contribution: Contribution?)

    /**
     * Ask the community index and TMDB together and wait for both, so the row never shows a language and then takes
     * it away. With the feature off ([enabled] false) neither is asked and there is no row (null). A witness that
     * fails is no answer from it, never a crash; leaving the page still cancels both.
     */
    suspend fun witnesses(
        enabled: Boolean,
        readIndex: suspend () -> LanguageIndexClient.LanguageAvailability?,
        readSpoken: suspend () -> Set<String>?,
    ): Witnesses? {
        if (!enabled) return null
        return coroutineScope {
            val availability = async { quietly(readIndex) }
            val spoken = async { quietly(readSpoken) }
            Witnesses(availability.await(), spoken.await())
        }
    }

    /**
     * The row for what the sources say ([observed]) against the [witnesses]: a played file speaks through its
     * verified tracks, which nothing drops, and every other source through its name's claims, which the two
     * witnesses together can overrule ([LanguageIndexClient.verifiedAvailabilityChips]). Only the name claims are
     * told to the index, as name provenance: a played file's tracks are the player's to tell.
     */
    fun outcome(
        observed: TitleLanguageObservations,
        witnesses: Witnesses,
        minSeen: Int,
        limit: Int,
        label: (String) -> String = { LanguageIndexClient.displayLabel(it) },
    ): Outcome {
        val chips = LanguageIndexClient.verifiedAvailabilityChips(
            observedAudio = observed.claimedAudio,
            observedSub = observed.claimedSub,
            availability = witnesses.availability,
            tmdbSpoken = witnesses.spoken,
            minSeen = minSeen,
            limit = limit,
            verifiedAudio = observed.verifiedAudio,
            verifiedSub = observed.verifiedSub,
            label = label,
        )
        val claims = observed.claimedAudio.isNotEmpty() || observed.claimedSub.isNotEmpty()
        val contribution = if (!claims) {
            null
        } else {
            Contribution(observed.claimedAudio, observed.claimedSub, LanguageIndexClient.PROVENANCE_NAME)
        }
        return Outcome(chips, contribution)
    }

    /**
     * Every source one title page has listed, across its episode loads and refreshes, each once. A series row is
     * the show's row (the index key is the show's), so it keeps what earlier episodes' sources said: choosing
     * another episode or refreshing, which empties the list while it reloads, never takes a language away, and the
     * phone page never jumps. Each source is kept as the file it names plus what its name claims
     * ([TitleLanguageObservations.SourceClaim]), so a file played since is still read through its verified tracks.
     * Bounded: past [capacity] distinct sources no new one is remembered, which can leave a rare language out but
     * never takes one away.
     */
    class SeenSources(private val capacity: Int = MAX_REMEMBERED_SOURCES) {
        private val claims = LinkedHashSet<TitleLanguageObservations.SourceClaim>()

        /** Remember [fresh] and return every source remembered so far, oldest first. */
        @Synchronized
        fun add(fresh: Collection<TitleLanguageObservations.SourceClaim>): List<TitleLanguageObservations.SourceClaim> {
            for (claim in fresh) {
                if (claims.size >= capacity) break
                claims += claim
            }
            return claims.toList()
        }
    }

    private suspend fun <T> quietly(block: suspend () -> T?): T? = try {
        block()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    }
}
