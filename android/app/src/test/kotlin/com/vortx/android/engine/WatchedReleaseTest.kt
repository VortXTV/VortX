package com.vortx.android.engine

import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.usenet.UsenetReleaseMemory
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import org.junit.Assert.*
import org.junit.Test
import kotlin.random.Random

class WatchedReleaseTest {
    private val watched = StreamSource("v1", "Same name", "Show S01E01 1080p WEB-DL English",
        url = "https://cdn.invalid/1", bingeGroup = "cut-A", nativePlaybackToken = "1", sourceInstallation = SourceInstallation())
    private val next = watched.copy(id = "v2", title = "Show S01E02 1080p WEB-DL English",
        url = "https://cdn.invalid/2", nativePlaybackToken = "2")
    private val group = StreamGroup(watched.addon, listOf(next), "https://source.invalid/one")
    private val other = group.copy(base = "https://source.invalid/two",
        streams = listOf(next.copy(title = "Show S01E02 2160p WEB-DL English", nativePlaybackToken = "foreign", sourceInstallation = SourceInstallation())))
    private val proof = requireNotNull(WatchedRelease.capture(watched,
        Playable(watched.url!!, "First", watchPartyVideoId = "1"), 1080, "en", 2L))

    private fun ranked(groups: List<StreamGroup>): List<StreamSource> =
        StreamRanking.rankedCandidates(proof.eligible(groups, Episode("2", "Second", 1, 2), 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false },
            continuity = StreamRanking.signature(watched), binge = watched.bingeGroup,
            prefs = SourcePrefsSnapshot.DEFAULT, automaticBinge = true)

    @Test fun aDirectVideoLeafCanContradictTheAddOnEvenWhenTheSignatureChanges() {
        fun eligible(path: String): Boolean = ranked(listOf(group.copy(streams = listOf(
            next.copy(url = "https://cdn.invalid/$path", filename = "Show.S01E02.1080p.mkv")
        )))).isNotEmpty()
        val relisted = next.copy(url = "https://cdn.invalid/Show.S01E01.mkv?token=new")
        assertTrue(ranked(listOf(group.copy(streams = listOf(relisted)))).isEmpty())
        assertTrue(eligible("Show.S01E02.mkv?prior=Show.S01E01.mkv"))
        assertTrue(eligible("Show.S01E01/video.mkv"))
        assertTrue(eligible("opaque-S01E01-identifier?filename=Show.S01E02.mkv"))
        assertFalse(eligible("opaque-S01E01-identifier?filename=Show.S01E03.mkv"))
        assertTrue(eligible("Show.S01E01%2FShow.S01E02.mkv"))
        for (leaf in listOf("Show.S01E01.mkv?token=new", "Show.%5301E03.MP4", "Show.S01E02-E03.mkv",
            "Show%2FShow.1x01.webm", "show.Season%201%20Episode%203.m4v?next=S01E02")) {
            assertTrue("conflicting media file: $leaf", !eligible(leaf))
        }
    }

    @Test fun directFileCanVetoButCannotSelectTheNextRelease() {
        val origin = watched.copy(filename = "Series.S01E01.1080p.BluRay.x264-TEAM.mkv")
        val seen = requireNotNull(WatchedRelease.capture(origin,
            Playable(watched.url!!, "First", watchPartyVideoId = "1"), 1080, "en", 2L))
        val labelled = "Series.S01E02.1080p.BluRay.x265-TEAM.mkv"
        fun accepted(path: String, multiple: Boolean = false): Boolean {
            val rows = if (multiple) listOf(next.copy(filename = null, url = "https://cdn.invalid/$path"),
                next.copy(filename = null, url = "https://cdn.invalid/unlabelled", nativePlaybackToken = "also-sparse"))
                else listOf(next.copy(filename = labelled, url = "https://cdn.invalid/$path"))
            return seen.eligible(listOf(group.copy(streams = rows)), Episode("2", "Second", 1, 2), 2L,
                UsenetReleaseMemory.Snapshot.EMPTY) { false }.isNotEmpty()
        }
        val other = "Series.S01E02.1080p.BluRay.x265-Else.mkv"
        assertTrue(accepted(labelled))
        assertTrue(accepted("$other/video.mkv?name=$other"))
        assertTrue(accepted("opaque.720p.WEB-DL"))
        assertTrue(accepted("manifest.m3u8"))
        assertFalse(accepted(labelled, multiple = true))
        val mismatches = listOf(other, "Series.S01E02.720p.BluRay.x264-TEAM.mkv",
            "Series.S01E02.1080p.WEB.mkv", "Series.S01E02.1080p.WEB.M4V",
            "Library%2FSeries.S01E02.1080p.WEB%2DDL.x264-TEAM.MKV",
            "Series.S01E02.1080p.WEB-DL.x264-Else.mkv", "Series.S01E02.1920x720i.mkv")
        assertEquals(emptyList<String>(), mismatches.filter { accepted(it) })
    }

