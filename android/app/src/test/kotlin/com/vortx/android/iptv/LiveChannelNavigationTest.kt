package com.vortx.android.iptv

import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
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
        val owner = ContinueWatchingOwner("viewer", "slot", "person", true, 1)
        assertTrue(playing.isGuideChannel(b, owner))
        assertFalse(playing.isGuideChannel(c, owner))
        assertFalse(playing.isGuideChannel(b.copy(type = MediaType.MOVIE), owner))
        assertFalse(playing.copy(isLive = false).isGuideChannel(b, owner))
        assertFalse(playing.copy(isTrailer = true).isGuideChannel(b, owner))
        assertFalse(playing.copy(watchPartyVideoId = "recording").isGuideChannel(b, owner))
        assertFalse(playing.copy(playbackLease = AutoCloseable {}).isGuideChannel(b, owner))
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
        val shared = listOf(row(b, base = "one"), row(b, base = "two"))
        updates.value = update.copy(rows = shared, sequence = 3)
        runCurrent()
        assertNull("an unqualified route cannot select the first provider", vm.channelVisit(b, 9))
        val stations = LiveGuidePolicy.channels(shared)
        val selected = requireNotNull(vm.channelVisit(b, 9, stations.last().key))
        assertTrue(vm.admitsChannel(selected, b))
        assertNull(selected.selectionFor(10, b))
        assertNull(selected.selectionFor(9, a))
        assertNull(vm.channelVisit(b, 9, a.id))
        val route = requireNotNull(selected.selectionFor(9, b))
        val both = stations.map { it.addonBase }
        fun admitted(enabled: List<String>) = route.providers(enabled, viewer, b.type, b.id) { it }
        assertEquals(listOf(both.last()), admitted(both))
        assertEquals(listOf(both.last()), admitted(both.reversed()))
        assertTrue(admitted(both.take(1)).isEmpty())
        assertTrue(admitted(both + both.last()).isEmpty())
        viewer = publisher.copy(revision = 2)
        assertTrue(admitted(both).isEmpty())
        viewer = publisher
        updates.value = update.copy(sequence = 4)
        runCurrent()
        assertTrue("an old selection cannot become a shared search", admitted(both).isEmpty())
        val unique = requireNotNull(vm.channelVisit(b, 10))
        assertEquals(both, unique.station.providers(both, viewer, b.type, b.id) { it })
        val movie = a.copy(type = MediaType.MOVIE)
        updates.value = update.copy(rows = listOf(row(movie)), sequence = 5)
        runCurrent()
        val ordinary = requireNotNull(vm.channelVisit(movie, 11))
        assertNull("an on-demand card keeps normal episode resolution", ordinary.selectionFor(11, movie))
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun aNewViewerCannotNumberThePreviousBoardEvenWhenTheRowsAreIdentical() = runTest {
        val first = ContinueWatchingOwner("viewer", "slot", "person", true, 1)
        var current = first
        val update = HomeUpdate(listOf(row(a, b)), profileId = first.profileId, owner = first)
        val updates = MutableStateFlow(update)
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = current
        }
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val original = vm.state.value
        val publisher = vm.boardOwner.value
        assertTrue(vm.isCurrentBoard(original, publisher, "viewer"))
        assertFalse("preferences switched ahead of the repository", vm.isCurrentBoard(original, publisher, "other"))
        current = first.copy(principal = "replacement", revision = 2)
        assertFalse("the owner profile ID can be reused", vm.isCurrentBoard(original, publisher, "viewer"))
        current = current.copy(profileId = "other")
        assertFalse(vm.isCurrentBoard(original, publisher, "other"))
        updates.value = update.copy(generation = 2, owner = current, profileId = current.profileId)
        runCurrent()
        val replacement = vm.boardOwner.value
        assertFalse("an old callback stays retired", vm.isCurrentBoard(original, publisher, "viewer"))
        assertTrue("equal channel lists must still hand over to the new owner",
            vm.isCurrentBoard(vm.state.value, replacement, "other"))
        val prior = vm.state.value
        updates.value = updates.value.copy(rows = listOf(row(c)), sequence = 1)
        runCurrent()
        assertFalse("an old lineup cannot number a replacement", vm.isCurrentBoard(prior, replacement, "other"))
        assertTrue(vm.isCurrentBoard(vm.state.value, replacement, "other"))
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun recentsRequireCurrentOutputForTheExactStationAndViewer() = runTest {
        val owner = ContinueWatchingOwner("viewer", "slot", "account.alpha", true, 1)
        val update = HomeUpdate(listOf(row(b)), profileId = owner.profileId, owner = owner)
        val updates = MutableStateFlow(update)
        var viewer = owner
        var permitted = true
        var mounted = true
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = viewer
            override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner) =
                Result.success(if (permitted && viewer == expectedOwner) rows else emptyList())
        }
        val storage = object : LiveTVStorage {
            val fields = mutableMapOf<String, String>()
            override fun read(key: String) = fields[key]
            override fun write(key: String, value: String?) {
                if (value == null) fields.remove(key) else fields[key] = value
            }
            override fun clear() = fields.clear()
        }
        fun memory() = LiveTVPreferences(storage, owner.profileId, 100, owner = { "alpha" })
        val prefs = memory()
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        fun route(key: String? = null) = LivePlayerChannels(
            requireNotNull(vm.channelVisit(b, 4, key)), emptyList(), prefs, prefs.state.value,
        ) { mounted }
        val output = PlayerState(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        val first = route()
        val wrong = LiveTVPreferences(storage, owner.profileId, 100, owner = { "beta" })
        val mismatched = LivePlayerChannels(requireNotNull(vm.channelVisit(b, 4)), emptyList(), wrong, wrong.state.value) { true }
        mismatched.confirmPlayback(playing, output)
        assertTrue("native station output cannot be assigned to a different account", wrong.state.value.recents.isEmpty())
        // Reopen with the original account before continuing the playback checks.
        memory()
        for (state in listOf(
            PlayerState(positionMs = 5000), output.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
            output.copy(isBuffering = true), output.copy(hasError = true), output.copy(hasEnded = true)
        )) first.confirmPlayback(playing, state)
        for (bad in listOf(playing.copy(isLive = false), playing.copy(isTrailer = true),
            playing.copy(watchPartyVideoId = "other"))) first.confirmPlayback(bad, output)
        mounted = false
        first.confirmPlayback(playing, output)
        mounted = true
        permitted = false
        first.confirmPlayback(playing, output)
        permitted = true
        viewer = owner.copy(revision = 2)
        first.confirmPlayback(playing, output)
        viewer = owner
        assertTrue(prefs.state.value.recents.isEmpty())
        val key = LiveGuidePolicy.channels(update.rows).single().key
        val oldProfile = route()
        prefs.bind("other")
        oldProfile.confirmPlayback(playing, output)
        assertTrue(prefs.state.value.recents.isEmpty())
        prefs.bind(owner.profileId)
        oldProfile.confirmPlayback(playing, output)
        assertTrue(prefs.state.value.recents.isEmpty())
        prefs.recordOpened("tv|b")
        val confirmed = route()
        // A resolved NativeCatalogRepository station always carries this context, even when it has no schedule.
        val context = PlaybackContext(PlaybackContext.Owner(owner.profileId, true), b.id, b.id, b.type.id,
            null, null, b.name, null, PlaybackContext.Provenance("List", null, false, null, null), owner.revision)
        val resolved = playing.copy(playbackContext = context)
        for (mismatch in listOf(context.copy(type = "movie"), context.copy(contentId = "other"),
            context.copy(videoId = "recording"), context.copy(season = 1), context.copy(episode = 2),
            context.copy(nativeSessionRevision = null), context.copy(nativeSessionRevision = 8),
            context.copy(owner = context.owner.copy(profileId = "other")))) {
            confirmed.confirmPlayback(playing.copy(playbackContext = mismatch), output)
        }
        confirmed.confirmPlayback(resolved.copy(isTorrent = true), output)
        confirmed.confirmPlayback(resolved.copy(url = "file:///download.ts"), output)
        confirmed.confirmPlayback(resolved.copy(playbackContext = context.copy(
            owner = context.owner.copy(usesEngineHistory = false))), output)
        assertEquals(listOf("tv|b"), prefs.state.value.recents)
        confirmed.confirmPlayback(resolved, output)
        assertEquals(listOf(key), memory().state.value.recents)
        val late = route()
        val sameId = listOf(row(b), row(b, base = "two"))
        updates.value = update.copy(rows = sameId, sequence = 1)
        runCurrent()
        val otherKey = LiveGuidePolicy.channels(sameId).last().key
        assertTrue(key != otherKey)
        route(otherKey).confirmPlayback(playing,
            output.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK))
        late.confirmPlayback(playing, output)
        confirmed.confirmPlayback(playing, output)
        assertEquals(listOf(otherKey, key), memory().state.value.recents)
        val next = route(key)
        next.confirmPlayback(playing, output.copy(startupEvidence = PlaybackStartupEvidence.AUDIO_ONLY))
        route(otherKey).confirmPlayback(playing, output)
        next.confirmPlayback(playing, output)
        assertEquals(listOf(otherKey, key), memory().state.value.recents)
        assertEquals(key, memory().state.value.previousKey)
        assertTrue(storage.fields.values.none { "manifest" in it || "https" in it })
    }

    @Test fun phoneAndTvRequireExplicitPlayerAndGuideActions() {
        fun source(path: String) = listOf("", "app/", "android/app/").map {
            File(it + "src/main/kotlin/com/vortx/android/" + path + ".kt")
        }.first(File::isFile).readText()
        for (shell in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val code = source(shell)
            assertTrue(shell, "liveChannels = playerChannelSteps(" in code)
            assertTrue(shell, "ownsReplacement() && !retryingSource && !manualSourcePick" in code)
            assertTrue(shell, "vm.channelVisit(item, detailGeneration, stationKey)" in code &&
                "liveVisit = selected.forRoute(detailGeneration)" in code &&
                code.split("liveVisit?.selectionFor(detailGeneration,").size == 3)
        }
        for (screen in listOf("ui/screens/LiveScreen", "ui/tv/TvLiveScreen")) {
            assertTrue(screen, "viewModel.isCurrentBoard(s, publisher, openedFor.profileId)" in source(screen))
        }
        val detail = source("ui/viewmodel/DetailViewModel")
        assertTrue("liveMeta(type, metaId, station)" in detail && "liveStationStreams(type, metaId, liveStation)" in detail)
        val repository = source("engine/NativeCatalogRepository")
        assertTrue(repository.split("station?.providers(").size == 3)
        for (guide in listOf("ui/screens/LiveGuideScreen", "ui/tv/TvLiveGuideScreen")) {
            assertTrue(guide, "LiveGuidePolicy.preview(channel" in source(guide))
        }
        val player = source("player/PlayerScreen")
        val controls = source("ui/components/LiveTVControls")
        assertTrue("channel.open(::exitPlayer)" in player)
        assertFalse("recordOpened(" in controls)
        assertFalse("if (neighbours.isEmpty())" in controls)
        assertTrue("liveChannels.confirmPlayback(" in player && "playerState.hasPlaybackReceipt()" in player)
        assertTrue("sourceSwitchCoordinator.ownsOuterSession(outerPlaybackSessionId)" in player)
        assertTrue("eligible() && ownsMount()" in controls)
        assertTrue("openSheet == ControlSheet.MORE &&" in source("player/PlayerChrome"))
    }
}
