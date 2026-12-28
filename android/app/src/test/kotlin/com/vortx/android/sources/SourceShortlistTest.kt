package com.vortx.android.sources

import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CancellationException

class SourceShortlistTest {
    private val installed = SourceInstallation()
    private val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
    private val direct = StreamSource("same", "Cinema", "Movie 1080p HEVC HDR10 English",
        url = "https://example.invalid/never-render.mkv", nativePlaybackToken = "grant", sourceInstallation = installed)
    private val file = SourceMeasurement.File("same", "my-server", "movie", 1080, 9_000_000_000L, 5_400_000, null)
    private val server = StreamSource("same", "Home", "Movie 1080p HEVC English", isMediaServer = true,
        vortxProvider = file.provider, nativePlaybackToken = "server-grant", measurement = file)
    private val cached = direct.copy(url = null, isTorrent = true, fileIdx = 3, infoHash = "a".repeat(40),
        accountConfirmedCacheRevision = 4).withDeclaredIndex(3)
    private fun groups(vararg rows: StreamSource) = listOf(StreamGroup("Cinema", rows.toList(), base = "first"))
    private fun index(vararg rows: StreamSource, best: StreamSource? = direct, allowCached: Boolean = false,
                      tracks: VerifiedTrackFactsStore.Snapshot = VerifiedTrackFactsStore.Snapshot.EMPTY,
                      reading: SourcePrefsSnapshot = prefs, episode: com.vortx.android.debrid.DebridResolver.Episode? = null) =
        SourceShortlistIndex(groups(*rows), best, reading, 4, tracks, { allowCached }, episode = episode)
    private val hd = ShortlistTier(1080)
    private val uhd = ShortlistTier(2160)
    private val choices = ShortlistSettings(tiers = listOf(uhd, hd))

    @Test fun noDefaultChoiceAndOneDeadlineForAnExplicitFallback() {
        val live = index(direct)
        assertTrue(ShortlistSettings().tiers.isEmpty())
        assertTrue(live.matches(ShortlistSettings(), 0).isEmpty())
        assertTrue(live.matches(choices, 0).isEmpty())
        assertSame(direct, live.matches(choices, 1).single().source)
        assertEquals(ShortlistStep.WAIT, shortlistStep(false, false, 4_999))
        assertEquals(ShortlistStep.ASK, shortlistStep(false, false, 5_000))
        assertEquals(ShortlistStep.ASK, shortlistStep(false, true, 10))
        assertEquals(ShortlistStep.OFFER, shortlistStep(true, false, 0))
        assertEquals(ShortlistStep.OFFER, shortlistStep(true, true, 8_000))
        assertEquals(ShortlistStep.ASK, shortlistStep(false, false, -1))
        assertTrue(live.matches(choices, 2).isEmpty())
        assertTrue(live.matches(choices, -1).isEmpty())
    }

    @Test fun prioritySlotsStayDistinctAndOnlyUseClosedPreferenceValues() {
        assertNull(choices.replacing(1, uhd))
        assertNull(choices.replacing(0, ShortlistTier(1081)))
        val edited = choices.replacing(2, hd.copy(codec = "HEVC", range = "HDR10", cached = true,
            audio = "en", subtitles = "fr", maxGB = 10))!!
            .copy(order = ShortlistOrder.COST, compact = true, showSize = false, showFormat = false, showTracks = false)
        assertNull(edited.replacing(3, ShortlistTier(720)))
        assertEquals(hd, edited.movedUp(1).tiers.first())
        assertEquals(choices, edited.copy(order = choices.order, compact = false,
            showSize = true, showFormat = true, showTracks = true).removed(2))
        assertEquals(edited, ShortlistSettings.read(edited.encoded))
        assertFalse(edited.encoded.contains("never-render"))
        assertFalse(edited.encoded.contains("Cinema"))
        for (value in listOf(null, "", "{}", "false", edited.encoded + "payload", edited.encoded.repeat(200),
            edited.encoded.replace("HEVC", "https://example.invalid/x"), edited.encoded.replace("2160", "1234"),
            edited.encoded.replace("2160", "1080"))) assertEquals(ShortlistSettings(), ShortlistSettings.read(value))
        for (bad in listOf(hd.copy(range = "custom"), hd.copy(codec = "x265"), hd.copy(audio = "unknown"),
            hd.copy(subtitles = "zz"), hd.copy(maxGB = -1))) assertNull(choices.replacing(1, bad))
    }

