package com.vortx.android.player

import android.content.SharedPreferences
import com.vortx.android.player.PlaybackAdjustment.*
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.sync.NativeSettingsFence
import org.junit.Assert.*
import org.junit.Test

class PlaybackAdviceTest {
    private val visit = Any()
    private val base = mapOf(FRAME to "fill", BACKGROUND to "true", BUFFER to "balanced", OUTPUT to "passthrough")
    private fun review(
        viewer: Any = visit, settings: Map<PlaybackAdjustment, String> = base,
        saved: Map<PlaybackAdjustment, String> = emptyMap(), lowRam: Boolean = true,
        tuned: Boolean = true, builtIn: Boolean = true, stereoHint: Boolean = true,
    ) = PlaybackAdvice(viewer, settings, saved, lowRam, tuned, builtIn, stereoHint)

    @Test fun suggestionsAreOptInAndBoundToRealEvidenceAndEdition() {
        val preview = review()
        assertEquals(PlaybackAdjustment.entries.toSet(), preview.offered)
        assertTrue(preview.active.isEmpty())
        assertNull(preview.applyTo(preview, emptySet()))
        assertEquals(setOf(FRAME, BACKGROUND), review(lowRam = false, builtIn = false).offered)
        assertEquals(setOf(FRAME, BACKGROUND), review(tuned = false, stereoHint = false).offered)
        assertTrue(review(settings = base.mapValues { it.key.target }).offered.isEmpty())
        assertTrue(review(settings = base.mapValues { "future" }).offered.isEmpty())
        assertNull(review(builtIn = false).let { it.applyTo(it, setOf(OUTPUT, FRAME)) })
        assertEquals(setOf("original", "false", "fast", "auto"), PlaybackAdjustment.entries.map { it.target }.toSet())
    }

    @Test fun onlySelectedBaselinesPersistAndIndividualUndoWorksAfterRelaunch() {
        val first = review()
        val changes = first.applyTo(first, setOf(BUFFER, FRAME))!!
        assertEquals(mapOf(BUFFER to "balanced", FRAME to "fill"), changes)
        val fresh = review(viewer = Any(), saved = changes)
        assertEquals(setOf(FRAME, BUFFER), fresh.active)
        assertEquals(setOf(OUTPUT, BACKGROUND), fresh.offered)
        val second = fresh.applyTo(fresh, setOf(BACKGROUND))!!
        val next = review(saved = second)
        assertEquals(mapOf(BUFFER to "balanced", BACKGROUND to "true"), next.undoFrom(next, FRAME))
        assertNull(next.undoFrom(next, OUTPUT))
        assertNull(next.applyTo(next, setOf(FRAME)))
        assertNull(first.undoFrom(fresh, BUFFER))
    }

    @Test fun rejectRetiredViewerChangedDeviceAndStalePreview() {
        val before = review()
        for (now in listOf(null, review(viewer = Any()), review(lowRam = false), review(tuned = false),
            review(stereoHint = false), review(settings = base + (FRAME to "stretch")),
            review(saved = mapOf(FRAME to "fill")))) {
            assertNull(before.applyTo(now, setOf(FRAME, BUFFER)))
        }
        val saved = mapOf(FRAME to "fill")
        val shown = review(saved = saved)
        assertNull(shown.undoFrom(null, FRAME))
        assertNull(shown.undoFrom(review(viewer = Any(), saved = saved), FRAME))
        assertNull(shown.undoFrom(review(), FRAME))
        assertNull(shown.undoFrom(review(settings = base + (FRAME to "stretch"), saved = saved), FRAME))
    }

    @Test fun laterManualEditsAndCorruptEntriesCannotBeRestoredByUndo() {
        val current = review(settings = base + (FRAME to "stretch"), saved = base + (BUFFER to "bogus"))
        assertEquals(setOf(BACKGROUND, OUTPUT), current.active)
        assertFalse(FRAME.applies("stretch", "fill"))
        assertFalse(OUTPUT.applies("surround", "passthrough"))
        assertFalse(BUFFER.applies("bogus", "bogus"))
        assertFalse(BACKGROUND.applies("true", null))
        assertTrue(BUFFER.applies("balanced", "balanced"))
        assertNull(current.undoFrom(current, FRAME))
        assertEquals(mapOf(OUTPUT to "passthrough"), current.undoFrom(current, BACKGROUND))
    }

