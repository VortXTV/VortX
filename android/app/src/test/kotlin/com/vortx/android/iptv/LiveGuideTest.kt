package com.vortx.android.iptv

import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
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
        assertEquals("https://iptv.vortx.tv/c/slug/meta/tv/vortx-iptv:ab%2Fc%20d.json", LiveGuidePolicy.metaUrl(channel))
        assertNull(LiveGuidePolicy.metaUrl(channel.copy(addonBase = "https://a.example/")))
        val channels = LiveGuidePolicy.channels(listOf(
            Catalog("https://a/manifest.json|tv|x", "A", listOf(MetaItem("1", MediaType.TV, "One"), MetaItem("2", MediaType.TV, "Two"))),
            Catalog("https://b/manifest.json|tv|y", "B", listOf(MetaItem("1", MediaType.TV, "One again"), MetaItem("1", MediaType.CHANNEL, "Other type"))),
        ))
        assertEquals(listOf("One", "Two", "Other type"), channels.map { it.name })
        assertEquals("https://a/manifest.json", channels[0].addonBase)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `the loader fetches each schedule once and marks failures unavailable`() = runTest {
        val fetched = mutableListOf<String>()
        val loader = LiveGuideLoader(this) { url ->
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

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `schedule identity requires the exact station and a unique real provider event`() = runTest {
        val first = LiveGuideChannel("same", "tv", "One", null, "https://a.example/private/manifest.json")
        val other = first.copy(addonBase = "https://b.example/manifest.json")
        val typed = first.copy(type = "channel")
        val schedules = mutableListOf<List<LiveGuideProgramme>>()
        val loader = LiveGuideLoader(this, onLoaded = { _, items -> schedules += items }) { url ->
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
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `unattributed or contradictory metadata never moves a reminder`() = runTest {
        val channel = LiveGuideChannel("one", "tv", "One", null, "https://a.example/manifest.json")
        for (metadata in listOf(JSONObject(), JSONObject().put("type", "tv").put("id", "other"),
            JSONObject().put("type", "channel").put("id", "one"))) {
            val loader = LiveGuideLoader(this) {
                JSONObject().put("meta", metadata.put("videos", JSONArray(listOf(video("ev", "Film", iso(10)))))).toString()
            }
            loader.request(channel)
            advanceUntilIdle()
            val loaded = loader.schedules.value[channel.stationKey] as? LiveGuideLoader.Schedule.Loaded
            assertNull(loaded?.programmes?.single()?.occurrence)
            if (!metadata.has("id")) assertEquals(channel.stationKey, loaded?.programmes?.single()?.stationKey)
        }
    }
}
