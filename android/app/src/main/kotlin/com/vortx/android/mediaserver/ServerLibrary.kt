package com.vortx.android.mediaserver

import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.engine.OHJson
import com.vortx.android.model.MediaType
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.UUID

/** Shelves are actions created from the signed-in server's reply. No server path, item key,
 *  playback token or external metadata identifier is passed to navigation or saved state. */
internal class ServerShelf(val label: String, val television: Boolean = false, val archive: ServerShelf? = null,
                           val creditShelf: String? = null,
                           private val search: (suspend (Int, String) -> ServerPage)? = null,
                           val page: suspend (Int) -> ServerPage) {
    val browsable get() = creditShelf != null
    val canSearchServer get() = search != null
    suspend fun read(offset: Int, term: String?): ServerPage =
        if (term == null) page(offset) else checkNotNull(search)(offset, term)
}
internal class LibraryRequestLimited : Exception()
internal class ServerPage(
    val rows: List<ServerRow>,
    val next: Int?,
    val emptyMessage: String = "No available titles or folders on this page.",
    val notice: String? = null,
    val total: Int? = null,
)
internal class ServerRow(
    val title: String,
    val detail: String,
    val summary: String? = null,
    val shelves: List<ServerShelf> = emptyList(),
    val endsAt: Instant? = null,
    val replay: RecordingReplay? = null,
    val openLabel: String = "Open",
    val facts: ServerBrowseFacts? = null,
)

