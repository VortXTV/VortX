package com.vortx.android.update

import android.content.SharedPreferences
import java.io.File
import java.lang.reflect.Proxy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class UpdateNoticeSettingsTest {
    private fun source(path: String) = listOf("", "app/", "android/app/")
        .map { File("${it}src/main/$path") }.first(File::isFile).readText()

    @Test
    fun previouslyPreparedUpdateDoesNotLabelANewerNoticeAsReady() {
        val old = UpdateChecker.Release("1.0.0", 101, "Beta", "")
        val newer = old.copy(build = 102)
        val ready = UpdateChecker.InstallPhase.Ready(old.key, File("synthetic.apk"))
        assertTrue(old.isReady(ready))
        assertEquals(false, newer.isReady(ready))
        assertEquals(false, old.isReady(UpdateChecker.InstallPhase.Downloading(1, 10)))
    }

    @Test
    fun upgradeKeepsCurrentDefaultsAndExplicitChangesSurviveReopening() {
        val values = mutableMapOf<String, Any>("stremiox.update.lastChecked" to 123L)
        val editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { proxy, method, args ->
            when (method.name) {
                "putBoolean" -> proxy.also { values[args[0] as String] = args[1] as Boolean }
                "apply" -> null
                else -> error(method.name)
            }
        }
        val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
            when (method.name) {
                "getBoolean" -> (values[args[0] as String] ?: args[1]) as Boolean
                "edit" -> editor
                else -> error(method.name)
            }
        } as SharedPreferences
        assertTrue(UpdateChecker.includeBetaNotices(prefs))
        assertEquals(1, values.size)
        for (include in listOf(false, true, false)) {
            UpdateChecker.setIncludeBetaNotices(prefs, include)
            assertEquals(include, UpdateChecker.includeBetaNotices(prefs))
        }
        assertEquals(123L, values["stremiox.update.lastChecked"])
        values[values.keys.single { it != "stremiox.update.lastChecked" }] = "true"
        assertEquals(false, UpdateChecker.includeBetaNotices(prefs))
    }

    @Test
    fun deviceChoiceStaysOutOfCloudBackupAndDeviceTransfer() {
        val rule = """<exclude domain="sharedpref" path="vortx_update_observations.xml" />"""
        assertTrue(source("res/xml/backup_rules.xml").contains(rule))
        val rules = source("res/xml/data_extraction_rules.xml")
        for (section in listOf("cloud-backup", "device-transfer")) {
            assertTrue(section, rules.substringAfter("<$section>").substringBefore("</$section>").contains(rule))
        }
    }

    @Test
    fun openingAnUpdateFromSettingsOnlyReviewsIt() {
        val code = source("kotlin/com/vortx/android/update/UpdateUi.kt")
            .substringAfter("fun UpdateAvailableBanner(").substringBefore("/**")
        assertTrue(code.contains("UpdateChecker.review(current)"))
        assertEquals(false, code.contains("prepareInstall("))
        assertEquals(false, code.contains("launchInstall("))
    }

    @Test
    fun televisionNotesOfferRemoteScrollingThroughLongReleases() {
        val code = source("kotlin/com/vortx/android/ui/tv/TvWhatsNewScreen.kt")
        assertTrue(code.contains("items(release.blocks)"))
        assertTrue(code.contains(".focusable()"))
        assertEquals(false, code.contains("onClick = {}"))
    }

    @Test
    fun bothSettingsScreensKeepTheBundledNotesAndUseTheSameLocalControl() {
        for (screen in listOf("screens/WhatsNewScreen", "tv/TvWhatsNewScreen")) {
            val code = source("kotlin/com/vortx/android/ui/$screen.kt")
            assertTrue(screen, code.contains("WhatsNew.load(context)"))
            assertTrue(screen, code.contains("UpdateNoticeSetting()"))
            assertTrue(screen, code.contains("installedUpdateVersion()"))
        }
        fun keys(folder: String) = Regex("""<string name="([^"]+)"""")
            .findAll(source("res/$folder/strings_update_notices.xml")).map { it.groupValues[1] }.toSet()
        assertEquals(keys("values"), keys("values-ru"))
    }
}
