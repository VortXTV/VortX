package com.vortx.android.engine

import com.vortx.android.iptv.liveEvidence
import com.vortx.android.iptv.liveTitleEvidence
import com.vortx.android.iptv.liveAliases
import com.vortx.android.iptv.guideDigest
import com.vortx.android.home.GroupPreview
import com.vortx.android.home.withGroupEvidence
import com.vortx.android.iptv.LiveGuidePolicy
import com.vortx.android.iptv.LivePublicationAccess
import com.vortx.android.model.AddonOrder
import com.vortx.android.model.AuthState
import com.vortx.android.model.Catalog
import com.vortx.android.model.creditText
import com.vortx.android.model.creditRoles
import com.vortx.android.model.roleLabel
import com.vortx.android.model.ContinueSchedule
import com.vortx.android.model.ContinueTiming
import com.vortx.android.model.cwItemIsFinished
import com.vortx.android.model.mergeDiscoverPreviews
import com.vortx.android.model.DiscoverCatalogOption
import com.vortx.android.model.DiscoverFilters
import com.vortx.android.model.DiscoverGenreOption
import com.vortx.android.model.DiscoverTypeOption
import com.vortx.android.model.Episode
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.LibraryFilters
import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.LibraryPortability
import com.vortx.android.model.LibrarySortOption
import com.vortx.android.model.LibraryTypeOption
import com.vortx.android.model.LiveTypes
import com.vortx.android.model.MediaType
import com.vortx.android.model.MediaRelation
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.SearchTitleFacts
import com.vortx.android.model.continueWatchingEpisodeFromVideoIdentity
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.model.StreamSubtitle
import com.vortx.android.profile.ContinueWatchingDedupe
import com.vortx.android.person.CastMember
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.time.Instant

internal sealed interface AuthAttemptOutcome {
    val requestId: String

    data class Succeeded(override val requestId: String) : AuthAttemptOutcome
    data class Failed(override val requestId: String, val message: String) : AuthAttemptOutcome
}

/// Decoders that turn the engine's JSON state (as returned by the engine) into the
/// Android domain models the Compose UI renders. The shapes mirror the Apple `CoreModels` Codable
/// structs exactly (same serde output): `_id`, `posterShape`, snake_case nested keys, and the
/// `Loadable` wrapper `{ "type": "Ready", "content": ... }`.
///
/// All parsing is defensive: malformed or missing fields degrade to empty/null rather than throwing,
/// because engine state can be mid-load (a `Loading` Loadable) when a field is pulled.
internal object EngineState {

    /** Settlement counts for every stream-resource request in `meta_details`. */
    data class StreamLoadProgress(
        val loaded: Int,
        val total: Int,
    )

    /// Parse the `board`/`search` field (a `CatalogsWithExtra`) into UI [Catalog] rows. Each catalog
    /// is `{ request, content: Loadable<[meta]> }`; the engine nests them as `catalogs: [[page]]`
    /// (outer = catalog, inner = pages). We flatten pages and title each row from [titleMap] (the
    /// installed add-ons' real manifest + catalog names, see [parseAddonCatalogTitles]) when a match
    /// exists, falling back to the bare request path otherwise (a still-loading/unofficial catalog).
    fun parseCatalogs(json: String, titleMap: Map<String, String> = emptyMap()): List<Catalog> =
        parseCatalogs(json, titleMap, discover = false)

    internal fun parseHomeCatalogs(
        json: String, limits: Map<String, GroupPreview>, titles: Map<String, String> = emptyMap(),
    ) = parseCatalogs(json, titles, discover = false, homeLimits = limits)

    internal fun parseDiscoverCatalogs(json: String, catalogue: GroupPreview? = null): List<Catalog> =
        parseCatalogs(json, emptyMap(), discover = true, catalogue = catalogue)

    internal fun parseSearchCatalogs(json: String, providers: Map<String, String>): List<Catalog> =
        parseCatalogs(json, providers, discover = false, search = true)

    private fun parseCatalogs(
        json: String, titleMap: Map<String, String>, discover: Boolean, catalogue: GroupPreview? = null, search: Boolean = false,
        homeLimits: Map<String, GroupPreview>? = null,
    ): List<Catalog> {
        val root = json.toJsonObjectOrNull() ?: return emptyList()
        val catalogs = root.optJSONArray("catalogs") ?: return emptyList()
        val rows = mutableListOf<Catalog>()
        for (catalogIdx in 0 until catalogs.length()) {
            val pages = catalogs.optJSONArray(catalogIdx) ?: continue
            val items = mutableListOf<MetaItem>()
            val indices = mutableMapOf<Pair<MediaType, String>, Int>()
            var title: String? = null
            var rowId: String? = null
            // The catalog's declared content type (`request.path.type`), mirroring Apple `CoreBoardRow.type`.
            // Carried onto the row so the Live surface can filter to `LiveTypes.contains(type)` catalogs
            // (tv / channel / events) without inspecting each item.
            var rowType: String? = null
            var pageLoading = false
            for (pageIdx in 0 until pages.length()) {
                val page = pages.optJSONObject(pageIdx) ?: continue
                if (title == null) {
                    val request = page.optJSONObject("request")
                    rowId = catalogRowId(request, catalogIdx)
                    title = titleMap[rowId] ?: catalogTitle(request)
                    rowType = request?.optJSONObject("path")?.optStringOrNull("type")
                }
                if (page.optJSONObject("content")?.optString("type") == "Loading") {
                    pageLoading = true
                }
                val content = page.readyArray("content") ?: continue
                val envelope = page.optJSONObject("content")
                val displayDenied = envelope?.optBoolean("displayDenied") == true
                val searchPageDenied = displayDenied || envelope?.optBoolean("searchDenied") == true
                if (search && searchPageDenied) continue
                // Live entries are already bound to a playlist by the board. General cards
                // travel separately through Search, Discover and other presentation caches.
                val source = if (rowType?.let(LiveTypes::contains) == true) null
                    else page.optJSONObject("request")?.optStringOrNull("base")?.let(::guideDigest)
                // A Home page can narrow its own titles only. Unknown sources cannot seed a public shelf.
                val limits = if (homeLimits == null) catalogue else homeLimits[rowId] ?: GroupPreview(null, null, sensitive = true)
                for (metaIdx in 0 until content.length()) {
                    val raw = content.optJSONObject(metaIdx) ?: continue
                    // Ordinary stations have no movie limits. Retain a provider veto through
                    // projection and pagination so local transfers cannot expose a denied station.
                    val live = LiveTypes.contains(raw.optString("type"))
                    val denied = !discover && (displayDenied || !LivePublicationAccess.catalogItem(raw, live))
                    val searchDenied = (search || homeLimits != null) &&
                        (searchPageDenied || denied || !SearchTitleFacts.visible(raw))
                    if (search && searchDenied) continue
                    val evidence = when {
                        denied -> GroupPreview(null, null, true)
                        !discover && live -> null
                        else -> GroupPreview.from(raw).withinCatalogue(limits)
                    }
                    val item = parseMetaPreview(raw, evidence, discover, source, searchDenied = searchDenied)
                    if (search) {
                        items += item.copy(searchFacts = SearchTitleFacts.read(raw, source, titleMap[rowId]))
                        continue
                    }
                    if (discover) {
                        items += item
                        continue
                    }
                    val first = indices.putIfAbsent(item.type to item.id, items.size)
                    if (first == null) items += item
                    else {
                        // Keep the first display hints. A later page can revoke a limit or a live schedule.
                        val merged = items[first].withGroupEvidence(item)
                        items[first] = if (item.liveScheduleDisabled && !merged.liveScheduleDisabled)
                            merged.copy(liveScheduleDisabled = true) else merged
                    }
                }
            }
            if (items.isNotEmpty()) {
                rows += Catalog(
                    id = rowId ?: "row-$catalogIdx",
                    title = title ?: "Catalog",
                    items = if (discover) mergeDiscoverPreviews(items) else items,
                    engineIndex = catalogIdx,
                    hasNextPage = true,
                    pageLoading = pageLoading,
                    type = rowType,
                )
            }
        }
        return rows
    }

    /**
     * Flatten one search snapshot in engine order and report whether any requested page is unsettled.
     * Search includes loading-only rows and de-duplicates typed titles across providers.
     */
    fun parseSearchUpdate(json: String, requestedEnd: Int): Pair<List<MetaItem>, Boolean> {
        val root = json.toJsonObjectOrNull() ?: return emptyList<MetaItem>() to false
        val selected = root.has("selected") && !root.isNull("selected")
        val catalogs = root.optJSONArray("catalogs") ?: return emptyList<MetaItem>() to false
        val items = mutableListOf<MetaItem>()
        val seen = mutableSetOf<Pair<MediaType, String>>()
        var hasLoadingPages = false

        for (catalogIndex in 0 until catalogs.length()) {
            val pages = catalogs.optJSONArray(catalogIndex) ?: continue
            val wasRequested = catalogIndex <= requestedEnd
            for (pageIndex in 0 until pages.length()) {
                val page = pages.optJSONObject(pageIndex) ?: continue
                val content = page.optJSONObject("content")
                if (
                    selected &&
                    ((content == null && wasRequested) || content?.optString("type") == "Loading")
                ) {
                    hasLoadingPages = true
                }
                val ready = page.readyArray("content") ?: continue
                if (content?.optBoolean("displayDenied") == true || content?.optBoolean("searchDenied") == true) continue
                for (metaIndex in 0 until ready.length()) {
                    val raw = ready.optJSONObject(metaIndex) ?: continue
                    if (!LivePublicationAccess.catalogItem(raw, LiveTypes.contains(raw.optString("type"))) ||
                        !SearchTitleFacts.visible(raw)) continue
                    val item = parseMetaPreview(raw)
                    if (seen.add(item.type to item.id)) items += item
                }
            }
        }
        return items to (selected && hasLoadingPages)
    }

    /// Number of raw catalog slots in the board. Visible rows are not a valid substitute because
    /// disabled, empty, failed, and not-yet-loaded catalogs still occupy stable engine indices.
    fun boardCatalogCount(json: String): Int =
        json.toJsonObjectOrNull()?.optJSONArray("catalogs")?.length() ?: 0

