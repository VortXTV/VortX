package com.vortx.android.ui.theme

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.ui.screens.localThemeDocument
import java.io.ByteArrayInputStream
import java.io.File
import java.nio.file.Files
import kotlin.math.roundToInt
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class ProfileThemeTest {
    private val sample = """{"format":"vortx-theme","version":1,"chrome":"oled","name":"private-name",
        "author":"private-author","webCss":"body {background: url(https://example.invalid/private);}",
        "textScale":1.4,"cornerScale":1.5,"depth":"deep",
        "colors":{"accent":"#111","accentBright":"#060606","canvas":"#fff","surface1":"#bbb",
        "surface2":"#444","surface3":"#ccc","onAccent":"#fff","textPrimary":"#000"}}"""

    @Test fun onlyOneLocalDocumentCanReachTheBoundedReader() {
        val parts = listOf("document", "primary:Download/theme.json")
        val provider = "com.android.externalstorage.documents"
        assertTrue(localThemeDocument("content", provider, parts))
        assertTrue(localThemeDocument("content", "com.android.providers.downloads.documents", parts))
        for (bad in listOf("file", "https", "http", null)) assertFalse(localThemeDocument(bad, provider, parts))
        for (bad in listOf("other.documents", "user@$provider", null)) assertFalse(localThemeDocument("content", bad, parts))
        assertFalse(localThemeDocument("content", provider, listOf("tree", "primary:Download")))
        assertFalse(localThemeDocument("content", provider, emptyList()))

        val limit = ThemeFile.MAX_FILE_BYTES
        val exact = sample.padEnd(limit).toByteArray()
        assertTrue(readTheme(exact.inputStream()) { true } is ThemeFileResult.Accepted)
        val tooMuch = ByteArrayInputStream(exact + ByteArray(1000))
        assertEquals(ThemeFileResult.Refused(ThemeFileRefusal.TooLarge), readTheme(tooMuch) { true })
        assertEquals(999, tooMuch.available())
        val unreadable = ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
        assertEquals(unreadable, readTheme(byteArrayOf(0x80.toByte()).inputStream()) { true })
        assertEquals(unreadable, readTheme(sample.replace("\"version\":1", "\"version\":1,\"version\":1")
            .byteInputStream()) { true })
        var current = true
        val interrupted = object : ByteArrayInputStream(exact) {
            override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
                current = false
                return super.read(buffer, offset, length)
            }
        }
        assertEquals(unreadable, readTheme(interrupted) { current })
    }

    @Test fun previewAndRestoredPaletteKeepContrastWithoutPersonalTextOrStyles() {
        val result = ThemeFile.validate(sample) as ThemeFileResult.Accepted
        val notes = result.notes.toMutableList()
        val projected = ProfilePalette.project(result, notes)
        assertTrue(notes.any { it.code == "contrastLightened" })
        assertFalse(projected.encoded.contains("private"))
        assertFalse(projected.encoded.contains("webCss"))
        assertFalse(projected.encoded.contains("example.invalid"))
        val restored = ThemeFile.validate(projected.encoded) as ThemeFileResult.Accepted
        assertEquals(1.0, restored.theme.textScale, 0.0)
        assertEquals(1.0, restored.theme.cornerScale, 0.0)
        assertEquals(ThemeFile.DEFAULT_DEPTH, restored.theme.depth)
        assertEquals(projected.colors, ProfilePalette.project(restored, mutableListOf()).colors)
        val c = projected.colors
        assertTrue(c.oled)
        assertEquals(Color.Black, c.canvas)
        assertEquals(vortxColors(VortXAccents.default, true).danger, c.danger)
        fun rgb(color: Color) = ThemeFileRgb((255 * color.red).roundToInt(), (255 * color.green).roundToInt(),
            (255 * color.blue).roundToInt())
        fun readable(ink: Color, surface: Color) = assertTrue(
            ThemeFileColor.contrast(rgb(ink), rgb(surface)) >= ThemeFile.TEXT_CONTRAST_FLOOR)
        listOf(c.canvas, c.surface1, c.surface2, c.surface3).forEach { panel ->
            readable(c.textTertiary, panel)
            readable(c.accent, panel)
            readable(c.accentBright, panel)
        }
        readable(c.onAccent, c.accent)
        readable(c.onAccent, c.accentBright)
    }

    @Test fun selectedChipSoftLabelsAndProminentButtonsStayReadableAfterCompositing() {
        fun rgb(color: Color) = ThemeFileRgb((255 * color.red).roundToInt(), (255 * color.green).roundToInt(),
            (255 * color.blue).roundToInt())
        fun ratio(ink: Color, background: Color) = ThemeFileColor.contrast(rgb(ink), rgb(background))
        val plain = Color(0xff1a1a1a)
        val original = Color(0xff8a8a8a)
        assertTrue(ratio(original, plain) >= 4.5)
        assertTrue(ratio(original, Color.White.copy(alpha = 0.20f).compositeOver(plain)) < 3.0)
        assertTrue(ratio(original, Color.White.copy(alpha = 0.18f).compositeOver(plain)) < 3.0)
        for (accent in listOf("#FFFFFF", "#8A8A8A")) {
            val data = """{"format":"vortx-theme","version":1,"colors":{"accent":"$accent","accentBright":"#8A8A8A",
                "canvas":"#1A1A1A","surface1":"#1A1A1A","surface2":"#1A1A1A","surface3":"#1A1A1A"}}"""
            val notes = mutableListOf<ThemeFileNote>()
            val palette = ProfilePalette.project(ThemeFile.validate(data) as ThemeFileResult.Accepted, notes)
            val c = palette.colors
            assertTrue(notes.contains(ThemeFileNote("contrastLightened", "accentBright")))
            if (accent == "#8A8A8A") assertTrue(notes.contains(ThemeFileNote("contrastLightened", "accent")))
            val chipTint = c.accent.copy(alpha = VortXGlass.chipSelectedAlpha)
            val sheen = Color.White.copy(alpha = VortXGlass.sheenTopAlpha)
            for (panel in listOf(c.canvas, c.surface1, c.surface2, c.surface3)) {
                val glass = VortXGlass.fill(VortXGlass.pillFillAlpha).compositeOver(panel)
                for (background in listOf(c.accentSoft.compositeOver(panel), chipTint.compositeOver(panel),
                    chipTint.compositeOver(glass), chipTint.compositeOver(sheen.compositeOver(glass)))) {
                    assertTrue(ratio(c.accent, background) >= 4.5)
                    assertTrue(ratio(c.accentBright, background) >= 4.5)
                }
                val button = c.accent.copy(alpha = VortXGlass.prominentTintAlpha)
                    .compositeOver(VortXGlass.fill(0.30f).compositeOver(panel))
                assertTrue(ratio(c.onAccent, button) >= 4.5)
            }
            val restored = ThemeFile.validate(palette.encoded) as ThemeFileResult.Accepted
            assertEquals(c, ProfilePalette.project(restored, mutableListOf()).colors)
        }
    }

    @Test fun ownerAndSelectedProfileMustAgreeAndNoUnboundFallbackExists() {
        val a = SessionOwnerSnapshot.Account("account-one", 1)
        val b = SessionOwnerSnapshot.Account("account-two", 2)
        val p = UserProfile(id = "viewer-X", name = "Test", avatar = "X")
        val q = p.copy(id = "viewer-Y")
        fun roster(owner: SessionOwnerSnapshot.Account, profile: UserProfile, pending: Boolean = false) =
            AdmittedPickerRoster(Any(), owner, listOf(profile), profile.id, pending, true)
        val key = checkNotNull(themeKey(a, roster(a, p), p))
        assertTrue(key.matches(Regex("[0-9a-f]{64}")))
        assertNotEquals(key, themeKey(b, roster(b, p), p))
        assertNotEquals(key, themeKey(a, roster(a, q), q))
        assertNull(themeKey(b, roster(a, p), p))
        assertNull(themeKey(a, roster(a, p), q))
        assertNull(themeKey(a, roster(a, p, true), p))
        assertNull(themeKey(SessionOwnerSnapshot.SignedOutLocal(2), null, null))
        val kid = q.copy(isKids = true)
        assertNull(themeKey(a, roster(a, kid), kid))
        val next = a.copy(generation = 3)
        assertNull(themeKey(next, roster(a, p), p))
        assertEquals(key, themeKey(next, roster(next, p), p))
    }

    @Test fun explicitApplyAndResetRecheckVisibilityAndOwnerBeforeChangingOnlyThisFile() = runBlocking {
        val root = Files.createTempDirectory("profile-theme").toFile()
        try {
            val file = File(root, "theme.json")
            var current = true
            var visible = true
            var beforeCommit: () -> Unit = {}
            fun session() = ProfileTheme({ file }, { current }) { publish ->
                beforeCommit()
                current && publish()
            }
            val first = session()
            first.load()
            val candidate = ProfilePalette.project(ThemeFile.validate(sample) as ThemeFileResult.Accepted, mutableListOf())
            assertNull(first.palette)
            assertFalse(file.exists())
            beforeCommit = { visible = false }
            assertFalse(first.save(candidate) { visible })
            assertEquals(0, root.listFiles()!!.size)
            visible = true
            beforeCommit = {}
            assertTrue(first.save(candidate) { visible })
            assertEquals(candidate.encoded, file.readText())
            val fresh = session()
            fresh.load()
            assertEquals(candidate.colors, fresh.palette?.colors)
            beforeCommit = { current = false }
            assertFalse(fresh.save(null) { visible })
            assertEquals(candidate.encoded, file.readText())
            beforeCommit = {}
            current = true
            assertTrue(fresh.save(null) { visible })
            assertNull(fresh.palette)
            assertFalse(file.exists())
            file.writeText("partial")
            val broken = session()
            broken.load()
            assertNull(broken.palette)
        } finally {
            root.deleteRecursively()
        }
    }

    @Test fun realShellsAndAppearanceUseTheSamePaletteAndKeepProfileSettingsSeparate() {
        fun source(path: String): String {
            val relative = "src/main/kotlin/com/vortx/android/ui/$path.kt"
            return listOf(File(relative), File("app/$relative"), File("android/app/$relative")).first(File::isFile).readText()
        }
        for (path in listOf("VortXApp", "tv/TvApp")) assertTrue(source(path).contains("VortXTheme("))
        for (path in listOf("VortXApp", "tv/TvSettingsScreen")) assertTrue(source(path).contains("AppearanceScreen("))
        assertTrue(source("screens/AppearanceScreen").contains("ThemeImportControls(localTheme, isTv)"))
        assertTrue(source("theme/Theme").contains("local?.palette?.colors ?: vortxColors(accent, oled)"))
        assertTrue(source("gallery/GalleryScreen").contains("useProfileTheme = false"))
        val store = source("theme/ProfileTheme")
        val picker = source("screens/ThemeImportControls")
        for (token in listOf("noBackupFilesDir", "store.preparedPlaybackAccess === access",
            "store.pickerRoster.value === roster", "withCompletedPickerMount(", "isPickerRosterCurrent("))
            assertTrue(token, store.contains(token))
        for (token in listOf("Intent.ACTION_OPEN_DOCUMENT", "Intent.EXTRA_LOCAL_ONLY", "pending != ticket",
            "key(viewer)", "preview !== choice", "theme_import_apply", "theme_import_reset", "launcher?.unregister()"))
            assertTrue(token, picker.contains(token))
        for (token in listOf("takePersistableUriPermission", "getSharedPreferences", "setAccent(", "setOled(", "setTextScale("))
            assertFalse(token, (store + picker).contains(token))
    }
}
