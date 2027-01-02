package com.vortx.android.engine

import com.vortx.android.iptv.LivePublicationAccess
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.SearchTitleFacts
import com.vortx.android.model.StreamGroup
import com.vortx.android.sources.CanonicalContentIdentity
import org.json.JSONArray
import org.json.JSONObject
import java.util.IdentityHashMap

/** Presentation-wire projection consumed by EngineState. Does not call or initialize Stremio. */
internal object VortxResourceProjection {
    private fun validate(snapshot: VortxResourceSnapshot, registry: List<VortxResourceAddon>) {
        require(registry.map { it.id }.toSet().size == registry.size)
        require(snapshot.groups.all { group -> registry.find { it.id == group.addonId }?.transportUrl == snapshot.sourceUrls[group.addonId] })
    }
    fun entry(group: VortxResourceGroup, request: VortxResourceRequest, registry: List<VortxResourceAddon>): JSONObject {
        val addon = requireNotNull(registry.find { it.id == group.addonId }) { "Unknown source identity" }
        val content = if (group.status == "ready" && request.resource == VortxResourceRequest.Resource.CATALOG) {
            // The presentation array loses its envelope. Keep only the veto, never any account fields.
            val envelope = JSONObject(requireNotNull(group.contentJson))
            val metas = envelope.getJSONArray(request.resource.contentKey)
            val items = List(metas.length(), metas::getJSONObject)
            JSONObject().put("type", "Ready").put("content", JSONArray(items)).also {
                if (!LivePublicationAccess.permits(envelope, request.type == "movie" || request.type == "series"))
                    it.put("displayDenied", true)
                if (!SearchTitleFacts.visible(envelope)) it.put("searchDenied", true)
            }
        } else if (group.status == "ready") {
            val items = group.items(request.resource)
            val payload = when (request.resource) {
                VortxResourceRequest.Resource.META, VortxResourceRequest.Resource.MANIFEST -> items.firstOrNull() ?: JSONObject.NULL
                else -> JSONArray(items)
            }
            if (request.resource == VortxResourceRequest.Resource.META && items.isEmpty())
                JSONObject().put("type", "Err").put("content", JSONObject().put("code", "empty_resource"))
            else JSONObject().put("type", "Ready").put("content", payload)
        } else JSONObject().put("type", "Err").put("content", JSONObject().put("code", group.errorCode ?: group.status))
        return JSONObject().put("request", JSONObject().put("base", addon.transportUrl).put("path", request.json())).put("content", content)
    }

    fun board(pages: List<VortxResourceSnapshot>, registry: List<VortxResourceAddon>): String {
        val rows = linkedMapOf<List<String>, JSONArray>()
        val seen = mutableSetOf<Pair<List<String>, List<Pair<String, String>>>>()
        pages.forEach { page ->
            validate(page, registry)
            require(page.request.resource == VortxResourceRequest.Resource.CATALOG && page.ownerId == pages.first().ownerId)
            page.groups.forEach { group ->
                val key = listOf(group.addonId, page.request.type, page.request.id)
                require(seen.add(key to page.request.extra)) { "Duplicate catalog page" }
                rows.getOrPut(key) { JSONArray() }.put(entry(group, page.request, registry))
            }
        }
        return JSONObject().put("selected", if (pages.isEmpty()) JSONObject.NULL else JSONObject())
            .put("catalogs", JSONArray(rows.values.toList())).toString()
    }

    fun metaDetails(meta: VortxResourceSnapshot, streams: VortxResourceSnapshot?, expectedStream: VortxResourceRequest?,
                    registry: List<VortxResourceAddon>): String =
        metadata(meta, streams, expectedStream, registry).toString()

    private val movieCatalogID = Regex("""(?:tmdb:(?:movie:)?|kitsu:|anilist:|anidb:|mal:)[1-9][0-9]{0,9}""")

    private fun JSONObject.standaloneMovie(): Boolean {
        val hints = optJSONObject("behaviorHints")
        return (isNull("type") || opt("type") == "movie") && isNull("season") && isNull("episode") &&
            !optBoolean("live") && !optBoolean("isLive") && !optBoolean("hasScheduledVideos") &&
            hints?.optBoolean("isLive") != true && hints?.optBoolean("hasScheduledVideos") != true
    }

