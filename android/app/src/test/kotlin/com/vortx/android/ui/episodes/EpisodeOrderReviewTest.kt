package com.vortx.android.ui.episodes

import com.vortx.android.engine.EngineState
import com.vortx.android.model.*
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

internal const val series = "tt9000001"
internal const val source = "https://guide.invalid/configured/manifest.json"
internal fun orderVideo(id: String, season: Int, number: Int) =
    JSONObject().put("id", id).put("season", season).put("episode", number)
        .put("title", "Hidden plot").put("runtime", 48)

internal fun orderMeta(): JSONObject {
    val rows = JSONArray().put(orderVideo("$series:1:1", 1, 1)).put(orderVideo("$series:1:2", 1, 2))
        .put(orderVideo("$series:2:1", 2, 1)).put(orderVideo("$series:2:2", 2, 2))
    val disc = JSONArray().put(orderVideo("disc-a", 1, 3)).put(orderVideo("disc-b", 1, 4))
        .put(orderVideo("disc-c", 1, 5)).put(orderVideo("disc-d", 1, 6))
    val orders = JSONArray().put(JSONObject().put("order", "dvd").put("seriesId", series).put("videos", disc))
    return JSONObject().put("type", "series").put("id", series).put("name", "Synthetic")
        .put("videos", rows).put("episodeOrders", orders)
}

internal fun orderDetail(meta: JSONObject = orderMeta(), base: String = source, pathId: String = series,
                         duplicate: Boolean = false): MetaDetail {
    val path = JSONObject().put("resource", "meta").put("type", "series").put("id", pathId).put("extra", JSONArray())
    val request = JSONObject().put("base", base).put("path", path)
    val item = JSONObject().put("request", request)
        .put("content", JSONObject().put("type", "Ready").put("content", meta))
    val items = JSONArray().put(item)
    if (duplicate) items.put(item)
    val root = JSONObject().put("selected", JSONObject().put("metaPath", path)).put("metaItems", items)
    return requireNotNull(EngineState.parseMetaDetail(root.toString()))
}

private fun JSONObject.disc() = getJSONArray("episodeOrders").getJSONObject(0)
private fun JSONObject.video(i: Int) = getJSONArray("videos").getJSONObject(i)

class EpisodeOrderReviewTest {
    private val dvd = AlternateOrder.DVD
    private val shown = orderDetail()
    private val numbers = requireNotNull(shown.numbering)
    private fun index(book: OrderBook = OrderBook()) = EpisodeOrderReview(numbers, dvd, book)

    @Test fun evidenceIsTransientAndNoMatchIsInferredFromTheSameTitleOrRuntime() {
        val review = index()
        assertEquals(4, review.provider.size)
        assertEquals(4, review.alternate.size)
        assertTrue(review.links.isEmpty())
        assertNull(review.lookup(true, 1))
        assertNull(review.lookup(false, 1))
        assertFalse(numbers.toString().contains("Hidden plot"))
        assertFalse(numbers.toString().contains("configured"))
        assertTrue(java.lang.reflect.Modifier.isTransient(MetaDetail::class.java.getDeclaredField("numbering").modifiers))
        assertNull(orderDetail(orderMeta().apply { remove("episodeOrders") }).numbering)
    }

    @Test fun oneToOneSplitAndCombinedAreExplicitAndNavigableInEitherDirection() {
        val original = shown.orderedEpisodes
        val first = index().add(listOf(0), listOf(0))!!
        val split = index(first).add(listOf(1), listOf(2, 1))!!
        val combined = index(split).add(listOf(3, 2), listOf(3))!!
        val review = index(combined)
        assertEquals(listOf(1, 2), review.lookup(true, 1)!!.alternate)
        assertSame(review.lookup(true, 1), review.lookup(false, 2))
        assertEquals(listOf(2, 3), review.lookup(false, 3)!!.provider)
        assertSame(review.lookup(false, 3), review.lookup(true, 2))
        assertSame(shown.videos[2], review.target(review.lookup(false, 3)!!, 2, shown))
        assertSame(shown.videos[3], review.target(review.lookup(false, 3)!!, 3, shown))
        assertNull(review.target(review.lookup(false, 3)!!, 0, shown))
        assertEquals(2, review.adjacent(true, 1, 1))
        assertEquals(1, review.adjacent(false, 2, -1))
        assertNull(review.adjacent(false, 0, -1))
        assertNull(review.adjacent(true, 3, 1))
        assertEquals(original, shown.orderedEpisodes)
        assertTrue(shown.watchedVideoIds.isEmpty())
        assertNull(shown.libraryItem)
        val removed = review.remove(review.lookup(true, 1)!!)!!
        assertNull(index(removed).lookup(false, 2))
        assertNotNull(index(removed).lookup(false, 3))
        assertEquals(OrderBook(), review.reset())
    }