    @Test fun aConflictingDirectFilenameCannotBreakAnOtherwiseAmbiguousTie() {
        for (file in listOf(null, "Series.S01E01.1080p.BluRay.x264-TEAM.mkv")) {
            val origin = watched.copy(filename = file)
            val seen = requireNotNull(WatchedRelease.capture(origin,
                Playable(watched.url!!, "First", watchPartyVideoId = "1"), 1080, "en", 2L))
            val first = next.copy(filename = file?.replace("E01", "E02"))
            val second = first.copy(nativePlaybackToken = "another",
                url = "https://cdn.invalid/Series.S01E02.720p.WEB-DL.x264-Else.mkv")
            for (rows in listOf(listOf(first, second), listOf(second, first))) {
                assertTrue(seen.eligible(listOf(group.copy(streams = rows)), Episode("2", "Second", 1, 2), 2L,
                    UsenetReleaseMemory.Snapshot.EMPTY) { false }.isEmpty())
            }
        }
    }

    @Test fun aFourKListingDoesNotOverruleAnInterlacedLowerEpisodeFile() {
        val origin = watched.copy(title = "Show S01E01 2160p WEB-DL English", filename = "Show.S01E01.2160p.mkv")
        val seen = requireNotNull(WatchedRelease.capture(origin,
            Playable(origin.url!!, "First", watchPartyVideoId = "1"), 2160, "en", 2L))
        fun eligible(quality: String): Boolean {
            val candidate = next.copy(title = "Show S01E02 2160p WEB-DL English", filename = "Show.S01E02.$quality.mkv")
            return seen.eligible(listOf(group.copy(streams = listOf(candidate))),
                Episode("2", "Second", 1, 2), 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }.isNotEmpty()
        }
        assertTrue(eligible("2160p"))
        assertTrue(eligible("2160i"))
        assertFalse(eligible("1080i"))
        assertFalse(eligible("1920x1080I"))
        assertFalse(eligible("UHD.1440i"))
        assertFalse(eligible("720i"))
        assertTrue(eligible("1080")) // a bare episode number is not explicit technical evidence
    }

