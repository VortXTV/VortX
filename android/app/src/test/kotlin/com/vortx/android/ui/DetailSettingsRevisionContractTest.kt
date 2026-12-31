package com.vortx.android.ui

import java.io.File
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SourcePinStore
import com.vortx.android.sources.SourceSettingsRevision
import org.junit.Assert.assertTrue
import org.junit.Test

class DetailSettingsRevisionContractTest {
    @Test
    fun `a server appearing during movie metadata cannot restart an admitted provider batch`() {
        val detail = source("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val handoff = detail.substringAfter("movieOpening.collect(META_WATCHDOG_MS, preview)", "")
            .substringBefore("if (!accepted", "")
        val admitted = handoff.indexOf("if (!current()) return@collect")
        val reuse = handoff.indexOf("loadSources(null, token, false, null, updates)")
        assertTrue(admitted >= 0 && reuse > admitted)
        assertTrue(handoff.indexOf("loadSources(") == reuse && handoff.lastIndexOf("loadSources(") == reuse)
        val lookup = detail.substringAfter("val updates = openingUpdates ?:")
            .substringBefore("updates.collect")
        assertTrue(lookup.contains("MediaServerRepository.hasServers"))
        assertTrue(lookup.contains("repo.mediaServerStreams("))
    }

    @Test
    fun `phone tv and nested details are keyed by credential and source revisions`() {
        val phone = source("src/main/kotlin/com/vortx/android/ui/VortXApp.kt")
        val tv = source("src/main/kotlin/com/vortx/android/ui/tv/TvApp.kt")
        val detail = source("src/main/kotlin/com/vortx/android/ui/screens/DetailScreen.kt")

        assertTrue(phone.contains("DebridKeys.credentialRevision.collectAsStateWithLifecycle()"))
        assertTrue(phone.contains("SourceSettingsRevision.observe(appContext).collectAsStateWithLifecycle()"))
        assertTrue(phone.contains("rememberReplacingViewModelStoreOwner"))
        assertTrue(phone.contains("viewModelStoreOwner = detailVmOwner"))
        assertTrue(tv.contains("rememberReplacingViewModelStoreOwner"))
        assertTrue(tv.contains("viewModelStoreOwner = detailVmOwner"))
        assertTrue(detail.contains("rememberReplacingViewModelStoreOwner"))
        assertTrue(detail.contains("viewModelStoreOwner = nestedVmOwner"))

        val boundedOwner = source("src/main/kotlin/com/vortx/android/ui/viewmodel/ReplacingViewModelStoreOwner.kt")
        assertTrue(boundedOwner.contains("remember(generation, viewer)"))
        for (shell in listOf(phone, tv)) {
            assertTrue(shell.contains("preparedPlaybackChanges?.collectAsStateWithLifecycle()"))
            assertTrue(shell.contains("latestSourceRevision, playing?.isTrailer == false, detailGeneration, detailViewer"))
            assertTrue(shell.contains("viewer = detailViewer,"))
        }
        assertTrue(boundedOwner.contains("override fun onForgotten() = clear()"))
        assertTrue(boundedOwner.contains("override fun onAbandoned() = clear()"))

        val revisions = source("src/main/kotlin/com/vortx/android/sources/SourceSettingsRevision.kt")
        assertTrue(revisions.contains("affectsSourceResults(key)"))
        assertTrue(revisions.contains("TrackPreferencesStore.KEY_AUDIO"))
    }

    @Test
    fun `profile safety and per-profile pin mutations invalidate source results`() {
        assertTrue(SourceSettingsRevision.affectsSourceResults(ProfileStore.ACTIVE_PROFILE_KEY))
        assertTrue(SourceSettingsRevision.affectsSourceResults(ProfileStore.ACTIVE_DISABLED_ADDONS_KEY))
        assertTrue(SourceSettingsRevision.affectsSourceResults(ProfileStore.ACTIVE_KIDS_KEY))
        assertTrue(SourceSettingsRevision.affectsSourceResults(SourcePinStore.preferenceKey("profile-a")))

        val detail = source("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        assertTrue(detail.contains("SourcePinStore(app) {"))
        assertTrue(detail.contains("ProfileStore.sharedOrNull()?.takeIf { it.preparedPlaybackAccess != null }?.activeProfileId"))
        assertTrue(detail.contains("sourcePins.reload()"))
        assertTrue(detail.contains("sourcePins.ensureLoaded()"))
        assertTrue(detail.contains("visiblePlayerGroups().singleOrNull { group -> group.streams.any { it === source } }"))
    }

    @Test
    fun `ambiguous rows still offer removal and download without unusable pin actions`() {
        for ((file, group) in listOf("screens/DetailScreen" to "group", "tv/TvSourceList" to "entry")) {
            val view = source("src/main/kotlin/com/vortx/android/ui/$file.kt")
            assertTrue(file, view.contains("canPin = $group.pinOrigin != null"))
            val actions = view.substringAfter("if (canPin) {").substringBefore("if (pin.hasEntry)")
            assertTrue(file, actions.contains("onPin(source, SourcePinScope.ENTRY)"))
            assertTrue(file, actions.contains("onPin(source, SourcePinScope.GLOBAL)"))
            assertTrue(file, view.substringBefore("if (canPin) {").contains("onDownload(source)"))
            assertTrue(file, view.substringAfter("if (pin.hasEntry)").contains("onUnpin(SourcePinScope.GLOBAL)"))
        }
    }

    @Test
    fun `cache evidence is bound to credential revision`() {
        val detail = source("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")

        assertTrue(detail.contains("val credentialRevision: Long"))
        assertTrue(detail.contains("it.credentialRevision == credentialRevision"))
        assertTrue(detail.contains("debridKeys.currentCredentialRevision() != credentialRevision"))
    }

    @Test
    fun `detail source index and torbox share canonical episode identity`() {
        val detail = source("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")
        val sourceIndex = source("src/main/kotlin/com/vortx/android/singularity/SourceIndexClient.kt")
        val torbox = source("src/main/kotlin/com/vortx/android/torbox/TorBoxSearchSource.kt")

        assertTrue(detail.contains("CanonicalContentIdentity.imdb(imdb, season, episodeNum)"))
        assertTrue(detail.contains("val season = if (type == MediaType.SERIES) ep?.season else null"))
        assertTrue(sourceIndex.contains("return CanonicalContentIdentity.imdb(imdbId, season, episode)"))
        assertTrue(torbox.contains("CanonicalContentIdentity.imdb(imdbId, season, episode)"))
    }

    private fun source(relative: String): String {
        val candidates = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relative from ${File(".").absolutePath}")
    }
}
