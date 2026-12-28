package com.vortx.android.player

import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.catalog.permitsRecommendation
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.ContinueWatchingSnapshot
import com.vortx.android.engine.EngineState
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.queue.PlaybackQueueEntry
import com.vortx.android.player.queue.PlaybackQueueState
import com.vortx.android.skip.CreditScenes
import com.vortx.android.skip.MpvChapter
import com.vortx.android.skip.SegmentCandidate
import com.vortx.android.skip.SegmentResolver
import com.vortx.android.skip.SkipSegment
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PostPlayTest {
    private val owner = ContinueWatchingOwner("one", "slot", "account.example", true, 17L)
    private val movie = MetaDetail("tt10001", MediaType.MOVIE, "Seed")
    private val playing = Playable("local", movie.name, watchPartyVideoId = movie.id)
    private val films = (1..9).map { MetaItem("tmdb:$it", MediaType.MOVIE, "Film $it", year = "2020") }
    private val group = CollectionClient.MovieCollection(9, "Group", films.take(4), films[0].id,
        films.take(4).mapTo(mutableSetOf()) { it.id }, postPlayOrigin = movie.id)
    private val emptyHistory = ContinueWatchingSnapshot(owner, emptyList())

    private fun series(edit: JSONObject.() -> Unit = {}): MetaDetail {
        val rows = JSONArray()
        for (i in 1..2) rows.put(JSONObject().put("id", "tt10002:1:$i").put("season", 1).put("episode", i))
        val meta = JSONObject().put("id", "tt10002").put("name", "Series").put("type", "series")
            .put("videos", rows).put("status", "Ended").put("number_of_episodes", 2).put("number_of_seasons", 1)
            .apply(edit)
        val ready = JSONObject().put("type", "Ready").put("content", meta)
        return EngineState.projectedMetaDetail(JSONObject().put("metaItems",
            JSONArray().put(JSONObject().put("content", ready))))!!.copy(watchedVideoIds = setOf("tt10002:1:1"))
    }

    @Test fun requiresExplicitFinalityAndEveryEarlierEpisode() {
        fun finished(meta: MetaDetail, id: String = "tt10002:1:2") =
            meta.completedForPostPlay(playing.copy(watchPartyVideoId = id), id)
        assertTrue(finished(series()))
        assertTrue(finished(series {
            remove("status")
            remove("number_of_episodes")
            remove("number_of_seasons")
            getJSONArray("videos").getJSONObject(1).put("isSeriesFinale", true)
        }))
        assertFalse(finished(series { remove("status") }))
        assertFalse(finished(series { remove("number_of_episodes") }))
        assertFalse(finished(series { put("number_of_episodes", 3) }))
        assertFalse(finished(series { put("number_of_seasons", 2) }))
        assertFalse(finished(series { put("status", "Returning Series") }))
        assertFalse(finished(series { put("next_episode_to_air", JSONObject().put("episode_number", 3)) }))
        assertFalse(finished(series { put("in_production", true) }))
        assertFalse(finished(series { put("last_episode_to_air", JSONObject().put("season_number", 1).put("episode_number", 3)) }))
        assertFalse(finished(series { getJSONArray("videos").getJSONObject(1).put("released", "2999-01-01") }))
        assertFalse(finished(series { getJSONArray("videos").getJSONObject(1).put("episode", 3) }))
        assertFalse(finished(series { getJSONArray("videos").getJSONObject(1).put("seriesId", "other") }))
        assertFalse(finished(series { getJSONArray("videos").getJSONObject(0).put("isSeriesFinale", true) }))
        assertFalse(finished(series().copy(watchedVideoIds = emptySet())))
        assertFalse(finished(series(), "tt10002:1:1"))
        assertFalse(finished(series().withEpisodeChoices { emptyList() }))
        assertFalse(series().completedForPostPlay(playing, "tt10002:1:2"))
    }

    @Test fun needsExactOrdinaryMovieMount() {
        assertTrue(movie.completedForPostPlay(playing, null))
        for (candidate in listOf(playing.copy(isLive = true), playing.copy(isTrailer = true),
            playing.copy(userForcedSource = true), playing.copy(watchPartyVideoId = null),
            playing.copy(watchPartyVideoId = "tt22222"))) {
            assertFalse(movie.completedForPostPlay(candidate, null))
        }
        assertFalse(movie.copy(type = MediaType.TV).completedForPostPlay(playing, null))
    }

    @Test fun exactOwnerAndAnIdleQueueAreRequired() {
        val context = PlaybackContext(PlaybackContext.Owner(owner.profileId, true), movie.id, movie.id,
            "movie", null, null, movie.name, null, PlaybackContext.Provenance(null, null, false, null, null),
            nativeSessionRevision = owner.revision)
        val mounted = playing.copy(playbackContext = context)
        assertTrue(mounted.matchesPostPlayOwner(owner))
        assertFalse(mounted.matchesPostPlayOwner(owner.copy(profileId = "other")))
        assertFalse(mounted.matchesPostPlayOwner(owner.copy(revision = 18L)))
        assertFalse(playing.matchesPostPlayOwner(owner))
        assertFalse(movie.completedForPostPlay(mounted.copy(privateSession = PrivatePlaybackSession.capture { true }), null))
        val idle = PlaybackQueueState(owner = owner, ready = true)
        assertTrue(idle.allowsPostPlay(owner))
        assertFalse(idle.copy(ready = false).allowsPostPlay(owner))
        assertFalse(idle.copy(order = idle.order.copy(repeatAll = true)).allowsPostPlay(owner))
        assertFalse(idle.copy(owner = owner.copy(revision = 18L)).allowsPostPlay(owner))
        assertFalse(idle.copy(entries = listOf(PlaybackQueueEntry("id", films.first()))).allowsPostPlay(owner))
    }

    @Test fun nextUnseenFilmThenUnseenRelatedNeverCarryAnAutomaticRoute() {
        val seen = listOf(films[1].copy(id = "tmdb:movie:2", watched = true), films[4].copy(progress = 0.4f))
        val extras = films + listOf(films[6].copy(id = "tmdb:movie:7"))
        val picks = postPlayPicks(movie, false, group, extras, seen)
        assertEquals(listOf("tmdb:3", "tmdb:6", "tmdb:7", "tmdb:8", "tmdb:9"), picks.map { it.item.id })
        assertTrue(picks.first().inOrder)
        assertTrue(picks.drop(1).none { it.inOrder })
        assertTrue(picks.all { it.item.preferredEpisode == null && it.item.resumeSeconds == null })
        assertTrue(postPlayPicks(movie, false, group.copy(currentPartId = "missing"), emptyList(), seen).isEmpty())
        assertTrue(postPlayPicks(movie, false, group.copy(currentPartId = films[3].id), emptyList(), seen).isEmpty())
        assertTrue(postPlayPicks(movie, false, null, listOf(films[0].copy(year = "2999"),
            films[1].copy(watched = true), films[3].copy(id = "private:1"),
            films[4].copy(type = MediaType.TV), films[5].copy(id = movie.id), films[6].copy(resumeSeconds = 12.0),
            films[7].copy(previewRelease = "2999-01-01"), films[8].copy(serverTitleOnly = true)), seen).isEmpty())
    }

    @Test fun alternativePublicIdsCannotReintroduceWatchedOrHiddenTitles() {
        val second = MetaItem("tmdb:2", MediaType.SERIES, "Two")
        val title = second.copy(id = "tt1234567")
        val results = listOf(second, title)
        for (variant in listOf("tmdb:tv:2", "tmdb:series:2", "tmdb:show:2")) {
            val history = listOf(second.copy(id = variant), title.copy(id = "imdb:tt1234567"))
            assertTrue(postPlayPicks(series(), false, null, results, history).isEmpty())
            assertTrue(postPlayPicks(series(), false, null, results, emptyList()) {
                it.id != variant && it.id != "imdb:tt1234567"
            }.isEmpty())
        }
        val retained = postPlayPicks(series(), false, null, results, listOf(films[1], second.copy(id = "tmdb:movie:2")))
        assertEquals(results.map { it.id }, retained.map { it.item.id })
    }

    @Test fun collectionPriorityRequiresAUniqueMatchingOrigin() {
        val matches = JSONArray().put(JSONObject().put("id", 1))
        val find = JSONObject().put("movie_results", matches)
        val seed = JSONObject().put("id", 1).put("imdb_id", movie.id)
        val payload = JSONObject().put("id", 9).put("parts", JSONArray().put(JSONObject().put("id", 1)))
        fun origin() = CollectionClient.postPlayOrigin(movie.id, 1, 9, find, seed, payload)
        assertEquals(movie.id, origin())
        seed.put("imdb_id", "tt22222")
        assertNull(origin())
        seed.put("imdb_id", movie.id).put("id", 2)
        assertNull(origin())
        seed.put("id", 1)
        payload.put("id", 10)
        assertNull(origin())
        payload.put("id", 9)
        matches.put(JSONObject().put("id", 2))
        assertNull(origin())
        for (invalid in listOf(null, "tt22222")) {
            val picks = postPlayPicks(movie, false, group.copy(postPlayOrigin = invalid),
                films.drop(5).take(1), emptyList())
            assertEquals("tmdb:6", picks.single().item.id)
            assertFalse(picks.single().inOrder)
        }
    }

    @Test fun storyOrderRespectsReleaseChoiceAndKnownAliases() {
        val order = FilmWatchOrders("""[{"name":"Guide","films":[
            {"imdb":"tt10001","tmdb":1,"title":"One","year":2000,"story":1},
            {"imdb":"tt10002","tmdb":2,"title":"Two","year":2001,"story":3},
            {"imdb":"tt10003","tmdb":3,"title":"Three","year":2002,"story":2}]}]""")
        val guide = order.match(listOf(movie.id))!!
        val seed = movie.copy(filmGuide = guide)
        fun next(release: Boolean, history: List<MetaItem>) =
            postPlayPicks(seed, release, group, films.take(3), history).single().item.id
        assertEquals("tt10003", next(false, emptyList()))
        assertEquals("tt10002", next(true, emptyList()))
        assertEquals("tt10002", next(false, listOf(films[2])))
        for (hidden in listOf("tmdb:3", "tmdb:movie:3", "tt10003")) {
            assertEquals("tt10002", postPlayPicks(seed, false, group, emptyList(), emptyList()) {
                it.id != hidden
            }.single().item.id)
        }
        assertTrue(postPlayPicks(movie, false, null, listOf(films[5]), emptyList()) {
            it.id != "tmdb:movie:6"
        }.isEmpty())
        assertTrue(postPlayPicks(seed, true, group, films.take(3), films.take(3)).isEmpty())
    }

    @Test fun explicitProviderVetoesCannotBecomeSuggestions() {
        val clean = JSONObject().put("adult", false).put("media_type", "movie")
        assertTrue(clean.permitsRecommendation(MediaType.MOVIE))
        assertFalse(clean.permitsRecommendation(MediaType.SERIES))
        assertFalse(clean.put("adult", true).permitsRecommendation(MediaType.MOVIE))
        assertFalse(JSONObject().put("type", "channel").permitsRecommendation(MediaType.MOVIE))
        assertFalse(JSONObject().put("isLive", true).permitsRecommendation(MediaType.SERIES))
        assertFalse(JSONObject().put("adult", "true").permitsRecommendation(MediaType.SERIES))
    }

    @Test fun noHistoryReadUntilAdmittedNoPublicationAfterRevocation() = runBlocking {
        var admitted = false
        var reads = 0
        suspend fun load(result: ContinueWatchingSnapshot?, revoke: Boolean = false): List<PostPlayPick> =
            loadPostPlay(owner, current = { admitted }, history = {
                reads++
                if (revoke) admitted = false
                result
            }) { postPlayPicks(movie, false, group, films, it) }
        assertTrue(load(emptyHistory).isEmpty())
        assertEquals(0, reads)
        admitted = true
        assertTrue(load(null).isEmpty())
        assertTrue(load(emptyHistory.copy(owner = owner.copy(revision = 18L))).isEmpty())
        assertTrue(load(emptyHistory).isNotEmpty())
        assertTrue(load(emptyHistory, revoke = true).isEmpty())
        try {
            loadPostPlay(owner, { true }, { throw CancellationException() }) { emptyList() }
            fail("Cancellation was swallowed")
        } catch (_: CancellationException) { }
    }

    @Test fun delayedHistoryCannotAdoptAReplayOrSpendTheNextHandoff() = runBlocking {
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val end = PlayerState(hasEnded = true, seekLoad = 7, seekRevision = 9)
        var live = end
        val first = requireNotNull(coordinator.capturePostPlayEnd(outer, end))
        val release = CompletableDeferred<Unit>()
        val rows = async(start = CoroutineStart.UNDISPATCHED) {
            loadPostPlay(owner, { first(live) }, history = {
                release.await()
                emptyHistory
            }) { postPlayPicks(movie, false, group, films, it) }
        }
        assertFalse(rows.isCompleted)
        live = end.copy(seekPending = true, seekRevision = 10)
        assertFalse(first(live))
        live = end.copy(hasEnded = false, seekRevision = 10)
        assertFalse(first(live))
        live = end.copy(seekRevision = 10)
        release.complete(Unit)
        assertTrue(rows.await().isEmpty())
        assertFalse(first(live))
        val second = requireNotNull(coordinator.capturePostPlayEnd(outer, live))
        assertTrue(second(live))
        assertFalse(second(live.copy(seekLoad = 8)))
        assertTrue(coordinator.offerEpisodeHandoff(outer))
        assertFalse(second(live))
        assertFalse(coordinator.offerEpisodeHandoff(outer))
        assertNull(coordinator.capturePostPlayEnd(outer, live))
    }

    @Test fun anInterveningSourceChoicePermanentlyRetiresTheOfferEvenIfItFails() {
        val coordinator = PlayerSourceSwitchCoordinator()
        val outer = coordinator.replaceOuterSession()
        val end = PlayerState(hasEnded = true)
        val first = requireNotNull(coordinator.capturePostPlayEnd(outer, end))
        assertTrue(first(end))
        val request = requireNotNull(coordinator.beginRequest(outer))
        assertFalse(first(end))
        assertNull(coordinator.capturePostPlayEnd(outer, end))
        assertTrue(coordinator.finishIfCurrent(request) {})
        assertFalse(first(end))
        val next = requireNotNull(coordinator.capturePostPlayEnd(outer, end))
        coordinator.replaceOuterSession()
        assertFalse(next(end))
    }

    @Test fun explicitChoicePreservesTheSelectedNamespaceAndRechecksOwnership() = runBlocking {
        var current = true
        val requests = mutableListOf<Pair<String, MediaType>>()
        suspend fun resolve(card: MetaItem, result: String?, retire: Boolean = false) =
            postPlayDestination(card, movie.id, { current }) { id, kind ->
                requests += id to kind
                if (retire) current = false
                result
            }
        assertNull(resolve(films[0].copy(id = movie.id), "tt99999"))
        assertEquals("tt10002", resolve(films[0].copy(id = "tt10002"), null)?.id)
        assertTrue(requests.isEmpty())
        assertEquals("tt10002", resolve(films[1].copy(id = "tmdb:movie:2"), "tt10002")?.id)
        assertEquals(listOf("tmdb:2" to MediaType.MOVIE), requests)
        assertNull(resolve(films[2], movie.id))
        assertEquals(films[2], resolve(films[2], "ttINVALID"))
        val series = films[3].copy(type = MediaType.SERIES)
        assertEquals(series, resolve(series, null))
        assertEquals("tmdb:4" to MediaType.SERIES, requests.last())
        assertNull(resolve(films[4], "tt10005", retire = true))
        assertNull(resolve(films[5], "tt10006"))
        assertEquals(5, requests.size)
    }

    @Test fun hintsNeedAffirmativeScenesAndPreserveProtection() {
        fun cues(vararg names: String) = SegmentResolver.timeline(emptyList(), 100.0,
            names.mapIndexed { i, name -> MpvChapter(name, 80.0 + i) }).creditScenes
        assertNull(cues("End credits", "Preview", "Post credits theory", "Main"))
        assertEquals(CreditScenes.MID, cues("Mid-Credits Scene 1"))
        assertEquals(CreditScenes.POST, cues("After credits"))
        assertEquals(CreditScenes.BOTH, cues("Mid-credit", "Post credits scene"))
        val story = SegmentCandidate.story(96.0, null, SegmentCandidate.Source.CROWD_API)
        val credits = SegmentCandidate(SkipSegment.Kind.CREDITS, 75.0, 100.0, SegmentCandidate.Source.MANUAL, 1.0)
        val timeline = SegmentResolver.timeline(listOf(credits, story), 100.0)
        assertEquals(CreditScenes.POST, timeline.creditScenes)
        assertEquals(96.0, timeline.segments.single().end, 0.0)
        assertTrue(timeline.holdsAdvance(99_000L))
        for (bad in listOf(SegmentCandidate.incompleteCache, story.copy(start = -1.0), story.copy(start = 101.0),
            story.copy(end = 95.0), story.copy(start = Double.NaN))) {
            assertNull(SegmentResolver.timeline(listOf(bad), 100.0).creditScenes)
        }
    }
}
