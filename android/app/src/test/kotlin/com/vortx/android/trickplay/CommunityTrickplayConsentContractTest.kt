package com.vortx.android.trickplay

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CommunityTrickplayConsentContractTest {

    @Test
    fun `playback settings keep local previews independent from profile sharing`() {
        val phoneSettings = projectFile("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt")
        val preference = projectFile("src/main/kotlin/com/vortx/android/trickplay/CommunityTrickplay.kt")
        val session = projectFile("src/main/kotlin/com/vortx/android/trickplay/TrickplaySession.kt")

        assertTrue(phoneSettings.contains("R.string.picture_preview_density"))
        assertTrue(phoneSettings.contains("previewSharing.setPreviews("))
        assertTrue(phoneSettings.contains("CommunityTrickplay.setEnabled(appContext, it)"))
        assertTrue(session.contains("CommunityTrickplay.fetch(expected.key, expected.request, control)"))
        assertTrue(session.contains("val sheet = expected.sheet ?: return@withLock null"))
        assertTrue(session.contains("if (!shield.permitsCommunity || !readAllowed()) return null"))
        assertTrue(session.contains("if (!permissions.canRead()) return false"))
        assertTrue(session.contains("if (!permissions.canRead()) publication.discardSheet()"))
        assertTrue(preference.contains("!MoatConsent.contributeAndConsume(context)"))
        assertTrue(preference.contains("connection.instanceFollowRedirects = false"))
        assertTrue(preference.contains("VortXEdgeAuth.sign(connection)"))
        val setup = session.substringAfter("fun configure(").substringBefore("private suspend fun")
        assertFalse(setup.contains("resolveTt("))
        assertFalse(setup.contains("scope.launch"))
        assertTrue(session.contains("read = { CommunityTrickplay.isEnabled(context) }"))

        assertTrue(session.contains("fun configure(mediaRef: MediaRef?, durationSeconds: Double) {\n        if (!permissions.local()) return"))
        assertTrue(session.contains("fun recordFrame(jpeg: ByteArray, timeSeconds: Double, videoHeight: Int) {\n        if (!permissions.local()) return"))
        assertTrue(session.contains("admissionQueue.enqueue {\n            if (!permissions.local()) return@enqueue"))
        val captureBody = session.substringAfter("fun recordFrame(").substringBefore("private suspend fun keepFrame")
        assertTrue(captureBody.contains("if (!contributionIsCurrent(source.consentGeneration)) return@enqueue"))
        assertTrue(captureBody.indexOf("localCache.store(") < captureBody.indexOf("prepareContribution("))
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
        assertTrue(session.contains("CommunityTrickplayRequestControl(permissions::canUpload)"))
        assertTrue(session.contains("if (!contributionIsCurrent(request.source.consentGeneration)) return"))
        assertTrue(session.contains("if (!contributionIsCurrent(push.consentGeneration)) {"))
        assertTrue(session.contains("localCache.clear()"))
        assertTrue(preference.contains("if (!writeTrickplayBody("))
        val afterResponse = preference.substringAfter("val code = connection.responseCode", "")
        assertTrue(afterResponse.substringBefore("val obj").contains("!canContribute() || !requestControl.isActive()"))
        assertFalse(preference.contains("canContribute: () -> Boolean = { isEnabled(context) }"))
        assertFalse(phoneSettings.contains("CommunityTrickplay.setEnabled(appContext, !it)"))
    }

    @Test fun savingDataDoesNotDisableCachedOrConsentedSeekPreviews() {
        val session = projectFile("src/main/kotlin/com/vortx/android/trickplay/TrickplaySession.kt")
        val host = projectFile("src/main/kotlin/com/vortx/android/player/PlaybackPicture.kt")
        val readable = session.substringAfter("private fun readAllowed()").substringBefore("internal fun beginCommunityPreview")
        assertTrue(readable.contains("permissions.canRead()") && readable.contains("network.online"))
        assertFalse(readable.contains(".saving") || readable.contains("UNMETERED") || readable.contains("sourcePrefs"))
        assertTrue(host.contains("spoilerSafe = false"))
        assertFalse(host.contains("DisposableEffect(session, shield, network)"))
        val preview = session.substringAfter("internal suspend fun loadPreviewAt(").substringBefore("fun recordFrame(")
        assertTrue(preview.contains("permissions.canRead()"))
        assertFalse(preview.contains("readAllowed()"))
    }

    @Test fun reusePrecedesCaptureEvenForContributorsAndNeverEnqueuesSavedBytes() {
        val session = projectFile("src/main/kotlin/com/vortx/android/trickplay/TrickplaySession.kt")
        val host = projectFile("src/main/kotlin/com/vortx/android/player/PlaybackPicture.kt")
        val reuse = session.substringAfter("internal suspend fun hasSavedCapture(").substringBefore("internal suspend fun loadPreviewAt(")
        assertTrue(reuse.contains("permissions.local()") && reuse.contains("publication.isCurrent(expected)"))
        assertFalse(reuse.contains("permissions.canUpload()") || reuse.contains("recordFrame("))
        val saved = host.indexOf("session.hasSavedCapture(")
        assertTrue(saved >= 0 && host.indexOf("engine.captureFrameJpeg(") > saved)
    }

    @Test fun sharedRequestsAndContributionsRequireAnAdmittedVideoAndRetainTheirOwnLifetimes() {
        val session = projectFile("src/main/kotlin/com/vortx/android/trickplay/TrickplaySession.kt")
        val host = projectFile("src/main/kotlin/com/vortx/android/player/PlaybackPicture.kt")
        val setup = session.substringAfter("fun attach(").substringBefore("private fun configure(")
        val verify = setup.indexOf("verifiedPreviewVideo(playable, profileId)")
        assertTrue(verify >= 0 && setup.indexOf("configure(ref.takeIf { video != null }, seconds)") > verify)
        assertFalse(setup.contains("configure(ref, seconds)"))
        val enqueue = session.substringAfter("fun recordFrame(").substringBefore("private suspend fun keepFrame")
        val deny = enqueue.indexOf("if (source.identity.imdb == null && source.identity.tmdb == null) return@enqueue")
        assertTrue(deny >= 0 && deny < enqueue.indexOf("prepareContribution(request)"))
        // A session owns the settled keys. Even a temporarily unavailable duration
        // must not reset the native load's cap or retire picture tuning on opt-out.
        assertTrue(host.contains("remember(anchor, mounted) {"))
        assertFalse(host.contains("remember(reset, previews)"))
        assertTrue(host.contains("remember(anchor, reset) {"))
        assertTrue(host.contains("it.attach(playable, anchor.durationMs)"))
        val starts = host.indexOf("remember(engine, state.seekLoad) { CommunityPreviewBudget.Load() }")
        assertTrue(starts >= 0 && starts < host.indexOf("if (privateSession"))
        assertTrue(host.contains("remember(starts, session) { CommunityPreviewBudget(starts) }"))
        assertTrue(host.contains("session.beginCommunityPreview(shield, downloads)"))
        assertTrue(host.contains("anchor.ownsClock(it.seekLoad, it.durationMs)"))
        assertFalse(host.contains("it.durationMs == duration"))
        assertTrue(host.contains("PreviewShield(anchor.durationMs, timeline, scenes, waiting, spoilerSafe = false)"))
        assertTrue(host.contains("DisposableEffect(session, shield, network?.online)"))
        assertTrue(session.contains("!budget.admit(expected.key)"))
        assertTrue(session.contains("closerThan = memory?.timeMs"))
        assertTrue(session.contains("localFrame(closer) ?: localFrame(memory)"))
        assertTrue(host.contains("permitsFrame(captured, target, currentShield(), played, settings.density)"))
        val finish = session.substringAfter("fun finishAndFlush()").substringBefore("private fun uploadDecision")
        assertFalse(finish.contains("readObserver.close()"))
        assertTrue(finish.contains("observerDrain.seal(teardown)"))
        assertTrue(session.contains("observerDrain.trackUpload(scope.launch { pushUpload(push) })"))
    }

    @Test
    fun phoneExplainsTheSharingOfScrubPreviews() {
        val phoneSettings = projectFile("src/main/kotlin/com/vortx/android/ui/screens/PlaybackSettingsScreen.kt")
        val strings = projectFile("src/main/res/values/strings_community_previews.xml")
        assertTrue(phoneSettings.contains("detail = stringResource(R.string.community_scrub_preview_sharing)"))
        assertTrue(strings.contains("current video"))
        assertTrue(strings.contains("Download community previews"))
        assertTrue(strings.contains("Editions may vary"))
        assertTrue(phoneSettings.contains("footer = MoatConsent.DISCLOSURE + \" \" + stringResource(R.string.community_sharing_settings)"))
        assertTrue(strings.contains("Turn off contributions to stop sharing preview thumbnails."))
        assertTrue(phoneSettings.contains("label = stringResource(R.string.picture_preview_contribute)"))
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
