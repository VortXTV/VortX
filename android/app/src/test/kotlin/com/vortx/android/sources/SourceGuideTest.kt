package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlayerSourceMenu
import com.vortx.android.ui.viewmodel.SourcePresentation
import java.util.concurrent.CancellationException
import org.junit.Assert.*
import org.junit.Test

class SourceGuideTest {
    private val direct = StreamSource("shared", "Cinema", "Film 1080p H.264 SDR English",
        url = "https://example.invalid/synthetic?token=never-render", requestHeaders = mapOf("Key" to "never-render"))
    private val device = SourceVideoSupport(
        ranges = setOf(SourceRangeFacet.HDR10),
        decoder = { codec, height ->
            when {
                codec == SourceCodecFacet.AV1 -> SourceFit.NO_DECODER
                height > 1080 -> SourceFit.SIZE_LIMIT
                else -> SourceFit.MATCH
            }
        },
    )
    private val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"),
        preferTerms = listOf("cinema"), avoidBehavior = "rank", excludeTerms = listOf("dubbed"))

    @Test fun aMatchNeedsAnUnambiguousVideoFormatAndReportedCapability() {
        fun fit(description: String) = device.fit(direct.copy(title = description))
        assertEquals(SourceFit.MATCH, fit("1080p AVC SDR"))
        assertEquals(SourceFit.MATCH, fit("1080p HEVC HDR10"))
        assertEquals(SourceFit.DISPLAY_LIMIT, fit("1080p HEVC DV"))
        assertEquals(SourceFit.NO_DECODER, fit("1080p AV1 SDR"))
        assertEquals(SourceFit.SIZE_LIMIT, fit("2160p HEVC SDR"))
        for (title in listOf("HEVC SDR", "1080p SDR", "1080p AVC", "1080p HEVC AVC SDR",
            "1080p HEVC HDR", "1080p HEVC HDR10 SDR", "1080p no HEVC SDR")) {
            assertEquals(title, SourceFit.UNKNOWN, fit(title))
        }
        assertEquals(SourceFit.UNKNOWN, SourceVideoSupport(null) { _, _ -> SourceFit.MATCH }
            .fit(direct.copy(title = "1080p HEVC HDR10")))
        assertEquals(SourceFit.UNKNOWN, device.fit(direct.copy(archive = StreamSource.Archive(0, 0, emptyList()))))
    }

    @Test fun aDisplayMatchDoesNotPretendToVerifyAudioOrCache() {
        val projected = sourceAssessment(direct, prefs, device, 10)
        assertEquals(SourceRoute.DIRECT, projected.route)
        assertEquals(SourceAudio.LANGUAGE_HINT, projected.audio)
        assertFalse(projected.confirmedCache)
        assertFalse(projected.toString().contains("never-render"))
        val code = direct.copy(title = "Movie 1080p English AVC SDR [RD+]", isTorrent = true,
            url = null, infoHash = "a".repeat(40), accountConfirmedCacheRevision = 10)
        assertTrue(sourceAssessment(code, prefs, device, 10).confirmedCache)
        assertFalse(sourceAssessment(code, prefs, device, 11).confirmedCache)
        assertEquals(SourceRoute.REPORTED_CACHE, sourceAssessment(code, prefs, device, 11).route)
        assertEquals(SourceRoute.TORRENT, sourceAssessment(code.copy(title = "1080p"), prefs, device, 11).route)
        assertEquals(SourceRoute.USENET, sourceAssessment(direct.copy(url = null, nzbUrl = "synthetic"),
            prefs, device, 11).route)
        assertEquals(SourceRoute.SERVER, sourceAssessment(direct.copy(isMediaServer = true), prefs, device, 11).route)
    }

    @Test fun rankingFactorsComeFromTheSamePolicyAndNeverPublishAKeyword() {
        val other = direct.copy(title = "Movie 1080p Dubbed French HEVC SDR")
        val reading = prefs.copy(preferTerms = listOf("english"))
        assertTrue(StreamRanking.chipScoreOffset(StreamRanking.signature(direct), reading) > 0)
        assertTrue(StreamRanking.languageScore(other, StreamRanking.signature(other), reading) < 0)
        val preferred = sourceAssessment(direct, reading, device, 10)
        val demoted = sourceAssessment(other, reading, device, 10)
        assertEquals(SourceWeight.PREFERRED, preferred.weight)
        assertEquals(SourceWeight.AVOID, demoted.weight)
        assertEquals(SourceAudio.OTHER_LANGUAGE, demoted.audio)
        assertEquals(SourceWeight.ADDON_ORDER, sourceAssessment(other,
            reading.copy(useAddonOrder = true), device, 10).weight)
        assertEquals(SourceAudio.UNKNOWN, sourceAssessment(direct.copy(title = "English Patient 1080p"),
            prefs, device, 10).audio)
        assertFalse(demoted.toString().contains("dubbed", ignoreCase = true))
    }

    @Test fun pickerFilterRetainsOrderAndIdentityEvenWithDuplicateHandlesAndEmptyProviders() {
        val missing = direct.copy(title = "Unlabelled")
        val second = direct.copy(title = "Film 720p HEVC SDR")
        val groups = listOf(StreamGroup("Cinema", listOf(missing), base = "first"),
            StreamGroup("Cinema", listOf(second, missing, direct), base = "second"))
        val guide = SourceGuideIndex(groups.flatMap { it.streams }, prefs, device, 0)
        assertSame(groups, guide.filter(groups, false))
        val matches = guide.filter(groups, true)
        assertEquals(2, matches.size)
        assertTrue(matches[0].streams.isEmpty())
        assertEquals(2, matches[1].streams.size)
        assertSame(second, matches[1].streams[0])
        assertSame(direct, matches[1].streams[1])
        assertEquals(2, sourceProviderCount(groups))
        assertEquals(1, sourceProviderCount(matches))
        assertEquals(2, sourceProviderCount(groups + groups))
        assertNull(guide[direct.copy()])
        assertEquals(3, groups[1].streams.size)
    }

    @Test fun openedLargePickersProjectOnceAndCancelDuringParsing() {
        val rows = List(1200) { direct.copy(id = "row-$it") }
        val groups = listOf(StreamGroup("A", rows))
        var reads = 0
        val support = SourceVideoSupport(emptySet()) { _, _ -> reads++; SourceFit.MATCH }
        val index = SourceGuideIndex(rows, prefs, support, 0)
        val original = reads
        repeat(6) { assertEquals(rows.size, index.filter(groups, true).single().streams.size) }
        assertTrue(original in 1..rows.size)
        assertEquals(original, reads)
        var ticks = 0
        assertThrows(CancellationException::class.java) {
            SourceGuideIndex(rows, prefs, support, 0) { if (++ticks == 3) throw CancellationException() }
        }
        assertEquals(3, ticks)
    }

    @Test fun receiptIsScopedToExactRowsAndSeparateFromManualOrAutomaticChoices() {
        var time = 500L
        var owner: SourceObservationOwner? = SourceObservationOwner(3, 4, 5)
        val request = SourceRequestFence("viewer").begin("viewer", "episode")
        val video = Playable("https://example.invalid/media", "Title", mountIdentity = Any(), watchPartyVideoId = "episode")
        var live = true
        val presentation = SourcePresentation(direct, video, null, true, false, null, request) { live }
        val log = SourceObservations({ owner }, { candidate -> presentation.failedRow(candidate) }, { time })
        val menu = PlayerSourceMenu(listOf(direct), listOf(StreamGroup("Cinema", listOf(direct))), prefs, 10, log)
        assertNull(log.view()[direct])
        assertEquals(listOf(direct), menu.manual(null))
        assertNull(log.view()[direct])
        assertTrue(presentation.confirms(video, "local"))
        log.started(presentation.source)
        assertEquals(SourceObservation.LAST_PLAYED, log.view()[direct])
        assertNull(log.view()[direct.copy()])
        log.failed(video.copy(mountIdentity = Any()), false, true)
        assertEquals(SourceObservation.LAST_PLAYED, log.view()[direct])
        val other = direct.copy(id = "another")
        log.started(other)
        assertEquals(SourceObservation.PLAYED, log.view()[direct])
        assertEquals(SourceObservation.LAST_PLAYED, log.view()[other])
        live = false
        log.failed(video, true, false)
        assertEquals(SourceObservation.PLAYED, log.view()[direct])
        live = true
        log.failed(video, false, true)
        assertEquals(SourceObservation.STALLED, log.view()[direct])
        assertEquals(120_000L, log.view().nextExpiryMs)
        time += 120_000
        assertEquals(SourceObservation.PLAYED, log.view()[direct])
        assertEquals(SourceObservation.LAST_PLAYED, log.view()[other])
        assertEquals(listOf(direct), menu.ranked)
        assertEquals(listOf(direct), menu.manual(null))
        owner = SourceObservationOwner(3, 4, 6)
        assertNull(log.view()[other])
        log.started(direct)
        owner = SourceObservationOwner(3, 5, 6)
        assertNull(log.view()[direct])
        log.started(direct)
        owner = SourceObservationOwner(4, 5, 6)
        assertNull(log.view()[direct])
        owner = null
        log.started(direct)
        log.failed(video, true, true)
        assertNull(log.view()[direct])
    }

    @Test fun newestSuccessfulStartSurvivesItsOwnShorterFailureWindow() {
        val second = direct.copy(id = "second")
        var time = 100L
        val observations = SourceObservations({ SourceObservationOwner(1, 2, 3) }, { second }, { time })
        observations.started(direct)
        time += 500
        observations.started(second)
        time += 500
        observations.failed(Playable("synthetic", "Title"), false, true)
        assertEquals(SourceObservation.PLAYED, observations.view()[direct])
        assertEquals(SourceObservation.STALLED, observations.view()[second])
        time += 120_000L
        assertEquals(SourceObservation.PLAYED, observations.view()[direct])
        assertEquals(SourceObservation.LAST_PLAYED, observations.view()[second])
        observations.failed(Playable("synthetic", "Title"), false, true)
        observations.started(second)
        assertEquals(SourceObservation.LAST_PLAYED, observations.view()[second])
    }

    @Test fun cancelledOrStaleManualResolvesCannotBecomePlaybackFailures() {
        val captured = SourceObservationOwner(2, 3, 4)
        var owner = captured
        val observations = SourceObservations({ owner }, { null }, { 1L })
        val failure = IllegalStateException("never-render")
        observations.openFailed(direct, captured, CancellationException())
        observations.openFailed(direct, null, failure)
        observations.openFailed(direct, captured, null)
        assertNull(observations.view()[direct])
        owner = captured.copy(credentials = 5)
        observations.openFailed(direct, captured, failure)
        assertNull(observations.view()[direct])
        observations.openFailed(direct, owner, failure)
        assertEquals(SourceObservation.OPEN_FAILED, observations.view()[direct])
        assertFalse(observations.view()[direct].toString().contains("never-render"))
    }

    @Test fun providerCountsFollowOnlyRowsThatActuallyReachedTheMenu() {
        val other = direct.copy(id = "second")
        val groups = listOf(StreamGroup("Shared", listOf(direct), base = "first"),
            StreamGroup("Shared", listOf(other), base = "second"))
        val menu = PlayerSourceMenu(listOf(direct, other), groups, prefs, 30)
        assertEquals(2, sourceProviderCount(menu.shownGroups(menu.manual(null))))
        assertEquals(1, sourceProviderCount(menu.shownGroups(listOf(other))))
        assertTrue(menu.shownGroups(listOf(other.copy())).isEmpty())
        assertSame(direct, menu.shownGroups(listOf(direct)).single().streams.single())
    }

    @Test fun boundedLocalHistoryForgetsOnSuccessExpiryOrClockRollback() {
        var time = 100L
        val log = SourceObservations({ SourceObservationOwner(1, 2, 3) }, { direct }, { time })
        val video = Playable("synthetic", "Title")
        log.failed(video, true, true)
        assertEquals(SourceObservation.WRONG_LENGTH, log.view()[direct])
        log.started(direct)
        assertEquals(SourceObservation.LAST_PLAYED, log.view()[direct])
        repeat(40) { log.started(direct.copy(id = "other-$it")) }
        assertNull(log.view()[direct])
        log.started(direct)
        time += 1_800_000
        assertNull(log.view()[direct])
        log.failed(video, false, false)
        assertEquals(SourceObservation.FAILED, log.view()[direct])
        time--
        assertNull(log.view()[direct])
    }
}
