package com.vortx.android.player

import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SegmentResolver
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipTimeline
import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sources.trackViewerScope
import com.vortx.android.sync.RevisionContext
import com.vortx.android.trickplay.LocalTrickplayFrameCache
import com.vortx.android.trickplay.PreviewSharing
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class SeekPreviewPolicyTest {
    @Test fun onlySupportedChoicesSurviveStorage() {
        assertEquals(0, SeekPreviewSettings().delayMs)
        assertEquals(10_000L, SeekPreviewSettings().density.everyMs)
        for (density in PreviewDensity.entries) for (delay in SeekPreviewSettings.delays) {
            val options = SeekPreviewSettings(density, delay)
            assertEquals(options, SeekPreviewSettings.decode(options.encode()))
        }
        assertEquals(PreviewDensity.OFF, SeekPreviewSettings.decode("OFF:abc").density)
        assertEquals(PreviewDensity.OFF, SeekPreviewSettings.decode("trick:1").density)
        assertEquals(250, SeekPreviewSettings.decode("STANDARD:-90").delayMs)
        assertEquals(5_000L, PreviewDensity.DENSE.everyMs)
        assertEquals(20_000L, PreviewDensity.LIGHT.everyMs)
    }

    private val story = SegmentCandidate.story(100.0, 110.0, SegmentCandidate.Source.SERVER)
    private val protected = SegmentResolver.timeline(listOf(story), 200.0)
    private val scenes = listOf(SceneRange(30_000, 33_000, SceneAction.MUTE))
    private val shield = PreviewShield(200_000, protected, scenes, waiting = false, spoilerSafe = true)

    @Test fun neverCrossAStoryOrRevealAHiddenFrameEvenForASafeDestination() {
        assertTrue(shield.allows(12_000, 14_000, 15_000))
        assertFalse(shield.allows(13_000, 20_000, 15_000))
        assertFalse(shield.allows(100_000, 111_000, 180_000))
        assertFalse(shield.allows(99_999, 100_001, 180_000))
        assertTrue(shield.allows(110_000, 110_000, 180_000))
        assertFalse(shield.allows(30_000, 35_000, 50_000))
        assertFalse(shield.allows(-1, 20, 100))
        assertFalse(shield.allows(40, 30, 100))
        assertFalse(shield.allows(199_999, 200_000, 201_000))
        assertFalse(shield.copy(waiting = true).allows(10, 25, 100))
        assertFalse(shield.copy(scenes = null).allows(10, 25, 100))
        assertTrue(shield.copy(spoilerSafe = false).allows(12_000, 12_001, 10_000))
        val incomplete = SegmentResolver.timeline(listOf(SegmentCandidate.incompleteCache), 200.0)
        assertFalse(shield.copy(timeline = incomplete).allows(10, 25, 100))
        val tail = SegmentResolver.timeline(listOf(story.copy(end = Double.POSITIVE_INFINITY)), 200.0)
        assertFalse(shield.copy(timeline = tail).allows(145_000, 145_001, 160_000))
        for (kind in listOf(SkipSegment.Kind.CREDITS, SkipSegment.Kind.PREVIEW)) {
            val credits = SkipTimeline(listOf(SkipSegment(kind, 175.0, 180.0)), 0.0)
            assertFalse(shield.copy(timeline = credits).allows(176_000, 176_000, 187_000))
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun deliberateScrubsReadAvailableFramesImmediatelyAndRespectAnExplicitDelay() = runTest {
        val current = shield.copy(spoilerSafe = false)
        val defaults = SeekPreviewSettings.decode(null)
        val frame = defaults.readAt(12_045, current, { 5_000L }) { "cached" }
        assertEquals("cached", frame)
        assertEquals(0L, testScheduler.currentTime)
        val delayed = SeekPreviewSettings.decode("STANDARD:250")
        assertEquals("cached", delayed.readAt(12_045, current, { 5_000L }) { "cached" })
        assertEquals(250L, testScheduler.currentTime)
        assertNull(defaults.readAt(30_075, current, { 5_000L }) { error("restricted scene") })
    }

    @Test fun sameLoadKeepsItsFirstDurationAndSheetOwnerThroughJitter() {
        val source = PlayerPlaybackSessionKey(7, Playable(url = "unused", title = "HDR"), 1)
        val engine = Any()
        val viewer = Any()
        val first = PreviewTimeline(source, engine, viewer, 17, 3_601_000)
        for (ms in listOf(3_601_001L, 3_602_000, 3_603_499, 3_598_500, 3_601_000)) {
            assertTrue(first.ownsClock(17, ms))
            val same = first.follow(source.copy(), engine, viewer, 17, ms)
            assertSame(first, same)
            assertEquals(3_601_000L, same.durationMs)
        }
        for ((ref, window) in listOf(
            MediaRef(isSeries = false, imdb = "tt1234567") to 300_000L,
            MediaRef(isSeries = true, imdb = "tt1234567", season = 1, episode = 3) to 150_000L,
        )) {
            val original = source.copy(playable = source.playable.copy(mediaRef = ref))
            val anchor = PreviewTimeline(original, engine, viewer, 17, 3_601_000)
            for (delta in listOf(-window, window)) {
                val edge = anchor.durationMs + delta
                val same = anchor.follow(original, engine, viewer, 17, edge)
                assertSame(anchor, same)
                // Corrections must not slide the anchor and admit a different edit.
                val outside = edge + (if (delta < 0L) -1L else 1L)
                assertFalse(same.ownsClock(17, outside))
                assertNotSame(anchor, same.follow(original, engine, viewer, 17, outside))
            }
            assertSame(anchor, anchor.follow(original, engine, viewer, 17, 0))
            assertNotSame(anchor, anchor.follow(original, engine, Any(), 17, 0))
            assertNotSame(anchor, anchor.follow(original, engine, viewer, 18, 0))
            val waiting = PreviewTimeline(original, engine, viewer, 17, 0)
            assertNotSame(waiting, waiting.follow(original, engine, viewer, 17, 90_000))
        }
        assertFalse(first.ownsClock(17, 0))
        assertFalse(first.ownsClock(18, 3_601_000))
    }

    @Test fun equalDurationCannotCarryASheetAcrossViewerSourceOrLoadChanges() {
        val source = PlayerPlaybackSessionKey(7, Playable(url = "unused", title = "HDR"), 1)
        val engine = Any()
        val viewer = Any()
        val initial = PreviewTimeline(source, engine, viewer, 17, 3_601_000)
        val replacements = listOf(
            initial.follow(source, engine, Any(), 17, 3_601_000),
            initial.follow(source, Any(), viewer, 17, 3_601_000),
            initial.follow(source, engine, viewer, 18, 3_601_000),
            initial.follow(source.copy(revision = 2), engine, viewer, 17, 3_601_000),
            initial.follow(source.copy(outerSessionId = 8), engine, viewer, 17, 3_601_000),
            initial.follow(source.copy(playable = source.playable.copy()), engine, viewer, 17, 3_601_000),
        )
        for (next in replacements) assertNotSame(initial, next)
    }

    @Test fun previewsNeverUseAnotherLoadEvenWithAnIdenticalUrlAndDuration() {
        val frame = byteArrayOf(1, 2, 3)
        val session = LocalTrickplayFrameCache()
        val next = LocalTrickplayFrameCache()
        assertTrue(session.store(24_000, frame))
        assertSame(frame, session.previewAt(25_000, shield, 55_000, PreviewDensity.DENSE)?.jpeg)
        assertNull(next.previewAt(25_000, shield, 55_000, PreviewDensity.DENSE))
        assertNull(session.previewAt(23_999, shield, 55_000, PreviewDensity.DENSE))
        assertNull(session.previewAt(24_000, shield, 24_000, PreviewDensity.OFF))
        assertNull(session.previewAt(26_000, shield, 25_000, PreviewDensity.DENSE))
        assertNull(session.previewAt(34_000, shield, 55_000, PreviewDensity.LIGHT))
        assertTrue(session.store(50_000, frame))
        assertNull(session.previewAt(63_000, shield, 76_000, PreviewDensity.STANDARD))
        assertSame(frame, session.previewAt(63_000, shield, 76_000, PreviewDensity.LIGHT)?.jpeg)
        assertNull(session.previewAt(73_000, shield, 76_000, PreviewDensity.LIGHT))
        assertTrue(session.store(29_200, frame))
        assertNull("A revised scene can cover the capture margin",
            session.previewAt(29_500, shield, 45_000, PreviewDensity.DENSE))
        session.clear()
        assertNull(session.previewAt(52_000, shield, 81_000, PreviewDensity.DENSE))
    }

    @Test fun memoryOnlyFramesHaveHardEntryAndByteLimits() {
        val cache = LocalTrickplayFrameCache()
        assertFalse(cache.store(200, ByteArray(192 * 1024 + 1)))
        assertFalse(cache.store(-1, byteArrayOf(1)))
        repeat(600) { assertTrue(cache.store(it * 5_000L, byteArrayOf(2))) }
        assertFalse(cache.store(4_000_000L, byteArrayOf(2)))
        cache.clear()
        val frame = ByteArray(128 * 1024)
        repeat(128) { assertTrue(cache.store(it * 5_000L, frame)) }
        assertFalse(cache.store(4_000_000L, frame))
    }

    @Test fun onlyClearSdrFramesCanBeCopiedAtABoundedSize() {
        assertEquals(480 to 270, surfacePreviewSize(1920, 1080, 480, true, true, false))
        assertEquals(180 to 320, surfacePreviewSize(1080, 1920, 320, true, true, false))
        assertEquals(480 to 270, surfacePreviewSize(3840, 2160, Int.MAX_VALUE, true, true, false))
        assertNull(surfacePreviewSize(1920, 1080, 480, false, true, false))
        assertNull(surfacePreviewSize(1920, 1080, 480, true, false, false))
        assertNull(surfacePreviewSize(1920, 1080, 480, true, true, true))
        assertNull(surfacePreviewSize(0, 720, 480, true, true, false))
        assertNull(surfacePreviewSize(3840, 2160, -10, true, true, false))
        assertNull(surfacePreviewSize(Int.MAX_VALUE, Int.MAX_VALUE, 480, true, true, false))
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun delayAndCancellationDoNotDecodeOrPublishAPreviousDestination() = runTest {
        val options = SeekPreviewSettings(PreviewDensity.STANDARD, 500)
        var playhead: Long? = 55_000
        var decodes = 0
        suspend fun read(at: Long, elapsed: Long = 2) = options.readAt(at, shield, { playhead }) {
            decodes++
            delay(elapsed)
            "frame"
        }
        val old = async { read(12_000) }
        testScheduler.advanceTimeBy(499)
        assertEquals(0, decodes)
        old.cancel()
        val retired = async { read(15_000) }
        testScheduler.advanceTimeBy(501)
        assertEquals(1, decodes)
        playhead = null
        assertNull(retired.await())
        assertNull(read(12_000))
        playhead = 55_000
        assertNull(read(30_001))
        assertEquals(1, decodes)
        assertNull(read(15_000, 301))
        assertEquals("frame", read(15_000))
        assertEquals(3, decodes)
        assertNull(options.copy(density = PreviewDensity.OFF).readAt(15_000, shield, { playhead }) { "leak" })
    }

    @Test fun noRepeatedOrStaleCaptureOnSeekSourcePauseOrBadTiming() {
        val stamp = CaptureStamp(5, 2, 200_000, 12_000)
        assertTrue(stamp.matches(stamp.copy(position = 12_300)))
        assertFalse(stamp.matches(stamp.copy(load = 6)))
        assertFalse(stamp.matches(stamp.copy(revision = 3)))
        assertFalse(stamp.matches(stamp.copy(duration = 201_000)))
        assertFalse(stamp.matches(stamp.copy(position = 11_999)))
        assertFalse(stamp.matches(stamp.copy(position = 35_000)))
        val budget = PreviewBudget()
        assertFalse(budget.begin(0, 10_000, PreviewDensity.OFF))
        assertTrue(budget.begin(0, 10_000, PreviewDensity.DENSE))
        assertTrue(budget.finish(40, 8_000))
        assertFalse(budget.begin(100, 20_000, PreviewDensity.DENSE))
        assertFalse(budget.begin(8_000, 10_000, PreviewDensity.DENSE))
        assertTrue(budget.begin(9_000, 16_000, PreviewDensity.DENSE))
        assertFalse(budget.finish(10_000, 8_000))
        assertFalse(budget.begin(15_000, 25_000, PreviewDensity.DENSE))
    }

    @Test fun enforceHardLimitsOnTimeCountAndStorageAcrossSettingChanges() {
        for ((latency, size, count) in listOf(Triple(400L, 1_000, 30), Triple(1L, 128 * 1024, 128), Triple(1L, 100, 600))) {
            val budget = PreviewBudget()
            repeat(count) { i ->
                val now = i * 20_000L
                assertTrue(budget.begin(now, now + 20_000, if (i % 2 == 0) PreviewDensity.LIGHT else PreviewDensity.STANDARD))
                assertTrue(budget.finish(now + latency, size))
            }
            assertFalse(budget.begin(32_000_000, 31_000_000, PreviewDensity.DENSE))
        }
        val budget = PreviewBudget()
        assertTrue(budget.begin(1, 10_000, PreviewDensity.STANDARD))
        assertFalse(budget.finish(150, 192 * 1024 + 1))
    }

    @Test fun perProfileChoicesNeverGrantUploadsOrFollowAReplacementViewer() {
        val viewer = TrackViewer(PlaybackOwnerToken(), Any(), "adult", "scope", "synthetic")
        var active: TrackViewer? = viewer
        val context = RevisionContext()
        val first = PreviewSharing(context, viewer) { active }
        val options = SeekPreviewSettings(PreviewDensity.DENSE, 500)
        val updates = mutableListOf<SeekPreviewSettings>()
        val observer = first.observePreviews { updates.add(it) }
        assertTrue(first.setPreviews(options))
        assertEquals(listOf(options), updates)
        observer.close()
        assertEquals(options, PreviewSharing(context, viewer) { active }.previews())
        assertFalse(first.enabled())
        val replacement = TrackViewer(viewer.epoch, Any(), "adult2", "another", "synthetic")
        active = replacement
        val next = PreviewSharing(context, replacement) { active }
        assertEquals(SeekPreviewSettings(), next.previews())
        assertFalse(first.setPreviews(SeekPreviewSettings()))
        assertEquals(PreviewDensity.OFF, first.previews().density)
        active = null
        assertFalse(next.setPreviews(options))
        active = viewer
        assertEquals(options, first.previews())
        assertTrue(first.setPreviews(SeekPreviewSettings(PreviewDensity.OFF)))
        assertEquals(listOf(options), updates)
    }

    @Test fun rosterReplacementAndDeletionNeverReviveUploadPermissionOrClearOtherViewers() {
        val context = RevisionContext()
        var active: TrackViewer? = null
        val preferences = context.getSharedPreferences(PreviewSharing.FILE, 0)
        preferences.edit().putString("movie-focus", "keep").apply()
        fun select(id: String, owner: String = "one", slot: String = "local"): PreviewSharing {
            val viewer = TrackViewer(PlaybackOwnerToken(), Any(), id, trackViewerScope(owner, id, slot), owner)
            active = viewer
            return PreviewSharing(context, viewer) { active }
        }
        val adjusted = SeekPreviewSettings(PreviewDensity.DENSE, 500)
        val stale = select("removed")
        for (next in listOf<() -> PreviewSharing>({ stale }, { select("kept") }, { select("other-slot") },
            { select("removed", "two") })) {
            val row = next()
            row.setEnabled(true)
            assertTrue(row.enabled())
            assertTrue(row.setPreviews(adjusted))
        }
        active = null
        TrackPreferencesStore.retainMediaChoices(context, "one", mapOf("kept" to "local", "other-slot" to "new"))
        assertTrue(select("kept").enabled())
        assertEquals(adjusted, select("removed", "two").previews())
        assertFalse(select("other-slot").enabled())
        val recreated = select("removed")
        stale.setEnabled(true)
        assertFalse(recreated.enabled())
        assertEquals(SeekPreviewSettings(), recreated.previews())
        TrackPreferencesStore.forgetPriorities(context, "one", "kept")
        assertFalse(select("kept").enabled())
        assertTrue(select("removed", "two").enabled())
        assertEquals("keep", preferences.getString("movie-focus", null))
    }

    @Test fun dpadPreviewUsesASeparateDestinationAndSeeksOnlyAfterConfirmation() {
        val cursor = PreviewCursor()
        assertNull(cursor.commit())
        cursor.start(15_000, 50_000)
        cursor.move(-20_000)
        assertEquals(0L, cursor.target)
        cursor.move(Long.MAX_VALUE)
        assertEquals(50_000L, cursor.target)
        cursor.cancel()
        assertNull(cursor.commit())
        cursor.start(12_000, 50_000)
        cursor.move(20_000)
        assertEquals(32_000L, cursor.commit())
        assertNull(cursor.commit())
    }
}
