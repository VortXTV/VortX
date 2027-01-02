package com.vortx.android.trailer

import android.view.KeyEvent
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.tv.TvPreviewFocus
import com.vortx.android.ui.prefs.AmbientEffects
import com.vortx.android.ui.prefs.ambientMotion
import com.vortx.android.ui.prefs.artworkDecodeSize
import com.vortx.android.ui.prefs.browseArtworkLimit
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PreviewPresentationTest {
    @Test fun aRetiringCardCannotClearItsReplacementOrAdmitTheOldPoster() {
        val card = Any()
        val next = Any()
        val focus = TvPreviewFocus()
        val original = MetaItem("movie", MediaType.MOVIE, "First")
        val replacement = original.copy(type = MediaType.SERIES)
        assertFalse(focus.owns(original))
        focus.update(card, original, true)
        assertTrue(focus.owns(original.copy(description = "More information")))
        assertFalse(focus.owns(replacement))
        focus.update(next, replacement, true)
        focus.update(card, original, false)
        assertTrue(focus.owns(replacement))
        assertFalse(focus.owns(original))
        focus.update(next, replacement, false)
        assertFalse(focus.owns(replacement))
    }

    @Test fun migratedViewersKeepThePreviousDelayFramingAndConsent() {
        val before = TrailerAutoplay.decode("""{"trailerAutoplaySound":true,"phoneEnabled":true}""")
        assertEquals(TrailerAutoplay(sound = true, phoneEnabled = true), before)
        assertEquals(3_000L, before.delay.millis)
        assertEquals(PreviewFraming.FILL, before.framing)
        assertEquals(PreviewFocal.CENTER, before.focal)
        assertEquals(TrailerAutoplay(), TrailerAutoplay.decode("""{"delay":-1,"framing":"stretch","focal":{}}"""))
        for (dwell in PreviewDelay.entries) for (frame in PreviewFraming.entries) for (focus in PreviewFocal.entries) {
            val chosen = before.copy(delay = dwell, framing = frame, focal = focus)
            assertEquals(chosen, TrailerAutoplay.decode(chosen.encode()))
        }
    }

    @Test fun aFocusBurstOnlyResolvesTheLastEligibleTitleAndRevocationDropsBothAsyncBoundaries() = runTest {
        val requests = mutableListOf<Int>()
        var active = true
        var result: String? = null
        fun schedule(title: Int) = launch {
            result = resolveAfterDwell(PreviewDelay.ONE, { active }, {
                requests += title
                delay(15)
                title.toString()
            }) { key ->
                requests += 100 + title
                delay(10)
                key
            }
        }
        repeat(12) { i ->
            val job = schedule(i)
            advanceTimeBy(80)
            job.cancelAndJoin()
        }
        val last = schedule(12)
        advanceTimeBy(999)
        assertTrue(requests.isEmpty())
        advanceTimeBy(1)
        runCurrent()
        assertEquals(listOf(12), requests)
        last.join()
        assertEquals("12", result)
        active = false
        schedule(13).join()
        assertEquals(listOf(12, 112), requests)
        assertNull(result)
        active = true
        val lookup = schedule(14)
        advanceTimeBy(1_010)
        active = false
        lookup.join()
        assertEquals(listOf(12, 112, 14), requests)
        assertNull(result)
        active = true
        val resolving = schedule(15)
        advanceTimeBy(1_020)
        active = false
        resolving.join()
        assertEquals(listOf(12, 112, 14, 15, 115), requests)
        assertNull(result)
        for (setting in PreviewDelay.entries) {
            val start = testScheduler.currentTime
            resolveAfterDwell(setting, { true }, { "one" }) { it }
            assertEquals(setting.millis, testScheduler.currentTime - start)
        }
    }

    @Test fun frameBoundsMatchTheMeasuredSurfaceAndFocalPointWithoutStretching() {
        fun rect(mode: PreviewFraming, focus: PreviewFocal, ratio: Double = 2.0) =
            previewFrame(800, 600, ratio, mode, focus)
        assertEquals(PreviewFrame(0, 100, 800, 400), rect(PreviewFraming.FIT, PreviewFocal.LEFT))
        assertEquals(PreviewFrame(-200, 0, 1_200, 600), rect(PreviewFraming.FILL, PreviewFocal.CENTER))
        assertEquals(0, rect(PreviewFraming.FILL, PreviewFocal.LEFT).x)
        assertEquals(-400, rect(PreviewFraming.FILL, PreviewFocal.RIGHT).x)
        assertEquals(-200, rect(PreviewFraming.FILL, PreviewFocal.BOTTOM, 1.0).y)
        assertEquals(0, rect(PreviewFraming.FILL, PreviewFocal.TOP, 1.0).y)
        val zoom = rect(PreviewFraming.ZOOM, PreviewFocal.BOTTOM)
        assertTrue(zoom.width > 1_200 && zoom.width == 2 * zoom.height)
        assertEquals(600, zoom.y + zoom.height)
        for (invalid in listOf(Double.NaN, -1.0, Double.POSITIVE_INFINITY, 0.0)) {
            assertEquals(PreviewFrame(0, 0, 800, 600), rect(PreviewFraming.FILL, PreviewFocal.RIGHT, invalid))
        }
    }

    @Test fun preserveExistingIdleBackdropForSilentAndAudiblePhoneAndTvPreviews() {
        val lease = PreviewExpansion(Any(), fadesPage = true)
        val target = lease.target(playing = true, idle = true)
        assertEquals(PreviewTarget.BACKDROP, target)
        for (gain in listOf(0f, 0.4f)) {
            assertEquals(gain, lease.volume(target, presented = true, gain))
            assertEquals(0f, lease.volume(target, presented = false, gain))
        }
        assertEquals(PreviewTarget.INLINE, lease.target(playing = true, idle = false))
        assertEquals(PreviewTarget.INLINE, lease.target(playing = false, idle = true))
        assertEquals(0f, lease.volume(PreviewTarget.INLINE, presented = true, 0.4f))
    }

    @Test fun aTitlePageKeepsItsControlsWhileTheIdlePreviewGainsSound() {
        val lease = PreviewExpansion(Any(), fadesPage = false)
        val target = lease.target(playing = true, idle = true)
        assertEquals(PreviewTarget.INLINE, target)
        for (gain in listOf(0f, 0.4f)) assertEquals(gain, lease.volume(target, presented = false, gain))
        assertEquals(0f, lease.volume(target, presented = false, Float.NaN))
        lease.retire()
        assertEquals(0f, lease.volume(target, presented = false, 0.4f))
    }

    @Test fun onlyTheLivePlayerCanExplicitlyExpandAndTheCurrentMuteStateSurvives() {
        val owner = Any()
        val lease = PreviewExpansion(owner, fadesPage = false)
        assertFalse(lease.request(Any(), true, 0.7f))
        assertFalse(lease.request(owner, false, 0.7f))
        assertTrue(lease.request(owner, true, 0f))
        val expanded = lease.target(playing = true, idle = false)
        assertEquals(PreviewTarget.EXPANDED, expanded)
        assertEquals(0f, lease.volume(expanded, true, 0.8f))
        lease.dismiss()
        assertTrue(lease.request(owner, true, 0.7f))
        assertEquals(0.7f, lease.volume(expanded, true, 0.8f))
        assertEquals(0f, lease.volume(expanded, true, 0f))
        assertEquals(0f, lease.volume(expanded, false, 0.8f))
        lease.retire()
        assertFalse(lease.request(owner, true, 0.7f))
        assertEquals(PreviewTarget.INLINE, lease.target(true, true))
        assertEquals(0f, lease.volume(expanded, true, 0.8f))
    }

    @Test fun playShortcutClaimsJustOneLivePressAndNeverReplaysItOnTheNextTitle() {
        val keys = PreviewWake()
        val play = KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE
        assertFalse(keys.consume(play, 0L, true))
        var clicks = 0
        keys.expand = { ++clicks; true }
        assertFalse(keys.consume(KeyEvent.KEYCODE_DPAD_CENTER, 1L, true))
        assertTrue(keys.consume(play, 2L, true))
        assertTrue(keys.consume(play, 2L, true))
        keys.expand = null
        assertTrue(keys.consume(play, 2L, false))
        assertFalse(keys.consume(play, 3L, true))
        assertEquals(1, clicks)
    }

    @Test fun batteryOnlyDisablesDecorationsAndLightweightNeverOverridesAccessibility() {
        assertFalse(ambientMotion(AmbientEffects.SYSTEM, onBattery = true, lightweight = false, motion = true))
        assertTrue(ambientMotion(AmbientEffects.SYSTEM, false, false, true))
        assertTrue(ambientMotion(AmbientEffects.ALWAYS, true, false, true))
        for (setting in AmbientEffects.entries) {
            assertFalse(ambientMotion(setting, false, false, false))
            assertFalse(ambientMotion(setting, false, true, true))
        }
        assertFalse(ambientMotion(AmbientEffects.OFF, false, false, true))
        assertNull(browseArtworkLimit(3_840, false))
        assertEquals(1_280, browseArtworkLimit(3_840, true))
        assertEquals(960, browseArtworkLimit(960, false))
        assertEquals(320, artworkDecodeSize(226, 335, 1_280))
        assertEquals(320, artworkDecodeSize(225, 332, 1_280))
        assertEquals(1_280, artworkDecodeSize(3_840, 2_160, 1_280))
        assertEquals(40, artworkDecodeSize(40, 30, 960))
    }
}
