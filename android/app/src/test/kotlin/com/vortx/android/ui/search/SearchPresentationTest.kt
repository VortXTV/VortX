package com.vortx.android.ui.search

import com.vortx.android.R
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.UiState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SearchPresentationTest {
    @Test
    fun `mixed results form ordered nonempty movie series and other sections`() {
        val movie = item("movie", MediaType.MOVIE)
        val series = item("series", MediaType.SERIES)
        val channel = item("channel", MediaType.CHANNEL)
        val television = item("tv", MediaType.TV)

        val sections = searchResultSections(listOf(channel, movie, television, series))

        assertEquals(
            listOf(
                SearchResultSectionKind.MOVIES,
                SearchResultSectionKind.SERIES,
                SearchResultSectionKind.OTHER,
            ),
            sections.map { it.kind },
        )
        assertEquals(listOf(movie), sections[0].items)
        assertEquals(listOf(series), sections[1].items)
        assertEquals(listOf(channel, television), sections[2].items)
    }

    @Test
    fun `empty result groups are omitted`() {
        val series = item("series", MediaType.SERIES)

        assertEquals(
            listOf(SearchResultSection(SearchResultSectionKind.SERIES, listOf(series))),
            searchResultSections(listOf(series)),
        )
        assertEquals(emptyList<SearchResultSection>(), searchResultSections(emptyList()))
    }

    @Test
    fun `same id movie and series survive as separate typed results`() {
        val movie = item("shared", MediaType.MOVIE)
        val series = item("shared", MediaType.SERIES)

        val sections = searchResultSections(listOf(movie, series))

        assertEquals(
            listOf(SearchResultSectionKind.MOVIES, SearchResultSectionKind.SERIES),
            sections.map { it.kind },
        )
        assertEquals(listOf(movie), sections[0].items)
        assertEquals(listOf(series), sections[1].items)
        assertNotEquals(searchResultItemKey(movie), searchResultItemKey(series))
        assertNotEquals(
            searchResultItemKey(movie),
            searchResultSectionHeaderKey(SearchResultSectionKind.MOVIES),
        )
        assertEquals(R.string.search_section_movies, SearchResultSectionKind.MOVIES.titleResourceId)
        assertEquals(R.string.search_section_series, SearchResultSectionKind.SERIES.titleResourceId)
    }

    @Test
    fun `no matches copy requires an eligible settled empty result`() {
        val empty = emptyList<MetaItem>()

        assertEquals(
            SearchEmptyMessage.IDLE_GUIDANCE,
            searchEmptyMessage(" x ", UiState.Success(empty)),
        )
        assertNull(searchEmptyMessage("xy", UiState.Loading))
        assertNull(searchEmptyMessage("xy", UiState.Error("offline")))
        assertEquals(SearchEmptyMessage.NO_MATCHES, searchEmptyMessage(" xy ", UiState.Success(empty)))
        assertNull(searchEmptyMessage("xy", UiState.Success(listOf(item("movie", MediaType.MOVIE)))))
        assertEquals(R.string.search_idle_guidance, SearchEmptyMessage.IDLE_GUIDANCE.textResourceId)
        assertEquals(R.string.search_no_matches, SearchEmptyMessage.NO_MATCHES.textResourceId)
    }

    @Test
    fun exactSeriesPrecedesPartialMovieHitsWithoutLosingProviderEditions() {
        val items = listOf(MetaItem("1", MediaType.MOVIE, "Far From Home"),
            MetaItem("2", MediaType.SERIES, "From the Earth"), MetaItem("3", MediaType.SERIES, "FROM"),
            MetaItem("4", MediaType.SERIES, "From"))
        val sections = searchResultSections(items).exactTitleFirst(" from ")
        assertEquals(listOf("3", "4", "2", "1"), sections.flatMap { it.items }.map { it.id })
        assertEquals(items, searchResultSections(items).exactTitleFirst("fr").flatMap { it.items })
    }

    @Test fun seriesLeadsItsAdaptationsWithoutMovingSpecificFilmsOrDroppingEditions() {
        val show = "Demon Slayer: Kimetsu no Yaiba"
        val castle = "$show Infinity Castle"
        val train = "$show - The Movie: Mugen Train"
        val movie = SearchResultSectionKind.MOVIES
        val series = SearchResultSectionKind.SERIES
        fun first(query: String, films: List<String> = listOf(castle, train),
                  shows: List<String> = listOf(show, "Demon Slayer: Pillar Training")): SearchResultSectionKind? {
            val items = films.mapIndexed { i, name -> MetaItem("m$i", MediaType.MOVIE, name) } +
                shows.mapIndexed { i, name -> MetaItem("s$i", MediaType.SERIES, name) }
            val sorted = searchResultSections(items).exactTitleFirst(query)
            assertEquals(items.map { it.id }.sorted(), sorted.flatMap { it.items }.map { it.id }.sorted())
            return sorted.firstOrNull()?.kind
        }
        for (query in listOf("demon slayer", "demon sl", "kimetsu no yaiba", "demon slayer anime",
            "demon slayer series", "DéMON ＳＬＡＹＥＲ")) assertEquals(query, series, first(query))
        for (query in listOf("demon slayer mugen train", train.lowercase(), castle, " ", "anime", "series"))
            assertEquals(query, movie, first(query))
        assertEquals(series, first("demon slayer", List(16) { "$show Film $it" }))
        assertEquals(series, first("demon", shows = listOf("One", "Two", show)))
        assertEquals(movie, first("demon", shows = listOf("One", "Two", "Three", show)))
        assertEquals(movie, first("spider", listOf("Spider-Man: No Way Home", "Spider Man"), listOf("Spider-Man")))
        assertEquals(movie, first("avengers", listOf("Avengers: Endgame"), listOf("Avengers Assemble")))
        assertEquals(movie, first("dune", listOf("Dune: Part Two", "Dune"), listOf("Dune")))
        assertEquals(movie, first("a series", listOf("A Series"), listOf("Show")))
        assertEquals(movie, first("knigh", listOf("Knights at Sea"), listOf("Knight")))
        assertEquals(series, first("show anime", listOf("Film"), listOf("Show")))
        assertEquals(movie, first("show anime", listOf("Film"), emptyList()))
    }

    private fun item(id: String, type: MediaType) = MetaItem(id = id, type = type, name = id)
}
