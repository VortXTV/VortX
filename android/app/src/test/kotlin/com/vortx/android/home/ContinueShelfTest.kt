package com.vortx.android.home

import com.vortx.android.engine.EngineState
import com.vortx.android.engine.nativeContinueWatchingItem
import com.vortx.android.model.ContinueSchedule
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Episode
import com.vortx.android.ui.viewmodel.continueSourceTarget
import com.vortx.android.ui.library.FinishWithin
import java.time.Instant
import java.util.TimeZone
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ContinueShelfTest {
    private val now = Instant.parse("2026-03-29T00:00:00Z").toEpochMilli()
    private val day = 86_400_000L
    private val options = ContinueShelfOptions()
    private fun point(id: String, remaining: Long, at: Long = now) =
        JSONObject().put("metaId", id).put("name", id).put("type", "movie").put("videoId", id)
            .put("offsetMs", 120_000).put("durationMs", remaining + 120_000).put("updatedAt", at)
    private fun item(row: JSONObject) = nativeContinueWatchingItem(row, emptyList())
    private val short = item(point("short", 1_800_000))
    private val unknown = MetaItem("unknown", MediaType.MOVIE, "Unknown", progress = .99f, resumeSeconds = 120.0)

    @Test fun filtersExactMillisecondsAndNeverDerivesDurationFromPercent() {
        val cards = listOf(unknown, short, item(point("over", 1_800_001)), item(point("hour", 3_600_000)),
            item(point("overHour", 3_600_001)), item(point("twoHours", 7_200_000)), item(point("overTwo", 7_200_001)))
        assertSame(cards, options.plan(cards, now).items)
        for ((limit, count) in listOf(FinishWithin.THIRTY to 1, FinishWithin.SIXTY to 3, FinishWithin.TWO_HOURS to 5)) {
            val result = options.copy(finish = limit).plan(cards, now)
            assertEquals(cards.drop(1).take(count), result.items)
            assertEquals(listOf(unknown), result.unknown)
            assertSame(short, result.items.first())
        }
    }

    @Test fun damagedDurationsAndUpNextDoNotBorrowTime() {
        val bad = listOf(point("complete", 0), point("negative", 10).put("offsetMs", -1),
            point("broken", 30).put("durationMs", "500000"), point("bad", 20).put("durationMs", 132000.1),
            point("late", 1).put("updatedAt", now + 1), point("badType", 50).put("type", "custom"),
            point("long", Long.MAX_VALUE - 120_000), point("foreign", 1).put("videoId", "wrong"),
            point("cut", 10).put("type", "series").put("videoId", "other:1:1"),
            point("series", 900_000).put("type", "series").put("videoId", "series:1:2")
                .put("watched", true).put("offsetMs", 0)).map(::item) +
            listOf(short.copy(continueWatchingUnavailableMessage = "Unavailable"), short.copy(watched = true),
                short.copy(resumeSeconds = 300.0), short.copy(id = "somethingElse"))
        val result = options.copy(finish = FinishWithin.THIRTY).plan(bad, now)
        assertTrue(result.items.isEmpty())
        assertEquals(bad, result.unknown)
        assertEquals(1_800_000L, short.continueTiming?.remaining(short, now))
    }

    @Test fun idleUsesExactElapsedDaysAndASeparateMissingClockGroup() {
        val a = item(point("a", 1, now - 30 * day))
        val b = item(point("b", 1, now - 30 * day + 1))
        val c = item(point("c", 1, now - 60 * day))
        val d = item(point("d", 2, now + 1))
        val mode = options.copy(idle = true)
        val result = mode.plan(listOf(a, b, unknown, c, d), now)
        assertEquals(listOf(a, c), result.items)
        assertEquals(listOf(unknown, d), result.unknown)
        assertEquals(listOf(a), mode.copy(finish = FinishWithin.THIRTY).plan(
            listOf(a, b, item(point("tooLong", 2_000_000, now - 60 * day))), now).items)
    }

    private fun series(id: String = "show", date: String = "2026-03-28", air: String = "2026-03-30") =
        JSONObject().put("id", id).put("type", "series").put("videos", JSONArray().apply {
            fun add(s: Int, e: Int, release: String) {
                put(JSONObject().put("id", "$id:$s:$e").put("season", s).put("episode", e).put("released", release))
            }
            add(2, 1, air)
            add(1, 2, date)
            add(0, 1, "2026-03-25")
            add(1, 1, "2026-03-01")
        })

    private fun show(
        id: String, date: String, watched: JSONArray = JSONArray().put("$id:1:1"),
        air: String = "2026-03-30", finished: Boolean = false,
    ): MetaItem {
        val raw = series(id, date, air)
        val card = item(point(id, 45_000).put("type", "series").put("videoId", "$id:1:2")
            .apply { if (finished) put("watched", true).put("offsetMs", 0) })
        val schedule = requireNotNull(ContinueSchedule.from(raw))
        return card.copy(continueTiming = card.continueTiming?.withSchedule(card, schedule,
            JSONObject().put(id, watched)))
    }

    @Test fun freshInventoryCountsOnlyRealUnwatchedAiredRegularEpisodesAndKeepsTiesStable() {
        val earlier = show("earlier", "2026-03-22")
        val newer = show("newer", "2026-03-28")
        val tied = show("tied", "2026-03-28")
        val cards = listOf(unknown, earlier, short, newer, tied)
        val sorted = options.copy(lastAir = true).plan(cards, now)
        assertEquals(listOf(newer, tied, earlier, unknown, short), sorted.items)
        val air = requireNotNull(newer.continueTiming?.air(newer, now))
        assertEquals(1, air.left)
        assertEquals(now - day, air.lastAt)
        assertEquals(1L, air.daysUntilNext)
        assertEquals(2, air.next?.season)
        assertEquals(1, air.next?.episode)
        assertEquals(2, newer.continueTiming.air(newer, now + day)?.left)
        assertNull(newer.continueTiming.air(newer, now + day)?.daysUntilNext)
        val bad = show("bad", "2026-03-28", JSONArray().put("unrelated:1:1"))
        assertNull(bad.continueTiming?.air(bad, now)?.left)
        assertNull(newer.continueTiming.air(newer.copy(id = "other"), now))
    }

    @Test fun utcCalendarDaysDoNotMoveWithDstAndOffsetTimestampsDoNotAirEarly() {
        val original = TimeZone.getDefault()
        try {
            for (zone in listOf("Europe/London", "America/Los_Angeles", "Pacific/Auckland")) {
                TimeZone.setDefault(TimeZone.getTimeZone(zone))
                val row = show("show", "2026-03-28", air = "2026-03-29T02:30:00+02:00")
                val timing = requireNotNull(row.continueTiming)
                assertEquals(0L, timing.air(row, now)?.daysUntilNext)
                assertEquals(1, timing.air(row, now + 1_799_999)?.left)
                assertNull(timing.air(row, now + 1_800_000)?.daysUntilNext)
                assertEquals(2, timing.air(row, now + 1_800_000)?.left)
                assertNull(timing.air(row, now + day)?.next)
            }
        } finally { TimeZone.setDefault(original) }
    }

    @Test fun noGuessedSeasonOrDateFromSparsePrivateOrMalformedInventory() {
        val changes = listOf<(JSONObject) -> Unit>(
            { it.put("id", "another:1:2") }, { it.remove("season") }, { it.put("episode", "2") },
            { it.put("episode", 1).put("id", "show:1:1") }, { it.put("episode", 8).put("id", "show:1:8") },
            { it.put("released", "2026-02-30") }, { it.remove("released") }, { it.put("private", true) },
            { it.put("behaviorHints", JSONObject().put("isLive", true)) }, { it.put("isDraft", true) },
        )
        for (change in changes) {
            val raw = series()
            change(raw.getJSONArray("videos").getJSONObject(1))
            assertNull(raw.toString(), ContinueSchedule.from(raw))
        }
        assertNull(ContinueSchedule.from(series().put("hasMore", true)))
        val raw = series()
        raw.getJSONArray("videos").put("discarded by display parser")
        assertNull(ContinueSchedule.from(raw))
    }

    @Test fun handlesTenThousandWithUnknownSeparateAndNoReordering() {
        val cards = (1..10_000).map { if (it % 3 == 0) unknown.copy(id = "u$it") else item(point("m$it", it.toLong())) }
        val plan = options.copy(lastAir = true, finish = FinishWithin.THIRTY).plan(cards, now)
        assertEquals(6667, plan.items.size)
        assertEquals(3333, plan.unknown.size)
        assertEquals(cards.filterIndexed { index, _ -> index % 3 != 2 }, plan.items)
    }

    @Test fun localOptionsAreIndependentAndStaleProfileOrSnapshotCannotWrite() {
        val access = Any()
        val a = HomeLayoutStore.Owner("a", "p", 1L, access)
        val b = HomeLayoutStore.Owner("b", "p", 1L, access)
        var owner: HomeLayoutStore.Owner? = a
        val memory = mutableMapOf<String, String>()
        val store = ContinueShelfStore({ owner }, memory::get) { key, text ->
            if (text == null) memory.remove(key) else memory[key] = text
        }
        val chosen = options.copy(art = ContinueArt.POSTER, badge = false, labels = false,
            touch = ContinueAction.SOURCES, tv = ContinueAction.DETAILS)
        assertTrue(store.save(a, options, chosen))
        assertFalse(store.save(a, options, chosen.copy(tv = ContinueAction.PLAY)))
        assertEquals(chosen, store.read(a))
        assertFalse(memory.values.any { "short" in it })
        owner = b
        assertEquals(options, store.read(b))
        assertFalse(store.save(a, chosen, options))
        owner = a.copy(mount = 2L)
        assertFalse(store.save(a, chosen, options))
        assertEquals(chosen, store.read(owner))
        owner = null
        assertFalse(store.save(a, chosen, options))
        store.forget("a", "p")
        assertTrue(memory.isEmpty())
        assertEquals(options, ContinueShelfOptions.decode("garbage"))
    }

    @Test fun touchAndRemoteDispatchOnlyTheSelectedCurrentRoute() {
        var live = true
        val card = short.copy(continueWatchingAdmission = ContinueWatchingAdmission { live })
        val chosen = options.copy(touch = ContinueAction.SOURCES, tv = ContinueAction.DETAILS)
        val actions = mutableListOf<String>()
        fun activate(prefs: ContinueShelfOptions, tv: Boolean) {
            prefs.activate(card, tv, { actions.add("play") }, {
                actions.add(if (it.continueWatchingAdmission?.sourceChoice === card) "sources" else "details")
            })
        }
        activate(options, true)
        activate(options, false)
        activate(chosen, true)
        activate(chosen, false)
        live = false
        activate(chosen, true)
        activate(chosen, false)
        activate(options, true)
        assertEquals(listOf("play", "play", "details", "sources"), actions)
    }

    @Test fun chooseSourceRejectsAChangedPositionMissingEpisodeOrForeignTitle() {
        var live = true
        var position = true
        val grant = ContinueWatchingAdmission(acceptsPosition = { position }) { live }
        val card = short.copy(continueWatchingAdmission = grant)
        val choice = ContinueWatchingAdmission(sourceChoice = card, acceptsPosition = grant::canStart,
            acceptsCapture = grant::isCurrent)
        val movie = MetaDetail(short.id, short.type, short.name)
        assertTrue(continueSourceTarget(choice, movie, null))
        assertFalse(continueSourceTarget(grant, movie, null))
        assertFalse(continueSourceTarget(choice, movie.copy(id = "other"), null))
        assertFalse(continueSourceTarget(choice, movie, "episode"))
        val show = show("show", "2026-03-15").copy(continueWatchingAdmission = grant)
        val episode = Episode("show:1:2", "Chapter", 1, 2)
        val series = MetaDetail(show.id, show.type, show.name, videos = listOf(episode))
        val select = ContinueWatchingAdmission(sourceChoice = show, acceptsPosition = grant::canStart,
            acceptsCapture = grant::isCurrent)
        assertTrue(continueSourceTarget(select, series, episode.id))
        assertFalse(continueSourceTarget(select, series.copy(videos = emptyList()), episode.id))
        assertFalse(continueSourceTarget(select, series, "show:1:1"))
        position = false
        assertFalse(continueSourceTarget(select, series, episode.id))
        assertFalse(continueSourceTarget(choice, movie, null))
        position = true
        live = false
        assertFalse(continueSourceTarget(choice, movie, null))
    }

    @Test fun strictDisplayProjectionRetainsOnlyTheOriginalInventory() {
        val raw = series().put("name", "Series")
        val root = JSONObject().put("metaItems", JSONArray().put(JSONObject().put("content",
            JSONObject().put("type", "Ready").put("content", raw))))
        assertNotNull(EngineState.parseMetaDetail(root.toString())?.continueSchedule)
        raw.getJSONArray("videos").put(JSONObject.NULL)
        val detail = requireNotNull(EngineState.parseMetaDetail(root.toString()))
        assertEquals(4, detail.videos.size)
        assertNull(detail.continueSchedule)
    }

    @Test fun secondsOnLocalCardsAndMillisOnRetainedCardsAgreeAtTheIdleBoundary() {
        val recent = item(point("now", 500, now / 1000))
        val idle = item(point("idle", 500, now / 1000 - 30 * 86400))
        val almost = item(point("almost", 500, now / 1000 - 30 * 86400 + 1))
        assertEquals(now, recent.continueWatchingActivityAtMillis)
        assertEquals(listOf(idle), options.copy(idle = true).plan(listOf(recent, idle, almost), now).items)
        assertEquals(listOf(recent, almost, idle), boundContinueWatching(listOf(idle, recent, almost),
            ContinueWatchingWindow.LAST_90_DAYS, now))
        assertEquals(500L, recent.continueTiming?.remaining(recent, now))
        for (bad in listOf<Any>(0L, -1, "123", 12.7, Long.MAX_VALUE)) {
            assertNull(item(point("bad", 0).put("updatedAt", bad)).continueWatchingActivityAtMillis)
        }
    }

    @Test fun aLiveRewatchIsStillRemainingAndAnUpNextAnchorIsAlreadyFinished() {
        val completed = JSONArray().put("rewatch:1:1").put("rewatch:1:2")
        val rewatch = show("rewatch", "2026-03-20", completed)
        val finished = show("finished", "2026-03-20", finished = true)
        assertEquals(1, rewatch.continueTiming?.air(rewatch, now)?.left)
        assertEquals(0, finished.continueTiming?.air(finished, now)?.left)
        assertNull(finished.continueTiming?.remaining(finished, now))
    }

    @Test fun futureAnchorWithholdsInformationUntilItAirs() {
        val row = show("show", "2026-03-29T00:00:01Z")
        val timing = requireNotNull(row.continueTiming)
        assertNull(timing.air(row, now))
        assertNull(timing.remaining(row, now))
        assertEquals(1, timing.air(row, now + 1000)?.left)
    }

    @Test fun explicitVetoAndConflictingIdentitiesNeverBecomeAiringEvidence() {
        val vetoes = mapOf("isReleased" to false, "released" to false, "available" to false, "isTrailer" to true,
            "scheduled" to true, "isHidden" to true, "isPrivate" to true, "isLive" to "true",
            "metaId" to "other", "seriesId" to "other", "parentId" to "other", "videoId" to "show:1:7",
            "isAvailable" to false, "isUpcoming" to true, "season" to 5, "episode" to 9, "type" to "channel")
        for ((field, value) in vetoes) for (nested in listOf(true, false)) {
            val raw = series()
            val row = raw.getJSONArray("videos").getJSONObject(1)
            if (nested) row.put("behaviorHints", JSONObject().put(field, value)) else row.put(field, value)
            assertNull("field=$field, nested=$nested", ContinueSchedule.from(raw))
        }
    }

    @Test fun readOnlyCardsCannotBorrowLocalFactsOrBeRemovedByLocalFilters() {
        val rows = listOf(unknown, short)
        val result = options.copy(idle = true, lastAir = true, finish = FinishWithin.THIRTY).plan(rows, now, true)
        assertSame(rows, result.items)
        assertTrue(result.unknown.isEmpty())
    }

    @Test fun onlyAnActualVisibleTvFocusCanFinishADwell() {
        val focus = ContinueShelfFocus()
        val before = listOf(short, unknown)
        assertFalse(focus.retained(short, before))
        focus.focus(short)
        assertTrue(focus.retained(short, before))
        assertFalse(focus.retained(short, listOf(unknown)))
        assertFalse(focus.retained(short, listOf(short.copy())))
        focus.focus(unknown)
        focus.blur(short)
        assertTrue(focus.retained(unknown, before))
        focus.blur(unknown)
        assertFalse(focus.retained(unknown, before))
    }

    @Test fun spellingAndNestedHintsNeverOverrideTheInventory() {
        val vetoes = mapOf("video_id" to "wrong", "metaID" to "wrong", "series_id" to "wrong",
            "is_live" to true, "is_trailer" to true, "partNumber" to 2, "special" to true, "is_special" to true,
            "part_count" to 2, "is-available" to false, "episode_number" to 47, "is_partial" to true,
            "is_Aired" to "false", "seasonNumber" to 42, "is_released" to false, "status" to "unreleased")
        for ((key, bad) in vetoes) for (container in listOf(null, "behaviorHints", "behavior_hints")) {
            val raw = series()
            val row = raw.getJSONArray("videos").getJSONObject(1)
            if (container == null) row.put(key, bad) else row.put(container, JSONObject().put(key, bad))
            assertNull("field=$key, container=$container", ContinueSchedule.from(raw))
        }
        val credible = series()
        credible.getJSONArray("videos").getJSONObject(1).put("behaviorHints",
            JSONObject().put("video_id", "show:1:2").put("seriesID", "show").put("is_live", false))
        assertNotNull(ContinueSchedule.from(credible))
        assertNull(ContinueSchedule.from(series().put("number_of_episodes", 17)))
        assertNull(ContinueSchedule.from(series().put("numberOfSeasons", 8)))
    }
}
