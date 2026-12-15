package com.vortx.android.player.mpv

import org.junit.Assert.*
import org.junit.Test

class MpvCaptionOverrideTest {
    private var entry: MpvMetadataLoadIdentity.Read? = MpvMetadataLoadIdentity.Read(1, 7)
    private val values = mutableMapOf("sid" to "3", "current-tracks/sub/id" to "3",
        "current-tracks/sub/codec" to "ass", "sub-visibility" to "yes", "sub-ass-override" to "yes")
    private val writes = mutableListOf<Pair<String, String>>()
    private var accepted = true
    private val control = MpvCaptionOverride({ entry }, values::get) { key, value ->
        writes += key to value
        if (accepted) values["sub-ass-override"] = value
    }

    @Test fun signsAndDialogueKeepAuthoredDefaultsUntilExplicitFileLocalChoice() {
        // Both dialogue and positioned sign events stay in libass. Never rewrite the script or strip tags.
        for (codec in listOf("ass", "ssa")) for (baseline in listOf("yes", "no", "scale")) {
            values["current-tracks/sub/codec"] = codec
            values["sub-ass-override"] = baseline
            writes.clear()
            val initial = requireNotNull(control.offer())
            assertFalse(initial.enabled)
            assertTrue(writes.isEmpty())
            assertTrue(control.toggle(initial))
            assertTrue(requireNotNull(control.offer()).enabled)
            assertFalse(control.toggle(initial))
            assertTrue(control.toggle(requireNotNull(control.offer())))
            assertEquals(listOf("file-local-options/sub-ass-override" to "force",
                "file-local-options/sub-ass-override" to baseline), writes)
        }
    }

    @Test fun missingUnsupportedHiddenAndStaleTracksNeverGainAnOverride() {
        val prior = requireNotNull(control.offer())
        for (codec in listOf("subrip", "hdmv_pgs_subtitle", "ass-like", "")) {
            values["current-tracks/sub/codec"] = codec
            assertNull(control.offer())
            assertFalse(control.toggle(prior))
        }
        values["current-tracks/sub/codec"] = "ass"
        values["sub-visibility"] = "no"
        assertNull(control.offer())
        values["sub-visibility"] = "yes"
        values["sid"] = "4"
        assertNull(control.offer())
        values["current-tracks/sub/id"] = "4"
        assertFalse(control.toggle(prior))
        values["sid"] = "3"
        values["current-tracks/sub/id"] = "3"
        entry = MpvMetadataLoadIdentity.Read(2, 7)
        assertFalse(control.toggle(prior))
        entry = null
        assertNull(control.offer())
        assertTrue(writes.isEmpty())
    }

    @Test fun aMissedReadAfterAnAcceptedWriteStillAllowsUndoOnThisLoadOnly() {
        for (missMode in listOf(true, false)) {
            val file = MpvMetadataLoadIdentity.Read(1, 7)
            values["sub-ass-override"] = "scale"
            var current: MpvMetadataLoadIdentity.Read? = file
            var pending = false
            val local = MpvCaptionOverride(
                entry = { if (!missMode && pending) null else current },
                read = { name -> if (missMode && pending && name == "sub-ass-override") null else values[name] },
                write = { _, value ->
                    values["sub-ass-override"] = value
                    pending = true
                },
            )
            assertFalse(local.toggle(requireNotNull(local.offer())))
            assertNull(local.offer())
            pending = false
            val restore = requireNotNull(local.offer())
            assertTrue(restore.enabled)
            assertFalse(local.toggle(restore))
            pending = false
            assertEquals("scale", values["sub-ass-override"])
            assertFalse(requireNotNull(local.offer()).enabled)
            values["sub-ass-override"] = "force"
            assertNull(local.offer())

            values["sub-ass-override"] = "scale"
            assertFalse(local.toggle(requireNotNull(local.offer())))
            pending = false
            current = MpvMetadataLoadIdentity.Read(2, file.entryID)
            assertNull(local.offer())
            assertFalse(local.toggle(restore))
            assertEquals("force", values["sub-ass-override"])
        }
    }

    @Test fun refusedWriteNeverShowsSuccessAndRestoreRemainsAvailableAfterTrackChange() {
        accepted = false
        assertFalse(control.toggle(requireNotNull(control.offer())))
        assertFalse(requireNotNull(control.offer()).enabled)
        accepted = true
        assertTrue(control.toggle(requireNotNull(control.offer())))
        values["current-tracks/sub/codec"] = "subrip"
        assertTrue(control.toggle(requireNotNull(control.offer())))
        assertEquals("yes", values["sub-ass-override"])
        assertNull(control.offer())
        values["current-tracks/sub/codec"] = "ass"
        values["sub-ass-override"] = "force"
        assertNull(control.offer())
    }
}
