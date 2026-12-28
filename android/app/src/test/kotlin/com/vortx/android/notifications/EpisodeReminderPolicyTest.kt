package com.vortx.android.notifications

import com.vortx.android.home.UpcomingMetaFetcher
import com.vortx.android.home.UpcomingMetaResponse
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant
import java.time.ZoneId

class EpisodeReminderPolicyTest {
    private val owner = checkNotNull(EpisodeNotificationOwner.parse("a".repeat(64), "first"))
    private val sibling = checkNotNull(EpisodeNotificationOwner.parse("a".repeat(64), "second"))
    private val other = checkNotNull(EpisodeNotificationOwner.parse("b".repeat(64), "first"))
    private val disk = mutableMapOf<String, String>()
    private fun open() = EpisodeReminderStore(disk::get, clock = { 0L }) { entries ->
        disk.putAll(entries)
        true
    }
    private val zone = ZoneId.of("America/New_York")
    private fun at(time: String) = Instant.parse(time).toEpochMilli()
    private val first = at("2026-05-01T03:59:59Z")
    private val midnight = at("2026-05-01T04:00:00Z")
    private fun deliver(
        id: String, air: Long = first, now: Long = air, viewer: EpisodeNotificationOwner = owner,
        queue: String = open().activate(viewer)!!, number: Int = 1,
    ) = open().reserve(viewer, queue, UpcomingEpisodeAlert(id, air, 1, number), now, zone)

    @Test fun defaultsAndSeriesChoicesAreLocalToOneOwner() {
        val prefs = EpisodeReminderSettings()
        assertEquals(prefs, open().settings(owner))
        assertEquals(0, prefs.limit)
        assertFalse(prefs.quiet)
        val muted = prefs.withSeries("tt100", false)
        assertTrue(open().save(owner, prefs, muted))
        assertFalse(open().save(owner, prefs, prefs.copy(limit = 1)))
        assertFalse(deliver("tt100"))
        assertTrue(deliver("tt200"))
        assertTrue(deliver("tt100", viewer = sibling))
        assertTrue(deliver("tt100", viewer = other))
        assertEquals(prefs, open().settings(sibling))
        assertEquals(prefs, open().settings(other))
        assertTrue(open().save(owner, muted, muted.withSeries("tt100", true)))
        assertTrue(deliver("tt100", midnight))
        assertFalse(disk.toString().contains("tt100"))
        assertFalse(disk.toString().contains("first"))
    }

    @Test fun repeatedDeliveryAndSettingsEditsNeverRestartTodaysAllowance() {
        for (cap in listOf(1, 3, 5, 0)) {
            disk.clear()
            val prefs = EpisodeReminderSettings(limit = cap)
            assertTrue(open().save(owner, EpisodeReminderSettings(), prefs))
            for (i in 1..7) {
                assertEquals(cap == 0 || i <= cap, deliver("tt$i"))
                assertFalse(deliver("tt$i"))
            }
            assertTrue(open().save(owner, prefs, prefs.copy(limit = 1)))
            assertFalse(deliver("tt8"))
            assertTrue(deliver("tt1", midnight, number = 2))
            assertFalse(deliver("tt2", midnight, number = 2))
        }
    }

    @Test fun correctedTimesCannotReviveQuietOrCappedAlertsButFutureWorkRemainsEligible() {
        val prefs = EpisodeReminderSettings(limit = 1, quiet = true, start = 22, end = 7)
        assertTrue(open().save(owner, EpisodeReminderSettings(), prefs))
        val end = at("2026-05-01T11:00:00Z")
        assertFalse(deliver("tt42", end - 60_000))
        assertFalse(deliver("tt42", end + 60_000))
        assertFalse(deliver("tt43", end + 60_000, now = end))
        assertTrue(deliver("tt43", end + 60_000))
        assertFalse(deliver("tt44", end + 120_000))
        val tomorrow = at("2026-05-02T11:00:00Z")
        assertFalse(deliver("tt44", tomorrow))
        assertTrue(deliver("tt44", tomorrow, number = 2))
    }

    @Test fun suppressedAlertsAreSkippedAndCannotBecomeTomorrowBacklog() {
        val prefs = EpisodeReminderSettings(quiet = true, start = 22, end = 8)
        assertTrue(open().save(owner, EpisodeReminderSettings(), prefs))
        val before = at("2026-05-01T01:59:59Z")
        val start = before + 1_000
        val end = at("2026-05-01T12:00:00Z")
        assertTrue(deliver("tt1", before))
        assertFalse(deliver("tt2", start))
        assertFalse(deliver("tt3", before, start))
        assertFalse(deliver("tt4", midnight))
        assertFalse(deliver("tt5", end - 1, end))
        assertTrue(deliver("tt6", end))
        assertFalse(deliver("tt7", end + 1, end))
        assertFalse(deliver("tt8", before, end))
        assertFalse(deliver("tt9", 0L, end))
        val day = prefs.copy(start = 8, end = 17)
        assertTrue(open().save(owner, prefs, day))
        assertFalse(deliver("tt10", end))
        assertTrue(deliver("tt11", at("2026-05-01T21:00:00Z")))
    }

