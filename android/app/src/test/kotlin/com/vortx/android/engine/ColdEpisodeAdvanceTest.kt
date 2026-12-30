package com.vortx.android.engine

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Episode
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerTrack
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.ui.viewmodel.EpisodeResolutionBudget
import kotlinx.coroutines.runBlocking
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.UsenetReleaseMemory
import org.junit.Assert.*
import org.junit.Test

class ColdEpisodeAdvanceTest {
    private val first = Episode("series:1:1", "First", 1, 1)
    private val next = Episode("series:1:2", "Second", 1, 2)
    private val watched = StreamSource("first", "Torrentio", "[RD+] Torrentio\n4K",
        description = "Test Series S01E01 Pilot (2160p x265 10bit Joy).mkv\n👤 27 💾 1.41 GB ⚙️ Index",
        url = "https://media.invalid/first", bingeGroup = "torrentio|" + "a".repeat(40),
        nativePlaybackToken = "seen", sourceInstallation = SourceInstallation())
    private val video = Playable(watched.url!!, "Series", watchPartyVideoId = first.id, mountIdentity = Any())
    private val candidate = watched.copy(id = "next", nativePlaybackToken = "next", url = "https://media.invalid/next",
        description = "Test Series S01E02 Cat's in the Bag... (2160p x265 10bit Joy).mkv\n👤 27 💾 1.41 GB ⚙️ Index",
        bingeGroup = "torrentio|" + "b".repeat(40))
    private fun group(vararg rows: StreamSource) = StreamGroup("Torrentio", rows.toList(), "https://addon.invalid")
    private val releases = UsenetReleaseMemory.Snapshot.EMPTY

    private val detail = MetaDetail("series", MediaType.SERIES, "Test Series", videos = listOf(first, next))
    private val prefs = SourcePrefsSnapshot.DEFAULT

    private fun fresh(
        vararg raw: StreamSource, source: StreamSource = watched, visible: List<StreamSource> = raw.toList(),
        selected: Episode = next, meta: MetaDetail = detail, current: Boolean = true,
        reading: SourcePrefsSnapshot = prefs, language: String = "en", failed: (StreamSource) -> Boolean = { false },
    ): List<StreamSource> {
        val mounted = video.copy(url = source.url ?: return emptyList())
        val proof = WatchedRelease.capture(source, mounted, 2160, language, 2L, observedEnglish = current)
            ?: return emptyList()
        val allowed = proof.freshEpisode(listOf(group(*raw)), listOf(group(*visible.toTypedArray())),
            meta, selected, reading, current, releases, failed)
        return StreamRanking.rankedCandidates(allowed, StreamRanking.signature(source), source.bingeGroup,
            prefs = reading, automaticBinge = true)
    }

    @Test fun directResolutionMustStillMatchTheEpisodeFileAndOwner() {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, next.id, detail.type.id, 1, 2,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
        val resolved = Playable(requireNotNull(candidate.url), "Second", playbackContext = context)
        fun accepts(media: Playable) = media.matchesDirectEpisode(candidate, next, detail, owner)
        assertTrue(accepts(resolved))
        for (other in listOf(context.copy(videoId = first.id), context.copy(episode = 1), context.copy(season = 2),
            context.copy(contentId = "other"), context.copy(type = "movie"), context.copy(nativeSessionRevision = 9L),
            context.copy(owner = context.owner.copy(profileId = "other")),
            context.copy(owner = context.owner.copy(usesEngineHistory = false)))) {
            assertFalse(accepts(resolved.copy(playbackContext = other)))
        }
        assertFalse(accepts(resolved.copy(playbackContext = null)))
        assertFalse(accepts(resolved.copy(url = video.url)))
        assertFalse(accepts(resolved.copy(transportUrl = video.url)))
        assertFalse(accepts(resolved.copy(viaStreamingServer = true)))
        assertFalse(accepts(resolved.copy(audioUrl = video.url)))
        assertFalse(accepts(resolved.copy(isLive = true)))
        assertFalse(accepts(resolved.copy(isTorrent = true)))
        assertFalse(accepts(resolved.copy(userForcedSource = true)))
        assertFalse(accepts(resolved.copy(headers = mapOf("Referer" to "invalid"))))
    }