    /// True while any board catalog page is still in the engine's `Loading` state (a request dispatched
    /// but not yet answered). [parseCatalogs] drops a catalog that has no items yet, so a not-yet-answered
    /// live catalog is INVISIBLE in its rows -- the Live surface therefore cannot tell "still widening"
    /// apart from "genuinely empty" from the parsed rows alone. This raw scan gives it that signal, so the
    /// "install a Live TV add-on" nudge only shows once the board has genuinely settled, never mid-widen.
    /// Only actively-loading pages count: an unrequested catalog (content absent) is not "loading".
    fun boardHasLoadingPages(json: String): Boolean {
        val catalogs = json.toJsonObjectOrNull()?.optJSONArray("catalogs") ?: return false
        for (catalogIdx in 0 until catalogs.length()) {
            val pages = catalogs.optJSONArray(catalogIdx) ?: continue
            for (pageIdx in 0 until pages.length()) {
                val page = pages.optJSONObject(pageIdx) ?: continue
                if (page.optJSONObject("content")?.optString("type") == "Loading") return true
            }
        }
        return false
    }

    /// Parse the `discover` field (a `CatalogWithFilters`) into UI [Catalog] rows. Unlike `board` (a
    /// `CatalogsWithExtra` whose `catalogs` is nested `[[page]]`), Discover is a SINGLE selectable rail:
    /// the engine serializes the currently selected catalog's pages as a FLAT `catalog: [page]` array
    /// (each `{ request, content: Loadable<[meta]> }`, mirroring Apple `CoreDiscover.catalog`), plus a
    /// `selectable` block of the type/catalog/extra options the UI can pivot on.
    ///
    /// We flatten the selected catalog's pages into one [Catalog] row, titled from the selected catalog
    /// option's name when present (else the request path, matching the board titling). The row id is the
    /// selected catalog's stable id so the UI can key it. Fail-soft: a missing/`Loading`/empty catalog
    /// yields no row (empty list), never a throw, so Discover degrades to empty rather than crashing.
    fun parseCatalogWithFilters(json: String, titleMap: Map<String, String> = emptyMap()): List<Catalog> {
        val root = json.toJsonObjectOrNull() ?: return emptyList()
        val pages = root.optJSONArray("catalog") ?: return emptyList()
        val selected = selectedCatalog(root.optJSONObject("selectable"))
        val items = mutableListOf<MetaItem>()
        // GROUP 2a fix (device-verified crash: "Discover Load more"): "Load more" appends the NEXT
        // page's `catalog` entry onto this same flattened array (see [EngineActions.loadDiscoverNextPage]
        // / [NativeCatalogRepository.discoverNextPage]'s doc comment -- the engine returns every page
        // loaded so far, not just the new one). Some add-ons legitimately repeat an item across a page
        // boundary (a short catalog padded to the requested page size, or two pages racing on the same
        // underlying skip), which handed [PosterGrid]'s `LazyVerticalGrid` a DUPLICATE `key = { it.id }`
        // -- Compose's lazy list/grid throws `IllegalArgumentException: Key ... was already used` the
        // instant a repeated key is laid out, crashing the app on the very next scroll/recomposition
        // after "Load more" appended the offending page. Dedupe by id HERE, at the single place every
        // page gets flattened into one list, so no caller (Discover today, any future consumer) can ever
        // see a repeated id regardless of which page the duplicate came from.
        var title: String? = null
        var rowId: String? = selected?.second
        for (pageIdx in 0 until pages.length()) {
            val page = pages.optJSONObject(pageIdx) ?: continue
            if (title == null) {
                val request = page.optJSONObject("request")
                rowId = rowId ?: catalogRowId(request, pageIdx)
                // titleMap is keyed by catalogRowId's "base|type|id" format, NOT selectableCatalogId's
                // "catalog|id|type" -- look it up separately from the UI-facing [rowId] so a selected
                // Discover catalog still resolves its real manifest title.
                title = titleMap[catalogRowId(request, pageIdx)] ?: selected?.first ?: catalogTitle(request)
            }
            val content = page.readyArray("content") ?: continue
            for (metaIdx in 0 until content.length()) {
                val raw = content.optJSONObject(metaIdx) ?: continue
                items += parseMetaPreview(raw, GroupPreview.from(raw), discover = true)
            }
        }
        if (items.isEmpty()) return emptyList()
        return listOf(Catalog(id = rowId ?: "discover", title = title ?: "Discover",
            items = mergeDiscoverPreviews(items, byIdOnly = true)))
    }

    /// The selected entry of `selectable.catalogs` (the engine marks exactly one `selected: true`),
    /// returned as `(label, id)` for the Discover row. Each catalog option mirrors Apple
    /// `CoreSelectableCatalog`: `{ catalog, selected, request }`. Null when no option is selected (e.g. a
    /// still-loading selectable), so the caller falls back to the page's own request for the title.
    private fun selectedCatalog(selectable: JSONObject?): Pair<String, String>? {
        val catalogs = selectable?.optJSONArray("catalogs") ?: return null
        for (i in 0 until catalogs.length()) {
            val entry = catalogs.optJSONObject(i) ?: continue
            if (!entry.optBoolean("selected", false)) continue
            val label = entry.optStringOrNull("catalog") ?: catalogTitle(entry.optJSONObject("request"))
            val id = selectableCatalogId(entry)
            return label to id
        }
        return null
    }

    /// Stable id for a selectable catalog, matching Apple `CoreSelectableCatalog.id`
    /// (`"catalog|path.id|path.type"`), so the Discover row keys consistently across selections.
    private fun selectableCatalogId(entry: JSONObject): String {
        val path = entry.optJSONObject("request")?.optJSONObject("path")
        return listOf(
            entry.optString("catalog"),
            path?.optString("id").orEmpty(),
            path?.optString("type").orEmpty(),
        ).filter { it.isNotBlank() }.joinToString("|").ifBlank { "discover" }
    }

    /// Parse the `continue_watching_preview` field (`{ items: [CoreCWItem] }`) into UI [MetaItem]s for
    /// the leading Home rail. Each item mirrors Apple `CoreCWItem`: `_id`, `type`, `name`, `poster`,
    /// a `state` progress block, and `removed`/`temp` library-bookkeeping flags. Removed or finished rows
    /// remain only as terminal identity candidates, so they can suppress stale aliases but are never emitted.
    /// Live groups keep engine order, which the core already supplies most-recent-first.
    fun parseContinueWatching(json: String): List<MetaItem> {
        val root = json.toJsonObjectOrNull() ?: return emptyList()
        val items = root.optJSONArray("items") ?: return emptyList()
        val candidates = mutableListOf<Pair<MetaItem, ContinueWatchingDedupe.Identity>>()
        for (i in 0 until items.length()) {
            val obj = items.optJSONObject(i) ?: continue
            val state = obj.optJSONObject("state")
            val typeRaw = obj.optString("type", "movie")
            val removed = obj.optBoolean("removed", false)
            // Finished-prune backstop, mirroring Apple `CoreCWItem.isFinished` applied in CoreBridge
            // before publishing the rail: the engine keeps any title with `time_offset > 0` (a movie
            // parked at the credits, a marked-watched title, one finished on another device and synced
            // down) in the bucket forever. Retain it as a terminal candidate so the rail matches the reference apps.
            val finished = cwItemIsFinished(
                    type = typeRaw,
                    progress = cwProgressFraction(state),
                    flaggedWatched = state?.optInt("flaggedWatched", 0) ?: 0,
                    timesWatched = state?.optInt("timesWatched", 0) ?: 0,
                )
            val type = MediaType.fromId(typeRaw)
            val videoId = state?.optStringOrNull("video_id") ?: state?.optStringOrNull("videoId")
            val preferredEpisode = continueWatchingEpisodeFromVideoIdentity(type, videoId)
            val activity = state?.optStringOrNull("lastWatched")?.let { raw -> runCatching { Instant.parse(raw).toEpochMilli() }.getOrNull() }
            val timeOffset = state?.optDouble("timeOffset", 0.0) ?: 0.0
            val duration = state?.optDouble("duration", 0.0) ?: 0.0
            val clockedRewind = activity != null && timeOffset == 0.0 && duration.isFinite() && duration > 0 && preferredEpisode != null
            val item = MetaItem(
                liveEvidence = obj.liveTitleEvidence(),
                liveAliases = obj.liveAliases(),
                id = obj.optString("_id").ifEmpty { obj.optString("id") },
                type = type,
                name = obj.optString("name"),
                poster = obj.optStringOrNull("poster"),
                progress = cwProgress(state),
                resumeSeconds = if (clockedRewind) 0.0 else cwResumeSeconds(state),
                preferredEpisode = preferredEpisode,
                continueWatchingActivityAtMillis = activity,
            )
            val freshness = state?.optStringOrNull("lastWatched")?.let { raw ->
                runCatching { Instant.parse(raw).toEpochMilli().toDouble() }.getOrNull()
            }
            // Treat a finished engine row as a terminal state for its alias component. Otherwise an older alias
            // can survive the prune and resurrect the movie/episode the engine just removed from the rail.
            candidates += item.copy(continueTiming = ContinueTiming.from(item, obj, legacy = true)) to ContinueWatchingDedupe.Identity(
                id = item.id,
                type = typeRaw,
                aliases = listOfNotNull(videoId),
                freshness = freshness,
                hasValidProgress = clockedRewind || (timeOffset.isFinite() && timeOffset > 0 &&
                    duration.isFinite() && duration > 0),
                removed = removed || finished,
            )
        }
        return ContinueWatchingDedupe.fold(candidates) { it.second }.map { it.first }
    }

    /**
     * Confirmation-grade decoder. The normal Home decoder above is intentionally fail-soft because engine
     * state can be mid-load; a dismissal confirmation has the opposite contract: uncertainty must roll the
     * optimistic card back. Therefore literal null, malformed JSON, a missing/non-array `items`, or any item
     * whose identity cannot be decoded is a failure rather than an empty list that would falsely prove absence.
     */
    fun parseContinueWatchingStrict(json: String): Result<List<MetaItem>> = runCatching {
        val root = JSONObject(json)
        val items = root.getJSONArray("items")
        for (index in 0 until items.length()) {
            val item = items.getJSONObject(index)
            val id = when {
                item.has("_id") && !item.isNull("_id") -> item.getString("_id")
                item.has("id") && !item.isNull("id") -> item.getString("id")
                else -> throw IllegalArgumentException("Continue Watching item $index is missing id.")
            }
            require(id.isNotBlank() && id != "null") { "Continue Watching item $index has an invalid id." }
            val type = item.getString("type")
            require(MediaType.entries.any { it.id.equals(type, ignoreCase = true) }) {
                "Continue Watching item $index has an invalid media type."
            }
        }
        parseContinueWatching(json)
    }

