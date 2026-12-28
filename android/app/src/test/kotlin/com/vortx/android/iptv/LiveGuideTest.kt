package com.vortx.android.iptv

import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The TV guide, the same cases as Apple `LiveGuideTests`. */
class LiveGuideTest {
    private val base = 1_800_000_000_000L   // 2027-01-15T08:00:00Z
    private fun iso(minutes: Long) = java.time.Instant.ofEpochMilli(base + minutes * 60_000).toString()
    private fun video(id: String, title: String, released: String) = JSONObject().put("id", id).put("title", title).put("released", released)

    @Test fun mountedWindowCannotMoveASelectionAcrossLoadsOwnersOrProgrammes() {
        val station = LiveGuideChannel("station", "tv", "News", null, "https://a.example/manifest.json")
        val rows = LiveGuidePolicy.programmes(JSONArray(listOf(video("one", "News", iso(0)),
            video("two", "Sport", iso(60)), video("three", "Later", iso(90)))), station)
        var owner = true
        var approvals = 0
        val policy = ArchiveReplayPolicy("owner", { owner }) { query ->
            approvals++
            JSONObject().put("kind", "archive_replay").put("version", 1)
                .put("recordingRef", query.getLong("mountedSeekableRef"))
                .put("startMs", query.getLong("selectedStartMs"))
                .put("endMs", query.getLong("archiveEndMs") / 1000 * 1000)
        }
        val url = "https://a.example/live.m3u8"
        val access = LiveProgrammeAccess("station", url, emptyMap(), rows, policy)
        val mount = ArchiveReplayPolicy.Mount()
        val other = ArchiveReplayPolicy.Mount()
        val now = base + 600_000L
        fun window(load: ArchiveReplayPolicy.Mount = mount,
                   first: Long = base - 60_000L, time: Long = now, edge: Long = time - 5_000L) =
            access.window(load, first, edge, time, edge - first, edge - first - 6_000L)
        assertTrue(access.current("station", url, emptyMap()))
        assertFalse(access.current("other", url, emptyMap()))
        assertFalse(access.current("station", url, mapOf("a" to "b")))
        assertFalse(access.current("station", url + "changed", emptyMap()))
        val offered = requireNotNull(window())
        assertEquals(0, approvals)
        assertTrue(offered.approve())
        assertEquals(1, approvals)
        assertEquals(59_000L, window(first = base - 59_000L)!!.target(offered, false))
        assertNull(window(other)!!.target(offered, false))
        assertNull(window(first = base + 1)!!.target(offered, false))
        assertNull(window(time = now + 30_001L)!!.target(offered, false))
        assertNull(window(edge = now - 30_001L))
        assertNull(window(edge = now + 1))
        val lastSecond = requireNotNull(window(time = rows[0].endMs - 1))
        val next = requireNotNull(window(time = rows[0].endMs))
        assertNull(next.target(lastSecond, false))
        assertEquals(next.livePosition, next.target(lastSecond, true))
        owner = false
        assertFalse(access.current("station", url, emptyMap()))
        assertNull(next.target(lastSecond, true))
        assertFalse(offered.approve())
        assertEquals(1, approvals)
    }

    @Test fun aCompletedRecordingKeepsItsOriginalContractAndCannotRestartLive() {
        val end = base + 3_600_000L
        var approvals = 0
        val policy = ArchiveReplayPolicy("owner", { true }) { query ->
            approvals++
            assertFalse(query.has("action"))
            assertFalse(query.has("mountedSeekableRef"))
            JSONObject().put("kind", "archive_replay").put("version", 1)
                .put("recordingRef", query.getLong("recordingRef")).put("startMs", base).put("endMs", end)
        }
        val choice = policy.Selection(base, end)
        assertFalse(choice.approve(base, end, end - 1, 0, explicitReplay = true, clearOriginal = true))
        assertTrue(choice.approve(base, end, end, 0, explicitReplay = true, clearOriginal = true))
        assertFalse(choice.approveStartOver(ArchiveReplayPolicy.Mount(), base, end, end, clearOriginal = true))
        assertEquals(1, approvals)
    }