    @Test fun aSharedReleaseIdCannotHideALowerResolutionOrSourceOrDifferentTeam() {
        val origin = watched.copy(filename = "Series.S01E01.1080p.BluRay.x264-TEAM.mkv")
        val seen = requireNotNull(WatchedRelease.capture(origin,
            Playable(watched.url!!, "First", watchPartyVideoId = "1"), 1080, "en", 2L))
        fun eligible(vararg files: String) = seen.eligible(listOf(group.copy(streams = files.mapIndexed { i, name ->
            next.copy(filename = name, url = "https://cdn.invalid/e2-$i", nativePlaybackToken = "item$i")
        })), Episode("2", "Second", 1, 2), 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }.flatMap { it.streams }.map { it.filename }
        val good = "Series.S01E02.1080p.BluRay.x265-Team.mkv"
        assertEquals(listOf(good), eligible(good))
        val smaller = "Series.S01E02.720p.BluRay.x265-TEAM.mkv"
        val lower = "Series.S01E02.1080p.WEB-DL.x264-TEAM.mkv"
        val other = "Series.S01E02.1080p.BluRay.x264-Else.mkv"
        for (bad in listOf(smaller, lower, other)) assertTrue(bad, eligible(bad).isEmpty())
        assertEquals(listOf(good), eligible(smaller, good, lower, other))
        assertEquals(listOf(good), eligible(other, lower, good, smaller))
        val sparse = "Series.S01E02.1080p.BluRay.x265.mkv"
        assertEquals(listOf(good), eligible(sparse, good))
        assertTrue("an unnamed row cannot win a tie by removing contradictory teams", eligible(sparse, other).isEmpty())
        assertTrue("a new token cannot legitimize the wrong episode", eligible("Series.S01E03.1080p.BluRay.x265-Team.mkv").isEmpty())
        assertEquals(1, eligible("Series.S01E02.x265.1080p.BluRay.mkv").size)
        assertTrue("a generic name alone is no reason to veto the add-on", ranked(listOf(
            group.copy(streams = listOf(next.copy(filename = "video.mkv"))))).isNotEmpty())
        val absolute = "Series - 720 [1080p.BluRay].mkv"
        assertTrue(eligible(absolute).isEmpty())
        assertEquals(1, eligible("Series - 02 [1080p.BluRay].mkv").size)
        assertTrue(eligible("Series - 02 [720p.BluRay].mkv").isEmpty())
        val longSeries = next.copy(title = "Series S01E720 1080p BluRay English", filename = absolute,
            url = "https://cdn.invalid/720", nativePlaybackToken = "720")
        assertEquals(listOf(longSeries), seen.eligible(listOf(group.copy(streams = listOf(longSeries))),
            Episode("720", "Episode 720", 1, 720), 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }.flatMap { it.streams })
        for (bad in listOf("Show.S01E02.UHD.BluRay.720p.x265-TEAM.mkv", "Show.S01E02.1280x720.BluRay.x265-TEAM.mkv",
            "Show.S01E02.1080p.BluRay.720p.x265-TEAM.mkv", "Show.S01E02.BluRay.x265-OTHER.mkv",
            "[Other] Show - 02 [1080p.BluRay].x265-Else.mkv", origin.filename!!)) assertTrue(bad, eligible(bad).isEmpty())
        assertEquals(1, eligible("Series {bad('720p')} S01E02.1080p.BluRay.x265-TEAM.mkv").size)
    }

    @Test fun aSparseAutomaticSiblingDoesNotEraseTheWatchedSourceOrTeam() {
        val first = StreamRanking.episodeFile(watched.copy(filename = "[Group-Raws] Show - 01 [1080p.BluRay].mkv"))
        val sparse = StreamRanking.episodeFile(next.copy(title = "Show 1080p English", filename = "Show - 02 [1080p].mkv"))
        val other = StreamRanking.episodeFile(next.copy(filename = "[Other] Show - 03 [1080p.WEB-DL].mkv"))
        assertTrue(first.accepts(sparse, 1080))
        assertFalse(sparse.retaining(first).accepts(other, 1080))
        assertTrue(sparse.retaining(null).accepts(other, 1080))
    }

    @Test fun aNewTokenForTheSameAbsoluteEpisodeCannotWinByEliminatingTheOtherTeam() {
        for (name in listOf("[Group-Raws] Show - 01 [1080p.BluRay].mkv", "[Group-Raws] Show - 01v2 [1080p].mkv")) {
            val origin = watched.copy(filename = name)
            val seen = requireNotNull(WatchedRelease.capture(origin,
                Playable(watched.url!!, "One", watchPartyVideoId = "1"), 1080, "en", 2L))
            fun eligible(vararg rows: StreamSource) = seen.eligible(listOf(group.copy(streams = rows.toList())),
                Episode("2", "Two", 1, 2), 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }
            val repeated = next.copy(filename = "Folder/$name")
            val other = next.copy(filename = "[Other] Show - 02 [1080p.BluRay].mkv", nativePlaybackToken = "3")
            assertTrue(name, eligible(repeated, other).isEmpty())
            assertTrue(name, eligible(repeated).isEmpty())
            assertEquals(1, eligible(next.copy(filename = name.replace("01", "02"))).size)
        }
    }

    @Test fun technicalTagsAndLanguageDoNotBecomeTeamNames() {
        fun team(name: String) = StreamRanking.episodeFile(next.copy(filename = name)).team
        for (tag in listOf("DualAudio", "MultiSubs", "UHD", "ENG", "HEVC", "AAC", "FECAB438"))
            assertNull(tag, team("[$tag] Show - 02 [1080p].mkv"))
        val group = team("[Group-Raws] Show - 01 [1080p].mkv")
        assertNotNull(group)
        assertEquals(group, team("[group-raws] Show - 02 [1080p].mkv"))
        val masked = next.copy(title = "Show 1080p English REMUX", filename = "Show.S01E02.WEB-DL.1080p.x265-TEAM.mkv")
        assertFalse(StreamRanking.episodeFile(watched.copy(title = "1080p English REMUX")).accepts(StreamRanking.episodeFile(masked), 1080))
    }

