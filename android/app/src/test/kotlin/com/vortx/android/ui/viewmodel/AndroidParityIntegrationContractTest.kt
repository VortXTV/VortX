package com.vortx.android.ui.viewmodel

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidParityIntegrationContractTest {
    @Test
    fun `approved home and history features remain connected across the integration conflicts`() {
        val sources = IntegrationSources(
            media = readProjectFile("src/main/kotlin/com/vortx/android/model/Media.kt"),
            homeViewModel = readProjectFile("src/main/kotlin/com/vortx/android/ui/viewmodel/CatalogViewModels.kt"),
            phoneHome = readProjectFile("src/main/kotlin/com/vortx/android/ui/screens/HomeScreen.kt"),
            tvHome = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvHomeScreen.kt"),
            tvComponents = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvComponents.kt"),
            phoneApp = readProjectFile("src/main/kotlin/com/vortx/android/ui/VortXApp.kt"),
            tvApp = readProjectFile("src/main/kotlin/com/vortx/android/ui/tv/TvApp.kt"),
        )

        assertTrue(integrationContractIsComplete(sources))
        requirements.forEach { requirement ->
            val mutated = sources.mutate(requirement.source) { source ->
                source.replace(requirement.marker, "REMOVED_INTEGRATION_REQUIREMENT")
            }
            assertFalse(
                "contract must reject removal of ${requirement.marker}",
                integrationContractIsComplete(mutated),
            )
        }
    }

    @Test
    fun historyCachesForwardTheCapturedProgressPairToTheSessionHandle() {
        val timeline = readProjectFile("src/main/kotlin/com/vortx/android/player/PlayerProgressTimeline.kt")
        val cache = timeline.substringAfter("internal class PlaybackProgressCache(", "").substringBefore("\n}", "")
        // Resume-only snapshots suppress watch credit, keeping their real position.
        val duration = if (timeline.contains("val resumeOnly: Boolean")) {
            assertTrue(timeline.contains("val historyDurationMs: Long get() = if (resumeOnly) 0L else durationMs"))
            "historyDurationMs"
        } else {
            "durationMs"
        }
        assertTrue(cache.contains("snapshot = point"))
        assertTrue(cache.contains("sessions.report(handle, point.positionMs, point.$duration)"))
    }

    private fun integrationContractIsComplete(sources: IntegrationSources): Boolean =
        requirements.all { requirement -> sources[requirement.source].contains(requirement.marker) }

    private fun readProjectFile(relativePath: String): String {
        val candidates = listOf(File(relativePath), File("app/$relativePath"), File("android/app/$relativePath"))
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate $relativePath from ${File(".").absolutePath}")
    }

    private data class Requirement(val source: Source, val marker: String)

    private enum class Source {
        MEDIA,
        HOME_VIEW_MODEL,
        PHONE_HOME,
        TV_HOME,
        TV_COMPONENTS,
        PHONE_APP,
        TV_APP,
    }

    private data class IntegrationSources(
        val media: String,
        val homeViewModel: String,
        val phoneHome: String,
        val tvHome: String,
        val tvComponents: String,
        val phoneApp: String,
        val tvApp: String,
    ) {
        operator fun get(source: Source): String = when (source) {
            Source.MEDIA -> media
            Source.HOME_VIEW_MODEL -> homeViewModel
            Source.PHONE_HOME -> phoneHome
            Source.TV_HOME -> tvHome
            Source.TV_COMPONENTS -> tvComponents
            Source.PHONE_APP -> phoneApp
            Source.TV_APP -> tvApp
        }

        fun mutate(source: Source, transform: (String) -> String): IntegrationSources = when (source) {
            Source.MEDIA -> copy(media = transform(media))
            Source.HOME_VIEW_MODEL -> copy(homeViewModel = transform(homeViewModel))
            Source.PHONE_HOME -> copy(phoneHome = transform(phoneHome))
            Source.TV_HOME -> copy(tvHome = transform(tvHome))
            Source.TV_COMPONENTS -> copy(tvComponents = transform(tvComponents))
            Source.PHONE_APP -> copy(phoneApp = transform(phoneApp))
            Source.TV_APP -> copy(tvApp = transform(tvApp))
        }
    }

    private companion object {
        val requirements = listOf(
            Requirement(Source.MEDIA, "val caption: String? = null,"),
            Requirement(Source.MEDIA, "val watched: Boolean = false,"),
            Requirement(Source.HOME_VIEW_MODEL, "val reduced = reducer.reduce(update) ?: return@collect"),
            Requirement(Source.HOME_VIEW_MODEL, "clearOwnerPersonalizedRows()"),
            Requirement(Source.HOME_VIEW_MODEL, "baseRows = rows"),
            Requirement(Source.HOME_VIEW_MODEL, "refreshPersonalizedRails()"),
            Requirement(
                Source.HOME_VIEW_MODEL,
                "withoutContinueWatchingItems(rows, pendingContinueWatchingDismissals, owner)",
            ),
            Requirement(Source.HOME_VIEW_MODEL, "suggestionPermit?.takeIf { it == currentSuggestions() }"),
            Requirement(Source.HOME_VIEW_MODEL, "val picks = if (ticket?.top == true) topPicksItems else emptyList()"),
            Requirement(Source.HOME_VIEW_MODEL, "val watched = if (ticket?.watched == true) becauseYouWatchedRail else null"),
            Requirement(Source.HOME_VIEW_MODEL, "repo.admitClientHomeRows(visibleRows, it).getOrNull()"),
            Requirement(Source.HOME_VIEW_MODEL, "homeSelection.applyToAdmitted(ticket, admitted, if (currentInterests) forYouCatalogs else emptyList(),"),
            Requirement(Source.HOME_VIEW_MODEL, "isLive = railPreferences.taste::isLive"),
            Requirement(Source.HOME_VIEW_MODEL, "_state.value = UiState.Success(protected?.generalRows(visible) ?: visible)"),
            Requirement(Source.HOME_VIEW_MODEL, "val topRows = withTopPicksRail(baseRows, picks)"),
            Requirement(Source.HOME_VIEW_MODEL, "val becauseRows = withBecauseYouWatchedRail(topRows, watched)"),
            Requirement(Source.HOME_VIEW_MODEL, "preferences.arrange(enriched, railSurface, preferences.state.value)"),
            Requirement(Source.HOME_VIEW_MODEL, "scope.launch { repo.loadHomeRowNextPage(catalog) }"),
            Requirement(Source.PHONE_HOME, "TOP_PICKS_CATALOG_ID -> \"Based on what you watch\""),
            Requirement(
                Source.PHONE_HOME,
                "onRemoveFromContinueWatching = viewModel::removeFromContinueWatching",
            ),
            Requirement(Source.PHONE_HOME, "{ genres.page(catalog, viewModel::loadNextPage) }"),
            Requirement(Source.TV_HOME, "catalogLayout == HomeCatalogLayout.WALL"),
            Requirement(Source.TV_HOME, "remember(contentOwnerGeneration, catalogLayout)"),
            Requirement(Source.TV_HOME, "LaunchedEffect(contentOwnerGeneration, catalogLayout)"),
            Requirement(Source.TV_HOME, "onRemoveFromContinueWatching = onRemoveFromContinueWatching"),
            Requirement(Source.TV_HOME, "onLoadRowPage = onLoadRowPage"),
            Requirement(Source.TV_HOME, "reconcileTvHomeFocus(focusState, visibleCatalogs)"),
            Requirement(Source.TV_HOME, "if (it.isFocused) onLayoutFocused()"),
            Requirement(Source.TV_HOME, "onLayoutFocused = { hasReceivedFocus = true }"),
            Requirement(Source.TV_COMPONENTS, "if (item.watched || homeCatalog != null && watch?.board?.dimmed(releaseDay?.source(item) ?: homeCatalog, item) == true)"),
            Requirement(Source.PHONE_APP, "playbackSessions.newHandle()"),
            Requirement(Source.PHONE_APP, "PlaybackProgressCache(playbackSessions, playbackSession)"),
            Requirement(Source.PHONE_APP, "playbackSessions.begin(playbackSession, historyPlayable.playbackContext, historyOwnerToken)"),
            Requirement(Source.PHONE_APP, "onProgress = { point ->\n                        lastProgress.report(point)"),
            Requirement(Source.TV_APP, "val historyOwnerToken = remember(historyIdentity) { repo.continueWatchingOwner() }"),
            Requirement(Source.TV_APP, "TvPlaybackHistorySession(historyIdentity, playbackSessions, historyOwnerToken)"),
            Requirement(
                Source.TV_APP,
                "private val handle = if (historyIdentity.playable.isTrailer) null else playbackSessions.newHandle()",
            ),
            Requirement(Source.TV_APP, "playbackSessions.begin(activeHandle, boundContext, ownerToken)"),
            Requirement(Source.TV_APP, "PlaybackProgressCache(playbackSessions, it)"),
            Requirement(Source.TV_APP, "onProgress = { point ->\n                    playbackHistory.report(point)"),
            Requirement(Source.TV_APP, "progress?.report(point)"),
        )
    }
}
