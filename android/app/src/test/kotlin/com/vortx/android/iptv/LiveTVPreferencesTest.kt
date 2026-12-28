package com.vortx.android.iptv

import android.view.KeyEvent
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** Live TV memory, the same cases as Apple `LiveTVPreferencesTests` and the web `liveGuide.test.mjs`. */
class LiveTVPreferencesTest {
    private fun channel(id: String, name: String, type: String = "tv") =
        LiveGuideChannel(id, type, name, null, "https://a.example/manifest.json")

    private class MemoryStorage : LiveTVStorage {
        val values = linkedMapOf<String, String>()
        override fun read(key: String): String? = values[key]
        override fun write(key: String, value: String?) {
            if (value == null) values.remove(key) else values[key] = value
        }
        override fun clear() = values.clear()
    }

    /** The store for one account that the session manager confirmed as the device owner. */
    private fun prefs(storage: LiveTVStorage, profile: String, nowMs: Long) =
        LiveTVPreferences(storage, profile, nowMs, owner = { "account-a" })

    @Test fun `a queued player step cannot file a recent after a profile was switched away and back`() {
        val live = prefs(MemoryStorage(), "one", 100)
        val original = live.state.value
        assertTrue(live.recordOpened(original, "tv|first"))
        live.bind("two")
        assertFalse(live.recordOpened(original, "tv|second"))
        assertTrue(live.state.value.recents.isEmpty())
        live.bind("one")
        assertFalse(live.recordOpened(original, "tv|second"))
        assertEquals(listOf("tv|first"), live.state.value.recents)
    }

    @Test fun `favourites keep their order, toggle off and stay bounded`() {
        assertTrue(channel("1", "One").key.matches(Regex("station[.][0-9a-f]{64}")))
        assertEquals("channel|x", LiveChannelKey.make("channel", "x"))
        val favourites = LiveTVLibraryPolicy.toggled("tv|2", LiveTVLibraryPolicy.toggled("tv|1", emptyList()))
        assertEquals(listOf("tv|1", "tv|2"), favourites)
        assertEquals(listOf("tv|2"), LiveTVLibraryPolicy.toggled("tv|1", favourites))
        val full = (0 until LiveTVLibraryPolicy.FAVOURITE_LIMIT).map { "tv|$it" }
        val overflow = LiveTVLibraryPolicy.toggled("tv|new", full)
        assertEquals(LiveTVLibraryPolicy.FAVOURITE_LIMIT, overflow.size)
        assertEquals("tv|new", overflow.last())
        assertEquals("tv|1", overflow.first())
    }

    @Test fun `recents keep the last ten and the previous channel flips`() {
        var recents = emptyList<String>()
        for (index in 1..12) recents = LiveTVLibraryPolicy.opened("tv|$index", recents)
        assertEquals(10, recents.size)
        assertEquals("tv|12", recents.first())
        assertEquals("tv|3", recents.last())
        recents = LiveTVLibraryPolicy.opened("tv|5", recents)
        assertEquals("tv|5", recents.first())
        assertEquals(1, recents.count { it == "tv|5" })
        assertEquals(10, recents.size)
        assertEquals("tv|12", LiveTVLibraryPolicy.previous(recents))
        assertNull(LiveTVLibraryPolicy.previous(listOf("tv|1")))
        assertNull(LiveTVLibraryPolicy.previous(emptyList()))
        var flip = listOf("tv|a", "tv|b")
        flip = LiveTVLibraryPolicy.opened(LiveTVLibraryPolicy.previous(flip)!!, flip)
        assertEquals(listOf("tv|b", "tv|a"), flip)
        assertEquals("tv|a", LiveTVLibraryPolicy.previous(flip))
        val channels = listOf(channel("1", "One"), channel("2", "Two"), channel("3", "Three"))
        assertEquals(listOf("Three", "One"), LiveTVLibraryPolicy.channels(listOf("tv|3", "tv|gone", "tv|1"), channels).map { it.name })
    }

