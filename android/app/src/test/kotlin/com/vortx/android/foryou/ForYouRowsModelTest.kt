package com.vortx.android.foryou

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException
import java.time.LocalDate

/** The same scenarios as Apple `app/Tests/ForYouRowsModelTests.swift`, against a recording TMDB fake. */
@OptIn(ExperimentalCoroutinesApi::class)
class ForYouRowsModelTest {
    private val calls = mutableListOf<String>()
    private var empty = false
    private var rows = ForYouRows()

    private fun model(scope: TestScope) = ForYouRowsModel(
        scope = scope,
        ruleTitles = { movie, tv ->
            calls += "rule:${movie ?: "-"}|${tv ?: "-"}"
            if (empty) emptyList() else (1..5).map { MetaItem(id = "tt${calls.size}$it", type = MediaType.MOVIE, name = "T$it") }
        },
        personTitles = { id ->
            calls += "person:$id"
            if (empty) emptyList() else (1..3).map { MetaItem(id = "tp$id$it", type = MediaType.MOVIE, name = "P$it") }
        },
        today = { LocalDate.of(2026, 10, 13) },
        onRows = { rows = it },
    )

    @Test fun `rows follow the plan, refilter without refetching and retry an empty fetch`() = runTest(StandardTestDispatcher()) {
        val model = model(this)
        val interests = ForYouInterests(genres = listOf("scifi"), people = listOf(ForYouPerson(7, "Someone")), decided = true)
        val pinned = SmartCollection.make("Weekend dramas", SmartCollectionRules(genres = listOf("drama"), hideWatched = true), home = true)
        val libraryOnly = SmartCollection.make("Library only", SmartCollectionRules(), home = false)

        model.refresh("A", interests, listOf(pinned, libraryOnly), emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(listOf("forYou.genre.scifi", "forYou.person.7"), rows.interest.map { it.plan.id })
        assertEquals(ForYouReason.INTERESTS, rows.interest[0].plan.reason)
        assertEquals(listOf("Weekend dramas"), rows.collections.map { it.collection.name })
        val fetched = calls.size
        assertEquals(3, fetched)

        val firstScifi = rows.interest[0].items[0].id
        val firstDrama = rows.collections[0].items[0].id
        model.refresh("A", interests, listOf(pinned, libraryOnly), setOf(firstScifi), setOf(MediaType.MOVIE to firstDrama), true)
        advanceUntilIdle()
        assertEquals(fetched, calls.size)
        assertFalse(rows.interest[0].items.any { it.id == firstScifi })
        assertFalse(rows.collections[0].items.any { it.id == firstDrama })

        model.refresh("A", interests, listOf(pinned.copy(name = "Renamed")), emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(fetched, calls.size)
        assertEquals(listOf("Renamed"), rows.collections.map { it.collection.name })

        model.refresh("A", interests, emptyList(), emptySet(), emptySet(), false)
        assertTrue(rows.interest.isEmpty() && rows.collections.isEmpty())

        empty = true
        model.refresh("B", interests, emptyList(), emptySet(), emptySet(), true)
        advanceUntilIdle()
        val afterEmpty = calls.size
        assertTrue(rows.interest.isEmpty())
        empty = false
        model.refresh("B", interests, emptyList(), emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(afterEmpty + 2, calls.size)
        assertEquals(2, rows.interest.size)
    }

    @Test fun `changing only the local watched rule reuses raw titles but changing the viewer retires them`() = runTest {
        val model = model(this)
        val pinned = SmartCollection.make("Pinned", SmartCollectionRules(), home = true)
        val hidden = pinned.copy(rules = pinned.rules.copy(hideWatched = true))
        model.refresh("A", null, listOf(pinned), emptySet(), emptySet(), true)
        advanceUntilIdle()
        val first = rows.collections.single().items
        model.refresh("A", null, listOf(hidden), emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(1, calls.size)
        assertEquals(first, rows.collections.single().items)
        model.refresh("B", null, listOf(hidden), emptySet(), emptySet(), true)
        assertTrue(rows.collections.isEmpty())
        advanceUntilIdle()
        assertEquals(2, calls.size)
        assertFalse(rows.collections.single().items == first)
    }

    @Test fun `owner handoff retires cached rows without republishing the retiring Home board`() = runTest {
        val model = model(this)
        val pinned = SmartCollection.make("Pinned", SmartCollectionRules(), true)
        model.refresh("A", null, listOf(pinned), emptySet(), emptySet(), true)
        advanceUntilIdle()
        val prior = rows
        model.clear(notify = false)
        assertEquals(prior, rows)
        model.refresh("A", null, listOf(pinned), emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(2, calls.size)
        assertFalse(rows == prior)
    }

    @Test fun `hidden pins wait for type-specific history while visible pins stay available`() = runTest {
        val movie = MetaItem("shared", MediaType.MOVIE, "Film")
        val series = MetaItem("shared", MediaType.SERIES, "Show")
        var requests = 0
        val model = ForYouRowsModel(this, ruleTitles = { _, _ -> requests++; listOf(movie, series) }, onRows = { rows = it })
        val hidden = SmartCollection.make("Hide watched", SmartCollectionRules(hideWatched = true), true)
        val visible = SmartCollection.make("All", SmartCollectionRules(), true)
        model.refresh("A", null, listOf(hidden, visible), emptySet(), null, true)
        advanceUntilIdle()
        assertEquals(listOf(visible), rows.collections.map { it.collection })
        model.updateWatched(setOf(MediaType.MOVIE to movie.id))
        assertEquals(listOf(series), rows.collections.first().items)
        assertEquals(listOf(movie, series), rows.collections.last().items)
        model.updateWatched(null)
        assertEquals(listOf(visible), rows.collections.map { it.collection })
        model.updateWatched(emptySet())
        assertEquals(listOf(movie, series), rows.collections.first().items)
        assertEquals(2, requests)
    }

    @Test fun `a failed interest search cannot stop other Home rows`() = runTest(StandardTestDispatcher()) {
        val model = ForYouRowsModel(this, ruleTitles = { _, _ -> throw IOException("offline") },
            personTitles = { listOf(MetaItem("tt1234567", MediaType.MOVIE, "Working")) },
            onRows = { rows = it })
        val interests = ForYouInterests(genres = listOf("scifi"), people = listOf(ForYouPerson(7, "Someone")), decided = true)
        model.refresh("A", interests, emptyList(), emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(listOf("tt1234567"), rows.interest.flatMap { it.items }.map { it.id })
    }

    @Test fun `collections retry only empty or failed raw rows and retain successful rows`() = runTest(StandardTestDispatcher()) {
        for (throws in listOf(false, true)) {
            var fetched = 0
            var published = ForYouRows()
            val first = SmartCollection.make("First", SmartCollectionRules(hideWatched = true), home = true)
            val retry = SmartCollection.make("Retry", SmartCollectionRules(), home = true)
            val last = SmartCollection.make("Last", SmartCollectionRules(), home = true)
            val collections = listOf(first, retry, last)
            val firstTitle = MetaItem("tt-first", MediaType.MOVIE, "First")
            val lastTitle = MetaItem("tt-last", MediaType.MOVIE, "Last")
            val recoveredTitle = MetaItem("tt-recovered", MediaType.MOVIE, "Recovered")
            val model = ForYouRowsModel(
                scope = this,
                ruleTitles = { _, _ ->
                    when (++fetched) {
                        1 -> listOf(firstTitle)
                        2 -> if (throws) throw IOException("temporary failure") else emptyList()
                        3 -> listOf(lastTitle)
                        4 -> listOf(recoveredTitle)
                        else -> error("A successful raw row was fetched again")
                    }
                },
                onRows = { published = it },
            )

            model.refresh("A", null, collections, emptySet(), emptySet(), true)
            advanceUntilIdle()
            assertEquals("No automatic retry, even when the row is empty", 3, fetched)
            assertEquals(listOf(first.id, last.id), published.collections.map { it.collection.id })

            model.refresh("A", null, collections, emptySet(), setOf(firstTitle.type to firstTitle.id), true)
            advanceUntilIdle()
            assertEquals("Only the missing raw row retries", 4, fetched)
            assertEquals(listOf(retry.id, last.id), published.collections.map { it.collection.id })
            assertEquals(recoveredTitle, published.collections.first().items.single())

            model.refresh("A", null, collections, emptySet(), emptySet(), true)
            advanceUntilIdle()
            assertEquals("A filtered-out success stays cached", 4, fetched)
            assertEquals(listOf(first.id, retry.id, last.id), published.collections.map { it.collection.id })
            assertEquals(firstTitle, published.collections.first().items.single())
        }
    }

    @Test fun `a canceled collection attempt stops and remains retryable on a later refresh`() = runTest(StandardTestDispatcher()) {
        var fetched = 0
        var published = ForYouRows()
        val collections = listOf(
            SmartCollection.make("First", SmartCollectionRules(), home = true),
            SmartCollection.make("Second", SmartCollectionRules(), home = true),
        )
        val model = ForYouRowsModel(
            scope = this,
            ruleTitles = { _, _ ->
                fetched++
                if (fetched == 1) throw CancellationException("request canceled")
                listOf(MetaItem("tt-$fetched", MediaType.MOVIE, "Recovered"))
            },
            onRows = { published = it },
        )

        model.refresh("A", null, collections, emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals("Cancellation does not continue fetching later rows", 1, fetched)
        assertTrue(published.collections.isEmpty())
        model.refresh("A", null, collections, emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(3, fetched)
        assertEquals(collections.map { it.id }, published.collections.map { it.collection.id })
    }

    @Test fun `late canceled collections cannot publish or invalidate a replacement request after clear and ABA`() = runTest(StandardTestDispatcher()) {
        val retiredResult = CompletableDeferred<List<MetaItem>>()
        val currentResult = CompletableDeferred<List<MetaItem>>()
        var fetched = 0
        var published = ForYouRows()
        val collection = SmartCollection.make("Pinned", SmartCollectionRules(), home = true)
        val currentTitle = MetaItem("tt-current", MediaType.MOVIE, "Current")
        val model = ForYouRowsModel(
            scope = this,
            ruleTitles = { _, _ ->
                when (++fetched) {
                    1 -> withContext(NonCancellable) { retiredResult.await() }
                    2 -> currentResult.await()
                    else -> error("The current request was incorrectly invalidated")
                }
            },
            onRows = { published = it },
        )

        model.refresh("A", null, listOf(collection), emptySet(), emptySet(), true)
        runCurrent()
        model.clear()
        model.refresh("B", null, listOf(collection), emptySet(), emptySet(), true)
        model.refresh("A", null, listOf(collection), emptySet(), emptySet(), true)
        runCurrent()
        assertEquals(2, fetched)

        retiredResult.complete(listOf(MetaItem("tt-retired", MediaType.MOVIE, "Retired")))
        runCurrent()
        assertTrue("The retired owner must remain invisible", published.collections.isEmpty())
        model.refresh("A", null, listOf(collection), emptySet(), emptySet(), true)
        runCurrent()
        assertEquals("A retired finally block must not reset the replacement key", 2, fetched)

        currentResult.complete(listOf(currentTitle))
        advanceUntilIdle()
        assertEquals(currentTitle, published.collections.single().items.single())
        model.refresh("A", null, listOf(collection), emptySet(), emptySet(), true)
        advanceUntilIdle()
        assertEquals(2, fetched)
    }
}