    @Test fun exactFileRateRejectsHintsMixedSourcesInvalidDurationsAndChangedIdentity() {
        assertEquals(6.0, server.exactShortlistFile()!!.gbPerHour!!, .00001)
        assertEquals(6.0, server.copy(measurement = file.copy(durationTicks = 54_000_000_000L))
            .exactShortlistFile()!!.gbPerHour!!, .00001)
        assertEquals(6.0, server.copy(measurement = file.copy(durationMs = null, durationTicks = 54_000_000_000L))
            .exactShortlistFile()!!.gbPerHour!!, .00001)
        for (row in listOf(server.copy(measurement = null, videoSize = file.bytes), direct.copy(videoSize = file.bytes),
            server.copy(url = "https://example.invalid"), server.copy(sourceInstallation = installed),
            server.copy(id = "different"), server.copy(vortxProvider = "other"), server.copy(isTorrent = true),
            server.copy(infoHash = "a".repeat(40)), server.copy(nzbUrls = listOf("other")),
            server.copy(measurement = file.copy(bytes = 0)), server.copy(measurement = file.copy(type = "series")))) {
            assertNull(row.exactShortlistFile())
        }
        for (duration in listOf(file.copy(durationMs = null), file.copy(durationMs = -1), file.copy(durationMs = 0),
            file.copy(durationTicks = 1), file.copy(durationTicks = -1), file.copy(durationMs = Long.MAX_VALUE))) {
            assertNull(server.copy(measurement = duration).exactShortlistFile()?.gbPerHour)
        }
    }

    @Test fun noRawTorrentMixedTransportUnissuedRowBlockedReleaseOrGuessedLanguage() {
        val bad = listOf(direct.copy(nativePlaybackToken = null), direct.copy(nativePlaybackToken = ""),
            direct.copy(archive = StreamSource.Archive(1, 0, listOf(2))), direct.copy(ytId = "clip"),
            direct.copy(url = null), direct.copy(url = "magnet:unverified"), direct.copy(communityJsTransport = true),
            direct.copy(externalUrl = "external"), direct.copy(infoHash = "a".repeat(40)), direct.copy(nzbUrl = "test"),
            direct.copy(url = null, nzbUrl = "test"), direct.copy(title = "Movie 1080p CAM"),
            direct.copy(title = "Movie 1080p French HEVC"), direct.copy(title = "Unknown"), cached,
            cached.copy(accountConfirmedCacheRevision = 3), cached.copy(fileIdx = null),
            server.copy(vortxProvider = null), server.copy(url = "https://example.invalid"))
        assertTrue(index(*bad.toTypedArray()).rows.isEmpty())
        assertTrue(index(direct, reading = prefs.copy(isKids = true)).rows.isEmpty())
        assertTrue(index(direct, reading = prefs.copy(excludeTerms = listOf("movie"), avoidBehavior = "hide")).rows.isEmpty())
        assertTrue(index(direct, reading = prefs.copy(maxResolution = 720)).rows.isEmpty())
        assertTrue(index(direct, best = null).rows.isEmpty())
        assertTrue(index(cached.copy(accountConfirmedCacheRevision = 2).withDeclaredIndex(3),
            cached.copy(fileIdx = null), allowCached = true).rows.isEmpty())
        assertEquals(1, index(direct, *bad.toTypedArray()).rows.size)
        assertTrue(index(direct).matches(choices.copy(tiers = listOf(hd.copy(audio = "en"))), 0).isEmpty())
    }