    /** A stream request hint from an unambiguous movie. Never a replacement title or episode. */
    fun movieVideoId(value: JSONObject): String? {
        if (value.opt("type") != "movie" || !movieCatalogID.matches(value.optString("id")) || !value.standaloneMovie()) return null
        val hint = value.optJSONObject("behaviorHints")?.opt("defaultVideoId") as? String ?: return null
        if (CanonicalContentIdentity.imdb(hint) == null || hint.none { it in '1'..'9' }) return null
        if (!value.isNull("videos")) {
            val videos = value.optJSONArray("videos") ?: return null
            if (videos.length() > 1) return null
            if (videos.length() == 1) {
                val only = videos.optJSONObject(0) ?: return null
                if (only.opt("id") != hint || !only.standaloneMovie()) return null
            }
        }
        return hint
    }

    // Short declarations use the manifest. A resource object owns its own types and prefixes.
    private fun JSONObject.acceptsMovieStream(video: String): Boolean {
        val resources = optJSONArray("resources") ?: return false
        return (0 until resources.length()).any { i ->
            val scope = when (val item = resources.opt(i)) {
                "stream" -> this
                is JSONObject -> item.takeIf { it.opt("name") == "stream" } ?: return@any false
                else -> return@any false
            }
            val types = scope.optJSONArray("types") ?: return@any false
            if ((0 until types.length()).none { types.opt(it) == "movie" }) return@any false
            if (scope.isNull("idPrefixes")) return@any true
            val prefixes = scope.optJSONArray("idPrefixes") ?: return@any false
            prefixes.length() == 0 || (0 until prefixes.length()).any { index ->
                val prefix = prefixes.opt(index)
                prefix is String && video.startsWith(prefix)
            }
        }
    }

    private fun metadata(meta: VortxResourceSnapshot, streams: VortxResourceSnapshot?, expectedStream: VortxResourceRequest?,
                         registry: List<VortxResourceAddon>, foregroundMovie: Boolean = false, preferred: String? = null): JSONObject {
        require(meta.request.resource == VortxResourceRequest.Resource.META)
        validate(meta, registry)
        if (streams != null) validate(streams, registry)
        if (streams != null) require(streams.ownerId == meta.ownerId && streams.request == expectedStream &&
            streams.request.resource == VortxResourceRequest.Resource.STREAM && streams.request.type == meta.request.type)
        val embedded = JSONArray()
        var acceptedVideo = preferred
        var useFirstMovie = foregroundMovie && preferred == null
        meta.groups.filter { it.status == "ready" }.forEach { group ->
            val value = group.items(meta.request.resource).firstOrNull() ?: return@forEach
            // The cached ID or first actual description decides which other providers agree.
            // A null response contributes neither a description nor a preference.
            if (useFirstMovie) {
                acceptedVideo = movieVideoId(value)
                useFirstMovie = false
            }
            val target = expectedStream ?: VortxResourceRequest(VortxResourceRequest.Resource.STREAM, meta.request.type, meta.request.id)
            val videos = value.optJSONArray("videos") ?: JSONArray()
            val video = (0 until videos.length()).mapNotNull(videos::optJSONObject).find { it.optString("id") == target.id }
            val top = if (target.id == meta.request.id) value.optJSONArray("streams") else null
            val exact = video?.optJSONArray("streams")
            val items = when {
                !foregroundMovie || value.opt("id") != meta.request.id || value.opt("type") != "movie" ||
                    !value.standaloneMovie() || videos.length() != 1 -> exact ?: top
                exact != null && exact.length() > 0 -> exact
                top != null && top.length() > 0 && (video == null || video.standaloneMovie()) -> top
                acceptedVideo != null && movieVideoId(value) == acceptedVideo ->
                    videos.optJSONObject(0)?.optJSONArray("streams")
                else -> exact ?: top
            }
            if (items != null) embedded.put(entry(VortxResourceGroup(group.addonId, "ready", JSONObject().put("streams", items).toString(), null), target, registry))
        }
        return JSONObject().put("selected", JSONObject().put("metaPath", meta.request.json()).put("streamPath", expectedStream?.json() ?: JSONObject.NULL))
            .put("metaItems", JSONArray(meta.groups.map { entry(it, meta.request, registry) }))
            .put("streams", JSONArray(streams?.groups?.map { entry(it, streams.request, registry) } ?: emptyList<JSONObject>()))
            .put("metaStreams", embedded)
    }