    @Test fun `channel numbers are list positions and typing is ready as soon as it can be`() {
        val channels = (1..25).map { channel("$it", "Channel $it") }
        val numbers = LiveChannelNumbers.numbers(channels)
        assertEquals(1, numbers[channels.first().key])
        assertEquals(25, numbers[channels.last().key])
        assertEquals("Channel 7", LiveChannelNumbers.channel(7, channels)?.name)
        assertNull(LiveChannelNumbers.channel(0, channels))
        assertNull(LiveChannelNumbers.channel(26, channels))

        val start = 1_800_000_000_000L
        var (entry, step) = LiveChannelNumberEntry().type(2, start, 25)
        assertEquals("a 2 waits because 20 to 25 could follow", LiveChannelNumberEntry.Step.Waiting, step)
        assertEquals("2", entry.digits)
        val second = entry.type(1, start + 400, 25)
        assertEquals(LiveChannelNumberEntry.Step.Ready(21), second.second)
        assertEquals(LiveChannelNumberEntry.Step.Ready(3), LiveChannelNumberEntry().type(3, start, 25).second)
        val twenty = LiveChannelNumberEntry().type(2, start, 20)
        assertEquals("with exactly 20 channels a 2 waits, because 20 is still a channel",
            LiveChannelNumberEntry.Step.Waiting, twenty.second)
        assertEquals("and the 0 that makes 20 is ready at once",
            LiveChannelNumberEntry.Step.Ready(20), twenty.first.type(0, start, 20).second)
        assertEquals(LiveChannelNumberEntry.Step.Ready(3), LiveChannelNumberEntry().type(3, start, 20).second)

        entry = LiveChannelNumberEntry().type(1, start, 250).first
        assertFalse(entry.isDue(start + 1_000))
        assertTrue(entry.isDue(start + LiveChannelNumberEntry.TIMEOUT_MS))
        entry = entry.type(4, start + 1_000, 250).first
        assertFalse("each digit restarts the pause", entry.isDue(start + 1_000 + LiveChannelNumberEntry.TIMEOUT_MS - 100))
        entry = entry.deleteLast()
        assertEquals("1", entry.digits)
        assertEquals(1, entry.number)
        entry = entry.deleteLast()
        assertFalse(entry.isActive)
        assertNull(entry.number)

        entry = LiveChannelNumberEntry().type(0, start, 25).first
        assertEquals("a leading zero waits for the real number", "0", entry.digits)
        assertEquals(LiveChannelNumberEntry.Step.Ready(5), entry.type(5, start, 25).second)
        var long = LiveChannelNumberEntry()
        for (digit in listOf(1, 0, 0, 0)) long = long.type(digit, start, 99_999).first
        assertEquals("1000", long.digits)
        val fifth = long.type(1, start, 99_999)
        assertEquals("a fifth digit starts over", "1", fifth.first.digits)
        assertEquals(LiveChannelNumberEntry.Step.Waiting, fifth.second)
    }

    @Test fun `remote number keys map to digits and the rest do not`() {
        assertEquals(0, LiveChannelKeys.digit(KeyEvent.KEYCODE_0))
        assertEquals(9, LiveChannelKeys.digit(KeyEvent.KEYCODE_9))
        assertEquals(7, LiveChannelKeys.digit(KeyEvent.KEYCODE_NUMPAD_7))
        assertNull(LiveChannelKeys.digit(KeyEvent.KEYCODE_DPAD_CENTER))
        assertNull(LiveChannelKeys.digit(KeyEvent.KEYCODE_A))
    }

