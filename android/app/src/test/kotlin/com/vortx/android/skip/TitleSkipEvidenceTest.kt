package com.vortx.android.skip

import com.vortx.android.skip.SegmentCandidate.Source
import com.vortx.android.skip.SkipSegment.Kind
import java.io.File
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class TitleSkipEvidenceTest {
    private val strict = TitleSkipChoices(intro = SegmentChoice(SkipMode.AUTO), requireAgreement = true)
    private val chapter = SegmentCandidate(Kind.INTRO, 10.0, 60.0, Source.CHAPTER, .8)
    private val direct = SegmentCandidate(Kind.INTRO, 12.0, 58.0, Source.CROWD_API, .9, true, true)

    @Test fun bothEdgesMustAgreeAcrossDistinctSameCutEvidence() {
        for (markers in listOf(listOf(chapter, direct), listOf(direct, chapter, direct))) {
            val result = strict.plan(markers, 300.0)
            val span = result.timeline.segments.single()
            assertEquals(CueEvidence.AGREED, result.evidence[span])
            assertEquals(5.0, span.automaticDelaySeconds(0), 0.0)
        }
        for (other in listOf(direct.copy(start = 12.001), direct.copy(end = 57.999),
            direct.copy(start = 74.0, end = 104.0), direct.copy(kind = Kind.RECAP))) {
            for (settings in listOf(strict, TitleSkipChoices())) {
                val result = settings.plan(listOf(chapter, other, direct), 300.0)
                assertTrue(result.timeline.segments.all { it.automaticDelaySeconds(12) == 0.0 })
                assertTrue(CueEvidence.CONFLICT in result.evidence.values)
            }
        }
    }

    @Test fun manualServerDuplicateUnverifiedAndOutOfBoundsSpansCannotCreateAgreement() {
        for (markers in listOf(listOf(direct, direct), listOf(chapter, chapter), listOf(chapter, direct.copy(identityMatched = false)),
            listOf(chapter, direct.copy(releaseMatched = false)), listOf(chapter, direct.copy(source = Source.SERVER)),
            listOf(chapter, direct.copy(confidence = .0)), listOf(chapter, direct.copy(confidence = 1.1)),
            listOf(chapter, direct.copy(start = Double.NaN)), listOf(chapter, direct.copy(end = Double.POSITIVE_INFINITY)),
            listOf(chapter.copy(start = 0.0), direct.copy(start = -0.1)), listOf(direct.copy(releaseMatched = false)))) {
            val result = strict.plan(markers, 300.0)
            assertTrue(result.timeline.segments.isNotEmpty())
            assertTrue(result.timeline.segments.all { it.automaticDelaySeconds(12) == 0.0 })
            assertFalse(CueEvidence.AGREED in result.evidence.values)
        }
        assertTrue(strict.plan(listOf(chapter, direct), 300.0, waiting = true).timeline.segments.all {
            it.automaticDelaySeconds(5) == 0.0
        })
    }

    @Test fun aBoundedPositiveEstimateCanVetoButCannotConfirmAClock() {
        val estimate = direct.copy(end = 68.0, releaseMatched = false, identityMatched = false)
        val result = TitleSkipChoices().plan(listOf(chapter, direct, estimate), 300.0)
        assertEquals(CueEvidence.CONFLICT, result.evidence.values.single())
        assertEquals(0.0, result.timeline.segments.single().automaticDelaySeconds(5), 0.0)
        val same = strict.plan(listOf(chapter, estimate.copy(end = 60.0)), 300.0)
        assertEquals(CueEvidence.SINGLE, same.evidence.values.single())
        assertEquals(0.0, same.timeline.segments.single().automaticDelaySeconds(5), 0.0)
        val zero = strict.plan(listOf(chapter, direct, estimate.copy(confidence = 0.0)), 300.0)
        assertEquals(CueEvidence.AGREED, zero.evidence.values.single())
    }

    @Test fun unknownEdgesAndLengthEstimatesDoNotConfirmOrContradictASegment() {
        val inferred = SkipTimestampService.candidatesFrom(listOf(
            StoredSpan("intro", null, 68_000), StoredSpan("intro", 12_000, null)), 300.0)
        assertTrue(inferred.all { !it.boundedTiming })
        val supported = strict.plan(inferred + chapter + direct, 300.0)
        assertEquals(CueEvidence.AGREED, supported.evidence.values.single())
        val estimate = """{"imdb_id":"tt1234567","season":1,"episode":3,"intro_length_estimate_ms":21000,"segments":{}}"""
        assertTrue(SkipTimestampService.parseSkipDB(estimate, "tt1234567", 1, 3)!!.first.isEmpty())
        val otherCut = estimate.replace("{}", """{"intro":{"start_ms":15000,"end_ms":78000,"match":"out-of-range"}}""")
        assertTrue(SkipTimestampService.parseSkipDB(otherCut, "tt1234567", 1, 3)!!.first.isEmpty())
    }

    @Test fun aRejectedClockCannotBorrowConfidenceFromAnOverlappingChapter() {
        val invalid = direct.copy(end = 75.0, confidence = 1.1)
        val plan = TitleSkipChoices().plan(listOf(chapter, invalid), 300.0)
        val marker = plan.timeline.segments.single()
        assertEquals(0.0, marker.automaticDelaySeconds(5), 0.0)
        assertNull(SkipSegments.activeAt(plan.timeline.segments, 80_000))
    }

    @Test fun clippedTailsCannotManufactureAgreementAndUnrelatedStoryBoundariesArePreserved() {
        val credits = chapter.copy(kind = Kind.CREDITS, start = 250.0, end = 290.0)
        val directCredits = direct.copy(kind = Kind.CREDITS, start = 250.0, end = 299.0)
        val story = SegmentCandidate.story(270.0, 288.0, Source.CHAPTER)
        val result = strict.plan(listOf(credits, directCredits, story), 300.0)
        val marker = result.timeline.segments.single()
        assertEquals(CueEvidence.CONFLICT, result.evidence[marker])
        assertEquals(270.0, marker.end, 0.0)
        assertTrue(result.timeline.holdsAdvance(274_000))
        assertEquals(0.0, marker.automaticDelaySeconds(5), 0.0)
    }

    @Test fun anExactFilmReplyCannotConfirmAnEpisodeOrViceVersa() {
        val movie = """{"imdb_id":"tt1234567","segments":{"intro":{"start_ms":10000,"end_ms":58000,"match":"exact"}}}"""
        val show = movie.replace("\"segments\"", "\"season\":1,\"episode\":3,\"segments\"")
        assertTrue(SkipTimestampService.parseSkipDB(movie, "tt1234567", null, null)!!.first.single().identityMatched)
        assertFalse(SkipTimestampService.parseSkipDB(movie, "tt1234567", 1, 3)!!.first.single().identityMatched)
        assertNull(SkipTimestampService.parseSkipDB(show, "tt1234567", null, null))
        assertNull(SkipTimestampService.parseSkipDB(show, "tt1234567", 2, 3))
    }

    @Test fun onlyAnExplicitlyConfirmedResponseCanCorroborateAnEpisodeEvenAfterACacheRoundTrip() = runBlocking {
        val body = """{"imdb_id":"tt1234567","season":1,"episode":3,"segments":{"intro":{"start_ms":12000,"end_ms":58000,"match":"exact"}}}"""
        fun decoded(raw: String) = SkipTimestampService.parseSkipDB(raw, "tt1234567", 1, 3)?.first?.single()
        val verified = checkNotNull(decoded(body))
        assertTrue(verified.identityMatched)
        assertFalse(checkNotNull(decoded(body.replace("\"season\":1,\"episode\":3,", ""))).identityMatched)
        assertFalse(checkNotNull(decoded(body.replace("\"imdb_id\":\"tt1234567\",", ""))).identityMatched)
        assertNull(decoded(body.replace("\"episode\":3", "\"episode\":4")))
        assertNull(decoded(body.replace("tt1234567", "tt7654321")))
        val dir = java.nio.file.Files.createTempDirectory("title-cues").toFile()
        try {
            val file = File(dir, "cues")
            val key = "skipdb:v3:tt1234567:1:3:300:300000"
            SkipTimestampStore(file).store(SkipTimestampStore.Entry(System.currentTimeMillis(), listOf(verified)), key)
            assertEquals(verified, SkipTimestampStore(file).entry(key)!!.spans.single())
            assertNull(SkipTimestampStore(file).entry(key.replace("300000", "300001")))
        } finally { dir.deleteRecursively() }
    }
}
