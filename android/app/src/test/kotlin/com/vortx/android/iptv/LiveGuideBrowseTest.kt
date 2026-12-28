package com.vortx.android.iptv

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.time.Instant
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveGuideBrowseTest {
    private val now = Instant.parse("2027-04-30T23:45:00Z").toEpochMilli()
    private val one = LiveGuideChannel("one", "tv", "Coast", null, "https://a.example/manifest.json")
    private val two = one.copy(name = "Central", addonBase = "https://b.example/manifest.json")
    private fun video(minutes: Int, name: String) = JSONObject()
        .put("id", "event$minutes").put("title", name)
        .put("released", Instant.ofEpochMilli(now + minutes * 60_000L).toString())
    private fun schedule(station: LiveGuideChannel, vararg videos: JSONObject) =
        LiveGuideLoader.Schedule.Loaded(LiveGuidePolicy.programmes(JSONArray(videos.toList()), station))

    @Test fun providerSignalsStayWithTheirOwnStationAndDoNotRequireASchedule() {
        val item = MetaItem(one.id, MediaType.TV, one.name)
        fun row(station: LiveGuideChannel, label: String, type: String = "tv", channel: MetaItem = item) =
            Catalog("${station.addonBase}|$type|$label", label, listOf(channel), type = type)
        val stations = LiveGuidePolicy.channels(listOf(
            row(one, "All"), row(two, "All", channel = item.copy(name = "Transport")),
            row(one, "Deportes"), row(one, "World", "events", item.copy(id = "2", name = "Stage")),
            row(one, "All", channel = item.copy(id = "3", name = "Arena", genres = listOf("Спорт"))),
        ))
        assertEquals(listOf("Coast", "Stage", "Arena"),
            GuideBrowse.search(stations, emptyMap(), now, "", true).map { it.channel.name })
        assertEquals(1, GuideBrowse.search(stations, emptyMap(), now, "  trAnS ", false).size)
        assertTrue(GuideBrowse.search(stations, emptyMap(), now, "manifest", false).isEmpty())
        assertTrue(GuideBrowse.search(stations, emptyMap(), now, "event2", false).isEmpty())
    }

    @Test fun programmeMetadataTitleAndStationSearchUseOnlyVisibleRowsAndRealTimes() {
        val loaded = mapOf(
            one.stationKey to schedule(one, video(-60, "Cricket"), video(-10, "City v United"),
                video(60, "Cup").put("categories", JSONArray().put("Sport")), video(80, "Morning")),
            two.stationKey to schedule(two, video(0, "Fútbol en directo"), video(10, "A concert").put("genre", "Live event"),
                video(60, "Футбол"), video(80, "News and sport").put("overview", "Live football")),
        )
        fun find(query: String = "", sport: Boolean = true, visible: List<LiveGuideChannel> = listOf(one, two)) =
            GuideBrowse.search(visible, loaded, now, query, sport)
        assertEquals(listOf("City v United", "Fútbol en directo", "A concert", "Cup", "Футбол"),
            find().map { it.programme?.title })
        assertEquals(listOf(GuideSlot.NOW, GuideSlot.NOW, GuideSlot.UPCOMING, GuideSlot.UPCOMING, GuideSlot.UPCOMING),
            find().map { it.programme?.slot(now) })
        assertEquals("Cup", find("cup").single().programme?.title)
        assertEquals(2, find("coast").size)
        assertEquals("News and sport", find("news", false).single().programme?.title)
        assertTrue(find("coast", visible = listOf(two)).isEmpty())
        assertTrue(find("cup", visible = listOf(two)).isEmpty())
        assertTrue(GuideBrowse.search(listOf(two), mapOf(two.stationKey to loaded.getValue(one.stationKey)),
            now, "", true).isEmpty())
        assertTrue(GuideBrowse.search(listOf(one), loaded, now + 10 * 60_000, "City", true).isNotEmpty())
        assertTrue(GuideBrowse.search(listOf(one), loaded, now + 60 * 60_000, "City", true).isEmpty())
    }

    @Test fun unknownEndIsNotPresentedAsAConfirmedHourOrOnNow() {
        val loaded = schedule(one, video(-5, "Football").put("overview", JSONObject.NULL))
        val show = loaded.programmes.single()
        assertFalse(show.knownEnd)
        assertEquals(GuideSlot.STARTED, show.slot(now))
        assertEquals(GuideSlot.UPCOMING, show.slot(now - 6 * 60_000))
        assertNull(show.overview)
        assertEquals(show, GuideBrowse.search(listOf(one), mapOf(one.stationKey to loaded), now, "foot", true)
            .single().programme)
        assertEquals(GuideSlot.ENDED, show.copy(knownEnd = true).slot(show.endMs))
    }

    @Test fun sportsBulletinsAndIncidentalMentionsAreNotFixtures() {
        val sports = one.copy(name = "Sports", eventChannel = true)
        val loaded = schedule(sports, video(-5, "Sports news"), video(5, "Noticias de fútbol"),
            video(10, "Новости спорта"), video(25, "Final"))
        assertEquals(listOf("Final"), GuideBrowse.search(listOf(sports), mapOf(sports.stationKey to loaded),
            now, "", true).mapNotNull { it.programme?.title })
        val ordinary = schedule(one, video(-5, "Transport"), video(5, "The report").put("overview", "Live tennis"))
        assertTrue(GuideBrowse.search(listOf(one), mapOf(one.stationKey to ordinary), now, "", true).isEmpty())
    }

    @Test fun aSportsStationDoesNotTurnUnlabelledSlotsOrNewsCategoriesIntoEvents() {
        val sports = one.copy(eventChannel = true)
        val loaded = schedule(sports, video(-5, "").put("title", JSONObject.NULL),
            video(5, "At six").put("category", "News"), video(10, "Tennis"))
        val result = GuideBrowse.search(listOf(sports), mapOf(sports.stationKey to loaded), now, "", true)
        assertEquals(listOf("Tennis"), result.mapNotNull { it.programme?.title })
    }

    @Test fun aNarrowGuideRetainsUsableProgrammeSpaceAndReadableClockLabels() {
        for (width in listOf(220f, 300f, 640f, 1280f)) {
            val station = GuideBrowse.stationWidth(width, 300f)
            assertTrue(station <= 300f && width - station >= width * 0.55f)
            val stride = GuideBrowse.rulerStride(width - station, 6, 80f)
            assertTrue(stride in 1..6)
            assertTrue((width - station) / 6f * stride >= 80f)
        }
    }

    @Test fun changingTheFilterOrANeighbouringScheduleKeepsStationAndProgrammeKeysStable() {
        val initial = mapOf(one.stationKey to schedule(one, video(-5, "Rugby"), video(50, "Tennis"), video(105, "End")))
        val expanded = initial + (two.stationKey to schedule(two, video(-2, "Cricket"), video(10, "Boxing")))
        fun results(filter: GuideFilter) = GuideBrowse.search(listOf(one, two), expanded, now, "", false, filter)
        assertEquals(listOf("Rugby", "Cricket"), results(GuideFilter.NOW).map { it.programme?.title })
        assertEquals(listOf("Boxing", "Tennis", "End"), results(GuideFilter.UPCOMING).map { it.programme?.title })
        assertTrue(results(GuideFilter.STATIONS).all { it.programme == null })
        val key = GuideBrowse.search(listOf(one), initial, now, "tennis", true).single().key
        assertEquals(key, results(GuideFilter.UPCOMING)[1].key)
        assertFalse(key.contains("example"))
        val duplicates = schedule(one, video(0, "Match"), video(0, "Match"), video(10, "Next"))
        val matches = GuideBrowse.search(listOf(one), mapOf(one.stationKey to duplicates), now, "", false)
        assertEquals(matches.size, matches.distinctBy { it.key }.size)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun aStaleOrFutureListingCannotOpenAsTheCurrentShow() = runTest {
        var at = now
        var active = true
        var calls = 0
        val loader = LiveGuideLoader(this, current = { active }, clock = { at }) {
            calls++
            JSONObject().put("meta", JSONObject().put("id", one.id).put("type", "tv")
                .put("videos", JSONArray().put(video(-5, "Match")).put(video(1, "Film")))).toString()
        }
        loader.request(one)
        advanceUntilIdle()
        val schedules = loader.schedules.value
        val programmes = (schedules.getValue(one.stationKey) as LiveGuideLoader.Schedule.Loaded).programmes
        assertTrue(loader.admitsWatch(one, programmes[0]))
        assertFalse(loader.admitsWatch(two, programmes[0]))
        assertFalse(loader.admitsWatch(one, programmes[1]))
        assertFalse(loader.admitsWatch(one, programmes[0].copy(title = "Old")))
        repeat(3) { GuideBrowse.search(listOf(one, two), schedules, now, "", true) }
        assertEquals(1, calls)
        at += 60_000
        assertFalse(loader.admitsWatch(one, programmes[0]))
        assertFalse(loader.admitsWatch(one, programmes[1]))
        at = now
        active = false
        assertFalse(loader.admitsWatch(one, programmes[0]))
    }

    @Test fun displayChoicesDoNotChangeThePinnedTimeAndNowFollowsAcrossMidnight() {
        val later = now + 90 * 60_000
        for (hours in listOf(2, 3)) {
            val pinned = GuideTimeline(hours).shift(now, 4)
            assertFalse(now in pinned.window(now))
            for (size in GuideSize.entries) {
                assertEquals(size, GuideSize.stored(size.name))
                assertEquals(pinned.window(now), pinned.window(later))
            }
            assertEquals(LiveGuidePolicy.window(later, hours), pinned.reset().window(later))
            assertEquals(LiveGuidePolicy.window(later, hours), GuideTimeline(hours).window(later))
        }
        assertEquals(GuideSize.STANDARD, GuideSize.stored(null))
        assertEquals(GuideSize.STANDARD, GuideSize.stored("invalid"))
        for (tv in listOf(false, true)) {
            val heights = GuideSize.entries.map { it.rowHeight(tv) }
            assertTrue(heights[0] >= 48 && heights[0] < heights[1] && heights[1] < heights[2])
        }
    }
}
