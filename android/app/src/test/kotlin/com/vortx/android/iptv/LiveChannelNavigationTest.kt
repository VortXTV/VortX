package com.vortx.android.iptv

import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import java.io.File
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LiveChannelNavigationTest {
    private val a = MetaItem("a", MediaType.CHANNEL, "Alpha")
    private val b = MetaItem("b", MediaType.TV, "Bravo")
    private val c = MetaItem("c", MediaType.TV, "Charlie")
    private val playing = Playable("https://example.invalid", "Bravo", watchPartyVideoId = b.id, isLive = true)
    private fun row(vararg items: MetaItem, base: String = "one") =
        Catalog("https://example.invalid/$base/manifest.json|tv|list", "Live", items.toList(), type = "tv")

    @Test fun stepsFollowGuideOrderAndNeverWrapOrTurnIntoVod() {
        val rows = listOf(row(a, b, b), row(c))
        assertEquals(listOf(false to a, true to c), liveNeighbours(rows, b))
        assertEquals(listOf(true to b), liveNeighbours(rows, a))
        assertEquals(listOf(false to b), liveNeighbours(rows, c))
        assertTrue(liveNeighbours(listOf(row(a, c)), b).isEmpty())
        val movie = a.copy(type = MediaType.MOVIE)
        assertEquals(listOf(true to c), liveNeighbours(listOf(row(movie, b, c)), b))
        assertTrue(liveNeighbours(listOf(row(movie, b)), movie).isEmpty())
        assertTrue(liveNeighbours(listOf(row(a, b).copy(type = "series")), b).isEmpty())
        assertTrue(liveNeighbours(listOf(row(a, b), row(b, base = "two")), b).isEmpty())
        assertEquals(listOf(false to a), liveNeighbours(listOf(row(a, b, c), row(c, base = "two")), b))
    }

    @Test fun separatorAmbiguityAndIneligibleAliasesCannotSupplyAStation() {
        val first = row(a, b, base = "path|one")
        val second = row(a, b, base = "path|two")
        assertTrue(liveNeighbours(listOf(first, second), b).isEmpty())
        assertNull(LiveGuidePolicy.metaUrl(LiveGuidePolicy.channels(listOf(first)).first()))
        for (id in listOf("|tv|id", "https://example.invalid/manifest.json||id",
            "https://example.invalid/manifest.json|series|id", "https://example.invalid/manifest.json|tv|")) {
            assertTrue(liveNeighbours(listOf(row(a, b).copy(id = id)), b).isEmpty())
        }
        val event = Catalog("https://two.invalid/manifest.json|event|id", "Specials", listOf(b), type = "event")
        assertTrue(liveNeighbours(listOf(row(a, b), event), b).isEmpty())
        assertTrue(liveNeighbours(listOf(row(a, b), row(b.copy(name = ""), base = "other")), b).isEmpty())
    }

    @Test fun onlyTheExactMountedChannelCanOfferAStep() {
        assertTrue(playing.isGuideChannel(b))
        assertFalse(playing.isGuideChannel(c))
        assertFalse(playing.isGuideChannel(b.copy(type = MediaType.MOVIE)))
        assertFalse(playing.copy(isLive = false).isGuideChannel(b))
        assertFalse(playing.copy(isTrailer = true).isGuideChannel(b))
        assertFalse(playing.copy(watchPartyVideoId = "recording").isGuideChannel(b))
        assertFalse(playing.copy(playbackLease = AutoCloseable {}).isGuideChannel(b))
    }

    @Test fun guidePreviewUsesOnlyAttributedAndUnambiguousCurrentAndNextSlots() {
        val station = LiveGuideChannel("a", "channel", "Alpha", null, "one")
        fun show(title: String, start: Long) =
            LiveGuideProgramme(title, title, start, start + 10, null, stationKey = station.stationKey)
        val current = show("On air", 10)
        val next = show("Next", 20)
        val later = show("Later", 30)
        val shows = listOf(current, next, later)
        assertEquals(current to next, LiveGuidePolicy.preview(station, shows, 19))
        assertEquals(next to later, LiveGuidePolicy.preview(station, shows, 20))
        assertEquals(null to current, LiveGuidePolicy.preview(station, shows, 9))
        assertEquals(later to null, LiveGuidePolicy.preview(station, shows, 39))
        assertEquals(null to null, LiveGuidePolicy.preview(station, shows, 40))
        assertEquals(null to null, LiveGuidePolicy.preview(station.copy(addonBase = "two"), shows, 11))
        assertNull(LiveGuidePolicy.preview(station, shows + current.copy(title = "Collision"), 11).first)
        assertNull(LiveGuidePolicy.preview(station, shows + next.copy(title = "Collision"), 11).second)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun changingLineupOwnerOrFinalPolicyRevokesAnAlreadyOpenChoice() = runTest {
        val publisher = ContinueWatchingOwner("viewer", "slot", "person", true, 1)
        val update = HomeUpdate(listOf(row(a, b, c)), profileId = "viewer", owner = publisher)
        val updates = MutableStateFlow(update)
        var viewer = publisher
        var allowed = true
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = viewer
            override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner): Result<List<Catalog>> =
                Result.success(if (allowed && viewer == expectedOwner) rows else emptyList())
        }
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val visit = requireNotNull(vm.channelVisit(b, 7))
        assertTrue(vm.admitsChannel(visit, c))
        assertFalse(vm.admitsChannel(visit, c.copy(name = "Unlisted")))
        allowed = false
        assertFalse(vm.admitsChannel(visit, c))
        allowed = true
        viewer = publisher.copy(revision = 2)
        assertFalse(visit.current())
        assertNull(vm.channelVisit(b, 7))
        viewer = publisher
        updates.value = update.copy(rows = listOf(row(a, b)), sequence = 1)
        runCurrent()
        assertFalse(vm.admitsChannel(visit, c))
        assertNull(vm.channelVisit(c, 7))
        updates.value = update.copy(sequence = 2)
        runCurrent()
        assertFalse(visit.current())
        assertTrue(requireNotNull(vm.channelVisit(b, 8)).current())
    }

    @Test fun phoneAndTvRequireExplicitPlayerAndGuideActions() {
        fun source(path: String) = listOf("", "app/", "android/app/").map {
            File(it + "src/main/kotlin/com/vortx/android/" + path + ".kt")
        }.first(File::isFile).readText()
        for (shell in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val code = source(shell)
            assertTrue(shell, "liveChannels = playerChannelSteps(" in code)
            assertTrue(shell, "ownsReplacement() && !retryingSource && !manualSourcePick" in code)
            assertTrue(shell, "liveVisit = vm.channelVisit(" in code)
        }
        for (guide in listOf("ui/screens/LiveGuideScreen", "ui/tv/TvLiveGuideScreen")) {
            assertTrue(guide, "LiveGuidePolicy.preview(channel" in source(guide))
        }
        assertTrue("channel.open(::exitPlayer)" in source("player/PlayerScreen"))
        assertTrue("openSheet == ControlSheet.MORE &&" in source("player/PlayerChrome"))
    }
}
