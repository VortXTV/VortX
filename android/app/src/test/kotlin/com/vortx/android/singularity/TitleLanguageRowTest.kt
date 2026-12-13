package com.vortx.android.singularity

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.VerifiedTrackFacts
import com.vortx.android.sources.VerifiedTrackFactsStore
import java.util.Locale
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * The decisions behind a title page's "Also available in" row, as both detail pages make them: when the two
 * witnesses are asked, what the row shows, what the page tells the index, and which sources the row keeps reading
 * while an episode's list reloads. Fakes and fixtures only; nothing leaves the test.
 */
class TitleLanguageRowTest {
    private val english: (String) -> String = { LanguageIndexClient.displayLabel(it, Locale.ENGLISH) }
    private val hash = "0123456789abcdef0123456789abcdef01234567"

    private class MemoryStorage : VerifiedTrackFactsStore.Storage {
        var value: String? = null
        override fun read(): String? = value
        override fun write(value: String?) { this.value = value }
    }

    private fun source(title: String, infoHash: String? = null, fileIdx: Int? = null) = StreamSource(
        id = "$title#$infoHash#$fileIdx",
        addon = "Torrentio",
        title = title,
        isTorrent = infoHash != null,
        infoHash = infoHash,
        fileIdx = fileIdx,
    ).withDeclaredIndex(fileIdx)

    private fun listing(vararg sources: StreamSource) = listOf(StreamGroup(addon = "Torrentio", streams = sources.toList()))

    // ---------------------------------------------------------------- witnesses

    @Test fun `with the feature off neither witness is asked`() = runTest {
        var asked = 0
        val witnesses = TitleLanguageRow.witnesses(
            enabled = false,
            readIndex = { asked += 1; null },
            readSpoken = { asked += 1; null },
        )
        assertNull("no row at all", witnesses)
        assertEquals("neither the index nor TMDB is asked", 0, asked)
    }

    @Test fun `with the feature on both witnesses are asked, and one that fails is only no answer`() = runTest {
        val seen = LanguageIndexClient.LanguageAvailability(mapOf("ko" to 4), emptyMap(), 4)
        assertEquals(
            TitleLanguageRow.Witnesses(seen, setOf("ko")),
            TitleLanguageRow.witnesses(enabled = true, readIndex = { seen }, readSpoken = { setOf("ko") }),
        )
        assertEquals(
            TitleLanguageRow.Witnesses(null, setOf("ko")),
            TitleLanguageRow.witnesses(enabled = true, readIndex = { error("index down") }, readSpoken = { setOf("ko") }),
        )
    }

    // ---------------------------------------------------------------- the row and the contribution

    private val mixed = TitleLanguageObservations(
        claimedAudio = listOf("en"),
        claimedSub = listOf("de"),
        verifiedAudio = listOf("ja"),
        verifiedSub = listOf("fr"),
    )

    /** TMDB and the community both say Korean only. */
    private val koreanOnly = TitleLanguageRow.Witnesses(
        availability = LanguageIndexClient.LanguageAvailability(mapOf("ko" to 5), emptyMap(), 5),
        spoken = setOf("ko"),
    )

    @Test fun `played files speak through their tracks, other sources through their names`() {
        val outcome = TitleLanguageRow.outcome(mixed, koreanOnly, minSeen = 1, limit = 8, label = english)

        // English is only a name's audio claim, and both witnesses rule it out. Japanese was heard in a played
        // file, so it stays though neither witness lists it. Subtitles, claimed or heard, are never dropped.
        assertEquals(listOf("KO", "FR", "DE", "JA"), outcome.chips.map { it.code })
        assertEquals(listOf("Korean", "French", "German", "Japanese"), outcome.chips.map { it.label })
    }

    @Test fun `the page tells the index only what names claim, as name provenance`() {
        val outcome = TitleLanguageRow.outcome(mixed, koreanOnly, minSeen = 1, limit = 8, label = english)
        assertEquals(
            TitleLanguageRow.Contribution(audio = listOf("en"), sub = listOf("de"), provenance = "name"),
            outcome.contribution,
        )

        val onlyPlayed = TitleLanguageObservations(emptyList(), emptyList(), listOf("ja"), listOf("fr"))
        assertNull(
            "a played file's tracks are the player's to tell",
            TitleLanguageRow.outcome(onlyPlayed, koreanOnly, minSeen = 1, limit = 8, label = english).contribution,
        )
    }

    // ---------------------------------------------------------------- the sources the row keeps reading

    @Test fun `a reload keeps every language the title's sources have named`() {
        val seen = TitleLanguageRow.SeenSources()
        val firstEpisode = listing(source("Show S01E01 1080p Korean"), source("Show S01E01 720p English"))
        val first = TitleLanguageObservations.from(seen.add(TitleLanguageObservations.claims(firstEpisode))) { null }
        assertEquals(listOf("en", "ko"), first.claimedAudio)

        // Choosing the next episode, or refreshing, empties the list while it reloads: the row stays as it was.
        val reloading = TitleLanguageObservations.from(seen.add(TitleLanguageObservations.claims(emptyList()))) { null }
        assertEquals(first, reloading)

        // The next episode lists English only; Korean, named for the show a moment ago, stays.
        val nextEpisode = listing(source("Show S01E02 1080p English"))
        val next = TitleLanguageObservations.from(seen.add(TitleLanguageObservations.claims(nextEpisode))) { null }
        assertEquals(listOf("en", "ko"), next.claimedAudio)
    }

    @Test fun `a file played since an earlier load speaks through its tracks`() {
        val seen = TitleLanguageRow.SeenSources()
        seen.add(TitleLanguageObservations.claims(listing(source("Show S01E01 1080p English", infoHash = hash, fileIdx = 0))))
        val facts = VerifiedTrackFactsStore(MemoryStorage(), owner = { "account-a" })
        facts.record(
            VerifiedTrackFacts.Reading(audio = listOf(VerifiedTrackFacts.Reading.Audio("kor", 2, null))),
            requireNotNull(VerifiedTrackFacts.FileKey.torrent(hash, 0)),
        )
        val snapshot = facts.snapshot()

        // The list is reloading when the viewer comes back from the player.
        val observed = TitleLanguageObservations.from(seen.add(emptyList())) { snapshot.facts(it) }

        assertEquals(emptyList<String>(), observed.claimedAudio)
        assertEquals(listOf("ko"), observed.verifiedAudio)
    }

    @Test fun `past its capacity the memory keeps what it has`() {
        val seen = TitleLanguageRow.SeenSources(capacity = 2)
        val claims = TitleLanguageObservations.claims(
            listing(source("A English"), source("B Korean"), source("C French")),
        )
        assertEquals(3, claims.size)

        assertEquals(claims.take(2), seen.add(claims))
        assertEquals("nothing remembered is ever let go", claims.take(2), seen.add(claims.reversed()))
    }

    @Test fun `a source that names no file and claims nothing is not kept`() {
        val claims = TitleLanguageObservations.claims(
            listing(source("Show 1080p WEB"), source("Show 1080p English"), source("Show 1080p English")),
        )
        assertEquals(listOf(TitleLanguageObservations.SourceClaim(null, listOf("en"), emptyList())), claims)
    }
}