    @Test fun noDuplicateOwnerNoMissingEndpointAndNoManyToMany() {
        val before = index()
        assertNull(before.add(listOf(0, 1), listOf(2, 3)))
        assertNull(before.add(listOf(0, 0), listOf(1)))
        assertNull(before.add(listOf(0), listOf(0, 0)))
        assertNull(before.add(emptyList(), listOf(3)))
        assertNull(before.add(listOf(1), emptyList()))
        assertNull(before.add(listOf(-1), listOf(1)))
        assertNull(before.add(listOf(1), listOf(4)))
        val book = before.add(listOf(0), listOf(1, 2))!!
        val after = index(book)
        assertNull(after.add(listOf(0), listOf(3)))
        assertNull(after.add(listOf(3), listOf(2)))
        assertTrue(index(book.copy(links = book.links + book.links)).stale)
        assertTrue(index(book.copy(links = listOf(book.links.first().copy(provider = listOf(7))))).stale)
    }

    @Test fun explicitAlternateAliasesStayTiedToTheirOwnRecordsAndOtherOrdersRemainIndependent() {
        val meta = orderMeta()
        meta.video(0).put("dvdSeason", 1).put("dvdEpisodeNumber", 7)
        assertNull(orderDetail(meta).numbering)
        meta.remove("episodeOrders")
        meta.video(0).put("airedSeason", 2).put("aired_episode", 3)
        meta.video(2).put("absolute_number", 94)
        meta.video(3).put("absoluteNumber", 92)
        val proof = orderDetail(meta).numbering!!
        assertEquals(3, proof.orders.size)
        val disc = EpisodeOrderReview(proof, dvd, OrderBook())
        assertEquals(7, disc.alternate.single().number)
        assertNull(disc.add(listOf(1), listOf(0)))
        assertNull(disc.add(listOf(0, 1), listOf(0)))
        val book = disc.add(listOf(0), listOf(0))!!
        val aired = EpisodeOrderReview(proof, AlternateOrder.AIRED, book)
        assertTrue(aired.links.isEmpty())
        assertEquals(2, aired.add(listOf(0), listOf(0))!!.links.size)
        val absolute = EpisodeOrderReview(proof, AlternateOrder.ABSOLUTE, book)
        assertEquals(listOf(92, 94), absolute.alternate.map { it.number })
        assertNull(absolute.add(listOf(2), listOf(0)))
        assertNotNull(absolute.add(listOf(3), listOf(0)))
    }

    @Test fun neitherSharedIdsNorDisguisedContradictionsCanBeRepurposed() {
        val meta = orderMeta()
        meta.video(1).put("id", "disc-b")
        val review = EpisodeOrderReview(orderDetail(meta).numbering!!, dvd, OrderBook())
        assertNull(review.add(listOf(0), listOf(1)))
        assertNull(review.add(listOf(1), listOf(2)))
        assertNull(review.add(listOf(0, 1), listOf(1)))
        assertNotNull(review.add(listOf(1), listOf(1)))
        for (edit in listOf<JSONObject.() -> Unit>(
            { put("seriesID", "other") }, { put("private", true) }, { put("isLive", true) },
            { put("behavior_hints", JSONObject().put("is_draft", true)) },
            { put("episodeNumber", 99) }, { put("episode", 1.5) }, { put("season", "1") },
            { put("id", "outside:1:1") }, { put("id", " ") }, { put("id", series) },
            { put("id", "https://other.invalid/endpoint") }, { put("status", "unavailable") },
            { put("released", "not-a-date") }, { put("released", "2999-01-01") },
        )) {
            assertNull(orderDetail(orderMeta().apply { video(0).apply(edit) }).numbering)
            assertNull(orderDetail(orderMeta().apply { disc().video(0).apply(edit) }).numbering)
        }
    }

