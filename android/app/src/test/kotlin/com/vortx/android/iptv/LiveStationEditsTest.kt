package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveStationEditsTest {
    private val one = MetaItem("opaque-one", MediaType.TV, "UK | News", providerNumbers = setOf(71))
    private val two = MetaItem("opaque-two", MediaType.TV, "UK | Arts")
    private val three = MetaItem("opaque-three", MediaType.TV, "UK | Football")
    private fun group(id: String, vararg items: MetaItem, list: String = "private") =
        Catalog("https://example.invalid/$list/manifest.json|tv|$id", id, items.toList(), type = "tv")
    private val rows = listOf(group("Main", one, two), group("Extra", two, three))
    private val base = LiveStationBoard(rows)
    private val source = base.playlists.keys.single()
    private val first = base.rows[0].id
    private val next = base.rows[1].id
    private val a = base.channels[0].stationKey
    private val b = base.channels[1].stationKey
    private val c = base.channels[2].stationKey
    private val custom = guideDigest("custom")
    private val follow = guideDigest("follow")
    private val manual = LiveCustomGroup(custom, "Evening", members = listOf(c, a, b))
    private val linked = LiveCustomGroup(follow, "Around the clock", follow = first)
    private fun board(layout: LiveChannelLayout, catalogs: List<Catalog> = rows, choices: LiveStationChoices = LiveStationChoices()) =
        LiveStationBoard(catalogs, mapOf(source to layout), false, choices = choices)

    @Test fun aliasesApplyToSearchRecentsAndRemindersWithoutChangingStationIdentityOrSports() {
        val layout = LiveChannelLayout(channelNames = mapOf(a to "Local football", c to "News desk"),
            groupNames = mapOf(first to "Daily"), prefix = "uk |")
        val result = board(layout)
        assertEquals("Daily", result.rows.first().title)
        assertEquals(listOf("Local football", "Arts", "News desk"), result.channels.map { it.name })
        assertSame(one, result.byKey.getValue("station.$a").item)
        assertSame(two, result.saved(listOf("tv|opaque-two")).single().item)
        assertEquals("Arts", result.rows.last().items.first().channel.name)
        assertEquals(base.channels.map { it.stationKey }, result.channels.map { it.stationKey })
        assertEquals(base.channels.map(LiveGuidePolicy::metaUrl), result.channels.map(LiveGuidePolicy::metaUrl))
        assertEquals("Local football", result.reminderChannelName(LiveReminder("station.$a", "Old", "Show", 1, 2)))
        fun find(query: String, sports: Boolean = false) =
            GuideBrowse.search(result.channels, emptyMap(), 0, query, sports).map { it.channel.stationKey }
        assertEquals(listOf(a), find("local"))
        assertEquals(listOf(a), find("UK | News"))
        assertEquals(listOf(c), find("", sports = true))
        assertEquals(base.channels, board(LiveChannelLayout()).channels)
        assertEquals("UK |", layout.stripPrefix("UK |"))
        assertEquals("Mid UK | name", layout.stripPrefix("Mid UK | name"))
        assertEquals("Arts", layout.stripPrefix("UK | Arts"))
    }

    @Test fun manualAndFollowingGroupsAreDerivedOnlyFromCurrentlyVisibleMemberships() {
        val mixed = rows + group("Other", two.copy(name = "Unrelated"), list = "different")
        val layout = LiveChannelLayout(customGroups = listOf(manual, linked),
            groupOrder = listOf(custom, follow, next, first), channelOrder = mapOf(first to listOf(b, a)))
        val updated = board(layout, mixed)
        assertEquals(listOf(custom, follow, next, first), updated.rows.filter { it.source == source }.map { it.id })
        assertEquals(listOf(three, one, two), updated.rows.first().items.map { it.item })
        assertEquals(listOf(two, one), updated.rows[1].items.map { it.item })
        assertSame(three, updated.rows.first().items.first().item)
        assertFalse(updated.channels.single { it.stationKey == b }.legacyAllowed)
        val blocked = layout.toggleChannel(c).toggleGroup(first)
        val safe = board(blocked, mixed)
        assertEquals(listOf(b), safe.rows.first { it.id == custom }.items.map { it.channel.stationKey })
        assertTrue(safe.rows.none { it.id == follow })
        val fresh = two.copy(id = "fresh")
        val changed = board(layout, listOf(group("Main", one, fresh), rows[1]))
        assertEquals(listOf(one, fresh), changed.rows.first { it.id == follow }.items.map { it.item })
        assertTrue(changed.rows.first { it.id == custom }.items.none { it.item === fresh })
        val future = layout.hideNew(true, base.rows)
        val added = board(future, rows + group("Later", fresh))
        assertTrue(added.rows.any { it.id == custom })
        assertTrue(added.rows.none { it.title == "Later" })
    }

    @Test fun explicitNumbersReserveHiddenStationsAndReassignOnlyImplicitFallbacks() {
        val layout = LiveChannelLayout(stationNumbers = mapOf(a to 2, b to 208))
        assertTrue(base.canNumber(source, layout, a, 2))
        assertFalse(base.canNumber(source, layout, b, 71))
        assertFalse(base.canNumber(source, layout, c, 208))
        assertFalse(base.canNumber(source, layout, b, 10000))
        val original = LiveChannelNumbers.lineup(base.allChannels)
        val numbered = board(layout).visibleNumbers(original)
        assertEquals(a, numbered.byNumber[2]?.stationKey)
        assertEquals(b, numbered.byNumber[208]?.stationKey)
        assertEquals(setOf(2, 20), numbered.prefixes)
        assertEquals(3, numbered.byKey.values.toSet().size)
        assertEquals(71, original.byKey["station.$a"])
        val hidden = board(layout.toggleChannel(b)).visibleNumbers(original)
        assertNull(hidden.byNumber[208])
        assertTrue(hidden.prefixes.isEmpty())
        val claimed = rows + group("New", three.copy(id = "claim", providerNumbers = setOf(208)), list = "second")
        val conflict = board(layout, claimed)
        assertFalse(conflict.canNumber(source, layout, b, 208))
        val newNumbers = conflict.visibleNumbers(LiveChannelNumbers.lineup(conflict.allChannels))
        assertNull(newNumbers.byNumber[208])
        assertTrue(newNumbers.conflict)
        val absent = LiveStationBoard(claimed.takeLast(1), emptyMap(), false, absentNumbers = setOf(208))
        val reserved = absent.visibleNumbers(LiveChannelNumbers.lineup(absent.allChannels))
        assertNull(reserved.byNumber[208])
        assertTrue(reserved.conflict)
        val duplicate = LiveChannelNumbers.lineup(base.allChannels, overrides = listOf("station.$a" to 2, "station.$c" to 2))
        assertNull(duplicate.byNumber[2])
        assertTrue(duplicate.conflict)
        val displaced = board(LiveChannelLayout(stationNumbers = mapOf(a to 2))).visibleNumbers(original)
        assertEquals(a, displaced.byNumber[2]?.stationKey)
        assertNotEquals(2, displaced.byKey["station.$b"])
        assertEquals(original.byKey, board(LiveChannelLayout()).visibleNumbers(original).byKey)
    }

    @Test fun namesAndEncodedChoicesAreBoundedAndCannotContainAddressesOrRawKeys() {
        val layout = LiveChannelLayout(customGroups = listOf(manual, linked), channelNames = mapOf(a to "Local"),
            groupNames = mapOf(first to "Daily"), stationNumbers = mapOf(a to 234), prefix = "UK |")
        val encoded = requireNotNull(layout.encode())
        assertEquals(layout, LiveChannelLayout.decode(encoded))
        assertFalse(encoded.contains(Regex("opaque|example|https|private|Football|News|Main")))
        assertNull(LiveChannelLayout().encode())
        assertEquals(LiveChannelLayout(), LiveChannelLayout.decode(
            """{"version":1,"groups":[],"channels":[],"order":[],"within":{}}"""))
        fun rejects(invalid: LiveChannelLayout) = assertTrue(runCatching { invalid.encode() }.isFailure)
        for (bad in listOf("", "   ", "a".repeat(81), "see https://invalid.example", "a\nb", "x\u202ey", "rtsp://secret")) {
            rejects(layout.copy(channelNames = mapOf(a to bad)))
        }
        rejects(layout.copy(channelNames = mapOf("raw-id" to "Station")))
        rejects(layout.copy(stationNumbers = mapOf(a to 8, b to 8)))
        rejects(layout.copy(stationNumbers = mapOf(a to 0)))
        rejects(layout.copy(customGroups = listOf(manual, linked.copy(title = "EVENING"))))
        rejects(layout.copy(customGroups = listOf(linked.copy(follow = custom), manual)))
        rejects(layout.copy(customGroups = listOf(manual.copy(members = listOf(a, a)))))
        rejects(layout.copy(customGroups = listOf(linked.copy(members = listOf(a)))))
        assertNull(LiveChannelLayout.decode(JSONObject(encoded).put("version", 95).toString()))
        assertFalse(layout.labelAvailable(base.rows, "daily", group = next))
        assertFalse(layout.labelAvailable(base.rows, "local", station = b))
        assertFalse(layout.labelAvailable(base.rows, "arts", station = c))
        assertTrue(layout.labelAvailable(base.rows, "Local", station = a))
    }

    @Test fun batchChangesCanBeUndoneAndUnavailableMembersSurviveVisibleMoves() {
        val initial = LiveChannelLayout(customGroups = listOf(manual, linked)).hideNew(true, listOf(base.rows.first()))
        val start = LiveStationDraft(initial, LiveStationChoices(home = LiveHomeGroup(source, custom)))
        val hidden = start.copy(layout = initial.visibility(setOf(a, b), groups = false, hide = true))
        val history = LiveStationHistory(start).change(hidden)
        assertEquals(setOf(a, b), history.now.layout.hiddenChannels)
        assertEquals(start, history.undo().now)
        assertFalse(history.now.layout.visibility(setOf(next), groups = true, hide = false).groupHidden(next))
        assertEquals(listOf(a, c, b), manual.withVisibleMembers(setOf(a, c), listOf(a, c)).members)
        assertEquals(listOf(c, b), manual.withVisibleMembers(setOf(a, c), listOf(c)).members)
        val removed = start.deleteGroup(source, custom)
        assertNull(removed.choices.home)
        assertEquals(listOf(linked), removed.layout.customGroups)
        assertEquals(LiveStationDraft(LiveChannelLayout(), LiveStationChoices()), start.reset(source))
        assertEquals(start.choices.home, start.reset(guideDigest("other")).choices.home)
    }

    @Test fun homeAndFavouritesRespectVisibilityEligibilityAndViewerSelection() {
        val choices = LiveStationChoices(LiveHomeGroup(source, custom), listOf(c, a, b))
        val layout = LiveChannelLayout(customGroups = listOf(manual))
        val result = board(layout, choices = choices)
        val keys = base.channels.map { it.key }
        assertEquals(listOf(c, a, b), result.favourites(keys).map { it.channel.stationKey })
        assertEquals(listOf(c, b), result.favouriteChannels(result.channels.drop(1), keys).map { it.stationKey })
        assertEquals(keys, result.saved(keys).map { it.channel.key })
        assertEquals("Evening", result.homeRow?.title)
        assertTrue(board(layout.toggleChannel(b), choices = choices).homeRow!!.items.none { it.item === two })
        assertNull(board(layout.toggleGroup(custom), choices = choices).homeRow)
        assertNull(board(layout.toggleGroup(first).toggleGroup(next), choices = choices).homeRow)
        assertNull(board(layout, choices = choices.copy(home = LiveHomeGroup(guideDigest("other"), custom))).homeRow)
        assertNull(board(layout).homeRow)
        assertEquals(choices, LiveStationChoices.decode(choices.encode()))
        assertNull(LiveStationChoices.decode("broken"))
        val nonStation = two.copy(type = MediaType.MOVIE)
        val other = board(layout, listOf(group("Main", nonStation)), choices.copy(home = LiveHomeGroup(source, first)))
        assertNull(other.homeRow)
    }

    private class Store : LiveTVStorage {
        val entries = mutableMapOf<String, String>()
        var fail = false
        var readFailed = false
        override fun keys(prefix: String) = entries.keys.filterTo(mutableSetOf()) { it.startsWith(prefix) }
        override fun read(key: String): String? {
            check(!readFailed) { "storage unavailable" }
            return entries[key]
        }
        override fun write(key: String, value: String?) {
            if (fail) error("storage unavailable")
            if (value == null) entries.remove(key) else entries[key] = value
        }
        override fun clear() = entries.clear()
    }

    @Test fun editorSavesOneViewerOnlyAndHonoursFailureStaleBoardsAndDeletion() {
        val owner = ContinueWatchingOwner("profile", "slot", "account.viewer", true, 1)
        val store = Store()
        fun memory() = LiveTVPreferences(store, owner.profileId, owner = { "viewer" })
        val live = memory()
        val current = live.state.value
        val layout = LiveChannelLayout(channelNames = mapOf(a to "Local"), stationNumbers = mapOf(a to 555))
        val choices = LiveStationChoices(LiveHomeGroup(source, first), listOf(c, b))
        val change = LiveStationDraft(layout, choices)
        store.fail = true
        assertFalse(live.saveStationEdits(current, owner, source, change) { true })
        assertSame(current, live.state.value)
        store.fail = false
        assertFalse(live.saveStationEdits(current, owner, source, change) { false })
        assertTrue(live.saveStationEdits(current, owner, source, change) { true })
        assertFalse(live.saveStationEdits(current, owner, source, change.reset(source)) { true })
        assertFalse(store.entries.toString().contains(Regex("https|opaque|private|account.viewer|profile|slot")))
        val fresh = memory()
        val renewed = fresh.state.value
        val result = requireNotNull(fresh.stationBoard(rows, renewed, owner) { true })
        assertEquals("Local", result.homeRow?.items?.first()?.channel?.name)
        assertEquals(choices, result.choices)
        assertNull(fresh.stationBoard(rows, renewed, owner.copy(accountSlot = "other")) { true }?.homeRow)
        val missing = requireNotNull(fresh.stationBoard(listOf(group("Other", three, list = "other")), renewed, owner) { true })
        assertFalse(missing.canNumber(missing.playlists.keys.single(), LiveChannelLayout(), missing.channels.single().stationKey, 555))
        fresh.forgetProfile(owner.profileId)
        assertNull(fresh.stationBoard(rows, renewed, owner) { true })
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), store.entries.keys)
    }

    @Test fun onlyNumbersThatCanBeAppliedMayBeAssigned() {
        val ambiguous = one.copy(providerNumbers = setOf(71, 72))
        val board = LiveStationBoard(listOf(group("Main", ambiguous, two)))
        val draft = LiveChannelLayout()
        assertFalse(board.canNumber(source, draft, a, 71))
        assertTrue(board.canNumber(source, draft, a, 135))
        assertFalse(board.canNumber(source, draft, c, 135))
        assertFalse(board.canNumber(guideDigest("other"), draft, a, 135))
    }

    @Test fun unreadableSavedChoicesKeepTheLineupHiddenUntilExplicitReset() {
        val owner = ContinueWatchingOwner("profile", "slot", "account.viewer", true, 1)
        val store = Store()
        val live = LiveTVPreferences(store, owner.profileId, owner = { "viewer" })
        val chosen = LiveStationChoices(home = LiveHomeGroup(source, first))
        val change = LiveStationDraft(LiveChannelLayout(hiddenChannels = setOf(a)), chosen)
        assertTrue(live.saveStationEdits(live.state.value, owner, source, change) { true })
        val key = store.entries.keys.single { it.startsWith("vortx.live.layout.") && !it.endsWith(".stations") }
        store.entries[key] = "broken"
        val restricted = requireNotNull(live.stationBoard(rows, live.state.value, owner) { true })
        assertTrue(restricted.rows.isEmpty())
        assertNull(restricted.homeRow)
        assertTrue(live.saveStationEdits(live.state.value, owner, source, change.reset(source)) { true })
        assertEquals(base.rows, live.stationBoard(rows, live.state.value, owner) { true }?.rows)
    }

    @Test fun guideSearchMatchesOnlyTheActiveVisibleStationNumber() {
        val layout = LiveChannelLayout(stationNumbers = mapOf(a to 351, c to 530)).toggleChannel(c)
        val visible = board(layout)
        val numbers = visible.visibleNumbers(LiveChannelNumbers.lineup(visible.allChannels))
        fun find(query: String) = GuideBrowse.search(visible.channels, emptyMap(), 0, query, false,
            GuideFilter.STATIONS, numbers = numbers.byKey).map { it.channel.stationKey }
        assertEquals(listOf(a), find("351"))
        assertTrue(find("71").isEmpty())
        assertTrue(find("530").isEmpty())
        assertTrue(find("35").isEmpty())
    }

    @Test fun partialSearchCannotInventAnAutomaticOrProviderNumberBeforeLiveConfirmsIt() {
        val partial = LiveStationBoard(rows, emptyMap(), false, searchProjection = true)
        val defaults = LiveChannelNumbers.lineup(partial.allChannels)
        val numberless = partial.visibleNumbers(defaults)
        assertTrue(numberless.byNumber.isEmpty())
        assertTrue(numberless.byKey.isEmpty())
        assertTrue(numberless.prefixes.isEmpty())
        val explicit = LiveStationBoard(rows, mapOf(source to LiveChannelLayout(stationNumbers = mapOf(a to 651))),
            false, searchProjection = true)
        assertEquals(mapOf("station.$a" to 651), explicit.visibleNumbers(defaults).byKey)
    }

    @Test fun searchCanUseOnlyNumbersConfirmedByThisViewerAndNeverRewritesTheLineup() {
        val owner = ContinueWatchingOwner("profile", "slot", "account.viewer", true, 1)
        val store = Store()
        val live = LiveTVPreferences(store, owner.profileId, owner = { "viewer" })
        val expected = live.state.value
        val list = listOf(group("Main", two))
        val other = group("Elsewhere", one.copy(providerNumbers = setOf(1)), list = "other")
        val search = requireNotNull(live.stationBoard(list, expected, owner, searchProjection = true) { true })
        val initial = store.entries.toMap()
        assertTrue(live.boardNumbers(expected, search) { true }.byKey.isEmpty())
        assertEquals(initial, store.entries)
        val full = requireNotNull(live.stationBoard(list + other, expected, owner) { true })
        val confirmed = live.boardNumbers(expected, full) { true }
        val saved = store.entries.toMap()
        assertEquals(2, confirmed.byKey["station.$b"])
        assertEquals(mapOf("station.$b" to 2), live.boardNumbers(expected, search) { true }.byKey)
        val sibling = requireNotNull(live.stationBoard(list, expected, owner.copy(accountSlot = "other"),
            searchProjection = true) { true })
        assertTrue(live.boardNumbers(expected, sibling) { true }.byKey.isEmpty())
        assertEquals(saved, store.entries)
        live.bind("other")
        assertTrue(live.boardNumbers(expected, search) { true }.byKey.isEmpty())
    }

    @Test fun storageUnavailableCannotShowAHiddenStationOrTuneANewNumber() {
        val owner = ContinueWatchingOwner("profile", "slot", "account.viewer", true, 1)
        val store = Store()
        val live = LiveTVPreferences(store, owner.profileId, owner = { "viewer" })
        store.readFailed = true
        assertNull(live.stationBoard(rows, live.state.value, owner) { true })
        assertTrue(live.numbering(live.state.value, base.allChannels).byNumber.isEmpty())
        store.readFailed = false
        assertEquals(base.rows, live.stationBoard(rows, live.state.value, owner) { true }?.rows)
    }

    @Test fun manyFollowersReuseTheSameVisibleOrderedListings() {
        val groups = List(MAX_STATION_GROUPS) { linked.copy(id = guideDigest("follow$it"), title = "Local $it") }
        val layout = LiveChannelLayout(customGroups = groups, hiddenChannels = setOf(b), channelNames = mapOf(a to "Daily"))
        val followers = board(layout).rows.drop(2)
        assertEquals(MAX_STATION_GROUPS, followers.size)
        assertEquals("Daily", followers.first().items.single().channel.name)
        assertTrue(followers.all { it.items === followers.first().items })
    }
}
