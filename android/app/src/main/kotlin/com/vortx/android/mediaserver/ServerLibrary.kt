package com.vortx.android.mediaserver

import com.vortx.android.player.PlaybackOwnerToken
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder
import java.util.UUID

/** Shelves are actions created from the signed-in server's reply. No server path, item key,
 *  playback token or external metadata identifier is passed to navigation or saved state. */
internal class ServerShelf(val label: String, val page: suspend (Int) -> ServerPage)
internal class ServerPage(val rows: List<ServerRow>, val next: Int?)
internal class ServerRow(
    val title: String,
    val detail: String,
    val summary: String? = null,
    val shelves: List<ServerShelf> = emptyList(),
)

internal class ServerLibrary(
    private val config: MediaServerConfig,
    private val plexClientId: String,
    private val admitted: () -> Boolean,
    private val refused: (Int) -> Unit,
    private val http: MediaServerHttp = MediaServerHttp(),
) {
    companion object {
        const val PAGE_SIZE = 24

        fun open(id: UUID, viewer: PlaybackOwnerToken, boundary: Long): ServerLibrary? {
            val snapshot = MediaServerRepository.catalogSnapshot()
            val generation = snapshot.generation
            val server = snapshot.configs.singleOrNull { it.id == id } ?: return null
            fun current(): Boolean {
                if (!viewer.isActive || MediaServerRepository.viewer() !== viewer ||
                    MediaServerRepository.configurationBoundary.value != boundary) return false
                val live = MediaServerRepository.catalogSnapshot()
                return live.generation == generation && live.configs.singleOrNull { it.id == id } === server
            }
            if (!current()) return null
            val client = if (server.kind == MediaServerKind.PLEX) MediaServerRepository.plexClientId else ""
            return ServerLibrary(server, client, ::current, {
                MediaServerRepository.refused(id, generation, viewer, it)
            })
        }
    }

    @Volatile private var retired = false

    fun current(): Boolean {
        if (!admitted()) retired = true
        return !retired
    }

    val shelves = when (config.kind) {
        MediaServerKind.PLEX -> listOf(shelf("Libraries") { offset -> plexSections(offset) })
        MediaServerKind.JELLYFIN, MediaServerKind.EMBY -> listOf(
            shelf("Movies") { offset -> items(offset, "Movie") },
            shelf("Series") { offset -> items(offset, "Series") },
        )
    }

    private fun shelf(label: String, read: suspend (Int) -> ServerPage) = ServerShelf(label) { offset ->
        withContext(Dispatchers.IO) {
            require(offset in 0..(Int.MAX_VALUE - PAGE_SIZE))
            check(current() && validServerField(config.apiKey))
            val result = read(offset)
            currentCoroutineContext().ensureActive()
            check(current())
            result
        }
    }

    private suspend fun get(path: String, headers: Map<String, String>): JSONObject {
        val base = checkNotNull(MediaServerResolve.normalizedBase(config.baseUrl))
        val response = http.request("GET", base + path, headers, libraryCurrent = ::current)
        currentCoroutineContext().ensureActive()
        check(current())
        if (response.status == 401 || response.status == 403) {
            retired = true
            refused(response.status)
            requireServerAccess(response.status)
        }
        check(response.status == 200)
        return runCatching { JSONObject(response.body) }.getOrNull() ?: error("Invalid library page")
    }

    private suspend fun items(offset: Int, kind: String): ServerPage {
        check(config.userId.isNotBlank())
        val user = URLEncoder.encode(config.userId, "UTF-8")
        val data = get("/Items?UserId=$user&Recursive=true&IncludeItemTypes=$kind&StartIndex=$offset" +
            "&Limit=$PAGE_SIZE&EnableTotalRecordCount=true&EnableImages=false&Fields=Overview", config.accessHeaders())
        val items = data.getJSONArray("Items")
        val next = nextOffset(items, offset, data, "StartIndex", "TotalRecordCount")
        val rows = entries(items) { item ->
            if (item.opt("Type") != kind || (item.opt("Id") as? String).isNullOrBlank()) return@entries null
            val title = text(item, "Name") ?: return@entries null
            ServerRow(title, details(kind, item, "ProductionYear"), text(item, "Overview", 600))
        }
        return ServerPage(rows, next)
    }

    private suspend fun plex(path: String, offset: Int): JSONObject {
        check(validServerField(plexClientId))
        return get(path, mapOf(
            "X-Plex-Token" to config.apiKey,
            "X-Plex-Client-Identifier" to plexClientId,
            "X-Plex-Product" to PlexClient.PRODUCT,
            "X-Plex-Container-Start" to offset.toString(),
            "X-Plex-Container-Size" to PAGE_SIZE.toString(),
            "Accept" to "application/json",
        )).getJSONObject("MediaContainer")
    }

    private suspend fun plexSections(offset: Int): ServerPage {
        val data = plex("/library/sections", offset)
        val sections = plexArray(data, "Directory")
        val next = nextOffset(sections, offset, data, "offset", "totalSize")
        val rows = entries(sections) { item ->
            val section = number(item, "key") ?: return@entries null
            val kind = item.opt("type") as? String ?: return@entries null
            if (kind != "movie" && kind != "show") return@entries null
            val title = text(item, "title") ?: return@entries null
            ServerRow(title, if (kind == "movie") "Movie library" else "Series library", shelves = listOf(
                shelf("Titles") { start -> plexTitles(section, kind, start) },
                shelf("Collections") { start -> plexCollections(section, kind, start) },
            ))
        }
        return ServerPage(rows, next)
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
                shelf("Titles") { start -> plexTitles(section, kind, start, id) },
            ))
        }, next)
    }

    private suspend fun plexTitles(section: Long, kind: String, offset: Int, collection: Long? = null): ServerPage {
        val path = if (collection == null) "/library/sections/$section/all" else "/library/collections/$collection/items"
        val data = plex(path, offset)
        check(matchesSection(data, section))
        val items = plexArray(data, "Metadata")
        val next = nextOffset(items, offset, data, "offset", "totalSize")
        val rows = entries(items) { item ->
            if (item.opt("type") != kind || !matchesSection(item, section)) return@entries null
            // The collection route has no section in its path. Require a positive membership witness.
            if (collection != null && !data.has("librarySectionID") && !item.has("librarySectionID")) return@entries null
            if (number(item, "ratingKey") == null) return@entries null
            val title = text(item, "title") ?: return@entries null
            ServerRow(title, details(if (kind == "movie") "Movie" else "Series", item, "year"), text(item, "summary", 600))
        }
        return ServerPage(rows, next)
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