    @Test fun unlabelledWatchedAndNextCanContinueOnlyAfterConfirmedPlaybackAndRefind() = runBlocking {
        assertTrue(WatchedRelease.observeEpisodeAudio(watched))
        assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(sourceInstallation = null)))
        assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(nativePlaybackToken = null)))
        assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(isTorrent = true)))
        assertNull(WatchedRelease.capture(watched, video, 2160, "en", 2L))
        val proof = requireNotNull(WatchedRelease.capture(watched, video, 2160, "en", 2L, observedEnglish = true))
        val old = candidate.copy(url = "https://media.invalid/stale", nativePlaybackToken = "old")
        var refreshes = 0
        var attempts = 0
        var misses = 0
        var row = old
        val actual = EpisodeResolutionBudget().collectRanked(true, { true }, {
            refreshes++
            row = candidate
            true
        }, afterFreshMiss = {
            misses++
            fresh(row)
        }) {
            attempts++
            proof.eligible(listOf(group(row)), next, 2L, releases) { false }.flatMap { it.streams }
        }
        assertEquals(listOf(candidate), actual)
        assertEquals(1, refreshes)
        assertEquals(2, attempts)
        assertEquals(1, misses)
        assertEquals(listOf(candidate), fresh(candidate))
        val same = candidate.copy(bingeGroup = watched.bingeGroup)
        assertEquals(listOf(same), fresh(same))
        val labelled = candidate.copy(title = candidate.title + "\nAudio: ENG")
        val labelledOrigin = watched.copy(title = watched.title + "\nAudio: ENG")
        assertEquals("en", StreamRanking.continuityLanguage(labelledOrigin))
        assertEquals("en", StreamRanking.continuityLanguage(labelled))
        assertEquals(listOf(labelled), fresh(labelled, source = labelledOrigin))
        assertTrue(fresh(labelled.copy(bingeGroup = watched.bingeGroup), source = labelledOrigin).isEmpty())
        assertTrue(fresh(candidate, source = watched.copy(addon = "Elsewhere")).isEmpty())
        assertTrue(fresh(candidate, current = false).isEmpty())
        assertTrue(fresh(candidate, visible = listOf(old)).isEmpty())
        assertTrue(fresh(candidate, failed = { true }).isEmpty())
        assertTrue(fresh(candidate, reading = prefs.copy(isKids = true)).isEmpty())
        assertTrue(fresh(candidate, reading = prefs.copy(preferredAudioOnly = true)).isEmpty())
        assertTrue(fresh(candidate, reading = prefs.copy(maxResolution = 1080)).isEmpty())
    }

    @Test fun aStableDirectGroupNeedsOneExactEditionAndLiveAudioFromTheWatchedFile() {
        val origin = watched.copy(addon = "Fixture", title = "Easynews 2160p", description = null,
            filename = "Test.Series.S01E01.2160p.WEB-DL.x265-FLUX.mkv", bingeGroup = "stable")
        val row = candidate.copy(addon = origin.addon, title = origin.title, description = null,
            filename = "Test.Series.S01E02.2160p.WEB-DL.x265-FLUX.mkv", bingeGroup = origin.bingeGroup)
        val played = video.copy(userForcedSource = true)
        assertTrue(WatchedRelease.observeEpisodeAudio(origin))
        assertNull(WatchedRelease.capture(origin, played, 2160, "en", 2L))
        assertNull(WatchedRelease.capture(origin, played, 2160, "fr", 2L, observedEnglish = true))
        fun match(vararg rows: StreamSource, source: StreamSource = origin, heard: Boolean = true,
                  reading: SourcePrefsSnapshot = prefs, meta: MetaDetail = detail, visible: List<StreamSource> = rows.toList()
        ): List<StreamSource> {
            val proof = WatchedRelease.capture(source, played, 2160, "en", 2L, observedEnglish = heard) ?: return emptyList()
            assertTrue(proof.stableDirectGroup)
            fun grouped(items: List<StreamSource>) = listOf(StreamGroup(source.addon, items, "https://addon.invalid"))
            return proof.freshEpisode(grouped(rows.toList()), grouped(visible), meta, next, reading, heard, releases) { false }
                .flatMap { it.streams }
        }
        val file = requireNotNull(row.filename)
        val otherTeam = row.copy(filename = file.replace("FLUX", "OTHER"), url = "https://media.invalid/other",
            nativePlaybackToken = "other")
        assertEquals(listOf(row), match(row, otherTeam))
        val labelled = origin.copy(title = origin.title + "\nAudio: ENG")
        assertEquals(listOf(row), match(row, source = labelled))
        assertTrue(match(row, source = labelled, heard = false).isEmpty())
        assertTrue(match(row, reading = prefs.copy(preferredAudioOnly = true)).isEmpty())
        assertTrue(match(row, reading = prefs.copy(isKids = true)).isEmpty())
        assertTrue(match(row, meta = detail.copy(name = "Other Series")).isEmpty())
        assertTrue(match(row, visible = emptyList()).isEmpty())
        assertTrue(match(row, row.copy(nativePlaybackToken = "other", url = "https://media.invalid/duplicate"),
            visible = listOf(row)).isEmpty())
        for (refused in listOf(otherTeam, row.copy(sourceInstallation = SourceInstallation()), row.copy(nativePlaybackToken = null),
            row.copy(bingeGroup = "another"), row.copy(filename = file.replace("2160p", "1080p")),
            row.copy(filename = file.replace("WEB-DL", "BluRay")), row.copy(filename = file.replace("-FLUX", "")),
            row.copy(filename = file.replace("S01E02", "S01E03")), row.copy(filename = file.replace("Test", "Other")),
            row.copy(title = "Easynews 2160p BluRay"), row.copy(title = "Easynews 1080p"),
            row.copy(title = "Easynews 2160p French"), row.copy(title = "Easynews 2160p English/French"),
            row.copy(title = "Easynews 2160p English Subs"), row.copy(url = "https://other.invalid/next"),
            row.copy(url = "https://media.invalid/next?file=other"), row.copy(url = "https://media.invalid/next?exp=1"),
            row.copy(url = "https://media.invalid/Test.Series.S01E02.French+English.2160p.WEB-DL.x265-FLUX.mkv"),
            row.copy(url = "https://user@media.invalid/next"), row.copy(requestHeaders = mapOf("Referer" to "invalid")),
            row.copy(communityJsTransport = true), row.copy(isTorrent = true), row.copy(isMediaServer = true))) {
            assertTrue(match(refused).isEmpty())
        }
    }

    @Test fun aCompleteBatchCanOfferSeveralDeliveriesOfOneProvenEpisode() {
        val firstName = "Test.Series.S01E01.2160p.WEB-DL.DV.x265-FLUX.mkv"
        val nextName = firstName.replace("S01E01", "S01E02")
        val origin = watched.copy(title = "Easynews 2160p", description = null, filename = firstName,
            url = "https://media.invalid/first/$firstName", bingeGroup = "stable")
        fun row(index: Int, file: String = nextName) = origin.copy(id = "row-$index", filename = file,
            nativePlaybackToken = "token-$index", url = "https://media.invalid/$index/$file", videoSize = 12_000_000L)
        for ((total, count) in listOf(85 to 1, 85 to 5, 92 to 6, 90 to 7, 97 to 9)) {
            val exact = List(count) { row(it) }
            val others = List(total - count) { row(it + count, nextName.replace("FLUX", "OTHER$it")) }
            val raw = others.take(20) + exact + others.drop(20)
            val survivors = fresh(*raw.toTypedArray(), source = origin)
            assertEquals("batch of $total with $count exact matches", 1, survivors.size)
            val winner = survivors.single()
            assertTrue(winner in exact)
            assertEquals(listOf(winner), fresh(*raw.reversed().toTypedArray(), source = origin))
            assertTrue(fresh(*raw.toTypedArray(), source = origin, current = false).isEmpty())
            assertTrue(fresh(*raw.toTypedArray(), source = origin, language = "fr").isEmpty())
            assertTrue(fresh(*raw.toTypedArray(), source = origin, reading = prefs.copy(preferredAudioOnly = true)).isEmpty())
            if (count == 9) {
                val foreign = exact.map { it.copy(title = "Easynews 2160p\nAudio: French") }
                assertTrue(fresh(*(others + foreign).toTypedArray(), source = origin).isEmpty())
                val mixed = others + foreign.dropLast(1) + exact.last()
                assertEquals(listOf(exact.last()), fresh(*mixed.toTypedArray(), source = origin))
            }
        }
        val first = row(1)
        val second = row(2)
        val firstHash = first.copy(videoHash = "a".repeat(16))
        val secondHash = second.copy(videoHash = "A".repeat(16))
        assertEquals(listOf(firstHash), fresh(firstHash, secondHash, source = origin))
        assertEquals(listOf(second), fresh(first, second, visible = listOf(second), source = origin))
        assertTrue(fresh(firstHash, secondHash.copy(videoHash = "b".repeat(16)), source = origin).isEmpty())
        assertTrue(fresh(firstHash, second, source = origin).isEmpty())
        assertTrue(fresh(firstHash, secondHash, row(3, nextName.replace("S01E02", "S01E03"))
            .copy(videoHash = firstHash.videoHash), source = origin).isEmpty())
        assertTrue(fresh(first.copy(videoSize = null), second.copy(videoSize = null), source = origin).isEmpty())
        val otherFile = row(3, nextName.replace("x265", "x264"))
        assertTrue(fresh(first, otherFile, source = origin).isEmpty())
        assertTrue(fresh(first, second.copy(videoSize = 10L), source = origin).isEmpty())
        assertTrue(fresh(first, second.copy(nativePlaybackToken = first.nativePlaybackToken), source = origin).isEmpty())
        assertTrue(fresh(first, second.copy(url = first.url), source = origin).isEmpty())
        assertTrue(fresh(first, second.copy(url = "https://media.invalid/opaque"), source = origin).isEmpty())
        assertTrue(fresh(first, second, visible = emptyList(), source = origin).isEmpty())
        val collision = row(3, nextName.replace("S01E02", "S01E03")).copy(url = first.url)
        assertTrue(fresh(first, second, collision, source = origin).isEmpty())
        val weaker = row(3, nextName.replace("2160p", "1080p"))
        assertTrue(fresh(weaker, weaker.copy(id = "four"), source = origin).isEmpty())
    }

    @Test fun preservesExactEditionAndDeniesContradictionsAcrossRawRows() {
        val another = candidate.copy(id = "other", url = "https://media.invalid/other", nativePlaybackToken = "other",
            bingeGroup = "torrentio|" + "c".repeat(40))
        val otherEpisode = another.copy(description = candidate.description!!.replace("S01E02", "S01E03"))
        for (clash in listOf(otherEpisode.copy(url = candidate.url), otherEpisode.copy(bingeGroup = candidate.bingeGroup),
            otherEpisode.copy(url = candidate.url + "?token=different"),
            otherEpisode.copy(infoHash = "B".repeat(40), isTorrent = true, url = null),
            otherEpisode.copy(nativePlaybackToken = candidate.nativePlaybackToken))) {
            assertTrue(fresh(candidate, clash, visible = listOf(candidate)).isEmpty())
            assertTrue(fresh(clash, candidate, visible = listOf(candidate)).isEmpty())
        }
        assertTrue(fresh(another, candidate).isEmpty())
        val expired = another.copy(url = "https://media.invalid/expired?exp=1")
        assertTrue(fresh(candidate.copy(url = watched.url + "?token=rotated")).isEmpty())
        val repeated = candidate.copy(videoHash = "a".repeat(16))
        assertTrue(fresh(repeated, otherEpisode.copy(videoHash = "A".repeat(16)), visible = listOf(repeated)).isEmpty())
        assertEquals(listOf(candidate), fresh(expired, candidate))
        val small = another.copy(description = candidate.description.replace("2160p", "1080p"))
        assertEquals(listOf(candidate), fresh(small, candidate))
        val titled = candidate.copy(filename = "Show.S01E02.2160p.BluRay.x265-TEAM.mkv", description = null)
        val origin = watched.copy(filename = "Show.S01E01.2160p.BluRay.x265-TEAM.mkv", description = null)
        assertEquals(listOf(titled), fresh(titled, source = origin))
        for (bad in listOf("Show.S01E02.2160p.WEB-DL.x265-TEAM.mkv", "Show.S01E02.2160p.BluRay.x265-Else.mkv",
            "Show.S01E02.2160p.BluRay.x265.mkv", "Show.S01E02.1080p.BluRay.x265-TEAM.mkv"))
            assertTrue(bad, fresh(titled.copy(filename = bad), source = origin).isEmpty())
    }

    @Test fun refusesWrongUnknownAndUnplayableFiles() {
        for (bad in listOf(
            candidate.copy(url = watched.url), candidate.copy(nativePlaybackToken = watched.nativePlaybackToken),
            candidate.copy(sourceInstallation = SourceInstallation()), candidate.copy(addon = "other"),
            candidate.copy(url = "http://media.invalid/2"), candidate.copy(url = "https://127.0.0.1/2"),
            candidate.copy(url = "https://media.invalid/next?exp=1"), candidate.copy(url = "https://media.invalid/next?e=oops"),
            candidate.copy(url = "https://media.invalid/S01E01.mkv"), candidate.copy(url = "https://media.invalid/next?filename=show.S01E03.mkv"),
            candidate.copy(url = "https://media.invalid/next.m3u8"), candidate.copy(url = "https://user@media.invalid/next"),
            candidate.copy(isTorrent = true), candidate.copy(infoHash = "d".repeat(40)), candidate.copy(isMediaServer = true),
            candidate.copy(communityJsTransport = true), candidate.copy(externalUrl = "https://media.invalid/other"),
            candidate.copy(description = "Different Series S01E02 (2160p x265 10bit Joy).mkv"),
            candidate.copy(quality = "720p"), candidate.copy(url = "https://media.invalid/Show.S01E02.French.2160p.mkv"),
            candidate.copy(url = "https://media.invalid/redirect?url=https%3A%2F%2Fmedia.invalid%2F1"),
            candidate.copy(title = "[AD+] Torrentio 2160p"), candidate.copy(title = "[RD+] Torrentio 4K uncached"),
            candidate.copy(filename = "Show.S01E01.mkv"), candidate.copy(filename = "video.mkv"),
            candidate.copy(description = "Show S01E02 2160p"), candidate.copy(description = "Show 2160p.mkv"),
            candidate.copy(description = "Show S01E02-E03 2160p.mkv"), candidate.copy(description = "Show S01E02 sample 2160p.mkv"),
            candidate.copy(description = candidate.description!!.replace("Joy", "Other")),
            candidate.copy(title = "[RD+] Torrentio S01E03 4K"), candidate.copy(quality = "Show S02E02"),
            candidate.copy(bingeGroup = "Torrentio|" + "b".repeat(40)), candidate.copy(bingeGroup = "torrentio|" + "b".repeat(39)),
            candidate.copy(bingeGroup = "torrentio|" + "ｂ".repeat(40)), candidate.copy(bingeGroup = "torrentio|" + "b".repeat(40) + " "),
        )) assertTrue(fresh(bad).isEmpty())
        for (tag in listOf("fr", "de", "es", "French", "JPN", "Polish", "DE", "SV", "ita", "Swedish", "Audio: UND", "Japanese only", "Dual Audio", "🇩🇪", "English Subs", "ITA")) {
            assertTrue(tag, fresh(candidate.copy(title = candidate.title + " " + tag)).isEmpty())
            assertTrue(tag, fresh(candidate.copy(description = candidate.description + "\n" + tag)).isEmpty())
            assertTrue(tag, fresh(candidate, source = watched.copy(title = watched.title + " " + tag)).isEmpty())
        }
        val later = next.copy(id = "series:1:3", episode = 3)
        assertTrue(fresh(candidate, selected = later, meta = detail.copy(videos = listOf(first, next, later))).isEmpty())
        assertTrue(fresh(candidate, meta = detail.copy(videos = listOf(first, next, next))).isEmpty())
        assertTrue(fresh(candidate, meta = detail.copy(videos = listOf(first, next.copy(hasExplicitSeason = false)))).isEmpty())
        assertTrue(fresh(candidate, meta = detail.copy(videos = listOf(first, next.copy(shuffleBlocked = true)))).isEmpty())
    }

    @Test fun onlyOpaqueDeliveryFieldsCanAccompanyTheExactFile() {
        val signed = "?token=a_b-c.d%2Bf%3D&sig=proof&expires=4102444800"
        val row = candidate.copy(url = candidate.url + signed)
        assertEquals(listOf(row), fresh(row, source = watched.copy(url = watched.url + signed)))
        for (suffix in listOf("?episode=3&audio=fr", "?season=2", "?episode=2", "?audio=und", "?lang=fr",
            "?%65pisode=3", "?token=test&SeAsOn=2", "?redirect=https%3A%2F%2Fmedia.invalid%2Fother",
            "?src=other", "?stream=3", "?s=abcXYZ&e=4102444800", "?s=abcXYZ", "?file=video", "?path=other", "?url=other", "?source=other",
            "?token=proof&Token=second", "?token=proof%26audio%3Dfr", "?token=https%3A%2F%2Fmedia.invalid",
            "?token=proof%253Fepisode%253D3", "?other=unexpected", "?token=", "%3Fepisode%3D3")) {
            assertTrue(suffix, fresh(candidate.copy(url = candidate.url + suffix)).isEmpty())
            assertTrue(suffix, fresh(candidate, source = watched.copy(url = watched.url + suffix)).isEmpty())
        }
    }

    @Test fun everyServiceClaimOnBothReleasesMustAgree() {
        val same = candidate.copy(title = candidate.title + " [RD+] Real-Debrid")
        assertEquals(listOf(same), fresh(same))
        for (claim in listOf("[AD+]", "[PM+]", "TB+", "[DL+]", "[OC+]", "AllDebrid", "All Debrid",
            "Premiumize", "TorBox", "Debrid-Link", "Offcloud", "Easynews", "[AD]", "[ED+]")) {
            assertTrue(claim, fresh(candidate.copy(title = candidate.title + " " + claim)).isEmpty())
            assertTrue(claim, fresh(candidate.copy(quality = claim)).isEmpty())
            assertTrue(claim, fresh(candidate.copy(description = candidate.description + "\n" + claim)).isEmpty())
            assertTrue(claim, fresh(candidate, source = watched.copy(title = watched.title + " " + claim)).isEmpty())
            assertTrue(claim, fresh(candidate, source = watched.copy(quality = claim)).isEmpty())
        }
        assertTrue(fresh(candidate.copy(url = "https://media.invalid/alldebrid/next")).isEmpty())
        assertTrue(fresh(candidate, source = watched.copy(url = "https://media.invalid/torbox/first")).isEmpty())
        assertTrue(fresh(candidate, source = watched.copy(title = watched.title + " S01E03")).isEmpty())
    }

    @Test fun aCorrectMediaMemberCannotOverrideAnotherSeriesClaim() {
        val row = candidate.copy(filename = "Test.Series.S01E02.2160p.mkv", description = null)
        val origin = watched.copy(filename = "Test.Series.S01E01.2160p.mkv", description = null)
        val good = row.copy(title = row.title + "\nTest Series S01E02")
        assertEquals(listOf(good), fresh(good, source = origin))
        val wrong = "Wrong Show S01E02"
        assertTrue(fresh(row.copy(title = row.title + "\n" + wrong), source = origin).isEmpty())
        assertTrue(fresh(row.copy(quality = wrong), source = origin).isEmpty())
        assertTrue(fresh(row.copy(description = wrong), source = origin).isEmpty())
        assertTrue(fresh(row.copy(url = "https://media.invalid/Wrong.Show.S01E02.mkv"), source = origin).isEmpty())
        assertTrue(fresh(row, source = origin.copy(title = origin.title + "\nWrong Show S01E01")).isEmpty())
        assertTrue(fresh(row, source = origin.copy(url = "https://media.invalid/Wrong.Show.S01E01.mkv")).isEmpty())
    }

    @Test fun foreignAudioTagsCannotHideBesideAnEnglishBadge() {
        for (claim in listOf("NLD", "nld", "nl", "nl 2160p", "fra", "Dutch", "Dutch English", "nl English", "[in]")) {
            assertTrue(claim, fresh(candidate.copy(title = candidate.title + " " + claim)).isEmpty())
            assertTrue(claim, fresh(candidate.copy(quality = claim)).isEmpty())
            assertTrue(claim, fresh(candidate, source = watched.copy(title = watched.title + " " + claim)).isEmpty())
        }
    }

    @Test fun opaquePathIdentifiersWithEmbeddedLettersRemainOpaque() {
        val opaque = candidate.copy(url = "https://media.invalid/download/8NL123/7FR2/abc012def")
        assertEquals(listOf(opaque), fresh(opaque))
    }

    @Test fun decodedFileClaimsCannotReplaceTheSelectedMember() {
        for (leaf in listOf("Another.Movie.2020.2160p.mkv", "Other.Movie.mkv", "Another%2EMovie%2E2020%2Emkv",
            "Another%20Movie%202020%202160p", "Other.Movie.2020.2160p", "other.mkv/1234", "other.mkv%2F1234",
            "720p/next", "Test.Series.S01E02.2160p.x265.10bit.Other.mkv", "Test.Series.S01E02.1080p.mkv", "Test.Series.S01E02.French.2160p.mkv",
            "Test.Series.S01E02.%46rench.2160p.mkv", "Test.Series.S01E02.Wrong.Title.2160p.mkv",
            "Test%20Series%20S01E02%20(2160p%20x265%2010bit%20Other).mkv", "Test.Series.S01E02.2160p.x265-OTHER.mkv",
            "Test.Series.S01E02.2160p.mp4", "video.mkv", "Test.Series.S01E02.txt", "Test.Series.S01E02.2160p.mkv%3Fstream%3Dother")) {
            assertTrue(leaf, fresh(candidate.copy(url = "https://media.invalid/$leaf")).isEmpty())
            assertTrue(leaf, fresh(candidate, source = watched.copy(url = "https://media.invalid/" + leaf.replace("S01E02", "S01E01"))).isEmpty())
        }
        for (leaf in listOf("12345", "93fc725e4b8a17c34850d11844cbcb278c12d950?token=opaque",
            "Test.Series.S01E02.2160p.mkv", "Test%20Series%20S01E02%20Cat%27s%20in%20the%20Bag...%20(2160p%20x265%2010bit%20Joy).mkv")) {
            val row = candidate.copy(url = "https://media.invalid/$leaf")
            assertEquals(leaf, listOf(row), fresh(row))
        }
    }

    @Test fun languageWordsInTheSeriesNameAreNotTrackClaims() {
        val origin = watched.copy(description = watched.description!!.replace("Test Series", "Russian Doll"))
        val row = candidate.copy(description = candidate.description!!.replace("Test Series", "Russian Doll"),
            url = "https://media.invalid/Russian.Doll.S01E02.2160p.mkv")
        val show = detail.copy(name = "Russian Doll")
        assertEquals(listOf(row), fresh(row, source = origin, meta = show))
        val labelled = row.copy(title = row.title + "\nRussian Doll")
        assertEquals(listOf(labelled), fresh(labelled, source = origin, meta = show))
        assertTrue(fresh(row.copy(quality = "Russian"), source = origin, meta = show).isEmpty())
        assertTrue(fresh(row.copy(url = "https://media.invalid/Russian.Doll.S01E02.Russian.2160p.mkv"),
            source = origin, meta = show).isEmpty())
    }

    @Test fun mixedTracksWithExplicitEnglishRemainEligibleButSeparateConflictsDoNot() {
        for (tag in listOf("Audio: English + French", "Audio: ENG, FRA", "English+French", "Japanese / English")) {
            val row = candidate.copy(title = candidate.title + "\n" + tag)
            assertEquals(tag, listOf(row), fresh(row, source = watched.copy(title = watched.title + "\n" + tag)))
            assertTrue(fresh(row.copy(quality = "French only")).isEmpty())
            assertTrue(fresh(row.copy(url = "https://media.invalid/Test.Series.S01E02.French.2160p.mkv")).isEmpty())
        }
        val mixed = candidate.copy(url = "https://media.invalid/Test.Series.S01E02.French+English.2160p.mkv")
        assertEquals(listOf(mixed), fresh(mixed))
        for (tag in listOf("English Subs + French", "French audio / English subtitles", "French only + English", "Dual Audio"))
            assertTrue(tag, fresh(candidate.copy(title = candidate.title + "\n" + tag)).isEmpty())
    }

    @Test fun livePresentationCanPrepareButCannotTransferToAnotherDecoderOrTrack() {
        val track = PlayerTrack(1, "Main", "eng", selected = true, channels = 2, fileAudio = true)
        val frame = PlayerState(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = "en",
                audioCodec = "audio/aac", audioChannels = 2), audioTracks = listOf(track), seekLoad = 2L)
        var state: PlayerState? = frame
        val receipt = EpisodeAudioReceipt(video)
        val live = receipt::acceptsCurrent
        receipt.attach { state }
        assertFalse(live(video))
        receipt.observe(frame)
        assertTrue(live(video))
        assertFalse(live(video.copy(mountIdentity = Any())))
        val renewed = watched.copy(url = watched.url + "?token=renewed", nativePlaybackToken = "rotated")
        val remounted = video.copy(url = requireNotNull(renewed.url), mountIdentity = Any())
        assertFalse(live(remounted))
        val refreshed = EpisodeAudioReceipt(remounted)
        refreshed.attach { state }
        assertFalse(refreshed.acceptsCurrent(remounted))
        refreshed.observe(frame)
        val afterRefresh = requireNotNull(WatchedRelease.capture(renewed, remounted, 2160, "en", 2L,
            observedEnglish = refreshed.acceptsCurrent(remounted)))
        assertEquals(listOf(candidate), afterRefresh.freshEpisode(listOf(group(candidate)), listOf(group(candidate)),
            detail, next, prefs, refreshed.acceptsCurrent(remounted), releases) { false }.flatMap { it.streams })
        refreshed.detach()
        assertFalse(refreshed.acceptsCurrent(remounted))
        val proof = requireNotNull(WatchedRelease.capture(watched, video, 2160, "en", 2L, observedEnglish = live(video)))
        assertTrue(proof.observedOnly)
        assertTrue(proof.eligible(listOf(group(candidate)), next, 2L, releases) { false }.isEmpty())
        fun staged(vararg rows: StreamSource) = proof.freshEpisode(listOf(group(*rows)), listOf(group(candidate)),
            detail, next, prefs, live(video), releases) { false }.flatMap { it.streams }
        assertEquals(listOf(candidate), staged(candidate))
        assertTrue(staged(candidate, candidate.copy(nativePlaybackToken = "other")).isEmpty())
        state = frame.copy(audioTracks = listOf(track.copy(lang = "fra")))
        assertTrue(staged(candidate).isEmpty())
        state = frame.copy(seekLoad = 3L)
        assertTrue(staged(candidate).isEmpty())
        state = null
        assertTrue(staged(candidate).isEmpty())
        state = frame
        assertTrue(live(video))
        receipt.detach()
        assertTrue(staged(candidate).isEmpty())
    }

    @Test fun decoderEvidenceIsBoundToTheExactPlayedMount() {
        val selected = PlayerTrack(1, "Main", "eng", selected = true, channels = 2, fileAudio = true)
        val frame = PlayerState(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = "en",
                audioCodec = "audio/aac", audioChannels = 2), audioTracks = listOf(selected), hasEnded = true)
        val audio = EpisodeAudioReceipt(video)
        val playing = frame.copy(hasEnded = false, seekLoad = 2L)
        val eof = playing.copy(hasEnded = true, metadata = PlaybackMetadata())
        assertFalse(audio.accepts(video, eof))
        audio.observe(playing)
        assertTrue(audio.accepts(video, playing))
        // The decoder may clear only metadata one event before EOF.
        audio.observe(playing.copy(metadata = PlaybackMetadata()))
        assertTrue(audio.accepts(video, eof))
        assertTrue(audio.accepts(video, eof.copy(audioTracks = emptyList())))
        assertFalse(audio.accepts(video, eof.copy(hasEnded = false)))
        assertFalse(audio.accepts(video, eof.copy(seekLoad = 3L)))
        assertFalse(audio.accepts(video.copy(mountIdentity = Any()), eof))
        assertFalse(audio.accepts(video, eof.copy(audioTracks = listOf(selected.copy(lang = "fr")))))
        assertFalse(audio.accepts(video, eof.copy(audioTracks = listOf(selected.copy(id = 3)))))
        audio.observe(playing.copy(audioTracks = emptyList()))
        assertFalse(audio.accepts(video, eof))
        assertTrue(frame.confirmedEpisodeEnglish(video, video))
        assertTrue(frame.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK).confirmedEpisodeEnglish(video, video))
        assertFalse(frame.confirmedEpisodeEnglish(video.copy(mountIdentity = Any()), video))
        assertFalse(frame.confirmedEpisodeEnglish(video.copy(watchPartyVideoId = next.id), video))
        for (bad in listOf(frame.copy(hasError = true), frame.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
            frame.copy(metadata = frame.metadata.copy(audioLanguage = "fr")), frame.copy(metadata = frame.metadata.copy(audioTrackId = 4)),
            frame.copy(audioTracks = listOf(selected.copy(fileAudio = false))), frame.copy(audioTracks = listOf(selected.copy(lang = "fra"))),
            frame.copy(audioTracks = listOf(selected, selected.copy(id = 2))))) assertFalse(bad.confirmedEpisodeEnglish(video, video))
    }
    @Test fun aRotatedDirectFileCanNameOnlyItsOwnEpisodeWithoutOpeningArbitrarySelectors() {
        val nextLink = candidate.copy(url = candidate.url + "?s=1&e=2&token=renewed&exp=4102444800")
        val seen = watched.copy(url = watched.url + "?season=1&episode=1&sig=prior&expires=1")
        assertEquals(listOf(nextLink), fresh(nextLink, source = seen))
        assertTrue(fresh(nextLink, source = seen.copy(url = watched.url + "?s=1&e=2")).isEmpty())
        for (query in listOf("season=1&episode=3", "s=1&e=2&e=2", "s=1&e=2&file=episode2", "s=1&e=2&expiry=1",
            "s=1&e=2&source=other", "s=1&e=2&token=a&Token=b", "s=1&e=2&token=a%26source%3Dother"))
            assertTrue(query, fresh(candidate.copy(url = candidate.url + "?" + query)).isEmpty())
    }

}
