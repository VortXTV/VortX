package com.vortx.android.ui.search

import com.vortx.android.engine.EngineState
import com.vortx.android.engine.VortxResourceAddon
import com.vortx.android.engine.VortxResourceGroup
import com.vortx.android.engine.VortxResourceProjection
import com.vortx.android.engine.VortxResourceRequest
import com.vortx.android.home.GroupPreview
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SearchHomeIndexTest {
    private val from = MetaItem("1", MediaType.SERIES, "FROM")
    private val movie = MetaItem("1", MediaType.MOVIE, "Frozen")
    private val spider = MetaItem("2", MediaType.MOVIE, "Spider-Man: Far From Home")

    @Test fun firstLetterMeansPrefixAndLongerQueriesFindInteriorTitles() {
        val index = SearchHomeIndex(listOf(
            Catalog("continue", "Watching", listOf(from)),
            Catalog("popular", "Popular", listOf(movie, from, spider)),
        ), null)
        assertEquals(listOf(from, movie), index.matches(" f ").titles)
        assertEquals(listOf(from), index.matches("Fro").watching)
        assertEquals(listOf(from, spider), index.matches("From").titles)
        assertEquals(listOf(spider), index.matches("far fr").titles)
        assertTrue(index.matches(" ").titles.isEmpty())
    }

    @Test fun bothRemoteEditionsSurviveAndReplaceOnlyTheirLocalTypedIdentity() {
        val local = SearchHomeIndex(listOf(Catalog("top", "Top", listOf(from, movie))), null).matches("fr")
        val variants = listOf(movie.copy(caption = "US"), movie.copy(caption = "Japan"))
        assertEquals(variants + from, local.merge(variants))
    }

    @Test fun restrictToSearchableHomeRowsAndRecheckEveryPageForVetoes() {
        val denied = EngineState.parseHomeCatalogs("""{"catalogs":[[{"content":{"type":"Ready","content":[
            {"type":"series","id":"1","name":"FROM"},
            {"type":"series","id":"1","name":"FROM","behaviorHints":{"hiddenFromSearch":true}}
        ]}}]]}""", mapOf("row-0" to GroupPreview(null, null))).single()
        assertEquals("FROM", denied.items.single().name)
        assertTrue(denied.items.single().searchDenied)
        val index = SearchHomeIndex(listOf(
            denied,
            Catalog("hidden", "Hidden", listOf(movie)),
            Catalog("live", "Live", listOf(movie), type = "channel"),
            Catalog("home", "Home", listOf(movie.copy(liveEvidence = true), movie.copy(serverTitleOnly = true),
                movie.copy(groupPreview = GroupPreview(null, null, sensitive = true)))),
        ), listOf("hidden"))
        assertTrue(index.matches("F").titles.isEmpty())
    }

    @Test fun deniedPagesAndItemsCannotReappearInSearchWhileAnotherPageLoads() {
        val addon = VortxResourceAddon("catalog", "https://catalog.example/manifest.json")
        fun page(body: String) = VortxResourceProjection.entry(
            VortxResourceGroup(addon.id, "ready", body, null),
            VortxResourceRequest(VortxResourceRequest.Resource.CATALOG, "movie", "top"), listOf(addon),
        )
        val pages = JSONArray()
            .put(page("""{"visible":false,"metas":[{"id":"a","type":"movie","name":"From"}]}"""))
            .put(page("""{"hiddenFromSearch":true,"metas":[{"id":"e","type":"movie","name":"From Above"}]}"""))
            .put(page("""{"metas":[
                {"id":"b","type":"movie","name":"From a distance","permissions":{"visible":false}},
                {"id":"c","type":"movie","name":"From Earth","behaviorHints":{"hiddenFromSearch":true}},
                {"id":"d","type":"movie","name":"From Here"}
            ]}"""))
            .put(JSONObject().put("content", JSONObject().put("type", "Loading")))
        val json = JSONObject().put("selected", JSONObject()).put("catalogs", JSONArray().put(pages)).toString()
        val home = EngineState.parseHomeCatalogs(json, mapOf((addon.transportUrl + "|movie|top") to GroupPreview(null, null)))
        assertEquals(listOf("a", "e", "b", "c", "d"), home.single().items.map { it.id })
        assertTrue(home.single().items[1].searchDenied)
        assertEquals(false, home.single().items[1].groupPreview?.sensitive)
        assertEquals(listOf("d"), SearchHomeIndex(home, null).matches("f").titles.map { it.id })
        val direct = EngineState.parseSearchCatalogs(json, emptyMap()).single()
        assertTrue(direct.pageLoading)
        assertEquals(listOf("d"), direct.items.map { it.id })
        val (flat, loading) = EngineState.parseSearchUpdate(json, 0)
        assertTrue(loading)
        assertEquals(listOf("d"), flat.map { it.id })
    }

    @Test fun exactMatchSurvivesTheLimitAndScriptsRetainTheirFirstCharacter() {
        val screen = List(50) { MetaItem("f$it", MediaType.SERIES, "From $it") } +
            listOf(from, movie, spider.copy(name = "天空"), spider.copy(id = "3", name = "Élite"))
        val index = SearchHomeIndex(listOf(Catalog("top", "Top", screen)), null)
        assertEquals(from, index.matches("From").titles.first())
        assertEquals(17, index.matches("F").titles.size)
        assertEquals("天空", index.matches("天").titles.single().name)
        assertEquals("Élite", index.matches("e").titles.single().name)
    }
}
