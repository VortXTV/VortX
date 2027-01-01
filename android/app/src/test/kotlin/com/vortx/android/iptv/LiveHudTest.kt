package com.vortx.android.iptv

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.LiveHudEdits
import com.vortx.android.player.LiveStationTuning
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerSourceMenu
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.TrackDisposition
import com.vortx.android.player.VideoScaleMode
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LiveHudTest {
    private val viewer = ContinueWatchingOwner("profile-private", "slot-private", "account.ada", true, 7)
    private val base = "https://example.invalid/list-private/manifest.json"
    private val a = MetaItem("id-private", MediaType.TV, "Station Alpha")
    private val b = MetaItem("other", MediaType.TV, "Station Bravo")
    private val c = MetaItem("last", MediaType.TV, "Station Charlie")
    private val rows = listOf(Catalog("$base|tv|group", "Group", listOf(a, b, c), type = "tv"))
    private val board = LiveStationBoard(rows)
    private val station = board.channels.first()
    private val next = board.channels[1]
    private val provider = InstalledAddon(base, "List", hasCatalogs = true, providesStreams = true, providesMeta = true,
        rawDescriptorJson = JSONObject().put("transportUrl", base).put("manifest", JSONObject()
            .put("catalogs", JSONArray().put(JSONObject().put("type", "tv").put("id", "group")))
            .put("types", JSONArray().put("tv")).put("resources", JSONArray(listOf("meta", "stream")))).toString())
    private val playable = Playable("https://example.invalid/stream", a.name, isLive = true, watchPartyVideoId = a.id,
        playbackContext = PlaybackContext(PlaybackContext.Owner(viewer.profileId, true), a.id, a.id, "tv", null, null,
            a.name, null, PlaybackContext.Provenance("List", null, false, null, null), viewer.revision))
    private class Memory : LiveTVStorage {
        val data = mutableMapOf<String, String>()
        override fun read(key: String) = data[key]
        override fun keys(prefix: String) = data.keys.filterTo(mutableSetOf()) { it.startsWith(prefix) }
        override fun write(key: String, value: String?) {
            if (value == null) data.remove(key) else data[key] = value
        }
        override fun clear() = data.clear()
    }

    @Test fun coldAuthenticatedRosterRetiresOnlyTheMissingViewersStationMemory() {
        val memory = Memory()
        memory.write(LiveTVPreferences.OWNER_KEY, LiveTVPreferences.ownerTag("sample"))
        fun keys(id: String): Set<String> {
            val prefix = "vortx.live.layout."+guideDigest(id)+"."
            return setOf(prefix+"one.hud", prefix+"two.hud", prefix+"one.viewing", prefix+"two.viewing",
                LiveTVPreferences.RECENTS_KEY+".$id")
        }
        val sibling = keys("keep")
        val removed = keys("gone")
        val layout = "vortx.live.layout."+guideDigest("gone")+".favourites"
        (sibling + removed + layout).forEach { memory.write(it, "saved") }
        LiveTVPreferences.retainStationHistory(memory, "other", setOf("keep"))
        assertTrue((sibling + removed).all { memory.read(it) == "saved" })
        LiveTVPreferences.retainStationHistory(memory, "sample", setOf("keep"))
        assertTrue(removed.none { memory.read(it) != null })
        assertTrue((sibling + layout).all { memory.read(it) == "saved" })
    }

    @Test fun identityIncludesPresentationAndFullInstallationWithoutPersistingEither() {
        val original = station.hudIdentity()
        for (other in listOf(station.copy(name = "Replacement"), station.copy(id = "other"),
            station.copy(type = "channel"), station.copy(logo = "new-art"), station.copy(addonBase = "$base?different"),
            station.copy(providerNumbers = setOf(15)))) assertNotEquals(original, other.hudIdentity())
        assertTrue(original.matches(Regex("[0-9a-f]{64}")))
        val chosen = LiveStationTuning(PlaybackAudioIntent("fr", PlaybackAudioIntent.Role.MAIN), -300, VideoScaleMode.ZOOM)
        val history = LiveHudMemory().opened(original).updated(original, chosen)
        assertEquals(history, LiveHudMemory.decode(history.encode()))
        assertFalse(history.encode()!!.contains("private"))
        assertFalse(history.encode()!!.contains("Alpha"))
        assertTrue(history.updated(original, LiveStationTuning()).settings.isEmpty())
        assertNull(LiveHudMemory.decode("garbage"))
        assertNull(LiveHudMemory.decode(history.encode()!!.replace(original, base)))
        assertNull(LiveHudMemory.decode(history.encode()!!.replace("-300", "999999")))
        assertNull(LiveHudMemory.decode(history.encode()!!.replace("\"fr\"", "\"https://bad.invalid\"")))
        assertNull(LiveHudMemory.decode(history.encode()!!.replace("\"ZOOM\"", "\"new\"")))
    }

    @Test fun historyIsBoundedAndNeverBringsAnUnavailableOrReassignedStationIntoTheStrip() {
        val listed = (0..13).map { a.copy(id = "id-$it", name = "Station $it") }
        val lineup = listOf(rows.single().copy(items = listed))
        val visible = LiveStationBoard(lineup)
        val history = visible.channels.fold(LiveHudMemory()) { memory, channel -> memory.opened(channel.hudIdentity()) }
        val keys = visible.channels.map { it.key }.reversed()
        val current = visible.channels.last()
        fun choices(shown: LiveStationBoard, addons: List<InstalledAddon> = listOf(provider)) =
            history.choices(shown, LiveBackupIndex(lineup, shown, addons), keys + keys, current)
        assertEquals(10, history.recent.size)
        assertEquals(listed.drop(4).dropLast(1).reversed(), choices(visible).map { it.listing.item })
        assertTrue(choices(visible, listOf(provider.copy(isDisabled = true))).isEmpty())
        val hidden = visible.channels[11]
        val filtered = LiveStationBoard(lineup, mapOf(guideDigest(base) to LiveChannelLayout().toggleChannel(hidden.stationKey)))
        assertTrue(choices(filtered).none { it.key == hidden.stationKey })
        val replaced = listOf(rows.single().copy(items = listed.map { if (it.id == hidden.id) it.copy(name = "New") else it }))
        val changed = LiveStationBoard(replaced)
        val updated = history.choices(changed, LiveBackupIndex(replaced, changed, listOf(provider)), keys, current)
        assertTrue(updated.none { it.key == hidden.stationKey })
        assertTrue(history.choices(visible, LiveBackupIndex(lineup, visible, listOf(provider)),
            visible.channels.mapNotNull { it.legacyKey }, current).isEmpty())
    }

    @Test fun publicOutputAndExplicitPicksAreSeparateOwnerScopedWrites() {
        val store = Memory()
        var account = "ada"
        fun prefs() = LiveTVPreferences(store, viewer.profileId, owner = { account })
        val first = prefs()
        val old = first.state.value
        val key = station.hudIdentity()
        val chosen = LiveStationTuning(null, 300, VideoScaleMode.FIT)
        assertFalse(first.changeHud(old, viewer, { false }) { it.opened(key) })
        assertTrue(first.changeHud(old, viewer, { true }) { it.opened(key).updated(key, chosen) })
        assertTrue(store.data.toString().let { "private" !in it && "Station" !in it && "https://" !in it })
        val live = prefs()
        val state = live.state.value
        assertEquals(chosen, live.hud(state, viewer) { true }?.settings?.get(key))
        assertNull(live.hud(state, viewer) { false })
        assertTrue(live.hud(state, viewer.copy(accountSlot = "changed")) { true }!!.settings.isEmpty())
        assertNull(live.hud(state, viewer.copy(profileId = "new")) { true })
        live.bind("other")
        live.bind(viewer.profileId)
        assertFalse(live.changeHud(state, viewer, { true }) { it.updated(key, LiveStationTuning()) })
        live.recordOpened(station.key)
        live.retireFixtures("ada", viewer.profileId)
        assertTrue(live.state.value.recents.isEmpty())
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), store.data.keys)
        assertFalse(live.changeHud(state, viewer, { true }) { it.opened(key) })
        assertTrue(live.changeHud(live.state.value, viewer, { true }) { it.opened(key) })
        live.forgetProfile(viewer.profileId)
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), store.data.keys)
        assertTrue(live.changeHud(live.state.value, viewer, { true }) { it.opened(key) })
        account = "replacement"
        assertNull(live.hud(live.state.value, viewer) { true })
        live.refresh()
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), store.data.keys)
    }

    @Test fun turningHistoryOffAndClearingForgetEveryStationAndRevokeOldWritesAcrossReenable() {
        val store = Memory()
        fun restart() = LiveTVPreferences(store, viewer.profileId, owner = { "ada" })
        val live = restart()
        val first = live.state.value
        val other = viewer.copy(accountSlot = "a different slot")
        val id = station.hudIdentity()
        val choice = LiveStationTuning(fit = VideoScaleMode.ZOOM)
        assertTrue(first.historyEnabled)
        live.toggleFavourite(station.key)
        assertTrue(live.recordOpened(first, station.key))
        for (owner in listOf(viewer, other)) {
            assertTrue(live.changeHud(first, owner, { true }) { it.opened(id).updated(id, choice) })
        }
        assertFalse(live.setChannelHistory(first, viewer, enabled = false) { false })
        assertTrue(live.setChannelHistory(first, viewer, enabled = false) { true })
        val off = live.state.value
        assertFalse(off.historyEnabled)
        assertTrue(off.recents.isEmpty())
        assertEquals(listOf(station.key), off.favourites)
        assertTrue(store.data.keys.none { it.endsWith(".hud") })
        assertFalse(restart().state.value.historyEnabled)
        assertFalse(live.setChannelHistory(first, viewer, enabled = true) { true })
        assertFalse(live.recordOpened(first, station.key))
        assertFalse(live.recordOpened(off, station.key))
        live.recordOpened(next.key)
        assertTrue(live.state.value.recents.isEmpty())
        assertFalse(live.changeHud(off, viewer, { true }) { it.opened(id) })
        assertTrue(live.setChannelHistory(off, viewer, enabled = true) { true })
        val on = live.state.value
        assertTrue(on.historyEnabled)
        assertFalse(live.changeHud(first, viewer, { true }) { it.opened(id) })
        assertFalse(live.recordOpened(first, next.key))
        assertEquals(LiveHudMemory(), live.hud(on, viewer) { true })
        assertTrue(live.recordOpened(on, next.key))
        assertTrue(live.changeHud(on, viewer, { true }) { it.opened(id).updated(id, choice) })
        assertTrue(live.setChannelHistory(on, viewer, enabled = true) { true })
        val cleared = live.state.value
        assertTrue(cleared.historyEnabled && cleared.recents.isEmpty())
        assertEquals(LiveHudMemory(), live.hud(cleared, viewer) { true })
        assertFalse(live.changeHud(on, viewer, { true }) { it.opened(id) })
        assertTrue(live.setChannelHistory(cleared, viewer, enabled = false) { true })
        live.forgetProfile(viewer.profileId)
        assertTrue(restart().state.value.historyEnabled)
    }

    @Test fun currentAndFollowingRequireMountedStationAndKnownBoundariesWithoutARead() {
        var current = true
        val policy = ArchiveReplayPolicy("profile", { current }) { error("No read for the player strip") }
        fun programme(start: Long, name: String) = LiveGuideProgramme(name, name, start, start + 1000, null,
            stationKey = station.stationKey)
        val on = programme(1000, "Morning")
        val following = programme(2000, "Lunch")
        val last = programme(3000, "Later").copy(knownEnd = false)
        fun source(vararg shows: LiveGuideProgramme) =
            LiveProgrammeAccess(a.id, playable.url, emptyMap(), shows.toList(), policy)
        val access = source(on, following, last)
        assertEquals(on to following, access.hudPreview(station, playable, 1999))
        assertEquals(following to last, access.hudPreview(station, playable, 2000))
        assertNull(access.hudPreview(station, playable, 3000)?.first)
        assertNull(access.hudPreview(station.copy(addonBase = "other"), playable, 1200))
        assertNull(access.hudPreview(station.copy(scheduleDisabled = true), playable, 1200))
        assertNull(access.hudPreview(station, playable.copy(url = "other"), 1200))
        assertNull(access.hudPreview(station, playable.copy(headers = mapOf("a" to "b")), 1200))
        assertNull(source(on, on.copy(title = "Conflict"), following).hudPreview(station, playable, 1500)?.first)
        assertNull(source(on, following.copy(ambiguousSlot = true)).hudPreview(station, playable, 1500)?.second)
        assertNull(source(on.copy(displayOnly = true), following).hudPreview(station, playable, 1500)?.first)
        current = false
        assertNull(access.hudPreview(station, playable, 1200))
    }

    @Test fun unknownTracksAndWrongRolesAreNeverSubstitutedAndManualPicksWinOverLateDefaults() {
        val chosen = PlayerTrack(25, "Português", "pt-BR")
        val unknown = chosen.copy(id = 19, lang = "und")
        val pick = LiveHudEdits()
        pick.audio(chosen)
        pick.delay(-0.2)
        pick.fit(VideoScaleMode.STRETCH)
        val saved = pick.merge(LiveStationTuning())
        assertEquals(-200, saved.delayMs)
        assertEquals(VideoScaleMode.STRETCH, saved.fit)
        assertEquals("pt-br", saved.audio?.language)
        val wrong = chosen.copy(id = 9, lang = "pt-PT")
        val description = chosen.copy(id = 8, disposition = TrackDisposition(described = true))
        val late = chosen.copy(id = 131)
        assertNull(saved.match(listOf(wrong, description, unknown)))
        assertEquals(131, saved.match(listOf(wrong, description, unknown, late)))
        assertNull(saved.match(listOf(late, late.copy(lang = "en"))))
        assertNull(saved.match(listOf(late.copy(selected = true))))
        val edits = LiveHudEdits()
        val pending = edits.restore(saved, false)
        assertNull(pending.delayMs)
        assertEquals(VideoScaleMode.STRETCH, pending.fit)
        assertEquals(131, pending.match(listOf(late)))
        edits.audio(unknown)
        edits.fit(VideoScaleMode.ZOOM)
        edits.delay(0.0)
        assertEquals(LiveStationTuning(), edits.restore(saved, true))
        assertEquals(LiveStationTuning(null, 0, VideoScaleMode.ZOOM), edits.merge(saved))
        assertNull(runCatching { LiveStationTuning(delayMs = 999_999) }.getOrNull())
        assertNull(runCatching { LiveStationTuning(PlaybackAudioIntent("xx-secret", PlaybackAudioIntent.Role.MAIN)) }.getOrNull())
    }

    @Test fun blockedManualChoicesCannotBecomeWritesWhenThePlayerResumes() {
        val edits = LiveHudEdits()
        val original = LiveStationTuning(PlaybackAudioIntent("de", PlaybackAudioIntent.Role.MAIN), 200, VideoScaleMode.FIT)
        edits.permitted = { false }
        edits.audio(PlayerTrack(21, "Français", "fr"))
        edits.fit(VideoScaleMode.STRETCH)
        edits.delay(-1.2)
        edits.permitted = { true }
        assertEquals(original, edits.merge(original))
        edits.fit(VideoScaleMode.ZOOM)
        assertEquals(original.copy(fit = VideoScaleMode.ZOOM), edits.merge(original))
    }

    @Test fun sameLabelAndSameMediaLocationDoNotProveTheMountedInstallation() {
        val source = StreamSource("id", "List", "News", url = playable.url, nativePlaybackToken = "one",
            sourceInstallation = SourceInstallation())
        fun menu(vararg groups: StreamGroup) = PlayerSourceMenu(listOf(source), groups.toList(), PlayerSourceMenu.Empty.prefs, 5)
        val group = StreamGroup("List", listOf(source), base)
        assertTrue(menu(group).matchesLiveSource(source, playable, station))
        assertFalse(menu(group).matchesLiveSource(source.copy(nativePlaybackToken = "two"), playable, station))
        assertFalse(menu(group).matchesLiveSource(source.copy(sourceInstallation = SourceInstallation()), playable, station))
        assertFalse(menu(group.copy(base = "another")).matchesLiveSource(source, playable, station))
        assertFalse(menu(group, group.copy(base = "other")).matchesLiveSource(source, playable, station))
        assertFalse(menu(group).matchesLiveSource(source, playable.copy(url = "another"), station))
        assertFalse(menu(group).matchesLiveSource(source, playable.copy(isLive = false), station))
    }

    @Test fun aRecentTapRechecksPublicationAndPolicyBeforeOneExitAndOnePinnedOpen() = runTest {
        var snapshots = 0
        var installed = provider
        var enabled = true
        var admitted = true
        var mounted = true
        var permission = true
        var retained = true
        var gate: CompletableDeferred<Unit>? = null
        val suspended = CompletableDeferred<Unit>()
        val updates = MutableStateFlow(HomeUpdate(rows, profileId = viewer.profileId, owner = viewer))
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = viewer
            override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner) =
                Result.success(if (admitted && expectedOwner == viewer) rows else emptyList())
            override suspend fun addonManagementSnapshot(): Result<AddonManagementSnapshot> {
                snapshots++
                gate?.let { suspended.complete(Unit); it.await() }
                return Result.success(AddonManagementSnapshot(listOf(installed.copy(isDisabled = !enabled))) { action ->
                    if (retained) action()
                    retained
                })
            }
        }
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val live = LiveTVPreferences(Memory(), viewer.profileId, owner = { "ada" })
        val original = live.state.value
        live.recordOpened(next.key)
        live.recordOpened(station.key)
        assertTrue(live.changeHud(original, viewer, { true }) { it.opened(next.hudIdentity()).opened(station.hudIdentity()) })
        val visit = requireNotNull(vm.channelVisit(a, 6))
        val order = mutableListOf<String>()
        var target: LiveChannelVisit? = null
        val route = LiveHudRoute(visit, board, live, original, { permission }, { mounted }) {
            order += "open"
            target = it
        }
        fun installation(change: (JSONObject, JSONObject) -> Unit): InstalledAddon {
            val raw = JSONObject(provider.rawDescriptorJson)
            change(raw, raw.getJSONObject("manifest"))
            return provider.copy(rawDescriptorJson = raw.toString())
        }
        assertNull(route.initialDelay(playable))
        assertEquals(0, snapshots)
        assertTrue(live.changeHud(original, viewer, { true }) {
            it.updated(next.hudIdentity(), LiveStationTuning(delayMs = 100))
        })
        assertNull(route.initialDelay(playable))
        assertEquals(0, snapshots)
        assertTrue(live.changeHud(original, viewer, { true }) {
            it.updated(station.hudIdentity(), LiveStationTuning(delayMs = -60_000))
        })
        val tuning = requireNotNull(route.initialDelay(playable))
        assertEquals(-60_000, tuning.saved.delayMs)
        assertTrue(tuning.recents.isEmpty())
        assertEquals(1, snapshots)
        val denied = listOf(
            installation { raw, _ -> raw.put("hidden", true) },
            installation { _, manifest -> manifest.put("allowPlayback", false) },
            installation { _, manifest -> manifest.getJSONArray("catalogs").getJSONObject(0).put("blocked", true) },
            installation { _, manifest -> manifest.getJSONArray("resources").put(1, JSONObject()
                .put("name", "stream").put("rights", JSONObject().put("playable", false))) },
        )
        for (denial in denied) {
            installed = denial
            assertNull(route.initialDelay(playable))
            assertNull(route.read(playable))
        }
        installed = installation { _, manifest -> manifest.put("allowRecording", false).put("allowMultiview", false) }
        assertNotNull(route.read(playable))
        installed = provider
        val wrongStation = LiveGuideProgramme("slot", "Show", 10, 20, null, stationKey = next.stationKey)
        val wrongSchedule = LiveProgrammeAccess(a.id, playable.url, emptyMap(), listOf(wrongStation),
            ArchiveReplayPolicy("profile", { true }) { error("No programme request") })
        assertNull(route.read(playable.copy(liveProgramme = wrongSchedule)))
        val offered = requireNotNull(route.read(playable))
        val channels = LivePlayerChannels(visit, emptyList(), live, original, hud = route) { mounted }
        val output = PlayerState(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        channels.confirmPlayback(playable, output)
        assertFalse("A HUD visit also needs a current provider receipt", visit.recorded)
        val other = offered.recents.single()
        fun switch() = async { route.switch(offered, other, { true }) { order += "exit"; mounted = false } }
        installed = denied.last()
        assertFalse(switch().await())
        installed = provider
        enabled = false
        assertNull(route.initialDelay(playable))
        assertFalse(switch().await())
        enabled = true
        admitted = false
        assertNull(route.initialDelay(playable))
        assertFalse(switch().await())
        admitted = true
        retained = false
        assertNull(route.initialDelay(playable))
        channels.confirmPlayback(playable, output, offered)
        assertFalse(visit.recorded)
        assertFalse(switch().await())
        retained = true
        channels.confirmPlayback(playable, output.copy(isBuffering = true), offered)
        assertFalse(visit.recorded)
        channels.confirmPlayback(playable, output, offered)
        assertTrue(visit.recorded)
        gate = CompletableDeferred()
        val pending = switch()
        suspended.await()
        mounted = false
        gate.complete(Unit)
        assertFalse(pending.await())
        mounted = true
        gate = null
        assertTrue(order.isEmpty())
        assertTrue(switch().await())
        assertEquals(listOf("exit", "open"), order)
        val selected = requireNotNull(target)
        assertSame(b, selected.item)
        assertTrue(selected.station.exclusive)
        assertTrue(selected.current())
        assertFalse(switch().await())
        permission = false
        assertFalse(selected.current())
        mounted = true
        permission = true
        assertTrue(route.setHistory(offered, true))
        val sameVisit = LiveHudRoute(visit, board, live, live.state.value, { permission }, { mounted },
            original.historyRevision) { error("No station switch") }
        val cleared = requireNotNull(sameVisit.read(playable))
        assertTrue(sameVisit.historyEnabled)
        assertFalse(sameVisit.canRemember)
        assertNull(sameVisit.initialDelay(playable))
        assertFalse(cleared.save(LiveStationTuning(delayMs = 100)))
        assertFalse(offered.current())
        assertFalse(offered.save(LiveStationTuning(delayMs = 200)))
        assertTrue(live.state.value.recents.isEmpty())
    }
}