    /// The raw watch fraction (0f..1f, 0 when unknown) for the finished-prune math -- distinct from
    /// [cwProgress], which returns null (not 0) so the display track can hide. Mirrors Apple
    /// `CoreCWItem.progress`.
    private fun cwProgressFraction(state: JSONObject?): Float {
        if (state == null) return 0f
        val timeOffset = state.optDouble("timeOffset", 0.0)
        val duration = state.optDouble("duration", 0.0)
        if (duration <= 0.0) return 0f
        return (timeOffset / duration).toFloat().coerceIn(0f, 1f)
    }

    /// The saved resume position in whole seconds (`timeOffset` is ms), or null when nothing has been
    /// played into the title. Mirrors Apple `CoreCWItem.resumeSeconds`.
    private fun cwResumeSeconds(state: JSONObject?): Double? {
        val timeOffset = state?.optDouble("timeOffset", 0.0) ?: 0.0
        if (timeOffset <= 0.0) return null
        return timeOffset / 1000.0
    }

    /// Watched fraction (0..1) from a library item's `state` block (`timeOffset`/`duration`, both in
    /// milliseconds -- the same math as Apple `LibraryItem.progress`), or null when unknown/zero so
    /// the PosterCard progress track only draws for genuinely in-progress items.
    private fun cwProgress(state: JSONObject?): Float? {
        if (state == null) return null
        val timeOffset = state.optDouble("timeOffset", 0.0)
        val duration = state.optDouble("duration", 0.0)
        if (duration <= 0.0 || timeOffset <= 0.0) return null
        return (timeOffset / duration).toFloat().coerceIn(0f, 1f)
    }

    /// Parse the `ctx` field's `profile.addons` into a `"<base>|<type>|<id>"` -> `"<add-on> · <catalog>"`
    /// title map, the real (non-placeholder) rail names [parseCatalogs]/[parseCatalogWithFilters] key
    /// against. Mirrors Apple `CoreBridge.catalogTitleMap`: every installed add-on's manifest carries
    /// its own display name plus a name per declared catalog, and the key format matches
    /// [catalogRowId] exactly so a board/discover row looks itself up by the same id it's rendered
    /// under. Falls back silently to an empty map (never throws) so a still-loading/malformed ctx just
    /// means rows keep their bare-path fallback title.
    fun parseAddonCatalogTitles(ctxJson: String): Map<String, String> {
        val root = ctxJson.toJsonObjectOrNull() ?: return emptyMap()
        val addons = root.optJSONObject("profile")?.optJSONArray("addons") ?: return emptyMap()
        val map = mutableMapOf<String, String>()
        for (i in 0 until addons.length()) {
            val addon = addons.optJSONObject(i) ?: continue
            val transportUrl = addon.optStringOrNull("transportUrl") ?: continue
            val manifest = addon.optJSONObject("manifest") ?: continue
            val addonName = manifest.optStringOrNull("name") ?: continue
            val catalogs = manifest.optJSONArray("catalogs") ?: continue
            for (c in 0 until catalogs.length()) {
                val catalog = catalogs.optJSONObject(c) ?: continue
                val type = catalog.optString("type")
                val id = catalog.optString("id")
                val catalogName = catalog.optStringOrNull("name") ?: id
                val key = listOf(transportUrl, type, id).filter { it.isNotBlank() }.joinToString("|")
                if (key.isNotBlank()) map[key] = "$addonName · $catalogName"
            }
        }
        return map
    }

    /// Parse the `ctx` field into the signed-in/out [AuthState] the account screen and Settings
    /// display. `ctx.profile.auth` serializes as an object (`{ key, user }`) when signed in, absent
    /// (or JSON null) when signed out -- the same test Apple `CoreBridge.isLoggedIn` uses. Because the
    /// engine hydrates `profile` from its own persisted storage at construction (mirrors
    /// `stremio-core-web::initialize_runtime`), this reflects a RESTORED sign-in immediately after
    /// the engine returns, with no extra action needed.
    fun parseAuthState(ctxJson: String): AuthState {
        val profile = ctxJson.toJsonObjectOrNull()?.optJSONObject("profile") ?: return AuthState.SignedOut
        val user = profile.optJSONObject("auth")?.optJSONObject("user") ?: return AuthState.SignedOut
        return AuthState.SignedIn(
            email = user.optStringOrNull("email"),
            uid = user.optStringOrNull("_id"),
        )
    }

    /**
     * Stable, non-secret identity for one exact Login request. The core echoes the full auth request in
     * its completion event, so matching this digest binds a result to email + password + login mode
     * instead of letting an older attempt for the same email complete the current one.
     */
    fun authRequestId(email: String, password: String, facebook: Boolean = false): String {
        val digest = MessageDigest.getInstance("SHA-256")
        val canonical = buildString {
            append(email)
            append('\u0000')
            append(password)
            append('\u0000')
            append(facebook)
        }
        return digest.digest(canonical.toByteArray(Charsets.UTF_8)).joinToString("") { byte ->
            "%02x".format(byte.toInt() and 0xff)
        }
    }

    fun tokenAuthRequestId(token: String): String = MessageDigest.getInstance("SHA-256")
        .digest(("LoginWithToken\u0000" + token).toByteArray(Charsets.UTF_8))
        .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    /** Parse only a login result whose serialized auth request carries an exact request identity. */
    fun parseAuthAttemptOutcome(json: String): AuthAttemptOutcome? {
        val event = json.toJsonObjectOrNull() ?: return null
        if (event.optString("name") != "CoreEvent") return null
        val coreEvent = event.optJSONObject("args") ?: return null
        return when (coreEvent.optString("event")) {
            "UserAuthenticated" -> loginRequestId(coreEvent)?.let { AuthAttemptOutcome.Succeeded(it) }
            "Error" -> {
                val args = coreEvent.optJSONObject("args") ?: return null
                val source = args.optJSONObject("source") ?: return null
                if (source.optString("event") != "UserAuthenticated") return null
                val requestId = loginRequestId(source) ?: return null
                val message = args.optJSONObject("error")?.optStringOrNull("message") ?: "Sign-in failed."
                AuthAttemptOutcome.Failed(requestId, message)
            }
            else -> null
        }
    }

    private fun loginRequestId(authEvent: JSONObject): String? {
        val request = authEvent.optJSONObject("args")?.optJSONObject("auth_request") ?: return null
        if (request.optString("type") == "LoginWithToken")
            return request.optStringOrNull("token")?.takeIf { it.isNotBlank() }?.let(::tokenAuthRequestId)
        if (request.optString("type") != "Login") return null
        val email = request.optStringOrNull("email") ?: return null
        val password = request.optStringOrNull("password") ?: return null
        return authRequestId(email, password, request.optBoolean("facebook", false))
    }

    /// Parse a `LibraryWithFilters` (`catalog: [libraryItem]`) into UI [MetaItem]s.
    fun parseLibrary(json: String): List<MetaItem> {
        val root = json.toJsonObjectOrNull() ?: return emptyList()
        val catalog = root.optJSONArray("catalog") ?: return emptyList()
        val items = mutableListOf<MetaItem>()
        for (i in 0 until catalog.length()) {
            catalog.optJSONObject(i)?.let { items += parseLibraryItem(it) }
        }
        return items
    }

    /** Watched whole-title ids from the currently published Library model. */
    fun parseWatchedLibraryIds(json: String): Set<String> {
        val root = json.toJsonObjectOrNull() ?: return emptySet()
        val catalog = root.optJSONArray("catalog") ?: return emptySet()
        val watched = linkedSetOf<String>()
        for (i in 0 until catalog.length()) {
            val item = catalog.optJSONObject(i) ?: continue
            if ((item.optJSONObject("state")?.optInt("timesWatched", 0) ?: 0) <= 0) continue
            item.optString("_id").ifEmpty { item.optString("id") }.takeIf(String::isNotEmpty)?.let(watched::add)
        }
        return watched
    }

    /** Live watched ids from Continue Watching, additive to the persisted library buckets. */
    fun parseWatchedContinueWatchingIds(json: String): Set<String> {
        val root = json.toJsonObjectOrNull() ?: return emptySet()
        val items = root.optJSONArray("items") ?: return emptySet()
        val watched = linkedSetOf<String>()
        for (i in 0 until items.length()) {
            val item = items.optJSONObject(i) ?: continue
            if ((item.optJSONObject("state")?.optInt("timesWatched", 0) ?: 0) <= 0) continue
            item.optString("_id").ifEmpty { item.optString("id") }.takeIf(String::isNotEmpty)?.let(watched::add)
        }
        return watched
    }

    /**
     * Decode the complete persisted playback projection from the engine's live Library model. The engine
     * writes catalog-only watches as temporary entries, so filtering `temp` here would wrongly omit an
     * unsaved title that has real watched/progress state. Conversely a plain saved entry is deliberately
     * excluded unless it has watched ticks or a resume offset. Engine order is retained (most-recent first).
     */
    fun parsePlaybackHistoryStrict(json: String): Result<List<MetaItem>> = runCatching {
        val root = JSONObject(json)
        val catalog = root.getJSONArray("catalog")
        buildList {
            for (index in 0 until catalog.length()) {
                val item = catalog.getJSONObject(index)
                val id = item.optString("_id").ifEmpty { item.optString("id") }
                require(id.isNotBlank() && id != "null") { "Playback history item $index is missing id." }
                val type = item.optString("type", "movie")
                require(MediaType.entries.any { it.id.equals(type, ignoreCase = true) }) {
                    "Playback history item $index has an invalid media type."
                }
                val state = item.optJSONObject("state")
                val watched = (state?.optInt("timesWatched", 0) ?: 0) > 0
                val resumed = (state?.optDouble("timeOffset", 0.0) ?: 0.0) > 0.0
                if (watched || resumed) add(parseLibraryItem(item))
            }
        }
    }

