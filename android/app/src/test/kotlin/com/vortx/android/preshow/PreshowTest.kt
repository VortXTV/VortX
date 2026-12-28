package com.vortx.android.preshow

import com.vortx.android.advisories.AdvisoryCategory
import com.vortx.android.advisories.AdvisorySettings
import com.vortx.android.advisories.AdvisorySnapshot
import com.vortx.android.advisories.AdvisorySubject
import com.vortx.android.advisories.AdvisoryValue
import com.vortx.android.advisories.ContentAdvisories
import com.vortx.android.advisories.Severity
import com.vortx.android.model.Episode
import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlayerEngineRouter
import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PreshowTest {
    private val movie = MetaItem("tt1234567", MediaType.MOVIE, "Film", certificationLabel = "PG-13")
    private val detail = MetaDetail(movie.id, movie.type, movie.name, releaseInfo = "2018", runtime = "1h 32m", imdbRating = "8.3")
    private val enabled = PreshowSettings(enabled = true)

    @Test fun offByDefaultAndInvalidPreferencesCannotDelayWatch() {
        for (input in listOf(null, "", "enabled", "11111", "010a", "1111 ", "1", "true")) {
            assertNull(PreshowSettings.read(input).plan(movie, detail))
        }
        for (bits in 0..15) {
            val item = PreshowSettings((bits and 1) > 0, (bits and 2) > 0, (bits and 4) > 0, (bits and 8) > 0)
            assertEquals(item, PreshowSettings.read(item.encode()))
        }
        assertNull(enabled.copy(ratings = false, facts = false).plan(movie, detail))
        assertNull(enabled.plan(movie.copy(certificationLabel = null), MetaDetail(movie.id, movie.type, "Film")))
    }

    @Test fun onlyFreshMatchingFilmsCanIntroduceTheirOwnMetadata() {
        for (other in listOf(movie.copy(id = "other"), movie.copy(type = MediaType.SERIES),
            movie.copy(progress = .1f), movie.copy(resumeSeconds = 3.0), movie.copy(preferredEpisode = PreferredEpisode(1, 1)),
            movie.copy(continueWatchingPermit = "demo"), movie.copy(serverTitleOnly = true))) {
            assertNull(enabled.plan(other, detail))
        }
        val saved = LibraryItemInfo(movie.id, false, false, null, 0, 100, 0)
        assertNotNull(enabled.plan(movie, detail.copy(libraryItem = saved)))
        assertNotNull(enabled.plan(movie.copy(watched = true), detail.copy(libraryItem = saved.copy(timesWatched = 1))))
        assertNull(enabled.plan(movie, detail.copy(libraryItem = saved.copy(timeOffsetMs = 1))))
        assertNull(enabled.plan(movie, detail.copy(type = MediaType.SERIES)))
        val episode = Episode("episode", "Episode", 1, 1)
        assertNull(enabled.plan(movie, detail.copy(videos = listOf(episode))))
        val movieFile = Episode(movie.id, "Feature", 0, 0, hasExplicitSeason = false, hasExplicitEpisode = false)
        assertNotNull(enabled.plan(movie, detail.copy(videos = listOf(movieFile))))
        assertNull(enabled.plan(movie, detail.copy(videos = listOf(movieFile, movieFile.copy(id = "other")))))
        assertNull(enabled.plan(movie, detail.copy(videos = listOf(movieFile.copy(id = " ")))))
    }

    @Test fun onlyStrictValuesReachTheTwoSilentCards() {
        val show = enabled.plan(movie, detail)!!
        assertFalse(show.trailer)
        assertEquals(listOf(PreshowCard.Ratings("PG-13", 8.3, emptyList()), PreshowCard.Facts(2018, 92)), show.cards)
        assertEquals(10_000L, PreshowTimer(show, null).durationMs)
        assertEquals(5_000L, PreshowTimer(enabled.copy(ratings = false).plan(movie, detail)!!, null).durationMs)
        assertEquals(5_000L, PreshowTimer(enabled.copy(facts = false).plan(movie, detail)!!, null).durationMs)
        val foreign = "unsafe film description"
        for (value in listOf("NaN", "Infinity", "-9", "11.2", "7.1 approved", "7e0", "0", "9.123")) {
            val bad = detail.copy(imdbRating = value, runtime = "90 min $foreign", releaseInfo = "2010 $foreign",
                description = foreign, directors = listOf(foreign), genres = listOf(foreign))
            assertNull(enabled.plan(movie.copy(certificationLabel = "PG $foreign"), bad))
        }
        for ((runtime, minutes) in listOf("92 min" to 92, "2h" to 120, "2:05:00" to 125)) {
            assertEquals(PreshowCard.Facts(2018, minutes), enabled.plan(movie, detail.copy(runtime = runtime))!!.cards.last())
        }
        for (runtime in listOf("0 min", "90h", "1h 65m", "137 books", "90m\n", "9:89:01")) {
            assertEquals(PreshowCard.Facts(2018, null), enabled.plan(movie, detail.copy(runtime = runtime))!!.cards.last())
        }
    }

    @Test fun advisoriesAreSpoilerFreeAndRespectHiddenCategoriesAndLocalOverrides() {
        val values = ContentAdvisories.selected(JSONObject("""{"id":"tt1234567","type":"movie","contentAdvisories":[
            {"category":"violence","severity":"severe","note":"private detail"},
            {"category":"sex","severity":"mild","spoiler":true},
            {"category":"language","severity":"moderate"}]}"""))
        val settings = AdvisorySettings(enabled = true, categories = setOf(AdvisoryCategory.VIOLENCE, AdvisoryCategory.SEX), spoilers = true)
        val subject = AdvisorySubject.title("movie", movie.id)!!
        val advisory = AdvisorySnapshot(settings, mapOf(subject to emptyMap()))
        val rated = detail.copy(contentAdvisories = values)
        val show = enabled.plan(movie, rated, advisory)!!
        assertEquals(PreshowCard.Ratings("PG-13", 8.3, listOf(AdvisoryCategory.VIOLENCE to Severity.SEVERE)), show.cards.first())
        val local = advisory.copy(guides = mapOf(subject to mapOf(AdvisoryCategory.VIOLENCE to AdvisoryValue(Severity.MILD, true))))
        assertEquals(PreshowCard.Ratings("PG-13", 8.3, emptyList()), enabled.plan(movie, rated, local)!!.cards.first())
        val detailOnly = advisory.copy(settings = settings.copy(seconds = 0))
        assertEquals(PreshowCard.Ratings("PG-13", 8.3, emptyList()), enabled.plan(movie, rated, detailOnly)!!.cards.first())
        assertFalse(show.cards.toString().contains("private detail"))
    }

    @Test fun timerUsesElapsedTimeAndBoundsTheAccessibilityExtension() {
        val show = enabled.plan(movie, detail)!!
        val regular = PreshowTimer(show, null)
        assertEquals(10_000L, regular.durationMs)
        assertSame(show.cards.first(), regular.card(0))
        assertSame(show.cards.first(), regular.card(4_999))
        assertSame(show.cards.last(), regular.card(5_000))
        assertEquals(1L, regular.remaining(9_999))
        assertEquals(0L, regular.remaining(11_000))
        assertSame(show.cards.last(), regular.card(Long.MAX_VALUE))
        val extended = PreshowTimer(show, Long.MAX_VALUE)
        assertEquals(20_000L, extended.durationMs)
        assertSame(show.cards.first(), extended.card(9_999))
        assertSame(show.cards.last(), extended.card(10_000))
        assertEquals(10_000L, PreshowTimer(show, -1L).durationMs)
    }

    @Test fun previewsCannotCarryTitlesOrCredentialsAndOnlyExactCertificatesSurvive() {
        val selected = movie.copy(name = "sample", poster = "private", description = "note", trailerYouTubeId = "trailer1234")
        assertEquals(MetaItem(movie.id, movie.type, "", certificationLabel = "PG-13"), selected.preshowPreview())
        assertNull(selected.copy(certificationLabel = "PG-13 official").preshowPreview()!!.certificationLabel)
        assertNull(selected.copy(continueWatchingActivityAtMillis = 2L).preshowPreview())
        assertNull(selected.copy(inferredEditorialType = true).preshowPreview())
        assertNull(selected.copy(progress = Float.NaN).preshowPreview())
    }

    @Test fun onlyAnExplicitChoiceCanUseAnEligibleManualTrailer() {
        val eligible = detail.copy(trailerYouTubeId = "trailer1234")
        assertFalse(enabled.plan(movie, eligible)!!.trailer)
        val only = enabled.copy(ratings = false, facts = false, trailer = true)
        assertNull(only.plan(movie, detail))
        assertNull(only.plan(movie, detail.copy(trailerYouTubeId = "playlist?id")))
        val show = only.plan(movie, eligible)!!
        assertTrue(show.trailer)
        assertEquals(listOf(PreshowCard.Trailer), show.cards)
        assertEquals(5_000L, PreshowTimer(show, null).durationMs)
        assertEquals(15_000L, PreshowVisit.PREVIEW_MS)
        val calls = mutableListOf<String>()
        val clip = Playable("synthetic", "Trailer", isTrailer = true)
        fun start() = PreshowVisit(show, { true }, { calls.add("film") }, { calls.add("preview"); clip })
        val preview = start()
        runBlocking {
            assertNull(preview.resolvePreview())
            assertTrue(calls.isEmpty())
            assertTrue(preview.startPreview())
            assertFalse(preview.startPreview())
            assertTrue(preview.bindPreview { calls.add("release") })
            assertSame(clip, preview.resolvePreview())
            assertNull(preview.resolvePreview())
            preview.finish(fromPreview = false)
            assertEquals(listOf("preview"), calls)
            preview.finish(fromPreview = true)
            preview.finish()
        }
        val normal = start()
        normal.finish()
        assertFalse(normal.startPreview())
        assertEquals(listOf("preview", "release", "film", "film"), calls)
    }

    @Test fun aBoundPreviewIsReleasedBeforeFilmAndCannotOutliveBackOrAViewerChange() = runBlocking {
        val show = enabled.copy(trailer = true).plan(movie, detail.copy(trailerYouTubeId = "trailer1234"))!!
        val clip = Playable("synthetic", "Trailer", isTrailer = true)
        var current = true
        val calls = mutableListOf<String>()
        fun visit(resolve: suspend () -> Playable?) = PreshowVisit(show, { current }, { calls.add("film") }, resolve)
        val lost = visit { current = false; clip }
        assertTrue(lost.startPreview())
        assertTrue(lost.bindPreview { calls.add("stop") })
        assertNull(lost.resolvePreview())
        lost.finish()
        current = true
        lost.finish()
        val back = visit { fail("cancelled resolver"); null }
        assertTrue(back.startPreview())
        assertTrue(back.bindPreview { calls.add("stop") })
        back.cancel()
        back.cancel()
        assertNull(back.resolvePreview())
        back.finish()
        assertEquals(listOf("stop", "stop"), calls)
        for (invalid in listOf(null, clip.copy(isTrailer = false), clip.copy(isLive = true), clip.copy(isTorrent = true))) {
            val failed = visit { invalid }
            assertTrue(failed.startPreview())
            assertNull(failed.resolvePreview())
            failed.finish()
        }
        assertEquals(4, calls.count { it == "film" })
    }

    @Test fun aLateTrailerCannotReplaceSkipOrReopenACancelledVisit() = runBlocking {
        val show = enabled.copy(trailer = true).plan(movie, detail.copy(trailerYouTubeId = "trailer1234"))!!
        var films = 0
        for (cancel in listOf(false, true)) {
            val pending = CompletableDeferred<Playable?>()
            val visit = PreshowVisit(show, { true }, { films++ }, { pending.await() })
            assertTrue(visit.startPreview())
            val response = async(start = CoroutineStart.UNDISPATCHED) { visit.resolvePreview() }
            if (cancel) visit.cancel() else visit.finish()
            pending.complete(Playable("synthetic", "Trailer", isTrailer = true))
            assertNull(response.await())
            visit.finish()
        }
        assertEquals(1, films)
    }

    @Test fun explicitOverridesBypassWhileBothEditionDefaultsQualify() {
        assertTrue(preshowPlayer(PlayerEngineRouter.Override.AUTO, true))
        assertFalse(preshowPlayer(PlayerEngineRouter.Override.MPV, true))
        assertFalse(preshowPlayer(PlayerEngineRouter.Override.EXOPLAYER, true))
        assertTrue(preshowPlayer(PlayerEngineRouter.Override.EXOPLAYER, false))
    }

    @Test fun cancellationLostAdmissionAndReentrantTapsRevokeTheTimer() {
        var ready = true
        val show = enabled.plan(movie, detail)!!
        var plays = 0
        fun start() = PreshowVisit(show, { ready }, { plays++ }, { fail("unexpected trailer"); null })
        val cancelled = start()
        cancelled.cancel()
        cancelled.finish()
        val old = start()
        ready = false
        old.finish()
        ready = true
        old.finish()
        assertEquals(0, plays)
        lateinit var tap: PreshowVisit
        tap = PreshowVisit(show, { ready }, { plays++; tap.finish() }, { fail("unexpected trailer"); null })
        tap.finish()
        tap.finish()
        assertEquals(1, plays)
    }

    @Test fun differentSourceOrPlaybackAttemptCannotInheritWatch() {
        val selected = StreamSource("source", "preferred", "Release", quality = "2160p")
        assertNull(PreshowTarget.capture(selected.copy(isMediaServer = true), 7, 31))
        assertNull(PreshowTarget.capture(selected.copy(externalUrl = "external"), 7, 31))
        assertNull(PreshowTarget.capture(selected, null, 31))
        val ticket = PreshowTarget.capture(selected, 7, 31)!!
        assertTrue(ticket.matches(selected, 7, 31))
        assertFalse(ticket.matches(selected.copy(), 7, 31))
        assertFalse(ticket.matches(selected.copy(addon = "other"), 7, 31))
        assertFalse(ticket.matches(selected.copy(quality = "720p", isTorrent = true), 7, 31))
        assertFalse(ticket.matches(null, 7, 31))
        assertFalse(ticket.matches(selected, 8, 31))
        assertFalse(ticket.matches(selected, 7, 32))
        for (parameter in listOf("exp=1800000000", "expire=1800000000000", "expires=1800000000",
            "expiry=1800000000000", "EXP=1900000000&expires=1800000000")) {
            val stream = selected.copy(url = "https://video.example/feature?$parameter")
            val visit = requireNotNull(PreshowTarget.capture(stream, 7, 31))
            assertTrue(visit.matches(stream, 7, 31, 1_799_999_999_999L))
            assertFalse(visit.matches(stream, 7, 31, 1_800_000_000_000L))
        }
    }

    @Test fun onlyManualDetailWatchUsesThePreshow() {
        fun source(file: String) = File("src/main/kotlin/com/vortx/android/$file.kt").readText()
        for (host in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val content = source(host)
            assertTrue("rememberMovieWatch(" in content)
            assertTrue("playBestWhen(autoWatchAdmission, autoWatchUserPlay)" in content)
            assertTrue("viewModel.play(source)" in content)
            assertTrue("rememberPrivateDetailPlayback(" in content)
        }
        for (shell in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val gate = if (shell.endsWith("TvApp")) "preshowRoute = {" else "val preshowParentCurrent = {"
            val block = source(shell).substringAfter(gate).substringBefore("},")
            assertTrue("playing == null" in block && "pageLink == null" in block && "pendingQueue" in block)
        }
        assertTrue("PreshowSettingsSection(" in source("ui/screens/PlaybackSettingsScreen"))
        assertTrue("titleTarget === target && preshowParentCurrent()" in source("ui/screens/DetailScreen"))
        assertFalse("preshow" in source("player/PlayerScreen").lowercase())
        val gate = source("preshow/Preshow")
        assertTrue("Lifecycle.Event.ON_PAUSE" in gate && "snapshotFlow { window.isWindowFocused }.first { !it }" in gate)
        assertTrue("latestRoute() === movie" in gate && "latestPlayer == player" in gate)
        assertTrue("party?.phase == Phase.CONNECTING" in gate && "party?.phase == Phase.CONNECTED" in gate)
        assertTrue("vm.playAfterPreshow" in gate && "vm.preshowTrailer(" in gate)
        assertTrue("playing = true" in gate && "preshowPlayer(player, MpvEngineFactory.isBundled)" in gate)
        val preview = source("preshow/PreshowTrailer")
        assertTrue("visit.resolvePreview()" in preview && "Player.REPEAT_MODE_OFF" in preview && "volume = 0f" in preview)
        assertTrue("player.release()" in preview && "isOrdinaryDash" in preview && "prepareTrailerSource(" in preview)
        assertTrue("!window.isWindowFocused" in preview.substringBefore("visit.resolvePreview()"))
        assertTrue("window.isWindowFocused" in preview.substringAfter("visit.resolvePreview()").substringBefore("player.play()"))
        assertFalse("playBest(fromStart" in gate)
        assertTrue("viewModel.playBest(fromStart = true)" in source("ui/screens/DetailScreen"))
        val vm = source("ui/viewmodel/DetailViewModel")
        assertTrue("expected != null && best !== expected" in vm)
        assertTrue("admission = admitted, userPlay = true" in vm)
        assertTrue("!browsingMovie || continueWatchingAdmission != null || linkStart != null" in vm)
        assertTrue("resumeAvailable() || _selectedEpisodeId.value != null" in vm)
        val excluded = "vortx_caption_looks.xml"
        val files = File("src/main/res/xml")
        assertTrue(excluded in files.resolve("backup_rules.xml").readText())
        assertEquals(2, files.resolve("data_extraction_rules.xml").readText().split(excluded).size - 1)
    }
}