    @Test fun dstAndDateChangesUseTheDeviceCalendar() {
        val prefs = EpisodeReminderSettings(limit = 1)
        assertTrue(open().save(owner, EpisodeReminderSettings(), prefs))
        assertTrue(deliver("tt1", at("2026-11-01T05:30:00Z")))
        assertFalse(deliver("tt2", at("2026-11-01T06:30:00Z")))
        assertFalse(deliver("tt3", at("2026-11-02T04:59:59Z")))
        assertTrue(deliver("tt4", at("2026-11-02T05:00:00Z")))
        assertFalse(deliver("tt5", first, midnight))
    }

    @Test fun retiredQueuesCannotFollowAnAccountOrProfileRoundTrip() {
        val original = checkNotNull(open().activate(owner))
        assertEquals(original, open().activate(owner))
        open().activate(sibling)
        assertNotEquals(original, open().activate(owner))
        assertFalse(deliver("tt1", queue = original))
        val current = checkNotNull(open().activate(owner))
        open().retire()
        assertFalse(deliver("tt2", queue = current))
        assertTrue(deliver("tt2"))
        assertFalse(deliver("tt2"))
    }

    @Test fun invalidSettingsAndStorageFailuresAreClosedUntilAnExplicitRepair() {
        val prefs = EpisodeReminderSettings()
        for (bad in listOf(prefs.copy(start = -1), prefs.copy(end = 24), prefs.copy(start = 8),
            prefs.copy(limit = -1), prefs.copy(limit = 2))) assertFalse(open().save(owner, prefs, bad))
        assertTrue(open().save(owner, prefs, prefs.copy(limit = 5)))
        disk[disk.keys.single()] = "unknown"
        assertNull(open().settings(owner))
        assertFalse(deliver("tt1"))
        assertTrue(open().save(owner, null, prefs))
        val queue = checkNotNull(open().activate(owner))
        val failed = EpisodeReminderStore(disk::get) { false }
        assertFalse(failed.reserve(owner, queue, UpcomingEpisodeAlert("tt1", first, 1, 1), first, zone))
        assertTrue(deliver("tt1"))
    }

    @Test fun onlySupportedSavedShowsEnterTheSweepAndEditor() {
        fun item(id: String, type: MediaType = MediaType.SERIES) = MetaItem(id, type, "Example")
        val saved = listOf(item("tt1", MediaType.MOVIE), item("tt2"), item("tmdb:3"), item("tt2"),
            item(""), item("local:4"), item("tmdb:"), item("tt\n5"), item("tt4?key=value"), item("tmdb:5/extra"))
        val settings = EpisodeReminderSettings().withSeries("tt2", false)
        val choices = saved.episodeReminderSeries()
        assertEquals(listOf("tt2", "tmdb:3"), choices.map { it.id })
        assertEquals(listOf("tmdb:3"), choices.filter { settings.enabled(it.id) }.map { it.id })
    }

    @Test fun staleRetriesAndFutureSpoilersAreNotAdmitted() {
        assertFalse(deliver("tmdb:1", first + 1, first))
        assertFalse(deliver("tt1", first, first + 86_400_000))
    }

    @Test fun onlyMetadataValidatedJobsFromTheCurrentQueueCanRetry() {
        val original = checkNotNull(open().activate(owner))
        assertFalse(matchesEpisodeQueue(original, null))
        val old = original.replaceFirst("v4/", "v3/")
        assertFalse(matchesEpisodeQueue(old, old))
        assertTrue(matchesEpisodeQueue(original, original))
        assertFalse(matchesEpisodeQueue(original, ""))
        open().retire()
        val replacement = checkNotNull(open().activate(owner))
        assertFalse(matchesEpisodeQueue(replacement, original))
        assertFalse(matchesEpisodeQueue(replacement, null))
    }

    @Test fun timestampsAreNeverTruncatedIntoEarlierDates() {
        assertNull(episodeRelease("2026-05-01"))
        assertEquals(midnight, episodeRelease("2026-05-01T06:00:00+02:00")?.toEpochMilli())
        assertNull(episodeRelease("2026-05-01T01:00:00"))
        assertNull(episodeRelease("2026-05-01T22:bad"))
        assertNull(episodeRelease("2026-02-30"))
        assertNull(episodeRelease("9999999-01-01"))
    }

