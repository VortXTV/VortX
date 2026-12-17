package com.vortx.android.engine

import android.content.SharedPreferences
import com.vortx.android.config.RemoteConfig
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.model.MediaType
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import java.lang.reflect.Proxy
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

class VortxRankingShadowTest {
    private val first = StreamSource("order-a", "one", "private 1080p WEB-DL", infoHash = "same", fileIdx = 1)
    private val second = first.copy(id = "order-b", title = "2160p WEB-DL", fileIdx = 2)
    private val instant = first.copy(id = "order-c", addon = "two", infoHash = null, url = "private-link")
    private val equal = first.copy(id = "order-d", addon = "two")
    private val rows = listOf(first, second, instant, equal)
    private fun groups(rows: List<StreamSource>) = rows.map { StreamGroup(it.addon, listOf(it)) }
    private fun input(before: List<StreamSource> = rows, after: List<StreamSource> = before, series: Boolean = false) =
        VortxRankingShadow.Input(groups(before), groups(after), series, checkNotNull(PlaybackOwnerEpoch.capture()))

    private fun reply(vararg positions: String) = """{"kind":"streams","ranked":[${positions.joinToString { """{"raw_index":$it}""" }}]}"""
    private val good = reply("1", "2", "0", "3")
    private class Fake(val result: (String) -> String?) : VortxRuntimeBindings {
        var opens = 0
        var closes = 0
        var requests = mutableListOf<String>()
        var onOpen: () -> Unit = {}
        override fun create(ownerId: String, ownerName: String): Long {
            onOpen()
            return (++opens).toLong()
        }
        override fun resolve(handle: Long, request: String): String? {
            requests += request
            return result(request)
        }
        override fun free(handle: Long) { assertEquals(++closes, handle.toInt()) }
        override fun hydrate(snapshot: String): Long = error("Unexpected hydration")
        override fun dispatch(handle: Long, action: String): String = error("Unexpected mutation")
        override fun state(handle: Long): String = error("Unexpected snapshot")
        override fun delta(handle: Long): String = error("Unexpected delta")
    }

    @Test fun displayedArchiveIsNotASecondRankingCandidate() = runBlocking {
        val archive = EngineState.parseStreamGroups("""{"streams":[{"content":{"type":"Ready","content":[
            {"rarUrls":null,"url":"https://fixture.invalid/denied"}]}}]}""").single().streams.single()
        val fake = Fake { reply("0", "1") }
        val shadow = VortxRankingShadow({ true }, fake, {})
        shadow.compare(this, input(listOf(first, archive))) { true }?.join()
        assertEquals(0, fake.opens)
        shadow.compare(this, input(listOf(first, archive, second))) { true }?.join()
        assertEquals(1, fake.opens)
        assertEquals(2, JSONObject(fake.requests.single()).getJSONArray("streams").length())
    }

    @Test fun offAndStaleDoNoNativeWork() = runBlocking {
        val fake = Fake { good }
        val reports = mutableListOf<String>()
        val sample = input()
        assertFalse(VortxRankingShadow.shared.enabled())
        assertNull(VortxRankingShadow({ false }, fake, reports::add).compare(this, sample) { true })
        val shadow = VortxRankingShadow({ true }, fake, reports::add)
        shadow.compare(this, sample) { false }?.join()
        PlaybackOwnerEpoch.invalidate()
        shadow.compare(this, sample) { true }?.join()
        assertEquals(0, fake.opens)
        assertTrue(reports.isEmpty())
    }

