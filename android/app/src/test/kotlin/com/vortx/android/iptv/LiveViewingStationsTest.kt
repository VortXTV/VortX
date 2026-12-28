package com.vortx.android.iptv

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveViewingStationsTest {
    private val address = "https://stations.invalid/private/manifest.json"
    private val first = MetaItem("one", MediaType.TV, "Harbour")
    private val second = MetaItem("two", MediaType.TV, "Harbour")
    private val row = Catalog("$address|tv|all", "All", listOf(first, second), type = "tv")
    private val live = LiveStationBoard(listOf(row))
    private val key = live.channels.first().stationKey
    private val layout = guideDigest(address)

    private fun installation(blocked: Boolean = false): InstalledAddon {
        val rows = JSONArray().put(JSONObject().put("type", "tv").put("id", "all"))
        val manifest = JSONObject().put("catalogs", rows).put("types", JSONArray(listOf("tv")))
            .put("resources", JSONArray(listOf("meta", "stream"))).put("blocked", blocked)
        val descriptor = JSONObject().put("transportUrl", address).put("manifest", manifest)
        return InstalledAddon(address, "Source", hasCatalogs = true, providesMeta = true, providesStreams = true,
            rawDescriptorJson = descriptor.toString())
    }

    private fun available(
        board: LiveStationBoard = live, rows: List<Catalog> = listOf(row),
        installed: List<InstalledAddon> = listOf(installation()), current: () -> Boolean = { true },
    ): LiveViewingStations {
        val snapshot = AddonManagementSnapshot(installed) { action -> if (current()) { action(); true } else false }
        return LiveViewingStations(snapshot, LiveBackupIndex(rows, board, installed)) { true }
    }

    @Test fun onlyAnExactVisibleAvailableStationCanContribute() {
        assertEquals(2, available().choices().size)
        val hidden = LiveStationBoard(listOf(row), mapOf(layout to LiveChannelLayout().toggleChannel(key)))
        assertSame(second, available(hidden).choices().values.single().listing.item)
        val group = LiveStationBoard(listOf(row), mapOf(layout to LiveChannelLayout().toggleGroup(live.rows.single().id)))
        assertTrue(available(group).choices().isEmpty())
        val provider = installation()
        for (sources in listOf(emptyList(), listOf(provider.copy(isDisabled = true)),
            listOf(installation(blocked = true)), listOf(provider, provider))) {
            assertTrue(available(installed = sources).choices().isEmpty())
        }
        val changed = listOf(row.copy(items = listOf(first.copy(name = "Other"))))
        assertFalse(available(LiveStationBoard(changed), changed).choices().keys.single() in available().choices())
        val unsafe = listOf(row.copy(items = listOf(first.copy(name = "https://test.invalid/path"))))
        assertTrue(available(LiveStationBoard(unsafe), unsafe).choices().isEmpty())
    }

    @Test fun accessMustStillBeCurrentDuringPublication() {
        var current = true
        val projection = available { current }
        assertEquals(2, projection.choices().size)
        current = false
        assertTrue(projection.choices().isEmpty())
        val installed = listOf(installation())
        val snapshot = AddonManagementSnapshot(installed)
        val local = LiveViewingStations(snapshot, LiveBackupIndex(listOf(row), live, installed)) { current }
        assertTrue(local.choices().isEmpty())
    }

    @Test fun aLockedMembershipIsExcludedFromEveryAliasEvenAfterACatalogueRefresh() {
        val separate = row.copy(id = "$address|tv|locked", items = listOf(first))
        val group = LiveStationBoard(listOf(separate)).rows.single()
        val rules = LivePlaylistLocks().toggleGroup(group)
        fun admitted(rows: List<Catalog>, locks: LivePlaylistLocks = rules): List<MetaItem> {
            val policy = LiveLockRules(playlists = mapOf(layout to locks))
            val filtered = LiveStationBoard(rows, emptyMap(), false, locks = policy)
            return available(filtered, rows).choices().values.map { it.listing.item }
        }
        assertEquals(listOf(second), admitted(listOf(row, separate)))
        assertTrue(admitted(listOf(row, separate.copy(items = listOf(second)))).isEmpty())
        assertTrue(admitted(listOf(row, separate.copy(hasNextPage = true))).isEmpty())
        assertTrue(admitted(listOf(row)).isEmpty())
        assertEquals(listOf(second), admitted(listOf(row), LivePlaylistLocks().toggleChannel(live.channels.first())))
        val missing = LiveStationBoard(listOf(row), emptyMap(), false, locks = LiveLockRules(unavailable = true))
        assertTrue(available(missing).choices().isEmpty())
    }

    @Test fun viewingDoesNotRequireRecordingRightsAndStillRejectsViewingDenials() {
        val source = installation()
        fun policy(key: String, flag: Boolean): InstalledAddon {
            val descriptor = JSONObject(source.rawDescriptorJson)
            descriptor.getJSONObject("manifest").put(key, flag)
            return source.copy(rawDescriptorJson = descriptor.toString())
        }
        assertEquals(2, available(installed = listOf(policy("canRecord", false))).choices().size)
        assertTrue(available(installed = listOf(policy("hidden", true))).choices().isEmpty())
    }
}
