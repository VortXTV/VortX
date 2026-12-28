package com.vortx.android.integrations

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.sync.ProviderRetryOutbox.Provider
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class TrackerActionsTest {
    @Test fun legacyPlaybackIdsCannotBecomeActionTargets() {
        for (id in listOf("tt123456", "tt12345678901", "tt123456789012")) {
            val request = requireNotNull(TraktPersonal.resumePlayback(MediaType.MOVIE, id, null, null, 600_000))
            assertNull(request.body)
            assertNull(TraktPersonal.title(MediaType.MOVIE, id))
        }
        for (id in listOf("tt000000", "tt12345", "tt1234567890123", "tt123456 ")) {
            assertNull(TraktPersonal.resumePlayback(MediaType.MOVIE, id, null, null, 600_000))
        }
    }

    private val sources = File("src/main/kotlin/com/vortx/android")
    private fun source(name: String) = sources.resolve("$name.kt").readText()

    @Test fun onlyAnExactSelectedEpisodeCanBeScoredAndOnlyAnEpisodeReceiptCanSettleIt() {
        val episode = Episode("tt1234567:0:3", "Special", 0, 3)
        val show = MetaDetail("tt1234567", MediaType.SERIES, "Show", videos = listOf(episode))
        fun target(item: Episode) = TraktPersonal.episode(show.copy(videos = listOf(item)), item.id)
        val exact = requireNotNull(target(episode))
        val request = requireNotNull(exact.rate(9))
        val payload = JSONObject(request.body!!)
        assertEquals(setOf("shows"), payload.keys().asSequence().toSet())
        val row = payload.getJSONArray("shows").getJSONObject(0)
        assertEquals(setOf("ids", "seasons"), row.keys().asSequence().toSet())
        assertEquals("tt1234567", row.getJSONObject("ids").getString("imdb"))
        val season = row.getJSONArray("seasons").getJSONObject(0)
        assertEquals(0, season.getInt("number"))
        assertFalse(season.has("rating"))
        val scored = season.getJSONArray("episodes").getJSONObject(0)
        assertEquals(3, scored.getInt("number"))
        assertEquals(9, scored.getInt("rating"))
        assertFalse(exact.canRemove)
        assertTrue(runCatching { exact.remove() }.isFailure)
        val receipt = """{"added":{"shows":0,"episodes":1},"not_found":{"shows":[],"episodes":[]}}"""
        assertSame(TraktPersonal.Saved, request.read(201, receipt))
        for (bad in listOf(receipt.replace("added", "updated"), receipt.replace(":0", ":1"),
            receipt.replace("[]", "[{}]"), receipt.replace(":1", ":0"), receipt.replace("episodes", "movies"))) {
            assertSame(TraktPersonal.Unavailable, request.read(201, bad))
        }
        val current = """{"type":"episode","show":{"ids":{"imdb":"tt1234567"}},"episode":{"season":0,"number":3},"rating":9}"""
        assertEquals(9, (exact.rating().read(200, "[$current]") as TraktPersonal.Rating).score)
        for (bad in listOf(current.replace(":0", ":1"), current.replace(":3", ":4"),
            current.replace("tt1234567", "tt7654321"), "$current,$current")) {
            assertSame(TraktPersonal.Unavailable, exact.rating().read(200, "[$bad]"))
        }
        for (wrong in listOf(episode.copy(id = "tt7654321:0:3"), episode.copy(id = "ep-3"), episode.copy(episode = 4),
            episode.copy(hasExplicitEpisode = false), episode.copy(hasExplicitSeason = false))) assertNull(target(wrong))
        assertNull(TraktPersonal.episode(show.copy(videos = listOf(episode, episode)), episode.id))
        assertNull(TraktPersonal.episode(show, null))
        assertNull(TraktPersonal.episode(show.copy(type = MediaType.MOVIE), episode.id))
    }

    @Test fun dropOnlySendsAListStatusAndVerifiesTheMatchingShow() {
        val show = MetaDetail("tmdb:tv:235", MediaType.SERIES, "Show")
        val drop = requireNotNull(TrackerActions.dropTarget(show))
        val row = JSONObject(drop.body).getJSONArray("shows").getJSONObject(0)
        assertEquals(setOf("ids", "to"), row.keys().asSequence().toSet())
        assertEquals(235, row.getJSONObject("ids").getInt("tmdb"))
        assertEquals("dropped", row.getString("to"))
        val item = """{"to":"dropped","ids":{"tmdb":"235"},"type":"show"}"""
        val receipt = """{"added":{"shows":[$item]},"not_found":{"shows":[]}}"""
        assertTrue(drop.confirmed(201, receipt))
        for (bad in listOf(receipt.replace("dropped", "plantowatch"), receipt.replace("235", "236"),
            receipt.replace("[]", "[$item]"), receipt.replace("[$item]", "[$item,$item]"),
            receipt.replace("shows", "movies"), "{}", "")) assertFalse(drop.confirmed(201, bad))
        assertFalse(drop.confirmed(200, receipt))
        assertNull(TrackerActions.dropTarget(show.copy(type = MediaType.MOVIE, id = "tt1234567")))
        for (id in listOf("tmdb:movie:235", "tt1234567:2:1", "tt0000000", "mal:7", "tmdb:001")) {
            assertNull(TrackerActions.dropTarget(show.copy(id = id)))
        }
        val wire = source("integrations/TrackerActions")
        assertTrue(wire.contains("providerWatchlistUrl("))
        assertFalse(wire.contains("/sync/history"))
        assertFalse(wire.contains("signOut("))
    }

    @Test fun opaqueManualVetoSurvivesReopenAndOnlyTheExactObservationCanRetireIt() {
        val account = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 7)
        val profile = UUID.randomUUID().toString()
        val initial = FakeCredentialStore()
        val record = NativeProviderCredentials("account." + account.id)
        val tuple = mapOf("traktAccess" to "fixture-access", "traktRefresh" to "fixture-refresh", "traktExpiry" to "3000000000")
        val other = mapOf("simklAccess" to "fixture-other", "simklExpiry" to "0")
        record.edit(tuple + other)
        val document = record.encoded()
        val target = "tt1234567:0:1"
        fun observe(command: TrackerActionLedger.Command = TrackerActionLedger.Inspect(target), store: FakeCredentialStore = initial,
                    owner: SessionOwnerSnapshot.Account = account, viewer: String = profile,
                    provider: Provider = Provider.TRAKT, live: Boolean = true) =
            TrackerActionLedger.apply(store, owner, viewer, record, provider, command) { live }
        val reserve = TrackerActionLedger.Reserve(target, "rating:8")
        assertNull(observe(reserve, live = false))
        val first = requireNotNull(observe(reserve)?.marker)
        assertNull(observe(reserve))
        assertNull(observe(TrackerActionLedger.Reserve(target, "remove")))
        val slot = initial.lastSnapshotKeys.single()
        val stored = requireNotNull(initial.string(slot))
        for (sensitive in listOf(profile, account.id, target, "rating:8", "fixture-access", "fixture-other")) {
            assertFalse(sensitive in slot || sensitive in stored)
        }
        val cold = initial.reopen()
        assertEquals(1, observe(store = cold)?.uncertain)
        assertEquals(0, observe(store = cold, viewer = "other")?.uncertain)
        assertEquals(0, observe(store = cold, provider = Provider.SIMKL)?.uncertain)
        assertEquals(0, observe(store = cold, owner = account.copy(generation = 8))?.uncertain)
        assertNull(observe(store = cold, owner = account.copy(id = UUID.randomUUID().toString())))
        assertNull(observe(TrackerActionLedger.Confirm(first, "rating:7"), cold))
        assertNull(observe(TrackerActionLedger.Confirm(first, "rating:8"), cold, viewer = "other"))
        assertEquals(1, observe(store = cold)?.uncertain)
        assertEquals(0, observe(TrackerActionLedger.Confirm(first, "rating:8"), cold)?.uncertain)
        assertNotNull(observe(reserve, cold))
        assertNull(observe(TrackerActionLedger.Confirm(first, "rating:8"), cold))
        assertEquals(1, observe(store = cold)?.uncertain)
        assertEquals(document, record.encoded())
        record.edit(tuple)
        assertEquals(0, observe(store = cold)?.uncertain)
        record.edit(tuple.mapValues { null })
        assertNull(observe(store = cold))
        assertEquals(stored, initial.string(slot))
    }

    @Test fun cancelledWriteIsNotReissuedAndOnlyAnExactPositiveReadResolvesIt() = runBlocking {
        val account = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 7)
        val record = NativeProviderCredentials("account." + account.id)
        record.edit(mapOf("traktAccess" to "fixture", "traktRefresh" to "fixture2", "traktExpiry" to "3000000000"))
        val store = FakeCredentialStore()
        var selected = true
        val access = TrackerActionLedger.Access { command, current ->
            TrackerActionLedger.apply(store, account, "profile", record, Provider.TRAKT, command, current)
        }
        var posts = 0
        val title = requireNotNull(TraktPersonal.title(MediaType.MOVIE, "tt1234567"))
        suspend fun write() = TrackerActions.perform(access, title.receiptKey, "rating:7", { selected }) {
            posts++
            throw CancellationException()
        }
        assertTrue(runCatching { write() }.exceptionOrNull() is CancellationException)
        assertSame(TraktPersonal.Uncertain, write())
        assertEquals(1, posts)
        suspend fun read(score: Int) = TrackerActions.perform(access, title.receiptKey, null, { selected }) {
            TraktPersonal.Rating(score)
        }
        assertSame(TraktPersonal.Uncertain, read(4))
        assertSame(TraktPersonal.Uncertain, write())
        assertEquals(1, posts)
        assertEquals(7, (read(7) as TraktPersonal.Rating).score)
        assertEquals(0, access.apply(TrackerActionLedger.Inspect()) { true }?.uncertain)
        selected = false
        assertSame(TraktPersonal.Blocked, write())
        assertEquals(1, posts)
        selected = true
        store.rejectWrites = true
        assertSame(TraktPersonal.Blocked, write())
        assertEquals(1, posts)
    }

    @Test fun aSecondDialogCannotReconcileOrPostWhileAWriteIsStillRunning() = runBlocking {
        val account = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 7)
        val record = NativeProviderCredentials("account." + account.id)
        record.edit(mapOf("traktAccess" to "fixture", "traktRefresh" to "fixture2", "traktExpiry" to "3000000000"))
        val store = FakeCredentialStore()
        val access = TrackerActionLedger.Access { command, current ->
            TrackerActionLedger.apply(store, account, "profile", record, Provider.TRAKT, command, current)
        }
        val started = CompletableDeferred<Unit>()
        val stop = CompletableDeferred<Unit>()
        val first = async {
            TrackerActions.perform(access, "same", "rating:8", { true }) {
                started.complete(Unit)
                stop.await()
                TraktPersonal.Saved
            }
        }
        started.await()
        for (intent in listOf(null, "rating:8", "remove")) {
            assertSame(TraktPersonal.Blocked, TrackerActions.perform(access, "same", intent, { true }) {
                error("Duplicate request")
            })
        }
        val independent = TrackerActionLedger.Access("other") { command, current ->
            TrackerActionLedger.apply(store, account, "other", record, Provider.TRAKT, command, current)
        }
        assertSame(TraktPersonal.Saved, TrackerActions.perform(independent, "same", "rating:6", { true }) {
            TraktPersonal.Saved
        })
        stop.complete(Unit)
        assertSame(TraktPersonal.Saved, first.await())
        assertEquals(0, access.apply(TrackerActionLedger.Inspect()) { true }?.uncertain)
    }

    @Test fun aLostCheckInVetoSurvivesAMountAndAConfirmedConflictCanBeReviewed() = runBlocking {
        val owner = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 1)
        val record = NativeProviderCredentials("account." + owner.id)
        record.edit(mapOf("traktAccess" to "test", "traktRefresh" to "test", "traktExpiry" to "3000000000"))
        val store = FakeCredentialStore()
        fun access(local: FakeCredentialStore) = TrackerActionLedger.Access { command, current ->
            TrackerActionLedger.apply(local, owner, "owner", record, Provider.TRAKT, command, current)
        }
        val movie = TraktManualCheckInPolicy.Target.Movie("tt1234567")
        val episode = TraktManualCheckInPolicy.Target.EpisodeTarget("tt1234567", 0, 1)
        var sends = 0
        suspend fun submit(target: TraktManualCheckInPolicy.Target, status: Int?, local: FakeCredentialStore = store,
                           body: String? = null) = TrackerActions.checkIn(access(local), target, { true }) { receipt ->
            sends++
            if (body != null) receipt(body)
            TraktCheckIn.Result(status)
        }
        val movieBody = """{"id":7123456789,"watched_at":"2026-01-01T01:02:03Z","movie":{"ids":{"imdb":"tt1234567"}}}"""
        val episodeBody = """{"id":2,"watched_at":"2026-01-01T01:02:03Z","movie":null,"show":{"ids":{"imdb":"tt1234567"}},"episode":{"season":0,"number":1}}"""
        val conflict = """{"expires_at":"2100-01-01T00:00:00Z"}"""
        assertEquals(409, submit(movie, 409, body = conflict)?.status)
        assertEquals(201, submit(movie, 201, body = movieBody)?.status)
        assertEquals(201, submit(episode, 201, body = episodeBody)?.status)
        assertNull(submit(movie, 201, store.reopen())?.status)
        for (invalid in listOf(movieBody, episodeBody.replace("tt1234567", "tt7654321"),
            episodeBody.replace(":0", ":1"), episodeBody.replace("number\":1", "number\":2"),
            episodeBody.replace("null", "{}"), episodeBody.replace("2026", "bad"), "{}")) {
            assertFalse(TraktManualCheckInPolicy.confirmed(episode, 201, invalid))
        }
        assertFalse(TraktManualCheckInPolicy.confirmed(movie, 409, "{}"))
        assertFalse(TraktManualCheckInPolicy.confirmed(movie, 409, conflict.replace("2100", "2000")))
        assertNull(submit(episode, 201, body = movieBody)?.status)
        assertNull(submit(episode, 201, store.reopen(), episodeBody))
        assertEquals(5, sends)
        assertEquals(1, access(store).apply(TrackerActionLedger.Inspect()) { true }?.uncertain)
    }

    @Test fun resumingEitherHostNeverSendsOlderWork() {
        for (host in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            assertFalse(host, source(host).contains("AccountLibrarySync.drainPending("))
        }
    }

    @Test fun statusAndServiceSpecificConfirmationsReachSharedSettingsAndBothDetailLayouts() {
        val settings = source("ui/screens/IntegrationsScreen")
        assertTrue(settings.contains("TrackerActionStatus("))
        assertTrue(settings.contains("tracker_disconnect_confirm"))
        assertTrue(settings.contains("SIMKLAuth.sessionBoundary.collect"))
        assertTrue(source("ui/components/TraktManualCheckInAction").contains("tracker_check_in"))
        assertTrue(source("ui/components/TraktPersonalActions").contains("TrackerActionDrop("))
        for (host in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            assertTrue(host, source(host).contains("TraktRatingAction("))
            assertTrue(host, source(host).contains("val trackerSelection = selectedEpisodeId"))
            assertTrue(host, source(host).contains(", trackerSelection) }"))
        }
    }

    @Test fun aMistypedMovieOrSeriesAndAConflictingEpisodeNeverCheckIn() {
        val movie = MetaDetail("tmdb:tv:42", MediaType.MOVIE, "Movie")
        val episode = Episode("tt1234567:0:2", "Special", 0, 2)
        val series = MetaDetail("tt1234567", MediaType.SERIES, "Series", videos = listOf(episode))
        for (id in listOf("tmdb:tv:42", "tmdb:001", "tt0000000", " tt1234567", "tmdb:2147483648", "tt123456", "tt12345678901")) {
            assertNull(id, TraktManualCheckInPolicy.target(movie.copy(id = id), null))
        }
        assertNotNull(TraktManualCheckInPolicy.target(series, episode))
        assertNull(TraktManualCheckInPolicy.target(series.copy(videos = emptyList()), episode))
        assertNull(TraktManualCheckInPolicy.target(series, episode.copy(id = "tt7654321:0:2")))
        for (bad in listOf(episode.copy(hasExplicitSeason = false), episode.copy(hasExplicitEpisode = false),
            episode.copy(id = "tt5555555:0:2"), episode.copy(id = "tt1234567:0:3"))) {
            assertNull(TraktManualCheckInPolicy.target(series.copy(videos = listOf(bad)), bad))
        }
        assertNull(TraktManualCheckInPolicy.target(series.copy(videos = listOf(episode, episode)), episode))
        assertNull(TraktManualCheckInPolicy.target(series.copy(id = "tmdb:movie:42"), episode))
    }

    @Test fun onlyDisplayedDestinationsCanReceiveOneMatchingCommitEvenAcrossDispatchers() = runBlocking {
        val owner = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 7)
        var original = true
        val routes = mutableMapOf(Provider.TRAKT to 11L)
        val choice = TrackerLibraryChoice(owner, MediaType.MOVIE, "tt1234567", true, routes) { original }
        routes[Provider.SIMKL] = 15L
        assertNull(TrackerLibraryChoice.atCommit())
        TrackerLibraryChoice.run(choice) {
            kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                assertSame(choice, TrackerLibraryChoice.atCommit())
                assertFalse(choice.claim(owner.copy(generation = 8), MediaType.MOVIE, "tt1234567", true))
                assertFalse(choice.claim(owner, MediaType.SERIES, "tt1234567", true))
                assertFalse(choice.claim(owner, MediaType.MOVIE, "tt7654321", true))
                assertFalse(choice.claim(owner, MediaType.MOVIE, "tt1234567", false))
                assertTrue(choice.claim(owner, MediaType.MOVIE, "tt1234567", true))
                assertFalse(choice.claim(owner, MediaType.MOVIE, "tt1234567", true))
                assertNull(choice.epoch(Provider.SIMKL))
                assertEquals(11L, choice.epoch(Provider.TRAKT))
                original = false
                assertNull(choice.epoch(Provider.TRAKT))
            }
        }
        assertNull(TrackerLibraryChoice.atCommit())
        val removal = TrackerLibraryChoice(owner, MediaType.MOVIE, "tt1234567", false, routes) { true }
        assertNull(removal.epoch(Provider.SIMKL))
    }

    @Test fun explicitChoicesCannotAcquireSuccessorCredentialsOrEnrollFromUnlabeledPaths() {
        val sync = source("sync/AccountLibrarySync").substringAfter("private fun mirror(")
        assertTrue(sync.indexOf("TrackerLibraryChoice.atCommit()") in 0 until sync.indexOf("launchCommittedInOrder("))
        assertTrue(source("ui/components/PosterCard").contains("tracker_card_add"))
        for (card in listOf("ui/screens/OtherScreens", "ui/tv/TvLibraryPosterCard"))
            assertTrue(card, source(card).contains("TrackerLibraryRemoval("))
        for (provider in listOf("TraktAuth", "SIMKLAuth"))
            assertTrue(source("integrations/" + provider).contains("invalidateForOwner("))
        val auth = source("integrations/TraktAuth")
        assertFalse(auth.substringAfter("fun personalAction(").substringBefore("fun ").contains("validToken("))
        assertTrue(auth.substringAfter("fun playbackPost(").contains("if (manual) return@post null"))
        assertTrue(source("ui/components/TraktPersonalActions").contains("KEY_SIMKL_WATCHLIST"))
    }
}
