package com.vortx.android.player.subtitles

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import com.vortx.android.model.TrackPreferencesStore
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The one new setting, "Automatic subtitle timing" (design S1 and 5.9, task K10): its key, default and store,
 * its row on both settings screens, and how the player combines it with the remote community gate. The
 * precedence itself is replayed against the machine in SubtitleTimingMachineTest.
 */
class SubtitleTimingSettingTest {
    private val setting = JSONObject(SubtitleTimingFixtures.file("subtitle-timing-contract.json").readText())
        .getJSONObject("setting")

    @Test fun theStoreKeepsOneBoolOnTheContractKeyAndDefaultsOn() {
        assertEquals(setting.getString("nativeKey"), TrackPreferencesStore.KEY_AUTO_SUBTITLE_TIMING)
        assertEquals(SubtitleTimingContract.SETTING_KEY, TrackPreferencesStore.KEY_AUTO_SUBTITLE_TIMING)
        val prefs = SettingPreferences()
        val store = TrackPreferencesStore(SettingPreferencesContext(prefs))
        assertEquals(setting.getBoolean("default"), store.autoSubtitleTiming)
        assertTrue("reading the default writes nothing", prefs.values.isEmpty())
        store.autoSubtitleTiming = false
        // Stored as a Boolean, the type the settings blob carries for this key.
        assertEquals(false, prefs.values[TrackPreferencesStore.KEY_AUTO_SUBTITLE_TIMING])
        assertFalse(TrackPreferencesStore(SettingPreferencesContext(prefs)).autoSubtitleTiming)
        store.autoSubtitleTiming = true
        assertEquals(true, prefs.values[TrackPreferencesStore.KEY_AUTO_SUBTITLE_TIMING])
    }

    @Test fun bothSettingsScreensShowTheSettingAfterPreferAddOnSubtitles() {
        val screens = mapOf(
            "ui/screens/PlaybackSettingsScreen.kt" to ("title = \"Audio & subtitle languages\"" to "SettingsSection("),
            "ui/tv/TvSettingsScreen.kt" to ("section(SettingsSlot.EXTERNAL_SUBTITLES," to "section(SettingsSlot."),
        )
        for ((path, bounds) in screens) {
            val text = source(path)
            val start = text.indexOf(bounds.first)
            assertTrue("$path section", start >= 0)
            val section = text.substring(start, text.indexOf(bounds.second, start + bounds.first.length).takeIf { it > 0 } ?: text.length)
            val row = section.indexOf("R.string.subtitle_timing_s_name")
            assertTrue("$path draws the name from its resource", row >= 0)
            assertTrue("$path draws the description from its resource", section.contains("R.string.subtitle_timing_s_description"))
            assertTrue("$path places it after Prefer add-on subtitles", section.indexOf("\"Prefer add-on subtitles\"") in 0 until row)
            assertTrue("$path seeds the row from the store", text.contains("mutableStateOf(trackStore.autoSubtitleTiming)"))
            assertTrue("$path writes through the store", section.contains("trackStore.autoSubtitleTiming = "))
            // The web-only line never shows on Android, and the copy is never typed in by hand.
            assertFalse(path, text.contains("subtitle_timing_s_web_extra"))
            assertFalse(path, text.contains("\"Automatic subtitle timing\"") || text.contains(SubtitleTimingContract.S_DESCRIPTION))
        }
        // The TV list filter finds the row by its own name.
        val tv = source("ui/tv/TvSettingsScreen.kt")
        val filter = tv.substringAfter("section(SettingsSlot.EXTERNAL_SUBTITLES,", "")
            .substringBefore(") { title ->").substringAfter("show(", "")
        assertTrue(filter, filter.contains("\"automatic subtitle timing\""))
    }

