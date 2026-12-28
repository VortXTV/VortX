package com.vortx.android.home

import com.vortx.android.iptv.GuideAdjustment
import com.vortx.android.iptv.GuideEdits
import com.vortx.android.iptv.guideSource
import com.vortx.android.iptv.releaseProgrammeKey
import com.vortx.android.iptv.IPTVHttp
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveGuidePolicy
import com.vortx.android.iptv.ReleaseProgrammes
import com.vortx.android.model.Episode
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.notifications.EpisodeNotificationOwner
import com.vortx.android.notifications.EpisodeReminderSettings
import com.vortx.android.notifications.EpisodeReminderStore
import com.vortx.android.notifications.UpcomingEpisodeAlert
import java.time.DayOfWeek
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ReleaseScheduleTest {
    private val show = MetaItem("tt1000001", MediaType.SERIES, "Shared name")
    private val movie = MetaItem("tt1000002", MediaType.MOVIE, "Shared name")
    private val owner = ReleaseCalendarOwner("profile", 1)
    private val viewer = checkNotNull(EpisodeNotificationOwner.parse("a".repeat(64), "profile"))
    private val zone = ZoneId.of("America/New_York")
    private val now = Instant.parse("2026-03-08T06:50:00Z")
    private val day = LocalDate.parse("2026-03-08")
    private val base = "https://guide.invalid/private"
    private val second = "https://second.invalid"
    private fun addon(url: String, disabled: Boolean = false) = InstalledAddon("$url/manifest.json", "Studio",
        isDisabled = disabled, providesMeta = true, rawDescriptorJson = "{}")
    private val series = """{"meta":{"type":"series","id":"tt1000001","videos":[
        {"id":"tt1000001:1:1","released":"2026-03-08T03:15:00-04:00","season":1,"episode":1,
         "title":"Pilot","overview":"The opening night","releaseRegion":"GB"},
        {"id":"tt1000001:1:2","released":"2026-03-11","season":1,"episode":2},
        {"id":"tt1000001:1:3","released":"2026-03-12T12:00:00","season":1,"episode":3},
        {"id":"tt1000001:1:4","released":"2026-03-09junk","season":1,"episode":4},
        {"id":"tt1000001:1:5","released":"2026-03-28","season":1,"episode":5,"isLive":true}
    ]}}"""
    private val film = """{"meta":{"type":"movie","id":"tt1000002","released":"2026-03-08",
        "description":"Opening day","releaseType":"digital","releaseCountry":"JP","country":"US"}}"""
    private fun read(model: ReleaseCalendarModel = ReleaseCalendarModel { source, type, _ ->
        UpcomingMetaResponse.Success(when {
            type == MediaType.SERIES -> JSONObject(series)
            source == second -> JSONObject(film)
            else -> null
        })
    }, installed: List<InstalledAddon> = listOf(addon(base), addon(second))) = runBlocking {
        model.refresh(owner, listOf(show, movie), emptyList(), upcomingMetaBases(installed), now,
            providers = releaseProviders(installed), zone = zone)
    }

    @Test fun allEpisodesSurviveTheHomeRailProjectionAndSameNamesNeverMerge() {
        val result = read()
        assertEquals("S1E1 · Mar 8", result.episodes.single().caption)
        assertEquals(3, result.events.size)
        val pilot = result.events.single { it.episode == 1 }
        assertEquals("Pilot", pilot.episodeName)
        assertEquals("The opening night", pilot.item.description)
        assertEquals("GB", pilot.region)
        val film = result.events.single { it.kind == ReleaseKind.DIGITAL }
        assertEquals("Opening day", film.item.description)
        assertEquals("JP", film.region)
        assertEquals(2, result.events.mapNotNull { it.provider }.distinct().size)
        assertNotEquals(film.provider?.key, pilot.provider?.key)
        assertNotEquals(film.provider?.name, pilot.provider?.name)
        assertFalse(result.events.toString().contains("private"))
        assertNull(result.events.single { it.episode == 2 }.region)
        assertEquals(listOf(pilot), result.events.filter(ReleaseFilters(ReleaseKind.EPISODE, pilot.provider?.key, "GB")::accepts))
        assertEquals(ReleaseFilters(), ReleaseFilters(ReleaseKind.EPISODE, pilot.provider?.key, "GB").available(listOf(film)))
    }

    @Test fun datesRetainPrecisionAndNavigateLocalCalendarBoundaries() {
        val events = read().events
        val east = ZoneId.of("Asia/Tokyo")
        val west = ZoneId.of("America/Los_Angeles")
        val pilot = events.single { it.episode == 1 }
        val film = events.single { it.item.id == movie.id }
        assertEquals(day.minusDays(1), pilot.date.day(west))
        assertEquals(day, pilot.date.day(east))
        assertEquals(day, film.date.day(west))
        assertEquals(day, film.date.day(east))
        assertNull(film.date.instant)
        assertEquals(Instant.parse("2026-03-08T07:15:00Z"), pilot.date.instant)
        val week = ReleasePeriod(day, false, DayOfWeek.MONDAY)
        assertEquals(day.minusDays(6), week.start)
        assertEquals(day.plusDays(1), week.end)
        assertTrue(day in week)
        assertFalse(week.end in week)
        assertEquals(day.plusDays(1), week.step(1).start)
        assertEquals(week.start, week.step(1).step(-1).start)
        val leap = ReleasePeriod(LocalDate.parse("2028-01-31"), true, DayOfWeek.SUNDAY).step(1)
        assertTrue(LocalDate.parse("2028-02-29") in leap)
        assertEquals(LocalDate.parse("2028-03-01"), leap.end)
        assertEquals(LocalDate.parse("2028-01-01"), leap.step(-1).start)
        assertEquals(LocalDate.parse("2027-12-01"), leap.step(-2).start)
    }

    @Test fun replacingAnInstallationRetiresTheOldAnswerEvenAfterTransientFailure() {
        var fail = false
        val model = ReleaseCalendarModel { _, type, _ ->
            if (fail) UpcomingMetaResponse.TransientFailure
            else UpcomingMetaResponse.Success(JSONObject(if (type == MediaType.MOVIE) film else series))
        }
        assertTrue(read(model, listOf(addon(base))).events.isNotEmpty())
        fail = true
        assertTrue(read(model, listOf(addon(base, true), addon(second))).events.isEmpty())
        assertTrue(read(model, emptyList()).events.isEmpty())
        assertTrue(model.activate(owner.copy(generation = 2)).events.isEmpty())
        assertTrue(read(model).events.isEmpty())
    }

    @Test fun contradictoryMetadataAndDuplicateCoordinatesCannotGrantActions() {
        val mismatched = ReleaseCalendarModel { _, _, _ ->
            UpcomingMetaResponse.Success(JSONObject(film.replace(movie.id, "tt9999999")))
        }
        assertTrue(read(mismatched).events.isEmpty())
        val conflict = ReleaseCalendarModel { _, type, _ ->
            UpcomingMetaResponse.Success(if (type == MediaType.MOVIE) null else JSONObject(
                series.replace("tt1000001:1:2", "tt1000001:1:1")))
        }
        assertTrue(read(conflict).events.none { it.programmeKey != null })
        val ambiguous = releaseProviders(listOf(addon(base), addon(base).copy(transportUrl = "$base/manifest.json?q=two")))
        assertNull(ambiguous[base])
    }

    @Test fun onlyExactFreshProgrammeOccurrencesOnTheSameLocalDateCanBeActedOn() {
        val board = Any()
        val replacement = Any()
        val clock = now.toEpochMilli()
        val station = LiveGuideChannel("one", "tv", "Studio", null, "$base/manifest.json")
        val other = station.copy(addonBase = "$second/manifest.json")
        val event = read().events.single { it.episode == 1 }
        val guide = ReleaseProgrammes()
        fun rows(identity: String, start: String = "2026-03-08T07:15:00Z") = LiveGuidePolicy.programmes(
            JSONArray("""[{"id":"occurrence","title":"Shared name","released":"$start"$identity},
                {"id":"next","title":"Next","released":"2026-03-08T09:15:00Z"}]"""), station)
        fun match() = guide.matches(board, station, event, zone, clock)
        for (wrong in listOf("", ""","seriesId":"tt1000001"""".trimEnd(),
            ""","seriesId":"tt1000001","episodeId":"tt1000001:1:3"""",
            ""","episodeId":"tt1000001:1:1","seriesId":"tt9999999"""",
            ""","movieId":"tt1000001","episodeId":"tt1000001:1:1"""")) {
            guide.update(board, station, rows(wrong), clock)
            assertTrue(wrong, match().isEmpty())
        }
        val identity = ""","seriesId":"tt1000001","episodeId":"tt1000001:1:1""""
        val valid = rows(identity)
        guide.update(board, station, valid, clock)
        assertSame(valid.first(), match().single())
        val clean = GuideEdits()
        for (adjusted in listOf(clean.sourceShift(station.guideSource, 30),
            clean.adjust(station, GuideAdjustment(minutes = -10)),
            clean.adjust(station, GuideAdjustment(listing = other.stationKey)))) {
            assertTrue(guide.matches(board, station, event, zone, clock, adjusted).isEmpty())
        }
        val artwork = clean.adjust(station, GuideAdjustment(artwork = other.stationKey))
        assertSame(valid.first(), guide.matches(board, station, event, zone, clock, artwork).single())
        assertTrue(guide.matches(board, other, event, zone, clock).isEmpty())
        assertTrue(guide.matches(replacement, station, event, zone, clock).isEmpty())
        assertTrue(guide.matches(board, station, event, zone, clock - 1).isEmpty())
        assertTrue(guide.matches(board, station, event, zone, clock + 900_000).isEmpty())
        for (invalid in listOf(valid.first().copy(occurrence = null), valid.first().copy(knownEnd = false),
            valid.first().copy(displayOnly = true), valid.first().copy(ambiguousSlot = true))) {
            guide.update(board, station, listOf(invalid, valid.last()), clock)
            assertTrue(match().isEmpty())
        }
        guide.update(board, station, valid + valid.first(), clock)
        assertTrue(match().isEmpty())
        guide.update(board, station, valid, clock)
        guide.update(board, station, null, clock)
        assertTrue(match().isEmpty())
        val movieEvent = read().events.single { it.item.id == movie.id }
        guide.update(board, station, rows(""","movieId":"tt1000002""""), clock)
        assertTrue(guide.matches(board, station, movieEvent, zone, clock).isNotEmpty())
        val evening = valid.map { it.copy(startMs = it.startMs + 18 * 3_600_000L, endMs = it.endMs + 18 * 3_600_000L,
            releaseKey = movieEvent.programmeKey) }
        guide.update(board, station, evening, clock)
        assertTrue(guide.matches(board, station, movieEvent, zone, clock).isNotEmpty())
        assertTrue(guide.matches(board, station, movieEvent, ZoneId.of("UTC"), clock).isEmpty())
    }

    @Test fun firstMeasuredQualityNeedsFreshOwnerConsentAndExactTarget() {
        val events = read().events
        val episode = events.single { it.episode == 1 }
        val other = events.single { it.episode == 2 }
        val consent = Any()
        val receipts = ReleaseIndicators()
        val source = Any()
        var valid = true
        fun current(event: ReleaseEvent = episode) = receipts.get(consent, event.programmeKey, 200)
        fun decoded(width: Int, height: Int) =
            receipts.record(consent, episode.programmeKey!!, source, width, height, 100) { valid }
        decoded(720, 480)
        decoded(Int.MAX_VALUE, Int.MAX_VALUE)
        decoded(15_360, 720)
        assertNull(current())
        decoded(1920, 1080)
        assertEquals(ReleaseQuality.HD, current())
        assertNull(current(other))
        assertNull(receipts.get(Any(), episode.programmeKey, 200))
        decoded(3840, 2160)
        decoded(1280, 720)
        assertEquals(ReleaseQuality.UHD, current())
        assertNull(receipts.get(consent, episode.programmeKey, 100 + 1_800_000))
        valid = false
        assertNull(current())
        valid = true
        receipts.forget(source)
        assertNull(current())
        decoded(1920, 1080)
        receipts.clear()
        assertNull(current())
        receipts.record(consent, episode.programmeKey!!, source, 3840, 2160, 100, "installed") { true }
        assertNull(receipts.get(consent, episode.programmeKey, 200, setOf("other")))
        assertEquals(ReleaseQuality.UHD, receipts.get(consent, episode.programmeKey, 200, setOf("installed")))
    }

    @Test fun calendarChoicesAreOpaqueAndRetireWithAlertsAndTheViewer() {
        val disk = mutableMapOf<String, String>()
        val store = EpisodeReminderStore(disk::get, clock = { 1L }) { disk.putAll(it); true }
        val rule = EpisodeReminderSettings(limit = 1, quiet = true, start = 22, end = 7)
        assertTrue(store.save(viewer, EpisodeReminderSettings(), rule))
        val queue = store.activate(viewer)!!
        val title = read().events.single { it.item.id == movie.id }
        val next = title.copy(item = movie.copy(id = "tt1000003"))
        assertTrue(store.setCalendarReminder(viewer, queue, title, true))
        assertTrue(store.setCalendarReminder(viewer, queue, next, true))
        val eight = Instant.parse("2026-03-08T12:00:00Z").toEpochMilli()
        assertFalse(store.reserveCalendar(viewer, queue, title, now.toEpochMilli(), zone))
        assertTrue(store.reserveCalendar(viewer, queue, title, eight, zone))
        assertFalse(store.reserveCalendar(viewer, queue, title, eight, zone))
        assertFalse(store.reserveCalendar(viewer, queue, next, eight, zone))
        assertFalse(store.reserve(viewer, queue, UpcomingEpisodeAlert(show.id, eight, 1, 1), eight, zone))
        assertTrue(store.calendarReminder(viewer, queue, next))
        assertTrue(store.retire())
        assertFalse(store.setCalendarReminder(viewer, queue, next, true))
        assertFalse(store.calendarReminder(viewer, store.activate(viewer)!!, next))
        assertFalse(disk.toString().contains("Shared name"))
        assertFalse(disk.toString().contains(movie.id))
    }

    @Test fun opaqueEpisodeHandlesCannotTransferPlaybackOrAiringEvidenceAcrossProviders() {
        val altered = JSONObject(series.replace("tt1000001:1:1", "local1")).getJSONObject("meta")
        val pilot = releaseEvents(show, altered, ReleaseProvider("one", "Studio"), now, zone).first()
        assertNull(pilot.programmeKey)
        assertNull(releaseIdentity(MediaType.SERIES, show.id, "local1"))
        assertNotNull(releaseIdentity(MediaType.SERIES, show.id, "tt1000001:1:1"))
    }

    @Test fun calendarAndScheduledAlertsShareEpisodeIdentityThroughCorrectionsAndSuppression() {
        val pilot = read().events.single { it.episode == 1 }
        val corrected = pilot.copy(date = ReleaseDate.parse("2026-03-08T08:30:00Z")!!)
        val old = pilot.date.instant!!.toEpochMilli()
        val revised = corrected.date.instant!!.toEpochMilli()
        for (workerFirst in listOf(false, true)) for (quiet in listOf(false, true)) {
            val disk = mutableMapOf<String, String>()
            val store = EpisodeReminderStore(disk::get, clock = { 1L }) { disk.putAll(it); true }
            val settings = EpisodeReminderSettings(quiet = quiet, start = 3, end = 4)
            assertTrue(store.save(viewer, EpisodeReminderSettings(), settings))
            val queue = store.activate(viewer)!!
            val target = if (workerFirst) corrected else pilot
            assertTrue(store.setCalendarReminder(viewer, queue, target, true))
            fun worker(air: Long) = store.reserve(viewer, queue, UpcomingEpisodeAlert(show.id, air, 1, 1), air, zone)
            if (workerFirst) {
                assertEquals(!quiet, worker(old))
                assertFalse(store.reserveCalendar(viewer, queue, corrected, revised, zone))
            } else {
                assertEquals(!quiet, store.reserveCalendar(viewer, queue, pilot, old, zone))
                assertFalse(worker(revised))
            }
        }
    }

    @Test fun restrictedAndLiveMetadataCannotBecomeCalendarEntries() {
        val invalid = listOf(
            """{"videos":[{"scheduled":true}]}""",
            """{"is_live":true}""",
            """{"behavior_hints":{"is_scheduled":true}}""",
            """{"behaviorHints":{"withdrawn":true}}""",
            """{"private":true}""",
            """{"isBlocked":"true"}""",
        )
        for (bad in invalid) {
            val response = JSONObject(film)
            val flags = JSONObject(bad)
            for (key in flags.keys()) response.getJSONObject("meta").put(key, flags.get(key))
            val model = ReleaseCalendarModel { _, _, _ -> UpcomingMetaResponse.Success(response) }
            assertTrue(bad, read(model).events.isEmpty())
        }
        val title = JSONObject(film).getJSONObject("meta").put("releaseDates",
            JSONArray("""[{"date":"2026-03-16","is_scheduled":true},{"date":"2026-03-09","blocked":true}]"""))
        assertEquals(1, releaseEvents(movie, title, ReleaseProvider("one", "Studio"), now, zone).size)
    }

    @Test fun calendarAndGuideRespectRestrictionsAtEveryLevel() {
        val source = ReleaseProvider("one", "Studio")
        val allowed = JSONObject(series).getJSONObject("meta")
        val initial = releaseEvents(show, allowed, source, now, zone)
        assertEquals(2, initial.size)
        val id = initial.first().video!!
        assertNotNull(JSONObject().put("episodeId", id).put("isLive", true).releaseProgrammeKey())
        for ((key, value) in listOf(
            "ageRestricted" to true, "behavior_hints" to JSONObject().put("is_age_restricted", true),
            "behaviourHints" to JSONObject().put("isHidden", true), "regionBlocked" to true, "isVisible" to false,
            "certification" to "NC-17", "spoiler" to true, "links" to JSONArray().put(
                JSONObject().put("category", "mpaa").put("name", "NC-17")))) {
            val parent = JSONObject(series).getJSONObject("meta").put(key, value)
            assertTrue(key, releaseEvents(show, parent, source, now, zone).isEmpty())
            val child = JSONObject(series).getJSONObject("meta")
            child.getJSONArray("videos").getJSONObject(0).put(key, value)
            assertEquals(key, listOf(2), releaseEvents(show, child, source, now, zone).map { it.episode })
            val model = ReleaseCalendarModel { _, _, _ -> UpcomingMetaResponse.Success(JSONObject(series).put(key, value)) }
            assertTrue(key, read(model).events.isEmpty())
            assertNull(key, JSONObject().put("episodeId", id).put(key, value).releaseProgrammeKey())
        }
    }

    @Test fun conflictingAliasesCannotGrantMovieOrGuideActions() {
        val source = ReleaseProvider("one", "Studio")
        fun meta() = JSONObject(film).getJSONObject("meta")
        fun guide() = JSONObject().put("movieId", movie.id).put("id", "epg-7")
        val dated = JSONObject().put("date", "2026-03-11")
        fun secondDate() = meta().put("releaseDates", JSONArray().put(dated))
        val events = releaseEvents(movie, secondDate(), source, now, zone)
        assertEquals(2, events.size)
        assertEquals(guide().releaseProgrammeKey(), events.last().programmeKey)
        assertNotNull(events.last().programmeKey)
        for ((key, value) in listOf("imdbId" to show.id, "parent_id" to show.id,
            "episodeId" to "tt1000001:1:2", "episode_number" to 1,
            "behaviourHints" to JSONObject().put("movieId", show.id),
            "behaviorHints" to JSONObject().put("series_id", show.id))) {
            assertTrue(key, releaseEvents(movie, meta().put(key, value), source, now, zone).isEmpty())
            dated.put(key, value)
            assertEquals(key, listOf(events.first()), releaseEvents(movie, secondDate(), source, now, zone))
            dated.remove(key)
            assertNull(key, guide().put(key, value).releaseProgrammeKey())
        }
    }

    @Test fun secondaryEpisodeEvidenceCanOnlyRevokeCalendarActions() {
        val source = ReleaseProvider("one", "Studio")
        for ((key, value) in listOf("parentId" to "tt9999999", "episodeId" to "tt1000001:1:2",
            "video_id" to "tt1000001:1:2", "seasonNumber" to 2, "episode_number" to 2,
            "behaviorHints" to JSONObject().put("episodeId", "tt1000001:1:2"))) {
            val meta = JSONObject(series).getJSONObject("meta")
            meta.getJSONArray("videos").getJSONObject(0).put(key, value)
            val events = releaseEvents(show, meta, source, now, zone)
            assertNull(key, events.first().programmeKey)
            assertNotNull(key, events.last().programmeKey)
        }
    }

    @Test fun decodedCalendarLabelsCannotBypassPrivacyAndNeverReplaceWireText() {
        val source = ReleaseProvider("one", "Studio")
        val plain = JSONObject(series).getJSONObject("meta").put("name", "Tea &amp; Co")
        assertEquals("Tea &amp; Co", releaseEvents(show, plain, source, now, zone).first().item.name)
        for (label in listOf("Ad&#117;lts only", "key&amp;#61;example", "https&colon;&sol;&sol;example.invalid")) {
            val bad = JSONObject(series).getJSONObject("meta")
            bad.getJSONArray("videos").getJSONObject(0).put("title", label)
            assertEquals(listOf(2), releaseEvents(show, bad, source, now, zone).map { it.episode })
            assertTrue(releaseEvents(show, bad.put("name", label), source, now, zone).isEmpty())
            assertNull(JSONObject().put("title", label).put("movieId", movie.id).releaseProgrammeKey())
            assertTrue(releaseProviders(listOf(addon(base).copy(name = label))).isEmpty())
        }
    }

    @Test fun restrictedOrInternallyContradictoryGuideRowsDoNotLink() {
        val episode = JSONObject().put("episodeId", "tt1000001:1:1")
        assertNotNull(episode.put("season", 1).put("episode", 1).releaseProgrammeKey())
        assertNull(episode.put("season", 2).releaseProgrammeKey())
        assertNull(episode.put("season", 1).put("episode", 2).releaseProgrammeKey())
        for (key in listOf("titleId", "movie_id", "meta_id", "imdb_id", "series_id", "episode_id")) {
            assertNull(JSONObject().put("movieId", movie.id).put(key, show.id).releaseProgrammeKey())
        }
        for (key in listOf("private", "blocked", "withdrawn", "is_disabled", "isPrivate")) {
            val film = JSONObject().put("movieId", movie.id)
            assertNotNull(film.put(key, false).releaseProgrammeKey())
            assertNull(film.put(key, true).releaseProgrammeKey())
        }
    }

    @Test fun consentAndConfirmedStationsCannotCrossViewersOrReviveOnRenewal() {
        val disk = mutableMapOf<String, String>()
        val store = EpisodeReminderStore(disk::get, clock = { 1L }) { disk.putAll(it); true }
        val other = checkNotNull(EpisodeNotificationOwner.parse("a".repeat(64), "another"))
        val event = read().events.single { it.episode == 1 }
        assertNull(store.indicatorConsent(viewer))
        assertTrue(store.indicators(viewer, null, true))
        val first = checkNotNull(store.indicatorConsent(viewer))
        assertNull(store.indicatorConsent(other))
        assertTrue(store.indicators(viewer, first, false))
        assertTrue(store.indicators(viewer, null, true))
        assertNotEquals(first, store.indicatorConsent(viewer))
        assertFalse(store.indicators(viewer, first, false))
        val key = "b".repeat(64)
        assertTrue(store.rememberStation(viewer, event, null, key))
        assertEquals(key, store.station(viewer, event))
        assertNull(store.station(other, event))
        assertNull(store.station(viewer, read().events.single { it.item.type == MediaType.MOVIE }))
        assertFalse(store.rememberStation(viewer, event, null, "c".repeat(64)))
        assertTrue(store.rememberStation(viewer, event, key, null))
        assertNull(store.station(viewer, event))
    }

    @Test fun responsesAfterRedirectsAreNotProofOfTheRequestedInstallation() {
        val request = Request.Builder().url("$base/meta/movie/${movie.id}.json").build()
        val direct = Response.Builder().request(request).code(200).message("OK").protocol(Protocol.HTTP_1_1).build()
        val redirected = direct.newBuilder().request(Request.Builder().url(second).build()).build()
        assertTrue(direct.fromCalendarSource(request.url))
        assertFalse(redirected.fromCalendarSource(request.url))
        assertFalse(direct.newBuilder().priorResponse(redirected).build().fromCalendarSource(request.url))
    }

    @Test fun oldSameOwnerRefreshCannotReplaceANewerObservation() = runBlocking {
        val arrived = CompletableDeferred<Unit>()
        val finish = CompletableDeferred<Unit>()
        var calls = 0
        val model = ReleaseCalendarModel { _, _, _ ->
            val first = calls++ == 0
            if (first) {
                arrived.complete(Unit)
                finish.await()
            }
            UpcomingMetaResponse.Success(JSONObject(if (first) film else film.replace("Opening day", "Correction")))
        }
        suspend fun load() = model.refresh(owner, listOf(movie), emptyList(), listOf(base), now,
            providers = releaseProviders(listOf(addon(base))), zone = zone)
        val stale = async { load() }
        arrived.await()
        val latest = load()
        finish.complete(Unit)
        assertEquals(ReleaseCalendarRailOutcome.STALE_OWNER_IGNORED, stale.await().movieOutcome)
        assertEquals("Correction", latest.events.single().item.description)
        assertEquals(latest.events, model.activate(owner).events)
    }

    @Test fun replacingWatchlistMembershipOrASessionRetiresPublishedControls() {
        val local = listOf(movie)
        val plan = ReleaseWatchlist(local, 7, listOf(show))
        assertTrue(plan.current(local, 7))
        assertTrue(plan.contains(movie))
        assertTrue(plan.contains(show))
        assertFalse(plan.contains(movie.copy(type = MediaType.SERIES)))
        assertFalse(plan.current(emptyList(), 7))
        assertFalse(plan.current(listOf(movie), 7))
        assertFalse(plan.current(local, 8))
    }

    @Test fun neitherSubmillisecondClocksNorRestrictedScheduleEnvelopesCanIdentifyAProgramme() = runBlocking {
        val channel = LiveGuideChannel("one", "tv", "Studio", null, "$base/manifest.json")
        val loader = LiveGuideLoader(this, clock = { now.toEpochMilli() })
        fun response() = JSONObject("""{"meta":{"id":"one","type":"tv","videos":[
            {"id":"first","title":"Film","released":"2026-03-08T07:15:00Z","movieId":"tt1000002"},
            {"id":"end","title":"Next","released":"2026-03-08T08:15:00Z"}]}}""")
        fun key(payload: JSONObject): String? {
            val result = loader.schedule(channel, IPTVHttp.Response(200, payload.toString()))
            return (result as LiveGuideLoader.Schedule.Loaded).programmes.first().releaseKey
        }
        assertNotNull(key(response()))
        for (index in 0..1) {
            val malformed = response()
            val row = malformed.getJSONObject("meta").getJSONArray("videos").getJSONObject(index)
            row.put("released", row.getString("released").replace("Z", ".0001Z"))
            assertNull(key(malformed))
        }
        assertNull(key(response().put("withdrawn", true)))
        val restricted = response()
        restricted.getJSONObject("meta").put("private", true)
        assertNull(key(restricted))
    }

    @Test fun providerLabelsAndKeysSurviveIndependentHomeReordering() {
        val original = listOf(addon(base), addon(second))
        assertEquals(releaseProviders(original), releaseProviders(original.reversed()))
    }

    @Test fun aContradictoryCatalogueParentCannotBecomeAnActionableRelease() {
        val provider = ReleaseProvider("one", "Studio")
        val meta = JSONObject(film).getJSONObject("meta")
        assertTrue(releaseEvents(movie, meta.put("titleId", show.id), provider, now, zone).isEmpty())
        val seriesMeta = JSONObject(series).getJSONObject("meta")
        seriesMeta.getJSONArray("videos").getJSONObject(0).put("series_id", movie.id)
        assertTrue(releaseEvents(show, seriesMeta, provider, now, zone).none { it.episode == 1 })
    }

    @Test fun measuredPlaybackRequiresADistinctCanonicalEpisodeAndConsistentDetail() {
        val pilot = Episode("tt1000001:1:1", "Pilot", 1, 1)
        val detail = MetaDetail(show.id, show.type, show.name, videos = listOf(pilot))
        assertEquals(releaseIdentity(show.type, show.id, pilot.id), detail.releasePlaybackKey(pilot.id))
        for (rows in listOf(listOf(pilot.copy(season = 2)), listOf(pilot.copy(hasExplicitEpisode = false)),
            listOf(pilot.copy(shuffleBlocked = true)), listOf(pilot, pilot), listOf(pilot, pilot.copy(id = "other")))) {
            assertNull(detail.copy(videos = rows).releasePlaybackKey(pilot.id))
        }
        assertNull(detail.copy(liveEvidence = true).releasePlaybackKey(pilot.id))
        val film = MetaDetail(movie.id, movie.type, movie.name)
        assertNotNull(film.releasePlaybackKey(movie.id))
        assertNull(film.copy(movieVideoId = "other").releasePlaybackKey(movie.id))
    }

    @Test fun aTransientFailureCannotResurrectAnotherTitlesWithdrawal() = runBlocking {
        val secondMovie = movie.copy(id = "tt1000004")
        var failing = false
        val model = ReleaseCalendarModel { _, _, id ->
            if (failing && id == secondMovie.id) UpcomingMetaResponse.TransientFailure
            else {
                val result = JSONObject(film.replace(movie.id, id).replace("2026-03-08", "2026-03-15"))
                if (failing) result.getJSONObject("meta").put("withdrawn", true)
                UpcomingMetaResponse.Success(result)
            }
        }
        suspend fun load(at: Instant) = model.refresh(owner, listOf(movie, secondMovie), emptyList(), listOf(base),
            at, providers = releaseProviders(listOf(addon(base))), zone = zone)
        assertEquals(2, load(now).events.size)
        failing = true
        val result = load(now.plusSeconds(86_400))
        assertEquals(listOf(secondMovie.id), result.movies.map { it.id })
        assertEquals(secondMovie.id, result.events.single().item.id)
        assertNull(result.events.single().programmeKey)
    }
}