    @Test fun localReconciliationKeepsFutureWorkOnlyForEligibleOwnersAndShows() {
        val future = setOf(owner.eventKey("tt1", midnight))
        assertTrue(owner.retainsWork(future, setOf("tt1"), null, first))
        assertFalse(sibling.retainsWork(future, setOf("tt1"), null, first))
        assertFalse(owner.retainsWork(future, emptySet(), null, first))
    }

    @Test fun concurrentWorkersShareAnAtomicDailyAllowance() {
        val queue = checkNotNull(open().activate(owner))
        assertTrue(open().save(owner, EpisodeReminderSettings(), EpisodeReminderSettings(limit = 3)))
        val pool = java.util.concurrent.Executors.newFixedThreadPool(4)
        try {
            val attempts = (0..31).map { i ->
                pool.submit<Boolean> { deliver("tt${i % 8}", queue = queue) }
            }
            assertEquals(3, attempts.count { it.get() })
        } finally {
            pool.shutdownNow()
        }
    }

    @Test fun invalidDeliveryEvidencePausesRemindersUntilExplicitlyRepaired() {
        assertTrue(deliver("tt1"))
        disk[disk.keys.single { it.startsWith("delivered/") }] = "corrupted"
        assertNull(open().settings(owner))
        assertFalse(deliver("tt2"))
        assertTrue(open().save(owner, null, EpisodeReminderSettings()))
        assertTrue(deliver("tt3", midnight))
    }

    @Test fun changingPreferencesCannotReviveEarlierAirTimes() {
        val delayed = first - 120_000
        val store = open()
        val muted = EpisodeReminderSettings().withSeries("tt1", false)
        assertTrue(store.save(owner, EpisodeReminderSettings(), muted, delayed - 1))
        assertTrue(store.save(owner, store.settings(owner), EpisodeReminderSettings(), delayed + 1))
        assertFalse(deliver("tt1", delayed, first))
        assertTrue(deliver("tt2", first))
    }

    @Test fun notificationTextIsGenericForProtectedAndSharedProfiles() {
        val viewer = com.vortx.android.profile.UserProfile(id = "viewer", name = "Test", avatar = "", isOwner = true)
        assertTrue(episodeTitleAllowed(listOf(viewer)))
        assertFalse(episodeTitleAllowed(listOf(viewer.copy(pin = "protected"))))
        assertFalse(episodeTitleAllowed(listOf(viewer.copy(isKids = true))))
        assertFalse(episodeTitleAllowed(listOf(viewer.copy(isOwner = false))))
        assertFalse(episodeTitleAllowed(listOf(viewer, viewer.copy(id = "second"))))
        assertFalse(episodeTitleAllowed(emptyList()))
    }

    @Test fun severeClockChangesCannotTurnInvalidWorkIntoAlerts() {
        val due = owner.eventKey("tt1", first)
        val remoteFuture = owner.eventKey("tt1", first + 60L * 86_400_000)
        assertFalse(owner.retainsWork(setOf(remoteFuture), setOf("tt1"), null, first))
        assertTrue(owner.retainsWork(setOf(due), setOf("tt1"), null, first))
    }

    @Test fun mutingAFirstPageSeriesFreesItsPlaceInTheExistingSweep() {
        val shows = (1..61).map { MetaItem("tt$it", MediaType.SERIES, "Example $it") }
        val all = EpisodeReminderSettings()
        assertEquals(shows.take(60), all.forSweep(shows))
        val selected = all.withSeries("tt1", false)
        assertEquals(shows.drop(1), selected.forSweep(shows))
    }

    private val air = "2026-05-01T06:00:00+02:00"
    private fun video(id: String = "tt42:1:2", number: Int = 2, released: String = air) =
        JSONObject().put("id", id).put("season", 1).put("episode", number).put("released", released)

    private fun metadata(vararg videos: JSONObject) = JSONObject().put("id", "tt42").put("type", "series")
        .put("videos", JSONArray(videos.toList()))

    private fun sweep(vararg responses: JSONObject): UpcomingEpisodeAlert? = runBlocking {
        val fake = UpcomingMetaFetcher { index, type, id ->
            assertEquals(MediaType.SERIES, type)
            assertEquals("tt42", id)
            UpcomingMetaResponse.Success(JSONObject().put("meta", responses[index.toInt()]))
        }
        nextEpisodeAlert(MetaItem("tt42", MediaType.SERIES, "Example"), responses.indices.map(Int::toString),
            Instant.ofEpochMilli(first), Instant.ofEpochMilli(midnight + 86_400_000L), fake)
    }