    @Test fun ambiguousEvidenceAndContradictorySourceAreBlockedAsAWhole() {
        assertNull(orderDetail(base = "").numbering)
        assertNull(orderDetail(pathId = "other").numbering)
        assertNull(orderDetail(duplicate = true).numbering)
        for (edit in listOf<JSONObject.() -> Unit>(
            { disc().put("seriesId", "other") }, { disc().put("sourceId", "unverified") },
            { disc().put("order", "production") }, { disc().put("private", true) },
            { getJSONArray("episodeOrders").put(disc()) }, { getJSONArray("videos").put(video(0)) },
            { disc().video(1).put("id", "disc-a") }, { disc().video(1).put("episode", 3) },
            { video(3).put("id", "new").put("episode", 1) }, { video(1).put("season_number", 2) },
            { video(0).put("airedSeason", 1) }, { video(0).put("absoluteNumber", 1).put("absolute_number", 3) },
            { video(1).put("absoluteNumber", 1); video(0).put("absoluteNumber", 1) },
            { put("is_private", true) }, { put("restricted", true) }, { put("hasScheduledVideos", true) },
        )) assertNull(orderDetail(orderMeta().apply(edit)).numbering)
    }

    @Test fun inventoryOrSourceChangesRevokeBothDirectionsAndCannotSilentlyRewriteTheOldBook() {
        val book = index().add(listOf(2, 3), listOf(2))!!
        val review = index(book)
        val link = review.links.single()
        val reordered = orderMeta().apply { val rows = getJSONArray("videos"); rows.put(rows.remove(0)) }
        assertFalse(EpisodeOrderReview(orderDetail(reordered).numbering!!, dvd, book).stale)
        for (changed in listOf(
            orderDetail(orderMeta().apply { disc().video(2).put("episode", 8) }),
            orderDetail(orderMeta().apply { disc().video(2).put("id", "new") }),
            orderDetail(orderMeta().apply { video(2).put("id", "revised") }),
            orderDetail(base = "https://guide.invalid/different/manifest.json"),
        )) {
            assertNull(review.target(link, 2, changed))
            val stale = EpisodeOrderReview(changed.numbering!!, dvd, book)
            assertTrue(stale.stale)
            assertNull(stale.lookup(true, 2))
            assertNull(stale.lookup(false, 2))
            assertNull(stale.add(listOf(0), listOf(0)))
            assertNull(stale.remove(link))
        }
        assertNull(review.target(link, 2, shown.copy(videos = shown.videos.dropLast(1))))
        assertNull(review.target(link, 2, shown.copy(liveEvidence = true)))
        assertNull(review.target(link, 2, shown.copy(id = "other")))
        assertNull(review.target(link, 2, shown.withEpisodeChoices { shown.videos }))
        assertNull(index().target(link, 2, shown))
    }

    @Test fun independentAbsoluteRowsHaveNoSyntheticSeasonOrImplicitPairs() {
        val meta = orderMeta().apply {
            disc().put("order", "absolute").put("videos", JSONArray().put(
                JSONObject().put("id", "special-cut").put("absoluteNumber", 21)))
        }
        val proof = orderDetail(meta).numbering!!
        val review = EpisodeOrderReview(proof, AlternateOrder.ABSOLUTE, OrderBook())
        assertNull(review.alternate.single().season)
        assertEquals(21, review.alternate.single().number)
        assertNotNull(review.add(listOf(0, 1, 2), listOf(0)))
        meta.disc().video(0).put("season", 1).put("episode", 7)
        assertNull(orderDetail(meta).numbering)
    }

