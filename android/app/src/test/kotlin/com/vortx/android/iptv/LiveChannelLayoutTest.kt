package com.vortx.android.iptv

import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlin.system.measureNanoTime
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class LiveChannelLayoutTest {
    private val a = MetaItem("one", MediaType.TV, "One", providerNumbers = setOf(71))
    private val b = MetaItem("two", MediaType.TV, "Two")
    private val c = MetaItem("three", MediaType.TV, "Three")
    private fun row(group: String, vararg items: MetaItem, token: String = "private") =
        Catalog("https://example.invalid/$token/manifest.json|tv|$group", group, items.toList(), type = "tv")
    private val rows = listOf(row("Main", a, b), row("Sports", b, c))
    private val original = LiveStationBoard(rows)
    private val source = original.playlists.keys.single()
    private val first = original.rows.first()
    private val second = original.rows.last()

    @Test fun hiddenGroupLeavesSharedMembershipAndExplicitHideWinsEverywhere() {
        val hidden = LiveChannelLayout().toggleGroup(first.id)
        val board = LiveStationBoard(rows, mapOf(source to hidden))
        assertEquals(listOf("Sports"), board.rows.map { it.title })
        assertEquals(listOf("two", "three"), board.channels.map { it.id })
        assertSame(b, board.saved(listOf("tv|one", "tv|two")).single().item)
        assertTrue(GuideBrowse.search(board.channels, emptyMap(), 0, "One", false).isEmpty())
        val saved = LiveReminder("tv|one", "One", "News", 100, 200)
        assertFalse(board.showsReminder(saved))
        assertFalse(board.showsReminder(saved.copy(channelKey = "tv|missing")))
        assertTrue(original.showsReminder(saved.copy(channelKey = "tv|missing")))
        val numbered = board.visibleNumbers(LiveChannelNumbers.lineup(board.allChannels))
        assertNull(numbered.byNumber[71])
        assertFalse(7 in numbered.prefixes)
        assertEquals(original.channels[1], numbered.byNumber[2])
        val noB = hidden.toggleChannel(original.channels[1].stationKey).toggleGroup(first.id)
        val restored = LiveStationBoard(rows, mapOf(source to noB))
        assertEquals(listOf("one", "three"), restored.channels.map { it.id })
        assertEquals(listOf(true to c), liveNeighbours(rows, a, restored))
        assertTrue(liveNeighbours(rows, b, restored).isEmpty())
        assertTrue(restored.rows.none { rail -> rail.items.any { it.item === b } })
    }

    @Test fun partialRefreshCannotExposeHiddenRemindersAndVisibleMembershipKeepsTheOriginalAction() {
        val station = first.items.first().channel
        val reminder = LiveReminder(station.key, station.name, "Evening programme", 100, 200,
            stationKey = station.stationKey)
        val alternate = a.copy(name = "Visible station")
        val layouts = listOf(LiveChannelLayout().toggleGroup(first.id),
            LiveChannelLayout().hideNew(true, listOf(second)))
        for (layout in layouts) {
            val choices = mapOf(source to layout)
            for (boardRows in listOf(rows, listOf(row("Main"), rows[1]), listOf(row("Main", b), rows[1]),
                    listOf(rows[1]))) {
                val partial = LiveStationBoard(boardRows, choices)
                assertNull(partial.reminderChannelName(reminder))
                assertFalse(partial.showsReminder(reminder))
                assertFalse(partial.showsReminder(reminder.copy(channelKey = "tv|one", stationKey = null)))
                assertTrue(partial.showsReminder(reminder.copy(channelKey = "tv|two", stationKey = null)))
            }
            val resumed = LiveStationBoard(listOf(rows[0], row("Sports", alternate)), choices)
            assertTrue(resumed.showsReminder(reminder))
            assertEquals("Visible station", resumed.reminderChannelName(reminder))
            assertEquals("One", reminder.channelName)
            val live = LiveTVPreferences(Storage(), "viewer", 0, owner = { "owner" })
            assertTrue(live.toggleReminder(reminder, 0))
            val due = LiveReminderPolicy.due(live.state.value.reminders, 120).first(resumed::showsReminder)
            assertSame(reminder, due)
            assertSame(alternate, live.watchReminder(due) { resumed.reminderTarget(due)?.item })
            assertTrue(live.state.value.reminders.isEmpty())
            assertTrue(live.toggleReminder(reminder, 0))
            live.dismissReminder(reminder)
            assertTrue(live.state.value.reminders.isEmpty())
        }
        val reordered = LiveStationBoard(listOf(rows[1]), mapOf(source to LiveChannelLayout(groupOrder = listOf(second.id))))
        assertTrue(reordered.showsReminder(reminder))
        assertEquals("One", reordered.reminderChannelName(reminder))
    }

    @Test fun sportsFilterUsesOnlyVisibleMembershipsWhileKeepingFullBoardVetoesAndNumbers() {
        fun sports(board: LiveStationBoard) =
            GuideBrowse.search(board.channels, emptyMap(), 0, "", true, GuideFilter.STATIONS).map { it.channel.id }
        assertEquals(listOf("two", "three"), sports(original))
        val hidden = LiveChannelLayout().toggleGroup(second.id)
        assertTrue(sports(LiveStationBoard(rows, mapOf(source to hidden))).isEmpty())
        val marked = b.copy(genres = listOf("Football"), liveScheduleDisabled = true, providerNumbers = setOf(74))
        val genres = listOf(rows[0], row("Featured", marked))
        val featured = LiveStationBoard(genres).rows.last()
        val onlyMain = LiveStationBoard(genres, mapOf(source to LiveChannelLayout().toggleGroup(featured.id)))
        assertTrue(sports(onlyMain).isEmpty())
        assertTrue(onlyMain.channels.last().scheduleDisabled)
        assertEquals(setOf(74), onlyMain.channels.last().providerNumbers)
        val veto = listOf(row("News", b), rows[1])
        val news = LiveStationBoard(veto)
        assertEquals(listOf("three"), sports(news))
        val onlySports = LiveStationBoard(veto, mapOf(source to LiveChannelLayout().hideNew(true, listOf(second))))
        assertEquals(listOf("two", "three"), sports(onlySports))
    }

    @Test fun hideNewGroupsOnlyAffectsThisSourceAndSupportsRevealingAndReset() {
        val layout = LiveChannelLayout().hideNew(true, original.rows)
        val added = rows + row("New", a.copy(id = "new")) + row("New", a.copy(id = "other"), token = "other")
        val board = LiveStationBoard(added, mapOf(source to layout))
        assertEquals(listOf("one", "two", "three", "other"), board.channels.map { it.id })
        val groups = board.playlists.getValue(source)
        val new = groups.last().id
        assertTrue(layout.groupHidden(new))
        val revealed = layout.toggleGroup(new)
        assertFalse(revealed.groupHidden(new))
        assertTrue(revealed.toggleGroup(new).groupHidden(new))
        assertFalse(revealed.hideNew(false, groups).groupHidden(guideDigest("later")))
        val all = groups.fold(revealed) { draft, group -> draft.toggleGroup(group.id) }
        val empty = LiveStationBoard(rows, mapOf(source to all))
        assertTrue(empty.rows.isEmpty() && empty.channels.isEmpty() && empty.byKey.isEmpty())
        assertEquals(2, empty.playlists.getValue(source).size)
        assertEquals(original.rows, LiveStationBoard(rows, mapOf(source to LiveChannelLayout())).rows)
    }

    @Test fun hidingOneProviderNeverRevivesAliasesOrAmbiguousZapTargets() {
        val duplicate = rows + row("Other", b.copy(name = "Other"), token = "other")
        val full = LiveStationBoard(duplicate)
        val other = full.playlists.keys.last()
        val board = LiveStationBoard(duplicate, mapOf(other to LiveChannelLayout().toggleGroup(full.rows.last().id)))
        assertNull(board.byKey["tv|two"])
        assertTrue(board.saved(listOf("tv|two")).isEmpty())
        assertFalse(board.channels[1].legacyAllowed)
        assertTrue(liveNeighbours(duplicate, a, board).isEmpty())
        assertFalse(board.showsReminder(LiveReminder("tv|two", "Other", "Game", 10, 20,
            stationKey = full.channels.last().stationKey)))
        assertTrue(LiveStationBoard(listOf(row("Bad", a, token = "a|b"))).playlists.isEmpty())
    }

    @Test fun orderIsLocalToItsGroupAndPlaylistWithNewItemsAppended() {
        val swap = LiveChannelLayout(groupOrder = listOf(second.id, first.id), channelOrder = mapOf(
            second.id to second.items.reversed().map { it.channel.stationKey }))
        val extra = row("Other", a.copy(id = "other"), token = "other")
        val mixed = listOf(rows[0], extra, row("Sports", b, c, a.copy(id = "late")))
        val board = LiveStationBoard(mixed, mapOf(source to swap))
        assertEquals(listOf("Sports", "Other", "Main"), board.rows.map { it.title })
        assertEquals(listOf("three", "two", "late", "other", "one"), board.channels.map { it.id })
        assertEquals(listOf(true to b), liveNeighbours(mixed, c, board))
        assertEquals(listOf("one", "two"), board.rows.last().items.map { it.item.id })
        assertEquals(original.channels, LiveStationBoard(rows).channels)
        val encoded = requireNotNull(swap.encode())
        assertEquals(swap, LiveChannelLayout.decode(encoded))
        assertNull(LiveChannelLayout().encode())
        assertNull(LiveChannelLayout.decode("""{"groups":["https://example.invalid/"]}"""))
        assertNull(LiveChannelLayout.decode("corrupt"))
    }

    private class Storage : LiveTVStorage {
        val fields = mutableMapOf<String, String>()
        var reads = 0
        var onRead: (String) -> Unit = {}
        override fun keys(prefix: String) = fields.keys.filterTo(mutableSetOf()) { it.startsWith(prefix) }
        override fun read(key: String): String? { reads++; onRead(key); return fields[key] }
        override fun write(key: String, value: String?) {
            if (value == null) fields.remove(key) else fields[key] = value
        }
        override fun clear() = fields.clear()
    }

    @Test fun exhaustedPlaylistCanDisappearWithoutDisclosingItsRemindersOnAnotherPlaylist() {
        val store = Storage()
        val owner = ContinueWatchingOwner("viewer", "slot", "account.alpha", true, 1)
        fun memory() = LiveTVPreferences(store, owner.profileId, owner = { "alpha" })
        val live = memory()
        val station = first.items.first().channel
        val reminder = LiveReminder(station.key, station.name, "Evening", 100, 200, stationKey = station.stationKey)
        val other = row("Other", c, token = "other")
        val otherOnly = listOf(other)
        val both = listOf(rows.first(), other)
        val orderOnly = LiveChannelLayout(groupOrder = listOf(first.id))
        fun save(layout: LiveChannelLayout) {
            assertTrue(live.saveChannelLayout(live.state.value, owner, source, layout) { true })
        }
        fun board(visible: List<Catalog>): LiveStationBoard {
            // A cold reload cannot rely on remembering the previous in-memory board.
            val fresh = memory()
            return requireNotNull(fresh.stationBoard(visible, fresh.state.value, owner) { true })
        }
        assertTrue(board(otherOnly).showsReminder(reminder))
        save(orderOnly)
        assertTrue(board(otherOnly).showsReminder(reminder))
        for (choice in listOf(LiveChannelLayout().toggleGroup(first.id),
            LiveChannelLayout().toggleChannel(station.stationKey), LiveChannelLayout().hideNew(true, listOf(second)))) {
            save(choice)
            assertFalse(board(both).showsReminder(reminder))
            val partial = board(otherOnly)
            assertFalse(partial.showsReminder(reminder))
            assertNull(partial.reminderChannelName(reminder))
            assertNull(partial.reminderTarget(reminder))
            assertEquals(listOf(c.id), partial.channels.map { it.id })
            assertFalse(source in partial.playlists)
            assertTrue(partial.layouts.isEmpty())
            val visible = partial.channels.single()
            assertTrue(partial.showsReminder(reminder.copy(channelKey = visible.key, stationKey = visible.stationKey)))
        }
        val selected = live.state.value
        val unavailable = owner.copy(accountSlot = "different")
        val accessed = mutableListOf<String>()
        store.onRead = { accessed += it }
        assertTrue(requireNotNull(live.stationBoard(otherOnly, selected, unavailable) { true }).showsReminder(reminder))
        val privateSlot = store.fields.keys.single { it.startsWith("vortx.live.layout.") }
        assertFalse(privateSlot in accessed)
        live.bind("other")
        val sibling = owner.copy(profileId = "other")
        assertTrue(requireNotNull(live.stationBoard(otherOnly, live.state.value, sibling) { true }).showsReminder(reminder))
        assertFalse(privateSlot in accessed)
        assertNull(live.stationBoard(otherOnly, selected, owner) { true })
        live.bind(owner.profileId)
        var valid = true
        store.onRead = { if (it == privateSlot) valid = false }
        assertNull(live.stationBoard(otherOnly, live.state.value, owner) { valid })
        store.onRead = {}
        save(LiveChannelLayout())
        assertTrue(board(otherOnly).showsReminder(reminder))
    }

    @Test fun staleViewerBoardOrEditorCannotReadOrOverwriteAndRemovalForgetsOnlyThisProfile() {
        var owner: String? = "account-name"
        val store = Storage()
        val pub = ContinueWatchingOwner("profile-name", "slot", "account.account-name", true, 3)
        val live = LiveTVPreferences(store, pub.profileId, owner = { owner })
        val initial = live.state.value
        val layout = LiveChannelLayout().toggleGroup(first.id).toggleChannel(original.channels[0].stationKey)
        val reads = store.reads
        assertNull(live.channelLayout(initial, pub, source) { false })
        assertNull(live.channelLayout(initial, pub.copy(principal = "account.other"), source) { true })
        assertEquals(reads, store.reads)
        assertFalse(live.saveChannelLayout(initial, pub, source, layout) { false })
        assertTrue(live.saveChannelLayout(initial, pub, source, layout) { true })
        assertFalse(live.saveChannelLayout(initial, pub, source, LiveChannelLayout()) { true })
        assertFalse(store.fields.toString().contains(Regex("https:|private|Main|one|profile-name|account-name|slot")))
        val current = live.state.value
        assertEquals(layout, live.channelLayout(current, pub, source) { true })
        assertEquals(LiveChannelLayout(), live.channelLayout(current, pub, guideDigest("unrelated")) { true })
        assertEquals(LiveChannelLayout(), live.channelLayout(current, pub.copy(accountSlot = "unrelated"), source) { true })
        val before = store.fields.toMap()
        store.onRead = { owner = null }
        assertNull(live.channelLayout(current, pub, source) { true })
        assertFalse(live.saveChannelLayout(current, pub, source, LiveChannelLayout()) { true })
        assertEquals(before, store.fields)
        store.onRead = {}
        owner = "account-name"
        live.bind("second")
        val other = pub.copy(profileId = "second")
        assertEquals(LiveChannelLayout(), live.channelLayout(live.state.value, other, source) { true })
        assertTrue(live.saveChannelLayout(live.state.value, other, source, layout) { true })
        live.bind(pub.profileId)
        assertFalse(live.saveChannelLayout(current, pub, source, LiveChannelLayout()) { true })
        assertEquals(layout, live.channelLayout(live.state.value, pub, source) { true })
        live.forgetProfile(pub.profileId)
        assertEquals(LiveChannelLayout(), live.channelLayout(live.state.value, pub, source) { true })
        live.bind("second")
        assertEquals(layout, live.channelLayout(live.state.value, other, source) { true })
        assertTrue(live.saveChannelLayout(live.state.value, other, source, LiveChannelLayout()) { true })
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), store.fields.keys)
    }

    @Test fun visibleMembershipOwnsDisplayMetadataEvenWhenTheHiddenRowCameFirst() {
        val alternate = a.copy(name = "Coast", logo = "alternate", providerNumbers = emptySet())
        val mixed = listOf(row("Main", a.copy(liveScheduleDisabled = true)), row("Sports", alternate))
        val layout = LiveChannelLayout().toggleGroup(first.id)
        val board = LiveStationBoard(mixed, mapOf(source to layout))
        val channel = board.channels.single()
        assertSame(alternate, board.byKey.getValue(channel.key).item)
        assertEquals("Coast", channel.name)
        assertEquals("alternate", channel.logo)
        assertTrue(channel.scheduleDisabled)
        assertEquals("Coast", board.visibleNumbers(LiveChannelNumbers.lineup(board.allChannels)).byNumber[71]?.name)
        assertTrue(GuideBrowse.search(board.channels, emptyMap(), 0, "One", false).isEmpty())
        val malformed = rows.first().copy(type = "events", items = listOf(c))
        val unrelated = LiveStationBoard(listOf(rows.first(), malformed), mapOf(source to layout))
        assertEquals(listOf("three"), unrelated.channels.map { it.id })
        assertNull(unrelated.rows.single().source)
    }

    @Test fun resettingOrMovingEntriesRemainsLocalToTheEditedGroup() {
        val draft = LiveChannelLayout().move(null, listOf(first.id, second.id), 0, 1)
        val changed = draft.move(first.id, first.items.map { it.channel.stationKey }, 1, -1)
        assertEquals(listOf(second, first), changed.groups(original.rows))
        assertEquals(first.items.reversed(), changed.channels(first))
        assertEquals(second.items, changed.channels(second))
        assertSame(changed, changed.move(first.id, first.items.map { it.channel.stationKey }, 0, -1))
        val enabled = changed.hideNew(true, listOf(first))
        val disabled = enabled.hideNew(false, original.rows)
        assertTrue(disabled.groupHidden(second.id))
        assertFalse(disabled.groupHidden(guideDigest("later")))
        assertTrue(runCatching { changed.copy(hiddenChannels = setOf("not a digest")).encode() }.isFailure)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun aDelayedSaveAndNumberAssignmentCannotFollowAReplacementBoard() = runTest {
        val pub = ContinueWatchingOwner("viewer", "slot", "account.alpha", true, 1)
        val updates = MutableStateFlow(HomeUpdate(rows, profileId = pub.profileId, owner = pub))
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun homeUpdates() = updates
            override fun continueWatchingOwner() = pub
        }
        val vm = LiveViewModel(repo, backgroundScope)
        runCurrent()
        val published = vm.state.value
        val store = Storage()
        val live = LiveTVPreferences(store, pub.profileId, owner = { "alpha" })
        val initial = live.state.value
        val layout = LiveChannelLayout().toggleGroup(first.id)
        val current = { vm.isCurrentBoard(published, pub, initial.profileId) }
        assertTrue(current())
        updates.value = updates.value.copy(rows = listOf(row("Main", a, token = "changed")), sequence = 1)
        runCurrent()
        assertFalse(current())
        assertNull(live.channelLayout(initial, pub, source, current))
        assertFalse(live.saveChannelLayout(initial, pub, source, layout, current))
        assertEquals(setOf(LiveTVPreferences.OWNER_KEY), store.fields.keys)
        val replacement = vm.state.value
        val refreshed = LiveStationBoard(updates.value.rows)
        val replacementSource = refreshed.playlists.keys.single()
        val newLayout = LiveChannelLayout().toggleGroup(refreshed.rows.single().id)
        assertTrue(live.saveChannelLayout(initial, pub, replacementSource, newLayout) {
            vm.isCurrentBoard(replacement, pub, initial.profileId)
        })
        assertTrue(live.numbering(initial, original.channels).byNumber.isEmpty())
        assertFalse(store.fields.keys.any { it.startsWith(LiveTVPreferences.NUMBERS_KEY) })
    }

    @Test fun tenThousandChannelsRemainOrderedAndSearchableOffline() {
        val channels = List(10_000) { b.copy(id = "c$it", name = "Station $it") }
        val rows = listOf(row("Main", *channels.toTypedArray()))
        val raw = LiveStationBoard(rows)
        val layout = LiveChannelLayout(channelOrder = mapOf(first.id to raw.channels.asReversed().map { it.stationKey }),
            hiddenChannels = raw.channels.filterIndexed { i, _ -> i % 4 == 0 }.mapTo(mutableSetOf()) { it.stationKey })
        val encode = measureNanoTime { assertEquals(layout, LiveChannelLayout.decode(layout.encode())) }
        val project = measureNanoTime {
            val board = LiveStationBoard(rows, mapOf(source to layout))
            assertEquals(7_500, board.channels.size)
            assertSame(channels.last(), board.rows.single().items.first().item)
            assertEquals(listOf(true to channels[9_998]), liveNeighbours(rows, channels.last(), board))
            assertEquals(1, GuideBrowse.search(board.channels, emptyMap(), 0, "Station 9999", false).size)
        }
        println("10k stations, 2,500 hidden, reverse order: encode/decode ${encode / 1_000_000} ms, board + neighbours + search ${project / 1_000_000} ms")
    }
}