    @Test fun `reminders sort, toggle, fall due and stay bounded`() {
        val now = 1_800_000_000_000L
        fun reminder(key: String, startMinutes: Long, length: Long = 60, title: String = "Show") =
            LiveReminder(key, "One", title, now + startMinutes * 60_000, now + (startMinutes + length) * 60_000)
        val soon = reminder("tv|1", 30, title = "Soon")
        val later = reminder("tv|2", 90, title = "Later")
        val list = LiveReminderPolicy.toggled(soon, LiveReminderPolicy.toggled(later, emptyList(), now), now)
        assertEquals(listOf("Soon", "Later"), list.map { it.title })
        assertEquals(listOf("Later"), LiveReminderPolicy.toggled(reminder("tv|1", 30, title = "Renamed"), list, now).map { it.title })
        assertEquals("tv|1@1800001800", soon.id)

        val programme = LiveGuideProgramme("p", "P", now + 60_000, now + 3_600_000, null)
        assertTrue(LiveReminderPolicy.canRemind(programme, now))
        assertFalse(LiveReminderPolicy.canRemind(programme, now + 60_000))

        val lead = LiveReminderPolicy.LEAD_TIME_MS
        assertTrue(LiveReminderPolicy.due(list, now + 30 * 60_000 - lead - 1).isEmpty())
        assertEquals(listOf("Soon"), LiveReminderPolicy.due(list, now + 30 * 60_000 - lead).map { it.title })
        assertEquals(listOf("Soon"), LiveReminderPolicy.due(list, now + 87 * 60_000).map { it.title })
        assertEquals(listOf("Later"), LiveReminderPolicy.due(list, now + 90 * 60_000).map { it.title })
        assertEquals(listOf("Soon", "Later"), LiveReminderPolicy.due(list, now + 90 * 60_000 - lead).map { it.title })
        assertEquals(now + 30 * 60_000 - lead, LiveReminderPolicy.nextWake(list, now))
        assertEquals(now + 90 * 60_000 - lead, LiveReminderPolicy.nextWake(list, now + 30 * 60_000))
        assertEquals(listOf("Later"), LiveReminderPolicy.pruned(list, now + 91 * 60_000).map { it.title })

        var many = emptyList<LiveReminder>()
        for (index in 0 until LiveReminderPolicy.LIMIT + 5) many = LiveReminderPolicy.toggled(reminder("tv|$index", 10L + index), many, now)
        assertEquals(LiveReminderPolicy.LIMIT, many.size)
        assertEquals("tv|0", many.first().channelKey)

        val stored = JSONArray(LiveReminderPolicy.encode(listOf(soon))).getJSONObject(0)
        assertEquals("tv|1", stored.getString("channel"))
        assertEquals(1_800_001_800L, stored.getLong("start"))
        assertEquals(1_800_005_400L, stored.getLong("end"))
        assertEquals(listOf(soon), LiveReminderPolicy.decode(LiveReminderPolicy.encode(listOf(soon))))
        assertTrue(LiveReminderPolicy.decode("nope").isEmpty())
        assertTrue(LiveReminderPolicy.decode(null).isEmpty())
        // A record written by Apple or the web (start and end as whole seconds) reads the same.
        val foreign = JSONArray().put(JSONObject().put("channel", "tv|9").put("channelName", "Nine").put("title", "Film")
            .put("start", 1_800_000_600L).put("end", 1_800_004_200L)).toString()
        assertEquals(LiveReminder("tv|9", "Nine", "Film", 1_800_000_600_000L, 1_800_004_200_000L), LiveReminderPolicy.decode(foreign).single())
    }

    @Test fun `the store keeps each profile's channels under its own keys`() {
        val storage = MemoryStorage()
        val now = 1_800_000_000_000L
        val prefs = prefs(storage, "A", now)
        prefs.toggleFavourite("tv|1")
        prefs.recordOpened("tv|1")
        prefs.recordOpened("tv|2")
        assertTrue(prefs.isFavourite("tv|1"))
        assertEquals("tv|1", prefs.state.value.previousKey)
        assertEquals(listOf("vortx.live.favorites.A", "vortx.live.recents.A"),
            storage.values.keys.filter { it != LiveTVPreferences.OWNER_KEY }.sorted())
        assertEquals(listOf("tv|2", "tv|1"), JSONArray(storage.values["vortx.live.recents.A"]).let { a -> (0 until a.length()).map { a.getString(it) } })

        prefs.bind("B", now)
        assertTrue(prefs.state.value.favourites.isEmpty())
        assertTrue(prefs.state.value.recents.isEmpty())
        assertNull(prefs.state.value.previousKey)
        prefs.recordOpened("tv|9")
        prefs.bind("A", now)
        assertEquals(listOf("tv|2", "tv|1"), prefs.state.value.recents)
        assertTrue(prefs.isFavourite("tv|1"))

        val reminder = LiveReminder("tv|1", "One", "News", now + 600_000, now + 4_200_000)
        prefs.toggleReminder(reminder, now)
        assertTrue(prefs.hasReminder("tv|1", reminder.startMs))
        assertNotNull(storage.values["vortx.live.reminders.A"])
        assertEquals(listOf(reminder), prefs.dueReminders(now + 600_000 - LiveReminderPolicy.LEAD_TIME_MS))
        prefs.dismissReminder(reminder)
        assertTrue(prefs.state.value.reminders.isEmpty())
        assertNull("an empty list leaves no key behind", storage.values["vortx.live.reminders.A"])
        prefs.toggleFavourite("tv|1")
        assertTrue(prefs.state.value.favourites.isEmpty())
        assertNull("taking out the last favourite leaves no key behind", storage.values["vortx.live.favorites.A"])

        storage.values["vortx.live.reminders.A"] = LiveReminderPolicy.encode(listOf(reminder))
        assertTrue("a finished programme's reminder is dropped on load", prefs(storage, "A", now + 5_000_000).state.value.reminders.isEmpty())
        storage.values["vortx.live.favorites.A"] = "{broken"
        assertTrue(prefs(storage, "A", now).state.value.favourites.isEmpty())
    }