    @Test fun automaticRankingMustRemoveIneligibleRowsBeforeHandleDeduplication() {
        val differentCut = next.copy(id = "alternate", bingeGroup = "different", nativePlaybackToken = "other")
        repeat(100) { seed ->
            val good = group.copy(streams = listOf(next, differentCut).shuffled(Random(seed)))
            assertEquals(listOf(next), ranked(listOf(other, good).shuffled(Random(seed))))
        }
    }

    @Test fun aMissingReleaseNeedsAChoiceEvenWhenTheFallbackScoresHigher() {
        assertTrue(ranked(listOf(other)).isEmpty())
        for (bad in listOf(next.copy(bingeGroup = null), next.copy(bingeGroup = " "),
            next.copy(title = "Show S01E02 1080p WEB-DL French"), next.copy(title = "Show S01E02 1080p"),
            next.copy(title = "Show S01E02 English"), next.copy(title = "Show S01E02 720p WEB-DL English"),
            next.copy(title = "Show S01E02 1080p WEB-DL English uncached"), next.copy(nativePlaybackToken = null))) {
            assertTrue(ranked(listOf(group.copy(streams = listOf(bad)))).isEmpty())
        }
    }

    @Test fun aManualListCapCannotHideTheOnlyAdmittedSibling() {
        val rows = List(80) { index -> other.streams.single().copy(
            id = if (index == 0) next.id else "foreign-$index", nativePlaybackToken = "other-$index") }
        val groups = listOf(other.copy(streams = rows), group)
        val manual = StreamRanking.rankedCandidates(groups, continuity = null, prefs = SourcePrefsSnapshot.DEFAULT).take(20)
        assertFalse(next in manual)
        assertEquals(listOf(next), ranked(groups))
        assertTrue(ranked(groups + group).isEmpty())
    }

    @Test fun aRepeatedFileOrAmbiguousCutCannotWinByRowOrder() {
        assertTrue(ranked(listOf(group.copy(streams = listOf(next, next.copy(fileIdx = 2))))).isEmpty())
        assertTrue(ranked(listOf(group, group)).isEmpty())
        assertTrue(ranked(listOf(group.copy(streams = listOf(next, next.copy(id = "other", url = "https://cdn.invalid/other",
            nativePlaybackToken = "unknown-cut"))))).isEmpty())
    }
    @Test fun aQueryCanVetoButNeverSelectASuccessor() {
        fun row(query: String) = next.copy(url = "https://cdn.invalid/Show.S01E02.mkv?$query")
        fun accepts(vararg rows: StreamSource) = ranked(listOf(group.copy(streams = rows.toList()))).isNotEmpty()
        for (query in listOf("s=1&e=2", "Season=1&episode=02", "season=1&episode=2&e=4102444800"))
            assertTrue(query, accepts(row(query)))
        for (query in listOf("s=1&e=3", "season=1&episode=3", "season=1", "episode=2", "e=2", "S=1&s=1&e=2",
            "s=1&e=2&episode=2", "s=1&e=2&exp=1", "s=1&e=2&filename=Show.S01E03.mp4",
            "s=1&e=2&file=Show.S01E02.mkv&File=Show.S01E03.mkv", "s=opaque&e=2", "e=1700000000", "s=1&e=2&X-Amz-Expires=60"))
            assertFalse(query, accepts(row(query)))
        assertFalse(accepts(row("s=1&e=2"), row("s=1&e=3").copy(nativePlaybackToken = "other")))
    }

