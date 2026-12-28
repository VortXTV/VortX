package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveFixtureAgendaTest {
    private val zone = ZoneId.of("Europe/London")
    private val date = LocalDate.of(2027, 3, 28)
    private val midnight = date.atStartOfDay(zone).toInstant().toEpochMilli()
    private val primary = LiveGuideChannel("channel", "tv", "Coast", null, "https://a.invalid/private/manifest.json")
    private val second = primary.copy(addonBase = "https://b.invalid/private/manifest.json")
    private val third = primary.copy(id = "third", name = "Ridge")
    private val title = "Lake League: North City v South Coast"
    private fun show(channel: LiveGuideChannel, text: String = title, start: Long = midnight, duration: Int = 90) =
        LiveGuideProgramme("slot", text, start, start + duration * 60_000L, "Final score 9-0",
            stationKey = channel.stationKey)
    private fun loaded(vararg shows: LiveGuideProgramme) = LiveGuideLoader.Schedule.Loaded(shows.toList())
    private fun agenda(vararg rows: Pair<LiveGuideChannel, LiveGuideLoader.Schedule.Loaded>) =
        FixtureAgenda.build(rows.map { it.first }, rows.associate { it.first.stationKey to it.second }, date, zone)

    @Test fun aLocalDayIncludesOvernightEventsAndUsesRealDstBoundaries() {
        for (day in listOf(date, LocalDate.of(2027, 10, 31))) {
            val start = day.atStartOfDay(zone).toInstant().toEpochMilli()
            val end = day.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli()
            assertNotEquals(24 * 3_600_000L, end - start)
            assertEquals(day, FixtureAgenda.day(end - 1, zone, null))
            assertEquals(day.plusDays(1), FixtureAgenda.day(end, zone, null))
            assertEquals(day, FixtureAgenda.day(end, zone, day))
            val schedule = loaded(show(primary, start = start - 120 * 60_000, duration = 60),
                show(primary, start = start - 60_000), show(primary, start = end - 60_000), show(primary, start = end))
            val result = FixtureAgenda.build(listOf(primary), mapOf(primary.stationKey to schedule), day, zone)
            assertEquals(listOf(start - 60_000, end - 60_000), result.events.map { it.broadcasts.first().programme.startMs })
            val estimated = loaded(show(primary, start = start - 60_000).copy(knownEnd = false))
            assertTrue(FixtureAgenda.build(listOf(primary), mapOf(primary.stationKey to estimated), day, zone).events.isEmpty())
        }
    }

    @Test fun multiBroadcastUsesStrongIdentityAndOverlappingTimesWithoutJoiningSimilarOrRepeatedFixtures() {
        val one = primary to loaded(show(primary))
        fun count(other: String, minutes: Long = 0) =
            agenda(one, second to loaded(show(second, other, midnight + minutes * 60_000))).events.size
        assertEquals(1, count(" LAKE league: North   City vs. South Coast ", 4))
        assertEquals(2, count("Lake League: North City B v South Coast"))
        assertEquals(2, count("Lake League: South Coast v North City"))
        assertEquals(2, count("Other League: North City v South Coast"))
        assertEquals(2, count("Lake League: North City v South Coast (Replay)"))
        assertEquals(2, count(title, 6))
        assertEquals(2, agenda(primary to loaded(show(primary, "Tennis")),
            second to loaded(show(second, "Tennis"))).events.size)
        val repeated = agenda(primary to loaded(show(primary, duration = 1), show(primary, start = midnight + 60_000)))
        assertEquals(2, repeated.events.distinctBy { it.key }.size)
        val pair = agenda(one, second to loaded(show(second))).events.single()
        assertEquals(listOf(primary, second), pair.broadcasts.map { it.channel })
        assertFalse(pair.key.contains("private"))
    }

    @Test fun anEarlierEndingChannelDoesNotMarkALiveSimulcastAsEnded() {
        val early = show(primary, duration = 30)
        val longer = show(second, start = midnight + 2 * 60_000, duration = 90)
        val event = agenda(primary to loaded(early), second to loaded(longer)).events.single()
        assertEquals(primary, event.representative(midnight).channel)
        assertEquals(second, event.representative(early.endMs).channel)
        assertEquals(GuideSlot.NOW, event.representative(early.endMs).programme.slot(early.endMs))
        assertEquals(GuideSlot.ENDED, event.representative(longer.endMs).programme.slot(longer.endMs))
    }

    @Test fun aReplacedGenericSlotCannotInheritAnotherProgrammesCorrection() {
        val first = show(primary, "Tennis")
        val second = first.copy(id = "replacement")
        val before = agenda(primary to loaded(first)).events.single()
        val after = agenda(primary to loaded(second)).events.single()
        assertNotEquals(before.key, after.key)
        assertFalse(after.key in FixtureSettings().choose(before, third).corrections)
    }

    @Test fun exactGuideLabelsSupportCombinedFiltersAndPinningWithoutFuzzyMatches() {
        val rows = agenda(primary to loaded(show(primary, "River League: North City B v South Coast"),
            show(primary, start = midnight + 90 * 60_000), show(primary, "Lake League: West v East", midnight + 180 * 60_000)))
        val city = rows.teams.single { it.name == "North City" }
        val league = rows.leagues.single { it.name == "Lake League" }
        val target = rows.events[1]
        val empty = FixtureSettings()
        assertEquals(listOf(target), rows.filtered(empty, city.key, league.key))
        val saved = empty.toggle(city)
        assertEquals(target, rows.filtered(saved).first())
        assertEquals(listOf(target), rows.filtered(saved, followedOnly = true))
        assertEquals(empty, saved.toggle(city))
        assertEquals(listOf(target, rows.events.last()), rows.filtered(empty.toggle(league), followedOnly = true))
        assertTrue(rows.filtered(empty, city.key, rows.leagues.first { it.name == "River League" }.key).isEmpty())
    }

    @Test fun structuredLabelsAreUsedWithoutGuessingTeamsFromGenericTitlesOrDescriptions() {
        fun meta() = JSONObject().put("title", "Evening coverage").put("id", "video")
            .put("released", Instant.ofEpochMilli(midnight).toString()).put("overview", title)
        fun from(video: JSONObject) = agenda(primary to LiveGuideLoader.Schedule.Loaded(
            LiveGuidePolicy.programmes(JSONArray().put(video), primary)))
        assertTrue(from(meta()).events.isEmpty())
        val explicit = from(meta().put("homeTeam", "Étoile").put("awayTeam", "North City").put("league", "Open Cup"))
        assertEquals(setOf("North City", "Étoile"), explicit.teams.map { it.name }.toSet())
        assertEquals("Open Cup", explicit.leagues.single().name)
        assertTrue(from(meta().put("genre", "News").put("teams", JSONArray().put("East").put("West"))).events.isEmpty())
        assertTrue(from(meta().put("genre", "Sport").put("teams", JSONArray().put("West"))).teams.isEmpty())
        assertTrue(agenda(primary to loaded(show(primary, "Tennis - Final"))).teams.isEmpty())
    }

    @Test fun scoreProtectionCoversTitlesAndSpokenLabelsWithoutAlteringTheOriginal() {
        for (score in listOf("3-1", "2 – 0", "4:3", "1–1 (5–3 pens)", "１２：０", "7/2", "won 2 to 1", "wins",
            "defeats", "beat", "0 — 0", "победил", "North City 3 South Coast 0", "2️⃣-1️⃣")) {
            val raw = "$title • $score"
            assertNull("Exposed $score", safeGuideText(raw))
            val event = agenda(primary to loaded(show(primary, raw))).events.single()
            assertEquals(raw, event.broadcasts.single().programme.title)
            assertTrue(event.topics.none { score in it.name })
        }
        assertEquals("Formula 1", safeGuideText("Formula 1"))
        assertEquals(title, safeGuideText(title))
        assertNull(safeGuideText("https://private.invalid/key"))
    }

    @Test fun excludedHiddenStaleAndMismatchedRowsCannotSupplyEventsOrOverrideTargets() {
        val item = MetaItem(primary.id, MediaType.TV, primary.name)
        val rows = listOf(Catalog("${primary.addonBase}|tv|main", "Main", listOf(item), type = "tv"),
            Catalog("${primary.addonBase}|tv|hidden", "Sports", listOf(item.copy(id = third.id, name = third.name)), type = "tv"))
        val board = LiveStationBoard(rows)
        val layout = LiveChannelLayout().toggleGroup(board.rows.last().id)
        val visible = LiveStationBoard(rows, mapOf(board.playlists.keys.single() to layout)).channels
        val schedules = mapOf(primary.stationKey to loaded(show(primary)), third.stationKey to loaded(show(third)))
        val agenda = FixtureAgenda.build(visible, schedules, date, zone)
        val event = agenda.events.single()
        assertEquals(listOf(primary.stationKey), event.broadcasts.map { it.channel.stationKey })
        assertEquals(listOf(primary.stationKey), event.choices(agenda.channels, FixtureSettings().choose(event, third)).map { it.stationKey })
        for (wrong in listOf(show(second), show(primary).copy(displayOnly = true), show(primary).copy(ambiguousSlot = true),
            show(primary).copy(eventCategory = false), show(primary, "Sports news"), show(primary, duration = 0))) {
            assertTrue(agenda(primary to loaded(wrong)).events.isEmpty())
        }
        assertTrue(agenda(primary.copy(scheduleDisabled = true) to loaded(show(primary))).events.isEmpty())
        assertTrue(FixtureAgenda.build(visible, emptyMap(), date, zone).events.isEmpty())
    }

    @Test fun correctionsUseVisibleLiveTargetsOnlyAndKeepTheActualGuideNumbers() {
        val film = primary.copy(type = "movie")
        val malformed = primary.copy(id = "null")
        val noGuide = third
        val excluded = third.copy(id = "excluded", scheduleDisabled = true)
        val channels = listOf(film, malformed, primary, second, noGuide, excluded)
        val schedules = (channels - noGuide).associate { it.stationKey to loaded(show(it)) }
        val rows = FixtureAgenda.build(channels, schedules, date, zone)
        assertEquals(setOf(primary.stationKey, second.stationKey, third.stationKey), rows.channels.keys)
        assertEquals(2, rows.events.single().broadcasts.size)
        val numbers = LiveChannelNumbers.lineup(listOf(film, malformed, primary.copy(providerNumbers = setOf(701)), second, noGuide))
        assertEquals(701, rows.number(primary, numbers.byKey))
        assertNull(rows.number(film, numbers.byKey))
        assertNull(rows.number(second, emptyMap()))
    }

    @Test fun genericProgrammeNamesAreUnaffectedAndProviderVetoesOverrideSavedChoices() {
        for (raw in listOf("8 Out of 10 Cats", "Law & Order S1 E2", "Lost", "Planet Earth 3 (2026)")) {
            assertEquals(raw, safeGuideText(raw, event = false))
        }
        assertNull(safeGuideText("Sport 3-1", event = false))
        val rows = FixtureAgenda.build(listOf(primary, second), mapOf(primary.stationKey to loaded(show(primary))),
            date, zone, excluded = setOf(second.stationKey))
        val event = rows.events.single()
        val saved = FixtureSettings().choose(event, second)
        assertEquals(listOf(primary), event.choices(rows.channels, saved))
        assertNull(event.watch(second, rows.channels, saved) { _, _ -> true })
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun anExplicitWithdrawalRemainsDistinctFromAnOutage() = runTest {
        val loader = LiveGuideLoader(this, clock = { midnight }) { url ->
            if ("a.invalid" in url) JSONObject().put("meta", JSONObject().put("id", primary.id)
                .put("type", primary.type).put("hasScheduledVideos", false)).toString() else null
        }
        loader.request(primary)
        loader.request(second)
        advanceUntilIdle()
        assertEquals(setOf(primary.stationKey), loader.fixtureExclusions())
    }

    @Test fun conflictingOrIncompleteProviderLabelsNeverTurnIntoNewTeams() {
        val json = JSONObject().put("title", title).put("genre", "Sport")
            .put("released", Instant.ofEpochMilli(midnight).toString())
        fun labels(video: JSONObject) = agenda(primary to LiveGuideLoader.Schedule.Loaded(
            LiveGuidePolicy.programmes(JSONArray().put(video), primary))).teams
        assertTrue(labels(json.put("homeTeam", "Other")).isEmpty())
        assertTrue(labels(json.put("awayTeam", "Other")).isEmpty())
        assertTrue(labels(json.put("awayTeam", "TBC")).isEmpty())
        assertTrue(agenda(primary to loaded(show(primary, "North v TBD"))).teams.isEmpty())
    }

    @Test fun lexicalAndSingleSidedScoresStayOutOfCards() {
        for (text in listOf("Wolves two-nil City", "United 3–nil", "City 2 : one", "North v South (FT 2)",
            "North triumphs over South", "Север выиграл у Юга")) assertNull(text, safeGuideText(text))
    }

    @Test fun overridesAreReversibleAndAreNeverImplicitPlayback() {
        val rows = agenda(primary to loaded(show(primary)), second to loaded(show(second)), third to loaded())
        val event = rows.events.single()
        val changed = FixtureSettings().choose(event, third)
        assertEquals(listOf(third, primary, second), event.choices(rows.channels, changed))
        assertEquals(FixtureSettings(), changed.choose(event, null))
        assertNull(event.watch(third, rows.channels, changed) { _, _ -> false })
        assertNull(event.watch(third, rows.channels, FixtureSettings()) { _, _ -> true })
        assertNull(event.watch(third, rows.channels - third.stationKey, changed) { _, _ -> true })
        assertEquals(third, event.watch(third, rows.channels, changed) { station, _ -> station == primary })
        assertNull(event.watch(second, rows.channels, changed) { station, _ -> station == primary })
        assertEquals(primary, event.watch(primary, rows.channels, changed) { station, _ -> station == primary })
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun readingAndChoosingUseTheLoadedGuideOnlyAndRecheckTheCurrentSlot() = runTest {
        var reads = 0
        var clock = midnight
        var current = true
        val loader = LiveGuideLoader(this, current = { current }, clock = { clock }) {
            reads++
            fun video(id: String, at: Long) = JSONObject().put("id", id).put("title", title)
                .put("released", Instant.ofEpochMilli(at).toString())
            JSONObject().put("meta", JSONObject().put("id", primary.id).put("type", primary.type)
                .put("videos", JSONArray().put(video("a", midnight)).put(video("b", midnight + 60_000)))).toString()
        }
        loader.request(primary)
        advanceUntilIdle()
        val rows = FixtureAgenda.build(listOf(primary), loader.schedules.value, date, zone)
        val event = rows.events.first()
        val empty = FixtureSettings()
        fun watch() = event.watch(primary, rows.channels, empty, loader::admitsWatch)
        assertEquals(primary, watch())
        assertNull(rows.events.last().watch(primary, rows.channels, empty, loader::admitsWatch))
        clock += 60_000
        assertNull(watch())
        clock = midnight
        current = false
        assertNull(watch())
        assertEquals(1, reads)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun anExpiredOrWithdrawnSlotCannotBeCorrectedButItsOldOverrideCanBeCleared() = runTest {
        var clock = midnight
        var reads = 0
        val loader = LiveGuideLoader(this, clock = { clock }) {
            reads++
            fun video(id: String, minutes: Int) = JSONObject().put("id", id).put("title", title)
                .put("released", Instant.ofEpochMilli(midnight + minutes * 60_000L).toString())
            JSONObject().put("meta", JSONObject().put("id", primary.id).put("type", primary.type)
                .put("videos", JSONArray().put(video("one", 0)).put(video("two", 60)))).toString()
        }
        loader.request(primary)
        advanceUntilIdle()
        val rows = FixtureAgenda.build(listOf(primary, third), loader.schedules.value, date, zone)
        val event = rows.events.first()
        val saved = FixtureSettings().choose(event, third)
        assertTrue(event.canCorrect(loader))
        assertTrue(rows.events.last().canCorrect(loader))
        assertTrue(loader.admitsWatch(primary, event.broadcasts.first().programme))
        clock += 15 * 60_000L
        assertFalse(event.canCorrect(loader))
        assertFalse(rows.events.last().canCorrect(loader))
        assertFalse(loader.admitsWatch(primary, event.broadcasts.first().programme))
        assertEquals(FixtureSettings(), saved.choose(event, null))
        assertEquals(1, reads)
    }

    private class Storage : LiveTVStorage {
        val slots = mutableMapOf<String, String>()
        override fun read(key: String) = slots[key]
        override fun keys(prefix: String) = slots.keys.filter { it.startsWith(prefix) }.toSet()
        override fun write(key: String, value: String?) { if (value == null) slots.remove(key) else slots[key] = value }
        override fun clear() = slots.clear()
    }

    @Test fun storageIsDigestOnlyAndBoundToTheActiveOwnerProfileSlotAndBoard() {
        val storage = Storage()
        var owner: String? = "Alpha"
        val publisher = ContinueWatchingOwner("viewer", "privateSlot", "account.Alpha", true, 1)
        val live = LiveTVPreferences(storage, publisher.profileId, midnight) { owner }
        val state = live.state.value
        val event = agenda(primary to loaded(show(primary))).events.single()
        val empty = FixtureSettings()
        val saved = empty.toggle(event.topics.first()).choose(event, second)
        assertFalse(live.saveFixtures(state, publisher, empty, saved) { false })
        assertTrue(live.saveFixtures(state, publisher, empty, saved) { true })
        assertFalse(live.saveFixtures(state, publisher, empty, empty) { true })
        assertEquals(saved, live.fixtures(state, publisher) { true })
        assertEquals(empty, live.fixtures(state, publisher.copy(accountSlot = "other")) { true })
        assertNull(live.fixtures(state, publisher.copy(principal = "account.Other")) { true })
        val serialised = storage.slots.toString()
        for (secret in listOf("private", "North", "Coast", "viewer", "Alpha", "slot", "Lake", "manifest")) {
            assertFalse(secret, serialised.contains(secret))
        }
        assertNull(FixtureSettings.decode("corrupted"))
        assertNull(FixtureSettings.decode(saved.encode()!!.replace(event.key, "raw")))
        live.bind("other")
        assertNull(live.fixtures(state, publisher) { true })
        live.bind("viewer")
        assertFalse(live.saveFixtures(state, publisher, saved, empty) { true })
        assertEquals(saved, live.fixtures(live.state.value, publisher) { true })
        live.forgetProfile("viewer")
        assertEquals(empty, live.fixtures(live.state.value, publisher) { true })
        owner = null
        assertNull(live.fixtures(live.state.value, publisher) { true })
        owner = "Beta"
        live.refresh()
        assertNull(live.fixtures(live.state.value, publisher) { true })
    }

    @Test fun indexingSeeksToTheDayAndStopsBeforeReadingUnboundedRows() {
        val visits = AtomicInteger()
        val start = 900_000
        val many = object : AbstractList<LiveGuideProgramme>() {
            override val size = 1_000_000
            override fun get(index: Int): LiveGuideProgramme {
                visits.incrementAndGet()
                return show(primary, "Tennis $index", midnight + (index - start) * 1_000L)
            }
        }
        val result = agenda(primary to LiveGuideLoader.Schedule.Loaded(many))
        assertTrue(result.limited)
        assertTrue(result.events.isNotEmpty())
        assertTrue("visited ${visits.get()}", visits.get() < 10_000)
        assertTrue(result.events.size <= 4096)
        try {
            FixtureAgenda.build(listOf(primary), mapOf(primary.stationKey to LiveGuideLoader.Schedule.Loaded(many)), date, zone) {
                throw java.util.concurrent.CancellationException()
            }
            fail("Cancellation was swallowed")
        } catch (_: java.util.concurrent.CancellationException) { }
    }

    @Test fun withdrawnFixtureProfileCannotReviveItsFollowsOrOverwriteAnotherViewer() {
        val storage = Storage()
        val live = LiveTVPreferences(storage, "primary", midnight) { "Alpha" }
        val primaryOwner = ContinueWatchingOwner("primary", "shared", "account.Alpha", true, 1)
        val retired = primaryOwner.copy(profileId = "removed")
        val empty = FixtureSettings()
        val event = agenda(primary to loaded(show(primary))).events.single()
        val saved = empty.toggle(event.topics.first()).choose(event, second)
        assertTrue(live.saveFixtures(live.state.value, primaryOwner, empty, saved) { true })
        live.bind(retired.profileId, midnight)
        val before = live.state.value
        assertTrue(live.saveFixtures(before, retired, empty, saved) { true })
        assertTrue(live.saveFixtures(before, retired.copy(accountSlot = "second"), empty, saved) { true })
        live.retireFixtures("Beta", retired.profileId)
        assertEquals(saved, live.fixtures(before, retired) { true })
        live.retireFixtures("Alpha", retired.profileId)
        assertNull(live.fixtures(before, retired) { true })
        assertFalse(live.saveFixtures(before, retired, empty, saved) { true })
        assertEquals(empty, live.fixtures(live.state.value, retired.copy(revision = 2)) { true })
        assertEquals(empty, live.fixtures(live.state.value, retired.copy(accountSlot = "second")) { true })
        live.bind("primary", midnight)
        assertEquals(saved, live.fixtures(live.state.value, primaryOwner) { true })
    }
}