    @Test fun directAndConfirmedIndexedFilesKeepExactIdentityAndProvenTracksOnly() {
        val reading = VerifiedTrackFacts(listOf(VerifiedTrackFacts.Audio("en", 2, null)), listOf("fr"), null, 1.0)
        val tracks = VerifiedTrackFactsStore.Snapshot(mapOf(cached.playedAudioKey()!!.rawValue to reading), 10L)
        val live = index(direct, cached, allowCached = true, tracks = tracks)
        val tier = hd.copy(range = "HDR10", codec = "HEVC", cached = true, audio = "en", subtitles = "fr")
        val rows = live.matches(ShortlistSettings(tiers = listOf(tier)), 0)
        assertSame(cached, rows.single().source)
        assertEquals(listOf("en"), rows.single().audio)
        assertEquals(listOf("fr"), rows.single().subtitles)
        assertTrue(live.rows.first().audio.isEmpty())
        assertTrue(live.rows.first().subtitles.isEmpty())
        assertTrue(live.matches(ShortlistSettings(tiers = listOf(tier.copy(audio = "it"))), 0).isEmpty())
        assertTrue(live.matches(ShortlistSettings(tiers = listOf(tier.copy(subtitles = "en"))), 0).isEmpty())
        assertTrue(live.matches(ShortlistSettings(tiers = listOf(tier.copy(range = "DV"))), 0).isEmpty())
        assertTrue(live.matches(ShortlistSettings(tiers = listOf(tier.copy(codec = "AV1"))), 0).isEmpty())
        val missing = index(cached.copy(fileIdx = 5).withDeclaredIndex(5), allowCached = true, tracks = tracks)
        assertTrue(missing.rows.single().audio.isEmpty())
    }

    @Test fun qualityFloorAndStableOrderingNeverRebuildOrSubstituteAProvider() {
        val lower = direct.copy(title = "Movie 720p English")
        val higher = direct.copy(title = "Movie 2160p HEVC English")
        val reel = direct.copy(title = "Movie 1080p HEVC English", sourceInstallation = SourceInstallation())
        val ranked = index(reel, direct, lower, higher)
        assertEquals(listOf(2160,1080), ranked.heights)
        assertSame(direct, ranked.matches(choices, 1).first().source)
        assertSame(higher, ranked.matches(choices, 0).single().source)
        assertTrue(index(direct, lower, best = higher).rows.isEmpty())
        assertTrue(index(direct, best = direct.copy(title = "Movie 1080p Remux English")).rows.isEmpty())
        assertTrue(index(server.copy(title = "Movie 4K English", measurement = file.copy(height = 720))).rows.isEmpty())
        val groups = groups(reel, direct)
        val live = SourceShortlistIndex(groups, direct, prefs, 4, VerifiedTrackFactsStore.Snapshot.EMPTY, { false })
        val match = live.matches(choices, 1).first()
        assertTrue(match.inPublication(groups))
        assertFalse(match.inPublication(groups(reel, direct.copy())))
        assertFalse(match.inPublication(listOf(groups.first().copy(base = "replacement"))))
        assertFalse(match.inPublication(groups(direct, direct)))
        assertFalse(match.toString().contains("never-render"))
        assertFalse(match.toString().contains("grant"))
        assertSame(reel, groups.first().streams.first())
    }

    @Test fun costSortAndCapKeepUnknownEvidenceHonest() {
        val small = server.copy(measurement = file.copy(bytes = 1_500_000_000L), nativePlaybackToken = "new")
        val live = index(direct, server, small)
        val ordered = live.matches(choices.copy(order = ShortlistOrder.COST), 1)
        assertSame(small, ordered.first().source)
        assertSame(server, ordered[1].source)
        assertSame(direct, ordered.last().source)
        val capped = live.matches(ShortlistSettings(tiers = listOf(hd.copy(maxGB = 2))), 0)
        assertSame(small, capped.single().source)
        assertTrue(live.matches(ShortlistSettings(tiers = listOf(hd.copy(maxGB = 1))), 0).single().source === small)
        assertSame(direct, live.matches(choices, 1).first().source)
        assertEquals(3, live.rows.size)
    }