    @Test fun `a reminder's Watch opens the channel first and only then uses the reminder up`() {
        val storage = MemoryStorage()
        val now = 1_800_000_000_000L
        val prefs = prefs(storage, "A", now)
        val reminder = LiveReminder("tv|1", "One", "News", now + 600_000, now + 4_200_000)
        prefs.toggleReminder(reminder, now)
        val unlisted: String? = prefs.watchReminder(reminder) { null }
        assertNull("a channel that is not listed right now opens nothing", unlisted)
        assertTrue("and the reminder is kept", prefs.hasReminder("tv|1", reminder.startMs))
        assertEquals("a listed channel opens", "One", prefs.watchReminder(reminder) { key -> "One".takeIf { key == "tv|1" } })
        assertFalse("and the reminder is done", prefs.hasReminder("tv|1", reminder.startMs))
        assertNull(storage.values["vortx.live.reminders.A"])
    }

    private val guideNow = 1_800_000_000_000L
    private fun event(station: LiveGuideChannel, minutes: Int, id: String = "private-provider-event"): LiveGuideProgramme {
        val start = java.time.Instant.ofEpochMilli(guideNow + minutes * 60_000L)
        return LiveGuidePolicy.programmes(JSONArray().put(JSONObject().put("id", id).put("title", "News")
            .put("released", start.toString())), station).single()
    }

    @Test fun queryBearingManifestsKeepTheirOwnStationWithoutCreatingNewGuideRequests() {
        fun row(host: String) = Catalog("https://$host.invalid/manifest.json?cfg=private|tv|row", host,
            listOf(MetaItem("same", MediaType.TV, host)))
        val board = LiveStationBoard(listOf(row("a"), row("b"), row("b")))
        assertEquals(2, board.channels.size)
        assertNull(board.byKey["tv|same"])
        assertTrue(board.channels.all { LiveGuidePolicy.metaUrl(it) == null })
        assertEquals("b", board.byKey[board.channels.last().key]?.item?.name)
    }

    @Test fun staleTilesCannotWriteARecentForTheReplacementViewer() {
        for (name in listOf("screens/LiveScreen", "tv/TvLiveScreen")) {
            val screen = read("src/main/kotlin/com/vortx/android/ui/$name.kt")
            assertTrue("live.isCurrent(openedFor)" in screen)
            assertFalse("recordOpened(" in screen)
        }
    }

