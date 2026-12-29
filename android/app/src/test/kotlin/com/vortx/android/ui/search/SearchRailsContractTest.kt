package com.vortx.android.ui.search

import java.io.File
import org.junit.Assert.*
import org.junit.Test

/** The bounded JVM gate verifies the shared layout composition; device focus remains a UI gate. */
class SearchRailsContractTest {
    @Test fun `touch and merged search use shared horizontal home rails`() {
        val touch = source("screens/OtherScreens.kt").substringAfter("fun SearchScreen(").substringBefore("internal fun SearchField(")
        val merged = source("screens/MergedDiscoverSearchScreen.kt")
        val rails = source("screens/SearchResultRails.kt")
        assertTrue(touch.contains("SearchResultRails(")); assertFalse(touch.contains("PosterGrid("))
        assertTrue(merged.contains("SearchResultRails(")); assertFalse(merged.contains("PosterGrid("))
        assertTrue(merged.contains("searchViewModel.suggestions.collectAsStateWithLifecycle()"))
        assertTrue(touch.contains("onPick = controls::pick"))
        assertTrue(touch.contains("SearchSuggestionsRow(suggestions, controls::pick)"))
        assertEquals(2, Regex("SearchSuggestionsRow\\(suggestions, controls::pick\\)").findAll(merged).count())
        assertEquals(2, Regex("SearchSuggestionsRow\\(").findAll(merged).count())
        assertTrue(touch.contains("items = searchState.items,"))
        assertTrue(merged.contains("items = searchState.items,"))
        assertTrue(merged.contains("searchState.items.isNotEmpty() || isSearchQueryEligible(query)"))
        assertTrue(rails.indexOf("else SearchPosterResultRail(") < rails.indexOf("if (people.isNotEmpty())"))
        assertTrue(rails.contains("PosterRail(")); assertTrue(rails.contains("SearchCollectionsRail("))
        val poster = source("components/Poster.kt").substringAfter("fun PosterRail(").substringBefore("fun LoadingRail(")
        assertTrue(poster.contains("LazyRow("))
        assertTrue(rails.contains("searchResultSections(items)"))
        assertTrue(rails.contains("isLoading")); assertTrue(rails.contains("statusMessage"))
        assertTrue(touch.contains("errorMessage = (state as? UiState.Error)?.message"))
        assertTrue(merged.contains("errorMessage = (searchState.content as? UiState.Error)?.message"))
        assertTrue(rails.indexOf("if (collections != null && browse?.target != null)") < rails.indexOf("if (errorMessage != null)"))
    }

    @Test fun `TV retains quick actions query input and focusable cards in horizontal groups`() {
        val screen = source("tv/TvSearchScreen.kt")
        val rails = source("tv/TvSearchResultRails.kt")
        assertTrue(screen.contains("items = searchState.items,"))
        assertTrue(rails.indexOf("else TvSearchPosterResultRail(") < rails.indexOf("if (people.isNotEmpty())"))
        assertTrue(screen.contains("TvSearchQuickActions("))
        assertTrue(screen.contains("onValueChange = controls::type"))
        assertTrue(screen.contains("imeAction = ImeAction.Search"))
        assertTrue(screen.contains("onSearch = { controls.submit() }"))
        assertEquals(2, Regex("controls\\.pick\\(chip.value\\)").findAll(screen).count())
        assertTrue(screen.contains("TvSearchResultRails(")); assertFalse(screen.contains("TvCinemaGrid("))
        assertTrue(rails.contains("LazyRow(")); assertTrue(rails.contains("Modifier.focusGroup()"))
        assertTrue(rails.contains("TvPosterCard(")); assertTrue(rails.contains("PosterCardMenu.CATALOG"))
        assertTrue(rails.contains("TvSearchCollectionsRail("))
        assertTrue(screen.contains("errorMessage = (state as? UiState.Error)?.message"))
    }
    @Test fun visibleSearchOwnsTheSameLocalEditorAndGuardedCorrectionOnBothLayouts() {
        for (file in listOf("screens/SearchResultRails.kt", "tv/TvSearchResultRails.kt")) {
            val rails = source(file)
            assertTrue(rails.contains("searchResultSections(items).exactTitleFirst(query)"))
            assertTrue(rails.contains("rememberSearchTitleRefinement("))
            assertTrue(rails.contains("SearchRefinementBar("))
            assertTrue(rails.contains("RefinedTitleRail("))
            assertTrue(rails.contains("refinement.activate("))
            assertTrue(rails.contains("controls.acceptsTitle("))
            assertTrue(rails.contains("controls.acceptsPeople()"))
            assertTrue(rails.contains("rememberPeopleResults(query)"))
            assertTrue(rails.contains("items(pageActions)"))
        }
        for (file in listOf("screens/OtherScreens.kt", "screens/MergedDiscoverSearchScreen.kt", "tv/TvSearchScreen.kt")) {
            assertTrue(source(file).substringAfter("SearchResultRails(").contains("controls = controls,"))
        }
        val lookup = source("screens/SearchResultRails.kt").substringAfter("fun rememberPeopleResults(")
        assertFalse("People already wait on the debounced search admission", lookup.contains("delay("))
        val editor = source("search/SearchRefinementBar.kt")
        assertTrue(editor.contains("remember(query, controls.viewerGeneration)"))
        assertTrue(editor.contains("TvFilterChip("))
        assertTrue(editor.contains("FocusRequester()"))
        assertFalse(editor.contains("rememberSaveable"))
        assertFalse(editor.contains("searchPeople("))
        assertFalse(editor.contains("onQueryChange"))
        assertFalse(editor.contains("submitQuery("))
        assertTrue(editor.contains("rememberRecommendations()"))
        val local = editor.substringAfter("fun RefinedTitleRail(")
        assertFalse(local.contains("PosterRail("))
        assertFalse(local.contains("PosterCard("))
        assertFalse(local.contains("LocalizedMetadataStore"))
        assertFalse(local.contains("AsyncImage("))
    }

    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/ui/$path").readText()
}