    @Test fun workIsCancellableAndTheShortlistIsWindowed() {
        val rows = List(600) { direct.copy(nativePlaybackToken = "grant-$it") }
        val live = index(*rows.toTypedArray())
        assertEquals(600, live.rows.size)
        assertTrue(live.matches(choices, 1).size in 1..10)
        var visited = 0
        assertThrows(CancellationException::class.java) {
            SourceShortlistIndex(groups(*rows.toTypedArray()), direct, prefs, 4, VerifiedTrackFactsStore.Snapshot.EMPTY,
                { false }, checkpoint = { if (++visited >= 50) throw CancellationException() })
        }
        assertEquals(50, visited)
    }

    @Test fun onlyPublicDirectFilesAndNeverAnAcquisitionEndpoint() {
        val bad = listOf("https://example.invalid/x.torrent", "https://example.invalid/x.nzb",
            "https://example.invalid/test.zip", "https://me:test@example.invalid/test.mkv",
            "https://127.0.0.1/test.mkv", "https://example.invalid/resolve", "http://example.invalid/test.mkv",
            "https://example.invalid/test.zip?x=.mp4", "https://example.invalid/a.zip%2fmovie.mkv",
            "https://example.invalid/open?apiKey=never-render")
        for (link in bad) assertTrue(link, index(direct.copy(url = link)).rows.isEmpty())
        for (contradiction in listOf("uncached", "not cached", "not ready", "cached=false", "[RD download]",
            "Movie.720p.mkv", "Movie.2160p.mkv", "Movie.S02E03.1080p.mkv")) {
            assertTrue(contradiction, index(direct.copy(filename = contradiction)).rows.isEmpty())
        }
        assertTrue(index(direct.copy(url = "https://example.invalid/Movie.S02E03.1080p.mkv"),
            episode = com.vortx.android.debrid.DebridResolver.Episode(2, 4)).rows.isEmpty())
        assertEquals(1, index(direct.copy(filename = "Movie.S02E03.1080p.mkv"),
            episode = com.vortx.android.debrid.DebridResolver.Episode(2, 3)).rows.size)
        assertTrue(index(direct.copy(title = "Movie 720p 1080p English")).rows.isEmpty())
        assertTrue(index(direct.copy(title = "Movie 1080p HEVC English", filename = "Film.mkv"),
            episode = com.vortx.android.debrid.DebridResolver.Episode(2, 3), reading = prefs.copy(isKids = true)).rows.isEmpty())
    }

    @Test fun aPlayedLanguageContradictionOutweighsAnEnglishBadge() {
        val reading = VerifiedTrackFacts(listOf(VerifiedTrackFacts.Audio("fr", 2, null)), emptyList(), null, 1.0)
        val tracks = VerifiedTrackFactsStore.Snapshot(mapOf(cached.playedAudioKey()!!.rawValue to reading), 10L)
        assertTrue(index(cached, allowCached = true, tracks = tracks).rows.isEmpty())
    }

    @Test fun theSameReleaseWinsBeforeCostAndAnIdentifiedCroppedFileKeepsItsServerTier() {
        val chosen = server.copy(bingeGroup = "show", quality = "1080p", measurement = file.copy(height = 800))
        val rival = server.copy(vortxProvider = "other", measurement = file.copy(provider = "other",
            bytes = 1000000000L), nativePlaybackToken = "other")
        val projected = index(rival, chosen, best = chosen)
        assertTrue(projected.rows.any { it.source === chosen })
        assertSame(chosen, projected.matches(choices.copy(order = ShortlistOrder.COST), 1).first().source)
        assertEquals(6.0, chosen.exactShortlistFile()!!.gbPerHour!!, .0001)
    }

    @Test fun formatControlsPreserveQualityJunkWarningsAndProviderState() {
        val facts = com.vortx.android.engine.StreamRanking.badgeFacts(direct.copy(title = "Film 1080p CAM HEVC 10 GB English"), prefs)
        val formatted = ShortlistSettings(compact = true, showTracks = false, showFormat = false, showSize = false).present(facts)
        assertEquals(facts.quality, formatted.quality)
        assertEquals(facts.showsCached, formatted.showsCached)
        assertTrue(formatted.pills.contains("CAM"))
        assertTrue(formatted.languages.isEmpty())
        assertNull(formatted.size)
        assertFalse(formatted.facts.contains("HEVC"))
        assertSame(facts, ShortlistSettings().present(facts))
    }