    @Test fun restartNeedsProviderBoundAiringAndFreshNativeApproval() {
        val station = LiveGuideChannel("station", "tv", "News", null, "https://a.example/manifest.json")
        val rows = LiveGuidePolicy.programmes(JSONArray(listOf(video("one", "News", iso(0)),
            video("two", "Sport", iso(60)), video("three", "Later", iso(90)))), station)
        val now = base + 600_000L
        val offsets = LiveGuidePolicy.programmes(JSONArray(listOf(video("east", "News", "2027-01-15T13:30:00+05:30"),
            video("next", "Sport", "2027-01-15T09:00:00Z"))), station)
        assertEquals(base, LiveGuidePolicy.restartProgramme(offsets, now)?.startMs)
        assertEquals(rows[0], LiveGuidePolicy.restartProgramme(rows, now))
        assertEquals(rows[1], LiveGuidePolicy.restartProgramme(rows, rows[0].endMs))
        assertNull(LiveGuidePolicy.restartProgramme(rows.take(1), now))
        assertNull(LiveGuidePolicy.restartProgramme(rows + rows[0], now))
        assertNull(LiveGuidePolicy.restartProgramme(programmes, now))
        var current = true
        var malformed = false
        var retire = false
        val requests = mutableListOf<JSONObject>()
        val policy = ArchiveReplayPolicy("owner", { current }) { query ->
            requests += query
            if (retire) current = false
            JSONObject().put("kind", "archive_replay").put("version", 1)
                .put("recordingRef", query.getLong("recordingRef"))
                .put("startMs", base).put("endMs", if (malformed) rows[0].endMs else query.getLong("archiveEndMs") / 1000 * 1000)
        }
        val selection = policy.Selection(rows[0].startMs, rows[0].endMs)
        val mount = ArchiveReplayPolicy.Mount()
        fun approved(first: Long, last: Long, time: Long = now) =
            selection.approveStartOver(mount, first, last, time, clearOriginal = true)
        assertTrue(approved(base - 20_000, now - 1_599))
        assertEquals("start_over", requests.single().getString("action"))
        assertEquals(mount.reference, requests.single().getLong("recordingRef"))
        assertEquals(mount.reference, requests.single().getLong("mountedSeekableRef"))
        assertFalse(requests.single().toString().contains("a.example"))
        assertFalse(approved(base + 1, now))
        assertFalse(approved(base, now + 1))
        assertFalse(approved(base, now - 30_001))
        assertFalse(approved(base, rows[0].endMs, rows[0].endMs))
        assertFalse(selection.approveStartOver(mount, base, now, now, clearOriginal = false))
        assertEquals(1, requests.size)
        malformed = true
        assertFalse(approved(base, now))
        malformed = false
        retire = true
        assertFalse(approved(base, now))
        assertFalse(approved(base, now))
        assertEquals(3, requests.size)
    }

    private val programmes = LiveGuidePolicy.programmes(JSONArray(listOf(
        video("ev2", "Evening News", iso(90)),
        video("ev0", "Morning Show", iso(0)),
        video("ev1", "  ", iso(60)),
        video("bad", "No time", "not a date"),
        video("plain", "Late Film", "2027-01-15T11:00:00Z"),
    )))

    @Test fun `schedules come from videos in start order`() {
        assertEquals(listOf("ev0", "ev1", "ev2", "plain"), programmes.map { it.id })
        assertEquals(base + 3_600_000, programmes[0].endMs)
        assertEquals(base + 5_400_000, programmes[1].endMs)
        assertEquals(programmes[3].startMs + 3_600_000, programmes[3].endMs)
        assertEquals("Programme", programmes[1].title)
        assertEquals(base + 3 * 3_600_000, programmes[3].startMs)
        assertTrue(programmes[0].isOn(base))
        assertFalse(programmes[0].isOn(base + 3_600_000))
        assertTrue(LiveGuidePolicy.programmes(null).isEmpty())
    }

