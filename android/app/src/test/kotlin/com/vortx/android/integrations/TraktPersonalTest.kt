package com.vortx.android.integrations

import com.vortx.android.model.MediaType
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import java.io.File
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TraktPersonalTest {
    private val movie = checkNotNull(TraktPersonal.title(MediaType.MOVIE, "tt1234567"))
    private val show = checkNotNull(TraktPersonal.title(MediaType.SERIES, "tmdb:tv:12"))

    @Test fun playbackIsStrictReadOnlyExactAndNeverUsesAnEpisodeIdAsTheSeries() {
        val movieRead = requireNotNull(movie.playback(null, null, 7200000))
        assertNull(movieRead.body)
        assertEquals("/sync/playback/movies?extended=full", movieRead.path)
        val row = """{"type":"movie","movie":{"ids":{"imdb":"tt1234567"}},"progress":16.66667,"paused_at":"2024-01-01T00:00:00Z"}"""
        val pause = movieRead.read(200, "[$row]") as TraktPersonal.Pause
        assertEquals(1200000L, pause.positionMs)
        assertEquals(2024, pause.pausedAt.atZone(java.time.ZoneOffset.UTC).year)
        assertSame(TraktPersonal.Unavailable, movieRead.read(401, "[$row]"))
        for (bad in listOf("[]", "[$row,$row]", "[" + row.replace("tt1234567", "tt1234568") + "]",
                "[" + row.replace("2024-01-01", "2024-02-31") + "]",
                "[" + row.replace("16.66667", "12,\"progress\":34") + "]") +
                listOf("0", "95", "-1", "1e1000", "null", "true", "\"12\"").map { "[" + row.replace("16.66667", it) + "]" }) {
            assertSame(TraktPersonal.Unavailable, movieRead.read(200, bad))
        }
        val episodeRead = requireNotNull(show.playback(1, 2, 3600000))
        assertEquals("/sync/playback/episodes?extended=full", episodeRead.path)
        assertNull(episodeRead.body)
        val episode = """{"type":"episode","show":{"ids":{"tmdb":12}},"episode":{"ids":{"tmdb":12},"season":1,"number":2},"progress":50,"paused_at":"2024-01-02T00:00:00Z"}"""
        assertEquals(1800000L, (episodeRead.read(200, "[$episode]") as TraktPersonal.Pause).positionMs)
        for (wrong in listOf(episode.replaceFirst(":12", ":13"), episode.replace(":2}", ":3}"),
            episode.replace(":2}", ":2.0}"), episode.replace(":1,", ":0,"), row)) {
            assertSame(TraktPersonal.Unavailable, episodeRead.read(200, "[$wrong]"))
        }
        assertNull(show.playback(null, 1, 1000))
        assertNull(show.playback(1, 0, 1000))
        assertNull(movie.playback(1, 1, 1000))
        assertNull(movie.playback(null, null, 0))
        assertTrue(runCatching { TraktPersonal.Request(movieRead.path, "{}") { _, _ -> TraktPersonal.Saved } }.isFailure)
        assertTrue(runCatching { TraktPersonal.Request(movieRead.path + "&user=other") { _, _ -> TraktPersonal.Saved } }.isFailure)
    }

    @Test fun privateActionsAreExclusiveToTheAdmittedNonKidsAccountOwner() {
        val owner = UserProfile(id = "A", name = "A", avatar = "A", isOwner = true)
        val guest = UserProfile(id = "B", name = "B", avatar = "B")
        val profiles = listOf(owner, guest)
        val account = SessionOwnerSnapshot.Account("account", 1)
        fun roster(rows: List<UserProfile> = profiles, active: UserProfile = owner, picked: Boolean = true) =
            AdmittedPickerRoster(Any(), account, rows, active.id, false, picked)
        val original = roster()
        val first = TraktPersonal.viewerProof(original, profiles, owner, false)
        assertNotNull(first)
        assertSame(first, TraktPersonal.viewerProof(original, profiles, owner, false))
        assertNotSame(first, TraktPersonal.viewerProof(roster(), profiles, owner, false))
        assertNull(TraktPersonal.viewerProof(null, profiles, owner, false))
        assertNull(TraktPersonal.viewerProof(original, profiles, owner, true))
        assertNull(TraktPersonal.viewerProof(roster(picked = false), profiles, owner, false))
        assertNull(TraktPersonal.viewerProof(original, profiles, owner.copy(), false))
        assertNull(TraktPersonal.viewerProof(original, profiles.toList(), owner, false))
        assertNull(TraktPersonal.viewerProof(roster(active = guest), profiles, guest, false))
        for (invalid in listOf(listOf(owner.copy(isKids = true)), listOf(owner.copy(usesOwnAccount = true)),
            listOf(owner, guest.copy(isOwner = true)),
            listOf(owner, guest.copy(id = owner.id)))) {
            assertNull(TraktPersonal.viewerProof(roster(invalid, invalid.first()), invalid, invalid.first(), false))
        }
    }

    @Test fun trackingRechecksTheLiveOwnerWithoutBindingPlaybackToOneRosterPublication() {
        val mount = Any()
        val account = SessionOwnerSnapshot.Account("account", 1)
        val original = UserProfile("A", "Original", "a", isOwner = true)
        val first = AdmittedPickerRoster(mount, account, listOf(original), original.id, false, false)
        val updated = original.copy(name = "Edited", accentID = "blue")
        val guest = UserProfile("B", "Guest", "b")
        val profiles = listOf(guest, updated)
        fun live(session: Any = mount, owner: SessionOwnerSnapshot.Account = account,
                 rows: List<UserProfile> = profiles, id: String = updated.id, pending: Boolean = false) =
            AdmittedPickerRoster(session, owner, rows, id, pending, false, viewerContinues = true)
        assertTrue(first.retainsTrackerOwner(live(), profiles, updated, false))
        assertFalse(first.retainsTrackerOwner(live(), profiles, original, false))
        assertFalse(first.retainsTrackerOwner(live(), profiles, updated, true))
        assertFalse(first.retainsTrackerOwner(live(pending = true), profiles, updated, false))
        assertFalse(first.retainsTrackerOwner(live(Any()), profiles, updated, false))
        assertFalse(first.retainsTrackerOwner(live(owner = account.copy(generation = 2)), profiles, updated, false))
        assertFalse(first.retainsTrackerOwner(live(owner = account.copy(id = "other")), profiles, updated, false))
        for (changed in listOf(updated.copy(isKids = true), updated.copy(isOwner = false),
            updated.copy(usesOwnAccount = true), guest.copy(isOwner = true))) {
            val rows = listOf(changed)
            assertFalse(first.retainsTrackerOwner(live(rows = rows, id = changed.id), rows, changed, false))
        }
    }

    @Test fun phoneAndTvReachExplicitOwnerScopedActionsWithoutAutomaticSubmissionOrImport() {
        val root = File("src/main/kotlin/com/vortx/android")
        fun source(name: String) = File(root, name + ".kt").readText()
        assertTrue(source("ui/screens/DetailScreen").contains("TraktRatingAction(detail = m,"))
        assertTrue(source("ui/tv/TvDetailScreen").contains("TraktRatingAction(detail = detail,"))
        assertTrue(source("ui/tv/TvSettingsScreen").contains("IntegrationsScreen(repo = repo,"))
        assertTrue(source("ui/screens/IntegrationsScreen").contains("TraktListsAction()"))
        val ui = source("ui/components/TraktPersonalActions")
        val rating = ui.substringAfter("private fun RatingDialog(").substringBefore("internal fun TraktListsAction(")
        assertTrue(rating.contains("title.remove()"))
        assertTrue(rating.contains("onClick = { perform(title.rating()) }"))
        assertTrue(rating.contains("is TraktPersonal.Rating"))
        assertTrue(rating.contains("title.rate("))
        assertTrue(rating.contains("onClick = submit"))
        assertFalse(rating.contains("LaunchedEffect("))
        assertTrue(ui.contains("SecureFlagPolicy.SecureOn"))
        assertTrue(ui.contains("TraktAuth.sessionBoundary.collectAsState()"))
        assertTrue(ui.contains("store.pickerRoster.collectAsState()"))
        assertTrue(ui.contains("app.isPickerRosterCurrent(manager, roster)"))
        assertTrue(ui.contains("native.isPickerMountCurrent(live.mount, account)"))
        assertTrue(ui.contains("TraktAuth.watchlistEpoch(account) == epoch"))
        assertTrue(ui.contains("Lifecycle.Event.ON_STOP"))
        assertTrue(ui.contains("onDispose { gate.retire() }"))
        for (unsafe in listOf("Log.", "rememberSaveable", "SharedPreferences", "TraktRatingsSync", "importList")) {
            assertFalse(unsafe, ui.contains(unsafe))
        }
        val wire = source("integrations/ProviderMirrorTransport").substringAfter("suspend fun personalTrakt(")
            .substringBefore("suspend fun postDurable(")
        assertTrue(wire.contains("operation.claimOutbound(ticket)"))
        assertTrue(wire.contains("credential.matches() && current()"))
        assertTrue(wire.contains("response.peekBody("))
    }

    @Test fun onlyAConfirmedUnauthorizedReplyRejectsTheSession() {
        val request = TraktPersonal.lists()
        assertSame(TraktPersonal.Rejected, TraktPersonal.failure(401))
        // A raw parser cannot prove origin. Only the verified transport can report a rejection.
        assertSame(TraktPersonal.Unavailable, request.read(401, ""))
        assertSame(TraktPersonal.Unavailable, request.read(401, "not JSON"))
        for (code in listOf(0, 302, 400, 403, 404, 429, 500, 503)) {
            assertSame(TraktPersonal.Unavailable, TraktPersonal.failure(code))
            assertSame(TraktPersonal.Unavailable, request.read(code, "[]"))
        }
        assertSame(TraktPersonal.Unavailable, request.read(200, "malformed"))
        val root = java.io.File("src/main/kotlin/com/vortx/android")
        fun source(name: String) = root.resolve("$name.kt").readText()
        val transport = source("integrations/ProviderMirrorTransport")
            .substringAfter("suspend fun personalTrakt(").substringBefore("suspend fun postDurable(")
        val rejection = transport.indexOf("TraktPersonal.failure(response.code)")
        assertTrue(rejection > 0)
        for (proof in listOf("ticket.isClaimedAndCurrent()", "response.networkResponse == null",
            "response.priorResponse != null", "response.request.url != wire.url")) {
            assertTrue(proof, transport.indexOf(proof) in 0 until rejection)
        }
        val auth = source("integrations/TraktAuth")
        for (entry in listOf("fun playbackPost(", "fun personalAction(", "fun sessionBoundRequest(")) {
            val body = auth.substringAfter(entry).substringBefore("\n    }")
            assertTrue(entry, body.contains("reconcileRejectedAccess("))
        }
        assertTrue(auth.substringAfter("fun sessionBoundRequest(").contains("followRedirects = false"))
        val badges = source("ui/components/TraktHomeBadges")
        assertTrue(badges.contains("TraktPersonal.Rejected"))
        assertTrue(badges.substringAfter("if (rejected ||").substringBefore("delay(").contains("snapshot = null"))
        val tv = source("ui/tv/TvSettingsScreen")
        assertFalse(tv.contains("scrobble and sync watched history"))
        assertTrue(tv.contains("read-only Trakt badges"))
        val settings = source("ui/screens/IntegrationsScreen")
        assertTrue(settings.contains("Local history stays unchanged."))
        assertFalse(settings.contains("Show titles completed on SIMKL as watched here."))
    }

    @Test fun onlyExactMovieAndShowIdsCanBeRated() {
        for (id in listOf("", "tt1", "tt0000000", "tt1234567:1:1", "tt1234567 ", "tmdb:0", "tmdb:tv:4",
            "tmdb:9999999999999", "tmdb:movie:1/suffix", "tmdb:+2", "tmdb:01")) {
            assertNull(TraktPersonal.title(MediaType.MOVIE, id))
        }
        assertNull(TraktPersonal.title(MediaType.CHANNEL, "tt1234567"))
        assertNull(TraktPersonal.title(MediaType.SERIES, "tmdb:movie:12"))
        assertNotNull(TraktPersonal.title(MediaType.SERIES, "tmdb:12"))
        assertNull(movie.rate(0))
        assertNull(movie.rate(11))
        for (n in 1..10) {
            val add = checkNotNull(movie.rate(n))
            assertEquals("/sync/ratings", add.path)
            val item = JSONObject(add.body!!).getJSONArray("movies").getJSONObject(0)
            assertEquals("tt1234567", item.getJSONObject("ids").getString("imdb"))
            assertEquals(n, item.getInt("rating"))
        }
        val remove = show.remove()
        assertEquals("/sync/ratings/remove", remove.path)
        val row = JSONObject(remove.body!!).getJSONArray("shows").getJSONObject(0)
        assertEquals(12, row.getJSONObject("ids").getInt("tmdb"))
        assertFalse(row.has("rating"))
    }

    @Test fun aFreshDialogReadsTheObservedScoreWithNoAutomaticOrRepeatedWrite() = runBlocking {
        val receipt = """{"added":{"movies":1},"not_found":{"movies":[]}}"""
        val response = """[{"type":"movie","movie":{"ids":{"imdb":"tt1234567"}},"rating":8}]"""
        val sent = mutableListOf<String>()
        val writeGate = TraktPersonal.Gate { true }
        val saved = checkNotNull(movie.rate(8))
        writeGate.run({
            sent.add("POST " + saved.path)
            saved.read(201, receipt)
        }) { assertSame(TraktPersonal.Saved, it) }
        writeGate.run({ fail("A completed write cannot be repeated"); TraktPersonal.Saved }) {}
        assertEquals(listOf("POST /sync/ratings"), sent)
        val reopened = checkNotNull(TraktPersonal.title(MediaType.MOVIE, "tt1234567"))
        val check = reopened.rating()
        assertNull(check.body)
        val readGate = TraktPersonal.Gate { true }
        for (score in listOf(8, 4)) {
            readGate.run({ current ->
                assertTrue(current())
                sent.add("GET " + check.path)
                check.read(200, response.replace(":8}", ":$score}"))
            }) { assertEquals(score, (it as TraktPersonal.Rating).score) }
        }
        assertEquals(listOf("POST /sync/ratings", "GET /sync/ratings", "GET /sync/ratings"), sent)
    }

    @Test fun ratingRequiresOneExactTitleAndIntegerScoreAndNeverInfersRemoval() {
        val findMovie = movie.rating()
        val findShow = show.rating()
        val film = """{"type":"movie","movie":{"ids":{"imdb":"tt1234567","tmdb":12}},"rating":10}"""
        val series = """{"type":"show","show":{"ids":{"tmdb":12,"imdb":"tt1234567"}},"rating":1}"""
        val episode = """{"type":"episode","show":{"ids":{"tmdb":12}},"episode":{"number":2},"rating":6}"""
        val mixed = "[$episode,$series,$film]"
        assertEquals(10, (findMovie.read(200, mixed) as TraktPersonal.Rating).score)
        assertEquals(1, (findShow.read(200, mixed) as TraktPersonal.Rating).score)
        assertSame(TraktPersonal.Unavailable, findShow.read(200, "[$episode,$film]"))
        assertSame(TraktPersonal.Unavailable, findShow.read(200, "[" + episode.replaceFirst("\"episode\"", "\"show\"") + "]"))
        assertSame(TraktPersonal.Unavailable, findMovie.read(403, mixed))
        assertSame(TraktPersonal.Unavailable, findMovie.read(200, " ".repeat(TraktPersonal.MAX_BYTES) + mixed))
        for (rows in listOf("[]", "[$film,$film]", "[$series]", "[{}]", "[$film] trailing",
            "[" + film.replace("tt1234567", "tt1234568") + "]") +
            listOf("null", "true", "\"8\"", "0", "11", "3.0", "4,\"rating\":5").map { "[" + film.replace(":10}", ":$it}") + "]" }) {
            assertSame(TraktPersonal.Unavailable, findMovie.read(200, rows))
        }
        assertTrue(runCatching { TraktPersonal.Request("/sync/ratings?user=other") { _, _ -> TraktPersonal.Saved } }.isFailure)
    }

    @Test fun ratingReadDoesNotPublishAfterViewerOrConsentLoss() = runBlocking {
        var admitted = true
        val gate = TraktPersonal.Gate { admitted }
        val read = show.rating()
        gate.run({ current ->
            admitted = false
            assertFalse(current())
            admitted = true
            read.read(200, """[{"type":"show","show":{"ids":{"tmdb":12}},"rating":4}]""")
        }) { fail("Retired ratings cannot return to the next viewer") }
        gate.run({ fail("A new dialog must establish permission"); TraktPersonal.Unavailable }) {}
    }

    @Test fun anHttpSuccessAloneCannotConfirmARatingOrItsRemoval() {
        val add = movie.rate(8)!!
        val remove = movie.remove()
        fun receipt(counts: String, missed: String = "[]") =
            """{"$counts":{"movies":1,"shows":0},"not_found":{"movies":$missed,"shows":[]}}"""
        assertSame(TraktPersonal.Saved, add.read(201, receipt("added")))
        assertSame(TraktPersonal.Saved, add.read(201, receipt("updated")))
        assertSame(TraktPersonal.Removed, remove.read(200, receipt("deleted")))
        for (bad in listOf("{}", """{"added":{"movies":1},"not_found":{}}""", receipt("deleted"), receipt("existing"), receipt("added","[{}]"),
            receipt("added").replace("\"movies\":1", "\"movies\":0"), receipt("added").replace(":1",":1.0"),
            receipt("added").replace(":1",":1,\"movies\":1"), receipt("added").replace(":0",":1"))) {
            assertSame(TraktPersonal.Unavailable, add.read(201, bad))
        }
        assertSame(TraktPersonal.Unavailable, remove.read(200, receipt("added")))
        assertSame(TraktPersonal.Unavailable, add.read(401, receipt("added")))
        assertSame(TraktPersonal.Unavailable, remove.read(404, ""))
    }

    @Test fun ownedListsUseNumericIdsAndDoNotPersistOrPrintPrivateNames() {
        val lists = TraktPersonal.lists()
        assertNull(lists.body)
        assertEquals("/users/me/lists", lists.path)
        val row = """{"ids":{"trakt":42,"slug":"../private"},"name":"Private example","privacy":"private"}"""
        val catalog = lists.read(200, "[$row]") as TraktPersonal.Lists
        val selected = catalog.entries.single()
        assertEquals("Private example", selected.name)
        assertFalse(java.util.Objects.toString(selected).contains("Private example"))
        assertFalse(catalog.toString().contains("Private example"))
        assertNull(selected.open(0))
        assertNull(selected.open(201))
        val open = selected.open(1)!!
        assertNull(open.body)
        assertEquals("/users/me/lists/42/items/movie,show?page=1&limit=50", open.path)
        val items = open.read(200, """[{"type":"movie","movie":{"title":"Film"}},{"type":"show","show":{"title":"Series"}}]""")
            as TraktPersonal.Titles
        assertEquals(listOf("Film","Series"), items.entries.map { it.name })
        assertTrue(items.entries[1].series)
        assertFalse(items.toString().contains("Film"))
        assertFalse(items.more)
        assertSame(TraktPersonal.Unavailable, open.read(401,"[]"))
        assertSame(TraktPersonal.Unavailable, open.read(200,"[{}]"))
        assertTrue((open.read(200,"[]") as TraktPersonal.Titles).entries.isEmpty())
        val item = """{"type":"movie","movie":{"title":"Example"}}"""
        fun page(size: Int) = List(size) { item }.joinToString(",", "[", "]")
        assertTrue((open.read(200, page(50)) as TraktPersonal.Titles).more)
        assertFalse((selected.open(200)!!.read(200, page(50)) as TraktPersonal.Titles).more)
        assertSame(TraktPersonal.Unavailable, open.read(200, page(51)))
        assertSame(TraktPersonal.Unavailable, open.read(403, page(1)))
        for (bad in listOf("{}", "[$row,$row]", "[{}]", "[$row] trailing", "[$row]".replace("42","-1"),
            "[$row]".replace("42","42.0"), "[$row]".replace("42","\"../../\""), " ".repeat(1_100_000))) {
            assertSame(TraktPersonal.Unavailable, lists.read(200, bad))
        }
    }

    @Test fun staleAuthorityCannotSubmitOrPublishAndSubmitIsSingleFlight() = runBlocking {
        var authorized = true
        val gate = TraktPersonal.Gate { authorized }
        var sent = 0
        var shown = 0
        val start = CompletableDeferred<Unit>()
        val finish = CompletableDeferred<Unit>()
        suspend fun submit() = gate.run(send = { current ->
            assertTrue(current())
            sent++
            start.complete(Unit)
            finish.await()
            TraktPersonal.Saved
        }, publish = { shown++ })
        assertEquals(0, sent)
        val pending = async { submit() }
        start.await()
        submit()
        authorized = false
        finish.complete(Unit)
        pending.await()
        submit()
        authorized = true
        submit()
        assertEquals(1, sent)
        assertEquals(0, shown)
        val closed = TraktPersonal.Gate { true }
        closed.retire()
        closed.run({ sent++; TraktPersonal.Saved }) { shown++ }
        assertEquals(1, sent)
        assertEquals(0, shown)
    }

    @Test fun lossWhileOpeningAPrivateListPreventsPublicationEvenIfOwnerReturns() = runBlocking {
        var current = true
        val gate = TraktPersonal.Gate { current }
        val privateList = TraktPersonal.PersonalList(7L, "Example", true)
        val catalog = TraktPersonal.Lists(listOf(privateList))
        val opened = TraktPersonal.Titles(listOf(TraktPersonal.Entry("Example", false)), false)
        val outcomes = mutableListOf<TraktPersonal.Result>()
        gate.run({ catalog }) { outcomes.add(it) }
        gate.run({ checkCurrent ->
            current = false
            assertFalse(checkCurrent())
            current = true
            opened
        }) { outcomes.add(it) }
        gate.run({ opened }) { outcomes.add(it) }
        assertEquals(listOf(catalog), outcomes)
        val failed = TraktPersonal.Gate { error("Storage unavailable") }
        failed.run({ fail("Should not start"); catalog }) { outcomes.add(it) }
        assertEquals(listOf(catalog), outcomes)
    }

    @Test fun failedRequestsCanBeRetriedOnlyByAnotherAction() = runBlocking {
        val gate = TraktPersonal.Gate { true }
        var sent = 0
        val outcomes = mutableListOf<TraktPersonal.Result>()
        gate.run({ sent++; throw IllegalStateException("no private error text") }) { outcomes.add(it) }
        assertEquals(listOf(TraktPersonal.Unavailable), outcomes)
        assertEquals(1, sent)
        gate.run({ sent++; TraktPersonal.Saved }) { outcomes.add(it) }
        gate.run({ sent++; TraktPersonal.Removed }) { outcomes.add(it) }
        assertEquals(listOf(TraktPersonal.Unavailable, TraktPersonal.Saved), outcomes)
        assertEquals(2, sent)
    }
}