    @Test fun localPreferencesIsolateAccountsAndProfilesAndRejectStaleEdits() {
        val memory = com.vortx.android.profile.LayoutMemoryPreferences()
        var live = true
        val a = ShortlistStore(memory, "account-A", "same") { live }
        val b = ShortlistStore(memory, "account-B", "same") { true }
        val c = ShortlistStore(memory, "account-A", "second") { true }
        assertTrue(a.write(ShortlistSettings(), choices))
        assertFalse(a.write(ShortlistSettings(), choices.copy(compact = true)))
        assertEquals(choices, a.read())
        assertEquals(ShortlistSettings(), b.read())
        assertEquals(ShortlistSettings(), c.read())
        assertFalse(memory.all.keys.any { "account" in it || "same" in it })
        live = false
        assertFalse(a.write(choices, ShortlistSettings()))
        assertEquals(ShortlistSettings(), a.read())
        live = true
        assertEquals(choices, a.read())
        assertTrue(b.write(ShortlistSettings(), choices))
        forgetSourceShortlist(memory, "same", "account-A")
        assertEquals(ShortlistSettings(), a.read())
        assertEquals(choices, b.read())
    }

    @Test fun explicitPlayExpiresOnReplacementOrRevocationAndCannotBeReplayed() {
        val row = index(direct).rows.single()
        var live = true
        fun candidate() = ShortlistPick(row, direct) { live }
        assertNull(candidate().claim(groups(direct.copy()), direct))
        assertNull(candidate().claim(groups(direct), direct.copy()))
        val accepted = candidate()
        assertSame(direct, accepted.claim(groups(direct), direct))
        assertNull(accepted.claim(groups(direct), direct))
        assertTrue(accepted.current())
        val stale = candidate()
        live = false
        assertFalse(accepted.current())
        assertNull(stale.claim(groups(direct), direct))
    }

    @Test fun aBlockedSiblingNeverAppearsEvenWhenItsHandleIsEqual() {
        val blocked = direct.copy()
        val result = SourceShortlistIndex(groups(blocked, direct), direct, prefs, 4,
            VerifiedTrackFactsStore.Snapshot.EMPTY, { false }, blocked = { it === blocked })
        assertSame(direct, result.rows.single().source)
    }

    @Test fun identicalTierNeverDropsMeasuredLinesOrChangesMediaKind() {
        val cropped = server.copy(quality = "1080p", measurement = file.copy(height = 800))
        assertTrue(index(cropped, best = server).rows.isEmpty())
        assertSame(cropped, index(cropped, best = cropped).rows.single().source)
        val other = server.copy(measurement = file.copy(type = "episode"))
        assertTrue(index(other).rows.isEmpty())
        val episode = com.vortx.android.debrid.DebridResolver.Episode(2, 3)
        assertTrue(index(server, episode = episode).rows.isEmpty())
        assertSame(other, index(other, episode = episode).rows.single().source)
    }

    @Test fun directLeafCanVetoButNeverSupplyFormatOrCacheEvidence() {
        val tier = hd.copy(codec = "HEVC", range = "HDR10")
        for (tag in listOf("AV1.SDR", "AV1", "H.264", "HEVC.SDR", "CAM", "WORKPRINT", "SAMPLE", "Trailer", "Extras", "Bonus")) {
            val file = "Movie.1080p.$tag.mkv"
            assertTrue(tag, index(direct.copy(filename = file)).rows.isEmpty())
            assertTrue(tag, index(direct.copy(url = "https://example.invalid/$file")).rows.isEmpty())
        }
        val url = "https://example.invalid/AV1.SDR/Sample/Movie.1080p.x265.HDR10.cached.mkv"
        assertTrue(tier.accepts(index(direct.copy(url = url)).rows.single()))
        val bare = index(direct.copy(title = "Movie 1080p English", url = url)).rows.single()
        assertNull(bare.codec)
        assertTrue(bare.ranges.isEmpty())
        assertFalse(tier.accepts(bare))
        assertFalse(hd.copy(cached = true).accepts(bare))
    }

