package com.vortx.android.player

import com.vortx.android.sync.NativeAccountSyncTest
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BadSourceAutoRetrySettingTest {
    @Test fun defaultsOnAndBothChoicesRoundTripThroughTheExistingSettingsKey() {
        val context = NativeAccountSyncTest.TestContext()
        val prefs = context.getSharedPreferences("vortx_settings", 0)
        val key = "vortx.player.badSourceAutoRetry"
        assertEquals(key, BadSourceAutoRetrySetting.KEY)
        assertTrue(BadSourceAutoRetrySetting.isEnabled(context))
        assertFalse(prefs.contains(key))
        for (choice in listOf(false, true)) {
            BadSourceAutoRetrySetting.setEnabled(context, choice)
            assertEquals(mapOf(key to choice), prefs.all)
            assertEquals(choice, BadSourceAutoRetrySetting.isEnabled(context))
        }
        prefs.edit().putBoolean(key, false).apply()
        assertFalse(BadSourceAutoRetrySetting.isEnabled(context))
    }

    @Test fun reachablePhoneAndTvRowsWriteThePreferenceThatGatesPlayback() {
        val phone = source("ui/VortXApp.kt")
        assertTrue(phone.contains("onPlaybackClick = { showPlayback = true }"))
        assertTrue(phone.contains("PlaybackSettingsScreen(onBack = { showPlayback = false })"))
        val playback = source("ui/screens/PlaybackSettingsScreen.kt")
        val tv = source("ui/tv/TvSettingsScreen.kt")
        assertTrue(tv.contains("onClick = { route = TvSettingsRoute.PLAYBACK }"))
        assertTrue(tv.contains("PlaybackSettingsScreen(onBack = { route = TvSettingsRoute.ROOT }"))
        assertTrue(tv.contains("var autoRetry by remember(appContext, route)"))
        assertTrue(tv.contains("autoRetryLabel, \"auto retry\", \"auto-retry\""))
        assertTrue(tv.contains("val autoRetryLabel = stringResource(R.string.player_auto_retry)"))
        assertTrue(tv.contains("val next = !autoRetry"))
        for ((screen, row) in listOf(playback to "ToggleRow(", tv to "TvToggleRow(")) {
            assertTrue(screen.contains("mutableStateOf(BadSourceAutoRetrySetting.isEnabled(appContext))"))
            val toggle = screen.substringBefore("detail = stringResource(R.string.player_auto_retry_detail)", "")
                .substringAfterLast(row, "")
            val label = if (screen == tv) "autoRetryLabel" else "stringResource(R.string.player_auto_retry)"
            assertTrue(toggle.contains("label = $label,"))
            val action = screen.substringAfter("detail = stringResource(R.string.player_auto_retry_detail)", "")
                .substringBefore("},")
            assertTrue(action.contains("checked = autoRetry"))
            assertTrue(action.contains("BadSourceAutoRetrySetting.setEnabled(appContext, next)"))
            assertTrue(action.contains("autoRetry = BadSourceAutoRetrySetting.isEnabled(appContext)"))
        }
        for (shell in listOf(phone, source("ui/tv/TvApp.kt"))) {
            val failure = shell.substringAfter("onSourceFailed = if (", "").substringBefore("onProgress = ")
            assertTrue(failure.substringBefore("{").contains("&& BadSourceAutoRetrySetting.isEnabled(appContext)"))
            assertTrue(failure.contains(".retrySameSource(positionMs)"))
            assertTrue(failure.contains(".retryNextSource(positionMs)"))
            assertTrue(Regex("""else\s*\{\s*null\s*}""").containsMatchIn(failure))
        }
    }

    @Test fun eachSwitchExposesOneActionAndAnOnOffState() {
        val shared = source("ui/screens/SettingsControls.kt").substringAfter("internal fun ToggleRow(")
            .substringBefore("\n}")
        val tv = source("ui/tv/TvSettingsScreen.kt").substringAfter("private fun TvToggleRow(")
            .substringBefore("\n}")
        assertTrue(shared.contains(".toggleable("))
        assertTrue(shared.contains("value = checked"))
        assertTrue(shared.contains("onValueChange = onCheckedChange"))
        assertFalse(shared.contains(".selectable("))
        assertTrue(tv.contains("onClick = onToggle"))
        assertTrue(tv.contains("mergeDescendants = true"))
        assertTrue(tv.contains("toggleableState = if (checked) ToggleableState.On else ToggleableState.Off"))
        for (row in listOf(shared, tv)) {
            assertTrue(row.contains("role = Role.Switch"))
            assertTrue(row.substringAfter("Switch(", "").contains("onCheckedChange = null"))
        }
    }

    private fun source(path: String): String {
        val relative = "src/main/kotlin/com/vortx/android/$path"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .first(File::isFile).readText()
    }
}