    @Test fun savedStationsOnlyUseUnambiguousAliases() {
        val a = Catalog("https://a/private/manifest.json|tv|x", "A", listOf(MetaItem("same", MediaType.TV, "First")))
        val b = Catalog("https://b/private/manifest.json|tv|x", "B", listOf(MetaItem("same", MediaType.TV, "Second")))
        val channels = LiveGuidePolicy.channels(listOf(a, b))
        val (first, second) = channels
        val saved = listOf("tv|same")
        assertTrue(LiveTVLibraryPolicy.channels(saved, channels).isEmpty())
        assertEquals(listOf("First"), LiveTVLibraryPolicy.channels(saved, LiveGuidePolicy.channels(listOf(a))).map { it.name })
        assertEquals(listOf("Second"), LiveTVLibraryPolicy.channels(listOf(second.key), channels.reversed()).map { it.name })
        assertTrue(LiveTVLibraryPolicy.channels(listOf(second.key), LiveGuidePolicy.channels(listOf(a))).isEmpty())
        assertFalse(first.key == second.key || "private" in second.key || "same" in second.key)
        val programme = event(second, 10)
        val legacy = LiveReminder(saved.single(), second.name, programme.title, programme.startMs, programme.endMs)
        assertFalse(legacy.matches(first) || legacy.matches(second))
        val bound = legacy.copy(stationKey = second.stationKey)
        assertTrue(bound.matches(second))
        assertFalse(bound.matches(first))

        val board = LiveStationBoard(listOf(b, a))
        assertTrue(board.byKey[second.key]?.item === b.items.single())
        assertTrue(board.byKey[first.key]?.item === a.items.single())
        assertTrue(board.rows.none { "private" in it.id })
        assertNull(board.byKey[saved.single()])
        assertNull(board.reminderTarget(legacy))
        assertTrue(board.reminderTarget(bound)?.item === b.items.single())
        val storage = MemoryStorage()
        val live = prefs(storage, "A", guideNow)
        live.toggleFavourite(saved.single())
        live.recordOpened(saved.single())
        live.recordOpened(second.key, second.legacyKey)
        live.toggleReminder(bound, guideNow)
        assertEquals(saved.single(), live.state.value.reminderKey(second, programme))
        assertEquals(first.key, live.state.value.reminderKey(first, event(first, 10)))
        assertEquals(saved.single(), live.state.value.previousKey)
        assertTrue(board.saved(live.state.value.favourites).isEmpty())
        assertEquals(second.key, live.state.value.favouriteKey(second))
        val restored = LiveStationBoard(listOf(b))
        assertTrue(restored.saved(live.state.value.favourites).single().item === b.items.single())
        assertTrue(restored.saved(live.state.value.recents).single().item === b.items.single())
        live.toggleFavourite(second.key)
        val unique = restored.channels.single()
        live.toggleFavourite(unique.key, unique.legacyKey)
        assertTrue(live.state.value.favourites.isEmpty())
        assertTrue(storage.values.values.none { "private" in it || "manifest" in it })
    }

    @Test fun `a hundred moves preserve one scoped reminder and no raw provider identifier`() {
        val storage = MemoryStorage()
        val live = prefs(storage, "A", guideNow)
        val station = channel("news", "News")
        val original = event(station, 10)
        val reminder = LiveReminder(station.key, station.name, original.title, original.startMs, original.endMs, original.occurrence)
        val screen = live.state.value
        live.toggleReminder(reminder, guideNow, screen)
        repeat(100) { n ->
            val moved = event(station, n + 20)
            live.reconcile(screen, station, listOf(event(station, 10, "same-title"), moved), guideNow)
            val saved = live.state.value.reminders.single()
            assertEquals(moved.startMs, saved.startMs)
            assertEquals(moved.endMs, saved.endMs)
            assertEquals(reminder.id, saved.id)
            assertTrue(live.state.value.reminded(station.key, moved))
            assertFalse(live.state.value.reminded(station.key, event(station, n + 20, "other-event")))
        }
        val stored = storage.values.getValue("vortx.live.reminders.A")
        assertFalse("private-provider-event" in stored || "manifest" in stored || "a.example" in stored)
        assertEquals(live.state.value.reminders, prefs(storage, "A", guideNow).state.value.reminders)
        assertTrue(live.dueReminders(original.startMs).isEmpty())
        assertEquals(1, live.dueReminders(event(station, 119).startMs).size)
        assertNull(live.watchReminder(reminder) { "stale" })
        live.dismissReminder(reminder)
        val latest = live.state.value.reminders.single()
        live.dismissReminder(latest)
        live.reconcile(screen, station, listOf(event(station, 120)), guideNow)
        assertTrue(live.state.value.reminders.isEmpty())
    }