    @Test fun opaqueSelectorsArePartOfTheSameFileAcrossDeliveryRefreshes() {
        val old = watched.copy(url = watched.url + "?s=abcXYZ&e=1700000000", videoHash = "12345678abcdef12", videoSize = 300L)
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "1", "series", 1, 1,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null))
        val mounted = Playable(requireNotNull(old.url), "Show", watchPartyVideoId = "1", playbackContext = context)
        val held = requireNotNull(WatchedRelease.capture(old, mounted, 1080, "en", 2L))
        for (s in listOf("s=abcXYZ&", "s=different&", "")) {
            val link = "https://cdn.invalid/file?${s}e=4102444800"
            val fresh = old.copy(url = link, nativePlaybackToken = "renewed")
            val rows = held.eligible(listOf(group.copy(streams = listOf(fresh))), null, 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }
            assertEquals(s, s == "s=abcXYZ&", rows.isNotEmpty())
            assertEquals(s, s == "s=abcXYZ&", held.permits(mounted.copy(url = link)))
        }
    }

    @Test fun theWatchedOriginalTitleSurvivesTheFinalDeliveryCheck() {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "tt222", "1", "series", 2, 5,
            "Frieren Beyond Journey's End", null, PlaybackContext.Provenance(null, null, false, null, null))
        val file = "[Team] Sousou no Frieren S2 - 05 (1080p).mkv"
        fun url(name: String) = "https://cdn.invalid/" + java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20")
        val origin = watched.copy(url = url(file), filename = file, title = "1080p WEB-DL English")
        val playing = Playable(requireNotNull(origin.url), "First", watchPartyVideoId = "1", playbackContext = context)
        val held = requireNotNull(WatchedRelease.capture(origin, playing, 1080, "en", 2L))
        val nextFile = file.replace("05", "06")
        val next = playing.copy(url = url(nextFile), watchPartyVideoId = "2",
            playbackContext = context.copy(videoId = "2", episode = 6))
        assertTrue(held.permits(playing))
        assertTrue(held.permits(next))
        val pending = next.playbackContext!!.copy(title = context.contentId)
        assertTrue(held.permits(next.copy(playbackContext = pending)))
        assertFalse(held.permits(next.copy(playbackContext = pending, url = url(nextFile.replace("Frieren", "Other")))))
        assertFalse(held.permits(next.copy(playbackContext = pending.copy(title = context.title, nativeSessionRevision = 3))))
        val stale = requireNotNull(WatchedRelease.capture(origin.copy(filename = nextFile), playing, 1080, "en", 2L))
        assertFalse(stale.permits(next))
        assertTrue(held.permits(next.copy(url = url(nextFile.replace("Sousou no Frieren", context.title)))))
        assertFalse(held.permits(next.copy(url = url(nextFile.replace("Frieren", "Other")))))
        assertFalse(held.permits(next.copy(url = url(nextFile.replace("S2", "S3")))))
        assertFalse(held.permits(next.copy(transportUrl = url(file))))
        assertFalse(held.permits(next.copy(playbackContext = next.playbackContext!!.copy(contentId = "other"))))
        assertFalse(held.permits(next.copy(playbackContext = next.playbackContext!!.copy(
            owner = PlaybackContext.Owner("other", true)))))
    }

    @Test fun sameFileRefreshKeepsTheMountedEpisodeAndChecksTheResolvedLink() {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "1", "series", 1, 1,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null))
        val old = watched.copy(url = watched.url + "?s=1&e=1&exp=1", videoHash = "12345678abcdef12", videoSize = 300L)
        val mounted = Playable(requireNotNull(old.url), "Show", watchPartyVideoId = "1", playbackContext = context)
        val held = requireNotNull(WatchedRelease.capture(old, mounted, 1080, "en", 2L))
        fun check(query: String, allowed: Boolean) {
            val fresh = old.copy(url = "https://cdn.invalid/file?$query", nativePlaybackToken = "fresh")
            val rows = held.eligible(listOf(group.copy(streams = listOf(fresh))), null, 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }
            assertEquals(query, allowed, rows.isNotEmpty())
            assertEquals(query, allowed, held.permits(mounted.copy(url = requireNotNull(fresh.url))))
        }
        check("season=1&episode=1&e=4102444800", true)
        check("s=1&e=1&sig=renewed", true)
        check("s=1&e=2", false)
        check("s=1&e=1&expires=1", false)
        check("s=1&e=1&filename=Show.S01E02.mp4", false)
        check("s=abcXYZ&e=4102444800", false)
        check("season=1&episode=1&episode=1", false)
        assertFalse(held.permits(mounted.copy(url = "https://cdn.invalid/file?s=1&e=1",
            playbackContext = context.copy(type = "movie"))))
        assertFalse(held.permits(mounted.copy(url = "https://cdn.invalid/file?s=1&e=1",
            transportUrl = "https://cdn.invalid/other?s=1&e=2")))
    }

}