    @Test fun aLocalChoiceSurvivesReopenAndOnlyItsOriginalViewerCanReadOrRemoveIt() {
        val local = LayoutMemoryPreferences(mapOf("other" to true))
        val a = PlaybackAdviceFile(local, "a")
        val b = PlaybackAdviceFile(local, "b")
        a.replace(mapOf(FRAME to "stretch", BUFFER to "balanced"))
        b.replace(mapOf(FRAME to "fill"))
        val reopened = PlaybackAdviceFile(LayoutMemoryPreferences(local.all), "a")
        assertEquals(mapOf(FRAME to "stretch", BUFFER to "balanced"), reopened.read())
        assertEquals(mapOf(FRAME to "fill"), b.read())
        a.forget(FRAME)
        assertEquals(mapOf(BUFFER to "balanced"), a.read())
        assertEquals(mapOf(FRAME to "fill"), b.read())
        a.replace(emptyMap())
        assertTrue(a.read().isEmpty())
        assertEquals(mapOf(FRAME to "fill"), b.read())
        assertTrue(local.getBoolean("other", false))
    }

    @Test fun eligibilityRequiresAConfirmedAdultWithWriteAccess() {
        assertTrue(playbackAdviceAllowed(owner = true, kids = false, readOnly = false))
        assertFalse(playbackAdviceAllowed(owner = false, kids = false, readOnly = false))
        assertFalse(playbackAdviceAllowed(owner = true, kids = true, readOnly = false))
        assertFalse(playbackAdviceAllowed(owner = true, kids = false, readOnly = true))
    }

    @Test fun declaredDecoderFamiliesAreBoundedAndNeverDisplayComponentNamesOrUnknownInputs() {
        assertEquals(listOf("H.264", "HEVC", "AV1"), playbackDecoderFamilies(
            listOf("video/av01", "video/hevc", "video/AVC", "video/avc", "test.invalid", "audio/ac3")))
        assertTrue(playbackDecoderFamilies(emptyList()).isEmpty())
    }

    @Test fun aManualChangeAndReturnToTheOldValueStillRetiresTheOpenPreview() {
        val prefs = LayoutMemoryPreferences(mapOf("frame" to "fill"))
        var invalidations = 0
        val watch = PlaybackAdviceWatch(prefs, setOf("frame", "buffer")) { invalidations++ }
        prefs.edit().putString("other", "x").apply()
        assertTrue(watch.current)
        prefs.edit().putString("frame", "stretch").apply()
        prefs.edit().putString("frame", "fill").apply()
        assertFalse(watch.current)
        assertEquals(1, invalidations)
        watch.close()
        prefs.edit().putString("buffer", "fast").apply()
        assertEquals(1, invalidations)
        val closed = PlaybackAdviceWatch(prefs, setOf("buffer")) { invalidations++ }
        closed.close()
        assertFalse(closed.current)
        prefs.edit().putString("buffer", "balanced").apply()
        assertEquals(1, invalidations)
    }

    @Test fun laterDeviceOrPreferenceChangesAlwaysWinOverAnOldLocalChoice() {
        val prefs = LayoutMemoryPreferences()
        PlaybackAdviceFile(prefs, "viewer").replace(base)
        val local = PlaybackAdviceFile(LayoutMemoryPreferences(prefs.all), "viewer")
        assertEquals("fast", local.effective(BUFFER, "balanced"))
        assertEquals("balanced", local.effective(BUFFER, "balanced", tuning = false))
        assertEquals("auto", local.effective(OUTPUT, "passthrough"))
        assertEquals("passthrough", local.effective(OUTPUT, "passthrough", builtIn = false))
        assertEquals("stereo", local.effective(OUTPUT, "stereo"))
        assertEquals("original", local.effective(FRAME, "fill"))
        assertEquals("stretch", local.effective(FRAME, "stretch"))
        assertEquals("false", local.effective(BACKGROUND, "true"))
        local.forget(BACKGROUND)
        assertEquals("true", local.effective(BACKGROUND, "true"))
    }

