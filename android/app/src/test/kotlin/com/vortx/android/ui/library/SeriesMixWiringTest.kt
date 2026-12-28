package com.vortx.android.ui.library

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SeriesMixWiringTest {
    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun rosterIdMatchesTheScopedNativeAccountAndUsesTheSameKeyAsDeletion() {
        val ui = source("ui/library/SeriesMixDialog")
        assertTrue("seriesMixAccount(owner.principal, roster.account.id)" in ui)
        assertTrue("live.account == roster.account" in ui)
        assertTrue("!profiles.isUnrestrictedAdult(roster)" in ui)
        assertTrue("profiles.isUnrestrictedAdult(live)" in ui)
        assertTrue("seriesMixFile(app.noBackupFilesDir, accountId, owner.profileId)" in ui)
        assertTrue("forgetSeriesMixes(appContext.noBackupFilesDir, beforeAccount.id, deleted.id)" in source("profile/ProfileStore"))
    }

    @Test fun replacingARosterAlsoRetiresRemovedAndReboundMixes() {
        val retire = source("profile/ProfileStore").substringAfter("private fun retireViewerPreferences(")
            .substringBefore("private fun applyPreparedNativeProjection(")
        assertTrue("account != acknowledgedNativeAccount" in retire)
        val loop = retire.substringAfter("retiredAdvisoryProfiles(profiles, next).forEach { id ->", "")
        assertTrue("forgetSeriesMixes(appContext.noBackupFilesDir, account.id, id)" in loop)
    }

    @Test fun bothLibrarySurfacesKeepThePickerAndOfferMixes() {
        for (path in listOf("ui/screens/OtherScreens", "ui/tv/TvLibraryScreen")) {
            val code = source(path)
            assertTrue(path, "SeriesMixButton(" in code && "RandomLibraryPickHeader(" in code)
            assertTrue(path, "onMixPlay" in code)
        }
        assertTrue("onMixPlay = onMixPlay" in source("ui/tv/TvShell"))
    }

    @Test fun onlyTheExactAcceptedEpisodeAdvancesTheMixThroughNormalDetailPlayback() {
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val code = source(path)
            assertTrue(path, "onMixPlay =" in code && "mixLaunch" in code)
            assertTrue(path, "acceptsMixEpisode(" in code && "acceptPlayerMount(" in code)
            assertTrue(path, "mixLaunch?.mounted(" in code)
        }
    }

    @Test fun currentViewerAndSavedSeriesAreRecheckedOnTheActualProviderRead() {
        val ui = source("ui/library/SeriesMixDialog")
        assertTrue("mixOwner = owner" in ui && "preparedPlaybackAccess === original" in ui)
        val meta = source("engine/NativeCatalogRepository").substringAfter("suspend fun liveMeta(")
            .substringBefore("session.loadProviders(")
        assertTrue("owner(read.owner) == mixOwner" in meta && "savedItems(read)" in meta)
        assertTrue("forgetSeriesMixes(" in source("profile/ProfileStore"))
    }

    @Test fun confirmedSyncedDeletionsForgetMixesOnlyForTheSameAccountAndDeletedProfile() {
        val prune = source("profile/ProfileStore").substringAfter("private fun pruneTombstonedProfiles()")
            .substringBefore("fun applyLocalTombstones()")
        assertTrue("forgetSeriesMixes(" in prune && "beforeAccount == acknowledgedNativeAccount" in prune)
        assertTrue("beforeProfiles - pruned" in prune && "!it.isOwner" in prune)
    }

    @Test fun onlyMixReadsGateRawMetadataBeforeProjection() {
        val meta = source("engine/NativeCatalogRepository").substringAfter("suspend fun liveMeta(")
            .substringAfter("val page = update.pages").substringBefore("val allowed = policyPage(")
        assertTrue("mixOwner != null" in meta && "seriesMixMetadata" in meta)
    }

    @Test fun freshMixDetailRechecksTheViewerAndExactEpisodeBeforeAnyRecoveryOrSources() {
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) assertTrue(path, "seriesMix = " in source(path))
        assertTrue("args.seriesMix" in source("ui/viewmodel/ViewModelFactory"))
        val meta = source("ui/viewmodel/DetailViewModel").substringAfter("private suspend fun loadMetaWithRecovery(")
            .substringBefore("if (metaId.startsWith(")
        assertTrue("liveStation != null || seriesMix != null" in meta)
        val route = source("ui/viewmodel/DetailViewModel").substringAfter("private suspend fun routeMeta()")
            .substringBefore("ordinarySeriesOpening()")
        assertTrue("mixOwner = " in route && "acceptsMixEpisode(" in route)
        assertTrue("inventory.confirms(" in source("ui/library/SeriesMixDialog"))
    }

    @Test fun theEditorUsesLocalSavedRowsAndNoSourcesOrNewQueueOnPreview() {
        val code = source("ui/library/SeriesMixDialog")
        assertTrue("savedSeriesForMix(" in code && "noBackupFilesDir" in code)
        assertTrue("captureProviderGesture()" in code && "playbackQueue.add(" in code)
        assertTrue("TvAmbientBlocker()" in code && "TvFilterChip(" in code)
        assertFalse("streamUpdates(" in code || "resolvePlayback" in code || "rememberSaveable" in code)
        val projection = source("engine/NativeCatalogRepository")
            .substringAfter("fun savedSeriesForMix(").substringBefore("internal fun savedPosterUpdates")
        assertTrue("savedItems(" in projection && "visibleLocal(" in projection && "expected" in projection)
        assertFalse("NativePreviouslyWatched" in projection)
    }
}