    @Test fun aWrongSeriesOrMovieCannotClaimAnotherSavedSeries() {
        val mismatch = metadata(video()).put("id", "tt43")
        assertNull(sweep(mismatch))
        assertNull(sweep(metadata(video()).put("type", "movie")))
        assertNull(sweep(metadata(video()).apply { remove("id") }))
        assertNull(sweep(metadata(video()).apply { remove("type") }))
        assertEquals(UpcomingEpisodeAlert("tt42", midnight, 1, 2), sweep(mismatch, metadata(video())))
    }

    @Test fun liveSchedulesAtEitherLevelAreNeverEpisodeAlerts() {
        for (flag in listOf("isLive", "live", "hasScheduledVideos", "scheduled", "isScheduled")) {
            for (nested in listOf(true, false)) {
                fun mark(row: JSONObject) = if (nested) row.put("behaviorHints", JSONObject().put(flag, true))
                    else row.put(flag, true)
                assertNull(sweep(mark(metadata(video()))))
                assertNull(sweep(metadata(mark(video()))))
            }
        }
        assertNull(sweep(metadata(video().put("type", "Sports"))))
        assertNull(sweep(metadata(video().put("type", "movie"))))
        assertEquals(UpcomingEpisodeAlert("tt42", midnight, 1, 2), sweep(metadata(video().put("live", false))))
    }

    @Test fun remindersRequireAnIdentifiableUnambiguousEpisode() {
        val bad = listOf(video("tt43:1:2"), video("tt42:3:2"), video("tt42"), video(""),
            video().apply { remove("episode") }, video().apply { remove("season") }, video().apply { remove("id") },
            video().put("season", -1), video().put("episode", 0), video().put("episode", "2"),
            video().put("episode", 2.5), video().put("seriesId", "tt43"), video().put("metaId", "tt43"))
        for (row in bad) assertNull(sweep(metadata(row)))
        assertNull(sweep(metadata(video(), video("another"))))
        assertNull(sweep(metadata(video("same"), video("same", 3))))
        assertEquals(UpcomingEpisodeAlert("tt42", midnight, 1, 2), sweep(metadata(video("opaque"))))
    }

    @Test fun onlyAnOffsetQualifiedDateInsideTheWindowCanWin() {
        val later = video("tt42:1:4", 4, "2026-05-01T04:30:00Z")
        val noTime = video("tt42:1:1", 1, "2026-05-01")
        assertNull(sweep(metadata(noTime)))
        assertNull(sweep(metadata(video(released = "2026-05-01T05:00:00"))))
        assertNull(sweep(metadata(video(released = "2026-05-01T03:59:59Z"))))
        assertNull(sweep(metadata(video(released = "2026-05-02T04:00:00Z"))))
        assertEquals(UpcomingEpisodeAlert("tt42", midnight, 1, 2), sweep(metadata(noTime, later, video())))
        assertEquals(UpcomingEpisodeAlert("tt42", midnight + 1_800_000L, 1, 4),
            sweep(metadata(video().put("isLive", true), later)))
    }

    @Test fun absentOrInvalidWorkCoordinatesFailBeforeConsumingTheBudget() {
        val store = open()
        val queue = checkNotNull(store.activate(owner))
        assertTrue(store.save(owner, EpisodeReminderSettings(), EpisodeReminderSettings(limit = 1)))
        val plan = UpcomingEpisodeAlert("tt1", first, 1, 1)
        for (invalid in listOf(plan.copy(season = -1), plan.copy(episode = 0),
            plan.copy(season = Int.MAX_VALUE), plan.copy(episode = Int.MAX_VALUE))) {
            assertFalse(store.reserve(owner, queue, invalid, first, zone))
        }
        assertTrue(store.reserve(owner, queue, plan, first, zone))
    }

    @Test fun aCorrectedAirTimeCannotReplayAnEpisodeAlreadyDelivered() {
        val firstPlan = checkNotNull(sweep(metadata(video())))
        val revised = checkNotNull(sweep(metadata(video(released = "2026-05-01T05:00:00Z"))))
        val next = checkNotNull(sweep(metadata(video("tt42:1:3", 3, "2026-05-01T06:00:00Z"))))
        fun post(plan: UpcomingEpisodeAlert, viewer: EpisodeNotificationOwner = owner): Boolean {
            val store = open()
            return store.reserve(viewer, checkNotNull(store.activate(viewer)), plan, plan.airEpochMillis, zone)
        }
        assertTrue(post(firstPlan))
        assertFalse(post(revised))
        assertTrue(post(revised, sibling))
        assertTrue(post(next))
        assertTrue(post(revised.copy(season = 2, airEpochMillis = midnight + 3L * EPISODE_DAY_MILLIS)))
        open().retire()
        assertFalse(post(revised.copy(airEpochMillis = midnight + 90L * EPISODE_DAY_MILLIS)))
    }
}