    /// Parse the `meta_details` field into a UI [MetaDetail] plus its grouped [StreamGroup]s. The meta
    /// lives in `metaItems: [{ request, content: Loadable<metaItem> }]` (first Ready wins); streams
    /// live in `streams: [{ request, content: Loadable<[stream]> }]` grouped by the source add-on.
    fun parseMetaDetail(json: String, appliedAddonOrder: List<String> = emptyList()): MetaDetail? {
        val root = json.toJsonObjectOrNull() ?: return null
        return projectedMetaDetail(root, appliedAddonOrder)
    }

    internal fun projectedMetaDetail(root: JSONObject, appliedAddonOrder: List<String> = emptyList()): MetaDetail? {
        val metaItems = root.optJSONArray("metaItems") ?: return null
        // #144: choose the ready meta by the user's applied ADD-ON ORDER, not the engine's raw
        // `profile.addons` order (which a reorder never rewrites). Collect every add-on that returned a
        // ready meta, tagged with its `request.base`, in engine order; [AddonOrder.pickByAddonOrder]
        // picks the earliest in the applied order. With an empty order (Android today, until the sync
        // layer lands) this returns the first ready meta -- byte-identical to the old first-Ready pick,
        // so English/un-reordered accounts are unchanged. Mirrors Apple `CoreMetaDetails.meta`.
        val ready = mutableListOf<AddonOrder.Ready<JSONObject>>()
        for (i in 0 until metaItems.length()) {
            val entry = metaItems.optJSONObject(i) ?: continue
            val readyMeta = entry.readyObject("content") ?: continue
            val base = entry.optJSONObject("request")?.optString("base").orEmpty()
            ready += AddonOrder.Ready(base = base, value = readyMeta)
        }
        val metaObj = AddonOrder.pickByAddonOrder(ready, appliedAddonOrder) ?: return null
        val type = MediaType.fromId(metaObj.optString("type", "movie"))
        val youtube = parseTrailerYouTubeId(metaObj)
        val cast = parseCredits(metaObj, "cast", "actors", "actor")
        val genres = parseGenres(metaObj)
        val provider = ready.singleOrNull { it.value === metaObj }?.base?.takeIf { it.isNotBlank() }?.let(::guideDigest)
        return MetaDetail(
            liveSource = provider,
            numbering = com.vortx.android.model.EpisodeNumbering.from(metaObj, root, provider),
            // A series can contain both open and restricted episodes. Check the chosen row separately.
            queueBlocked = when {
                metaObj.opt("id") !is String || metaObj.opt("type") != type.id -> true
                type == MediaType.SERIES -> !LivePublicationAccess.permitsTitle(metaObj)
                else -> !LivePublicationAccess.metadata(metaObj)
            },
            liveAliases = metaObj.liveAliases(),
            liveEvidence = metaObj.liveTitleEvidence() || metaObj.optJSONArray("videos")?.let { videos ->
                (0 until videos.length()).any { videos.optJSONObject(it)?.liveEvidence() == true }
            } == true,
            id = metaObj.optString("id"),
            type = type,
            name = metaObj.optString("name"),
            poster = metaObj.optStringOrNull("poster"),
            background = metaObj.optStringOrNull("background"),
            logo = metaObj.optStringOrNull("logo"),
            description = metaObj.optStringOrNull("description"),
            releaseInfo = metaObj.optStringOrNull("releaseInfo"),
            runtime = metaObj.optStringOrNull("runtime"),
            // Read the rating from `links` (mirroring Apple `CoreMetaItem.imdbRating`); the engine emits
            // no top-level `imdbRating`, so the old top-level read decoded null every time.
            imdbRating = parseImdbRating(metaObj),
            genres = genres,
            trackFacts = com.vortx.android.model.TrackTitleFacts.from(metaObj, genres),
            cast = cast.map { it.name },
            castCredits = cast,
            directors = parseCredits(metaObj, "director", "directors").map { it.name },
            writers = parseCredits(metaObj, "writer", "writers").map { it.name },
            videos = parseVideos(metaObj),
            continueSchedule = ContinueSchedule.from(metaObj),
            libraryItem = parseLibraryItemInfo(root.optJSONObject("libraryItem")),
            watchedVideoIds = parseWatchedVideoIds(root),
            trailerYouTubeId = youtube,
            directTrailer = com.vortx.android.trailer.DirectTrailer.from(metaObj, type, archiveKeys.keys, youtube),
            relations = parseRelations(metaObj),
            movieVideoId = VortxResourceProjection.movieVideoId(metaObj),
            information = com.vortx.android.model.DetailInformation.selected(metaObj),
            contentAdvisories = com.vortx.android.advisories.ContentAdvisories.selected(metaObj),
            seriesFinaleId = if (type == MediaType.SERIES) metaObj.seriesFinaleId() else null,
        )
    }

    private fun parseRelations(meta: JSONObject): List<MediaRelation> {
        val links = meta.optJSONArray("links") ?: return emptyList()
        return MediaRelation.visible((0 until links.length()).mapNotNull { index ->
            val link = links.optJSONObject(index) ?: return@mapNotNull null
            MediaRelation.parse(
                link.opt("category") as? String ?: return@mapNotNull null,
                link.opt("name") as? String ?: return@mapNotNull null,
                link.opt("url") as? String ?: return@mapNotNull null,
            )
        }, setOf(meta.optString("id")))
    }

    /// Parse `meta_details.libraryItem` (the engine's saved library entry for the OPEN title, a
    /// `LibraryItem` -- see `core/src/model.rs`'s `TvosModel::meta_details_json`) into
    /// [LibraryItemInfo]. Null when the title has never been added/watched (the field is absent, not
    /// an empty object) -- the caller reads that as "not in library, no resume position".
    private fun parseLibraryItemInfo(obj: JSONObject?): LibraryItemInfo? {
        if (obj == null) return null
        val state = obj.optJSONObject("state")
        return LibraryItemInfo(
            id = obj.optStringOrNull("_id"),
            removed = obj.optBoolean("removed", false),
            temp = obj.optBoolean("temp", false),
            // LibraryItemState.video_id keeps its Rust snake_case name in JSON (an explicit
            // `#[serde(rename = "video_id")]` overrides the struct's camelCase default) -- every
            // other field below follows the normal camelCase rule. See stremio-core's
            // `types::library::library_item::LibraryItemState`.
            videoId = state?.optStringOrNull("video_id"),
            timeOffsetMs = state?.optLong("timeOffset", 0L) ?: 0L,
            durationMs = state?.optLong("duration", 0L) ?: 0L,
            timesWatched = state?.optInt("timesWatched", 0) ?: 0,
            flaggedWatched = state?.optInt("flaggedWatched", 0) ?: 0,
        )
    }

    /// Parse `meta_details.watchedVideoIds` -- the per-episode watched set `TvosModel::meta_details_json`
    /// computes from the engine's WatchedBitField and injects into the JSON (the bitfield itself is
    /// `#[serde(skip_serializing)]`, unreadable directly). Absent (an unloaded/movie meta_details) parses
    /// to an empty set, never a throw.
    private fun parseWatchedVideoIds(root: JSONObject): Set<String> {
        val array = root.optJSONArray("watchedVideoIds") ?: return emptySet()
        val out = mutableSetOf<String>()
        for (i in 0 until array.length()) {
            val id = array.optString(i)
            if (id.isNotBlank()) out += id
        }
        return out
    }

    /// Parse the stream source groups for a title, mirroring Apple `CoreMetaDetails.allStreamGroups`:
    /// the meta-EMBEDDED stream groups (`metaStreams`) concatenated with the stream-resource responses
    /// (`streams`), in the engine's own `[metaStreams, streams]` order. Catalog add-ons that serve plain
    /// HTTP/HLS links usually inline them in the meta's videos instead of implementing a separate
    /// `stream` resource, so official clients list `metaStreams` alongside `streams`. Reading only
    /// `streams` made every such add-on show ZERO sources (#122). One [StreamGroup] per exact configured
    /// request base, with meta-embedded rows first and first-seen configuration order retained.
    fun parseStreamGroups(json: String, streamId: String? = null): List<StreamGroup> {
        val root = json.toJsonObjectOrNull() ?: return emptyList()
        // #122: metaStreams FIRST, then the stream-resource groups, matching Apple's concat order. A
        // payload with only `metaStreams` (no `streams`) is now surfaced instead of dropped.
        val groups = parseStreamGroupArray(root.optJSONArray("metaStreams"), streamId) +
            parseStreamGroupArray(root.optJSONArray("streams"), streamId)
        return mergeStreamGroups(groups)
    }

    internal fun mergeStreamGroups(groups: List<StreamGroup>): List<StreamGroup> {
        val result = mutableListOf<StreamGroup>()
        val indexByBase = mutableMapOf<String, Int>()
        val merges = mutableMapOf<String, Pair<MutableList<StreamSource>, MutableSet<StreamSource>>>()
        for (group in groups) {
            // Missing bases cannot establish that two groups came from the same configuration.
            if (group.base.isEmpty()) {
                result += group
                continue
            }
            val index = indexByBase[group.base]
            if (index == null) {
                indexByBase[group.base] = result.size
                result += group
                continue
            }
            // Unique configurations retain their original group/list. Allocate only when lanes collide.
            val (streams, seen) = merges.getOrPut(group.base) {
                val first = result[index].streams
                first.toMutableList() to first.toMutableSet()
            }
            // Preserve the first ready group's repeats; compare later records using full data-class equality.
            for (stream in group.streams) if (seen.add(stream)) streams += stream
        }
        for ((base, merged) in merges) {
            val index = indexByBase.getValue(base)
            result[index] = result[index].copy(streams = merged.first)
        }
        return result
    }

    /**
     * Count settled stream-resource requests without requiring them to contain playable rows. A Ready
     * empty result and an engine error are both settled; only Loading remains outstanding. This lets
     * source selection wait for a remembered provider without confusing "answered with no sources" with
     * "has not answered yet".
     */
    fun parseStreamLoadProgress(json: String, streamId: String? = null): StreamLoadProgress {
        val root = json.toJsonObjectOrNull() ?: return StreamLoadProgress(loaded = 0, total = 0)
        var loaded = 0
        var total = 0
        for (field in listOf("metaStreams", "streams")) {
            val array = root.optJSONArray(field) ?: continue
            for (index in 0 until array.length()) {
                val entry = array.optJSONObject(index) ?: continue
                if (streamId != null && entry.streamRequestId() != streamId) continue
                total += 1
                val type = entry
                    .optJSONObject("content")
                    ?.optString("type")
                    .orEmpty()
                if (type.isNotEmpty() && type != "Loading") loaded += 1
            }
        }
        return StreamLoadProgress(loaded = loaded, total = total)
    }