    @Test fun originalProviderProjectionRetainsExactOrderExtensionAndTitleRequest() {
        val addon = com.vortx.android.engine.VortxResourceAddon.fromTransportUrl(source)
        val request = com.vortx.android.engine.VortxResourceRequest(
            com.vortx.android.engine.VortxResourceRequest.Resource.META, "series", series)
        val group = com.vortx.android.engine.VortxResourceGroup(addon.id, "ready",
            JSONObject().put("meta", orderMeta()).toString(), null)
        val page = com.vortx.android.engine.VortxResourceSnapshot("fixture", "request", 1L, request,
            listOf(group), mapOf(addon.id to source))
        val wire = com.vortx.android.engine.VortxResourceProjection.providerDetails(
            listOf(page), request, null, listOf(addon))
        val result = requireNotNull(EngineState.parseMetaDetail(wire))
        assertEquals(numbers, result.numbering)
        assertTrue(numbers.matches(result))
        assertEquals(addon.id, result.liveSource)
    }

    @Test fun anAlternateOrderCannotContradictItsOwnTagOrAvailabilityEvenInsideHints() {
        for ((field, value) in listOf("episodeOrder" to "aired", "order" to "absolute", "isBlocked" to true,
            "hasAired" to false, "locked" to true, "isLocked" to true, "is_withdrawn" to true, "isRemoved" to true, "isRestricted" to true,
            "aired" to false, "isAired" to false, "is_released" to false, "isUpcoming" to true)) {
            for (hint in listOf(null, "behaviorHints", "behavior_hints")) {
                val meta = orderMeta()
                val row = meta.disc().video(0)
                if (hint == null) row.put(field, value) else row.put(hint, JSONObject().put(field, value))
                assertNull("$hint $field", orderDetail(meta).numbering)
            }
        }
        assertNotNull(orderDetail(orderMeta().apply { disc().video(1).put("episodeOrder", "dvd") }).numbering)
        assertNull(orderDetail(orderMeta().apply { disc().put("episode_order", "aired") }).numbering)
        assertNull(orderDetail(orderMeta().apply { put("episode_orders", JSONArray()) }).numbering)
        assertNull(orderDetail(orderMeta().apply { video(1).put("order", "dvd") }).numbering)
    }

    @Test fun existingRegularAndSpecialCoordinatesNeverBecomeImplicitMatches() {
        val meta = orderMeta()
        meta.video(0).put("season", 0).put("id", "$series:0:1")
        meta.disc().video(0).put("season", 0).put("episode", 1)
        val detail = orderDetail(meta)
        val review = EpisodeOrderReview(detail.numbering!!, dvd, OrderBook())
        assertEquals(0, review.provider.first().season)
        assertNull(review.lookup(true, 0))
        assertNotNull(review.add(listOf(0), listOf(0)))
        assertNull(orderDetail(meta.apply { video(0).put("episode", 0) }).numbering)
    }

    @Test fun bareTitleIdentifiersAndForeignInstallationsCannotOwnAnEpisode() {
        for ((field, value) in listOf("id" to "tt1234567", "id" to "TT1234567",
            "transportUrl" to "https://different.invalid/manifest.json", "installationId" to "different",
            "manifest_url" to "https://different.invalid/manifest.json", "addonBase" to "different")) {
            assertNull("provider $field", orderDetail(orderMeta().apply { video(0).put(field, value) }).numbering)
            assertNull("alternate $field", orderDetail(orderMeta().apply { disc().video(0).put(field, value) }).numbering)
            assertNull("hints $field", orderDetail(orderMeta().apply {
                disc().video(0).put("behaviorHints", JSONObject().put(field, value))
            }).numbering)
        }
        assertNotNull(orderDetail(orderMeta().apply {
            disc().video(1).put("transportUrl", source).put("installationId", numbers.source)
        }).numbering)
    }

    @Test fun addonUrlMustMatchTheWinningRequestAtEveryLayer() {
        for (alias in listOf("addonUrl", "addonURL", "addon_url")) {
            for (hint in listOf(null, "behaviorHints", "behavior_hints")) {
                val meta = orderMeta()
                val layers = listOf(meta, meta.video(0), meta.disc(), meta.disc().video(1))
                for ((index, layer) in layers.withIndex()) {
                    val target = if (hint == null) layer else JSONObject().also { layer.put(hint, it) }
                    target.put(alias, "https://different.invalid/manifest.json")
                    assertNull("$alias $hint $index", orderDetail(meta).numbering)
                    target.put(alias, source)
                    assertNotNull("$alias $hint $index", orderDetail(meta).numbering)
                }
            }
        }
    }
}
