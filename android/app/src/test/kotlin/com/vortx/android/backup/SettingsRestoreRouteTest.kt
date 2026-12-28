package com.vortx.android.backup

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class SettingsRestoreRouteTest {
    private val root = listOf("src/main/kotlin", "app/src/main/kotlin", "android/app/src/main/kotlin")
        .map { File(it, "com/vortx/android") }.first(File::isDirectory)
    private fun source(path: String) = File(root, path).readText()

    @Test fun onlyPhoneLocalImportPreviewsAndThePickerCannotApplyAnything() {
        assertTrue(source("ui/VortXApp.kt").contains("BackupRestoreScreen(onBack ="))
        val phone = source("ui/screens/BackupRestoreScreen.kt")
        assertTrue(phone.contains("CheckedOpenDocument()"))
        val picker = phone.substringAfter("CheckedOpenDocument()").substringBefore("AlertDialog(")
        assertTrue(picker.contains("request.review"))
        assertTrue(picker.contains("openInputStream(uri)"))
        assertTrue(picker.contains("uri.scheme != ContentResolver.SCHEME_CONTENT"))
        assertTrue(picker.contains("readSettingsDocument"))
        assertFalse(picker.contains(".readBytes()"))
        assertFalse(picker.contains("applyRestore("))
        assertFalse(picker.contains("reloadFromDefaults()"))
        assertEquals(1, Regex("openInputStream").findAll(phone).count())
        val dialog = phone.substringAfter("AlertDialog(").substringBefore("Scaffold(")
        assertTrue(dialog.contains("review.summary"))
        assertTrue(dialog.contains("onDismissRequest ="))
        assertTrue(dialog.contains("Cancel"))
        val confirmed = dialog.substringAfter("confirmButton =").substringAfter("onClick =")
        assertTrue(confirmed.contains("preview === review"))
        assertTrue(confirmed.contains("review.confirm"))
        assertTrue(confirmed.contains("NativeSettingsFence.tryFlatSettingsMutation"))
        assertTrue(confirmed.contains("applyRestore(prefs, values)"))
        assertFalse(confirmed.contains("contentResolver"))
        assertFalse(phone.contains("it.message"))
        assertFalse(phone.contains("rememberSaveable"))
        val action = phone.substringAfter("label = \"Restore from a backup\"").substringBefore("importLauncher.launch")
        assertTrue(action.contains("captureLocalLibraryMutationAdmission()"))
        assertTrue(action.contains("badges.isCurrent()"))
        assertTrue(action.contains("badgeKeys = badges.backupKeys"))
        assertTrue(action.contains("syncManager === manager"))
    }

    @Test fun phoneExportNeverHandsTheWholePreferenceFileToTheEncoder() {
        val phone = source("ui/screens/BackupRestoreScreen.kt")
        assertTrue(phone.contains("makeLocalSettingsBackup("))
        assertFalse(phone.contains("SettingsBackup.makeBackup("))
        assertFalse(phone.contains("it.message"))
    }

    @Test fun televisionKeepsTheExistingAccountRoute() {
        assertTrue(source("ui/tv/TvSettingsScreen.kt").contains("TvBackupRestoreScreen("))
        val tv = source("ui/tv/TvBackupRestoreScreen.kt")
        assertTrue(tv.contains("VortXAccountContent("))
        assertFalse(tv.contains("OpenDocument"))
        assertFalse(tv.contains("applyRestore"))
    }
}