    /// One pass over a `[{ request, content: Loadable<[stream]> }]` array into [StreamGroup]s, dropping
    /// still-loading/empty entries. Shared by the metaStreams and streams passes so both decode
    /// identically.
    internal fun parseStreamGroupArray(array: JSONArray?, streamId: String?): List<StreamGroup> {
        if (array == null) return emptyList()
        val groups = mutableListOf<StreamGroup>()
        for (i in 0 until array.length()) {
            val entry = array.optJSONObject(i) ?: continue
            if (streamId != null && entry.streamRequestId() != streamId) continue
            val request = entry.optJSONObject("request")
            val addon = addonName(request)
            val transport = request?.opt("base") as? String
            val content = entry.readyArray("content") ?: continue
            val sources = mutableListOf<StreamSource>()
            for (s in 0 until content.length()) {
                content.optJSONObject(s)?.let { sources += parseStream(it, addon, transport, s) }
            }
            if (sources.isNotEmpty()) {
                // base = the add-on's transport URL, the stable identity the per-profile
                // disabled-add-on filter keys on (see [com.vortx.android.model.StreamGroup.base]).
                groups += StreamGroup(addon = addon, streams = sources, base = request?.optString("base").orEmpty())
            }
        }
        return groups
    }

    private fun JSONObject.streamRequestId(): String? =
        optJSONObject("request")?.optJSONObject("path")?.optStringOrNull("id")

    // ---- Discover / Library selectable filters, installed add-ons ----

    /// True once every page of the `discover`/`search`-shaped field's `catalog`/`catalogs` array has
    /// settled (Ready or an engine error -- anything but still `Loading`). Unlike
    /// [parseCatalogWithFilters]'s callers (which historically used "has any items" as their readiness
    /// gate, an acceptable fail-soft tradeoff), this also recognizes a GENUINELY empty result
    /// (a genre filter with zero matches) as settled, so [NativeCatalogRepository.discover] does not
    /// have to ride the full load timeout for a catalog that already answered "nothing here".
    fun discoverCatalogSettled(json: String): Boolean {
        val root = json.toJsonObjectOrNull() ?: return false
        val pages = root.optJSONArray("catalog") ?: return false
        if (pages.length() == 0) return false
        for (i in 0 until pages.length()) {
            val content = pages.optJSONObject(i)?.optJSONObject("content") ?: return false
            if (content.optString("type") == "Loading") return false
        }
        return true
    }