    @Test fun comparisonsRequireBothOptInsAndRespectRollback() = runBlocking {
        val snapshot = RemoteConfig::class.java.getDeclaredField("snapshot").apply { isAccessible = true }
        val validate = RemoteConfig::class.java.getDeclaredMethod("validate", JSONObject::class.java).apply { isAccessible = true }
        val original = RemoteConfig.current()
        val prefs = DiagnosticsLog::class.java.getDeclaredField("prefs").apply { isAccessible = true }
        val previous = prefs.get(DiagnosticsLog)
        val fake = Fake { good }
        try {
            val config = JSONObject().put("features", JSONObject().put(VortxRankingShadow.FLAG_KEY, true)
                .put(VortxRankingShadow.GRADE_KEY, true))
            snapshot.set(RemoteConfig, validate.invoke(RemoteConfig, config))
            assertTrue(RemoteConfig.isFeatureOn(VortxRankingShadow.FLAG_KEY, false))
            assertTrue(RemoteConfig.isFeatureOn(VortxRankingShadow.GRADE_KEY, false))
            val shadow = VortxRankingShadow(bindings = fake)
            assertFalse(shadow.enabled())
            assertNull(shadow.compare(this, input()) { true })
            assertEquals(0, fake.opens)

            prefs.set(DiagnosticsLog, Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
                check(method.name == "getBoolean" && args?.first() == DiagnosticsLog.PROBE_KEY)
                true
            })
            assertEquals(VortxRankingShadow.Mode.GRADE, shadow.mode())
            fun applyFeatures(features: JSONObject) {
                snapshot.set(RemoteConfig, validate.invoke(RemoteConfig, JSONObject().put("features", features)))
            }
            for (primary in listOf(true, false)) {
                val flags = JSONObject().put("sourceOrderPolicy", primary)
                applyFeatures(flags)
                assertNull(shadow.mode())
                assertNull(shadow.compare(this, input()) { true })
                applyFeatures(flags.put(VortxRankingShadow.GRADE_KEY, true))
                assertNull(shadow.mode())
                applyFeatures(flags.put(VortxRankingShadow.FLAG_KEY, false))
                assertNull(shadow.mode())
            }
            val compare = JSONObject().put(VortxRankingShadow.FLAG_KEY, true)
            applyFeatures(compare)
            assertEquals(VortxRankingShadow.Mode.LEGACY, shadow.mode())
            applyFeatures(compare.put(VortxRankingShadow.GRADE_KEY, false))
            assertEquals(VortxRankingShadow.Mode.LEGACY, shadow.mode())
            assertEquals(0, fake.opens)
        } finally {
            prefs.set(DiagnosticsLog, previous)
            snapshot.set(RemoteConfig, original)
        }
    }

    @Test fun malformedTrialSwitchesDoNotOverrideOtherFeaturesOrMaster() {
        val validate = RemoteConfig::class.java.getDeclaredMethod("validate", JSONObject::class.java).apply { isAccessible = true }
        val disabled = RemoteConfig::class.java.getDeclaredMethod("masterDisabled", JSONObject::class.java).apply { isAccessible = true }
        for (bad in listOf(1, "true", JSONObject.NULL)) {
            val features = JSONObject().put("existingFeature", false)
                .put("sourceOrderComparison", bad).put("sourceGradeComparison", bad).put("usenetSegmentHealth", bad)
            val root = JSONObject().put("features", features)
            val snapshot = validate.invoke(RemoteConfig, root) as RemoteConfig.Snapshot
            assertFalse(snapshot.isFeatureOn("existingFeature", true))
            assertFalse(snapshot.isFeatureOn("sourceOrderComparison", false))
            assertFalse(snapshot.isFeatureOn("sourceGradeComparison", false))
            assertFalse(snapshot.isFeatureOn("usenetSegmentHealth", false))
            root.put("master", JSONObject().put("remoteConfigEnabled", false))
            assertEquals(true, disabled.invoke(RemoteConfig, root))
        }
    }

    private fun gradeInput(before: List<StreamSource> = rows, after: List<StreamSource> = before,
                           type: MediaType? = MediaType.MOVIE, target: String? = null) =
        VortxRankingShadow.capture(groups(before), groups(after), checkNotNull(PlaybackOwnerEpoch.capture()),
            VortxRankingShadow.Mode.GRADE, type, target)

    private val gradeReply = """{"kind":"compare_streams","version":1,"order":[1,2,0,3]}"""

    @Test fun gradeRequiresTheParentSwitchAndResolvedVideoKind() = runBlocking {
        val fake = Fake { gradeReply }
        val disabled = VortxRankingShadow({ false }, fake, {}, gradeEnabled = { true })
        assertNull(disabled.compare(this, checkNotNull(gradeInput())) { true })
        for (type in listOf(null, MediaType.TV, MediaType.CHANNEL)) assertNull(gradeInput(type = type, target = "episode"))
        for (target in listOf(null, "", " ")) assertNull(gradeInput(type = MediaType.SERIES, target = target))
        assertEquals(0, fake.opens)
        val reports = mutableListOf<String>()
        val shadow = VortxRankingShadow({ true }, fake, reports::add, 2000, gradeEnabled = { true })
        for (type in listOf(MediaType.MOVIE, MediaType.SERIES)) {
            val shown = listOf(second, first, instant, equal)
            val sample = checkNotNull(gradeInput(after = shown, type = type, target = "opaque"))
            checkNotNull(shadow.compare(this, sample) { true }).join()
            val request = JSONObject(fake.requests.last())
            assertEquals(setOf("kind", "version", "contentKind", "streams", "cached"), request.keys().asSequence().toSet())
            assertEquals("compare_streams", request.getString("kind"))
            assertEquals(1, request.get("version"))
            assertEquals(type.id, request.getString("contentKind"))
            assertEquals("[false,false,true,false]", request.getJSONArray("cached").toString())
            assertTrue(reports.last().matches(Regex("source_grade compared=4 agreeing=2 rejected=0 durationMs=[0-9]+")))
            assertEquals(listOf(second, first, instant, equal), shown)
        }
        assertEquals(2, fake.requests.size)
        assertEquals(2, fake.closes)
    }

    @Test fun gradeSendsOnlyClosedTokensAndConservativeInstantEvidence() = runBlocking {
        val examples = listOf(
            "720p 2160 seeds The Web HDTV" to "720p HDTV",
            "720p 1080 seeds {2160p} AMZN.WEB" to "720p WEB-DL",
            "Film.1080.BluRay 720 MiB" to "1080p BluRay",
            "UHD 720 × 576" to "576p",
            "540p 7 seeders 2160 peers" to "540p",
            "AMZN.WEB.2560x1440_DV" to "1440p WEB-DL DV",
            "The Web 1440p Blu-Ray DV HDR10+ Atmos HEVC" to "1440p BluRay DV HDR10+ Atmos HEVC",
            "UHD 720×576 WebRip AV1" to "576p WebRip AV1",
            "960x540 web.dl h264" to "540p WEB-DL H.264",
            "480p BluRay REMUX HDR10" to "480p Remux HDR10",
            "{2160p} The Web 540 seeds 576 MB" to "Other",
            "4K DVB HDR" to "2160p HDR",
            "1080p ⚡ [RD+] cached" to "1080p",
            "1080p uncached" to "1080p",
            "1080p not cached" to "1080p",
            "1080p cached: false" to "1080p",
            "1080p un-cached" to "1080p",
            "1080p cached (false)" to "1080p",
            "1080p" to "1080p",
        )
        val sources = examples.mapIndexed { index, (title, _) ->
            (if (index < 13) first else instant).copy(title = title, addon = "unshared", description = "private",
                requestHeaders = mapOf("unused" to "private"), accountConfirmedCacheRevision = 123L)
        }
        val fake = Fake { """{"kind":"compare_streams","version":1,"order":[${sources.indices.joinToString()}]}""" }
        val reports = mutableListOf<String>()
        val shadow = VortxRankingShadow({ true }, fake, reports::add, 2000, gradeEnabled = { true })
        checkNotNull(shadow.compare(this, checkNotNull(gradeInput(sources))) { true }).join()
        val request = JSONObject(fake.requests.single())
        val projected = request.getJSONArray("streams")
        assertEquals(examples.map { it.second }, (0 until projected.length()).map {
            val row = projected.getJSONObject(it)
            assertEquals(setOf("title"), row.keys().asSequence().toSet())
            row.getString("title")
        })
        val cached = request.getJSONArray("cached")
        assertEquals(sources.indices.map { it == sources.lastIndex }, (0 until cached.length()).map { cached.get(it) })
        assertTrue(reports.single().startsWith("source_grade compared=19 agreeing=19 rejected=0 "))
    }

    @Test fun gradeRejectsMalformedOrUnsupportedRepliesWithoutRetryOrDataInProbe() = runBlocking {
        val bad = listOf(null, good, """{"kind":"error","error":"private"}""", gradeReply + "x",
            gradeReply.replace("compare_streams", "streams"), gradeReply.replace("1,2,0,3", "1,2,3"),
            gradeReply.replace("1,2,0,3", "1,2,0,3,4"), gradeReply.replace("1,2,0,3", "1,2,1,3"),
            gradeReply.replaceFirst("version", """version":1,"version"""),
            gradeReply.replaceFirst("order", """extra":"private","order""")) +
            listOf("2", "1.0", "1e0", "\"1\"", "null", "true").map { gradeReply.replaceFirst(":1,", ":$it,") } +
            listOf("-1", "-0", "4", "0.0", "0e0", "\"0\"", "null", "false", "4294967296").map {
                gradeReply.replace(",0,", ",$it,")
            }
        for (result in bad) {
            val reports = mutableListOf<String>()
            val fake = Fake { result }
            val shadow = VortxRankingShadow({ true }, fake, reports::add, 2000, gradeEnabled = { true })
            checkNotNull(shadow.compare(this, checkNotNull(gradeInput())) { true }).join()
            assertEquals("compare_streams", JSONObject(fake.requests.single()).getString("kind"))
            assertEquals(1, fake.closes)
            assertTrue(reports.single().matches(Regex("source_grade compared=0 agreeing=0 rejected=1 durationMs=[0-9]+")))
        }
    }

    @Test fun frozenComparisonCannotSwitchQueriesOrReportAfterTheModeChanges() = runBlocking {
        for (grades in listOf(false, true)) for (phase in listOf("entry", "queued", "open", "reply")) {
            var on = grades
            val reports = mutableListOf<String>()
            val fake = Fake {
                if (phase == "reply") on = !grades
                if (grades) gradeReply else good
            }
            if (phase == "open") fake.onOpen = { on = !grades }
            val shadow = VortxRankingShadow({ true }, fake, reports::add, 2000, gradeEnabled = { on })
            val sample = if (grades) checkNotNull(gradeInput()) else input()
            if (phase == "entry") on = !grades
            val job = shadow.compare(this, sample) { true }
            if (phase == "queued") on = !grades
            job?.join()
            assertEquals(if (phase == "reply") 1 else 0, fake.requests.size)
            assertEquals(if (phase == "entry" || phase == "queued") 0 else 1, fake.opens)
            assertEquals(fake.opens, fake.closes)
            assertTrue(reports.isEmpty())
        }
    }

    @Test fun sameProfilePolicyOrPickerChangeRetiresAnInFlightComparison() = runBlocking {
        val profile = UserProfile(id = "p", name = "Viewer", avatar = "icon")
        val account = SessionOwnerSnapshot.Account("test", 1L)
        val mount = Any()
        fun publication(profiles: List<UserProfile>, pending: Boolean = false) =
            AdmittedPickerRoster(mount, account, profiles, profile.id, pending, true)
        val initial = publication(listOf(profile))
        fun proof(roster: AdmittedPickerRoster, needsPicker: Boolean = false) =
            roster.comparisonAccess(roster.profiles, roster.profiles.first(), needsPicker, profile.id)
        val original = checkNotNull(proof(initial))
        val kids = publication(listOf(profile.copy(isKids = true)))
        val pinned = publication(listOf(profile.copy(pin = "changed")))
        assertNull(initial.comparisonAccess(kids.profiles, kids.profiles.first(), false, profile.id))
        assertNull(initial.comparisonAccess(initial.profiles, profile, false, "other"))
        val pending = publication(initial.profiles, pending = true)
        assertNull(proof(pending))
        assertNull(proof(initial, needsPicker = true))
        for (replacement in listOf(proof(kids), proof(pinned), proof(pending), proof(publication(initial.profiles)))) {
            val started = CompletableDeferred<Unit>()
            val release = CountDownLatch(1)
            val fake = Fake {
                started.complete(Unit)
                check(release.await(3, TimeUnit.SECONDS))
                good
            }
            var current: Any? = original
            val reports = mutableListOf<String>()
            val shadow = VortxRankingShadow({ true }, fake, reports::add, 2000)
            val job = checkNotNull(shadow.compare(this, input()) { original === current })
            try {
                withTimeout(2000) { started.await() }
                current = replacement
            } finally {
                release.countDown()
            }
            job.join()
            assertTrue(reports.isEmpty())
            shadow.compare(this, input()) { original === current }?.join()
            assertEquals(1, fake.opens)
            assertEquals(1, fake.closes)
        }
    }

    @Test fun exactFixtureAndActualGroupedPositionsNoPrivateFields() = runBlocking {
        val fake = Fake { good }
        val reports = mutableListOf<String>()
        val shadow = VortxRankingShadow({ true }, fake, reports::add)
        val shown = listOf(second, first, instant, equal)
        checkNotNull(shadow.compare(this, input(after = shown)) { true }).join()
        val request = JSONObject(fake.requests.single())
        assertEquals(setOf("kind", "streams", "cached", "contentKind", "prefs"), request.keys().asSequence().toSet())
        assertEquals("streams", request.getString("kind"))
        assertEquals("movie", request.getString("contentKind"))
        assertEquals(0, request.getJSONObject("prefs").length())
        assertEquals("[false,false,true,false]", request.getJSONArray("cached").toString())
        val streams = request.getJSONArray("streams")
        assertEquals(listOf("1080p WEB-DL", "2160p WEB-DL", "1080p WEB-DL", "1080p WEB-DL"),
            (0 until streams.length()).map {
                assertEquals(setOf("title"), streams.getJSONObject(it).keys().asSequence().toSet())
                streams.getJSONObject(it).getString("title")
            })
        assertTrue(reports.single().matches(Regex("source_order compared=4 agreeing=2 rejected=0 durationMs=[0-9]+")))
        assertEquals(listOf(second, first, instant, equal), shown)
        assertEquals(1, fake.closes)
    }

    @Test fun distinctGradesUnknownTagsRepeatedOccurrencesAndTrailer() = runBlocking {
        val graded = listOf("1440p", "1080p", "576p", "540p", "private").mapIndexed { i, title ->
            first.copy(id = "order-grade-$i", title = title)
        }
        val trailer = StreamSource("order-trailer", "one", "2160p", ytId = "private")
        val before = graded + graded.first() + trailer
        val fake = Fake { reply("0", "5", "1", "2", "3", "4") }
        val reports = mutableListOf<String>()
        val shadow = VortxRankingShadow({ true }, fake, reports::add)
        shadow.compare(this, input(before, listOf(graded.first()) + graded + trailer, series = true)) { true }!!.join()
        val request = JSONObject(fake.requests.single())
        assertEquals("series", request.getString("contentKind"))
        val projected = request.getJSONArray("streams")
        assertEquals(listOf("1440p", "1080p", "576p", "540p", "Other", "1440p"),
            (0 until projected.length()).map { projected.getJSONObject(it).getString("title") })
        assertTrue(reports.single().startsWith("source_order compared=6 agreeing=6 rejected=0 "))
    }

    @Test fun repeatedIdsCannotReadOrPopulateTheHostsRankingCache() = runBlocking {
        val old = first.copy(id = "order-shared", title = "1080p cached")
        val later = old.copy(title = "uncached 720p WEB-DL DV HDR Atmos HEVC")
        assertEquals("1080p", StreamRanking.qualityLabel(old))
        val fake = Fake { reply("0", "1") }
        VortxRankingShadow({ true }, fake, {}).compare(this, input(listOf(old, later))) { true }!!.join()
        val request = JSONObject(fake.requests.single())
        assertEquals("720p WEB-DL DV HDR Atmos HEVC", request.getJSONArray("streams").getJSONObject(1).getString("title"))
        assertEquals("[true,false]", request.getJSONArray("cached").toString())
        assertEquals("1080p", StreamRanking.qualityLabel(old))
    }

    @Test fun sameReferenceInDifferentProviderGroupsKeepsItsOwnPosition() = runBlocking {
        val left = StreamGroup("same", listOf(first), "left")
        val right = StreamGroup("same", listOf(first), "right")
        val fixture = VortxRankingShadow.Input(listOf(left, right), listOf(right, left),
            false, checkNotNull(PlaybackOwnerEpoch.capture()))
        val reports = mutableListOf<String>()
        VortxRankingShadow({ true }, Fake { reply("1", "0") }, reports::add).compare(this, fixture) { true }!!.join()
        assertTrue(reports.single().startsWith("source_order compared=2 agreeing=2 rejected=0 "))
    }

    @Test fun noPrefixOrSubstitutionOnOversizeAndMismatchedRows() = runBlocking {
        val fake = Fake { good }
        val shadow = VortxRankingShadow({ true }, fake, { fail("Unexpected comparison") })
        listOf(input(emptyList()), input(rows.take(1)), input(List(65) { first }), input(rows, rows.take(3)),
            input(rows, listOf(first, second, instant, first)), input(rows, rows.map { it.copy() })).forEach {
            shadow.compare(this, it) { true }?.join()
        }
        assertEquals(0, fake.opens)
    }

    @Test fun rejectWholeMalformedOrFailedResultAndAlwaysRetire() = runBlocking {
        val bad = listOf(null, "private", """{"kind":"error"}""", reply("0", "1", "2"),
            reply("0", "1", "2", "3", "4"), reply("0", "1", "2", "2"),
            good.replace("streams", "settled_streams"), good.replace("ranked", """error":true,"ranked"""),
            good.replaceFirst("raw_index", """raw_index":0,"raw_index"""), good + "x", " ".repeat(140000) + good) +
            listOf("-1", "4", "0.0", "0e0", """ "0" """, "null", "false", "4294967296").map { reply(it, "1", "2", "3") }
        for (result in bad + listOf("throw", "absent")) {
            val fake = Fake { when (result) {
                "throw" -> error("private")
                "absent" -> throw UnsatisfiedLinkError("private")
                else -> result
            } }
            val reports = mutableListOf<String>()
            VortxRankingShadow({ true }, fake, reports::add).compare(this, input()) { true }!!.join()
            assertEquals(1, fake.closes)
            assertTrue(reports.single().matches(Regex("source_order compared=0 agreeing=0 rejected=1 durationMs=[0-9]+")))
        }
    }

    @Test fun singleFlightAndLateOptOutRetirementCancellationOrTimeout() = runBlocking {
        for (cause in listOf("owner", "flag", "publication", "cancel", "timeout")) {
            val started = CompletableDeferred<Unit>()
            val unlock = CountDownLatch(1)
            val fake = Fake {
                started.complete(Unit)
                check(unlock.await(3, TimeUnit.SECONDS))
                good
            }
            val reports = mutableListOf<String>()
            var enabled = true
            var current = true
            val shadow = VortxRankingShadow({ enabled }, fake, reports::add, if (cause == "timeout") 100 else 2000)
            val job = checkNotNull(shadow.compare(this, input()) { current })
            try {
                withTimeout(2000) { started.await() }
                assertNull(shadow.compare(this, input()) { true })
                when (cause) {
                    "owner" -> PlaybackOwnerEpoch.invalidate()
                    "flag" -> enabled = false
                    "publication" -> current = false
                    "cancel" -> job.cancel()
                    "timeout" -> kotlinx.coroutines.delay(150)
                }
            } finally {
                unlock.countDown()
            }
            job.join()
            assertEquals(1, fake.opens)
            assertEquals(1, fake.closes)
            assertTrue(cause, reports.isEmpty())
            enabled = true
            shadow.compare(this, input()) { true }!!.join()
            assertEquals(2, fake.closes)
            assertEquals(1, reports.size)
        }
    }

    @Test fun coalescerCapturesOnlyFinalEligibleRowsWithoutChangingPick() {
        val direct = instant.copy(id = "order-extra")
        val raw = listOf(StreamGroup("hidden", listOf(first)), StreamGroup("shown",
            listOf(second.copy(isTorrent = true), instant, direct)))
        fun assemble(observe: ((List<StreamGroup>) -> Unit)?) = SourceListModel.assemble(
            raw, emptyList(), emptyList(), emptyList(), emptyList(),
            SourceListModel.Context(disabledAddons = setOf("hidden"), directLinksOnly = true), onEligible = observe)
        val baseline = assemble(null)
        var captured = emptyList<StreamGroup>()
        val observed = assemble { captured = it }
        assertEquals(listOf(instant, direct), captured.flatMap { it.streams })
        assertEquals(baseline, observed)
        assertSame(baseline.best, observed.best)
    }

    @Test fun oversizedMixedPagesNeedAtLeastTwoNonTrailerRowsToReportASkip() = runBlocking {
        val previous = StreamRanking.reading()
        val fake = Fake { error("A mixed oversized page must not query a prefix") }
        try {
            for (grade in listOf(false, true)) {
                val reports = mutableListOf<String>()
                val shadow = VortxRankingShadow({ true }, fake, reports::add, gradeEnabled = { grade })
                for (playable in 0..2) {
                    val trailers = List(65 - playable) { StreamSource("clip-$it", "two", "Trailer", ytId = "clip-$it") }
                    val files = List(playable) { instant.copy(id = "file-$it", url = "private-$it") }
                    val raw = listOf(StreamGroup("two", trailers + files))
                    var accepted = emptyList<StreamGroup>()
                    val observed = SourceListModel.assemble(raw, emptyList(), emptyList(), emptyList(), emptyList(),
                        SourceListModel.Context(), onEligible = { accepted = it })
                    assertEquals(65, observed.groups.sumOf { it.streams.size })
                    assertEquals(playable, observed.groups.sumOf { it.streams.count { row -> !row.isYouTubeTrailer } })
                    val sample = VortxRankingShadow.capture(accepted, observed.groups,
                        checkNotNull(PlaybackOwnerEpoch.capture()), checkNotNull(shadow.mode()), MediaType.MOVIE, null)
                    sample?.let {
                        var currentReads = 0
                        shadow.compare(this, it) { ++currentReads == 1 }?.join()
                        shadow.compare(this, it) { true }?.join()
                    }
                    assertEquals(if (playable == 2) 1 else 0, reports.size)
                }
                assertEquals(if (grade) "source_grade skipped=over_limit" else "source_order skipped=over_limit", reports.single())
            }
            assertEquals(0, fake.opens)
        } finally {
            StreamRanking.installReading(previous)
        }
    }

    @Test fun wholeBatchesKeepTheLatePreferredReleaseAndOnlyReportOversizeAfterPublication() = runBlocking {
        val reports = mutableListOf<String>()
        val fake = Fake { error("A skipped comparison must not reach the runtime") }
        var consent = true
        val shadow = VortxRankingShadow({ consent }, fake, reports::add, gradeEnabled = { true })
        val previous = StreamRanking.reading()
        try {
            for (count in listOf(63, 64, 65, 112)) {
                val preferred = instant.copy(id = "last", title = "2160p BluRay", url = "private-preferred")
                val rows = List(count - 1) { instant.copy(id = "row-$it", title = "720p", url = "private-$it") } + preferred
                val raw = listOf(StreamGroup(instant.addon, rows))
                fun assemble(observe: ((List<StreamGroup>) -> Unit)?) = SourceListModel.assemble(
                    raw, emptyList(), emptyList(), emptyList(), emptyList(), SourceListModel.Context(), onEligible = observe)
                val baseline = assemble(null)
                var captured = emptyList<StreamGroup>()
                val observed = assemble { captured = it }
                assertEquals(baseline, observed)
                assertSame(preferred, observed.best)
                assertEquals(count, observed.groups.sumOf { it.streams.size })
                val owner = checkNotNull(PlaybackOwnerEpoch.capture())
                val sample = checkNotNull(VortxRankingShadow.capture(captured, observed.groups, owner,
                    VortxRankingShadow.Mode.GRADE, MediaType.MOVIE, null))
                assertSame(observed.groups, sample.displayed)
                if (count <= 64) {
                    assertEquals(count, sample.eligible.sumOf { it.streams.size })
                    assertFalse(sample.overLimit)
                } else {
                    assertTrue(sample.overLimit && sample.eligible.isEmpty())
                    shadow.compare(this, sample) { true }?.join()
                    shadow.compare(this, sample) { false }?.join()
                    consent = false
                    shadow.compare(this, sample) { true }?.join()
                    consent = true
                    PlaybackOwnerEpoch.invalidate()
                    shadow.compare(this, sample) { true }?.join()
                }
            }
            assertEquals(listOf("source_grade skipped=over_limit", "source_grade skipped=over_limit"), reports)
            assertEquals(0, fake.opens)
        } finally {
            StreamRanking.installReading(previous)
        }
    }

    @Test fun explicitAddonOrderPreservesRowsAndPickWithoutComparison() {
        val raw = listOf(StreamGroup("one", listOf(first, second)), StreamGroup("two", listOf(instant, equal)))
        val defaults = SourceListModel.Context()
        val context = defaults.copy(prefs = defaults.prefs.copy(useAddonOrder = true))
        fun assemble(observe: ((List<StreamGroup>) -> Unit)?) = SourceListModel.assemble(
            raw, emptyList(), emptyList(), emptyList(), emptyList(), context, onEligible = observe)
        val previous = StreamRanking.reading()
        try {
            val baseline = assemble(null)
            var captures = 0
            val observed = assemble { captures++ }
            assertEquals(raw, observed.groups)
            assertSame(first, observed.best)
            assertEquals(baseline, observed)
            assertEquals(0, captures)
        } finally {
            StreamRanking.installReading(previous)
        }
    }

    @Test fun explicitHostArtifactYieldsExactOrder() = runBlocking {
        val path = System.getenv("VORTX_JNI_LIBRARY")
        assumeTrue(!path.isNullOrBlank())
        System.load(requireNotNull(path))
        val reports = mutableListOf<String>()
        val loaded = object : VortxRuntimeBindings by VortxJniBindings {
            override fun create(ownerId: String, ownerName: String) = VortxCore.nativeInitRuntime(
                JSONObject().put("ownerId", ownerId).put("ownerName", ownerName).toString())
        }
        val shadow = VortxRankingShadow({ true }, loaded, reports::add)
        shadow.compare(this, input(after = listOf(second, instant, first, equal))) { true }!!.join()
        assertTrue(reports.single().startsWith("source_order compared=4 agreeing=4 rejected=0 "))
        val expected = System.getenv("VORTX_EXPECT_SOURCE_GRADES") ?: return@runBlocking
        require(expected == "1" || expected == "0")
        val grades = VortxRankingShadow({ true }, loaded, reports::add, 2000, gradeEnabled = { true })
        for (type in listOf(MediaType.MOVIE, MediaType.SERIES)) {
            for ((low, high) in listOf("1080p" to "1440p", "540p" to "576p")) {
                val pair = listOf(first.copy(title = low), second.copy(title = high))
                val mixed = checkNotNull(gradeInput(pair, pair.reversed(), type, "opaque"))
                reports.clear()
                checkNotNull(grades.compare(this, mixed) { true }).join()
                val outcome = if (expected == "1") "compared=2 agreeing=2 rejected=0" else "compared=0 agreeing=0 rejected=1"
                assertTrue(reports.single().startsWith("source_grade $outcome "))
            }
        }
    }
}
