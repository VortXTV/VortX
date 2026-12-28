package com.vortx.android.iptv

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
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
class LiveBackupsTest {
    private val viewer = ContinueWatchingOwner("viewer", "private-slot", "account.alpha", true, 7)
    private val a = MetaItem("station-secret", MediaType.TV, "Coast")
    private val b = a.copy()
    private val c = a.copy(id = "third", name = "Coast", liveScheduleDisabled = true)
    private fun base(source: String) = "https://example.invalid/token-$source/manifest.json"
    private fun group(source: String, vararg items: MetaItem, id: String = "news") =
        Catalog("${base(source)}|tv|$id", id, items.toList(), type = "tv")
    private fun provider(source: String, vararg groups: String): InstalledAddon {
        val rows = JSONArray()
        groups.forEach { rows.put(JSONObject().put("type", "tv").put("id", it)) }
        val descriptor = JSONObject().put("transportUrl", base(source)).put("manifest", JSONObject().put("catalogs", rows)
            .put("resources", JSONArray(listOf("meta", "stream"))).put("types", JSONArray(listOf("tv"))))
        return InstalledAddon(base(source), "List", hasCatalogs = true, providesMeta = true, providesStreams = true,
            rawDescriptorJson = descriptor.toString())
    }
    private val installed = listOf(provider("one", "news"), provider("two", "news", "sports"))
    private val rows = listOf(group("one", a), group("two", b, c))
    private val board = LiveStationBoard(rows)
    private val primary = board.channels.first().stationKey
    private val second = board.channels[1].stationKey
    private val third = board.channels.last().stationKey

    @Test fun sameNameOrIdNeverLinksAndExplicitChoicesRetainTheExactPlaylistAndLiveItem() {
        val index = LiveBackupIndex(rows, board, installed)
        assertEquals(3, index.choices.size)
        assertEquals(3, index.choices.map { it.playlist to it.position }.distinct().size)
        val empty = LiveBackupLinks(primary)
        assertTrue(index.options(empty, primary).isEmpty())
        val links = empty.toggle(second).toggle(third)
        val pair = index.options(links, primary)
        assertEquals(listOf(second, third), pair.map { it.key })
        assertSame(b, pair.first().listing.item)
        assertSame("A station may have no schedule", c, pair.last().listing.item)
        assertEquals(listOf(primary, third), index.options(links, second).map { it.key })
        assertTrue(index.options(links, "missing").isEmpty())
        assertTrue(index.options(links.toggle(second), second).isEmpty())
        assertTrue(index.options(LiveBackupLinks(second), second).isEmpty())
        assertEquals(empty, links.toggle(second).toggle(third))
        assertEquals(empty, empty.toggle(primary))
    }

    @Test fun reconnectCannotInheritAndMissingOrDisabledOrDuplicateProvidersDoNotBecomeChoices() {
        val links = LiveBackupLinks(primary).toggle(second)
        fun options(descriptors: List<InstalledAddon>, lineup: List<Catalog> = rows) =
            LiveBackupIndex(lineup, LiveStationBoard(lineup), descriptors).options(links, primary)
        assertSame(b, options(installed.reversed()).single().listing.item)
        assertTrue(options(installed.take(1)).isEmpty())
        assertTrue(options(installed.drop(1)).isEmpty())
        assertTrue(options(installed + installed.last()).isEmpty())
        assertTrue(options(listOf(installed.first(), installed.last().copy(isDisabled = true))).isEmpty())
        assertTrue(options(listOf(installed.first(), installed.last().copy(providesStreams = false))).isEmpty())
        assertTrue(options(listOf(installed.first(), installed.last().copy(providesMeta = false))).isEmpty())
        assertTrue(options(listOf(installed.first(), provider("two", "sports"))).isEmpty())
        assertTrue(options(listOf(installed.first(), provider("two", "news", "news"))).isEmpty())
        assertTrue(options(listOf(installed.first(), provider("new", "news")), listOf(rows.first(), group("new", b))).isEmpty())
        assertSame(b, options(installed).single().listing.item)
        assertTrue(options(installed, listOf(rows.first(), group("two", b, b.copy(name = "Other")))).isEmpty())
        assertTrue(options(installed, rows + rows.last()).isEmpty())
        val invalid = listOf(group("one", a).copy(id = "malformed"), group("two", b.copy(type = MediaType.MOVIE)))
        assertTrue(LiveBackupIndex(invalid, LiveStationBoard(invalid), installed).choices.isEmpty())
    }

