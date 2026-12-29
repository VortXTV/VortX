package com.vortx.android.player

import com.vortx.android.profile.LayoutMemoryPreferences
import java.io.File
import java.nio.file.Files
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class CaptionLooksTest {
    private val plain = SubtitleStyle.defaults()
    private val viewer = CaptionViewer(checkNotNull(CaptionViewer.key("owner", "child")), 4, Any(), Any())

    @Test fun savedLooksSurviveAlongsideBothExistingQuickSlotsAndGestureLocks() {
        val old = JSONObject(CaptionLooks(first = plain, second = plain.copy(sizeId = "xl")).encode())
        val names = JSONArray()
        repeat(12) { names.put(JSONObject().put("name", "Look $it").put("style", old.getJSONObject("first"))) }
        old.put("named", names).put("lockSize", true).put("lockPosition", false)
        val disk = JSONObject(CaptionLooks.read(old.toString()).encode())
        assertEquals(12, disk.optJSONArray("named")?.length())
        assertTrue(disk.getBoolean("lockSize"))
        assertFalse(disk.getBoolean("lockPosition"))
        assertEquals("m", disk.getJSONObject("first").getString("size"))
        assertEquals("xl", disk.getJSONObject("second").getString("size"))
    }

    @Test fun portraitUsesHostOrientationEvenWhenTheVideoSurfaceIsWide() {
        val old = JSONObject(CaptionLooks().encode())
        old.getJSONObject("active").put("portrait", "TOP")
        val style = plain.copy(adjustments = CaptionLooks.read(old.toString()).adjustments)
        val normal = plain.placement(320, 180, 700, 16f / 9, true)
        val portrait = style.placement(320, 180, 700, 16f / 9, true)
        assertTrue(portrait.bottomPadding > normal.bottomPadding)
        assertEquals(plain.placement(640, 360, 360, 16f / 9, true),
            style.placement(640, 360, 360, 16f / 9, true))
    }

    @Test fun hueAndBoxColoursReachTheRenderedAlphaAndBrightnessValues() {
        val old = JSONObject(CaptionLooks().encode())
        old.getJSONObject("active").put("ink", "CYAN").put("box", "NAVY")
            .put("opacity", 80).put("fill", 75)
        val style = plain.copy(backgroundId = SubtitleStyle.BOX, brightnessId = "80",
            adjustments = CaptionLooks.read(old.toString()).adjustments)
        assertEquals(0xBF10213D.toInt(), style.backgroundColorArgb)
        assertEquals("#BF10213D", style.mpvOptions().toMap()["sub-back-color"])
        assertEquals("#CC69BCCC", style.mpvOptions().toMap()["sub-color"])
        assertEquals(0xCC69BCCC.toInt(), style.foregroundColorArgb)
    }

    @Test fun explicitShadowHasNoOutlineEvenOnClassic() {
        val old = JSONObject(CaptionLooks().encode())
        old.getJSONObject("active").put("edge", "SHADOW")
        val opts = plain.copy(fontId = "classic", adjustments = CaptionLooks.read(old.toString()).adjustments)
            .mpvOptions().toMap()
        assertEquals("0", opts["sub-border-size"])
        assertEquals("2", opts["sub-shadow-offset"])
        assertEquals("#80000000", opts["sub-back-color"])
    }

    @Test fun bothEditorsAndThePlayingRendererShareThePreviewAndDeviceOnlyFontPolicy() {
        val src = listOf(File("src"), File("app/src"), File("android/app/src")).first { it.isDirectory }
        fun main(path: String) = src.resolve("main/kotlin/com/vortx/android/$path.kt").readText()
        for (file in listOf("ui/screens/PlaybackSettingsScreen", "ui/tv/TvSettingsScreen")) {
            assertTrue(file, "CaptionEditPreview(" in main(file) && "CaptionFontControls(" in main(file))
        }
        assertTrue("CaptionPresetEditor(" in main("player/CaptionAppearance"))
        val preview = main("player/CaptionPreview")
        assertTrue("SubtitleView(" in preview && "asMedia3Style(" in preview && "awaitEachGesture" in preview)
        val controls = main("player/CaptionFontControls")
        assertTrue("EXTRA_LOCAL_ONLY" in controls && "requireDocumentPicker(" in controls &&
            "dragAndDropTarget(" in controls && "takePersistableUriPermission" !in controls)
        val font = main("player/CaptionFont")
        assertTrue("Font.Builder(" in font && "CustomFallbackBuilder(" in font && "noBackupFilesDir" in font)
        assertTrue("captionFace(" in main("player/ExoPlayerEngine"))
        assertTrue("forgetCaptionLooks(" in main("profile/ProfileStore").substringAfter("retired.forEach { id ->")
            .substringBefore("private fun retireViewerPreferences"))
        val full = src.resolve("full/kotlin/com/vortx/android/player/mpv")
        assertTrue("captionPortrait" in full.resolve("MpvPlayer.kt").readText())
        assertTrue("rememberCaptionFace(" in full.resolve("MpvDownloadCaptionOverlay.kt").readText())
    }
    @Test fun namedCommandsRespectQuickSlotsOriginalViewerAndTheMountedPlayer() {
        var state = CaptionLooks(first = plain)
        var current = viewer
        var style = plain.copy(sizeScale = 1.25, adjustments = CaptionAdjustments(bold = true, portrait = CaptionPosition.TOP))
        var mounted = true
        fun menu() = CaptionSettings(style, state, viewer, { current }, { state }, { style },
            { state = CaptionLooks.read(it.encode()) }, { it() }).forPlayer { mounted && it() }
        val initial = menu()
        assertTrue(initial.saveNamed("   Night   "))
        assertFalse(initial.rename(0, "stale"))
        val saved = state.named.single()
        assertEquals("Night", saved.name)
        assertEquals(style, saved.style)
        assertFalse(menu().saveNamed("night"))
        style = plain
        assertTrue(menu().saveNamed("Study"))
        assertTrue(menu().move(1, -1))
        assertEquals(listOf("Study", "Night"), state.named.map { it.name })
        assertFalse(menu().move(0, -1))
        assertFalse(menu().move(0, 0))
        assertFalse(menu().move(0, Int.MAX_VALUE))
        assertFalse(menu().rename(1, "STUDY"))
        assertTrue(menu().rename(0, "Reading"))
        assertEquals(saved, state.named[1])
        assertTrue(menu().apply(saved.style) { style = saved.style })
        assertEquals(saved.style.adjustments, state.adjustments)
        assertTrue(menu().locks(position = true, size = false))
        assertTrue(menu().delete(1))
        assertEquals(listOf("Reading"), state.named.map { it.name })
        assertEquals(saved.style, style)
        assertEquals(plain, state.first)
        assertTrue(state.lockPosition)
        val before = state
        current = viewer.copy(selection = Any())
        assertFalse(menu().delete(0))
        assertFalse(menu().rename(0, "other"))
        assertFalse(menu().saveNamed("A"))
        current = viewer
        mounted = false
        assertFalse(menu().saveNamed("B"))
        assertFalse(menu().locks(false, true))
        assertEquals(before, state)
    }

    @Test fun namesAreBoundedNormalizedAndDistinctAndBrokenRowsDoNotPoisonOtherStyles() {
        val composed = "Caf\u00e9"
        assertEquals(composed, captionName("  Cafe\u0301 "))
        assertEquals("🌙".repeat(40), captionName("🌙".repeat(40)))
        for (bad in listOf(" \t", "a\u200Fb", "a\u2060b", "a\nb", "\u202Etest", "\u200B", "x".repeat(41), "\uD800")) assertNull(captionName(bad))
        var state = CaptionLooks()
        fun menu() = CaptionSettings(plain, state, viewer, { viewer }, { state }, { plain },
            { state = CaptionLooks.read(it.encode()) }, { it() })
        assertTrue(menu().saveNamed(composed))
        assertFalse(menu().saveNamed("CAFE\u0301"))
        repeat(11) { assertTrue(menu().saveNamed("Look $it")) }
        assertFalse(menu().saveNamed("Thirteen"))
        val damaged = JSONObject(state.encode())
        val names = damaged.getJSONArray("named")
        names.getJSONObject(1).put("name", composed)
        names.getJSONObject(3).getJSONObject("style").put("opacity", -1)
        names.getJSONObject(4).put("name", " \n")
        val recovered = CaptionLooks.read(damaged.toString())
        assertEquals(9, recovered.named.size)
        assertEquals(state.named.last(), recovered.named.last())
        assertEquals(state.named.first(), recovered.named.first())
    }

    @Test fun orientationEditsDoNotFollowTheOtherOrientationAndLegacyBothTracksRestoreOnRotation() {
        val original = CaptionAdjustments(CaptionPosition.RAISED)
        val oldJson = original.json().apply { remove("portrait") }
        val migrated = CaptionAdjustments.read(oldJson)
        for (portrait in listOf(false, true)) {
            assertEquals(CaptionPosition.RAISED, migrated.positionFor(portrait))
            val changed = migrated.withPosition(portrait, CaptionPosition.TOP)
            assertEquals(CaptionPosition.RAISED, changed.positionFor(!portrait))
            assertEquals(CaptionPosition.TOP, changed.positionFor(portrait))
            val style = plain.copy(adjustments = changed)
            assertEquals("0", style.forOrientation(portrait).mpvOptions().toMap()["sub-pos"])
            assertEquals("100", style.forOrientation(portrait).mpvOptions().toMap()["secondary-sub-pos"])
            assertEquals("65", style.forOrientation(!portrait).mpvOptions().toMap()["sub-pos"])
            assertEquals("0", style.forOrientation(!portrait).mpvOptions().toMap()["secondary-sub-pos"])
        }
    }

    @Test fun snapAndPinchFollowIndependentLocksAndNeverLeaveThePlayerScaleRange() {
        fun edit(position: Boolean = false, size: Boolean = false, dy: Float = -.65f, zoom: Float = 3f) =
            plain.previewChange(true, dy, zoom, position, size)
        assertEquals(plain, edit(true, true))
        assertEquals(plain, edit(dy = Float.NaN, zoom = Float.NaN))
        assertEquals(plain, edit(dy = -.03f, zoom = 1f))
        assertEquals(1.8, edit(position = true).sizeScale, .0001)
        assertEquals(plain.adjustments, edit(position = true).adjustments)
        assertEquals(CaptionPosition.TOP, edit(size = true).adjustments.positionFor(true))
        assertEquals(CaptionPosition.BOTTOM, edit(size = true).adjustments.positionFor(false))
        assertEquals(1.0, edit(size = true).sizeScale, .0001)
        assertEquals(CaptionPosition.RAISED, edit(dy = -.26f).adjustments.positionFor(true))
        assertEquals(.6, edit(zoom = .03f).sizeScale, .0001)
    }

    @Test fun fontRequiresOneLocalBoundedDocumentAndANativeSuccess() {
        val provider = "com.android.externalstorage.documents"
        val path = listOf("document", "primary:Download/font.ttf")
        assertTrue(CaptionFont.local("content", provider, path))
        assertFalse(CaptionFont.local("https", provider, path))
        assertFalse(CaptionFont.local("content", "remote", path))
        assertFalse(CaptionFont.local("content", provider, listOf("tree", "a")))
        val ttf = ByteArray(96).also { bytes ->
            java.nio.ByteBuffer.wrap(bytes).apply {
                putInt(0, 0x00010000)
                putShort(4, 1)
                putInt(12, 0x68656164)
                putInt(20, 28)
                putInt(24, 54)
                putInt(40, 0x5F0F3CF5)
            }
        }
        val otf = ttf.copyOf().also { "OTTO".toByteArray().copyInto(it) }
        var validations = 0
        fun load(bytes: ByteArray, size: Long = bytes.size.toLong(), allowed: Boolean = true, native: Boolean = true) =
            CaptionFont.read(bytes.inputStream(), size, { allowed }) { validations++; native }
        assertNull(load(ttf, -1L))
        assertNull(load(ttf, CaptionFont.MAX_BYTES + 1L))
        assertNull(load(ttf, 95))
        assertNull(load(ttf, 97))
        assertNull(load(ttf, allowed = false))
        assertNull(load("https://invalid.test/font.ttf".toByteArray()))
        assertNull(load(ByteArray(512)))
        assertEquals(0, validations)
        assertNull(load(ttf, native = false))
        assertArrayEquals(ttf, load(ttf))
        assertArrayEquals(otf, load(otf))
        assertEquals(3, validations)
    }

    @Test fun deletingOrRestrictingAViewerPurgesOnlyTheirFontAndPersonalNames() {
        val root = Files.createTempDirectory("caption-looks").toFile()
        try {
            val prefs = LayoutMemoryPreferences()
            val second = viewer.copy(key = checkNotNull(CaptionViewer.key("other", "child")))
            val a = CaptionAdjustments(localFont = true)
            val look = plain.copy(adjustments = a)
            val store = CaptionLooks(a, look, plain, listOf(CaptionPreset("Night", look)), hasFont = true)
            for (v in listOf(viewer, second)) {
                val file = CaptionFont.file(root, v.key)
                file.parentFile!!.mkdirs()
                file.writeBytes(byteArrayOf(1))
                prefs.edit().putString(v.key, store.encode()).apply()
            }
            val pending = File(CaptionFont.file(root, viewer.key).parentFile, viewer.key + ".fixture.part")
            pending.writeBytes(byteArrayOf(2))
            val retained = File(pending.parentFile, second.key + ".fixture.part")
            retained.writeBytes(byteArrayOf(3))
            forgetCaptionLooks(prefs, "child", "owner", root, personalOnly = true)
            assertFalse(pending.exists())
            assertTrue(retained.exists())
            assertFalse(CaptionFont.file(root, viewer.key).exists())
            assertTrue(CaptionFont.file(root, second.key).exists())
            assertEquals(CaptionLooks(first = plain, second = plain), prefs.captionLooks(viewer))
            assertEquals(store, prefs.captionLooks(second))
            forgetCaptionLooks(prefs, "child", "other", root)
            assertFalse(CaptionFont.file(root, second.key).exists())
            assertFalse(retained.exists())
            assertEquals(CaptionLooks(captionsOnRewind = true), prefs.captionLooks(second))
        } finally { root.deleteRecursively() }
    }

    @Test fun localFontAdmissionIsAtomicAndRemovalReleasesEveryStyleReference() {
        var state = CaptionLooks(first = plain)
        var current = viewer
        var operations = 0
        fun menu() = CaptionSettings(plain.copy(adjustments = state.adjustments), state, viewer, { current },
            { state }, { plain.copy(adjustments = state.adjustments) }, { state = it }, { it() })
        assertFalse(menu().changeFont(true) { false })
        assertFalse(state.hasFont)
        val stale = menu()
        current = viewer.copy(generation = 6L)
        assertFalse(stale.changeFont(true) { operations++; true })
        current = viewer
        assertTrue(menu().changeFont(true) { operations++; true })
        assertTrue(state.hasFont && state.adjustments.localFont)
        assertTrue(menu().saveNamed("Reading"))
        assertTrue(menu().save(1, menu().style))
        assertFalse(menu().changeFont(true) { operations++; true })
        assertTrue(menu().changeFont(false) { operations++; true })
        assertEquals(2, operations)
        assertEquals(plain, state.second)
        assertEquals(plain, state.named.single().style)
        assertFalse(state.hasFont || state.adjustments.localFont)
        assertFalse(menu().apply(plain.copy(adjustments = CaptionAdjustments(localFont = true))) { fail() })
    }

    @Test fun nativeParserIsNeverAskedToOpenAnEmptyOrOutOfBoundsDirectory() {
        for (broken in listOf(ByteArray(64), ByteArray(64).apply { this[5] = 5 },
            ByteArray(64).apply { this[5] = 1; this[20] = 0x7F })) {
            broken[1] = 1
            assertNull(CaptionFont.read(broken.inputStream(), broken.size.toLong(), { true }) {
                fail("Corrupt input was sent to native code")
                true
            })
        }
    }

    @Test fun restrictedViewerCannotEditANameOrPublishAFontAndNeverInheritsTheLastVisit() {
        val restricted = viewer.copy(personal = false)
        val looks = CaptionLooks(named = listOf(CaptionPreset("Private", plain)))
        val settings = CaptionSettings(plain, looks, restricted, { restricted }, { looks }, { plain },
            { fail("Restricted edit") }, { it() })
        assertFalse(settings.personal)
        assertFalse(settings.rename(0, "Attempt"))
        assertFalse(settings.saveNamed("Attempt"))
        assertFalse(settings.delete(0))
        assertFalse(settings.changeFont(true) { fail("Restricted publish"); true })
        val src = listOf(File("src"), File("app/src"), File("android/app/src")).first { it.isDirectory }
        val host = src.resolve("main/kotlin/com/vortx/android/player/CaptionSettings.kt").readText()
        assertTrue("preparedPlaybackChanges?.collectAsStateWithLifecycle()" in host)
    }


    @Test fun coldRosterRetirementAndSignOutKeepOtherScopesAndLegacyQuickChoices() {
        val root = Files.createTempDirectory("caption-retirement").toFile()
        try {
            val prefs = LayoutMemoryPreferences(mapOf("sound.v1.other" to "allowed"))
            val named = CaptionLooks(first = plain, named = listOf(CaptionPreset("Home", plain)), hasFont = true)
            val retained = CaptionLooks(first = plain)
            fun seed(account: String, profile: String): CaptionViewer {
                val v = viewer.copy(key = checkNotNull(CaptionViewer.key(account, profile)),
                    binding = captionScopeDigest("shared"))
                prefs.saveCaptionLooks(v, account, named)
                CaptionFont.file(root, v.key).apply { parentFile!!.mkdirs(); writeBytes(byteArrayOf(1)) }
                return v
            }
            val first = seed("same", "first")
            val second = seed("same", "second")
            val removed = seed("same", "retired")
            val relinked = seed("same", "relinked")
            val other = seed("other", "first")
            val local = seed("signed-out", com.vortx.android.profile.UserProfile.OWNER_ID)
            val independent = relinked.copy(binding = captionScopeDigest("independent"))
            assertEquals(retained, prefs.captionLooks(independent))
            retainCaptionLooks(prefs, root, "same", setOf("first", "second", "relinked"),
                mapOf("first" to "shared", "relinked" to "independent"))
            assertEquals(retained, prefs.captionLooks(relinked))
            assertFalse(CaptionFont.file(root, relinked.key).exists())
            assertEquals(CaptionLooks(captionsOnRewind = true), prefs.captionLooks(removed))
            assertFalse(CaptionFont.file(root, removed.key).exists())
            assertEquals(retained, prefs.captionLooks(second))
            assertEquals(named, prefs.captionLooks(first))
            assertEquals(named, prefs.captionLooks(other))
            clearAccountCaptionLooks(prefs, root)
            for (v in listOf(first, second, other)) {
                assertEquals(retained, prefs.captionLooks(v))
                assertFalse(CaptionFont.file(root, v.key).exists())
            }
            assertEquals(named, prefs.captionLooks(local))
            assertTrue(CaptionFont.file(root, local.key).exists())
            assertEquals("allowed", prefs.getString("sound.v1.other", null))
        } finally { root.deleteRecursively() }
    }
}
