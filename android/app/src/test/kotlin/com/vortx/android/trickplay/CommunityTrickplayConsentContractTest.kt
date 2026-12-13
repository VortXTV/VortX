package com.vortx.android.trickplay

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CommunityTrickplayConsentContractTest {

    @Test
    fun `phone setting persists the shared consent and gates capture work`() {
        val phoneSettings = projectFile("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt")
        val preference = projectFile("src/main/kotlin/com/vortx/android/trickplay/CommunityTrickplay.kt")
        val session = projectFile("src/main/kotlin/com/vortx/android/trickplay/TrickplaySession.kt")

        assertTrue(phoneSettings.contains("label = \"Community scrub previews\""))
        assertTrue(phoneSettings.contains("mutableStateOf(CommunityTrickplay.isEnabled(appContext))"))
        assertTrue(phoneSettings.contains("CommunityTrickplay.setEnabled(appContext, it)"))

        assertTrue(preference.contains("const val SETTING_KEY = \"stremiox.communityTrickplay\""))
        assertTrue(preference.contains("if (!prefs.contains(SETTING_KEY)) return true"))
        assertTrue(preference.contains(".putBoolean(SETTING_KEY, enabled)"))

        assertTrue(session.contains("fun configure(mediaRef: MediaRef?, durationSeconds: Double) {\n        if (!CommunityTrickplay.isEnabled(context)) return"))
        assertTrue(session.contains("fun recordFrame(jpeg: ByteArray, timeSeconds: Double, videoHeight: Int) {\n        if (!CommunityTrickplay.isEnabled(context)) return"))
        assertTrue(session.contains("admissionQueue.enqueue {\n            if (!contributionIsCurrent(source.consentGeneration)) return@enqueue"))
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
        assertFalse(phoneSettings.contains("CommunityTrickplay.setEnabled(appContext, !it)"))
    }

    @Test
    fun phoneExplainsTheSharingOfScrubPreviews() {
        val phoneSettings = projectFile("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt")
        val strings = projectFile("src/main/res/values/strings_community_previews.xml")
        val scrub = phoneSettings.substringAfter("label = \"Community scrub previews\"", "").substringBefore("checked = communityScrub")
        assertTrue(scrub.contains("detail = stringResource(R.string.community_scrub_preview_sharing)"))
        assertTrue(strings.contains("""<string name="community_scrub_preview_sharing">Share and reuse preview thumbnails from videos you watch.</string>"""))
        assertTrue(phoneSettings.contains("footer = MoatConsent.DISCLOSURE + \" \" + stringResource(R.string.community_sharing_settings)"))
        assertTrue(strings.contains("""<string name="community_sharing_settings">These controls work independently. Turn both off to stop sharing metadata and preview thumbnails.</string>"""))
        assertFalse(phoneSettings.contains("Turning community improvements off stops sharing and receiving community data"))
    }

    private fun projectFile(relativePath: String): String {
        val candidates = listOf(File(relativePath), File("app/$relativePath"), File("android/app/$relativePath"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }
}
