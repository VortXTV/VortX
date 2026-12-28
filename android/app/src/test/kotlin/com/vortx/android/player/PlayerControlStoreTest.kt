package com.vortx.android.player

import com.vortx.android.profile.LayoutMemoryPreferences
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class PlayerControlStoreTest {
    private val first = CaptionViewer(requireNotNull(CaptionViewer.key("account", "viewer")), 2, Any(), Any())
    private val second = first.copy(key = requireNotNull(CaptionViewer.key("account", "other")))
    private val file = LayoutMemoryPreferences()
    private val chosen = PlayerControlLayout.decode("v1:speed,sleep")
    private var active: CaptionViewer? = first
    private fun store() = PlayerControlStore(file, active) { active }

    @Test fun aProfileResetOnlyRemovesTheToolbarAndPreservesAllOtherPlayerChoices() {
        file.edit().putString(first.key, "captions").putString("sound.v1." + first.key, "NORMAL").apply()
        val unrelated = file.all
        assertTrue(store().save(chosen))
        assertEquals(chosen, store().layout.value)
        active = second
        assertEquals(PlayerControlLayout.Default, store().layout.value)
        assertTrue(store().save(PlayerControlLayout.decode("v1:")))
        active = first
        assertTrue(store().save(PlayerControlLayout.Default))
        assertEquals(PlayerControlLayout.Default, store().layout.value)
        active = second
        assertTrue(store().layout.value.pinned.isEmpty())
        forgetPlayerControls(file, "other", "different")
        assertTrue(store().layout.value.pinned.isEmpty())
        forgetPlayerControls(file, "other", "account")
        assertEquals(unrelated, file.all)
    }

    @Test fun unresolvedKidsPickerAndStaleEditorsCannotReadOrReplaceAnAdultLayout() {
        val stale = store()
        assertTrue(store().save(chosen))
        assertFalse(stale.save(PlayerControlLayout.Default))
        val current = store()
        for (change in listOf(null, second, first.copy(generation = 3), first.copy(mount = Any()), first.copy(selection = Any()))) {
            active = change
            assertFalse(current.save(PlayerControlLayout.Default))
            if (change == null) {
                assertFalse(store().editable)
                assertEquals(PlayerControlLayout.Default, store().layout.value)
                assertFalse(store().save(chosen))
            }
        }
        active = first
        current.retire()
        assertFalse(current.save(PlayerControlLayout.Default))
        assertEquals(chosen, store().layout.value)
    }

    @Test fun invalidStoredTypesAreIgnoredAndNoDeviceBackupCanCarryTheLayout() {
        assertTrue(store().save(chosen))
        val key = file.all.keys.single()
        assertFalse("account" in key || "viewer" in key)
        file.edit().putInt(key, 17).apply()
        assertEquals(PlayerControlLayout.Default, store().layout.value)
        for ((name, count) in listOf("backup_rules" to 1, "data_extraction_rules" to 2)) {
            val policy = File("src/main/res/xml/$name.xml").readText()
            assertEquals(count, policy.split("vortx_caption_looks.xml").size - 1)
        }
        val root = File("src/main/kotlin/com/vortx/android")
        assertTrue("PlayerControlStore(captionFile(context)" in root.resolve("player/PlayerControlStore.kt").readText())
        assertTrue("forgetPlayerControls(" in root.resolve("profile/ProfileStore.kt").readText()
            .substringAfter("nativeGateway).remove(profile.id)"))
    }
}