    @Test fun `windows start at the half hour and page by half hours`() {
        val window = LiveGuidePolicy.window(base + 17 * 60_000, 3)
        assertEquals(LiveGuideWindow(base, base + 3 * 3_600_000), window)
        assertEquals(base + 5_400_000, LiveGuidePolicy.shifted(window, 3).startMs)
        assertEquals(6, LiveGuidePolicy.marks(window).size)
    }

    @Test fun `window duration widens hours before multiplication`() {
        assertEquals(7_730_941_129_200_000L, LiveGuidePolicy.window(0L, Int.MAX_VALUE).endMs)
        assertEquals(-7_730_941_132_800_000L, LiveGuidePolicy.window(0L, Int.MIN_VALUE).endMs)
    }

    @Test fun `cells are clipped to the window and slivers dropped`() {
        val cells = LiveGuidePolicy.cells(programmes, LiveGuideWindow(base + 5_400_000, base + 12_600_000), 10f)
        assertEquals(listOf("ev2", "plain"), cells.map { it.programme.id })
        assertEquals(0f, cells[0].x)
        assertEquals(900f, cells[0].width)
        assertEquals(900f, cells[1].x)
        assertEquals(300f, cells[1].width)
        val sliver = LiveGuidePolicy.cells(programmes, LiveGuideWindow(base + 3_599_000, base + 7_200_000), 1f)
        assertTrue(sliver.none { it.programme.id == "ev0" })
    }

    @Test fun `segments use spacers for gaps and trim overlaps`() {
        val laid = LiveGuidePolicy.segments(listOf(
            LiveGuideCell(programmes[2], 100f, 200f), LiveGuideCell(programmes[0], 0f, 50f), LiveGuideCell(programmes[1], 250f, 100f),
        ))
        assertEquals(listOf(
            LiveGuideSegment.Cell(LiveGuideCell(programmes[0], 0f, 50f)), LiveGuideSegment.Gap(50f),
            LiveGuideSegment.Cell(LiveGuideCell(programmes[2], 100f, 200f)),
            LiveGuideSegment.Cell(LiveGuideCell(programmes[1], 300f, 50f)),
        ), laid)
    }

    @Test fun `meta URLs sit beside the manifest and channels are unique`() {
        val channel = LiveGuideChannel("vortx-iptv:ab/c d", "tv", "One", null, "https://iptv.vortx.tv/c/slug/manifest.json")
        assertFalse(channel.toString().contains("/c/slug"))
        assertFalse(channel.stationKey.contains("slug"))
        assertEquals("https://iptv.vortx.tv/c/slug/meta/tv/vortx-iptv:ab%2Fc%20d.json", LiveGuidePolicy.metaUrl(channel))
        assertNull(LiveGuidePolicy.metaUrl(channel.copy(addonBase = "https://a.example/")))
        val channels = LiveGuidePolicy.channels(listOf(
            Catalog("https://a/manifest.json|tv|x", "A", listOf(MetaItem("1", MediaType.TV, "One"), MetaItem("2", MediaType.TV, "Two"))),
            Catalog("https://a/manifest.json|tv|z", "Z", listOf(MetaItem("1", MediaType.TV, "Same provider"))),
            Catalog("https://b/manifest.json|tv|y", "B", listOf(MetaItem("1", MediaType.TV, "One again"), MetaItem("1", MediaType.CHANNEL, "Other type"))),
        ))
        assertEquals(listOf("One", "Two", "One again", "Other type"), channels.map { it.name })
        assertEquals("https://a/manifest.json", channels[0].addonBase)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `the loader fetches each schedule once and marks failures unavailable`() = runTest {
        val fetched = mutableListOf<String>()
        val loader = LiveGuideLoader(this, clock = { base }) { url ->
            fetched += url
            if (url.contains("/2.json")) null
            else JSONObject().put("meta", JSONObject().put("videos", JSONArray(listOf(video("p", "Show", iso(0)))))).toString()
        }
        val one = LiveGuideChannel("1", "tv", "One", null, "https://a/manifest.json")
        val two = LiveGuideChannel("2", "tv", "Two", null, "https://a/manifest.json")
        loader.request(one)
        loader.request(one)
        loader.request(two)
        advanceUntilIdle()
        assertEquals(2, fetched.size)
        assertEquals(listOf("Show"), (loader.schedules.value[one.stationKey] as LiveGuideLoader.Schedule.Loaded).programmes.map { it.title })
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[two.stationKey])
        loader.request(one)
        advanceUntilIdle()
        assertEquals("a fresh schedule is not fetched again", 2, fetched.size)
    }

