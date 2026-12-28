package com.vortx.android.iptv

import com.vortx.android.engine.EngineState
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.time.Instant
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LiveGuideAdmissionTest {
    private val now = Instant.parse("2027-05-01T05:00:00Z").toEpochMilli()
    private val station = LiveGuideChannel("same", "tv", "One", null, "https://a.example/manifest.json")
    private val other = station.copy(addonBase = "https://b.example/manifest.json")

    private fun show(title: String, offset: Long, id: String? = title) = JSONObject()
        .put("id", id).put("title", title).put("released", Instant.ofEpochMilli(now + offset).toString())

    private fun response(vararg rows: JSONObject, disabled: Boolean = false): String {
        val meta = JSONObject().put("id", station.id).put("type", station.type).put("videos", JSONArray(rows.toList()))
        if (disabled) meta.put("behaviorHints", JSONObject().put("hasScheduledVideos", false))
        return JSONObject().put("meta", meta).toString()
    }

    @Test fun tiedOrRoundedSlotsCannotMarkCreateOrCancelASiblingEvenWithLegacyIds() = runTest {
        for ((first, second) in listOf(0L to 0L, 0L to 120L, 750L to 1100L)) {
            for (ids in listOf(true, false)) {
                var clock = now
                var current = true
                var online = true
                val loader = LiveGuideLoader(this, current = { current }, clock = { clock }) {
                    if (!online) null else response(show("A", 3_600_000 + first, "a".takeIf { ids }),
                        show("B", 3_600_000 + second, "b".takeIf { ids }), show("Manual", 7_200_000, null))
                }
                fun rows() = (loader.schedules.value.getValue(station.stationKey) as LiveGuideLoader.Schedule.Loaded).programmes
                loader.request(station)
                advanceUntilIdle()
                val original = rows()
                val old = LiveReminder(station.key, station.name, "A", original[0].startMs, original[0].endMs,
                    stationKey = station.stationKey)
                val state = LiveTVPreferences.State("viewer", reminders = listOf(old))
                for (row in original.take(2)) {
                    assertNull(row.occurrence)
                    assertFalse("No reminder action for ${row.title}", LiveReminderPolicy.canRemind(row, now))
                    assertFalse(state.canToggle(station.key, row))
                    assertFalse(state.reminded(station.key, row))
                    assertFalse(loader.admitsReminder(station, row))
                }
                val unique = original.last()
                assertTrue(LiveReminderPolicy.canRemind(unique, now))
                assertTrue(state.canToggle(station.key, unique))
                assertTrue(loader.admitsReminder(station, unique))
                assertFalse(loader.admitsReminder(other, unique))
                clock += 900_000
                online = false
                loader.request(station)
                advanceUntilIdle()
                assertTrue(rows().all { !LiveReminderPolicy.canRemind(it, clock) && !state.canToggle(station.key, it) })
                assertTrue(original.none { loader.admitsReminder(station, it) })
                current = false
                assertFalse(loader.admitsReminder(station, unique))
            }
        }
    }

    @Test fun malformedCalendarBoundariesCannotBeNormalisedIntoAnotherAiring() {
        val invalid = listOf("2027-02-29T00:00:00Z", "2027-05-01T24:00:00Z", "2027-05-01T23:59:60Z",
            "+99999999-01-01T00:00:00Z", "2027-05-01T10:30:00+19:00")
        val rows = LiveGuidePolicy.programmes(JSONArray(invalid.map { show("Wrong", 0).put("released", it) }), station)
        assertTrue(rows.isEmpty())
        assertTrue(invalid.none(LiveGuidePolicy::exactProgrammeTime))
    }

    private fun catalogue(provider: LiveGuideChannel, vararg items: JSONObject): Catalog {
        val path = JSONObject().put("type", provider.type).put("id", "channels")
        val request = JSONObject().put("base", provider.addonBase).put("path", path)
        val content = JSONObject().put("type", "Ready").put("content", JSONArray(items.toList()))
        val page = JSONObject().put("request", request).put("content", content)
        return EngineState.parseCatalogs(JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page))).toString()).single()
    }

    @Test fun explicitOptOutSurvivesTheBoardAndPreventsReadsWithoutAffectingOtherProviders() = runTest {
        fun item() = JSONObject().put("type", "tv").put("id", station.id).put("name", station.name)
        val ordinary = catalogue(station, item())
        assertEquals(MetaItem(station.id, MediaType.TV, station.name), ordinary.items.single())
        for (hint in listOf(item().put("hasScheduledVideos", false),
            item().put("behaviorHints", JSONObject().put("hasScheduledVideos", false)),
            item().put("hasScheduledVideos", true).put("behaviorHints", JSONObject().put("hasScheduledVideos", false)))) {
            val suppressed = catalogue(station, hint)
            val independent = catalogue(other, item().put("hasScheduledVideos", true))
            val channels = LiveGuidePolicy.channels(listOf(ordinary, suppressed, independent))
            assertEquals(2, channels.size)
            val reads = mutableListOf<String>()
            val loader = LiveGuideLoader(this, clock = { now }) { url ->
                reads.add(url)
                response(show("Live", 0), show("Later", 1_800_000))
            }
            channels.forEach { loader.request(it) }
            advanceUntilIdle()
            assertEquals(listOf(LiveGuidePolicy.metaUrl(other)), reads)
            assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[station.stationKey])
            assertTrue(loader.schedules.value[other.stationKey] is LiveGuideLoader.Schedule.Loaded)
            assertEquals(listOf(station.stationKey, other.stationKey), GuideBrowse.search(channels,
                loader.schedules.value, now, "", false, GuideFilter.STATIONS).map { it.channel.stationKey })
        }
    }

    @Test fun aDuplicatePreviewCannotHideAnOptOutOrReplaceTheDisplayedStation() {
        val retained = JSONObject().put("id", station.id).put("type", "tv").put("name", "First")
        val other = JSONObject().put("id", station.id).put("type", "tv").put("name", "Second")
            .put("behaviorHints", JSONObject().put("hasScheduledVideos", false))
        val listed = LiveGuidePolicy.channels(listOf(catalogue(station, retained, other))).single()
        assertEquals("First", listed.name)
        assertNull(LiveGuidePolicy.metaUrl(listed))
    }

    @Test fun aLateReplyCannotUndoAStationOptOutDuringABoardChange() = runTest {
        val old = CompletableDeferred<Unit>()
        var firstBoard = true
        var calls = 0
        val loader = LiveGuideLoader(this, clock = { now }) {
            calls++
            old.await()
            response(show("Retired", 0))
        }
        val hint = JSONObject().put("id", station.id).put("type", "tv").put("name", station.name)
            .put("hasScheduledVideos", false)
        val blocked = LiveGuidePolicy.channels(listOf(catalogue(station, hint))).single()
        loader.request(station, stillListed = { firstBoard })
        runCurrent()
        firstBoard = false
        loader.request(blocked)
        old.complete(Unit)
        advanceUntilIdle()
        loader.request(blocked)
        advanceUntilIdle()
        assertEquals(1, calls)
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[station.stationKey])
    }

    @Test fun mixedNewsStationsOnlyContributeActualEvents() {
        val groups = listOf(listOf("News", "Sports"), listOf("News"), listOf("Sports"))
        val mixed = groups.mapIndexed { index, genres ->
            val item = MetaItem("station$index", MediaType.TV, "Coast", genres = genres)
            Catalog("${station.addonBase}|tv|$index", if (index == 2) "News" else "Sports", listOf(item), type = "tv")
        }
        val channels = LiveGuidePolicy.channels(mixed)
        val schedules = channels.associate { channel ->
            channel.stationKey to LiveGuideLoader.Schedule.Loaded(LiveGuidePolicy.programmes(
                JSONArray().put(show("At six", 0)).put(show("Football", 3_600_000)), channel))
        }
        assertEquals(List(3) { "Football" }, GuideBrowse.search(channels, schedules, now, "", true).map { it.programme?.title })
    }

    @Test fun aWithdrawnScheduleImmediatelyRetiresOldRowsAndSuppressesFurtherReads() = runTest {
        var clock = now
        var reads = 0
        val loader = LiveGuideLoader(this, clock = { clock }) {
            if (++reads == 1) response(show("Current", 0), show("Later", 3_600_000))
            else response(disabled = true)
        }
        loader.request(station)
        advanceUntilIdle()
        val original = (loader.schedules.value.getValue(station.stationKey) as LiveGuideLoader.Schedule.Loaded).programmes
        repeat(3) {
            clock += 900_000
            loader.request(station)
            advanceUntilIdle()
            assertFalse(loader.schedules.value[station.stationKey] is LiveGuideLoader.Schedule.Loaded)
            assertFalse(loader.admitsReminder(station, original.last()))
            assertFalse(loader.admitsWatch(station, original.first()))
        }
        assertEquals(2, reads)
    }

    @Test fun anUnidentifiedVetoRetainsOnlyPassiveRowsAndRetriesAfterTheCooldown() = runTest {
        for (missing in listOf(listOf("id"), listOf("type"), listOf("id", "type"))) {
            var clock = now
            var reads = 0
            val good = response(show("Current", 0), show("Later", 3_600_000))
            val unexpected = JSONObject(response(show("Wrong", 0), disabled = true))
            missing.forEach { unexpected.getJSONObject("meta").remove(it) }
            val loader = LiveGuideLoader(this, clock = { clock }) {
                if (++reads == 2) unexpected.toString() else good
            }
            fun rows() = (loader.schedules.value.getValue(station.stationKey) as? LiveGuideLoader.Schedule.Loaded)?.programmes
            loader.request(station)
            advanceUntilIdle()
            val original = requireNotNull(rows())
            clock += 900_000
            loader.request(station)
            advanceUntilIdle()
            assertEquals(listOf("Current", "Later"), rows()?.map { it.title })
            assertTrue(requireNotNull(rows()).all { it.displayOnly && it.occurrence == null })
            assertFalse(loader.admitsWatch(station, original.first()))
            assertFalse(loader.admitsReminder(station, original.last()))
            clock += 30_000
            loader.request(station)
            advanceUntilIdle()
            assertEquals(3, reads)
            assertTrue(loader.admitsWatch(station, original.first()))
            assertTrue(loader.admitsReminder(station, original.last()))
        }
    }

    @Test fun aRedirectCannotWithdrawTheStationEvenWhenItEchoesTheCorrectIdentity() = runTest {
        val loader = LiveGuideLoader(this, clock = { now })
        val negative = IPTVHttp.Response(200, response(show("Wrong", 0), disabled = true), redirected = true)
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedule(station, negative))
        assertNull(loader.schedule(station, negative.copy(redirected = false)))
        val positive = IPTVHttp.Response(200, response(show("Current", 0)), redirected = true)
        assertTrue((loader.schedule(station, positive) as LiveGuideLoader.Schedule.Loaded).programmes.single().displayOnly)
        assertNull(loader.schedule(station.copy(scheduleDisabled = true), positive))
    }

    @Test fun aResponseOptOutCannotPublishProgrammes() = runTest {
        val loader = LiveGuideLoader(this, clock = { now }) { response(show("Wrong", 0), disabled = true) }
        loader.request(station)
        advanceUntilIdle()
        assertEquals(LiveGuideLoader.Schedule.Unavailable, loader.schedules.value[station.stationKey])
    }
}
