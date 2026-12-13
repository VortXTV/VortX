package com.vortx.android.ui.badges

import com.vortx.android.backup.SettingsBackup
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.util.Base64

class SourceBadgeBackupTest {
    @Test fun aLateDialogCannotAnswerForAnotherProfileOrReopenedAccount() {
        val owner = SessionOwnerSnapshot.Account("A", 1)
        val profile = UserProfile(id = "main", name = "Main", avatar = "A")
        val second = profile.copy(id = "second")
        val roster = AdmittedPickerRoster(Any(), owner, listOf(profile, second), profile.id, false, true)
        assertEquals("main", badgeProfileId("A", owner, roster, profile))
        assertNull(badgeProfileId(null, owner, roster, profile))
        assertNull(badgeProfileId("B", owner, roster, profile))
        assertNull(badgeProfileId("A", owner.copy(generation = 2), roster, profile))
        assertNull(badgeProfileId("A", owner, roster, second))
        assertNull(badgeProfileId("A", owner, roster, profile.copy(isKids = true)))
        assertNull(badgeProfileId("A", owner, null, profile))
        val waiting = AdmittedPickerRoster(Any(), owner, roster.profiles, profile.id, true, false)
        assertNull(badgeProfileId("A", owner, waiting, profile))
        assertNull(badgeProfileId("A", SessionOwnerSnapshot.UnknownOrUnavailable(2), roster, profile))
        assertEquals(UserProfile.OWNER_ID, badgeProfileId("signed-out", SessionOwnerSnapshot.SignedOutLocal(3), null, null))
    }

    @Test fun profileChangesAndRemovalCannotCarryAnAnswerToAnotherViewer() {
        val prefs = com.vortx.android.profile.LayoutMemoryPreferences()
        val first = BadgeKeys.forProfile("A", "main")!!
        val second = BadgeKeys.forProfile("A", "second")!!
        val other = BadgeKeys.forProfile("B", "main")!!
        val selected = BadgePreferences("tinted", true, mapOf("audio" to "#00CCDD"))
        first.write(prefs, selected)
        assertEquals(BadgePreferences(), second.read(prefs))
        assertEquals(BadgePreferences(), other.read(prefs))
        second.write(prefs, BadgePreferences().choose("plain"))
        other.write(prefs, BadgePreferences().choose("back"))
        assertEquals(selected, first.read(prefs))
        forgetSourceBadges(prefs, "main", "A")
        assertEquals(BadgePreferences(), first.read(prefs))
        assertEquals(BadgePreferences("plain", true), second.read(prefs))
        assertEquals(BadgePreferences("classic", true), other.read(prefs))
        assertTrue(prefs.all.keys.none { it.startsWith("stremiox.profiles.") })
    }

    @Test fun noBadgeDataIsPortableWithoutAnAdmittedViewer() {
        val keys = BadgeKeys.forProfile("A", "main")!!
        val all = mapOf(keys.style to "plain", keys.seen to true, keys.tints to "{}")
        val foreign = SettingsBackup.encode(all, "test", "test")!!
        assertNull(SettingsBackup.makeBackup(all, "test"))
        assertTrue(SettingsBackup.restoreValues(foreign)!!.isEmpty())
    }

    @Test fun canonicalKeysAndDottedVariantsCannotEnterNativeSync() {
        for (key in listOf("badgeStyle", "badgeStyleChooserSeen", "badgeTints")) {
            val base = "vortx.streams.$key"
            assertFalse(SettingsBackup.isSyncable(base))
            assertFalse(SettingsBackup.isSyncable("$base.foreign"))
        }
    }

    @Test fun mixedAccountFilesCanOnlyCarryTheCurrentViewersKeys() {
        val main = UserProfile.OWNER_ID
        val viewers = listOf("A" to main, "A" to "second", "B" to main, "signed-out" to main)
            .map { (owner, profile) -> BadgeKeys.forProfile(owner, profile)!! }
        val mixed = viewers.flatMap { listOf(it.style to "plain", it.seen to true, it.tints to "{}") }.toMap()
        val legacy = SettingsBackup.encode(mixed, "test", "test")!!
        for (viewer in viewers) {
            val backup = SettingsBackup.makeBackup(mixed, "test", badgeKeys = viewer.names)!!
            val restored = SettingsBackup.restoreValues(backup, viewer.names)!!
            assertEquals(viewer.names, restored.keys)
            assertEquals(viewer.names, SettingsBackup.restoreValues(legacy, viewer.names)!!.keys)
            for (other in viewers - viewer) assertTrue(SettingsBackup.restoreValues(backup, other.names)!!.isEmpty())
            val manifest = SettingsBackup.decodeDomain(backup)!!.getValue(SettingsBackup.BACKUP_TYPES_KEY) as String
            assertFalse(manifest.contains("streams.badge"))
        }
    }

    @Test fun scopedSettingsSurviveLocalBackupWithoutBecomingGlobalProfileEvents() {
        val keys = BadgeKeys.forProfile("account-A", UserProfile.OWNER_ID)!!
        val values = mapOf(keys.style to "tinted", keys.seen to true, keys.tints to """{"size":"#6A8899"}""")
        val bytes = SettingsBackup.makeBackup(values + ("vortx.other" to true), "test", badgeKeys = keys.names)!!
        val restored = SettingsBackup.restoreValues(bytes, keys.names)!!
        assertEquals(SettingsBackup.BackupValue.Str("tinted"), restored[keys.style])
        assertEquals(SettingsBackup.BackupValue.Bool(true), restored[keys.seen])
        assertEquals(SettingsBackup.BackupValue.Str(values[keys.tints] as String), restored[keys.tints])
        assertTrue(SettingsBackup.plistSettingsFrom(values).isEmpty())
        assertTrue(values.keys.none(SettingsBackup::isSyncable))
        val roster = listOf(UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "A"))
        val blob = SettingsBackup.settingsBlobFor(Base64.getEncoder().encodeToString(bytes), roster, 1.0, "test")!!
        val domain = SettingsBackup.decodeDomain(Base64.getDecoder().decode(blob))!!
        assertTrue(values.keys.none { it in domain })
        val manifest = domain.getValue(SettingsBackup.BACKUP_TYPES_KEY) as String
        assertTrue(manifest.contains("vortx.other"))
        assertFalse(manifest.contains("streams.badge"))
        val decoded = Base64.getDecoder().decode(JSONObject(String(bytes)).getString("payloadBase64"))
        assertFalse(String(decoded).contains("account-A"))
        assertFalse(String(domain.getValue(SettingsBackup.ROSTER_KEY) as ByteArray).contains("badgeStyle"))
        assertFalse(UserProfile.encodeRoster(roster).contains("account-A"))
    }
}
