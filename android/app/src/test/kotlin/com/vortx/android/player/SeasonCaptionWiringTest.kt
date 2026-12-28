package com.vortx.android.player

import java.io.File
import org.junit.Assert.*
import org.junit.Test

/** Exercise the player joins checked outside the platform-neutral review and offline store tests. */
class SeasonCaptionWiringTest {
    private val root = File("src/main/kotlin/com/vortx/android")
    private val player = root.resolve("player/PlayerScreen.kt").readText()
    private val host get() = root.resolve("player/SeasonCaptionControls.kt").readText()

    @Test fun sharedPlayerRestoresAChoiceWithoutOverridingOffOrOtherTracks() {
        assertTrue(player.contains("seasonCaptions = rememberSeasonCaptions("))
        assertTrue(player.contains("selectOwnSubtitleFile(file, permitsUse)"))
        val chrome = root.resolve("player/PlayerChrome.kt").readText()
        assertTrue(chrome.contains("seasonCaptions?.let"))
        assertTrue(chrome.contains("season_caption_use"))
        assertTrue(host.contains("viewer.retainedBy(TrackViewer.current(app))"))
        assertTrue(host.contains("engine.isSubtitleSelectionCurrent("))
        assertTrue(host.contains("engine.isSubtitlePreparationCurrent("))
        for (call in listOf("recordOff(", "recordOn(", "SubtitlePoolClient", "selectAddonSubtitle(", "beginSubtitleSelection(")) {
            assertFalse(call, host.contains(call))
        }
    }

    @Test fun retirementDoesNotDependOnTheRequestInvalidatedByAChangedSubtitleDelay() {
        assertFalse(host.contains("current(old.request)"))
        assertTrue(player.contains("retireSeasonCaption("))
        assertTrue(player.contains("isSeasonCaptionKey(engine.mountedSubtitleKey(id))"))
        assertTrue(player.contains("isSeasonCaptionKey(key) && file?.permitsUse?.invoke() != true"))
        assertTrue(player.contains("isSeasonCaptionKey(subtitleTimingHost.ui.value.activeKey)"))
        assertTrue(player.contains("isSeasonCaptionKey(failedKey)"))
    }

    @Test fun pickerOnlyOpensLocalContentAndProfileRemovalDropsCopies() {
        assertTrue(host.contains("ActivityResultContracts.OpenMultipleDocuments()"))
        assertTrue(host.contains("Intent.EXTRA_LOCAL_ONLY, true"))
        assertTrue(host.contains("Intent.FLAG_ACTIVITY_NO_USER_ACTION"))
        val guard = host.indexOf("SeasonCaptionBudget.local(uri.scheme, uri.authority, uri.pathSegments)")
        assertTrue(guard in 0 until host.indexOf("query(uri,"))
        assertTrue(guard in 0 until host.indexOf("openInputStream(uri)"))
        assertTrue(host.contains("requireDocumentPicker(context)"))
        assertTrue(host.contains("app.noBackupFilesDir"))
        assertFalse(host.contains("takePersistableUriPermission"))
        assertFalse(host.contains("getSharedPreferences"))
        val profiles = root.resolve("profile/ProfileStore.kt").readText()
        val retirement = profiles.substringAfter("private fun retainPlayerPreferences(")
            .substringBefore("private fun applyPreparedNativeProjection(")
        assertTrue("SeasonCaptionStore.removeViewer(" in retirement)
        assertTrue("retiredPlayerProfiles(profiles, next)" in retirement)
        assertTrue("projection.adultOwner == null && projection.profiles == profiles" in profiles)
        assertTrue("publishPickerRoster(effects.account, value)" in profiles)
        assertTrue("publishPickerRoster(providerGuard?.owner, acknowledged)" in profiles)
        for (roster in listOf("value.profiles", "acknowledged.profiles", "pruned", "remote", "merged", "retained"))
            assertTrue(roster, profiles.lineSequence().any { "retireViewerPreferences(" in it && ", $roster)" in it })
        assertTrue("applyNativeProjection(checkNotNull(nativeGateway).remove(profile.id))" in profiles)
        assertTrue("authority.slot" in host && "authority.current()" in host)
        assertTrue("visit.permitsCommit(currentVisit" in host && "owner = visit" in host)
    }
}
