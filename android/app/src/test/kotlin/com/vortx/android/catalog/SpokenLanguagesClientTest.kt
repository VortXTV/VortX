package com.vortx.android.catalog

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

    @Test fun `no match is no answer`() {
        assertNull(SpokenLanguagesClient.firstResult(JSONObject("""{"movie_results":[]}"""), isSeries = false))
        assertNull(SpokenLanguagesClient.firstResult(fixture("tmdb-find-movie.json"), isSeries = true))
    }
}