    /// Parse the `discover` field's `selectable` block into the type/catalog/genre chip rows the
    /// Discover screen renders. Each option carries the engine's own `request` verbatim (see
    /// [com.vortx.android.model.DiscoverTypeOption]'s doc) so tapping it re-dispatches EXACTLY what
    /// the engine gave us, mirroring Apple `DiscoverView.typeChips`/`catalogChips`/`genreChips`. Missing/
    /// malformed input degrades to empty lists (never throws): a still-loading discover model has no
    /// selectable yet.
    fun parseDiscoverFilters(json: String): DiscoverFilters {
        val selectable = json.toJsonObjectOrNull()?.optJSONObject("selectable") ?: return DiscoverFilters()
        val types = mutableListOf<DiscoverTypeOption>()
        selectable.optJSONArray("types")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val request = o.optJSONObject("request") ?: continue
                types += DiscoverTypeOption(
                    label = o.optString("type").replaceFirstChar { it.uppercaseChar() }.ifBlank { "All" },
                    selected = o.optBoolean("selected", false),
                    requestJson = request.toString(),
                )
            }
        }
        val catalogs = mutableListOf<DiscoverCatalogOption>()
        selectable.optJSONArray("catalogs")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val request = o.optJSONObject("request") ?: continue
                catalogs += DiscoverCatalogOption(
                    label = o.optStringOrNull("catalog") ?: catalogTitle(request),
                    selected = o.optBoolean("selected", false),
                    requestJson = request.toString(),
                )
            }
        }
        // Genre is one particular "extra" (an add-on-declared filter dimension); mirrors Apple
        // `DiscoverView.genreChips`, which surfaces only the extra literally named "genre" and ignores
        // any other extras the add-on might declare (skip/search are driven elsewhere).
        val genres = mutableListOf<DiscoverGenreOption>()
        selectable.optJSONArray("extra")?.let { arr ->
            for (i in 0 until arr.length()) {
                val extra = arr.optJSONObject(i) ?: continue
                if (!extra.optString("name").equals("genre", ignoreCase = true)) continue
                val options = extra.optJSONArray("options") ?: continue
                for (o in 0 until options.length()) {
                    val option = options.optJSONObject(o) ?: continue
                    val request = option.optJSONObject("request") ?: continue
                    genres += DiscoverGenreOption(
                        label = option.optStringOrNull("value") ?: "Genre",
                        selected = option.optBoolean("selected", false),
                        requestJson = request.toString(),
                    )
                }
            }
        }
        val hasNextPage = selectable.has("nextPage") && !selectable.isNull("nextPage")
        return DiscoverFilters(types = types, catalogs = catalogs, genres = genres, hasNextPage = hasNextPage)
    }

    /// Parse the `library` field's `selectable` block into the type/sort chip rows the Library screen
    /// renders, mirroring Apple's (hypothetical touch) Library filter chips built from the same
    /// `LibraryWithFilters::Selectable`. Fail-soft to empty lists, same contract as
    /// [parseDiscoverFilters].
    fun parseLibraryFilters(json: String): LibraryFilters {
        val selectable = json.toJsonObjectOrNull()?.optJSONObject("selectable") ?: return LibraryFilters()
        val types = mutableListOf<LibraryTypeOption>()
        selectable.optJSONArray("types")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val request = o.optJSONObject("request") ?: continue
                val typeLabel = o.optStringOrNull("type")?.replaceFirstChar { it.uppercaseChar() } ?: "All"
                types += LibraryTypeOption(label = typeLabel, selected = o.optBoolean("selected", false), requestJson = request.toString())
            }
        }
        val sorts = mutableListOf<LibrarySortOption>()
        selectable.optJSONArray("sorts")?.let { arr ->
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                val request = o.optJSONObject("request") ?: continue
                sorts += LibrarySortOption(
                    label = librarySortLabel(o.optString("sort")),
                    selected = o.optBoolean("selected", false),
                    requestJson = request.toString(),
                )
            }
        }
        return LibraryFilters(types = types, sorts = sorts)
    }

    /// Human label for the engine's `Sort` enum (`#[serde(rename_all = "lowercase")]`, see
    /// stremio-core `library_with_filters.rs`).
    private fun librarySortLabel(sort: String): String = when (sort) {
        "lastwatched" -> "Recent"
        "name" -> "A–Z"
        "namereverse" -> "Z–A"
        "timeswatched" -> "Most watched"
        "watched" -> "Watched"
        "notwatched" -> "Unwatched"
        else -> sort.replaceFirstChar { it.uppercaseChar() }
    }

    /// Parse `ctx.profile.addons` (an array of `Descriptor`) into [InstalledAddon]s for the Add-ons
    /// screen, mirroring Apple `CoreDescriptor`. [InstalledAddon.rawDescriptorJson] keeps the exact
    /// engine entry so [EngineActions.uninstallAddon] can echo it back verbatim.
    fun parseInstalledAddons(ctxJson: String): List<InstalledAddon> {
        val addons = ctxJson.toJsonObjectOrNull()?.optJSONObject("profile")?.optJSONArray("addons") ?: return emptyList()
        val out = mutableListOf<InstalledAddon>()
        for (i in 0 until addons.length()) {
            val addon = addons.optJSONObject(i) ?: continue
            val transportUrl = addon.optStringOrNull("transportUrl") ?: continue
            val manifest = addon.optJSONObject("manifest") ?: continue
            val flags = addon.optJSONObject("flags")
            out += InstalledAddon(
                transportUrl = transportUrl,
                name = manifest.optStringOrNull("name") ?: transportUrl,
                logo = manifest.optStringOrNull("logo"),
                description = manifest.optStringOrNull("description"),
                isOfficial = flags?.optBoolean("official", false) ?: false,
                isProtected = flags?.optBoolean("protected", false) ?: false,
                providesStreams = addonDeclaresResource(manifest, "stream"),
                providesMeta = addonDeclaresResource(manifest, "meta"),
                providesSubtitles = addonDeclaresResource(manifest, "subtitles"),
                hasCatalogs = (manifest.optJSONArray("catalogs")?.length() ?: 0) > 0,
                isConfigurable = manifest.optJSONObject("behaviorHints")?.optBoolean("configurable", false) ?: false,
                rawDescriptorJson = addon.toString(),
            )
        }
        return out
    }

    /// True when the manifest declares the named resource. `resources` entries can be either a bare
    /// resource-name string or an object with a `name` field (both are valid Stremio manifest shapes),
    /// mirrors Apple `CoreDescriptor.providesStreams` / `.providesSubtitles`.
    private fun addonDeclaresResource(manifest: JSONObject, resource: String): Boolean {
        val resources = manifest.optJSONArray("resources") ?: return false
        for (i in 0 until resources.length()) {
            val name = when (val entry = resources.opt(i)) {
                is String -> entry
                is JSONObject -> entry.optStringOrNull("name")
                else -> null
            }
            if (name == resource) return true
        }
        return false
    }

    // ---- element parsers ----

    private fun JSONObject.previewRelease(): String? {
        if (opt("type") != "movie" && opt("type") != "series") return null
        for (field in listOf("released", "releaseDate", "releaseInfo")) {
            if (isNull(field)) continue
            val raw = opt(field)
            if (raw is Int && raw in 1000..9999) continue
            val value = (raw as? String)?.trim() ?: return null
            if (value.isEmpty() || value.length == 4 && value.all { it in '0'..'9' }) continue
            return value.takeIf { it.length in 10..40 }
        }
        return null
    }

    /// Mirrors Apple `CoreMeta`: `posterShape`/`logo`/`background` are top-level preview fields, while
    /// `imdbRating`/`genres` are read from `links` (the engine emits no top-level rating/genres for a
    /// preview -- category "imdb" carries the rating in its name, category "Genres" carries each genre).
    private fun parseMetaPreview(
        obj: JSONObject, groupPreview: GroupPreview? = null, discover: Boolean = false, source: String? = null,
        searchDenied: Boolean = false,
    ): MetaItem = MetaItem(
        groupPreview = groupPreview,
        searchDenied = searchDenied,
        liveSource = source,
        liveAliases = obj.liveAliases(),
        liveEvidence = obj.liveTitleEvidence(),
        liveScheduleDisabled = LiveTypes.contains(obj.optString("type")) && LiveGuidePolicy.scheduleDisabled(obj),
        providerNumbers = listOf(obj.opt("channelNumber"), obj.opt("tvg-chno")).mapNotNull { field ->
            when (field) {
                is String -> field.takeIf { it.length in 1..4 && it.all { digit -> digit in '0'..'9' } }
                    ?.toIntOrNull()?.takeIf { it > 0 }
                is Number -> field.toDouble().takeIf { it in 1.0..9999.0 && it == it.toInt().toDouble() }?.toInt()
                else -> null
            }
        }.toSet(),
        id = obj.optString("_id").ifEmpty { obj.optString("id") },
        type = MediaType.fromId(obj.optString("type", "movie")),
        name = obj.optString("name"),
        poster = obj.optStringOrNull("poster"),
        year = obj.optStringOrNull("releaseInfo"),
        previewRelease = obj.previewRelease(),
        discoverFacts = if (discover) groupPreview?.shelfFacts ?: com.vortx.android.model.DiscoverFacts.read(obj) else null,
        description = obj.optStringOrNull("description"),
        posterShape = obj.optStringOrNull("posterShape"),
        logo = obj.optStringOrNull("logo"),
        background = obj.optStringOrNull("background"),
        imdbRating = parseImdbRating(obj),
        genres = parseGenres(obj),
        certificationLabel = parseCertificationLabel(obj),
        previewRuntimeMinutes = parsePreviewRuntimeMinutes(obj),
        previewSeasonCount = parsePreviewSeasonCount(obj),
    )

    /// Mirrors Apple `LibraryView` item state so the Library smart-filter bar (Unwatched / In Progress /
    /// Watched / Short) and the poster watched badges resolve: `watched` from `state.timesWatched > 0` (the
    /// same signal [parseWatchedLibraryIds] uses), `progress` from `state.timeOffset` over `state.duration`
    /// via [cwProgress], and any preview runtime. The old id/type/name/poster projection dropped all three,
    /// leaving those filters permanently inapplicable.
    private fun parseLibraryItem(obj: JSONObject): MetaItem {
        val state = obj.optJSONObject("state")
        return MetaItem(
            liveEvidence = obj.liveTitleEvidence(),
            liveAliases = obj.liveAliases(),
            id = obj.optString("_id").ifEmpty { obj.optString("id") },
            type = MediaType.fromId(obj.optString("type", "movie")),
            name = obj.optString("name"),
            poster = obj.optStringOrNull("poster"),
            watched = (state?.optInt("timesWatched", 0) ?: 0) > 0,
            progress = cwProgress(state),
            previewRuntimeMinutes = parsePreviewRuntimeMinutes(obj),
        )
    }

    /// Parse the SAME `library.catalog` array [parseLibrary] reads, but into the portable export shape
    /// (`LibraryPortability.Item`) instead of a UI [MetaItem]. A separate parse rather than widening
    /// [MetaItem]: the UI projection deliberately carries only what a poster grid draws, and every screen
    /// that reads it would pay for fields only the exporter wants.
    ///
    /// It exists at all because the export needs three fields [parseLibraryItem] drops -- the entry's
    /// `state` (resume position + the in-progress episode) and its `removed` / `temp` bookkeeping flags.
    /// Mirrors Apple `ProfileStore.exportActiveLibraryItems`' engine branch, which reads the same catalog
    /// off `CoreBridge.library` (`CoreCWItem`: `_id`/`type`/`name`/`poster`/`state`/`removed`/`temp`).
    ///
    /// The `removed != true && temp != true` filter is Apple's and is load-bearing, NOT defensive tidying:
    /// a removed entry stays in the engine's bucket flagged `removed`, and a watched-from-catalog marker
    /// is `temp`. Exporting either would put titles the viewer deleted (or never saved) into the file, and
    /// the import on the other side would add them to a real library. "In the library" means neither flag.
    ///
    /// [now] is the export timestamp, stamped on every item: the engine's library entry carries a resume
    /// state but no per-item last-watched clock, so Apple stamps `isoNow()` here too (`lastWatched` orders
    /// the rail and drives the import's last-writer-wins merge).
    fun parseLibraryPortable(json: String, now: String): List<LibraryPortability.Item> {
        val root = json.toJsonObjectOrNull() ?: return emptyList()
        val catalog = root.optJSONArray("catalog") ?: return emptyList()
        val out = mutableListOf<LibraryPortability.Item>()
        for (i in 0 until catalog.length()) {
            val obj = catalog.optJSONObject(i) ?: continue
            if (obj.optBoolean("removed", false) || obj.optBoolean("temp", false)) continue
            val id = obj.optString("_id").ifEmpty { obj.optString("id") }
            if (id.isEmpty()) continue
            // `state` mirrors the engine's `LibraryItemState`; `video_id` keeps its Rust snake_case name in
            // JSON (an explicit serde rename), exactly as [parseLibraryItemInfo] documents for the same
            // struct reached through `meta_details.libraryItem`.
            val state = obj.optJSONObject("state")
            out += LibraryPortability.Item(
                metaId = id,
                // The wire format carries the engine's own type STRING ("movie"/"series"), not the parsed
                // enum: it must round-trip to Apple verbatim, and [MediaType.fromId] coerces an unknown
                // type to MOVIE, which would silently rewrite the id's real type in the exported file.
                type = obj.optString("type", "movie"),
                name = obj.optString("name"),
                poster = obj.optStringOrNull("poster"),
                videoId = state?.optStringOrNull("video_id"),
                timeOffsetMs = (state?.optLong("timeOffset", 0L) ?: 0L).toInt(),
                durationMs = (state?.optLong("duration", 0L) ?: 0L).toInt(),
                lastWatched = now,
                // The engine owns per-episode watched ticks in a WatchedBitField that is not serialized on
                // this field, so it stays empty here -- the same gap Apple's engine branch leaves (it also
                // exports `watchedVideoIds: []`), so the two platforms' exports agree.
                watchedVideoIds = emptyList(),
            )
        }
        return out
    }

    // Keep only a transient veto. Providers may use either casing or snake case in hints.
    private val parentKeys = listOf("series", "title", "parent", "meta", "show").flatMap { listOf("${it}Id", "${it}ID", "${it}_id") }
    private val videoKeys = listOf("videoId", "videoID", "video_id", "episodeId", "episodeID", "episode_id")
    private val partKeys = listOf("partId", "partID", "part_id", "partNumber", "part_number")
    private val specialFlags = listOf("special", "isSpecial", "is_special", "isTrailer", "is_trailer", "isPart", "is_part")
    private val scheduleAliases = listOf("is_live", "is_scheduled", "has_scheduled_videos")

    private fun JSONObject.shuffleOnDemand(): Boolean {
        fun allowed(row: JSONObject) = scheduleAliases.all { row.isNull(it) || row.opt(it) == false }
        return onDemandMetadata() && allowed(this) && optJSONObject("behaviorHints")?.let(::allowed) != false &&
            (isNull("behavior_hints") || optJSONObject("behavior_hints")?.let { it.onDemandMetadata() && allowed(it) } == true)
    }

    private fun JSONObject.shuffleAllowed(parent: String): Boolean {
        val video = opt("id") as? String ?: return false
        fun matches(row: JSONObject, key: String, actual: String) =
            row.isNull(key) || row.opt(key)?.toString()?.toIntOrNull()?.let { it == opt(actual)?.toString()?.toIntOrNull() } == true
        fun allowed(row: JSONObject) = row.onDemandEpisode(parent) &&
            (row.isNull("id") || row.opt("id") == video) &&
            matches(row, "season", "season") && matches(row, "seasonNumber", "season") &&
            matches(row, "season_number", "season") && matches(row, "episode", "episode") &&
            matches(row, "episodeNumber", "episode") && matches(row, "episode_number", "episode") &&
            parentKeys.all { row.isNull(it) || row.opt(it) == parent } &&
            videoKeys.all { row.isNull(it) || row.opt(it) == video } && partKeys.all(row::isNull) &&
            specialFlags.all { row.isNull(it) || row.opt(it) == false } && row.opt("trailer") != true &&
            (!row.has("isReleased") || row.opt("isReleased") == true) &&
            (!row.has("is_released") || row.opt("is_released") == true)
        return shuffleOnDemand() && allowed(this) && optJSONObject("behaviorHints")?.let(::allowed) != false &&
            (isNull("behavior_hints") || optJSONObject("behavior_hints")?.let(::allowed) == true)
    }

    private fun parseVideos(meta: JSONObject): List<Episode> {
        val videos = meta.optJSONArray("videos") ?: return emptyList()
        val series = meta.opt("type") == "series"
        val parent = (meta.opt("id") as? String)?.takeIf { series && meta.shuffleOnDemand() }
        val titleVisible = SearchTitleFacts.visible(meta)
        val out = mutableListOf<Episode>()
        for (i in 0 until videos.length()) {
            val v = videos.optJSONObject(i) ?: continue
            val previewAllowed = titleVisible && SearchTitleFacts.visible(v)
            out += Episode(
                id = v.optString("id"),
                title = v.optStringOrNull("title") ?: "Episode ${v.optInt("episode", i + 1)}",
                season = v.optInt("season", 0),
                episode = v.optInt("episode", 0),
                hasExplicitSeason = v.opt("season")?.toString()?.toIntOrNull() != null,
                hasExplicitEpisode = v.opt("episode")?.toString()?.toIntOrNull() != null,
                shuffleBlocked = series && (parent == null || !v.shuffleAllowed(parent)),
                queueBlocked = !LivePublicationAccess.metadata(v),
                overview = if (previewAllowed) v.optStringOrNull("overview") else null,
                thumbnail = if (previewAllowed) v.optStringOrNull("thumbnail") else null,
                released = v.optStringOrNull("released"),
            )
        }
        return out
    }

    /// Genres come from `links` entries categorized as genre (the engine stops emitting a top-level
    /// `genres` array for previews; `links` is the durable source, matching CoreMetaItem.genres).
    private fun parseGenres(meta: JSONObject): List<String> {
        val links = meta.optJSONArray("links") ?: return emptyList()
        val genres = mutableListOf<String>()
        for (i in 0 until links.length()) {
            val link = links.optJSONObject(i) ?: continue
            val category = link.optString("category").lowercase()
            if (category == "genre" || category == "genres") {
                link.optStringOrNull("name")?.let { genres += it }
            }
        }
        return genres
    }

    /** Best-effort age certification carried by a catalog preview link. */
    private fun parseCertificationLabel(meta: JSONObject): String? = firstLinkName(
        meta,
        setOf("certification", "mpaa", "mpaa rating", "rated", "content rating", "age rating"),
    )

    /** Runtime links accept `92 min`, `1h 32m`, or a bare minute count, matching Apple. */
    private fun parsePreviewRuntimeMinutes(meta: JSONObject): Int? {
        val raw = firstLinkName(meta, setOf("runtime", "duration")) ?: return null
        var total = 0
        var matched = false
        Regex("(\\d+)\\s*([A-Za-z]*)").findAll(raw).forEach { match ->
            val amount = match.groupValues[1].toIntOrNull() ?: return@forEach
            val unit = match.groupValues[2].lowercase()
            total += if (unit.startsWith("h")) amount * 60 else amount
            matched = true
        }
        return total.takeIf { matched && it > 0 }
    }

    private fun parsePreviewSeasonCount(meta: JSONObject): Int? =
        firstLinkName(meta, setOf("season", "seasons"))
            ?.let { Regex("\\d+").find(it)?.value?.toIntOrNull() }
            ?.takeIf { it > 0 }

    private fun firstLinkName(meta: JSONObject, categories: Set<String>): String? {
        val links = meta.optJSONArray("links") ?: return null
        for (index in 0 until links.length()) {
            val link = links.optJSONObject(index) ?: continue
            if (link.optString("category").lowercase() !in categories) continue
            val name = link.optStringOrNull("name")?.trim().orEmpty()
            if (name.isNotEmpty()) return name
        }
        return null
    }

    /// The IMDb rating, read from the first `links` entry categorized (case-insensitively) "imdb" whose
    /// name carries the rating value. Mirrors Apple `CoreMeta.imdbRating` / `CoreMetaItem.imdbRating`
    /// (the engine emits no top-level `imdbRating` for a preview). Null when absent.
    private fun parseImdbRating(meta: JSONObject): String? {
        val links = meta.optJSONArray("links") ?: return null
        for (i in 0 until links.length()) {
            val link = links.optJSONObject(i) ?: continue
            if (link.optString("category").equals("imdb", ignoreCase = true)) {
                link.optStringOrNull("name")?.let { return it }
            }
        }
        return null
    }

    /// The first playable YouTube trailer id, mirroring Apple `CoreMetaItem.trailerYouTubeID`: prefer a
    /// `trailerStreams` entry with a non-empty `ytId`, else a `links` entry categorized "Trailer" whose
    /// name is a youtube.com URL. Null when the meta carries no trailer.
    private fun parseTrailerYouTubeId(meta: JSONObject): String? {
        meta.optJSONArray("trailerStreams")?.let { streams ->
            for (i in 0 until streams.length()) {
                val row = streams.optJSONObject(i) ?: continue
                if (archiveKeys.keys.any(row::has)) continue
                val yt = row.optStringOrNull("ytId")
                if (!yt.isNullOrEmpty()) return yt
            }
        }
        meta.optJSONArray("links")?.let { links ->
            for (i in 0 until links.length()) {
                val link = links.optJSONObject(i) ?: continue
                if (link.optString("category").equals("Trailer", ignoreCase = true)) {
                    val name = link.optStringOrNull("name") ?: continue
                    MetaDetail.youTubeId(name)?.let { return it }
                }
            }
        }
        return null
    }

    // Read only the selected item's display fields. Its IDs and photos never become person actions.
    private fun parseCredits(meta: JSONObject, vararg categories: String): List<CastMember> {
        if (!SearchTitleFacts.visible(meta)) return emptyList()
        val people = linkedMapOf<Pair<String, String?>, CastMember>()
        val cast = "cast" in categories
        fun add(raw: Any?) {
            val row = raw as? JSONObject
            if (row != null && (!SearchTitleFacts.visible(row) ||
                    cast && !com.vortx.android.person.TMDBPersonClient.performance(row))) return
            val name = creditText(row?.opt("name") ?: raw) ?: return
            if (people.size >= 64) return
            val character = if (cast) row?.creditRoles()?.roleLabel() else null
            if (name to character !in people) people[name to character] = CastMember(-(people.size + 1), name, character, null)
        }
        for (key in categories) {
            val raw = meta.opt(key)
            if (raw is JSONArray) {
                for (i in 0 until minOf(128, raw.length())) add(raw.opt(i))
            } else add(raw)
        }
        val links = meta.optJSONArray("links")
        if (links != null) for (i in 0 until minOf(256, links.length())) {
            val row = links.optJSONObject(i) ?: continue
            val category = row.opt("category") as? String ?: continue
            if (category.lowercase() in categories) add(row)
        }
        return people.values.toList()
    }

    private val archiveKeys = mapOf("rarUrls" to "RAR", "zipUrls" to "ZIP", "7zipUrls" to "7z",
        "tgzUrls" to "TGZ", "tarUrls" to "TAR")

    private fun exactNumber(value: Any?): Long? = when (value) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }

    private fun volumeLengths(parts: JSONArray?): List<Long?>? {
        if (parts == null || parts.length() !in 1..128) return null
        val seen = HashSet<String>()
        val lengths = ArrayList<Long?>(parts.length())
        var budget = 65536
        var total = 0L
        for (i in 0 until parts.length()) {
            val part = parts.optJSONArray(i) ?: return null
            if (part.length() !in 1..2) return null
            val handle = part.opt(0) as? String ?: return null
            if (handle.length !in 1..8192 || handle != handle.trim() || handle.any { it.isISOControl() } ||
                !seen.add(handle)) return null
            val bytes = handle.toByteArray().size
            if (bytes > 8192 || bytes > budget) return null
            budget -= bytes
            val length = if (part.length() == 1 || part.isNull(1)) null else exactNumber(part.opt(1)) ?: return null
            if (length != null) {
                if (length <= 0 || total > Long.MAX_VALUE - length) return null
                total += length
            }
            lengths += length
        }
        return lengths
    }

    private fun archiveSource(obj: JSONObject, addon: String, ordinal: Int, key: String): StreamSource {
        val lengths = volumeLengths(obj.optJSONArray(key))
        val member = exactNumber(obj.opt("fileIdx"))?.takeIf { it in 0..65535 }?.toInt()
        val hint = obj.optJSONObject("behaviorHints")?.optJSONObject("vortx")
        val conflicting = hint != null && !hint.isNull("fileIdx") &&
            (member == null || exactNumber(hint.opt("fileIdx")) != member.toLong())
        val reason = when {
            conflicting || archiveKeys.keys.any { it != key && obj.has(it) } ||
                listOf("url", "infoHash", "ytId", "externalUrl", "nzbUrl", "nzbUrls").any { !obj.isNull(it) } ->
                "The source gives conflicting archive details."
            lengths == null -> "The archive parts are missing or invalid."
            (!obj.isNull("fileIdx") && member == null) ||
                (!obj.isNull("fileMustInclude") && obj.optJSONArray("fileMustInclude")?.length() != 0) ->
                "The requested archive filter or file number is unsupported."
            key == "rarUrls" || key == "7zipUrls" -> "This player cannot open archive members."
            else -> "This archive format is unsupported."
        }
        return StreamSource(id = "archive:$ordinal:$key", addon = addon, title = "${archiveKeys.getValue(key)} archive",
            liveEvidence = obj.liveEvidence(), liveAliases = obj.liveAliases(),
            description = "Unavailable · $reason", archive = StreamSource.Archive(ordinal, member, lengths.orEmpty()))
    }

    // Some add-ons append a raw release name to the media path. Quote only those characters
    // that stop URI parsing. Preserve the original escapes, signature and add-on handle.
    private fun playbackAddress(raw: String): String {
        if (' ' !in raw && '[' !in raw && ']' !in raw) return raw
        val start = when {
            raw.startsWith("https://", ignoreCase = true) -> 8
            raw.startsWith("http://", ignoreCase = true) -> 7
            else -> return raw
        }
        val end = raw.indexOfAny(charArrayOf('?', '#'), start).takeIf { it >= 0 } ?: raw.length
        val path = raw.indexOf('/', start)
        if (path !in start until end) return raw
        val quoted = raw.substring(path, end).replace(" ", "%20").replace("[", "%5B").replace("]", "%5D")
        val result = raw.substring(0, path) + quoted + raw.substring(end)
        return result.takeIf { runCatching { !java.net.URI(it).host.isNullOrBlank() }.getOrDefault(false) } ?: raw
    }

    private fun parseStream(obj: JSONObject, addon: String, transport: String?, ordinal: Int): StreamSource {
        // Even null or malformed declarations veto all competing routes before transport decoding.
        archiveKeys.keys.firstOrNull(obj::has)?.let { return archiveSource(obj, addon, ordinal, it) }
        val url = obj.optStringOrNull("url")
        val infoHash = obj.optStringOrNull("infoHash")
        val externalUrl = obj.optStringOrNull("externalUrl")
        val ytId = obj.optStringOrNull("ytId")
        val nzbUrl = obj.optStringOrNull("nzbUrl")
        val nzbUrls = com.vortx.android.usenet.NativeNzbInputs.mirrors(nzbUrl,
            com.vortx.android.usenet.NativeNzbInputs.strings(obj, "nzbUrls"))
        val usenetServers = com.vortx.android.usenet.NativeNzbInputs.servers(
            com.vortx.android.usenet.NativeNzbInputs.strings(obj, "servers"))
        val fileIdx = if (obj.has("fileIdx") && !obj.isNull("fileIdx")) {
            if (nzbUrls.isEmpty()) obj.optInt("fileIdx") else {
                val number = obj.opt("fileIdx") as? Number ?: throw IllegalArgumentException("Invalid NZB file index")
                val exact = try { java.math.BigDecimal(number.toString()).intValueExact() }
                    catch (_: Exception) { throw IllegalArgumentException("Invalid NZB file index") }
                require(exact >= 0) { "Invalid NZB file index" }; exact
            }
        } else null
        // isTorrent mirrors Apple `CoreStream.isTorrent` (`url == nil && infoHash != nil && nzbUrl ==
        // nil`) so a USENET stream (`.nzb`, no url) is classified as usenet, never torrent.
        val isTorrent = url == null && infoHash != null && nzbUrls.isEmpty()
        val behaviorHints = obj.optJSONObject("behaviorHints")
        // Stable id matching CoreStream.id: (url|externalUrl|infoHash|nzbUrl) + "#" + name + description.
        val handle = url ?: externalUrl ?: nzbUrls.firstOrNull() ?: infoHash ?: "?"
        val name = obj.optStringOrNull("name")
        // Many add-ons (Debridio, Torrentio-style debrid add-ons) still put the file name, size and seeders in
        // the older `title` field; Stremio reads it as the description, and so do we (Apple `CoreStream`).
        val description = obj.optStringOrNull("description") ?: obj.optStringOrNull("title")
        return StreamSource(
            id = handle + "#" + (name ?: "") + (description ?: ""),
            addon = addon,
            title = name ?: description ?: addon,
            description = description,
            quality = null,
            isTorrent = isTorrent,
            url = url?.let(::playbackAddress),
            ytId = ytId,
            infoHash = infoHash,
            fileIdx = fileIdx,
            externalUrl = externalUrl,
            nzbUrl = nzbUrl,
            nzbUrls = nzbUrls,
            usenetServers = usenetServers,
            usenetKnownHash = parseUsenetKnownHash(obj),
            fileMustInclude = obj.optStringOrNull("fileMustInclude"),
            vortxProvider = obj.optStringOrNull("vortxProvider"),
            bingeGroup = behaviorHints?.optStringOrNull("bingeGroup"),
            filename = behaviorHints?.optStringOrNull("filename"),
            videoHash = behaviorHints?.optStringOrNull("videoHash"),
            videoSize = behaviorHints?.optStringOrNull("videoSize")?.toLongOrNull(),
            notWebReady = if (behaviorHints != null && behaviorHints.has("notWebReady")) {
                behaviorHints.optBoolean("notWebReady")
            } else {
                null
            },
            requestHeaders = parseProxyRequestHeaders(behaviorHints),
            streamSubtitles = streamSubtitles(obj, transport, behaviorHints),
            liveEvidence = obj.liveEvidence(), liveAliases = obj.liveAliases(),
        ).withDeclaredIndex(if (obj.opt("infoHash") is String) obj.opt("fileIdx") else null)
    }

    private val subtitleLanguage = Regex("[a-zA-Z]{2,3}([-_][a-zA-Z0-9]{2,8}){0,3}")

    private fun directCaptionUrl(raw: String?): java.net.URI? {
        if (raw.isNullOrEmpty() || raw.length > 4096 || raw.toByteArray().size > 4096) return null
        val url = runCatching { java.net.URI(raw) }.getOrNull() ?: return null
        val host = url.host?.lowercase() ?: return null
        if (!url.scheme.equals("https", true) || url.rawUserInfo != null || url.port != -1 ||
            url.rawQuery != null || url.rawFragment != null || '.' !in host || !host.last().isLetter() ||
            listOf(".localhost", ".local", ".internal", ".lan", ".home.arpa").any(host::endsWith)) return null
        return url
    }

    /** Keep plain files supplied with this direct stream separate from preloaded and castable tracks. */
    private fun streamSubtitles(stream: JSONObject, transport: String?, hints: JSONObject?): List<StreamSubtitle> {
        val rows = stream.optJSONArray("subtitles") ?: return emptyList()
        if (transport.isNullOrBlank() ||
            listOf("infoHash", "nzbUrl", "nzbUrls", "servers", "externalUrl", "ytId", "vortxProvider", "headers",
                "requestHeaders", "proxyHeaders", "drm", "drmInfo", "license", "licenseUrl")
                .any { stream.has(it) || hints?.has(it) == true }) return emptyList()
        val media = directCaptionUrl(stream.opt("url") as? String) ?: return emptyList()
        if (media.path.substringAfterLast('.').lowercase() !in setOf("mp4", "m4v", "mov", "mkv", "webm")) return emptyList()
        val installation = StreamSubtitle.installation(transport)
        val ids = mutableSetOf<String>()
        val urls = mutableSetOf<String>()
        val result = mutableListOf<StreamSubtitle>()
        for (index in 0 until minOf(rows.length(), 512)) {
            val row = rows.optJSONObject(index) ?: continue
            if (row.has("headers") || row.has("requestHeaders") || row.has("proxyHeaders")) continue
            val raw = row.opt("url") as? String ?: continue
            val file = directCaptionUrl(raw) ?: continue
            if (!media.host.equals(file.host, true) || media.path == file.path || file.path.substringAfterLast('/').isEmpty()) continue
            val language = row.opt("lang") as? String ?: continue
            if (language.length > 35 || !subtitleLanguage.matches(language)) continue
            val id = row.opt("id") as? String ?: raw
            if (id.isEmpty() || id.length > 4096 || id.toByteArray().size > 4096 || id in ids || raw in urls) continue
            val label = sequenceOf("label", "name", "subtitleFileName").mapNotNull { row.opt(it) as? String }
                .firstOrNull { text -> text.isNotBlank() && text.length <= 128 && text.toByteArray().size <= 128 &&
                    text.none { it.isISOControl() || it in "/\\?@=" || it.category == CharCategory.FORMAT } }
            ids.add(id)
            urls.add(raw)
            result.add(StreamSubtitle(id, raw, language, label, row.opt("forced") == true, installation))
            if (result.size == 48) break
        }
        return result
    }

    /// Read the first authoritative NZB md5 marker from the stream's `sources` array. Torrent trackers
    /// share that array, so only the dedicated `usenethash:` prefix is consumed and [StreamSource.infoHash]
    /// remains torrent-only provenance.
    private fun parseUsenetKnownHash(obj: JSONObject): String? {
        val sources = obj.optJSONArray("sources") ?: return null
        for (index in 0 until sources.length()) {
            val marker = sources.optString(index)
            if (!marker.startsWith(USENET_HASH_PREFIX)) continue
            return marker.removePrefix(USENET_HASH_PREFIX).trim().lowercase().ifEmpty { null }
        }
        return null
    }

    /// `behaviorHints.proxyHeaders.request` -> the per-stream HTTP request headers some add-ons declare
    /// (a CDN behind them 403s without the given Referer / User-Agent). Only the `request` map is
    /// consumed: `response` headers are a server-proxy instruction with no client-side meaning here.
    /// Fail-soft: absent / malformed hints, or non-string values, yield an empty map, leaving every
    /// other stream exactly as before. Mirrors Apple `CoreStream.requestHeaders`.
    private fun parseProxyRequestHeaders(behaviorHints: JSONObject?): Map<String, String> {
        val request = behaviorHints?.optJSONObject("proxyHeaders")?.optJSONObject("request") ?: return emptyMap()
        val out = mutableMapOf<String, String>()
        for (key in request.keys()) {
            val value = request.optStringOrNull(key) ?: continue
            if (key.isNotBlank()) out[key] = value
        }
        return out
    }

    // ---- request -> human label helpers ----

    private fun catalogTitle(request: JSONObject?): String {
        val path = request?.optJSONObject("path") ?: return "Catalog"
        val id = path.optString("id").replaceFirstChar { it.uppercaseChar() }
        val type = path.optString("type").replaceFirstChar { it.uppercaseChar() }
        return listOf(id, type).filter { it.isNotBlank() }.joinToString(" ").ifBlank { "Catalog" }
    }

    private fun catalogRowId(request: JSONObject?, fallbackIndex: Int): String {
        val path = request?.optJSONObject("path") ?: return "row-$fallbackIndex"
        val base = request.optString("base")
        return listOf(base, path.optString("type"), path.optString("id"))
            .filter { it.isNotBlank() }
            .joinToString("|")
            .ifBlank { "row-$fallbackIndex" }
    }

    private fun addonName(request: JSONObject?): String {
        val base = request?.optString("base").orEmpty()
        // The base is the add-on's transport URL; show its host as a stable, human-ish label until a
        // manifest-name lookup is wired (CoreBridge resolves the manifest name; the preview shows host).
        return runCatching { java.net.URI(base).host ?: base }.getOrDefault(base).ifBlank { "Source" }
    }

    // ---- JSON helpers ----

    private fun String.toJsonObjectOrNull(): JSONObject? =
        runCatching { JSONObject(this) }.getOrNull()

    /// Unwrap a `Loadable<[T]>` JSON value at [key] (`{ "type": "Ready", "content": [...] }`),
    /// returning the inner array only when Ready.
    private fun JSONObject.readyArray(key: String): JSONArray? {
        val loadable = optJSONObject(key) ?: return null
        if (loadable.optString("type") != "Ready") return null
        return loadable.optJSONArray("content")
    }

    /// Unwrap a `Loadable<T>` JSON object at [key], returning the inner object only when Ready.
    private fun JSONObject.readyObject(key: String): JSONObject? {
        val loadable = optJSONObject(key) ?: return null
        if (loadable.optString("type") != "Ready") return null
        return loadable.optJSONObject("content")
    }

    /// Like `optString` but returns null (not "") for missing or JSON-null values, so optional UI
    /// fields stay genuinely absent.
    private fun JSONObject.optStringOrNull(key: String): String? {
        if (!has(key) || isNull(key)) return null
        return optString(key).ifBlank { null }
    }

    private const val USENET_HASH_PREFIX = "usenethash:"
}