internal class ServerLibrary(
    private val config: MediaServerConfig,
    private val plexClientId: String,
    private val admitted: () -> Boolean,
    private val refused: (Int) -> Unit,
    private val http: MediaServerHttp = MediaServerHttp(),
    private val replayPolicy: (() -> ArchiveReplayPolicy?)? = null,
    private val elapsedMs: () -> Long = { android.os.SystemClock.elapsedRealtime() },
    private val watchEligible: () -> Boolean = { false },
    private val now: () -> Instant = { Instant.now() },
) {
    companion object {
        const val PAGE_SIZE = 24
        private val guid = Regex("[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")

        fun open(id: UUID, viewer: ServerSettingsViewer, boundary: Long, native: NativeCatalogRepository? = null): ServerLibrary? {
            val profiles = ProfileStore.sharedOrNull() ?: return null
            val access = profiles.preparedPlaybackAccess ?: return null
            val roster = profiles.pickerRoster.value ?: return null
            val snapshot = MediaServerRepository.catalogSnapshot()
            val generation = snapshot.generation
            val server = snapshot.configs.singleOrNull { it.id == id } ?: return null
            fun current(): Boolean {
                if (!viewer.current() || profiles.preparedPlaybackAccess !== access ||
                    profiles.pickerRoster.value?.mount !== roster.mount ||
                    MediaServerRepository.configurationBoundary.value != boundary) return false
                val live = MediaServerRepository.catalogSnapshot()
                return live.generation == generation && live.configs.singleOrNull { it.id == id } === server
            }
            if (!current()) return null
            val client = if (server.kind == MediaServerKind.PLEX) MediaServerRepository.plexClientId else ""
            return ServerLibrary(server, client, ::current, {
                MediaServerRepository.refused(id, generation, viewer.owner, it, viewer)
            }, replayPolicy = native?.let { repo ->
                { repo.captureArchiveReplay(roster.account.id, roster.activeID) }
            }, watchEligible = {
                watchProfileEligible(profiles.active, profiles.needsPicker || profiles.pickerRoster.value?.needsSelection != false)
            })
        }
    }

    private val watchAllowed = watchEligible()
    @Volatile private var retired = false

    fun current(): Boolean {
        if (!admitted() || watchEligible() != watchAllowed) retired = true
        return !retired
    }

    val shelves = when (config.kind) {
        MediaServerKind.PLEX -> listOf(
            shelf("Libraries") { offset -> plexSections(offset) },
            shelf("DVR schedule", read = ::plexSchedule),
        )
        MediaServerKind.JELLYFIN, MediaServerKind.EMBY -> buildList {
            add(titleShelf("Movies", "movie") { offset, term -> items(offset, "Movie", term) })
            add(titleShelf("Series", "series") { offset, term -> items(offset, "Series", term) })
            if (config.kind == MediaServerKind.JELLYFIN) {
                add(tvShelf("TV guide", read = ::channels))
                add(tvShelf("Recordings") { recordings(it) })
                add(shelf("Access and limits", read = ::access))
            }
        }
    }

    private fun shelf(label: String, television: Boolean = false, archive: ServerShelf? = null, read: suspend (Int) -> ServerPage) =
        ServerShelf(label, television, archive) { offset -> checkedPage(offset) { read(offset) } }

    private fun titleShelf(label: String, key: String, searchable: Boolean = true,
                           read: suspend (Int, String?) -> ServerPage): ServerShelf {
        val search: (suspend (Int, String) -> ServerPage)? = if (!searchable) null else { offset, term ->
            checkedPage(offset) {
                require(validServerSearch(term) && !term.contains(config.apiKey, ignoreCase = true))
                read(offset, term)
            }
        }
        return ServerShelf(label, creditShelf = key, search = search) { offset -> checkedPage(offset) { read(offset, null) } }
    }

    private suspend fun checkedPage(offset: Int, read: suspend () -> ServerPage) = withContext(Dispatchers.IO) {
        require(offset in 0..(Int.MAX_VALUE - PAGE_SIZE))
        check(current() && validServerField(config.apiKey))
        val result = read()
        currentCoroutineContext().ensureActive()
        check(current())
        result
    }

    /** Called only when a page has won the screen's cancellation and location checks. */
    fun displayed(shelf: ServerShelf, cursor: ServerBrowseCursor, page: ServerPage) {
        val source = shelf.creditShelf ?: return
        val viewer = ServerCreditScope.current() ?: return
        if (!current()) return
        val bucket = if (cursor.term == null) source else "$source:search"
        val ids = page.rows.flatMapTo(mutableSetOf()) { it.facts?.ids.orEmpty() }
        ServerCreditIndex.shared.record(viewer, config.id, bucket, cursor.offset, ids)
    }

    private suspend fun get(path: String, headers: Map<String, String>, optional: Boolean = false,
                            owner: (() -> Boolean)? = null): JSONObject {
        val base = checkNotNull(MediaServerResolve.normalizedBase(config.baseUrl))
        val active = owner ?: ::current
        val response = http.request("GET", base + path, headers, libraryCurrent = active, replay = owner != null)
        currentCoroutineContext().ensureActive()
        check(active())
        // A feature-specific refusal does not revoke the connection's ordinary library access.
        if (optional && response.status == 403) throw MediaServerProviderException.Denied
        if (response.status == 429) throw LibraryRequestLimited()
        if (response.status == 401 || response.status == 403) {
            retired = true
            refused(response.status)
            requireServerAccess(response.status)
        }
        check(response.status == 200)
        // Reject duplicate IDs and history flags before the platform parser can overwrite them.
        OHJson.Obj(response.body.toByteArray(Charsets.UTF_8))
        return runCatching { JSONObject(response.body) }.getOrNull() ?: error("Invalid library page")
    }

    private suspend fun items(offset: Int, kind: String, term: String?): ServerPage {
        check(config.userId.isNotBlank())
        val user = URLEncoder.encode(config.userId, "UTF-8")
        val query = term?.let { "&SearchTerm=" + URLEncoder.encode(it, "UTF-8") }.orEmpty()
        val access = if (config.kind == MediaServerKind.JELLYFIN) ",PlayAccess" else ""
        val data = get("/Items?UserId=$user&Recursive=true&IncludeItemTypes=$kind&StartIndex=$offset" +
            "&Limit=$PAGE_SIZE&EnableTotalRecordCount=true&EnableImages=false&EnableUserData=$watchAllowed" +
            "&Fields=Overview,ProviderIds,Genres,DateCreated$access$query",
            config.accessHeaders(), owner = if (term == null) null else ::current)
        val items = data.getJSONArray("Items")
        val next = nextOffset(items, offset, data, "StartIndex", "TotalRecordCount")
        val duplicates = duplicatedKeys(items) { itemKey(it, "Id") }
        val rows = entries(items) { item ->
            val key = itemKey(item, "Id") ?: return@entries null
            if (key in duplicates || item.opt("Type") != kind || !availableTitle(item, key)) return@entries null
            val title = text(item, "Name") ?: return@entries null
            val type = if (kind == "Movie") MediaType.MOVIE else MediaType.SERIES
            ServerRow(title, details(kind, item, "ProductionYear"), text(item, "Overview", 600),
                facts = ServerBrowseFacts.jellyfin(item, type, config.apiKey, watchAllowed))
        }
        return if (term == null && config.kind == MediaServerKind.JELLYFIN && offset == 0 && items.length() == 0)
            ServerPage(rows, next, "No titles on this page. Open Access and limits to check your server permissions.")
        else ServerPage(rows, next, total = data.opt("TotalRecordCount") as? Int)
    }

    private fun itemKey(item: JSONObject, field: String): String? =
        item.serverId(field)?.let { if (guid.matches(it)) id(it) else it }

    private fun availableTitle(item: JSONObject, key: String): Boolean {
        fun sameUser(row: JSONObject) = !row.has("UserId") || row.opt("UserId") == config.userId ||
            id(config.userId) != null && id(row.opt("UserId")) == id(config.userId)
        if (!sameUser(item)) return false
        item.optJSONObject("UserData")?.let { data ->
            if (!sameUser(data) || data.has("ItemId") && itemKey(data, "ItemId") != key) return false
        }
        if (item.has("PlayAccess") && item.opt("PlayAccess") != "Full") return false
        if (item.opt("LocationType") in setOf("Virtual", "Offline")) return false
        return listOf("IsPlaceHolder", "IsPlaceholder", "IsMissing", "IsVirtualItem").none {
            item.has(it) && item.opt(it) != false
        }
    }

    // Ambiguous identities cannot establish membership. Paging still counts all wire rows.
    private fun <T : Any> duplicatedKeys(items: JSONArray, key: (JSONObject) -> T?): Set<T> =
        (0 until items.length()).mapNotNull { items.optJSONObject(it)?.let(key) }
            .groupingBy { it }.eachCount().filterValues { it > 1 }.keys

    private fun id(value: Any?): String? = (value as? String)?.takeIf(guid::matches)
        ?.replace("-", "")?.lowercase()?.takeUnless { it.all { c -> c == '0' } }

    private suspend fun tvGet(path: String, owner: (() -> Boolean)? = null) =
        get(path, config.accessHeaders() + ("Cache-Control" to "no-cache"), optional = true, owner = owner)

    // A user-requested policy read is informational only. Never infer an active stream count,
    // network location or the cause of a prior playback error from these settings.
    private suspend fun access(offset: Int): ServerPage {
        require(offset == 0)
        val unknown = ServerPage(emptyList(), null, "This server did not confirm your access settings.")
        val user = id(config.userId) ?: return unknown
        val me = try {
            get("/Users/Me", config.accessHeaders(), optional = true)
        } catch (_: MediaServerProviderException.Denied) {
            return ServerPage(emptyList(), null, "The server denied this permissions check. Ask its administrator for help.")
        }
        if (id(me.opt("Id")) != user) return unknown
        val policy = me.optJSONObject("Policy") ?: return unknown
        if (policy.opt("IsDisabled") != false) return unknown
        val device = config.deviceId?.takeIf(::validServerField)
        val deviceNote = when {
            policy.opt("EnableAllDevices") == true && permitsDevice(policy) -> "The account allows all devices."
            policy.opt("EnableAllDevices") == false && device != null && permitsDevice(policy) ->
                "This device is on the approved list."
            device != null && deviceExcluded(me, device) ->
                "No exact device match in the approved list. Ask the server owner to check device access."
            else -> "The server did not confirm device approval."
        }
        val rows = buildList {
            add(ServerRow("Device access", deviceNote))
            when (policy.opt("EnableMediaPlayback")) {
                false -> add(ServerRow("Playback", "Playback is disabled for this account. Ask the server owner to enable it."))
                true -> add(ServerRow("Playback", "The account allows playback. Individual files can still be restricted."))
            }
            when (policy.opt("EnableAllFolders")) {
                false -> add(ServerRow("Libraries", "Only selected libraries are shared. Ask the owner to check any missing library."))
                true -> add(ServerRow("Libraries", "All libraries are shared. Other content restrictions can still apply."))
            }
            (policy.opt("MaxActiveSessions") as? Int)?.takeIf { it > 0 }?.let { limit ->
                add(ServerRow("Active sessions", "Account limit of $limit. If you reach it, sign out on another device."))
            }
            (policy.opt("RemoteClientBitrateLimit") as? Int)?.takeIf { it > 0 }?.let { limit ->
                val mbps = java.math.BigDecimal.valueOf(limit.toLong(), 6).stripTrailingZeros().toPlainString()
                add(ServerRow("Remote bitrate", "The account limit is $mbps Mbps when the server considers you off its local network."))
            }
        }
        return ServerPage(rows, null)
    }

    private fun permitsDevice(policy: JSONObject): Boolean {
        if (!policy.has("EnableAllDevices")) return !policy.has("EnabledDevices")
        val unrestricted = policy.opt("EnableAllDevices") as? Boolean ?: return false
        if (!policy.has("EnabledDevices")) return unrestricted
        val devices = policy.optJSONArray("EnabledDevices") ?: return false
        val device = config.deviceId?.takeIf(::validServerField)
        var matched = false
        for (index in 0 until devices.length()) {
            val allowed = devices.opt(index) as? String ?: return false
            if (allowed.isBlank()) return false
            if (device == allowed) matched = true
        }
        return unrestricted || matched
    }

    // Verify the actual token owner and configured TV service for every explicit page, including
    // a channel held across a permission change. Nothing is fetched when opening Movies or Series.
    private suspend fun tvRefusal(user: String, owner: (() -> Boolean)? = null): String? {
        val me = tvGet("/Users/Me", owner)
        val policy = me.optJSONObject("Policy")
        if (id(me.opt("Id")) != user || policy == null || policy.opt("IsDisabled") != false ||
            policy.opt("EnableLiveTvAccess") != true || !permitsDevice(policy) ||
            owner != null && policy.opt("EnableMediaPlayback") != true) return "Live TV access is unavailable for this account."
        val info = tvGet("/LiveTv/Info", owner)
        val enabled = info.optJSONArray("EnabledUsers")
        if (info.opt("IsEnabled") != true || enabled == null ||
            (0 until enabled.length()).none { id(enabled.opt(it)) == user }) {
            return "This server has no Live TV service available to you."
        }
        return null
    }

    private fun tvShelf(label: String, archive: ServerShelf? = null, read: suspend (Int) -> ServerPage): ServerShelf =
        shelf(label, television = true, archive = archive) { offset ->
            val denied = ServerPage(emptyList(), null, "Live TV access is unavailable for this account.")
            val user = id(config.userId) ?: return@shelf denied
            try {
                tvRefusal(user)?.let { return@shelf ServerPage(emptyList(), null, it) }
                read(offset)
            } catch (_: MediaServerProviderException.Denied) {
                denied
            }
        }

    private suspend fun tvPage(
        path: String,
        offset: Int,
        empty: String,
        filters: String = "",
        row: (JSONObject, String, String) -> ServerRow?,
    ): ServerPage {
        val user = checkNotNull(id(config.userId))
        val data = tvGet("/LiveTv/$path?UserId=$user&StartIndex=$offset&Limit=$PAGE_SIZE" +
            "&EnableImages=false&EnableUserData=false$filters")
        val items = data.getJSONArray("Items")
        val next = nextOffset(items, offset, data, "StartIndex", "TotalRecordCount")
        val seen = mutableSetOf<String>()
        val duplicates = if (path == "Recordings") (0 until items.length()).mapNotNull {
            id(items.optJSONObject(it)?.opt("Id"))
        }.groupingBy { it }.eachCount().filterValues { it > 1 }.keys else emptySet()
        val rows = entries(items) { item ->
            val key = id(item.opt("Id")) ?: return@entries null
            if (key in duplicates) return@entries null
            val title = text(item, "Name") ?: return@entries null
            if (title.startsWith('/') || '\\' in title || title.contains("X-Emby-Token", ignoreCase = true) ||
                title.contains("Authorization:", ignoreCase = true)) return@entries null
            row(item, key, title)?.takeIf { seen.add(key) }
        }
        return ServerPage(rows, next, empty)
    }

    private suspend fun channels(offset: Int): ServerPage {
        // Keep the query window fixed while paging so a programme ending does not move the next offset.
        val from = Instant.ofEpochSecond(now().epochSecond)
        return tvPage("Channels", offset, "No TV channels on this page.", "&AddCurrentProgram=false") { item, key, title ->
            if (item.opt("Type") != "TvChannel") return@tvPage null
            val archive = tvShelf("Recorded programmes") { page -> recordings(page, key) }
            val schedule = tvShelf("Programmes", archive) { page -> programmes(page, key, from) }
            ServerRow(title, "Programme guide", shelves = listOf(schedule))
        }
    }

    private suspend fun programmes(offset: Int, channel: String, from: Instant): ServerPage {
        val until = from.plusSeconds(86_400)
        if (now() >= until) return ServerPage(emptyList(), null, "Guide window ended. Go back and reopen this channel.")
        val format = DateTimeFormatter.ofLocalizedDateTime(FormatStyle.SHORT).withZone(ZoneId.systemDefault())
        return tvPage("Programs", offset, "No current or upcoming programmes on this page.",
            "&ChannelIds=$channel&MinEndDate=$from&MaxStartDate=$until") { item, _, title ->
            if (item.opt("Type") != "Program" || id(item.opt("ChannelId")) != channel) return@tvPage null
            val start = instant(item, "StartDate") ?: return@tvPage null
            val end = instant(item, "EndDate") ?: return@tvPage null
            if (end <= start || end <= now() || end <= from || start >= until) return@tvPage null
            ServerRow(title, "${format.format(start)} to ${format.format(end)}", endsAt = end)
        }
    }

    private fun instant(item: JSONObject, key: String): Instant? =
        (item.opt(key) as? String)?.takeIf { it.length in 20..40 && it[4] == '-' }
            ?.let { runCatching { Instant.parse(it) }.getOrNull() }

    private suspend fun recordings(offset: Int, channel: String? = null): ServerPage {
        val user = checkNotNull(id(config.userId))
        val filters = "&Fields=Etag" + if (channel == null) "" else "&ChannelId=$channel"
        // A listing needs no playback rights. Bind a fresh native owner only if a completed row qualifies.
        val policy by lazy {
            try { replayPolicy?.invoke() }
            catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
            catch (_: Exception) { null }
            catch (_: LinkageError) { null }
        }
        return tvPage("Recordings", offset, "No recordings on this page.", filters) { item, _, title ->
            if (channel != null && id(item.opt("ChannelId")) != channel) return@tvPage null
            // Active captures can appear as Recording, while saved files retain their library type.
            when (item.opt("Type")) {
                "Recording", "Video", "Movie", "Episode" -> Unit
                else -> return@tvPage null
            }
            val state = when (item.opt("Status")) {
                "InProgress" -> "Recording in progress"
                "Completed" -> "Completed recording"
                "Error" -> "Recording failed"
                "Cancelled" -> "Recording cancelled"
                else -> "Recording · Status unavailable"
            }
            val event = RecordedEvent.from(item, user)
            val replay = if (event == null || event.endMs > now().toEpochMilli() ||
                !config.baseUrl.startsWith("https://", ignoreCase = true)) null else policy?.let { authority ->
                RecordingReplay(config, http, event, title, authority, ::current, elapsedMs, { status ->
                    if (status == 401) refused(status)
                }) { owner ->
                    check(tvRefusal(user, owner) == null)
                    val listing = tvGet("/LiveTv/Recordings?UserId=$user&StartIndex=$offset&Limit=$PAGE_SIZE" +
                        "&EnableImages=false&EnableUserData=false$filters", owner)
                    val items = listing.getJSONArray("Items")
                    nextOffset(items, offset, listing, "StartIndex", "TotalRecordCount")
                    val repeated = (0 until items.length()).mapNotNull { items.optJSONObject(it) }
                        .single { id(it.opt("Id")) == event.id }
                    val confirmed = checkNotNull(RecordedEvent.from(repeated, user))
                    check(confirmed == event)
                    val file = tvGet("/Items?UserId=$user&Ids=${event.id}&EnableUserData=false&EnableImages=false" +
                        "&Limit=2&EnableTotalRecordCount=true&Fields=MediaSources,Etag,PlayAccess", owner)
                    confirmed to checkNotNull(confirmed.originalSize(file, user))
                }
            }
            val detail = if (event == null) state else {
                val zone = ZoneId.systemDefault()
                val format = DateTimeFormatter.ofLocalizedDateTime(FormatStyle.SHORT).withZone(zone)
                val station = (item.opt("ChannelName") as? String).serverText(config.apiKey)
                    ?.takeUnless { it.contains("Authorization:", true) || it.contains("X-Emby-Token", true) }
                val interval = listOf(event.startMs, event.endMs).joinToString(" to ") {
                    val point = Instant.ofEpochMilli(it)
                    "${format.format(point)} ${zone.rules.getOffset(point)}"
                }
                listOfNotNull(state, station, interval).joinToString(" · ")
            }
            ServerRow(title, detail, replay = replay)
        }
    }

    private suspend fun plex(path: String, offset: Int, schedule: Boolean = false, searching: Boolean = false): JSONObject {
        check(validServerField(plexClientId))
        val headers = mutableMapOf(
            "X-Plex-Token" to config.apiKey,
            "X-Plex-Client-Identifier" to plexClientId,
            "X-Plex-Product" to PlexClient.PRODUCT,
            "X-Plex-Container-Start" to offset.toString(),
            "X-Plex-Container-Size" to PAGE_SIZE.toString(),
            "Accept" to "application/json",
        )
        if (schedule) headers["Cache-Control"] = "no-cache"
        return get(path, headers, optional = schedule,
            owner = if (searching) ::current else null).getJSONObject("MediaContainer")
    }

    /** The schedule contains requests, not completed files. Never follow guide keys or Part links. */
    private suspend fun plexSchedule(offset: Int): ServerPage {
        val data = try {
            plex("/media/subscriptions/scheduled", offset, schedule = true)
        } catch (_: MediaServerProviderException.Denied) {
            return ServerPage(emptyList(), null, "This account does not have access to the Plex DVR schedule.")
        }
        val items = plexArray(data, "MediaGrabOperation")
        // Some servers return the complete schedule without pagination metadata. Keep each view
        // bounded and recheck the authenticated listing when the viewer requests another page.
        val complete = !data.has("offset") && !data.has("totalSize")
        val first = if (complete) offset else 0
        val limit = minOf(first + PAGE_SIZE, items.length())
        val next = if (complete) limit.takeIf { it < items.length() }
            else nextOffset(items, offset, data, "offset", "totalSize")
        val zone = ZoneId.systemDefault()
        val format = DateTimeFormatter.ofLocalizedDateTime(FormatStyle.SHORT).withZone(zone)
        val rows = (first until limit).mapNotNull { index ->
            val request = items.optJSONObject(index) ?: return@mapNotNull null
            if (request.opt("status") != "scheduled") return@mapNotNull null
            val subscription = number(request, "mediaSubscriptionID") ?: return@mapNotNull null
            val item = request.optJSONObject("Metadata") ?: return@mapNotNull null
            val title = text(item, "title") ?: return@mapNotNull null
            val media = item.optJSONArray("Media")?.takeIf { it.length() == 1 }?.optJSONObject(0) ?: return@mapNotNull null
            if (media.opt("protocol") != "livetv") return@mapNotNull null
            // PMS uses epoch seconds, sometimes encoded as a string. Reject millisecond values.
            fun time(key: String) = number(media, key)?.takeIf { it <= 253_402_300_799L }?.let(Instant::ofEpochSecond)
            val start = time("beginsAt") ?: return@mapNotNull null
            val end = time("endsAt") ?: return@mapNotNull null
            if (end <= start || start <= now()) return@mapNotNull null
            val channel = text(media, "channelIdentifier")?.serverText(config.apiKey)
            val interval = listOf(start, end).joinToString(" to ") { "${format.format(it)} ${zone.rules.getOffset(it)}" }
            val kind = when (item.opt("type")) {
                "episode" -> "show"
                "movie" -> "movie"
                else -> null
            }
            val folders = if (kind == null) emptyList() else listOf(shelf("Recording library") { page ->
                plexRecordingLibrary(subscription, start, kind, page)
            })
            ServerRow(listOfNotNull(text(item, "grandparentTitle"), title).joinToString(" · "),
                listOfNotNull("Scheduled", channel, interval).joinToString(" · "), shelves = folders,
                endsAt = start, openLabel = "Open recording library")
        }
        return ServerPage(rows, next, "No upcoming recordings confirmed on this page.",
            "Upcoming recordings only. Each recording library also contains ordinary titles.")
    }

    /** Resolve the destination only on tap. A rule cannot grant access to a library by itself. */
    private suspend fun plexRecordingLibrary(subscription: Long, start: Instant, kind: String, offset: Int): ServerPage {
        val unavailable = ServerPage(emptyList(), null, "Plex did not confirm this recording library.")
        if (now() >= start) return unavailable
        val data = try {
            plex("/media/subscriptions/$subscription", 0, schedule = true)
        } catch (_: MediaServerProviderException.Denied) {
            return unavailable
        }
        val rule = plexArray(data, "MediaSubscription").takeIf { it.length() == 1 }?.optJSONObject(0)
            ?: return unavailable
        if (number(rule, "key") != subscription || now() >= start) return unavailable
        val section = number(rule, "targetLibrarySectionID") ?: return unavailable
        val page = plexSections(offset, section, kind)
        return if (now() >= start) unavailable else page
    }

    private suspend fun plexSections(offset: Int, destination: Long? = null, expectedKind: String? = null): ServerPage {
        val data = plex("/library/sections", offset)
        val sections = plexArray(data, "Directory")
        val next = nextOffset(sections, offset, data, "offset", "totalSize")
        val target = if (destination == null) null else (0 until sections.length()).mapNotNull { sections.optJSONObject(it) }
            .singleOrNull { number(it, "key") == destination }
        val rows = entries(sections) { item ->
            if (destination != null && (item !== target || item.opt("type") != expectedKind)) return@entries null
            val section = number(item, "key") ?: return@entries null
            val kind = item.opt("type") as? String ?: return@entries null
            if (kind != "movie" && kind != "show") return@entries null
            val title = text(item, "title") ?: return@entries null
            ServerRow(title, if (kind == "movie") "Movie library" else "Series library", shelves = listOf(
                titleShelf("Titles", "$kind:$section") { start, term -> plexTitles(section, kind, start, term = term) },
                shelf("Collections") { start -> plexCollections(section, kind, start) },
            ))
        }
        return if (destination == null) ServerPage(rows, next)
            else ServerPage(rows, next, "No matching recording library on this page.")
    }

    private suspend fun plexCollections(section: Long, kind: String, offset: Int): ServerPage {
        val data = plex("/library/sections/$section/collections", offset)
        check(matchesSection(data, section))
        val items = plexArray(data, "Metadata")
        val next = nextOffset(items, offset, data, "offset", "totalSize")
        return ServerPage(entries(items) { item ->
            if (item.opt("type") != "collection" || !matchesSection(item, section)) return@entries null
            val id = number(item, "ratingKey") ?: return@entries null
            val title = text(item, "title") ?: return@entries null
            ServerRow(title, "Server collection", shelves = listOf(
                titleShelf("Titles", "$kind:$section:$id", searchable = false) { start, _ -> plexTitles(section, kind, start, id) },
            ))
        }, next)
    }

    private suspend fun plexTitles(section: Long, kind: String, offset: Int, collection: Long? = null,
                                   term: String? = null): ServerPage {
        val path = when {
            collection != null -> "/library/collections/$collection/items?includeGuids=1"
            term != null -> "/search?includeGuids=1&query=" + URLEncoder.encode(term, "UTF-8")
            else -> "/library/sections/$section/all?includeGuids=1"
        }
        val data = plex(path, offset, searching = term != null)
        check(matchesSection(data, section))
        val items = plexArray(data, "Metadata")
        val next = nextOffset(items, offset, data, "offset", "totalSize")
        val duplicates = duplicatedKeys(items) { number(it, "ratingKey") }
        val rows = entries(items) { item ->
            if (item.opt("type") != kind || !matchesSection(item, section)) return@entries null
            // A search or collection route has no section in its path. Require positive membership.
            if ((collection != null || term != null) && !data.has("librarySectionID") &&
                !item.has("librarySectionID")) return@entries null
            val ratingKey = number(item, "ratingKey") ?: return@entries null
            if (ratingKey in duplicates || !item.isNull("deletedAt")) return@entries null
            val title = text(item, "title") ?: return@entries null
            val shelves = if (kind == "show") listOf(
                shelf("Episodes") { start -> plexEpisodes(section, ratingKey, start) }
            ) else emptyList()
            val type = if (kind == "movie") MediaType.MOVIE else MediaType.SERIES
            ServerRow(title, details(if (kind == "movie") "Movie" else "Series", item, "year"),
                text(item, "summary", 600), shelves, facts = ServerBrowseFacts.plex(item, type, config.apiKey, watchAllowed))
        }
        return ServerPage(rows, next, total = data.opt("totalSize") as? Int)
    }

    /** Saved DVR programmes live alongside ordinary episodes. A library title is no proof of DVR provenance. */
    private suspend fun plexEpisodes(section: Long, show: Long, offset: Int): ServerPage {
        val data = plex("/library/metadata/$show/allLeaves", offset)
        check(matchesSection(data, section))
        val items = plexArray(data, "Metadata")
        val next = nextOffset(items, offset, data, "offset", "totalSize")
        val rows = entries(items) { item ->
            if (item.opt("type") != "episode" || number(item, "ratingKey") == null ||
                number(item, "grandparentRatingKey") != show || !matchesSection(item, section) ||
                (!data.has("librarySectionID") && !item.has("librarySectionID"))) return@entries null
            val title = text(item, "title") ?: return@entries null
            // Season zero is valid for specials. Section, show and episode keys stay strictly positive.
            val season = if (item.opt("parentIndex")?.toString() == "0") 0L else number(item, "parentIndex")
            val episode = number(item, "index")
            val label = if (season != null && episode != null) "S$season · E$episode" else "Episode"
            ServerRow(title, details(label, item, "year"), text(item, "summary", 600))
        }
        return ServerPage(rows, next, "No matching episodes on this page.")
    }

    private fun plexArray(data: JSONObject, field: String): JSONArray {
        val count = count(data, "size")
        val items = data.optJSONArray(field) ?: if (count == 0 && !data.has(field)) JSONArray() else error("Invalid page")
        check(count == items.length())
        return items
    }

    private fun matchesSection(data: JSONObject, section: Long) =
        !data.has("librarySectionID") || number(data, "librarySectionID") == section

    private fun number(item: JSONObject, key: String) = item.opt(key)?.toString()
        ?.takeIf { it.length in 1..19 && it.first() in '1'..'9' && it.all { c -> c in '0'..'9' } }?.toLongOrNull()

    private fun count(data: JSONObject, key: String): Int {
        val raw = data.opt(key)
        check(raw is Int && raw >= 0)
        return raw
    }

    // Advance by wire rows, including unsupported items. Never fill gaps with results from another shelf.
    private fun nextOffset(items: JSONArray, offset: Int, data: JSONObject, startKey: String, totalKey: String): Int? {
        check(items.length() <= PAGE_SIZE)
        if (offset != 0 || data.has(startKey)) check(count(data, startKey) == offset)
        val end = offset + items.length()
        if (!data.has(totalKey)) return null
        val total = count(data, totalKey)
        check(items.length() == 0 || end <= total)
        return end.takeIf { items.length() > 0 && it < total && it <= Int.MAX_VALUE - PAGE_SIZE }
    }

    private fun entries(items: JSONArray, row: (JSONObject) -> ServerRow?) =
        (0 until items.length()).mapNotNull { index -> items.optJSONObject(index)?.let(row) }

    private fun details(kind: String, item: JSONObject, key: String): String =
        (item.opt(key) as? Int)?.takeIf { it in 1800..2999 }?.let { "$kind · $it" } ?: kind

    private fun text(item: JSONObject, field: String, max: Int = 180): String? =
        (item.opt(field) as? String)?.trim()?.takeIf {
            it.isNotBlank() && !it.contains(config.apiKey, ignoreCase = true) && "://" !in it &&
                !it.contains("X-Plex-Token", ignoreCase = true) && !it.contains("api_key=", ignoreCase = true)
        }?.replace(Regex("\\s+"), " ")?.take(max)
}
