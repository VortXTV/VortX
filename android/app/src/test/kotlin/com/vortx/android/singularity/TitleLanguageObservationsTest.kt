package com.vortx.android.singularity

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.VerifiedTrackFacts
import com.vortx.android.sources.VerifiedTrackFactsStore
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * What a title's sources say about its languages, before the community and TMDB weigh in. A file this device has
 * played speaks for itself: its verified tracks replace what its release name claims. Read through the batch 2
 * store ([VerifiedTrackFactsStore]) exactly as the detail screens read it.
 */
class TitleLanguageObservationsTest {
    private val hashA = "0123456789abcdef0123456789abcdef01234567"
    private val hashB = "89abcdef0123456789abcdef0123456789abcdef"
    private val nzbMd5 = "0f343b0931126a20f133d67c2b018a3b"

    private class MemoryStorage : VerifiedTrackFactsStore.Storage {
        var value: String? = null
        override fun read(): String? = value
        override fun write(value: String?) { this.value = value }
    }

    private fun store() = VerifiedTrackFactsStore(MemoryStorage(), owner = { "account-a" })

    @Test fun playedAudioDoesNotProveSubtitlesOrAnUnconfirmedIndex() {
        val row = source("English", infoHash = hashA, fileIdx = 0)
        val file = requireNotNull(TitleLanguageObservations.fileKey(row))
        assertNull(TitleLanguageObservations.fileKey(row.copy()))
        val facts = store()
        facts.record(VerifiedTrackFacts.Reading(
            audio = listOf(VerifiedTrackFacts.Reading.Audio("ja", 2, null))), file)
        val claims = listOf(TitleLanguageObservations.SourceClaim(file, listOf("en"), listOf("de")))
        val observed = TitleLanguageObservations.from(claims, facts.snapshot()::facts)
        assertEquals(listOf("ja"), observed.verifiedAudio)
        assertEquals(emptyList<String>(), observed.claimedAudio)
        assertEquals(listOf("de"), observed.claimedSub)
        assertEquals(emptyList<String>(), observed.verifiedSub)
    }

    private fun source(
        title: String,
        addon: String = "Torrentio",
        description: String? = null,
        infoHash: String? = null,
        fileIdx: Int? = null,
        usenetKnownHash: String? = null,
    ) = StreamSource(
        id = "$title#$infoHash#$fileIdx#$usenetKnownHash",
        addon = addon,
        title = title,
        description = description,
        isTorrent = infoHash != null,
        infoHash = infoHash,
        fileIdx = fileIdx,
        usenetKnownHash = usenetKnownHash,
    ).withDeclaredIndex(fileIdx)

    @Test fun `a played file's tracks replace what its name claims`() {
        val facts = store()
        facts.record(
            VerifiedTrackFacts.Reading(
                audio = listOf(VerifiedTrackFacts.Reading.Audio("kor", 6, null)),
                subtitleLanguages = listOf("eng"),
            ),
            requireNotNull(VerifiedTrackFacts.FileKey.torrent(hashA, 0)),
        )
        facts.record(
            VerifiedTrackFacts.Reading(audio = listOf(VerifiedTrackFacts.Reading.Audio("ita", 2, null))),
            requireNotNull(VerifiedTrackFacts.FileKey.nzb(nzbMd5)),
        )
        val snapshot = facts.snapshot()
        val groups = listOf(
            StreamGroup(
                addon = "Torrentio",
                streams = listOf(
                    // Played: the name says English, the file is Korean with English subtitles.
                    source("Movie 2019 1080p English", description = "Movie.2019.English.x264", infoHash = hashA, fileIdx = 0),
                    // A season pack names no exact file, so its name is still only a claim.
                    source("Movie 2019 720p French", infoHash = hashB),
                ),
            ),
            StreamGroup(
                addon = "Usenet",
                streams = listOf(source("Movie 2019 German", addon = "Usenet", usenetKnownHash = nzbMd5)),
            ),
        )

        val observed = TitleLanguageObservations.from(groups) { snapshot.facts(it) }

        assertEquals(listOf("fr"), observed.claimedAudio)
        assertEquals(emptyList<String>(), observed.claimedSub)
        assertEquals(listOf("it", "ko"), observed.verifiedAudio)
        assertEquals(listOf("en"), observed.verifiedSub)
    }

    @Test fun `with nothing played every name is a claim`() {
        val snapshot = store().snapshot()
        val groups = listOf(
            StreamGroup(
                addon = "Torrentio",
                streams = listOf(
                    source("Movie 2019 1080p English", infoHash = hashA, fileIdx = 0),
                    source("Movie 2019 VOSTFR", description = "Movie.2019.Korean.ESubs"),
                ),
            ),
        )

        val observed = TitleLanguageObservations.from(groups) { snapshot.facts(it) }

        assertEquals(listOf("en"), observed.claimedAudio)
        assertEquals(listOf("fr", "ko"), observed.claimedSub)
        assertEquals(emptyList<String>(), observed.verifiedAudio)
        assertEquals(emptyList<String>(), observed.verifiedSub)
    }

    @Test fun `an add-on's own name standing in for a missing stream name is not a claim`() {
        val groups = listOf(
            StreamGroup(addon = "Streams en Español", streams = listOf(source("Streams en Español", addon = "Streams en Español"))),
        )

        val observed = TitleLanguageObservations.from(groups) { null }

        assertEquals(emptyList<String>(), observed.claimedAudio)
    }

    @Test fun `the exact file a source names`() {
        assertEquals("bt:$hashA:3", TitleLanguageObservations.fileKey(source("a", infoHash = hashA.uppercase(), fileIdx = 3))?.rawValue)
        assertEquals("nzb:$nzbMd5", TitleLanguageObservations.fileKey(source("b", usenetKnownHash = nzbMd5))?.rawValue)
        assertNull(TitleLanguageObservations.fileKey(source("c", infoHash = hashA)))
        assertNull(TitleLanguageObservations.fileKey(source("d")))
    }
}