    @Test fun aProviderWithMovieOnlyStreamsOrAnotherIdPrefixCannotSupplyThisStation() {
        fun candidates(type: String, prefix: String): List<String> {
            val provider = installed.last()
            val raw = JSONObject(provider.rawDescriptorJson)
            val resource = JSONObject().put("name", "stream")
                .put("types", JSONArray(listOf(type))).put("idPrefixes", JSONArray(listOf(prefix)))
            raw.getJSONObject("manifest").put("resources", JSONArray().put("meta").put(resource))
            val providers = listOf(installed.first(), provider.copy(rawDescriptorJson = raw.toString()))
            return LiveBackupIndex(rows, board, providers).options(LiveBackupLinks(primary).toggle(second).toggle(third), primary)
                .map { it.key }
        }
        assertTrue(candidates("movie", "station").isEmpty())
        assertTrue(candidates("tv", "other").isEmpty())
        assertEquals(listOf(second), candidates("tv", "station"))
    }

    @Test fun ambiguousOrBrokenInstallationsCannotSupplyABackup() {
        val links = LiveBackupLinks(primary).toggle(second)
        val provider = installed.last()
        val alias = provider.copy(transportUrl = provider.transportUrl.replace("example", "EXAMPLE"))
        val collision = LiveBackupIndex(rows, board, installed + alias)
        assertTrue(collision.options(links, primary).isEmpty())
        val replacement = listOf(group("one", a), group("two", a.copy(id = "null")))
        assertEquals(1, LiveBackupIndex(replacement, LiveStationBoard(replacement), installed).choices.size)
        val removed = listOf(rows.first(), group("two", c))
        assertTrue(LiveBackupIndex(removed, board, installed).options(links, primary).isEmpty())
    }

    @Test fun hiddenMembershipsCannotRevealANicknameOrCreateADuplicate() {
        val lineup = rows + group("two", b.copy(name = "Visible"), id = "sports")
        val hidden = LiveChannelLayout().toggleGroup(board.rows[1].id)
        val source = checkNotNull(board.rows[1].source)
        val filtered = LiveStationBoard(lineup, mapOf(source to hidden))
        val links = LiveBackupLinks(primary).toggle(second).toggle(third)
        val choice = LiveBackupIndex(lineup, filtered, installed).options(links, primary).single()
        assertEquals("Visible", choice.listing.item.name)
        assertEquals("sports", choice.group)
        val none = LiveStationBoard(lineup, mapOf(source to hidden.toggleChannel(second)))
        assertTrue(LiveBackupIndex(lineup, none, installed).options(links, primary).isEmpty())
    }

    private class Storage : LiveTVStorage {
        val values = mutableMapOf<String, String>()
        override fun read(key: String) = values[key]
        override fun keys(prefix: String) = values.keys.filterTo(mutableSetOf()) { it.startsWith(prefix) }
        override fun write(key: String, value: String?) {
            if (value == null) values.remove(key) else values[key] = value
        }
        override fun clear() = values.clear()
    }

