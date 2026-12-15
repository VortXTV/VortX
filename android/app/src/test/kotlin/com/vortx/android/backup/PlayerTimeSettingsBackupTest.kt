package com.vortx.android.backup

import com.vortx.android.player.PlayerTimeLabel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Date

/**
 * The player time label, the clock and the hold speed belong to this device, like the Effects and performance
 * choices: listed with them as device-local, so neither the account sync nor a backup file carries them (Apple's
 * SettingsBackup.deviceLocalKeys takes the same three keys once its settings write them).
 */
class PlayerTimeSettingsBackupTest {
    private val keys = listOf(
        PlayerTimeLabel.KEY_TIME_LABEL_MODE,
        PlayerTimeLabel.KEY_SHOW_CLOCK,
        PlayerTimeLabel.KEY_HOLD_SPEED,
    )

    @Test fun `the three keys are listed as device-local`() {
        keys.forEach { key ->
            assertTrue("$key is device-local", key in SettingsBackup.DEVICE_LOCAL_KEYS)
            assertFalse("$key never syncs", SettingsBackup.isSyncable(key))
            assertFalse("$key is not on the account sync list", key in SettingsBackup.SYNCABLE_SETTING_TYPES)
        }
    }

    @Test fun `a backup file leaves them out and keeps the settings beside them`() {
        val values = mapOf<String, Any>(
            PlayerTimeLabel.KEY_TIME_LABEL_MODE to "endsAt",
            PlayerTimeLabel.KEY_SHOW_CLOCK to true,
            PlayerTimeLabel.KEY_HOLD_SPEED to 3.0f,
            "vortx.mergeHomeDiscover" to false,
        )
        val backup = requireNotNull(SettingsBackup.makeBackup(values, "com.vortx.android", now = Date(0)))
        val restored = requireNotNull(SettingsBackup.restoreValues(backup))
        assertEquals(setOf("vortx.mergeHomeDiscover"), restored.keys)
        assertTrue(SettingsBackup.plistSettingsFrom(values).keys.none { it in keys })
    }
}