    /** One progressive lookup. Keep decoded rows only for its immutable provider receipts.
     * Recheck transport, request and owner before reuse, and rebuild order from this publication. */
    class SourceBatch(private val meta: VortxResourceRequest, private val stream: VortxResourceRequest,
                      private val registry: List<VortxResourceAddon>, private val foregroundMovie: Boolean = false,
                      movieVideoId: String? = null) {
        class Projection(val detail: MetaDetail?, val groups: List<StreamGroup>)
        private var owner: String? = null
        private val rows = IdentityHashMap<VortxResourceGroup, List<StreamGroup>>()
        private var priorMetadata = emptyList<VortxResourceGroup>()
        private var detail: MetaDetail? = null
        private var embedded = emptyList<StreamGroup>()

        init {
            require(meta.resource == VortxResourceRequest.Resource.META &&
                stream.resource == VortxResourceRequest.Resource.STREAM && stream.type == meta.type)
            require(!foregroundMovie || (meta.type == "movie" && stream.id == meta.id))
            require(movieVideoId == null || (foregroundMovie && movieCatalogID.matches(meta.id) &&
                CanonicalContentIdentity.imdb(movieVideoId) != null && movieVideoId.any { it in '1'..'9' }))
        }

        private val preferred = movieVideoId?.let { stream.copy(id = it) }
        private val movieLegs = if (preferred == null) emptyMap() else registry.mapNotNull { addon ->
            val manifest = addon.manifestJson?.let(::JSONObject) ?: return@mapNotNull null
            if (!manifest.acceptsMovieStream(preferred.id)) return@mapNotNull null
            val original = stream.takeIf { manifest.acceptsMovieStream(it.id) }
            addon.id to NativeProviderLeg(preferred, addon, original)
        }.toMap()

        fun streamLeg(addon: VortxResourceAddon): NativeProviderLeg = movieLegs[addon.id] ?: NativeProviderLeg(stream, addon)

        fun streamRequest(addon: VortxResourceAddon): VortxResourceRequest = movieLegs[addon.id]?.servedRequest ?: stream

        private fun accepts(page: VortxResourceSnapshot): Boolean {
            if (page.request == meta) return true
            if (movieLegs.isEmpty()) return page.request == stream
            if (page.request != stream && page.request != preferred) return false
            // Check the installation even when the response has no groups.
            return page.sourceUrls.isNotEmpty() && page.sourceUrls.all { (id, url) ->
                val addon = registry.find { it.id == id } ?: return@all false
                addon.transportUrl == url && page.request == streamRequest(addon)
            }
        }

        fun project(pages: List<VortxResourceSnapshot>): Projection {
            if (owner == null) owner = pages.firstOrNull()?.ownerId
            pages.forEach { page ->
                require(page.ownerId == owner && accepts(page))
                validate(page, registry)
            }
            val current = pages.filter { it.request == meta }.flatMap { it.groups }.filter { it.status == "ready" }
            if (priorMetadata != current) {
                val view = VortxResourceSnapshot(owner.orEmpty(), "projection-only", 0L, meta, current,
                    registry.associate { it.id to it.transportUrl })
                val root = metadata(view, null, stream, registry, foregroundMovie, preferred?.id)
                detail = EngineState.projectedMetaDetail(root)
                embedded = EngineState.parseStreamGroupArray(root.optJSONArray("metaStreams"), stream.id)
                priorMetadata = current
            }
            val groups = embedded.toMutableList()
            for (page in pages) if (page.request.resource == VortxResourceRequest.Resource.STREAM) for (group in page.groups) {
                groups += rows.getOrPut(group) {
                    EngineState.parseStreamGroupArray(JSONArray().put(entry(group, page.request, registry)), page.request.id)
                }
            }
            return Projection(detail, EngineState.mergeStreamGroups(groups))
        }
    }

    /** A projection container is not a transport receipt. Validate every actual provider receipt first. */
    fun providerDetails(pages: List<VortxResourceSnapshot>, metaRequest: VortxResourceRequest,
                        streamRequest: VortxResourceRequest?, registry: List<VortxResourceAddon>): String {
        require(metaRequest.resource == VortxResourceRequest.Resource.META)
        pages.forEach { page ->
            validate(page, registry)
            require(page.ownerId == pages.first().ownerId && (page.request == metaRequest || page.request == streamRequest))
        }
        fun view(request: VortxResourceRequest): VortxResourceSnapshot = VortxResourceSnapshot(
            pages.firstOrNull()?.ownerId.orEmpty(), "projection-only", 0L, request,
            pages.filter { it.request == request }.flatMap { it.groups },
            pages.flatMap { it.sourceUrls.entries }.associate { it.key to it.value },
        )
        return metaDetails(view(metaRequest), streamRequest?.let(::view), streamRequest, registry)
    }

    fun subtitles(snapshot: VortxResourceSnapshot, registry: List<VortxResourceAddon>): String {
        require(snapshot.request.resource == VortxResourceRequest.Resource.SUBTITLES)
        validate(snapshot, registry)
        return JSONArray(snapshot.groups.map { entry(it, snapshot.request, registry) }).toString()
    }
}