    @Test fun localLinksUseOnlyDigestsAndCannotFollowAPreviousViewerOrOverwriteFromAnOldEditor() {
        val storage = Storage()
        var confirmed = "alpha"
        fun restart() = LiveTVPreferences(storage, viewer.profileId, owner = { confirmed })
        val prefs = restart()
        val first = prefs.state.value
        val links = LiveBackupLinks(primary).toggle(second).toggle(third)
        assertFalse(prefs.saveBackups(first, viewer, links) { false })
        assertTrue(prefs.saveBackups(first, viewer, links) { true })
        assertFalse(prefs.saveBackups(first, viewer, links.toggle(third)) { true })
        assertNull(prefs.backups(first, viewer, primary) { true })
        val current = prefs.state.value
        assertEquals(links, prefs.backups(current, viewer, primary) { true })
        val fresh = restart()
        assertEquals(links, fresh.backups(fresh.state.value, viewer.copy(revision = 9), primary) { true })
        assertEquals(LiveBackupLinks(primary), prefs.backups(current, viewer.copy(accountSlot = "other"), primary) { true })
        assertEquals(LiveBackupLinks(second), prefs.backups(current, viewer, second) { true })
        for (secret in listOf("https:", "token-", "manifest", "Coast", "station-secret", "viewer", "private-slot", "alpha")) {
            assertFalse(storage.values.toString().contains(secret))
        }
        prefs.bind("other")
        prefs.bind(viewer.profileId)
        assertFalse(prefs.saveBackups(current, viewer, LiveBackupLinks(primary)) { true })
        val resumed = prefs.state.value
        confirmed = "beta"
        assertNull(prefs.backups(resumed, viewer, primary) { true })
        assertFalse(prefs.saveBackups(resumed, viewer, links) { true })
        confirmed = "alpha"
        assertTrue(prefs.saveBackups(resumed, viewer, LiveBackupLinks(primary)) { true })
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), storage.values.keys)
        assertTrue(prefs.saveBackups(prefs.state.value, viewer, links) { true })
        prefs.forgetProfile(viewer.profileId)
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), storage.values.keys)
    }

    @Test fun malformedOrSelfLinkedStorageIsNeverUsed() {
        val links = LiveBackupLinks(primary).toggle(second)
        assertEquals(links, LiveBackupLinks.decode(primary, links.encode()))
        val raw = requireNotNull(links.encode())
        assertNull(LiveBackupLinks.decode(primary, raw.replace(second, primary)))
        assertNull(LiveBackupLinks.decode(primary, raw.replace(second, "https://secret.invalid")))
        assertNull(LiveBackupLinks.decode(primary, "invalid"))
        assertTrue(runCatching { LiveBackupLinks(primary, setOf("token")).encode() }.isFailure)
    }

    @Test fun explicitSwitchRechecksTheCurrentBoardPolicyAndInstallationWithoutAPlaybackRequest() = runTest {
        val update = HomeUpdate(rows, profileId = viewer.profileId, owner = viewer)
        val updates = MutableStateFlow(update)
        var owner = viewer
        var allowed = true
        var enabled = installed
        var mounted = true
        var stalled: CompletableDeferred<Unit>? = null
        var fresh = true
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = owner
            override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner) =
                Result.success(if (allowed && owner == expectedOwner) rows else emptyList())
            override suspend fun addonManagementSnapshot(): Result<AddonManagementSnapshot> {
                stalled?.await()
                return Result.success(AddonManagementSnapshot(enabled) { action ->
                    if (fresh) action()
                    fresh
                })
            }
        }
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val links = LiveBackupLinks(primary).toggle(second).toggle(third)
        val prefs = LiveTVPreferences(Storage(), viewer.profileId, owner = { "alpha" })
        assertTrue(prefs.saveBackups(prefs.state.value, viewer, links) { true })
        var access = true
        val start = requireNotNull(vm.channelVisit(a, 5, board.channels.first().key)).forLiveRoute(5, prefs) { access }
        suspend fun select(from: LiveChannelVisit, target: String) =
            vm.selectBackup(from, board, links, target) { mounted }
        val menu = LiveBackupMenu(start, board, links, { mounted }) {}
        assertEquals(listOf(second, third), menu.available()?.choices?.map { it.key })
        enabled = installed.take(1)
        assertNull("An already loaded detail must not show a removed list", menu.available())
        enabled = installed
        assertTrue(requireNotNull(menu.available()).choices.isNotEmpty())
        val next = requireNotNull(select(start, second)).forRoute(6)
        assertSame(b, next.item)
        assertEquals(primary, next.backupPrimary)
        assertEquals(second, next.station.channel.stationKey)
        val unique = requireNotNull(select(next, third))
        val providers = installed.map { it.transportUrl }
        assertEquals(listOf(base("two")), unique.station.providers(providers, owner, c.type, c.id) { it })
        assertTrue(unique.station.providers(providers.take(1), owner, c.type, c.id) { it }.isEmpty())
        assertSame(a, requireNotNull(select(unique, primary)).item)
        assertNull(select(start, primary))
        assertNull(select(start, "bogus"))
        allowed = false
        assertNull(select(start, second))
        allowed = true
        enabled = installed.dropLast(1)
        assertNull(select(start, second))
        enabled = installed
        fresh = false
        assertNull(select(start, second))
        fresh = true
        stalled = CompletableDeferred()
        val cancelled = async { select(start, second) }
        runCurrent()
        cancelled.cancel()
        val delayed = async { select(start, second) }
        runCurrent()
        mounted = false
        stalled.complete(Unit)
        runCurrent()
        assertTrue(cancelled.isCancelled)
        assertNull(delayed.await())
        // The dialog is gone. Only lasting permissions should still gate the new station.
        assertTrue(unique.station.current(viewer, c.type, c.id))
        mounted = true
        owner = viewer.copy(revision = 8)
        assertNull(select(start, second))
        owner = viewer
        access = false
        assertTrue(unique.station.providers(providers, viewer, c.type, c.id) { it }.isEmpty())
        assertNull(select(start, second))
        access = true
        assertTrue(unique.station.current(viewer, c.type, c.id))
        assertTrue(prefs.saveChannelLayout(prefs.state.value, viewer, guideDigest(base("two")),
            LiveChannelLayout().toggleGroup(board.rows[1].id)) { true })
        assertFalse(unique.station.current(viewer, c.type, c.id))
        assertTrue(unique.station.providers(providers, viewer, c.type, c.id) { it }.isEmpty())
        assertFalse(next.current())
        val freshStart = requireNotNull(vm.channelVisit(a, 8, board.channels.first().key)).forLiveRoute(8, prefs) { true }
        assertTrue(freshStart.current())
        updates.value = update.copy(rows = rows.drop(1), sequence = 2)
        runCurrent()
        assertFalse(freshStart.current())
        assertNull(select(freshStart, second))
    }

    @Test fun linkedPrimariesNeverProbeAnotherListAndDetachedPlayersLoseTheirChoices() = runTest {
        val updates = MutableStateFlow(HomeUpdate(rows, profileId = viewer.profileId, owner = viewer))
        var readProvider = false
        var confirmed: String? = "alpha"
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner(): ContinueWatchingOwner {
                assertFalse("A provider callback already owns the session", readProvider)
                return viewer
            }
        }
        lateinit var prefs: LiveTVPreferences
        prefs = LiveTVPreferences(Storage(), viewer.profileId, owner = {
            if (readProvider) assertFalse("The provider callback must not enter the settings lock", Thread.holdsLock(prefs))
            confirmed
        })
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val unique = requireNotNull(vm.channelVisit(c, 1))
        val providers = installed.map { it.transportUrl }
        fun providersFor(visit: LiveChannelVisit) = visit.station.providers(providers, viewer, c.type, c.id) { it }
        assertEquals(providers, providersFor(unique.forLiveRoute(2, prefs) { true }))
        val links = LiveBackupLinks(third).toggle(primary)
        assertTrue(prefs.saveBackups(prefs.state.value, viewer, links) { true })
        val linked = unique.forLiveRoute(3, prefs) { true }
        readProvider = true
        assertEquals(listOf(base("two")), providersFor(linked))
        confirmed = null
        assertTrue(providersFor(linked).isEmpty())
        confirmed = "alpha"
        readProvider = false
        var mounted = true
        val menu = LiveBackupMenu(linked, board, links, { true }) {}
        val current = LivePlayerChannels(linked, emptyList(), prefs, prefs.state.value, menu) { mounted }
        assertTrue(current.canChooseBackup())
        mounted = false
        assertFalse(current.canChooseBackup())
        mounted = true
        assertFalse(LivePlayerChannels(unique, emptyList(), prefs, prefs.state.value, menu) { true }.canChooseBackup())
        assertTrue(prefs.saveBackups(prefs.state.value, viewer, LiveBackupLinks(third)) { true })
        assertFalse(current.canChooseBackup())
        assertFalse(linked.station.current(viewer, c.type, c.id))
        assertTrue(providersFor(linked).isEmpty())
        assertEquals(providers, providersFor(unique.forLiveRoute(4, prefs) { true }))
    }

    @Test fun unconfirmedOwnerAtTapCannotBecomeAGenericStationAfterConfirmation() = verifyUncertainTap("owner")

    @Test fun unreadableLinkSettingCannotBeTreatedAsAbsent() = verifyUncertainTap("unreadable")

    @Test fun emptySlotNeedsASecondOwnerCheckBeforeBroadeningProviders() = verifyUncertainTap("changed")

    private fun verifyUncertainTap(failure: String) = runTest {
        val updates = MutableStateFlow(HomeUpdate(rows, profileId = viewer.profileId, owner = viewer))
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = viewer
        }
        var confirmed: String? = "alpha"
        var reading = false
        val storage = Storage()
        val instrumented = object : LiveTVStorage by storage {
            override fun read(key: String): String? {
                if (reading && ".backups." in key) when (failure) {
                    "unreadable" -> throw ClassCastException()
                    "changed" -> confirmed = null
                }
                return storage.read(key)
            }
        }
        val prefs = LiveTVPreferences(instrumented, viewer.profileId, owner = { confirmed })
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val unique = requireNotNull(vm.channelVisit(c, 1))
        if (failure != "changed") {
            assertTrue(prefs.saveBackups(prefs.state.value, viewer, LiveBackupLinks(third).toggle(primary)) { true })
        }
        if (failure == "owner") confirmed = null
        reading = true
        val uncertain = unique.forLiveRoute(8, prefs) { true }
        reading = false
        val providers = installed.map { it.transportUrl }
        fun sources() = uncertain.station.providers(providers, viewer, c.type, c.id) { it }
        assertTrue("Uncertain ownership must not probe any installation", sources().isEmpty())
        confirmed = "alpha"
        assertTrue("This stale tap must be repeated", sources().isEmpty())
        val fresh = unique.forLiveRoute(9, prefs) { true }
        assertEquals(if (failure == "changed") providers else listOf(base("two")),
            fresh.station.providers(providers, viewer, c.type, c.id) { it })
    }

    @Test fun longListsSearchByVisibleGroupOrNameInBoardOrder() {
        val all = listOf(group("one", *(1..10_000).map { a.copy(id = "id$it", name = "Station $it") }.toTypedArray()))
        val index = LiveBackupIndex(all, LiveStationBoard(all), installed)
        assertEquals(10_000, index.choices.findBackups(" nEwS ").size)
        assertEquals("Station 10000", index.choices.findBackups("10000").single().listing.item.name)
        assertEquals(10_000, index.choices.last().position)
    }
}
