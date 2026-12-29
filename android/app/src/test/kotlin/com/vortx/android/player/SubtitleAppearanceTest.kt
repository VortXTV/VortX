package com.vortx.android.player

import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SubtitleAppearanceTest {
    private val extras = CaptionAdjustments(CaptionPosition.TOP, true, CaptionEdge.STRONG, 80, 75)
    private val old = SubtitleStyle("classic", "xl", 1.8, "yellow", "80", "outline")
    private val top = old.copy(adjustments = extras)
    private val raised = top.copy(backgroundId = "shaded", adjustments = extras.copy(position = CaptionPosition.RAISED))
    private val a = CaptionViewer(checkNotNull(CaptionViewer.key("one", "owner")), 1L, Any(), Any())

    @Test fun oldSettingsAndBothSavedLooksRoundTripWithoutSharingTheActiveSlot() {
        assertEquals(CaptionLooks(), CaptionLooks.read(null))
        assertEquals(CaptionAdjustments(), old.adjustments)
        val record = CaptionLooks(raised.adjustments, top, raised)
        assertEquals(record, CaptionLooks.read(record.encode()))
        val damaged = JSONObject(record.encode())
        damaged.getJSONObject("first").put("opacity", -1)
        damaged.getJSONObject("active").put("bold", "false")
        assertEquals(CaptionLooks(second = raised), CaptionLooks.read(damaged.toString()))
        assertEquals(CaptionLooks(), CaptionLooks.read(" ".repeat(4097)))
        assertEquals(CaptionLooks(), CaptionLooks.read("null"))
    }

    @Test fun saveUsesRenderedLegacyFallbacksWithoutAlteringLiveKeysOrDamagingTheOtherSlot() {
        val legacy = old.copy(fontId = "mono", colorId = "cyan", backgroundId = "shadow",
            brightnessId = "legacy", sizeId = "x".repeat(5000))
        val before = CaptionLooks(second = raised)
        var disk = before.encode()
        val menu = CaptionSettings(legacy, before, a, { a }, { CaptionLooks.read(disk) },
            { legacy }, { disk = it.encode() }, { it() })
        assertTrue(menu.save(0, legacy))
        val restored = CaptionLooks.read(disk)
        assertEquals(raised, restored.second)
        assertEquals(SubtitleStyle.defaults().copy(fontId = "classic", sizeScale = old.sizeScale), restored.first)
        assertEquals(legacy.mpvOptions(), restored.first!!.mpvOptions())
        assertEquals("mono", menu.style.fontId)
        assertFalse(disk.contains("cyan"))
    }

    @Test fun installedRosterAndConfirmedOwnerMustAgreeBeforeReadingAnyLook() {
        val account = SessionOwnerSnapshot.Account("one", 7)
        val main = UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "A")
        val child = UserProfile(name = "Second", avatar = "B")
        val roster = AdmittedPickerRoster(Any(), account, listOf(main, child), main.id, false, true)
        val first = checkNotNull(CaptionViewer.resolve("one", account, roster, main, Any()))
        val returned = checkNotNull(CaptionViewer.resolve("one", account, roster, main, Any()))
        assertEquals(first.key, returned.key)
        assertNotEquals(first, returned)
        assertNull(CaptionViewer.resolve("two", account, roster, main, Any()))
        assertNull(CaptionViewer.resolve("one", account.copy(generation = 8), roster, main, Any()))
        assertNull(CaptionViewer.resolve("one", account, roster, child, Any()))
        assertNull(CaptionViewer.resolve("one", account, roster, main, null))
        assertNull(CaptionViewer.resolve("one", account, null, main, Any()))
        val signedOut = SessionOwnerSnapshot.SignedOutLocal(9)
        assertNull(CaptionViewer.resolve("signed-out", signedOut, roster, main, Any()))
        val local = checkNotNull(CaptionViewer.resolve("signed-out", signedOut, null, null, null))
        assertNotEquals(first.key, local.key)
        assertNull(CaptionViewer.resolve(null, SessionOwnerSnapshot.UnknownOrUnavailable(10), null, null, null))
    }

    @Test fun oldMenuCannotWriteAfterProfileOrAccountReturnsOrOnUnknownOwner() {
        val b = a.copy(key = checkNotNull(CaptionViewer.key("one", "child")), selection = Any())
        val other = a.copy(key = checkNotNull(CaptionViewer.key("two", "owner")), generation = 2L)
        assertNotEquals(a.key, b.key)
        assertNotEquals(a.key, other.key)
        assertNull(CaptionViewer.key(null, "owner"))
        assertTrue(a.key.matches(Regex("[a-f0-9]{64}")))
        val file = LayoutMemoryPreferences()
        var viewer: CaptionViewer? = a
        var legacy = old
        var writes = 0
        var allowed = true
        fun active() = legacy.copy(adjustments = file.captionLooks(viewer).adjustments)
        fun menu() = CaptionSettings(active(), file.captionLooks(viewer), viewer, { viewer },
            { file.captionLooks(viewer) }, ::active,
            { file.edit().putString(checkNotNull(viewer).key, it.encode()).apply() }, { allowed && it() })
        fun apply(menu: CaptionSettings, look: SubtitleStyle) =
            menu.apply(look) { writes++; legacy = look.copy(adjustments = CaptionAdjustments()) }
        var mounted = true
        val player = menu().forPlayer { action -> mounted && action() }
        assertTrue(player.save(0, old))
        val beforeReplacement = menu().forPlayer { action -> mounted && action() }
        mounted = false
        assertFalse(beforeReplacement.save(0, null))
        assertFalse(beforeReplacement.save(1, raised))
        assertFalse(apply(beforeReplacement, raised))
        assertEquals(old, menu().looks.first)
        assertNull(menu().looks.second)
        assertEquals(old, active())
        assertTrue(menu().save(0, null))
        assertTrue(apply(menu(), top))
        assertEquals(0, writes)
        assertTrue(menu().save(0, top))
        val stale = menu()
        viewer = b
        assertEquals(CaptionLooks(captionsOnRewind = true), file.captionLooks(viewer))
        assertFalse(apply(stale, raised))
        assertTrue(menu().save(1, old))
        viewer = a.copy(selection = Any())
        assertFalse(stale.save(0, null))
        assertFalse(apply(stale, raised))
        assertEquals(top, menu().looks.first)
        assertEquals(top, active())
        val returned = menu()
        viewer = other
        assertFalse(apply(returned, raised))
        assertEquals(CaptionLooks(captionsOnRewind = true), menu().looks)
        viewer = a.copy(generation = 3L)
        assertFalse(apply(returned, raised))
        assertTrue(apply(menu(), raised))
        assertEquals(raised, active())
        assertTrue(apply(menu(), checkNotNull(menu().looks.first)))
        assertEquals(top, active())
        assertTrue(apply(menu(), SubtitleStyle.defaults()))
        assertEquals(SubtitleStyle.defaults(), active())
        assertEquals(top, menu().looks.first)
        assertEquals(3, writes)
        allowed = false
        assertFalse(apply(menu(), raised))
        allowed = true
        viewer = null
        assertFalse(menu().available)
        assertFalse(menu().save(1, raised))
        assertFalse(apply(menu(), raised))
        assertEquals(3, writes)
        forgetCaptionLooks(file, "owner", "two")
        assertEquals(top, file.captionLooks(a).first)
        forgetCaptionLooks(file, "owner", "one")
        assertEquals(CaptionLooks(captionsOnRewind = true), file.captionLooks(a))
        assertEquals(old, file.captionLooks(b).second)
    }

    @Test fun legacyColorAndNewOpacityAreIndependentAndBothTracksRemainVisible() {
        val initial = SubtitleStyle.defaults()
        val defaults = initial.mpvOptions().toMap()
        assertEquals("1.000", defaults["sub-scale"])
        assertEquals("#FFFFFF", defaults["sub-color"])
        assertEquals("no", defaults["sub-bold"])
        assertEquals("100", defaults["sub-pos"])
        assertEquals("0", defaults["secondary-sub-pos"])
        assertEquals("2", defaults["sub-border-size"])
        assertEquals("outline-and-shadow", defaults["sub-border-style"])
        assertEquals(0, initial.backgroundColorArgb)
        assertEquals(-1, initial.foregroundColorArgb)
        val options = top.mpvOptions().toMap()
        assertEquals("3.011", options["sub-scale"])
        assertEquals("#CCCC00", top.colorHex)
        assertEquals("#CCCCCC00", options["sub-color"])
        assertEquals(0xCCCCCC00.toInt(), top.foregroundColorArgb)
        assertEquals("yes", options["sub-bold"])
        assertEquals("0", options["sub-pos"])
        assertEquals("100", options["secondary-sub-pos"])
        assertEquals("5", options["sub-border-size"])
        val box = raised.mpvOptions().toMap()
        assertEquals("65", box["sub-pos"])
        assertEquals("0", box["secondary-sub-pos"])
        assertEquals("background-box", box["sub-border-style"])
        assertEquals("#BF000000", box["sub-back-color"])
        assertEquals(0xBF000000.toInt(), raised.backgroundColorArgb)
        assertFalse(box.containsKey("sub-shadow-color"))
        assertFalse(box.keys.any { it == "sid" || it == "secondary-sid" || it == "sub-font" })
        val off = initial.copy(adjustments = extras.copy(edge = CaptionEdge.OFF)).mpvOptions().toMap()
        assertEquals("0", off["sub-border-size"])
        assertEquals("0", off["sub-shadow-offset"])
        assertEquals(0x80000000.toInt(), initial.copy(backgroundId = "shaded").backgroundColorArgb)
        assertEquals(0xFF000000.toInt(), initial.copy(backgroundId = "box").backgroundColorArgb)
        assertEquals("1.000", initial.copy(sizeScale = Double.NaN).mpvOptions().toMap()["sub-scale"])
    }

    @Test fun twoLinesFitThePictureOnNarrowLetterboxedAndZoomedScreens() {
        for ((width, height) in listOf(1280 to 720, 320 to 180, 320 to 700)) {
            for (aspect in listOf(16f / 9, 2.39f)) {
                val picture = minOf(height.toFloat(), width / aspect)
                val bar = (height - picture) / 2f
                for (style in listOf(top, raised, old)) {
                    val placement = style.placement(width, height, height, aspect, fit = true)
                    val bottom = placement.bottomPadding * height
                    val upper = height - bottom - placement.textFraction * 2.8f * height
                    assertTrue(upper >= bar)
                    assertTrue(bottom >= bar)
                    if (style != old) assertTrue(bottom >= height * .30f)
                    if (style == top) assertEquals(bar + picture * .08f, upper, .1f)
                }
            }
        }
        val zoomed = top.placement(1920, 1080, 720, 1.77f, fit = false)
        assertTrue(zoomed.bottomPadding * 1080 >= 180)
        assertTrue(1080 - (zoomed.bottomPadding + 2.8f * zoomed.textFraction) * 1080 >= 180)
        val narrow = captionPreviewSize(top.exoTextSizeFraction, 196f, 136f)
        assertTrue(narrow >= 16 && narrow * 8 + 8 <= 196f && narrow * 2.8f <= 136f)
        assertTrue(captionPreviewSize(SubtitleStyle.defaults().exoTextSizeFraction, 196f, 136f) < narrow)
    }

    @Test fun showingTheMeasuredTransportTemporarilyLiftsBottomTextWithoutOverridingTop() {
        for ((width, height, control) in listOf(Triple(1280, 720, 170), Triple(320, 180, 55), Triple(320, 700, 150))) {
            val original = old.placement(width, height, height, 1.78f, true)
            val shown = old.placement(width, height, height, 1.78f, true, control)
            assertTrue(shown.bottomPadding * height >= control)
            assertTrue(shown.bottomPadding >= original.bottomPadding)
            assertTrue(shown.bottomPadding + shown.textFraction * 2.8f < 1)
            assertEquals(original, old.placement(width, height, height, 1.78f, true))
            assertEquals(top.placement(width, height, height, 1.78f, true),
                top.placement(width, height, height, 1.78f, true, control))
            assertTrue(raised.placement(width, height, height, 1.78f, true, control).bottomPadding >=
                raised.placement(width, height, height, 1.78f, true).bottomPadding)
        }
        assertEquals(old.placement(640, 360, 720, 1.78f, true),
            old.placement(640, 360, 720, 1.78f, true, 140))
        assertTrue(old.placement(640, 360, 360, 1.78f, false, Int.MAX_VALUE).bottomPadding <= .48f)
    }
}
