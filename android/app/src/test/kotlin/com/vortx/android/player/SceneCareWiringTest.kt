package com.vortx.android.player

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class SceneCareWiringTest {
    private val root = File("src/main/kotlin/com/vortx/android")
    private val screen = root.resolve("player/PlayerScreen.kt").readText()
    private val chrome = root.resolve("player/PlayerChrome.kt").readText()
    private val mpv = File("src/full/kotlin/com/vortx/android/player/mpv")

    @Test fun sameRouteForTvAndPhoneAndNoPrivateOrRemoteWrites() {
        assertTrue("rememberSceneCare(" in screen && "sceneCare.menu" in screen)
        assertTrue("ControlSheet.SCENE_CARE" in chrome && "SceneCareEditor(" in chrome)
        val host = root.resolve("player/SceneCareHost.kt").readText()
        for (term in listOf("TrackViewer.current", "retainedBy(", "privateSession", "canReplay(", "DisplayListener",
            "hasPlaybackReceipt()", "seekRevision", "RESUMED", "seekLoad")) assertTrue(term, term in host)
        for (term in listOf("AudioManager", "setStreamVolume", "delay(", "SkipTimestampService", "DiagnosticsLog", "rememberSaveable"))
            assertFalse(term, term in host)
        val call = screen.substringAfter("val sceneCare = rememberSceneCare(").substringBefore("// A settings change")
        for (term in listOf("replay?.looping", "castManager.state", "canObserveLocalBuffering", "withCurrentSubtitleOwnerState",
            "sourceSwitchCoordinator", "pip.isInPip", "::seekLocalTo")) assertTrue(term, term in call)
        assertTrue("retainSceneCare(" in root.resolve("profile/ProfileStore.kt").readText())
    }

    @Test fun onlyAnAuthenticatedUnrestrictedVisitReadsOrSavesPersonalSettings() {
        val host = root.resolve("player/SceneCareHost.kt").readText()
        for (term in listOf("isUnrestrictedAdult(", "preparedPlaybackChanges", "isPickerRosterCurrent(",
            "RecommendationOwner.capture(", "pickerFileRecoveryPaused", "sourceGenerationMatches(", "retainSceneBinding("))
            assertTrue(term, term in host)
    }

    @Test fun lifecyclePauseReleasesEffectsAndAnEarlyIntroPromptIsRespected() {
        val host = root.resolve("player/SceneCareHost.kt").readText()
        assertTrue("Lifecycle.Event.ON_PAUSE" in host && "guard.suspendActions()" in host)
        val call = screen.substringAfter("val sceneCare = rememberSceneCare(").substringBefore("// A settings change")
        assertTrue("introPrompts.presentedAt(" in call)
    }

    @Test fun clearingLocalPlansRequiresConfirmedSignOutAndIsIndependentOfTvSupport() {
        val hook = root.resolve("VortXApplication.kt").readText().substringAfter("watchPartyHosts.follow(current)")
            .substringBefore("val watchNextAccount")
        assertTrue("SessionOwnerSnapshot.SignedOutLocal" in hook && "sessionOwnerSnapshot() == current" in hook)
        assertTrue("captureLocalLibraryMutationAdmission()" in hook && "clearSceneCare(" in hook)
    }

    @Test fun aMuteRequestNeedsPositivePlayerReadbackBeforeItCanBeClaimed() {
        val full = mpv.resolve("MpvPlayer.kt").readText()
            .substringAfter("override fun sceneMute(").substringAfter("start = {").substringBefore("restore = {")
        val media = root.resolve("player/ExoPlayerEngine.kt").readText()
            .substringAfter("override fun sceneMute(").substringAfter("start = {").substringBefore("restore = {")
        assertTrue(full.substringAfter("mpv.setPropertyString(PROP_MUTE,").contains("mpv.getPropertyBoolean(PROP_MUTE) == true"))
        assertTrue(media.substringAfter("player.volume = 0f").contains("player.volume == 0f"))
    }

    @Test fun bothRenderersApplyMaskAtPresentationOnlyAndRetireOnReplacement() {
        val exo = root.resolve("player/ExoPlayerEngine.kt").readText()
        val full = mpv.resolve("MpvPlayer.kt").readText()
        assertTrue("maskSceneCues(" in exo && "maskSceneCues(" in mpv.resolve("MpvDownloadCaptionOverlay.kt").readText())
        for (source in listOf(exo, full)) {
            assertTrue("sceneSound.release()" in source.substringAfter("override fun load("))
            assertTrue("override fun sceneMute(" in source && "override fun sceneWords(" in source)
        }
    }
}
