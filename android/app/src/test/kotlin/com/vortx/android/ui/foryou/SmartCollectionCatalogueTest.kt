package com.vortx.android.ui.foryou

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.ContinueWatchingSnapshot
import com.vortx.android.foryou.ForYouQuery
import com.vortx.android.foryou.ForYouTmdb
import com.vortx.android.foryou.ForYouTmdb.Discovery
import com.vortx.android.foryou.SmartCollection
import com.vortx.android.foryou.SmartCollectionRules
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.time.LocalDate
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SmartCollectionCatalogueTest {
    private val day = LocalDate.of(2026, 10, 13)
    private val owner = ContinueWatchingOwner("viewer", "slot", "account", true, 1)
    private val movie = MetaItem("tt1", MediaType.MOVIE, "Movie")
    private val series = MetaItem("tt2", MediaType.SERIES, "Show")
    private val fixture = listOf(movie, series)
    private val rules = SmartCollectionRules(genres = listOf("drama"), yearFrom = 2020, minRating = 7.0)
    private var current = true

    @Test fun previewAndSavedRulesShareTheActualQueryAndOneOrderedPool() = runTest {
        val calls = mutableListOf<Pair<String?, String?>>()
        val model = SmartCollectionCatalogue(day, { current }, { movie, shows -> calls += movie to shows; Discovery(fixture) })
        val saved = SmartCollection.make("Drama", rules, false)
        assertEquals(SmartResult.UNREQUESTED, model.row(rules).status)
        assertTrue(calls.isEmpty())
        model.load(rules)
        val preview = model.row(rules)
        assertEquals(fixture, preview.items)
        model.load(saved.rules)
        assertEquals(preview, model.row(saved.rules))
        assertEquals(SmartResult.UNREQUESTED, model.row(rules.copy(sort = SmartCollectionRules.Sort.RATING)).status)
        assertEquals(SmartResult.INVALID, model.row(rules.copy(yearTo = 2019)).status)
        model.load(rules.copy(yearTo = 2019))
        val query = ForYouQuery.collectionSource(rules, day)
        assertEquals(listOf(query.movie to query.tv), calls)
    }

    @Test fun savedLookupKeepsItsEffectKeyAcrossARenameAndUnrelatedEditsWhilePending() = runTest {
        val first = SmartCollection.make("Drama", rules, false)
        val other = SmartCollection.make("Other", rules.copy(yearFrom = 1980), false)
        val response = CompletableDeferred<List<MetaItem>>()
        var calls = 0
        val model = SmartCollectionCatalogue(day, { true }) { _, _ -> calls++; Discovery(response.await()) }
        val initial = model.savedQueries(listOf(first, other))
        val key = model.query(first.rules)
        val pending = launch(start = CoroutineStart.UNDISPATCHED) { model.load(initial.getValue(key).rules) }
        val renamed = first.copy(name = "Renamed", home = true, rules = rules.copy(hideWatched = true))
        val next = model.savedQueries(listOf(other.copy(rules = rules.copy(yearFrom = 1990)), renamed))
        assertEquals(renamed, next[key])
        assertEquals(setOf(key), initial.keys.intersect(next.keys))
        assertEquals(1, model.savedQueries(listOf(first, renamed)).size)
        response.complete(fixture)
        pending.join()
        model.load(renamed.rules)
        assertEquals(1, calls)
        assertEquals(fixture, model.row(rules).items)
    }

    @Test fun knownLoadFailureIsDistinctFromAnEmptyResultAndDoesNotAutoRetry() = runTest {
        var calls = 0
        val model = SmartCollectionCatalogue(day, { current }) { _, _ ->
            if (++calls == 1) throw java.io.IOException("no response")
            Discovery(emptyList())
        }
        model.load(rules)
        assertEquals("FAILED", model.row(rules).status.name)
        model.load(rules)
        assertEquals(1, calls)
        model.load(rules, retryFailed = true)
        assertEquals(2, calls)
        assertEquals(SmartResult.READY, model.row(rules).status)
        assertTrue(model.row(rules).items.isEmpty())
    }

    private fun discover(read: suspend (String) -> JSONObject) =
        SmartCollectionCatalogue(day, { current }) { movies, shows ->
            ForYouTmdb.ruleTitles(movies, shows, read = read)
        }

    private val discoverPage = """{"results":[{"id":2,"title":"Film","poster_path":"/film.jpg"}]}"""
    private val emptyPage = """{"results":[]}"""

    @Test fun discoverFailureAndMalformedResponsesAllowManualRetryInsteadOfClaimingNoMatches() = runTest {
        for (bad in listOf(null, "{}", """{"results":"bad"}""", """{"results":[{}]}""")) {
            var retry = false
            var reads = 0
            val model = discover { path ->
                reads++
                if (retry || path.startsWith("/discover/tv?")) JSONObject(emptyPage)
                else JSONObject(bad ?: throw java.io.IOException("offline"))
            }
            model.load(rules)
            assertEquals(bad, SmartResult.FAILED, model.row(rules).status)
            val afterFailure = reads
            retry = true
            model.load(rules)
            assertEquals(afterFailure, reads)
            model.load(rules, retryFailed = true)
            assertEquals(SmartResult.READY, model.row(rules).status)
            assertTrue(model.row(rules).items.isEmpty())
        }
    }

    @Test fun failedIdResolutionCannotCertifyAnEmptyPreviewButAnExplicitlyMissingIdCan() = runTest {
        for (reply in listOf(null, "{}", """{"imdb_id":"ttoops"}""", """{"imdb_id":null}""")) {
            val model = discover { path ->
                when {
                    path.startsWith("/discover/tv?") -> JSONObject(emptyPage)
                    path.startsWith("/discover/movie?") -> JSONObject(discoverPage)
                    path == "/movie/2/external_ids" -> JSONObject(reply ?: throw java.io.IOException("offline"))
                    else -> error("Unexpected discovery path")
                }
            }
            model.load(rules)
            val expected = if (reply == """{"imdb_id":null}""") SmartResult.READY else SmartResult.FAILED
            assertEquals(reply, expected, model.row(rules).status)
            assertTrue(model.row(rules).items.isEmpty())
        }
    }

    @Test fun workingMatchesSurviveAnUnavailablePageOrSiblingLookup() = runTest {
        val model = discover { path ->
            when {
                path.startsWith("/discover/movie?") -> JSONObject("""{"results":[
                    {"id":1,"title":"One","poster_path":"/one.jpg"},
                    {"id":2,"title":"Two","poster_path":"/two.jpg"}
                ]}""")
                path == "/movie/2/external_ids" -> JSONObject("""{"imdb_id":"tt1234567"}""")
                else -> throw java.io.IOException("unavailable")
            }
        }
        model.load(rules)
        assertEquals(listOf("tt1234567"), model.row(rules).items.map { it.id })
    }

    @Test fun incompleteDiscoveryIsRetryableWhenTheOnlyMatchIsHiddenByHistory() = runTest {
        var retry = false
        val reads = java.util.concurrent.atomic.AtomicInteger()
        val model = discover { path ->
            reads.incrementAndGet()
            when {
                path.startsWith("/discover/movie?") -> JSONObject(discoverPage)
                path.startsWith("/discover/tv?") -> if (retry) JSONObject(emptyPage) else throw java.io.IOException("offline")
                else -> JSONObject("""{"imdb_id":"tt1234567"}""")
            }
        }
        val hidden = rules.copy(hideWatched = true)
        model.load(rules)
        val match = model.row(rules).items.single()
        model.history(owner, ContinueWatchingSnapshot(owner, listOf(match.copy(watched = true))))
        val initial = reads.get()
        assertEquals(SmartResult.FAILED, model.row(hidden).status)
        assertEquals(listOf(match), model.row(rules).items)
        model.load(hidden)
        model.load(rules, retryFailed = true)
        assertEquals(initial, reads.get())
        retry = true
        model.load(hidden, retryFailed = true)
        assertTrue(reads.get() > initial)
        assertEquals(SmartResult.READY, model.row(hidden).status)
        assertTrue(model.row(hidden).items.isEmpty())
        assertEquals(listOf(match), model.row(rules).items)
    }

    @Test fun postAdmissionFilteringCannotTurnAnIncompleteIdLookupIntoACertifiedEmptyRow() = runTest {
        val model = SmartCollectionCatalogue(day, { current }) { movies, shows ->
            val result = ForYouTmdb.ruleTitles(movies, shows) { path ->
                when {
                    path.startsWith("/discover/tv?") -> JSONObject(emptyPage)
                    path.startsWith("/discover/movie?") -> JSONObject("""{"results":[
                        {"id":1,"title":"One","poster_path":"/one.jpg"},
                        {"id":2,"title":"Two","poster_path":"/two.jpg"}
                    ]}""")
                    path == "/movie/2/external_ids" -> JSONObject("""{"imdb_id":"tt1234567"}""")
                    else -> throw java.io.IOException("unavailable")
                }
            }
            result.copy(items = result.items.filterNot { it.id == "tt1234567" })
        }
        model.load(rules)
        assertEquals(SmartResult.FAILED, model.row(rules).status)
    }

    @Test fun cancelledDiscoveryDoesNotCacheAnEmptyOrFailedCollection() = runTest {
        var cancelled = true
        val model = discover { path ->
            if (cancelled) throw CancellationException("retired")
            when {
                path.startsWith("/discover/tv?") -> JSONObject(emptyPage)
                path.startsWith("/discover/movie?") -> JSONObject(discoverPage)
                else -> JSONObject("""{"imdb_id":"tt1234567"}""")
            }
        }
        try { model.load(rules); fail("cancellation must reach the caller") }
        catch (_: CancellationException) { }
        assertEquals(SmartResult.UNREQUESTED, model.row(rules).status)
        cancelled = false
        model.load(rules)
        assertEquals(listOf("tt1234567"), model.row(rules).items.map { it.id })
    }

    @Test fun watchedUpdatesUseTheActiveHistoryWithoutASecondCatalogueRequest() = runTest {
        var calls = 0
        val model = SmartCollectionCatalogue(day, { current }, { _, _ -> calls++; Discovery(fixture) })
        model.load(rules)
        val hidden = rules.copy(hideWatched = true)
        model.load(hidden)
        assertEquals(SmartResult.HISTORY_UNAVAILABLE, model.row(hidden).status)
        val history = ContinueWatchingSnapshot(owner, listOf(movie.copy(watched = true), series.copy(progress = 0.4f)))
        model.history(owner, history)
        assertEquals(listOf(series), model.row(hidden).items)
        assertEquals(fixture, model.row(rules).items)
        model.history(owner, history.copy(items = listOf(movie.copy(type = MediaType.SERIES, watched = true))))
        assertEquals(fixture, model.row(hidden).items)
        model.history(owner, history.copy(owner = owner.copy(revision = 2)))
        assertEquals(SmartResult.HISTORY_UNAVAILABLE, model.row(hidden).status)
        model.history(owner, history.copy(owner = owner.copy(profileId = "other")))
        assertTrue(model.row(hidden).items.isEmpty())
        model.history(owner, null)
        assertTrue(model.row(hidden).items.isEmpty())
        assertEquals(1, calls)
    }

    @Test fun replacingTheViewerCannotReuseAPreviousFlowValueForTheSameQuery() = runTest {
        val a = SmartCollectionCatalogue(day, { true }) { _, _ -> Discovery(fixture) }
        val b = SmartCollectionCatalogue(day, { true }) { _, _ -> Discovery(listOf(movie)) }
        a.load(rules)
        a.history(owner, ContinueWatchingSnapshot(owner, listOf(movie.copy(watched = true))))
        val previous = a.data.value
        val hidden = rules.copy(hideWatched = true)
        assertEquals(listOf(series), a.row(hidden, previous).items)
        assertTrue(b.row(hidden, previous).items.isEmpty())
        b.load(rules)
        assertTrue(b.row(rules, previous).items.isEmpty())
        assertEquals(listOf(movie), b.row(rules).items)
        assertEquals(SmartResult.HISTORY_UNAVAILABLE, b.row(hidden).status)
    }

    @Test fun retiredProfileAndChangedRuleCannotPublishALatePreview() = runTest {
        val response = CompletableDeferred<List<MetaItem>>()
        val model = SmartCollectionCatalogue(day, { current }, { _, _ -> Discovery(response.await()) })
        val preview = launch(start = CoroutineStart.UNDISPATCHED) { model.load(rules) }
        assertEquals(SmartResult.LOADING, model.row(rules).status)
        assertEquals(SmartResult.UNREQUESTED, model.row(rules.copy(genres = listOf("comedy"))).status)
        current = false
        response.complete(fixture)
        preview.join()
        assertTrue(model.row(rules).items.isEmpty())
        assertTrue(model.data.value.rows.isEmpty())
    }

    @Test fun overlappingRequestsCoalesceAndAQueuedRetiredEditorCannotIssue() = runTest {
        val response = CompletableDeferred<List<MetaItem>>()
        var calls = 0
        val model = SmartCollectionCatalogue(day, { current }, { _, _ -> calls++; Discovery(response.await()) })
        val pending = launch(start = CoroutineStart.UNDISPATCHED) { model.load(rules) }
        val saved = launch(start = CoroutineStart.UNDISPATCHED) { model.load(rules.copy(hideWatched = true)) }
        var open = true
        val stale = launch(start = CoroutineStart.UNDISPATCHED) { model.load(rules.copy(yearFrom = 2010)) { open } }
        open = false
        response.complete(fixture)
        pending.join(); saved.join(); stale.join()
        assertEquals(1, calls)
        assertEquals(fixture, model.row(rules).items)
        assertTrue(model.row(rules.copy(yearFrom = 2010)).items.isEmpty())
    }
}