    @Test fun `duplicates missing IDs unrelated stations and slot collisions cannot reassign a reminder`() {
        val live = prefs(MemoryStorage(), "A", guideNow)
        val station = channel("news", "News")
        val other = station.copy(addonBase = "https://other.example/manifest.json")
        val first = event(station, 10)
        val old = LiveReminder(station.key, station.name, first.title, first.startMs, first.endMs, first.occurrence)
        val moved = event(station, 50)
        val legacy = old.copy(startMs = moved.startMs, endMs = moved.endMs, occurrence = null)
        live.toggleReminder(old, guideNow)
        val screen = live.state.value
        for (rows in listOf(listOf(moved, event(station, 70)), listOf(event(station, 10, "different")),
            listOf(moved.copy(occurrence = null)), listOf(event(other, 50)), listOf(moved.copy(endMs = moved.startMs)))) {
            live.reconcile(screen, station, rows, guideNow)
            assertEquals(listOf(old), live.state.value.reminders)
        }
        live.reconcile(screen, other, listOf(event(other, 50)), guideNow)
        assertFalse(old.matches(other))
        assertTrue(old.matches(station))
        live.toggleReminder(legacy, guideNow)
        live.reconcile(screen, station, listOf(moved), guideNow)
        assertEquals(listOf(old, legacy), live.state.value.reminders)
        val malformed = JSONArray(LiveReminderPolicy.encode(listOf(old)))
        malformed.getJSONObject(0).put("event", "untrusted")
        assertTrue(LiveReminderPolicy.decode(malformed.toString()).isEmpty())
    }

    @Test fun `cancel the original slot across ID gain and loss without upgrading or duplicating it`() {
        val station = channel("news", "News")
        val row = event(station, 40)
        val tagged = LiveReminder(station.key, station.name, row.title, row.startMs, row.endMs, row.occurrence)
        val old = LiveReminder(station.key, station.name, "Earlier title", row.startMs, row.endMs)
        val plain = old.copy(stationKey = station.stationKey)
        val noId = row.copy(occurrence = null)
        for ((saved, tapped) in listOf(old to tagged, plain to tagged, tagged to plain)) {
            val storage = MemoryStorage()
            val live = prefs(storage, "A", guideNow)
            live.toggleReminder(saved, guideNow)
            val restored = prefs(storage, "A", guideNow)
            assertEquals(saved, restored.state.value.reminders.single())
            val programme = if (tapped.occurrence == null) noId else row
            assertTrue(restored.state.value.reminded(station.key, programme))
            restored.toggleReminder(tapped, guideNow)
            assertTrue(restored.state.value.reminders.isEmpty())
        }
        assertNull(LiveReminderPolicy.decode(LiveReminderPolicy.encode(listOf(old))).single().stationKey)
        assertEquals(listOf(plain), LiveReminderPolicy.reconciled(listOf(plain), station,
            listOf(event(station, 55)), guideNow))
    }

    @Test fun `ambiguous slots and renamed reused IDs never move or consume a different reminder`() {
        val station = channel("news", "News")
        val row = event(station, 40)
        val tagged = LiveReminder(station.key, station.name, row.title, row.startMs, row.endMs, row.occurrence)
        val next = event(station, 60).copy(title = "Unrelated bulletin")
        val changed = tagged.copy(title = next.title, startMs = next.startMs, endMs = next.endMs)
        val live = prefs(MemoryStorage(), "A", guideNow)
        live.toggleReminder(tagged, guideNow)
        live.reconcile(live.state.value, station, listOf(next), guideNow)
        assertEquals(listOf(tagged), live.state.value.reminders)
        assertFalse(live.state.value.reminded(station.key, next))
        assertFalse(live.state.value.canToggle(station.key, next))
        live.toggleReminder(changed, guideNow)
        assertEquals(listOf(tagged), live.state.value.reminders)
        val untitled = tagged.copy(title = "Programme")
        assertEquals(listOf(untitled), LiveReminderPolicy.reconciled(listOf(untitled), station,
            listOf(next.copy(title = "Programme")), guideNow))
        val distinct = tagged.copy(occurrence = event(station, 40, "another").occurrence)
        assertEquals(listOf(tagged), LiveReminderPolicy.toggled(distinct, listOf(tagged), guideNow))
        val duplicate = listOf(tagged, tagged.copy(startMs = tagged.startMs + 60_000))
        assertEquals(duplicate, LiveReminderPolicy.reconciled(duplicate, station, listOf(event(station, 70)), guideNow))
        val collision = listOf(tagged, distinct)
        assertEquals(collision, LiveReminderPolicy.toggled(tagged.copy(occurrence = null), collision, guideNow))
    }

