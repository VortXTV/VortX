package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.home.HomeLayout
import org.junit.Assert.*
import org.junit.Test

class BingeCatRequestTest {
    private val manifest = """{"id":"fixture","name":"BingeCat","catalogs":[
        {"type":"series","id":"find","extraRequired":["search"]},
        {"type":"movie","id":"films","extra":[{"name":"search"},{"name":"skip"}]},
        {"type":"movie","id":"browse"},
        {"type":"movie","id":"limited","extra":[{"name":"search","options":["Allowed"]}]},
        {"type":"series","id":"restricted","extraRequired":["search","genre"]}]}"""
    private fun addon(host: String, key: String) =
        VortxResourceAddon.fromTransportUrl("https://$host/stremio/$key/manifest.json", manifest)
    private val one = addon("bingecat.com", "one")
    private val two = addon("bingecat.com", "two")
    private val other = addon("fake.example", "other")
    private val enabled = listOf(one, other, two)
    private fun key(addon: VortxResourceAddon, id: String, type: String = "movie") =
        HomeLayout.rowKey(CatalogLayoutKey.of(addon.transportUrl, type, id))

    @Test fun searchIsDirectedOnlyToTheSelectedConfiguredCatalogue() {
        val target = key(two, "find", "series")
        val (request, providers) = checkNotNull(bingeCatRequest(enabled, target, "  Star  "))
        assertSame(two, providers.single())
        assertEquals(VortxResourceRequest.Resource.CATALOG, request.resource)
        assertEquals("find", request.id)
        assertEquals(listOf("search" to "Star"), request.extra)
        assertNull(bingeCatRequest(listOf(one, other), target, "Star"))
        assertNull(bingeCatRequest(enabled, key(other, "find", "series"), "Star"))
        assertNull(bingeCatRequest(enabled + two, target, "Star"))
        assertNull(bingeCatRequest(enabled, target, null))
        assertNull(bingeCatRequest(enabled, target, " "))
        assertNull(bingeCatRequest(enabled, target, "s".repeat(257)))
    }

    @Test fun disabledResourcesTypesAndDotSegmentsNeverProduceARequest() {
        fun configured(resources: String, types: String = """["movie","series"]""") = one.copy(
            manifestJson = manifest.replaceFirst("{", """{"resources":$resources,"types":$types,"""))
        val streamOnly = configured("""["stream"]""")
        val seriesOnly = configured("""[{"name":"catalog","types":["series"]}]""")
        val noMovies = configured("""["catalog"]""", """["series"]""")
        for (bad in listOf(streamOnly, seriesOnly, noMovies)) {
            assertNull(bingeCatRequest(listOf(bad), key(one, "films"), null))
            assertNull(bingeCatRequest(listOf(bad), key(one, "films"), "Star"))
        }
        assertNotNull(bingeCatRequest(listOf(seriesOnly), key(one, "find", "series"), "Star"))
        for (unsafe in listOf(".", "..", "%2e%2e", "find/../more")) {
            val bad = one.copy(manifestJson = manifest.replace("films", unsafe))
            assertNull(bingeCatRequest(listOf(bad), key(one, unsafe), "Star"))
        }
    }

    @Test fun browseAndOptionalSearchPreserveTheManifestContract() {
        assertTrue(checkNotNull(bingeCatRequest(enabled, key(one, "films"), null)).first.extra.isEmpty())
        assertSame(one, checkNotNull(bingeCatRequest(enabled, key(one, "films"), "Star")).second.single())
        assertNull(bingeCatRequest(enabled, key(one, "browse"), "Star"))
        assertNull(bingeCatRequest(enabled, key(one, "limited"), "Star"))
        assertNotNull(bingeCatRequest(enabled, key(one, "limited"), "Allowed"))
        assertNull(bingeCatRequest(enabled, key(one, "restricted", "series"), "Star"))
        assertNull(bingeCatRequest(enabled, key(one, "missing"), null))
    }
}
