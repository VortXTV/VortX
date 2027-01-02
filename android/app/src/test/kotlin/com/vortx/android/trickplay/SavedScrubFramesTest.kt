package com.vortx.android.trickplay

import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.skip.MountedSkipIdentity
import com.vortx.android.model.SubtitleRequestMetadata
import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.PreviewShield
import com.vortx.android.player.SceneAction
import com.vortx.android.player.SceneRange
import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SegmentResolver
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipTimeline
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SavedScrubFramesTest {
    @get:Rule val temp = TemporaryFolder()
    private val show = MediaRef(isSeries = true, imdb = "tt1234567", season = 1, episode = 3)
    private val movie = MediaRef(isSeries = false, imdb = "tt1234567")
    private val video = "tt1234567:1:3"
    private val file = SubtitleRequestMetadata("a.mp4", "0123456789ABCDEF", 123456789L)
    private val shield = PreviewShield(200_000, SkipTimeline(emptyList(), 0.0), emptyList(), false, false)
    private val density = PreviewDensity.STANDARD

    @Test fun confirmExactMovieOrEpisodeWithoutNeedingAWatchHistory() {
        assertEquals("tt1234567", previewVideo(movie, "tt1234567"))
        assertEquals(video, previewVideo(show, video))
        assertEquals("tt1234567:0:3", previewVideo(show.copy(season = 0), "tt1234567:0:3"))
        assertNull(previewVideo(movie, video))
        assertNull(previewVideo(show, "tt1234567"))
        assertNull(previewVideo(show, "tt1234567:1:4"))
        assertNull(previewVideo(show, null))
        assertNull(previewVideo(show.copy(imdb = null, tmdb = 100), video))
        assertNull(previewVideo(show.copy(imdb = "tt1"), "tt1:1:3"))
        assertNull(previewVideo(show.copy(episode = 0), "tt1234567:1:0"))
        assertNull(previewVideo(show.copy(season = null), video))
        assertNull(previewVideo(movie.copy(episode = 1), movie.imdb))
    }

    @Test fun onlyIndependentMatchingCatalogueOrPlaybackAttributionCanSupplyAPreviewIdentity() {
        val timing = requireNotNull(MountedSkipIdentity.create("series", "tt1234567", video, 1, 3, false))
        val next = requireNotNull(MountedSkipIdentity.create("series", "tt1234567", "tt1234567:1:4", 1, 4, false))
        val selected = Playable(url = "unused", title = "A", mediaRef = show, watchPartyVideoId = video)
        val context = PlaybackContext(
            PlaybackContext.Owner("p1", false), "tt1234567", video, "series", 1, 3, "A", null,
            PlaybackContext.Provenance(null, null, false, null, null),
        )
        assertEquals(video, verifiedPreviewVideo(selected.copy(skipIdentity = timing), "p1"))
        assertEquals(video, verifiedPreviewVideo(selected.copy(watchPartyVideoId = null, playbackContext = context), "p1"))
        assertNull(verifiedPreviewVideo(selected.copy(watchPartyVideoId = null, skipIdentity = timing), "p1"))
        assertNull(verifiedPreviewVideo(selected.copy(watchPartyVideoId = "tt1234567:1:4"), "p1"))
        assertNull(verifiedPreviewVideo(selected.copy(skipIdentity = next), "p1"))
        assertNull(verifiedPreviewVideo(selected.copy(playbackContext = context), "p2"))
        for (bad in listOf(
            context.copy(videoId = "tt1234567:1:4"), context.copy(contentId = "tt7654321"),
            context.copy(type = "movie"), context.copy(season = 2), context.copy(episode = 4),
            context.copy(hasExplicitSeason = false), context.copy(hasExplicitEpisode = false),
        )) assertNull(verifiedPreviewVideo(selected.copy(playbackContext = bad), "p1"))
        val tmdb = selected.copy(watchPartyVideoId = "tmdb:123:1:3", mediaRef = show.copy(imdb = null, tmdb = 123))
        assertEquals("tmdb:123:1:3", verifiedPreviewVideo(tmdb, "p1"))
        assertNull(verifiedPreviewVideo(tmdb.copy(watchPartyVideoId = "tmdb:124:1:3"), "p1"))
    }

    @Test fun aSavedFrameAtTheDestinationBeatsAnOlderSafeFrameInMemory() {
        val disk = SavedScrubFrames(temp.newFolder(), "k")
        val memory = LocalTrickplayFrameCache()
        val old = byteArrayOf(1)
        val exact = byteArrayOf(2)
        assertTrue(memory.store(100_000, old))
        disk.save(110_000, exact) { true }
        assertArrayEquals(exact, disk.read(110_000, shield, 0, density, sameInstant = true))
        val candidate = requireNotNull(memory.previewAt(110_000, shield, 0, density))
        assertEquals(100_000L, candidate.timeMs)
        assertArrayEquals(exact, disk.read(110_000, shield, 0, density, closerThan = candidate.timeMs))
        assertNull(disk.read(112_000, shield, 0, density, closerThan = 111_000L))
        assertNull(disk.read(110_000, shield, 0, density, closerThan = 110_000L))
        val hidden = listOf(SceneRange(109_000, 111_000, SceneAction.SKIP))
        assertNull(disk.read(110_000, shield.copy(scenes = hidden), 0, density, closerThan = candidate.timeMs))
    }

    @Test fun localReplaysRequireTheSameViewerEpisodeMeasuredDurationAndFile() {
        val key = requireNotNull(replayKey("p1", video, 200_000, file))
        assertTrue(key.matches(Regex("[a-f0-9]{64}")))
        assertEquals(key, replayKey("p1", video, 200_000, file.copy(filename = "different", videoHash = file.videoHash?.lowercase())))
        assertNotEquals(key, replayKey("p2", video, 200_000, file))
        assertNotEquals(key, replayKey("p1", "tt1234567:1:4", 200_000, file))
        assertNotEquals(key, replayKey("p1", video, 200_001, file))
        assertNotEquals(key, replayKey("p1", video, 200_000, file.copy(videoSize = 9L)))
        assertNotEquals(key, replayKey("p1", video, 200_000, file.copy(videoHash = "0123456789abcde0")))
        assertNull(replayKey("", video, 200_000, file))
        assertNull(replayKey("p1", video, 0, file))
        listOf(null, "abc", "no-value", "0".repeat(16), "a".repeat(40)).forEach {
            assertNull(replayKey("p1", video, 200_000, file.copy(videoHash = it)))
        }
        assertNull(replayKey("p1", video, 200_000, file.copy(videoSize = null)))
    }

    @Test fun replayRoundsOnlyDurationAndLooksAcrossBothBoundariesWithoutChaining() {
        val dir = temp.newFolder()
        fun mount(duration: Long) = requireNotNull(SavedScrubFrames.forReplay(dir, "p1", video, duration, file))
        val still = byteArrayOf(1, 2, 3)
        mount(199_500).save(29_999, still) { true }
        for (duration in listOf(49_500L, 197_500, 198_000, 199_499, 200_000, 200_499, 201_000, 202_499, 350_499)) {
            val disk = mount(duration)
            val now = shield.copy(duration = duration)
            assertArrayEquals("duration $duration", still, disk.read(30_050, now, 0, density))
            assertArrayEquals(still, disk.read(29_999, now, 0, density, sameInstant = true))
            assertArrayEquals(still, disk.read(29_998, now, 0, density))
        }
        assertEquals(1, dir.listFiles()!!.size)
        // Reads of a neighbour never stamp an old frame with a new duration.
        for (duration in listOf(49_499L, 350_500, 351_000))
            assertNull(mount(duration).read(29_999, shield.copy(duration = duration), 0, density))
    }

    @Test fun modernMovieKeysSpanFiveMinutesOnlyForTheSameViewerTitleAndFile() {
        val dir = temp.newFolder()
        val still = byteArrayOf(8)
        fun mount(duration: Long, viewer: String = "p1", id: String = "tmdb:22", metadata: SubtitleRequestMetadata = file) =
            SavedScrubFrames.forReplay(dir, viewer, id, duration, metadata)
        requireNotNull(mount(500_000)).save(30_000, still) { true }
        fun read(duration: Long, viewer: String = "p1", id: String = "tmdb:22", metadata: SubtitleRequestMetadata = file) =
            mount(duration, viewer, id, metadata)?.read(30_000, shield.copy(duration = duration), 0, density)
        assertArrayEquals(still, read(200_000))
        assertArrayEquals(still, read(800_000))
        assertNull(read(199_000))
        assertNull(read(801_000))
        assertNull(read(200_000, viewer = "p2"))
        assertNull(read(200_000, id = "tmdb:23"))
        assertNull(read(200_000, id = "tmdb:22:1:1"))
        assertNull(read(200_000, metadata = file.copy(videoSize = 123456788L)))
        assertNull(read(200_000, metadata = file.copy(videoHash = "0123456789abcde0")))
        assertEquals(1, dir.listFiles()!!.size)
    }

    @Test fun legacyFractionalKeyIsReadableOnlyForTheSameViewerVideoAndVerifiedFile() {
        val dir = temp.newFolder()
        val still = byteArrayOf(4)
        SavedScrubFrames(dir, requireNotNull(replayKey("p1", video, 199_683, file))).save(30_075, still) { true }
        fun lookup(duration: Long = 202_405, viewer: String = "p1", episode: String = video,
            source: SubtitleRequestMetadata = file, plan: PreviewShield = shield): ByteArray? =
            SavedScrubFrames.forReplay(dir, viewer, episode, duration, source)
                ?.read(31_000, plan.copy(duration = duration), 0, density)
        assertArrayEquals(still, lookup())
        assertArrayEquals(still, lookup(source = file.copy(filename = "renewed.mp4")))
        assertNull(lookup(duration = 202_500))
        assertNull(lookup(viewer = "p2"))
        assertNull(lookup(episode = "tt1234567:1:4"))
        assertNull(lookup(source = file.copy(videoSize = 123456788L)))
        assertNull(lookup(source = file.copy(videoHash = "0123456789abcde0")))
        assertNull(lookup(source = file.copy(videoHash = null)))
        assertNull(lookup(plan = shield.copy(scenes = listOf(SceneRange(30_001, 30_015, SceneAction.SKIP)))))
        assertNull(lookup(plan = shield.copy(scenes = null)))
        assertNull(lookup(plan = shield.copy(waiting = true)))
    }

    @Test fun nearestEligibleFrameAcrossNeighbourDurationsWinsWithoutOverwritingSavedFrames() {
        val dir = temp.newFolder()
        fun mount(duration: Long) = requireNotNull(SavedScrubFrames.forReplay(dir, "p1", video, duration, file))
        val older = byteArrayOf(2)
        val nearer = byteArrayOf(3)
        mount(200_000).save(30_000, older) { true }
        mount(202_000).save(30_730, nearer) { true }
        val disk = mount(200_000)
        assertArrayEquals(older, disk.read(30_365, shield, 0, density))
        assertArrayEquals(nearer, disk.read(30_729, shield, 0, density))
        assertArrayEquals(nearer, disk.read(30_750, shield, 0, density))
        assertArrayEquals(nearer, disk.read(30_750, shield, 0, density, closerThan = 30_729))
        assertNull(disk.read(30_750, shield, 0, density, closerThan = 30_730))
        assertNull(disk.read(30_750, shield, 0, PreviewDensity.OFF))
    }

    @Test fun savedCaptureSurvivesRemountAndKeepsCurrentProtectionAndConsent() {
        val dir = temp.newFolder()
        val key = requireNotNull(replayKey("p1", video, 200_000, file))
        val original = byteArrayOf(7, 11)
        SavedScrubFrames(dir, key).save(30_000, original) { true }
        val remount = SavedScrubFrames(dir, key)
        assertArrayEquals(original, remount.read(34_000, shield, 0, density))
        assertArrayEquals(original, remount.read(30_500, shield, 0, density, sameInstant = true))
        assertNull(remount.read(34_000, shield, 0, density, sameInstant = true))
        assertNull(SavedScrubFrames(dir, "other").read(34_000, shield, 0, density))
        assertArrayEquals(original, remount.read(29_999, shield, 0, density))
        assertArrayEquals(original, remount.read(42_001, shield, 0, density))
        assertNull(remount.read(34_000, shield, 0, PreviewDensity.OFF))
        assertNull(remount.read(34_000, shield.copy(waiting = true), 0, density))
        assertNull(remount.read(34_000, shield.copy(scenes = null), 0, density))
        val hidden = listOf(SceneRange(31_000, 32_000, SceneAction.MUTE))
        assertNull(remount.read(34_000, shield.copy(scenes = hidden), 0, density))
        var checks = 0
        remount.save(30_001, byteArrayOf(99)) { ++checks == 1 }
        assertArrayEquals(original, remount.read(34_000, shield, 0, density))
        assertEquals(1, dir.listFiles()!!.size)
        dir.listFiles()!!.single().writeBytes(byteArrayOf(1, 2))
        assertNull(remount.read(34_000, shield, 0, density))
    }

    @Test fun nearestIndexedPictureKeepsRealTimeAcrossGapsAndHonoursTheWholeHiddenRange() {
        val cues = requireNotNull(TrickplayTimeline.parseVtt(
            "WEBVTT\n\n00:00:20.000 --> 00:00:25.000\nsprite.jpg#xywh=0,0,320,180\n\n" +
                "00:00:35.000 --> 00:01:10.000\nsprite.jpg#xywh=320,0,320,180\n",
            2, 2, 320, 180,
        ))
        assertEquals(0, coveredPreview(cues, 20_000, shield)?.tileIndex)
        assertEquals(1, coveredPreview(cues, 35_000, shield)?.tileIndex)
        for (ms in listOf(0L, 19_999, 25_000, 30_000))
            assertEquals(0, coveredPreview(cues, ms, shield)?.tileIndex)
        for (ms in listOf(30_001L, 34_999, 65_001, 70_000, shield.duration - 1))
            assertEquals(1, coveredPreview(cues, ms, shield)?.tileIndex)
        for (ms in listOf(-1L, shield.duration)) {
            assertNull(coveredPreview(cues, ms, shield))
        }
        assertNull(coveredPreview(emptyList(), 21_000, shield))
        assertEquals(0, coveredPreview(cues, 21_000, shield.copy(duration = 24_000))?.tileIndex)
        assertEquals(0, coveredPreview(cues, 33_000, shield.copy(duration = 34_000))?.tileIndex)
        assertNull(coveredPreview(cues, 18_000, shield.copy(duration = 19_000)))
        val credits = SkipTimeline(listOf(SkipSegment(SkipSegment.Kind.CREDITS, 80.0, 90.0)), 0.0)
        assertNull(coveredPreview(cues, 150_000, shield.copy(timeline = credits)))
        val beyondEnd = SkipTimeline(listOf(SkipSegment(SkipSegment.Kind.PREVIEW, 24.0, 27.0)), 0.0)
        assertNull(coveredPreview(cues, 21_000, shield.copy(duration = 24_000, timeline = beyondEnd)))
        assertNull(coveredPreview(cues, 21_000, shield.copy(scenes = null)))
        assertNull(coveredPreview(cues, 21_000, shield.copy(waiting = true)))
        val hidden = listOf(SceneRange(110_000, 120_000, SceneAction.SKIP))
        assertNull(coveredPreview(cues, 21_000, shield.copy(scenes = hidden)))
        val preview = SkipTimeline(listOf(SkipSegment(SkipSegment.Kind.PREVIEW, 23.0, 28.0)), 0.0)
        assertNull(coveredPreview(cues, 21_000, shield.copy(timeline = preview)))
        val story = SegmentCandidate.story(100.0, 110.0, SegmentCandidate.Source.SERVER)
        val protected = SegmentResolver.timeline(listOf(story), 200.0)
        assertNull(coveredPreview(cues, 21_000, shield.copy(timeline = protected)))
    }

    @Test fun onlyWorkerBoundMetadataAssetsCanBeFetched() {
        val sprite = "https://trickplay.vortx.tv/r2/sprites/test.jpg"
        assertNotNull(previewAsset(sprite, true))
        assertNotNull(previewAsset("https://trickplay.vortx.tv/r2/vtt/test.vtt?sig=test", false))
        assertNull(previewAsset(sprite, false))
        listOf("http://trickplay.vortx.tv", "https://trickplay.vortx.tv.test",
            "https://trickplay.vortx.tv:9443", "https://other@trickplay.vortx.tv").forEach {
            assertNull(previewAsset("$it/r2/sprites/test.jpg", true))
        }
        assertNull(previewAsset("$sprite#test", true))
        assertNull(previewAsset("$sprite/../../any.jpg", true))
        assertNull(previewAsset("$sprite/%2e%2e/any.jpg", true))
        assertNull(previewAsset("https://trickplay.vortx.tv/tp/test.jpg", true))
    }
}
