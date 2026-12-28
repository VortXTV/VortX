package com.vortx.android.iptv

import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.runBlocking
import java.nio.file.Files
import java.time.Instant
import java.time.ZoneOffset
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveRecordRulesTest {
    private val station = LiveGuideChannel("news", "channel", "News", null, "https://catalog.example/manifest.json")
    private val now = Instant.parse("2027-06-01T18:00:00Z").toEpochMilli()
    private fun video(id: String, title: String, minutes: Long) = JSONObject().put("id", id).put("title", title)
        .put("released", Instant.ofEpochMilli(now + minutes * 60_000).toString())
    private val schedule = LiveGuidePolicy.programmes(JSONArray(listOf(
        video("private-01", "Town News", 0).put("seriesId", "private-series").put("episodeId", "episode-a"),
        video("private-02", "World News", 60).put("seriesId", "private-series").put("episodeId", "episode-b"),
        video("private-03", "Town News", 120).put("seriesId", "private-series").put("isRepeat", true),
        video("private-04", "Bulletin", 180).put("recordable", false),
        video("private-05", "Show", 240))), station)
    private val first = schedule.first()
    private fun rule(kind: LiveRecordMode, word: String = "", days: Int = 127, skip: Boolean = true) =
        LiveRecordRule.from(first, kind, 2, 5, skip, word, days, ZoneOffset.UTC)!!

    @Test fun onlyDirectUnprotectedSingleRawRepliesAndMatchingGuideAreAdmitted() {
        fun urls(meta: JSONObject = JSONObject(), rows: List<JSONObject>) = LiveRecordRights.urls(meta, rows)
        val raw = JSONObject().put("url", recordRoot)
        assertEquals(setOf(recordRoot), urls(rows = listOf(raw)))
        assertTrue(urls(rows = listOf(raw, raw)).isEmpty())
        for ((name, value) in listOf("drmInfo" to JSONObject(), "headers" to JSONObject(), "proxyHeaders" to JSONObject(),
            "externalUrl" to "https://other.example/", "allowRecording" to false, "canRecord" to "true", "protected" to true,
            "license" to "provider", "nzbUrls" to JSONArray(), "infoHash" to "other", "cookies" to "no")) {
            val field = JSONObject().put(name, value)
            assertTrue(name, urls(rows = listOf(JSONObject(raw.toString()).put(name, value))).isEmpty())
            assertTrue(name, urls(rows = listOf(JSONObject(raw.toString()).put("behaviorHints", field))).isEmpty())
        }
        assertTrue(urls(JSONObject().put("recordable", false), listOf(raw)).isEmpty())
        assertTrue(urls(JSONObject().put("hasScheduledVideos", false), listOf(raw)).isEmpty())
        var allowed = true
        val policy = ArchiveReplayPolicy("adult", { allowed }) { error("must not issue a new request") }
        val granted = LiveProgrammeAccess(station.id, recordRoot, emptyMap(), schedule, policy, recordable = true)
        assertEquals(schedule, granted.recordingSchedule(station, recordRoot, now))
        assertNull(granted.recordingSchedule(station.copy(addonBase = "https://different.example/manifest.json"), recordRoot, now))
        assertNull(granted.recordingSchedule(station, recordRoot, now + 180 * 60_000))
        assertNull(granted.recordingSchedule(station, recordRoot, now + 240 * 60_000))
        assertNull(granted.recordingSchedule(station, recordRoot + "?other", now))
        assertNull(LiveProgrammeAccess(station.id, recordRoot, emptyMap(), schedule, policy).recordingSchedule(station, recordRoot, now))
        allowed = false
        assertNull(granted.recordingSchedule(station, recordRoot, now))
    }

    @Test fun stationAndProgrammeVetoesApplyAtEveryMetadataLevel() {
        for ((key, value) in listOf("isRecordable" to false, "recordingAllowed" to "false", "isDrmProtected" to true,
            "noRecord" to true, "drmLicense" to "restricted", "recording" to false, "copyProtection" to "always")) {
            val item = JSONObject().put(key, value)
            for (raw in listOf(item, JSONObject().put("behaviorHints", item), JSONObject().put("rights", item),
                JSONObject().put("permissions", item), JSONObject().put("behaviorHints", JSONObject().put("rights", item)))) {
                assertFalse(key, LiveRecordRights.permits(raw))
                assertTrue(key, LiveRecordRights.urls(raw, listOf(JSONObject().put("url", recordRoot))).isEmpty())
            }
        }
        val row = JSONObject().put("url", recordRoot)
        val ambiguous = JSONObject().put("streams", JSONArray().put(row))
        assertTrue(LiveRecordRights.urls(ambiguous, listOf(row)).isEmpty())
    }

    @Test fun installationManifestResourceAndCatalogueCanVetoEvenAClearStream() {
        val base = station.addonBase
        val manifest = JSONObject().put("catalogs", JSONArray().put(JSONObject().put("type", "tv").put("id", "tv")))
            .put("resources", JSONArray().put(JSONObject().put("name", "stream")))
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", manifest)
        fun installed() = InstalledAddon(base, "Station", providesStreams = true, providesMeta = true, hasCatalogs = true,
            rawDescriptorJson = descriptor.toString())
        assertTrue(LiveRecordRights.installation(installed()))
        assertFalse(LiveRecordRights.installation(installed().copy(isDisabled = true)))
        for (row in listOf(descriptor, manifest, manifest.getJSONArray("catalogs").getJSONObject(0),
            manifest.getJSONArray("resources").getJSONObject(0))) {
            row.put("rights", JSONObject().put("allowRecording", false))
            assertFalse(LiveRecordRights.installation(installed()))
            row.remove("rights")
        }
        assertFalse(LiveRecordRights.installation(installed().copy(transportUrl = "https://other.example/manifest.json")))
    }

    @Test fun visibleStationsNeedCurrentInstallationAuthorityAndMatchingGuidePermissions() = runBlocking {
        val base = station.addonBase
        val group = JSONObject().put("type", "tv").put("id", "news")
        val manifest = JSONObject().put("catalogs", JSONArray().put(group)).put("types", JSONArray().put("tv"))
            .put("resources", JSONArray().put("meta").put("stream"))
        val raw = JSONObject().put("transportUrl", base).put("manifest", manifest)
        val rows = listOf(Catalog("$base|tv|news", "News", listOf(MetaItem("world", MediaType.TV, "News")), type = "tv"))
        val board = LiveStationBoard(rows)
        var current = true
        fun sources(): LiveRecordSources {
            val addon = InstalledAddon(base, "TV", providesStreams = true, providesMeta = true, hasCatalogs = true,
                rawDescriptorJson = raw.toString())
            val snapshot = AddonManagementSnapshot(listOf(addon), publication = { if (current) it(); current })
            return LiveRecordSources(snapshot, LiveBackupIndex(rows, board, snapshot.addons))
        }
        val grant = sources()
        assertTrue(grant.current())
        assertEquals(setOf(board.channels.single().stationKey), grant.stations)
        current = false
        assertFalse(grant.current())
        current = true
        group.put("availableInRegion", false)
        assertTrue(sources().stations.isEmpty())
        val meta = JSONObject().put("id", station.id).put("type", station.type)
            .put("videos", JSONArray().put(video("one", "Early", 0)).put(video("two", "Late", 60)))
            .put("rights", JSONObject().put("recording", false))
        val response = IPTVHttp.Response(200, JSONObject().put("meta", meta).toString())
        val loaded = LiveGuideLoader(this).schedule(station, response) as LiveGuideLoader.Schedule.Loaded
        assertTrue(loaded.programmes.first().recordingDenied)
        assertFalse(loaded.programmes.first().mayRecord(station.stationKey))
        meta.remove("rights")
        val body = JSONObject().put("meta", meta)
        val allow = IPTVHttp.Response(200, body.toString())
        fun result(reply: IPTVHttp.Response) =
            (LiveGuideLoader(this).schedule(station, reply) as LiveGuideLoader.Schedule.Loaded).programmes
        assertFalse(result(allow).first().recordingDenied)
        assertTrue(result(allow.copy(recordingDenied = true)).all { it.recordingDenied })
        for (field in listOf("allowRecording" to false, "rights" to JSONObject().put("recording", false))) {
            val denied = JSONObject(body.toString()).put(field.first, field.second)
            assertTrue(result(allow.copy(body = denied.toString())).all { it.recordingDenied })
            assertFalse(LiveRecordRights.permitsEnvelope(denied.toString()))
            assertFalse(LiveRecordRights.permitsEnvelope(JSONObject().put("streams", JSONArray())
                .put(field.first, field.second).toString()))
        }
        assertTrue(LiveRecordRights.permitsEnvelope(body.toString()))
        assertFalse(LiveRecordRights.permitsEnvelope(null))
        assertFalse(LiveRecordRights.permitsEnvelope("""{"allowRecording":false,"allowRecording":true}"""))

    }

    @Test fun unavailablePrivateAndRegionBlockedMetadataNeverGrantActions() {
        for ((key, value) in listOf("available" to false, "visible" to false, "availableInRegion" to false,
            "isAvailable" to false, "isVisible" to false, "isAvailableInRegion" to false, "regionBlocked" to true,
            "hidden" to true, "geoBlocked" to true, "restricted" to true, "is_restricted" to true, "isHidden" to true,
            "geoRestricted" to true, "isRegionBlocked" to true, "regionRestricted" to true, "isBlocked" to true)) {
            val denial = JSONObject().put(key, value)
            assertFalse(key, LiveRecordRights.permits(denial))
            assertFalse(key, LiveRecordRights.permits(JSONObject().put("permissions", denial)))
            assertTrue(key, LiveRecordRights.urls(denial, listOf(JSONObject().put("url", recordRoot))).isEmpty())
        }
    }

    @Test fun playbackRefusalsAndNonPositiveLimitsAlsoVetoRecording() {
        for ((key, value) in listOf("allowPlayback" to false, "private" to true, "blocked" to true, "can_play" to false,
            "max_connections" to 0, "concurrentStreamLimit" to "0", "max-streams" to -1, "isProtected" to true)) {
            assertFalse(key, LiveRecordRights.permits(JSONObject().put(key, value)))
            assertFalse(key, LiveRecordRights.permits(JSONObject().put("limits", JSONObject().put(key, value))))
        }
        assertTrue(LiveRecordRights.permits(JSONObject().put("maxConnections", 1)))
    }

    @Test fun actualEventOnlyThenSeriesDayAndKeywordUseIndependentExactMatches() {
        val once = rule(LiveRecordMode.ONCE)
        assertTrue(once.matches(first))
        assertFalse(once.matches(schedule[1]))
        assertFalse(once.matches(first.copy(startMs = first.startMs + 1)))
        assertFalse(once.matches(first.copy(occurrence = null)))
        assertFalse(once.matches(first.copy(ambiguousSlot = true)))
        assertFalse(once.matches(first.copy(displayOnly = true)))
        assertFalse(once.matches(first.copy(stationKey = guideDigest("other"))))
        assertTrue(rule(LiveRecordMode.SERIES).matches(schedule[1]))
        assertFalse(rule(LiveRecordMode.SERIES).matches(schedule[2]))
        assertTrue(rule(LiveRecordMode.SERIES, skip = false).matches(schedule[2]))
        assertTrue(rule(LiveRecordMode.KEYWORD, "news").matches(schedule[1]))
        assertFalse(rule(LiveRecordMode.KEYWORD, "new").matches(schedule[1]))
        val days = rule(LiveRecordMode.DAYS, days = 2)
        assertTrue(days.matches(first))
        assertFalse(days.matches(schedule[1]))
        assertFalse(days.matches(first.copy(startMs = now + 86_400_000, endMs = first.endMs + 86_400_000)))
        assertTrue(days.matches(first.copy(startMs = now + 7 * 86_400_000, endMs = first.endMs + 7 * 86_400_000)))
        for (bad in listOf(first.copy(occurrence = null), first.copy(knownEnd = false), first.copy(displayOnly = true), schedule[3])) {
            assertNull(LiveRecordRule.from(bad, LiveRecordMode.ONCE))
        }
        assertNull(LiveRecordRule.from(first, LiveRecordMode.KEYWORD, word = "https://secret"))
        assertNull(LiveRecordRule.from(first, LiveRecordMode.DAYS, days = 0))
    }

    @Test fun paddingConflictsAndRerunsNeverStartASecondCapture() {
        val once = rule(LiveRecordMode.ONCE)
        val series = rule(LiveRecordMode.SERIES)
        val keyword = rule(LiveRecordMode.KEYWORD, "news")
        fun due(at: Long, finished: Set<String> = emptySet(), known: Set<String> = emptySet()) =
            liveRecordPlan(listOf(once, series, keyword), schedule, station.stationKey, at, finished, known)
        assertNull(due(now - 120_001).selected)
        assertEquals(first, due(now - 120_000).selected)
        assertFalse(due(now).conflict)
        assertTrue(due(now + 59 * 60_000).conflict)
        assertEquals(first, due(now + 64 * 60_000).selected)
        assertEquals(schedule[1], due(now + 65 * 60_000).selected)
        assertNull(due(now, setOf(first.occurrence!!.event)).selected)
        assertNull(due(now, known = setOf(requireNotNull(first.recordingEpisode))).selected)
        assertNull(due(now + 130 * 60_000).selected)
        assertNull(liveRecordPlan(listOf(once), schedule, "another", now).selected)
    }

    @Test fun persistedRulesContainOnlyDigestsTimeAndSettingsAndRespectHiddenOrRetiredOwners() {
        val root = Files.createTempDirectory("synthetic-guide").toFile()
        try {
            var current = true
            fun store(visible: Set<String> = setOf(station.stationKey)) =
                LiveRecordStore(root, recordOwner, visible) { current }
            val book = store()
            val added = rule(LiveRecordMode.KEYWORD, "news")
            assertTrue(book.changeRule(added, true, now))
            assertEquals(listOf(added), store().rules(now))
            assertTrue(store(emptySet()).rules(now).isEmpty())
            val content = root.walk().filter { it.isFile }.joinToString { it.readText() }
            for (raw in listOf("news", "catalog.example", "private-01", "private-series", "viewer", "episode-a"))
                assertFalse(raw, content.lowercase().contains(raw))
            current = false
            assertFalse(book.changeRule(added, false, now))
            current = true
            assertTrue(book.changeRule(added, false, now))
            assertTrue(book.rules(now).isEmpty())
            assertTrue(book.changeRule(rule(LiveRecordMode.ONCE), true, now))
            assertTrue(book.rules(now + 90 * 60_000).isEmpty())
        } finally { root.deleteRecursively() }
    }
}
