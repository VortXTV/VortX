package com.vortx.android.integrations

import com.vortx.android.model.MediaRef
import com.vortx.android.model.PlaybackContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.json.JSONObject
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackScrobblerTest {
    private fun at(percent: Double) = TrackerPosition((percent * 1000).toLong(), 100000L)
    private val episode = MediaRef(true, imdb = "tt1234567", season = 1, episode = 2)
    private val movie = MediaRef(false, tmdb = 1234)

    private class Recorder {
        var current = true
        val sent = mutableListOf<Pair<TrackerCall, String>>()
        val actions get() = sent.map { it.first }
        var beforeIo: suspend (TrackerCall) -> Unit = {}
        var result: suspend (TrackerCall) -> Int = { 201 }
        val route = TrackerRoute({ current }) { action, body, admitted ->
            beforeIo(action)
            if (!admitted.approve() || !admitted()) null else {
                sent += action to body
                result(action)
            }
        }
    }

    private fun CoroutineScope.player(
        ref: MediaRef = episode, trakt: Recorder? = null, simkl: Recorder? = null,
    ) = PlaybackScrobbler(this, ref, trakt?.route, simkl?.route)

    @Test fun failedViewerLookupRefusesOnlyThatRoute() {
        val watched = Recorder()
        val stale = TrackerRoute({ throw IllegalStateException("viewer retired") }) { _, _, _ -> error("no send") }
        runBlocking {
            val play = PlaybackScrobbler(this, movie, stale, watched.route)
            play.start(at(1.0))
            play.stop(at(95.0))
        }
        assertEquals(listOf(TrackerCall.HISTORY), watched.actions)
    }

    @Test fun duplicateEventsAndSeekingUseOnlyTheFinalAdmittedStop() {
        val live = Recorder()
        val watched = Recorder()
        runBlocking {
            val play = player(trakt = live, simkl = watched)
            play.pause(at(5.0))
            play.start(at(10.0))
            play.start(at(10.0))
            play.pause(at(92.0))
            play.pause(at(92.0))
            play.start(at(35.0))
            play.stop(at(79.999))
            play.stop(at(99.0))
            play.start(at(45.0))
        }
        assertEquals(listOf(TrackerCall.START, TrackerCall.PAUSE, TrackerCall.START, TrackerCall.STOP), live.actions)
        assertTrue(watched.sent.isEmpty())
        assertEquals(79.999, JSONObject(live.sent.last().second).getDouble("progress"), 0.0)
    }

    @Test fun oneServiceCanFailWithoutLosingTheOtherAndRewatchIsANewPlay() {
        val live = Recorder().apply { result = { error("offline") } }
        val watched = Recorder()
        runBlocking {
            for (end in listOf(80.0, 90.0)) {
                val play = player(trakt = live, simkl = watched)
                play.start(at(0.0))
                play.stop(at(end))
                play.stop(at(end))
            }
        }
        assertEquals(2, live.actions.count { it == TrackerCall.STOP })
        assertEquals(listOf(TrackerCall.HISTORY, TrackerCall.HISTORY), watched.actions)
        val show = JSONObject(watched.sent.first().second).getJSONArray("shows").getJSONObject(0)
        val season = show.getJSONArray("seasons").getJSONObject(0)
        assertEquals("tt1234567", show.getJSONObject("ids").getString("imdb"))
        assertEquals(1, season.getInt("number"))
        assertEquals(2, season.getJSONArray("episodes").getJSONObject(0).getInt("number"))
    }

    @Test fun recordedPlaybackMustMatchTheAdmittedTitleEpisodeAndType() {
        val context = PlaybackContext(
            PlaybackContext.Owner("owner", true), "tt1234567", "tt1234567:1:2", "series", 1, 2,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null),
        )
        assertTrue(episode.matchesTrackerPlayback(context))
        for (other in listOf(context.copy(contentId = "tt7654321"), context.copy(videoId = "tt1234567:1:3"),
            context.copy(type = "movie"), context.copy(season = 2), context.copy(hasExplicitSeason = false),
            context.copy(episode = 3), context.copy(hasExplicitEpisode = false))) {
            assertTrue(!episode.matchesTrackerPlayback(other))
        }
        val film = context.copy(contentId = "tmdb:1234", videoId = "tmdb:1234", type = "movie", season = null, episode = null)
        assertTrue(movie.matchesTrackerPlayback(film))
        assertTrue(!movie.matchesTrackerPlayback(film.copy(videoId = "tt7654321")))
    }

    @Test fun neverSendSeriesWideOrUnidentifiedHistory() {
        val recorder = Recorder()
        runBlocking {
            for (bad in listOf(episode.copy(season = null), episode.copy(episode = null), episode.copy(episode = 0),
                episode.copy(season = -1), movie.copy(tmdb = null), movie.copy(tmdb = 0),
                movie.copy(season = 2), movie.copy(imdb = "tt1234567"), episode.copy(imdb = "tt123456"),
                episode.copy(imdb = "tt0000000"), episode.copy(imdb = "tt12345678901"))) {
                val play = player(bad, recorder, recorder)
                play.start(at(0.0))
                yield()
                play.stop(at(100.0))
            }
        }
        assertTrue(recorder.sent.isEmpty())
    }

    @Test fun retirementAfterDispatchAndBeforeFirstIoCannotRebindEitherService() {
        val first = Recorder()
        val other = Recorder()
        val waiting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        first.beforeIo = { waiting.complete(Unit); release.await() }
        runBlocking {
            val play = player(movie, first, other)
            play.start(at(0.0))
            waiting.await()
            play.stop(at(94.0))
            first.current = false
            release.complete(Unit)
        }
        assertTrue(first.sent.isEmpty())
        assertEquals(listOf(TrackerCall.HISTORY), other.actions)
        assertEquals(1234, JSONObject(other.sent.single().second).getJSONArray("movies")
            .getJSONObject(0).getJSONObject("ids").getInt("tmdb"))
    }

    @Test fun disposeDoesNotRecaptureLinkedAccountsOrReviveRejectedProgress() {
        val old = Recorder()
        val replacement = Recorder()
        runBlocking {
            val play = player(trakt = old, simkl = old)
            play.start(at(0.0))
            yield()
            old.current = false
            play.stop(at(95.0))
            val fresh = player(trakt = replacement, simkl = replacement)
            fresh.start(at(0.0))
            fresh.stop(null)
            fresh.stop(at(100.0))
        }
        assertEquals(listOf(TrackerCall.START), old.actions)
        assertEquals(listOf(TrackerCall.START), replacement.actions)
    }

    @Test fun manualConflictNeedsConfirmationAndPlaybackCannotClearACheckIn() {
        val recorder = Recorder().apply { result = { if (it == TrackerCall.CHECK_IN) 409 else 201 } }
        runBlocking {
            assertEquals(409, TraktCheckIn.submit(recorder.route, "{}").status)
            val play = player(trakt = recorder)
            play.start(at(0.0))
            play.stop(at(100.0))
        }
        assertEquals(listOf(TrackerCall.CHECK_IN, TrackerCall.START, TrackerCall.STOP), recorder.actions)
    }

    @Test fun confirmedReplacementNeedsSuccessfulDeleteAndSameViewerAfterwards() {
        for (status in listOf(204, 404, 429, 500)) {
            for (retired in listOf(true, false)) {
                val recorder = Recorder().apply {
                    result = { action ->
                        if (action == TrackerCall.DELETE) {
                            if (retired) current = false
                            status
                        } else 201
                    }
                }
                val result = runBlocking { TraktCheckIn.submit(recorder.route, "{}", TraktCheckIn.Conflict.from("{}")).status }
                if (!retired && (status == 204 || status == 404)) {
                    assertEquals(listOf(TrackerCall.DELETE, TrackerCall.CHECK_IN), recorder.actions)
                    assertEquals(201, result)
                } else {
                    assertEquals(listOf(TrackerCall.DELETE), recorder.actions)
                    assertNull(result)
                }
            }
        }
    }

    @Test fun relinkOrDisposalBeforeFirstIoRejectsEvenAConfirmedDelete() {
        val old = Recorder().apply { beforeIo = { current = false } }
        val result = runBlocking { TraktCheckIn.submit(old.route, "{}", TraktCheckIn.Conflict.from("{}")).status }
        assertNull(result)
        assertTrue(old.sent.isEmpty())
    }

    @Test fun aSecondConflictPreservesSuccessfulDeletionAndRequiresAFreshConfirmation() {
        val recorder = Recorder().apply { result = { if (it == TrackerCall.DELETE) 204 else 409 } }
        val offer = TraktCheckIn.Conflict.from("{}")
        runBlocking {
            val result = TraktCheckIn.submit(recorder.route, "{}", offer)
            assertEquals(409, result.status)
            assertTrue(result.previousRemoved)
            assertNull(TraktCheckIn.submit(recorder.route, "{}", offer).status)
        }
        assertEquals(listOf(TrackerCall.DELETE, TrackerCall.CHECK_IN), recorder.actions)
    }

    @Test fun aKnownOrUnreportedExpiryCannotAuthoriseALateDelete() {
        val recorder = Recorder()
        val expired = TraktCheckIn.Conflict.from("""{"expires_at":"2000-01-01T12:00:00.000Z"}""")
        val unknown = TraktCheckIn.Conflict.from("{}", Instant.EPOCH)
        runBlocking {
            assertNull(TraktCheckIn.submit(recorder.route, "{}", expired).status)
            assertNull(TraktCheckIn.submit(recorder.route, "{}", unknown).status)
        }
        assertTrue(recorder.sent.isEmpty())
    }

    @Test fun timePassingWhileTheDeleteIsQueuedInvalidatesItsConsent() {
        var now = Instant.parse("2026-12-01T09:00:00Z")
        val recorder = Recorder().apply { beforeIo = { now = now.plusSeconds(1) } }
        val offer = TraktCheckIn.Conflict.from("""{"expires_at":"2026-12-01T09:00:01Z"}""", now)
        runBlocking { assertNull(TraktCheckIn.submit(recorder.route, "{}", offer) { now }.status) }
        assertTrue(recorder.sent.isEmpty())
    }

    @Test fun unknownProgressNeverMarksHistory() {
        val history = Recorder()
        runBlocking {
            val play = player(simkl = history)
            play.start(at(0.0))
            play.stop(TrackerPosition(1, 0))
            play.stop(at(90.0))
        }
        assertTrue(history.sent.isEmpty())
    }

    @Test fun newEpisodeWaitsForOldStopButSimklDoesNotWaitForTrakt() {
        val live = Recorder()
        val watched = Recorder()
        val waiting = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        val queue = TraktPlaybackQueue()
        val receipts = mutableListOf<Pair<TrackerCall, Int?>>()
        live.result = {
            if (it == TrackerCall.STOP) {
                waiting.complete(Unit)
                release.await()
                503
            } else 201
        }
        runBlocking {
            val first = PlaybackScrobbler(this, movie, live.route, watched.route, queue,
                receipt = { action, status -> receipts += action to status })
            val second = PlaybackScrobbler(this, episode, live.route, null, queue)
            first.start(at(0.0))
            first.stop(at(90.0))
            waiting.await()
            second.start(at(1.0))
            yield()
            assertEquals(listOf(TrackerCall.START, TrackerCall.STOP), live.actions)
            assertEquals(listOf(TrackerCall.HISTORY), watched.actions)
            release.complete(Unit)
        }
        assertEquals(listOf(TrackerCall.START, TrackerCall.STOP, TrackerCall.START), live.actions)
        assertTrue(receipts.contains(TrackerCall.HISTORY to 201))
        assertTrue(receipts.contains(TrackerCall.STOP to 503))
    }

    @Test fun historyOnlyRouteIgnoresUnwatchedStopsAndOneSharedIntentCannotGrantDelivery() {
        val live = Recorder()
        val watched = Recorder()
        val events = mutableListOf<String>()
        runBlocking {
            val intent: (JSONObject) -> com.vortx.android.engine.OHJson.Obj? = { input ->
                events += input.getString("event")
                null
            }
            val historyOnly = PlaybackScrobbler(this, movie, null, watched.route, trial = intent)
            historyOnly.start(at(5.0))
            historyOnly.stop(at(79.999))
            yield()
            assertTrue(events.isEmpty())
            val both = PlaybackScrobbler(this, episode, live.route, watched.route, trial = intent)
            both.start(at(10.0))
            yield()
            both.stop(at(80.0))
        }
        assertEquals(listOf("start", "stop"), events)
        assertEquals(listOf(TrackerCall.START, TrackerCall.STOP), live.actions)
        assertEquals(listOf(TrackerCall.HISTORY), watched.actions)
    }

    @Test fun revocationDuringDecisionSuppressesBothProviderWrites() {
        val original = Recorder()
        val watched = Recorder()
        runBlocking {
            val play = PlaybackScrobbler(this, movie, original.route, watched.route, trial = { input ->
                if (input.getString("event") == "stop") {
                    original.current = false
                    watched.current = false
                }
                null
            })
            play.start(at(0.0))
            yield()
            play.stop(at(94.0))
        }
        assertEquals(listOf(TrackerCall.START), original.actions)
        assertTrue(watched.actions.isEmpty())
    }

    @Test fun providerRetirementAndRefreshOnlyRoutesCannotRunTheDecision() {
        var account = 1
        val events = mutableListOf<String>()
        val retired = TrackerRoute({ true }) { _, _, current ->
            check(current())
            check(account == 2)
            null
        }
        var refreshes = 0
        val expired = TrackerRoute({ true }) { _, _, current ->
            if (current()) refreshes++
            null
        }
        runBlocking {
            val trial: (JSONObject) -> com.vortx.android.engine.OHJson.Obj? = { input ->
                events += input.getString("event")
                null
            }
            val queued = PlaybackScrobbler(this, movie, retired, retired, trial = trial)
            queued.start(at(0.0))
            queued.pause(at(15.0))
            queued.stop(at(90.0))
            account = 2
            val refresh = PlaybackScrobbler(this, movie, expired, null, trial = trial)
            refresh.start(at(0.0))
        }
        assertEquals(1, refreshes)
        assertEquals(emptyList<String>(), events)
    }

    @Test fun disabledOrRetiredRoutesNeverRunTheTrialAndDriftCannotAddHistory() {
        val retired = Recorder().apply { current = false }
        val admitted = Recorder()
        runBlocking {
            val old = PlaybackScrobbler(this, movie, retired.route, retired.route,
                trial = { throw AssertionError("lost permission") })
            old.start(at(1.0))
            old.stop(at(95.0))
            val drift = PlaybackScrobbler(this, movie, null, admitted.route, trial = {
                com.vortx.android.engine.OHJson.Obj("""{"action":"stop","progressPermille":799,"watched":true}""".toByteArray())
            })
            drift.start(at(10.0))
            drift.stop(at(79.9))
        }
        assertTrue(admitted.sent.isEmpty())
        assertTrue(retired.sent.isEmpty())
    }
}