    @Test fun explicitContradictionsAndAbsenceOfAnyFileIdentityCannotOfferASource() {
        for (row in listOf(direct.copy(id = ""), server.copy(id = ""),
            direct.copy(title = "Movie 1080p HEVC AV1 English"),
            direct.copy(title = "Movie 1080p HEVC HDR10 SDR English"),
            direct.copy(url = "https://example.invalid/Movie.1080p.uncached.mkv"),
            direct.copy(url = "https://example.invalid/Movie.720p.1080p.mkv"),
            direct.copy(url = "https://example.invalid/Movie.1080p.2160p.mkv"))) {
            assertTrue(row.title, index(row).rows.isEmpty())
        }
    }

    @Test fun knownDeviceLimitsVetoAnOfferAndAReissuedRowNeedsANewAssessment() {
        val movie = direct.copy(title = "Movie 1080p HEVC SDR English")
        for (fit in SourceFit.entries) {
            val device = SourceVideoSupport(emptySet()) { _, _ -> fit }
            val guide = SourceGuideIndex(listOf(movie), prefs, device, 4)
            assertEquals(fit == SourceFit.MATCH || fit == SourceFit.UNKNOWN, guide.permitsShortlist(movie))
            assertFalse(guide.permitsShortlist(movie.copy()))
        }
    }

    @Test fun theWinnersPreviouslyHeardLanguageRemainsARequirementWithoutAnAdvertisedTag() {
        val verified = cached.copy(title = "Film 1080p HEVC").withDeclaredIndex(3)
        val unknown = direct.copy(title = "Film 1080p HEVC")
        val reading = VerifiedTrackFacts(listOf(VerifiedTrackFacts.Audio("en", 2, null)), emptyList(), null, 1.0)
        val tracks = VerifiedTrackFactsStore.Snapshot(mapOf(verified.playedAudioKey()!!.rawValue to reading), 10L)
        val result = index(unknown, verified, best = verified, allowCached = true, tracks = tracks)
        assertSame(verified, result.rows.single().source)
    }

    @Test fun aManualOnlyPreviewIsSeparateFromOffersAndNeverNamesTheProvider() {
        val raw = cached.copy(accountConfirmedCacheRevision = null).withDeclaredIndex(3)
        val result = index(raw, best = null)
        assertTrue(result.rows.isEmpty())
        assertEquals("1080p", result.preview?.quality)
        assertFalse(result.preview.toString().contains("Cinema"))
        assertFalse(result.preview.toString().contains("grant"))
        assertNull(index(raw, reading = prefs.copy(isKids = true)).preview)
    }

    @Test fun smallPositiveFileEvidenceVetoesTheTierButNeverSuppliesCost() {
        val episode = com.vortx.android.debrid.DebridResolver.Episode(1, 2)
        for ((height, filmMB, episodeMB) in listOf(Triple(2160, 1800, 700), Triple(1080, 600, 150))) {
            for (target in listOf(null, episode)) {
                val threshold = (if (target == null) filmMB else episodeMB) * 1_048_576L
                val declared = direct.copy(title = "Film " + height + "p English", videoSize = threshold)
                val measured = server.copy(title = declared.title, measurement = file.copy(height = height,
                    type = if (target == null) "movie" else "episode", bytes = threshold))
                val eligible = index(declared, measured, episode = target).rows
                assertEquals(2, eligible.size)
                assertNull(eligible.first().file)
                val tooSmall = index(declared.copy(videoSize = threshold - 1),
                    measured.copy(measurement = (measured.measurement as SourceMeasurement.File).copy(bytes = threshold - 1)),
                    episode = target)
                assertTrue(tooSmall.rows.isEmpty())
            }
        }
        assertTrue(index(direct.copy(title = "Film 1080p 200 MB English")).rows.isEmpty())
        assertTrue(index(direct.copy(title = "Film 2160p English", videoSize = 200_000_000L)).rows.isEmpty())
        assertSame(direct, index(direct).rows.single().source)
    }
}
