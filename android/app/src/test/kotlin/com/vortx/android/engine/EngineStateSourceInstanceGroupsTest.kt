package com.vortx.android.engine

import com.vortx.android.ui.tv.TvSourceItem
import com.vortx.android.ui.tv.TvSourceJumpLease
import com.vortx.android.ui.tv.tvSourceGroupKey
import com.vortx.android.ui.tv.tvSourceSectionIndex
import com.vortx.android.ui.tv.tvSourceWindow
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class EngineStateSourceInstanceGroupsTest {
    private val baseA = "https://aio.example.invalid/config-a/manifest.json?fixture=a"
    private val baseB = "https://aio.example.invalid/config-b/manifest.json?fixture=b"
    private val target = "tt123"

    @Test
    fun progressiveResultsReuseOnlyTheSameSearchAndKeepInstallationOrder() {
        val first = VortxResourceAddon("a", baseA)
        val second = VortxResourceAddon("b", baseB)
        val registry = listOf(first, second)
        val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", target)
        val streamRequest = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, "movie", target)
        val embedded = snapshot(meta, first, JSONObject().put("meta", JSONObject().put("type", "movie")
            .put("id", target).put("name", "Movie").put("streams", JSONArray().put(stream("embedded")))))
        fun page(addon: VortxResourceAddon, name: String) = snapshot(streamRequest, addon,
            JSONObject().put("streams", JSONArray().put(stream(name))))
        val fast = page(second, "fast")
        val slow = page(first, "slow")
        fun batch() = VortxResourceProjection.SourceBatch(meta, streamRequest, registry)
        val batch = batch()
        val initial = batch.project(listOf(embedded, fast))
        val completed = listOf(embedded, slow, fast)
        val result = batch.project(completed)
        val reference = VortxResourceProjection.providerDetails(completed, meta, streamRequest, registry)
        assertEquals(EngineState.parseMetaDetail(reference), result.detail)
        assertEquals(EngineState.parseStreamGroups(reference, target), result.groups)
        assertEquals(listOf(baseA, baseB), result.groups.map { it.base })
        assertSame(initial.detail, result.detail)
        assertSame(initial.groups.last().streams.single(), result.groups.last().streams.single())
        assertNotSame(result.groups.last().streams.single(), batch().project(completed).groups.last().streams.single())
        val replaced = batch.project(listOf(page(second, "new")))
        assertEquals(null, replaced.detail)
        assertEquals(url("new"), replaced.groups.single().streams.single().url)
        assertTrue(runCatching { batch.project(listOf(fast.copy(sourceUrls = mapOf("b" to baseA)))) }.isFailure)
        assertTrue(runCatching { batch.project(listOf(fast.copy(ownerId = "foreign"))) }.isFailure)
        assertTrue(runCatching { batch.project(listOf(fast.copy(request = streamRequest.copy(id = "other")))) }.isFailure)
    }

    @Test
    fun ordinaryMovieCanUseTopLevelStreamsWhenItsMatchingVideoIsEmpty() {
        val provider = VortxResourceAddon("a", baseA)
        val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", "tmdb:123")
        val ordinary = meta.copy(resource = VortxResourceRequest.Resource.STREAM)
        val video = JSONObject().put("id", meta.id).put("streams", JSONArray())
        val movie = JSONObject().put("id", meta.id).put("type", "movie").put("name", "Fixture")
            .put("videos", JSONArray().put(video)).put("streams", JSONArray().put(stream("top")))
        fun rows() = VortxResourceProjection.SourceBatch(meta, ordinary, listOf(provider), foregroundMovie = true)
            .project(listOf(snapshot(meta, provider, JSONObject().put("meta", movie)))).groups.flatMap { it.streams }.map { it.url }
        assertEquals(listOf(url("top")), rows())
        video.put("isLive", true)
        assertTrue(rows().isEmpty())
        video.remove("isLive")
        video.getJSONArray("streams").put(stream("exact"))
        assertEquals(listOf(url("exact")), rows())
    }

    @Test
    fun movieHintKeepsOneRequestPerInstallationAndRejectsCrossedReceipts() {
        val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", "tmdb:movie:123")
        val original = meta.copy(resource = VortxResourceRequest.Resource.STREAM)
        val alias = original.copy(id = "tt700001")
        fun provider(base: String, resource: Any) = VortxResourceAddon.fromTransportUrl(base, JSONObject()
            .put("resources", JSONArray().put(resource)).put("types", JSONArray().put("movie"))
            .put("idPrefixes", JSONArray().put("tmdb:")).toString())
        val short = provider(baseA, "stream")
        val resource = JSONObject().put("name", "stream").put("types", JSONArray().put("movie"))
        val full = provider(baseB, resource)
        fun batch(addon: VortxResourceAddon) = VortxResourceProjection.SourceBatch(meta, original,
            listOf(short, addon), foregroundMovie = true, movieVideoId = alias.id)
        val lookup = batch(full)
        assertEquals(original, lookup.streamRequest(short))
        assertEquals(alias, lookup.streamRequest(full))
        fun page(a: VortxResourceAddon, r: VortxResourceRequest) =
            snapshot(r, a, JSONObject().put("streams", JSONArray().put(stream(a.id))))
        val fast = page(full, alias)
        val initial = lookup.project(listOf(fast)).groups.single().streams.single()
        val completed = lookup.project(listOf(page(short, original), fast)).groups
        assertEquals(listOf(baseA, baseB), completed.map { it.base })
        assertSame(initial, completed.last().streams.single())
        for (bad in listOf(page(short, alias), page(full, original), fast.copy(ownerId = "other"),
            fast.copy(request = alias.copy(id = "tt700002")), fast.copy(groups = emptyList(), sourceUrls = mapOf(short.id to baseA)))) {
            assertTrue(runCatching { lookup.project(listOf(bad)) }.isFailure)
        }
        for (decl in listOf(resource.put("idPrefixes", JSONArray().put("kitsu:")),
            JSONObject().put("name", "stream"), JSONObject().put("name", "stream").put("types", JSONArray().put("series")))) {
            val unsupported = provider(baseB, decl)
            assertEquals(original, batch(unsupported).streamRequest(unsupported))
        }
    }

    @Test
    fun onlyASingleMatchingMovieVideoCanSupplyEmbeddedRows() {
        val provider = VortxResourceAddon("a", baseA)
        val peer = VortxResourceAddon("b", baseB)
        val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", "tmdb:123")
        val ordinary = meta.copy(resource = VortxResourceRequest.Resource.STREAM)
        val id = "tt700001"
        val video = JSONObject().put("id", id).put("streams", JSONArray().put(stream("embedded")))
        val movie = JSONObject().put("type", "movie").put("id", meta.id).put("name", "Fixture")
            .put("behaviorHints", JSONObject().put("defaultVideoId", id))
            .put("videos", JSONArray().put(video)).put("streams", JSONArray())
        val peerPage = snapshot(meta, peer, JSONObject().put("meta", JSONObject().put("type", "movie")
            .put("id", meta.id).put("name", "Other").put("streams", JSONArray())))
        fun batch(foreground: Boolean = true, preferred: String? = null) = VortxResourceProjection.SourceBatch(
            meta, ordinary, listOf(provider, peer), foregroundMovie = foreground, movieVideoId = preferred)
        fun page(value: JSONObject) = snapshot(meta, provider, JSONObject().put("meta", value))
        val late = batch()
        assertTrue(late.project(listOf(peerPage)).groups.isEmpty())
        val result = late.project(listOf(page(movie), peerPage))
        assertEquals(url("embedded"), result.groups.single().streams.single().url)
        assertEquals(meta.id, result.detail?.id)
        assertTrue(batch(false).project(listOf(page(movie))).groups.isEmpty())
        assertTrue(batch(preferred = "tt700002").project(listOf(page(movie))).groups.isEmpty())
        assertTrue(batch().project(listOf(peerPage, page(movie))).groups.isEmpty())
        val known = batch(preferred = id).project(listOf(peerPage, page(movie)))
        assertEquals(listOf(url("embedded")), known.groups.flatMap { it.streams }.map { it.url })
        fun altered() = JSONObject(movie.toString())
        fun otherVideo(v: JSONObject) = altered().put("videos", JSONArray().put(v))
        for (other in listOf(altered().put("type", "series"), altered().put("isLive", true),
            altered().put("live", true), altered().put("id", "tt700002"), altered().put("videos", "bad"),
            altered().put("videos", JSONArray().put(video).put(video)), otherVideo(JSONObject(video.toString()).put("id", "tt700002")),
            otherVideo(JSONObject(video.toString()).put("season", 0)), otherVideo(JSONObject(video.toString()).put("episode", 0)),
            otherVideo(JSONObject(video.toString()).put("isLive", true)),
            altered().put("behaviorHints", JSONObject().put("defaultVideoId", id).put("hasScheduledVideos", true)))) {
            assertEquals(null, VortxResourceProjection.movieVideoId(other))
            assertTrue(batch().project(listOf(page(other))).groups.isEmpty())
        }
        for (hint in listOf("tt000000", "tt456", "tt700001:1:2", " tt700001", "tt700001?extra=1", 700001)) {
            val value = altered().put("videos", JSONArray()).put("behaviorHints", JSONObject().put("defaultVideoId", hint))
            assertEquals(null, VortxResourceProjection.movieVideoId(value))
        }
    }

    @Test
    fun emptyMetadataCannotHideAnotherProvidersMovieVideoInEitherArrivalOrder() {
        val first = VortxResourceAddon("a", baseA)
        val second = VortxResourceAddon("b", baseB)
        val meta = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", "tmdb:123")
        val ordinary = meta.copy(resource = VortxResourceRequest.Resource.STREAM)
        val id = "tt700001"
        val video = JSONObject().put("id", id).put("streams", JSONArray().put(stream("embedded")))
        val movie = JSONObject().put("type", "movie").put("id", meta.id).put("name", "Fixture")
            .put("behaviorHints", JSONObject().put("defaultVideoId", id)).put("videos", JSONArray().put(video))
        fun description(hint: String?) = snapshot(meta, first, JSONObject().put("meta",
            JSONObject(movie.toString()).put("videos", JSONArray()).put("behaviorHints", JSONObject().put("defaultVideoId", hint))))
        val empty = snapshot(meta, first, JSONObject().put("meta", JSONObject.NULL))
        val playable = snapshot(meta, second, JSONObject().put("meta", movie))
        val registry = listOf(first, second)
        for (other in listOf(empty, description(id))) {
            for (early in listOf(playable, other)) {
                val batch = VortxResourceProjection.SourceBatch(meta, ordinary, registry, foregroundMovie = true)
                val before = batch.project(listOf(early))
                assertEquals(early === playable, before.groups.isNotEmpty())
                val ready = batch.project(listOf(other, playable))
                assertEquals(id, ready.detail?.movieVideoId)
                assertEquals(listOf(url("embedded")), ready.groups.flatMap { it.streams }.map { it.url })
            }
        }
        for (other in listOf(description(null), description("tt700002"))) {
            val batch = VortxResourceProjection.SourceBatch(meta, ordinary, registry, foregroundMovie = true)
            assertEquals(emptyList<String>(), batch.project(listOf(other, playable)).groups.flatMap { it.streams }.map { it.url })
            val pinned = VortxResourceProjection.SourceBatch(meta, ordinary, registry, foregroundMovie = true, movieVideoId = id)
            assertEquals(listOf(url("embedded")), pinned.project(listOf(other, playable)).groups.flatMap { it.streams }.map { it.url })
        }
    }

    @Test
    fun actualProjectionCanSupplyBothLanesForOneConfiguredAddon() {
        val addon = VortxResourceAddon(baseA, baseA)
        val metaRequest = VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", target)
        val streamRequest = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, "movie", target)
        val embedded = stream("embedded")
        val resource = stream("resource")
        val metadata = JSONObject().put("meta", JSONObject().put("id", target).put("type", "movie")
            .put("streams", JSONArray().put(embedded)))
        val meta = snapshot(metaRequest, addon, metadata)
        val streams = snapshot(streamRequest, addon, JSONObject().put("streams", JSONArray().put(resource)))

        val projection = VortxResourceProjection.metaDetails(meta, streams, streamRequest, listOf(addon))
        val wire = JSONObject(projection)
        assertEquals(1, wire.getJSONArray("metaStreams").length())
        assertEquals(1, wire.getJSONArray("streams").length())
        val groups = EngineState.parseStreamGroups(projection, target)

        assertEquals(1, groups.size)
        assertEquals(baseA, groups.single().base)
        assertEquals(listOf(url("embedded"), url("resource")), groups.single().streams.map { it.url })
    }

    @Test
    fun sameHostConfigurationsRemainSeparateAndKeepFirstSeenOrder() {
        val same = stream("shared")
        val json = payload(
            listOf(entry(baseB, listOf(same)), entry(baseA, listOf(same))),
            listOf(entry(baseA, listOf(stream("a-tail"))), entry(baseB, listOf(stream("b-tail")))),
        )

        val groups = EngineState.parseStreamGroups(json, target)

        assertEquals(listOf(baseB, baseA), groups.map { it.base })
        assertEquals(1, groups.map { it.addon }.distinct().size)
        assertEquals(listOf(url("shared"), url("b-tail")), groups[0].streams.map { it.url })
        assertEquals(listOf(url("shared"), url("a-tail")), groups[1].streams.map { it.url })
    }

    @Test
    fun deduplicatesOnlyFullRecordsAndPreservesEqualIdTransportVariants() {
        val original = stream("same").put("fileIdx", 0).put("behaviorHints", headers("first"))
        val otherFile = JSONObject(original.toString()).put("fileIdx", 1)
        val otherHeaders = JSONObject(original.toString()).put("behaviorHints", headers("second"))
        val json = payload(
            listOf(entry(baseA, listOf(original))),
            listOf(entry(baseA, listOf(JSONObject(original.toString()), otherFile, otherHeaders))),
        )

        val streams = EngineState.parseStreamGroups(json, target).single().streams

        assertEquals(3, streams.size)
        assertEquals(1, streams.map { it.id }.distinct().size)
        assertEquals(listOf(0, 1, 0), streams.map { it.fileIdx })
        assertEquals(listOf("first", "first", "second"), streams.map { it.requestHeaders["X-Fixture"] })
    }

    @Test
    fun loneConfiguredReadyGroupPreservesRepeatedRows() {
        val repeated = stream("same")
        val groups = EngineState.parseStreamGroups(payload(emptyList(),
            listOf(entry(baseA, listOf(repeated, JSONObject(repeated.toString()))))), target)

        assertEquals(1, groups.size)
        assertEquals(2, groups.single().streams.size)
        assertEquals(groups.single().streams[0], groups.single().streams[1])
    }

    @Test
    fun selectedEpisodeFilteringOccursBeforeCoalescing() {
        val old = entry(baseA, listOf(stream("old")), "show:1:1")
        val embedded = entry(baseA, listOf(stream("selected-meta")), "show:1:2")
        val resource = entry(baseA, listOf(stream("selected-resource")), "show:1:2")

        val groups = EngineState.parseStreamGroups(payload(listOf(old, embedded), listOf(resource)), "show:1:2")

        assertEquals(1, groups.size)
        assertEquals(listOf(url("selected-meta"), url("selected-resource")), groups.single().streams.map { it.url })
    }

    @Test
    fun absentConfiguredBaseRetainsIndependentGroupsAndOriginalRows() {
        val repeated = stream("same")
        val groups = EngineState.parseStreamGroups(payload(
            listOf(entry("", listOf(repeated, JSONObject(repeated.toString())))),
            listOf(entry("", listOf(stream("tail")))),
        ), target)

        assertEquals(2, groups.size)
        assertEquals(listOf(2, 1), groups.map { it.streams.size })
    }

    @Test
    fun tvTabsFocusCollapseAndCountsUseOneGroupPerExactConfiguration() {
        val duplicate = stream("shared")
        val groups = EngineState.parseStreamGroups(payload(
            listOf(entry(baseA, listOf(duplicate)), entry(baseB, listOf(stream("b")))),
            listOf(entry(baseA, listOf(JSONObject(duplicate.toString()), stream("a-tail")))),
        ), target)
        val keys = groups.mapIndexed { index, group -> tvSourceGroupKey(group, index) }
        val window = tvSourceWindow(groups, setOf(keys[0]), 40, keys[1])
        val headers = window.filterIsInstance<TvSourceItem.Header>()
        val rows = window.filterIsInstance<TvSourceItem.Row>()

        assertEquals(2, keys.size)
        assertEquals(keys.size, keys.toSet().size)
        assertEquals(listOf(2, 1), headers.map { it.count })
        assertTrue(headers[0].collapsed)
        assertFalse(headers[1].collapsed)
        assertEquals(listOf(keys[1]), rows.map { it.groupKey })
        assertEquals(keys[1], (window[requireNotNull(tvSourceSectionIndex(window, keys[1]))] as TvSourceItem.Header).key)
        val lease = TvSourceJumpLease(keys[1], requestRevision = 3, focusRevision = 5L)
        assertTrue(lease.stillOwns(3, 5L, keys))
        assertFalse(lease.stillOwns(3, 6L, keys))
    }

    private fun snapshot(request: VortxResourceRequest, addon: VortxResourceAddon, content: JSONObject) =
        VortxResourceSnapshot("owner", "request", 1L, request,
            listOf(VortxResourceGroup(addon.id, "ready", content.toString(), null)), mapOf(addon.id to addon.transportUrl))

    private fun entry(base: String, streams: List<JSONObject>, streamId: String = target) = JSONObject()
        .put("request", JSONObject().put("base", base).put("path", JSONObject().put("id", streamId)))
        .put("content", JSONObject().put("type", "Ready").put("content", JSONArray(streams)))

    private fun payload(meta: List<JSONObject>, streams: List<JSONObject>) = JSONObject()
        .put("metaStreams", JSONArray(meta)).put("streams", JSONArray(streams)).toString()

    private fun stream(name: String) = JSONObject().put("url", url(name)).put("name", "Fixture")
    private fun url(name: String) = "https://media.example.invalid/$name"
    private fun headers(value: String) = JSONObject().put("proxyHeaders",
        JSONObject().put("request", JSONObject().put("X-Fixture", value)))
}