    private val observedKeys = mapOf("frame" to FRAME, "buffer" to BUFFER, "tuning" to BUFFER, "audio" to OUTPUT)

    @Test fun accountAndFileChangesRetireOnlyTheAffectedChoicesEvenWithoutAnActiveViewer() = withQueuedSettings { flat, drain ->
        val before = LayoutMemoryPreferences(mapOf("other" to "saved"))
        PlaybackAdviceFile(before, "first").replace(mapOf(FRAME to "fill", BUFFER to "balanced"))
        PlaybackAdviceFile(before, "second").replace(mapOf(FRAME to "fill", OUTPUT to "surround"))
        val local = LayoutMemoryPreferences(before.all)
        val observer = PlaybackAdviceRetirement(flat, local, observedKeys)
        flat.edit().putString("unrelated", "edited").apply()
        drain()
        assertEquals(2, PlaybackAdviceFile(local, "first").read().size)
        flat.edit().putString("frame", "stretch").apply()
        flat.edit().putString("frame", "fill").apply()
        drain()
        val reopened = LayoutMemoryPreferences(local.all)
        assertEquals(mapOf(BUFFER to "balanced"), PlaybackAdviceFile(reopened, "first").read())
        assertEquals(mapOf(OUTPUT to "surround"), PlaybackAdviceFile(reopened, "second").read())
        assertEquals("saved", reopened.getString("other", null))
        flat.edit().putBoolean("tuning", false).apply()
        drain()
        assertTrue(PlaybackAdviceFile(local, "first").read().isEmpty())
        observer.onSharedPreferenceChanged(local, null)
        flat.edit().remove("audio").apply()
        drain()
        assertTrue(PlaybackAdviceFile(local, "second").read().isEmpty())
        assertEquals(mapOf("other" to "saved"), local.all)
    }

    @Test fun notificationsFromBeforeTheCheckOrAReplacedChoiceCannotRemoveANewChoice() = withQueuedSettings { flat, drain ->
        val local = LayoutMemoryPreferences()
        val first = PlaybackAdviceFile(local, "first")
        val second = PlaybackAdviceFile(local, "second")
        PlaybackAdviceRetirement(flat, local, observedKeys)
        flat.edit().putString("frame", "fill").apply()
        first.replace(mapOf(FRAME to "fill", BUFFER to "balanced"))
        drain()
        assertEquals("original", first.effective(FRAME, "fill"))
        flat.edit().putString("frame", "stretch").apply()
        flat.edit().putString("frame", "fill").apply()
        first.forget(FRAME)
        first.replace(mapOf(FRAME to "fill", BUFFER to "balanced"))
        second.replace(mapOf(FRAME to "fill"))
        drain()
        assertEquals("original", first.effective(FRAME, "fill"))
        assertEquals("original", second.effective(FRAME, "fill"))
        flat.edit().putString("frame", "stretch").apply()
        first.replace(mapOf(FRAME to "fill", OUTPUT to "surround"))
        drain()
        assertEquals(mapOf(OUTPUT to "surround"), first.read())
        assertTrue(second.read().isEmpty())
    }

    private fun withQueuedSettings(run: (SharedPreferences, () -> Unit) -> Unit) {
        val pending = mutableListOf<() -> Unit>()
        val previous = NativeSettingsFence.queuedNotificationsForTest
        NativeSettingsFence.queuedNotificationsForTest = pending
        try {
            val raw = LayoutMemoryPreferences(mapOf("audio" to "surround", "tuning" to true))
            run(NativeSettingsFence.wrap("vortx_settings", raw)) { while (pending.isNotEmpty()) pending.removeAt(0).invoke() }
        } finally {
            NativeSettingsFence.queuedNotificationsForTest = previous
        }
    }
}
