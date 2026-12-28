package com.vortx.android.trickplay

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CommunityTrickplayConsentContractTest {

    @Test
    fun `playback settings keep reads independent from profile sharing`() {
        val phoneSettings = projectFile("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt")
        val preference = projectFile("src/main/kotlin/com/vortx/android/trickplay/CommunityTrickplay.kt")
        val session = projectFile("src/main/kotlin/com/vortx/android/trickplay/TrickplaySession.kt")

        assertTrue(phoneSettings.contains("label = \"Community scrub previews\""))
        assertTrue(phoneSettings.contains("mutableStateOf(CommunityTrickplay.isEnabled(appContext))"))
        assertTrue(phoneSettings.contains("CommunityTrickplay.setEnabled(appContext, it)"))

        assertTrue(preference.contains("const val SETTING_KEY = \"stremiox.communityTrickplay\""))
        assertTrue(preference.contains("if (!prefs.contains(SETTING_KEY)) return true"))
        assertTrue(preference.contains(".putBoolean(SETTING_KEY, enabled)"))

        assertTrue(session.contains("fun configure(mediaRef: MediaRef?, durationSeconds: Double) {\n        if (!permissions.local()) return"))
        assertTrue(session.contains("fun recordFrame(jpeg: ByteArray, timeSeconds: Double, videoHeight: Int) {\n        if (!permissions.local()) return"))
        assertTrue(session.contains("admissionQueue.enqueue {\n            if (!permissions.local()) return@enqueue"))
        assertTrue(session.contains("if (!contributionIsCurrent(source.consentGeneration)) return@withState key to null"))
        assertTrue(session.contains("val generation = source.consentGeneration"))
        assertTrue(session.contains("if (!publication.isCurrent(source) || sourceOwner !== source || !contributionIsCurrent(generation)) return null"))
        val revoke = session.substringAfter("val revokedRequests = publication.withState {", "")
            .substringBefore("revokedRequests.forEach(CommunityTrickplayRequestControl::cancel)", "")
        val capture = revoke.indexOf("val requests = activeRequests.iterator()")
        val collect = revoke.indexOf("while (requests.hasNext()) add(requests.next())")
        val cancel = revoke.indexOf("scope.coroutineContext.cancelChildren()")
        assertTrue(capture >= 0 && capture < collect && collect < cancel)
        assertTrue(revoke.contains("val requestsToRevoke = buildList {"))
        assertTrue(revoke.substring(cancel).contains("\n            requestsToRevoke\n        }"))
        assertFalse(revoke.contains("activeRequests.toList()"))
        assertTrue(session.contains("revokedRequests.forEach(CommunityTrickplayRequestControl::cancel)"))
        assertTrue(session.contains("uploadCoordinator.revokeAdmissions()"))
        assertTrue(session.contains("scope.coroutineContext.cancelChildren()"))
        assertTrue(session.contains("canContribute = { contributionIsCurrent(push.consentGeneration) }"))
        assertTrue(session.contains("CommunityTrickplay.fetch(key, requestControl)"))
        assertTrue(session.contains("CommunityTrickplayRequestControl(permissions::canRead)"))
        assertTrue(session.contains("if (!requestIsCurrent(request) || !requestControl.isActive() || contentKey != key"))
        assertTrue(session.contains("if (!contributionIsCurrent(push.consentGeneration)) {"))
        assertTrue(session.contains("if (!permissions.canRead()) publication.discardSheet()"))
        assertTrue(preference.contains("if (!writeTrickplayBody("))
        val afterResponse = preference.substringAfter("val code = connection.responseCode", "")
        assertTrue(afterResponse.substringBefore("val obj").contains("!canContribute() || !requestControl.isActive()"))
        assertFalse(preference.contains("canContribute: () -> Boolean = { isEnabled(context) }"))
        assertFalse(phoneSettings.contains("CommunityTrickplay.setEnabled(appContext, !it)"))
    }

    @Test
    fun phoneExplainsTheSharingOfScrubPreviews() {
        val phoneSettings = projectFile("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt")
        val strings = projectFile("src/main/res/values/strings_community_previews.xml")
        val scrub = phoneSettings.substringAfter("label = \"Community scrub previews\"", "").substringBefore("checked = communityScrub")
        assertTrue(scrub.contains("detail = stringResource(R.string.community_scrub_preview_sharing)"))
        assertTrue(strings.contains("""<string name="community_scrub_preview_sharing">Download community preview thumbnails when seeking. This does not share your frames.</string>"""))
        assertTrue(phoneSettings.contains("footer = MoatConsent.DISCLOSURE + \" \" + stringResource(R.string.community_sharing_settings)"))
        assertTrue(strings.contains("""<string name="community_sharing_settings">These controls work independently. Turn off contributions to stop sharing preview thumbnails.</string>"""))
        assertTrue(phoneSettings.contains("label = \"Contribute scrub previews\""))
        assertTrue(phoneSettings.contains("previewSharing.setEnabled(it)"))
        assertTrue(strings.contains("Share generated thumbnails, title ID and episode details"))
        assertFalse(phoneSettings.contains("Turning community improvements off stops sharing and receiving community data"))
    }

    @Test
    fun `a restored read choice cannot grant uploads or carry them to another profile`() {
        val share = projectFile("src/main/kotlin/com/vortx/android/trickplay/PreviewSharing.kt")
        assertTrue(share.contains("prefs.getBoolean(key, false)"))
        assertTrue(share.contains("viewer.scope"))
        assertTrue(share.contains("TrackViewer.current(it)"))
        val enabled = share.substringAfter("fun enabled(): Boolean", "").substringBefore("fun setEnabled")
        assertTrue(enabled.contains("viewer.retainedBy(currentViewer("))
        assertTrue(share.substringAfter("fun setEnabled", "").contains("viewer.retainedBy(currentViewer("))
        val session = projectFile("src/main/kotlin/com/vortx/android/trickplay/TrickplaySession.kt")
        assertTrue(session.contains("upload = { sharing?.enabled() == true"))
        val player = projectFile("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        assertTrue(player.contains("TrickplaySession(context, originalPlaybackOwner, trackViewer)"))
        val exclude = """<exclude domain="sharedpref" path="vortx_preview_consent.xml" />"""
        assertTrue(projectFile("src/main/res/xml/backup_rules.xml").contains(exclude))
        val extraction = projectFile("src/main/res/xml/data_extraction_rules.xml")
        assertTrue(extraction.substringBefore("</cloud-backup>").contains(exclude))
        assertTrue(extraction.substringAfter("<device-transfer>").contains(exclude))
        assertFalse(projectFile("src/main/kotlin/com/vortx/android/backup/SettingsBackup.kt").contains("vortx_preview_consent"))
    }

    private fun projectFile(relativePath: String): String {
        val candidates = listOf(File(relativePath), File("app/$relativePath"), File("android/app/$relativePath"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }
}
