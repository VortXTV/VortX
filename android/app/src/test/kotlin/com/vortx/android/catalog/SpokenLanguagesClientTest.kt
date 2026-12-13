package com.vortx.android.catalog

import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * TMDB's spoken languages for a title, the second witness the title language chips ask before dropping a
 * release name's audio claim (Apple `TMDBClient.spokenLanguages`). Fixture replies only. No answer must read as
 * no answer (null), never as "speaks nothing", which would contradict every claim.
 */
class SpokenLanguagesClientTest {
    private fun fixture(name: String) = JSONObject(
        requireNotNull(javaClass.getResource("/language-index/$name")) { "missing fixture $name" }.readText(),
    )

    @Test fun `spoken languages plus the original language, without TMDB's no language code`() {
        val first = SpokenLanguagesClient.firstResult(fixture("tmdb-find-movie.json"), isSeries = false)
        assertEquals(496243, first?.optInt("id"))
        assertEquals(
            setOf("ko", "en"),
            SpokenLanguagesClient.spokenLanguages(requireNotNull(first), fixture("tmdb-details-spoken.json")),
        )
    }

    @Test fun `a series is looked up among TV results`() {
        val first = SpokenLanguagesClient.firstResult(fixture("tmdb-find-series.json"), isSeries = true)
        assertEquals(93405, first?.optInt("id"))
        assertEquals("/tv/93405", SpokenLanguagesClient.detailsPath(isSeries = true, tmdbId = 93405))
        assertEquals("/movie/496243", SpokenLanguagesClient.detailsPath(isSeries = false, tmdbId = 496243))
    }

    @Test fun `no spoken language list is no answer`() {
        val first = requireNotNull(SpokenLanguagesClient.firstResult(fixture("tmdb-find-movie.json"), isSeries = false))
        assertNull(SpokenLanguagesClient.spokenLanguages(first, fixture("tmdb-details-no-spoken.json")))
    }

    @Test fun `an empty list falls back to the original language, and to no answer without one`() {
        val first = requireNotNull(SpokenLanguagesClient.firstResult(fixture("tmdb-find-movie.json"), isSeries = false))
        assertEquals(setOf("ko"), SpokenLanguagesClient.spokenLanguages(first, fixture("tmdb-details-empty-spoken.json")))
        assertNull(SpokenLanguagesClient.spokenLanguages(JSONObject("""{"id":1}"""), fixture("tmdb-details-empty-spoken.json")))
    }

    /** A TMDB edge that answers from fixtures and records every path it is asked for. */
    private class FixtureEdge(private val replies: Map<String, String>) {
        val asked = mutableListOf<String>()

        suspend fun read(path: String, maxBodyBytes: Int): JSONObject? {
            asked += path
            check(maxBodyBytes > 0) { "every read is bounded" }
            return replies[path]?.let { name ->
                JSONObject(requireNotNull(javaClass.getResource("/language-index/$name")).readText())
            }
        }
    }

    @Test fun `a series goes from its IMDb id to its TV match to that show's details`() = runTest {
        val edge = FixtureEdge(
            mapOf(
                "/find/tt0000001?external_source=imdb_id" to "tmdb-find-series.json",
                "/tv/93405" to "tmdb-details-spoken.json",
            ),
        )
        val spoken = SpokenLanguagesClient.spokenLanguages(" TT0000001 ", isSeries = true, read = edge::read)

        assertEquals(listOf("/find/tt0000001?external_source=imdb_id", "/tv/93405"), edge.asked)
        assertEquals(setOf("ko", "en"), spoken)
    }

    @Test fun `a film goes from its IMDb id to its movie match to that film's details`() = runTest {
        val edge = FixtureEdge(
            mapOf(
                "/find/tt0000002?external_source=imdb_id" to "tmdb-find-movie.json",
                "/movie/496243" to "tmdb-details-spoken.json",
            ),
        )
        val spoken = SpokenLanguagesClient.spokenLanguages("tt0000002", isSeries = false, read = edge::read)

        assertEquals(listOf("/find/tt0000002?external_source=imdb_id", "/movie/496243"), edge.asked)
        assertEquals(setOf("ko", "en"), spoken)
    }

    @Test fun `without an IMDb id or a reply nothing more is asked`() = runTest {
        val edge = FixtureEdge(emptyMap())
        assertNull(SpokenLanguagesClient.spokenLanguages("tmdb:movie:550", isSeries = false, read = edge::read))
        assertNull(SpokenLanguagesClient.spokenLanguages(null, isSeries = false, read = edge::read))
        assertEquals("no id, no request", emptyList<String>(), edge.asked)

        assertNull(SpokenLanguagesClient.spokenLanguages("tt0000003", isSeries = false, read = edge::read))
        assertEquals("no find reply, no details request", listOf("/find/tt0000003?external_source=imdb_id"), edge.asked)
    }

    @Test fun `no match is no answer`() {
        assertNull(SpokenLanguagesClient.firstResult(JSONObject("""{"movie_results":[]}"""), isSeries = false))
        assertNull(SpokenLanguagesClient.firstResult(fixture("tmdb-find-movie.json"), isSeries = true))
    }
}