    @Test fun `time-only rows keep a known source through storage and cannot watch or cancel a replacement`() {
        val station = channel("news", "News")
        val other = station.copy(addonBase = "https://other.example/manifest.json")
        val row = event(station, 40).copy(occurrence = null)
        val saved = LiveReminder(station.key, station.name, row.title, row.startMs, row.endMs, null, row.stationKey)
        val restored = LiveReminderPolicy.decode(LiveReminderPolicy.encode(listOf(saved))).single()
        assertTrue(restored.matches(station))
        assertFalse(restored.matches(other))
        val different = saved.copy(stationKey = other.stationKey)
        assertFalse(saved.id == different.id)
        assertEquals(listOf(saved, different), LiveReminderPolicy.toggled(different, listOf(saved), guideNow))
    }

    @Test fun `retired programme callbacks cannot follow a profile or owner switch`() {
        val station = channel("news", "News")
        val first = event(station, 10)
        val old = LiveReminder(station.key, station.name, first.title, first.startMs, first.endMs, first.occurrence)
        var owner = "A"
        val live = LiveTVPreferences(MemoryStorage(), "A", guideNow, owner = { owner })
        val screen = live.state.value
        assertTrue(live.toggleReminder(old, guideNow, screen))
        assertFalse(live.toggleReminder(old, guideNow, screen))
        live.bind("B", guideNow)
        assertFalse(live.toggleReminder(old, guideNow, screen))
        assertTrue(live.state.value.reminders.isEmpty())
        live.bind("A", guideNow)
        live.reconcile(screen, station, listOf(event(station, 60)), guideNow)
        assertEquals(listOf(old), live.state.value.reminders)
        assertNull(live.watchReminder(old) { "stale" })
        val rebound = live.state.value
        owner = "B"
        live.reconcile(rebound, station, listOf(event(station, 90)), guideNow)
        assertFalse(live.isCurrent(rebound))
        assertNull(live.watchReminder(rebound.reminders.single()) { "stale" })
        live.refresh(guideNow)
        assertTrue(live.state.value.reminders.isEmpty())
    }

    @Test fun `phone and TV refresh mounted guide rows and use the scoped station on all Watch actions`() {
        val controls = read("src/main/kotlin/com/vortx/android/ui/components/LiveTVControls.kt")
        assertTrue("live.reconcile(" in controls && "programme.occurrence" in controls)
        for (name in listOf("screens/LiveGuideScreen", "tv/TvLiveGuideScreen")) {
            val screen = read("src/main/kotlin/com/vortx/android/ui/$name.kt")
            assertTrue("rememberLiveGuideLoader(" in screen && "schedules[channel.stationKey]" in screen)
            assertTrue("LaunchedEffect(loader, channel.stationKey, now)" in screen)
            assertTrue("loader.request(channel, stillListed = current)" in screen)
            assertTrue("state.reminded(state.reminderKey(channel, programme), programme)" in screen && "reminder.matches(" in screen)
            assertTrue("items(shown, key = { it.key })" in screen && "state.favouriteKey(it)" in screen)
        }
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()

    @Test fun `every Live screen finds the reminder's channel before Watch uses the reminder up`() {
        val dismiss = "R.string.live_dismiss"
        val forgetsFirst = Regex("""dismissReminder\(reminder\)\s*\n\s*\S+\.let\(""")
        for (file in listOf("ui/screens/LiveScreen.kt", "ui/screens/LiveGuideScreen.kt", "ui/tv/TvLiveScreen.kt", "ui/tv/TvLiveGuideScreen.kt")) {
            val source = read("src/main/kotlin/com/vortx/android/$file")
            val from = source.indexOf("LiveReminderBanner(reminder")
            assertTrue("$file shows the reminder banner", from >= 0)
            val banner = source.substring(from, source.indexOf(dismiss, from) + dismiss.length)
            assertTrue("$file tells the banner whether the channel is listed", "available = " in banner)
            assertTrue("$file opens the channel before the reminder is used up", "live.watchReminder(reminder)" in banner)
            assertFalse("$file never forgets the reminder before its channel opens", forgetsFirst.containsMatchIn(banner))
        }
    }
}
