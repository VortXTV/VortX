package com.vortx.android.stats

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class LiveViewingWiringTest {
    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()

    @Test fun liveIsReachableFromAnEmptyHistoryOnBothShells() {
        val stats = source("stats/WatchStatsScreen")
        assertTrue(stats.contains("StatsPage.LIVE"))
        assertFalse(stats.contains("if (!stats.hasData && calendar.records.isEmpty())"))
        assertTrue(source("ui/VortXApp").contains("WatchStatsScreen("))
        assertTrue(source("ui/tv/TvSettingsScreen").contains("WatchStatsScreen("))
    }

    @Test fun aLivePageNeverMountsAnActiveGuideOrLoadsContent() {
        val page = source("stats/LiveViewingScreen")
        assertTrue(page.contains("rememberLiveBoard("))
        assertTrue(page.contains("guideStationText("))
        assertTrue(page.contains("hideLive"))
        assertFalse(page.contains("viewModel<LiveViewModel>"))
        for (word in listOf("homeUpdates(", "ensureLiveCatalogsLoaded(", "recordOpened(", "loadHome(", "fetch(")) {
            assertFalse(word, page.contains(word))
        }
    }

    @Test fun trackingRequiresOptInAndAnActiveLocalPlayerAndCannotWriteOnDemandHistory() {
        val host = source("player/LiveViewingEffect")
        for (word in listOf("Lifecycle.State.RESUMED", "elapsedRealtime()", "isWindowFocused",
                "privateSession", "rememberWatchStatsViewer()", "engine.state", "LiveViewingClock(")) {
            assertTrue(word, host.contains(word))
        }
        for (word in listOf("ContinueWatchingDismissal", "PlaybackProgressCache", "PlaybackScrobbler",
                "recordOpened(", "WatchRecord(", "reportProgress(", "markWatched(")) {
            assertFalse(word, host.contains(word))
        }
    }

    @Test fun touchShellDoesNotOpenAVideoHistorySessionForALiveChannel() {
        val begin = source("ui/VortXApp").substringAfter("val beginHistory =").substringBefore("if (beginHistory)")
        assertTrue("!historyPlayable.isLive" in begin)
    }

    @Test fun aFailedOnDemandHistoryReadDoesNotBlockLiveTimeErasure() {
        val failed = source("stats/WatchStatsScreen").substringAfter("if (state.error != null").substringBefore("else if (calendar == null")
        assertTrue("original.current()" in failed)
        assertTrue("LiveViewingScreen(" in failed)
    }

    @Test fun aReplacedGuideInvalidatesAnAlreadyDisplayedListAndAPlayerMustBeLocal() {
        val page = source("stats/LiveViewingScreen")
        assertTrue("LiveViewingDirectory.guides.collectAsStateWithLifecycle()" in page)
        assertTrue("LiveViewingDirectory.existing(repository) === vm" in page)
        val screen = source("player/PlayerScreen")
        for (guard in listOf("!pip.isInPip", "!castManager.state.value.isConnected",
            "canObserveLocalBuffering(partySession?.state?.value?.phase", "currentPlayable.providerIsCurrent()")) {
            assertTrue(guard, guard in screen)
        }
        val connection = source("player/LiveHudControls")
        assertTrue("rememberLiveHud(" in screen && "LiveViewingEffect(" in connection)
        assertTrue("hud.current()" in connection && "route.canRemember" in connection)
        assertTrue("viewing::retained" in connection)
        assertTrue("current() &&" in page && "board.locks" in page)
    }
}
