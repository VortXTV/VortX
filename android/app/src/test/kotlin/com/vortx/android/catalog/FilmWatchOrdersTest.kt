package com.vortx.android.catalog

import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class FilmWatchOrdersTest {
    private val raw = File("../../webapp/src/lib/filmOrders.json").readText()
    private val index = FilmWatchOrders(raw)

    @Test fun matchesEveryAliasInBothOrders() {
        val guides = JSONArray(raw)
        val count = AtomicInteger()
        repeat(guides.length()) { group ->
            val films = guides.getJSONObject(group).getJSONArray("films")
            repeat(films.length()) { i ->
                count.incrementAndGet()
                val film = films.getJSONObject(i)
                val imdb = film.getString("imdb")
                val tmdb = film.getInt("tmdb")
                listOf(imdb, "tmdb:$tmdb", "tmdb:movie:$tmdb").forEach { key ->
                    val match = requireNotNull(index.match(listOf(key)))
                    assertEquals(imdb, match.current.imdb)
                    assertEquals(imdb, match.films(release = true)[i].imdb)
                    assertEquals(imdb, match.films(release = false)[film.getInt("story") - 1].imdb)
                }
            }
        }
        assertTrue(count.get() > 100)
    }

    @Test fun onlyMovieCompletionsForThisAdmittedGuideAreExposed() {
        val aliases = mapOf("tt0371746" to 1, "tmdb:1726" to 3, "tmdb:movie:1771" to 1,
            "tt2911666" to 4, "tt0000000" to 1, "tt0800080" to 0)
        val match = requireNotNull(index.completed("tt0371746") { aliases[it] ?: 0 })
        assertEquals(setOf("tt0371746", "tt0458339"), match.completed)
        assertTrue(index.completed("tt0371746") { if (it == "tmdb:1726") 1 else 0 }!!.completed.isEmpty())
        assertNull(match.forRoute("tmdb:1771"))
        assertNull(match.forRoute("tt0000000"))
        assertEquals(match, match.forRoute("tmdb:movie:1726"))
        assertEquals(match, match.forRoute("local:opaque"))
        assertTrue(requireNotNull(index.match(listOf("tt0371746"))).completed.isEmpty())
        assertNull(index.completed("tt0000000") { error("no history scan on unknown movie") })
    }

    @Test fun identityAndProgress() {
        val iron = requireNotNull(index.match(listOf("tt0371746", "tmdb:movie:1726")))
        assertEquals("tt0458339", iron.films(release = false).first().imdb)
        assertEquals(2, iron.watched(setOf("tt0371746", "tmdb:1726", "tmdb:movie:1771", "tmdb:tv:1724")))
        assertNull(index.match(listOf("tt0371746", "tmdb:1771")))
        assertNull(index.match(listOf("tt0000000", "tmdb:1726")))
        assertNull(index.match(listOf("tmdb:tv:1726", "tmdb:01726", "tt0371746:1:2")))
        assertTrue(runCatching { FilmWatchOrders(raw.replace("tt0458339", "tt0371746")) }.isFailure)
    }
}