    @Test fun thePlayerReadsTheStoreAndTheCommunityShiftNeedsTheSettingAndTheGate() {
        val screen = source("player/PlayerScreen.kt")
        val capabilities = screen.substringAfter("fun subtitleTimingCapabilities(): SubtitleTimingCapabilities {")
            .substringBefore("\n    }\n")
        assertTrue(capabilities, capabilities.contains("settingOn = TrackPreferencesStore(context).autoSubtitleTiming"))
        assertTrue(capabilities, capabilities.contains("RemoteConfig.isFeatureOn(SubtitleTimingContract.REMOTE_GATE"))
        assertFalse("one reader for the setting", screen.contains("getBoolean(SubtitleTimingContract.SETTING_KEY"))
        // The pool lookup made for the shift alone, and the shift itself, need the setting and the gate.
        val lookup = screen.substringAfter("// The community shift is for an external subtitle only.")
            .substringBefore("fun selectPooledSubtitle(")
        assertTrue(lookup, lookup.contains("val shiftAllowed = subtitleTimingCapabilities().communityShiftAllowed"))
        assertTrue(lookup, lookup.contains("!(subtitleTimingUi.externalActive && shiftAllowed)"))
        assertTrue(lookup, lookup.contains("if (shiftAllowed && offset != null"))
        assertFalse("the gate is read once, through the capabilities", lookup.contains("isFeatureOn("))
    }

    private fun source(path: String): String = listOf("src/main/kotlin", "app/src/main/kotlin", "android/app/src/main/kotlin")
        .map { File(it, "com/vortx/android/$path") }
        .firstOrNull(File::isFile)?.readText() ?: error("Could not locate $path from ${File(".").absolutePath}")
}

/** A context that hands out one in-memory preferences file, as the store's application context. */
private class SettingPreferencesContext(private val prefs: SharedPreferences) : ContextWrapper(null) {
    override fun getApplicationContext(): Context = this
    override fun getSharedPreferences(name: String?, mode: Int): SharedPreferences {
        assertEquals(TrackPreferencesStore.PREFS_FILE, name)
        return prefs
    }
}

private class SettingPreferences : SharedPreferences {
    val values: MutableMap<String, Any?> = mutableMapOf()

    override fun getAll(): MutableMap<String, *> = values.toMutableMap()
    override fun getString(key: String?, defValue: String?): String? = values[key] as? String ?: defValue
    @Suppress("UNCHECKED_CAST")
    override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
        (values[key] as? Set<String>)?.toMutableSet() ?: defValues
    override fun getInt(key: String?, defValue: Int): Int = values[key] as? Int ?: defValue
    override fun getLong(key: String?, defValue: Long): Long = values[key] as? Long ?: defValue
    override fun getFloat(key: String?, defValue: Float): Float = values[key] as? Float ?: defValue
    override fun getBoolean(key: String?, defValue: Boolean): Boolean = values[key] as? Boolean ?: defValue
    override fun contains(key: String?): Boolean = values.containsKey(key)
    override fun edit(): SharedPreferences.Editor = SettingPreferencesEditor()
    override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
    override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit

    private inner class SettingPreferencesEditor : SharedPreferences.Editor {
        private val updates = linkedMapOf<String, Any?>()
        override fun putString(key: String, value: String?) = apply { updates[key] = value }
        override fun putStringSet(key: String, values: MutableSet<String>?) = apply { updates[key] = values?.toSet() }
        override fun putInt(key: String, value: Int) = apply { updates[key] = value }
        override fun putLong(key: String, value: Long) = apply { updates[key] = value }
        override fun putFloat(key: String, value: Float) = apply { updates[key] = value }
        override fun putBoolean(key: String, value: Boolean) = apply { updates[key] = value }
        override fun remove(key: String) = apply { updates[key] = null }
        override fun clear() = apply { values.clear() }
        override fun commit(): Boolean {
            updates.forEach { (key, value) -> if (value == null) values.remove(key) else values[key] = value }
            return true
        }
        override fun apply() { commit() }
    }
}