    private val firstProvider = LiveGuideChannel("same", "tv", "One", null, "https://a.example/manifest.json")
    private val otherProvider = firstProvider.copy(addonBase = "https://b.example/manifest.json")
    private fun response(name: String) = JSONObject().put("meta", JSONObject()
        .put("id", "same").put("type", "tv")
        .put("videos", JSONArray(listOf(video("early", "Earlier", iso(0)), video("current", name, iso(10)))))).toString()

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `a transient outage only cools the failed station after the request finishes`() = runTest {
        var now = base
        val reads = mutableListOf<String>()
        val held = CompletableDeferred<Unit>()
        val loader = LiveGuideLoader(this, clock = { now }) { url ->
            val host = java.net.URI(url).host
            reads += host
            if (host == "a.example" && !held.isCompleted) {
                held.await()
                null
            } else response(host)
        }
        fun ask() = repeat(12) { loader.request(firstProvider); loader.request(otherProvider) }
        ask()
        runCurrent()
        now += 25_000
        held.complete(Unit)
        advanceUntilIdle()
        now += 29_999
        ask()
        advanceUntilIdle()
        assertEquals(listOf("a.example", "b.example"), reads)
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[firstProvider.stationKey])
        now += 1
        ask()
        advanceUntilIdle()
        assertEquals(listOf("a.example", "b.example", "a.example"), reads)
        for (channel in listOf(firstProvider, otherProvider)) {
            val loaded = loader.schedules.value[channel.stationKey] as LiveGuideLoader.Schedule.Loaded
            assertEquals(java.net.URI(channel.addonBase).host, loaded.programmes.last().title)
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `a failed refresh keeps only usable listings without reconciling stale reminders`() = runTest {
        var now = base
        var reads = 0
        val reconciled = mutableListOf<String>()
        val loader = LiveGuideLoader(this, clock = { now }, onLoaded = { _, rows -> reconciled += rows.last().title }) {
            when (++reads) {
                1 -> response("Original")
                3 -> response("Yesterday").replace("2027-", "2026-")
                4 -> response("Revised")
                else -> throw java.io.IOException()
            }
        }
        fun titles() = (loader.schedules.value[firstProvider.stationKey] as? LiveGuideLoader.Schedule.Loaded)
            ?.programmes?.map { it.title }
        loader.request(firstProvider)
        advanceUntilIdle()
        val selected = (loader.schedules.value[firstProvider.stationKey] as LiveGuideLoader.Schedule.Loaded).programmes.last()
        assertTrue(loader.admitsReminder(firstProvider, selected))
        assertFalse(loader.admitsReminder(otherProvider, selected))
        assertFalse(loader.admitsReminder(firstProvider, selected.copy(title = "Different")))
        now = base + 15 * 60_000
        assertFalse(loader.admitsReminder(firstProvider, selected))
        repeat(12) { loader.request(firstProvider) }
        assertFalse(loader.admitsReminder(firstProvider, selected))
        assertEquals(listOf("Original"), titles())
        advanceUntilIdle()
        assertEquals(listOf("Original"), titles())
        assertEquals(listOf("Original"), reconciled)
        assertFalse(loader.admitsReminder(firstProvider, selected))
        val retained = (loader.schedules.value[firstProvider.stationKey] as LiveGuideLoader.Schedule.Loaded).programmes
        assertTrue(retained.all { it.occurrence == null && !LiveReminderPolicy.canRemind(it, base) })
        now += 30_000
        loader.request(firstProvider)
        advanceUntilIdle()
        assertEquals(listOf("Original"), titles())
        assertEquals(listOf("Original"), reconciled)
        now += 30_000
        loader.request(firstProvider)
        advanceUntilIdle()
        assertEquals("Revised", titles()?.last())
        assertFalse(loader.admitsReminder(firstProvider, selected))
        now = base + 70 * 60_000
        loader.request(firstProvider)
        advanceUntilIdle()
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[firstProvider.stationKey])
        assertEquals(listOf("Original", "Revised"), reconciled)
        assertEquals(5, reads)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `retiring a viewer discards pending results and queued URLs before a new viewer retries`() = runTest {
        var active = true
        var reads = 0
        var publications = 0
        val held = CompletableDeferred<Unit>()
        val loader = LiveGuideLoader(this, current = { active }, onLoaded = { _, _ -> publications++ }) {
            reads++
            held.await()
            response("Old")
        }
        repeat(7) { loader.request(firstProvider.copy(addonBase = "https://host$it.example/manifest.json")) }
        runCurrent()
        assertEquals(4, reads)
        active = false
        held.complete(Unit)
        advanceUntilIdle()
        loader.request(firstProvider)
        advanceUntilIdle()
        assertEquals(4, reads)
        assertEquals(0, publications)
        assertTrue(loader.schedules.value.isEmpty())
        val replacement = LiveGuideLoader(this, clock = { base }) { reads++; response("New") }
        replacement.request(firstProvider)
        advanceUntilIdle()
        assertEquals(5, reads)
        assertEquals("New", (replacement.schedules.value[firstProvider.stationKey] as LiveGuideLoader.Schedule.Loaded)
            .programmes.last().title)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `a recent success expires with its final programme but a failure keeps its own cooldown`() = runTest {
        var now = base + 70 * 60_000 - 1
        var reads = 0
        val loader = LiveGuideLoader(this, clock = { now }) { reads++; response("Ends soon") }
        loader.request(firstProvider)
        advanceUntilIdle()
        assertTrue(loader.schedules.value[firstProvider.stationKey] is LiveGuideLoader.Schedule.Loaded)
        now++
        repeat(8) { loader.request(firstProvider) }
        advanceUntilIdle()
        assertEquals(2, reads)
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[firstProvider.stationKey])
        now += 29_999
        loader.request(firstProvider)
        advanceUntilIdle()
        assertEquals(2, reads)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `a replaced board cannot reconcile removed stations or start a queued read before recomposition`() = runTest {
        var board = 1
        val issued = board
        var reads = 0
        val held = CompletableDeferred<Unit>()
        val observed = mutableListOf<String>()
        val loader = LiveGuideLoader(this, onLoaded = { _, rows -> observed += rows.last().title }, clock = { base }) {
            reads++
            held.await()
            response(if (reads <= 4) "Old" else "New")
        }
        val rows = (0..4).map { firstProvider.copy(addonBase = "https://host$it.example/manifest.json") }
        rows.forEach { loader.request(it, stillListed = { board == issued }) }
        runCurrent()
        assertEquals(4, reads)
        board++
        held.complete(Unit)
        advanceUntilIdle()
        assertEquals(4, reads)
        assertEquals(emptyList<String>(), observed)
        assertTrue(loader.schedules.value.isEmpty())
        val replaced = board
        loader.request(rows.first(), stillListed = { board == replaced })
        advanceUntilIdle()
        assertEquals(listOf("New"), observed)
        assertEquals(5, reads)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `schedule identity requires the exact station and a unique real provider event`() = runTest {
        val first = LiveGuideChannel("same", "tv", "One", null, "https://a.example/private/manifest.json")
        val other = first.copy(addonBase = "https://b.example/manifest.json")
        val typed = first.copy(type = "channel")
        val schedules = mutableListOf<List<LiveGuideProgramme>>()
        val loader = LiveGuideLoader(this, onLoaded = { _, items -> schedules += items }, clock = { base }) { url ->
            val meta = JSONObject().put("id", "same").put("type", if ("/channel/" in url) "channel" else "tv")
            val videos = JSONArray(listOf(video("private-event", "News", iso(0)),
                video("repeat", "News", iso(30)), video("repeat", "News", iso(60)),
                video("same", "Channel ID", iso(90)), JSONObject().put("released", iso(120)),
                video("a", "Collision", iso(150)), video("b", "Collision", iso(150))))
            JSONObject().put("meta", meta.put("videos", videos)).toString()
        }
        for (channel in listOf(first, other, typed)) loader.request(channel)
        advanceUntilIdle()
        assertEquals(3, schedules.size)
        assertEquals(3, loader.schedules.value.size)
        assertEquals(3, schedules.map { requireNotNull(it.first().occurrence).station }.distinct().size)
        assertTrue(schedules.all { list -> list.drop(1).all { it.occurrence == null } })
        assertTrue(schedules.none { "private" in it.first().occurrence.toString() })
        val verified = (loader.schedules.value[first.stationKey] as LiveGuideLoader.Schedule.Loaded).programmes
        val state = LiveTVPreferences.State("viewer")
        for (manual in listOf(verified[1], verified[4])) {
            assertTrue(LiveReminderPolicy.canRemind(manual, base))
            assertTrue(state.canToggle(first.key, manual))
            assertFalse(state.canToggle(other.key, manual))
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `unattributed or contradictory metadata never moves a reminder`() = runTest {
        val channel = LiveGuideChannel("one", "tv", "One", null, "https://a.example/manifest.json")
        val state = LiveTVPreferences.State("viewer")
        for (metadata in listOf(JSONObject(), JSONObject().put("id", "one"), JSONObject().put("type", "tv"),
            JSONObject().put("type", "tv").put("id", "other"),
            JSONObject().put("type", "channel").put("id", "one"))) {
            val loader = LiveGuideLoader(this, clock = { base }, onLoaded = { _, _ -> error("unverified publication") }) {
                JSONObject().put("meta", metadata.put("videos", JSONArray(listOf(video("ev", "Film", iso(10)))))).toString()
            }
            loader.request(channel)
            advanceUntilIdle()
            val loaded = loader.schedules.value[channel.stationKey] as? LiveGuideLoader.Schedule.Loaded
            assertNull(loaded?.programmes?.single()?.occurrence)
            if (!metadata.has("id") || !metadata.has("type")) {
                val row = requireNotNull(loaded).programmes.single()
                assertEquals(channel.stationKey, row.stationKey)
                assertFalse(LiveReminderPolicy.canRemind(row, base))
                assertFalse(state.canToggle(channel.key, row))
            } else assertNull(loaded)
        }
    }

    @Test fun `redirected guide kept for display cannot authorize a reminder or restart`() = runTest {
        val loader = LiveGuideLoader(this, clock = { base })
        val response = IPTVHttp.Response(200, response("Later"), redirected = true)
        val rows = (loader.schedule(firstProvider, response) as LiveGuideLoader.Schedule.Loaded).programmes
        assertEquals("Later", rows.last().title)
        assertFalse(LiveReminderPolicy.canRemind(rows.last(), base))
        assertNull(LiveGuidePolicy.restartProgramme(rows, base))
        val direct = (loader.schedule(firstProvider, response.copy(redirected = false)) as LiveGuideLoader.Schedule.Loaded).programmes
        assertEquals(direct.first(), LiveGuidePolicy.restartProgramme(direct, base))
        assertNull(LiveGuidePolicy.restartProgramme(listOf(direct.first(), rows.last()), base))
    }
}
