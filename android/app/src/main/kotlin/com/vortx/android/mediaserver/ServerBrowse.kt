package com.vortx.android.mediaserver

import com.vortx.android.model.MediaType
import java.text.Normalizer
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

// Enough for over twelve thousand full-page titles without retaining their descriptions or actions.
internal const val SERVER_BROWSE_PAGE_LIMIT = 512

/** Facts on an admitted title only. Importing history requires a separate playback decision. */
internal class ServerBrowseFacts(
    val genres: List<String> = emptyList(),
    val added: LocalDate? = null,
    val released: LocalDate? = null,
    val played: Boolean? = null,
    val ids: Set<ServerCreditId> = emptySet(),
    val watchAllowed: Boolean = false,
) {
    companion object {
        fun jellyfin(item: JSONObject, type: MediaType, secret: String, watchAllowed: Boolean = false): ServerBrowseFacts {
            val ids = jellyfinIds(item.optJSONObject("ProviderIds"), type, secret)
            return ServerBrowseFacts(
                genres(item.optJSONArray("Genres"), secret) { it as? String },
                date(item.opt("DateCreated")),
                date(item.opt("PremiereDate")),
                if (watchAllowed) item.optJSONObject("UserData")?.opt("Played") as? Boolean else null,
                ids, watchAllowed,
            )
        }

        private fun jellyfinIds(providers: JSONObject?, type: MediaType, secret: String): Set<ServerCreditId> {
            if (providers == null) return emptySet()
            val result = mutableSetOf<ServerCreditId>()
            for (namespace in listOf("tmdb", "imdb")) {
                val values = providers.keys().asSequence().filter { it.equals(namespace, ignoreCase = true) }
                    .map { providers.opt(it) }.distinct().take(2).toList()
                if (values.size > 1) return emptySet()
                val value = values.singleOrNull() as? String ?: continue
                creditId(type, namespace, value, secret)?.let { result.add(it) }
            }
            return result
        }

        fun plex(item: JSONObject, type: MediaType, secret: String, watchAllowed: Boolean = false): ServerBrowseFacts {
            val guids = item.optJSONArray("Guid")
            val ids = sequence {
                yield(item.opt("guid") as? String)
                if (guids != null) for (i in 0 until guids.length()) {
                    yield(guids.optJSONObject(i)?.opt("id") as? String)
                }
            }.filterNotNull().mapNotNull { guid ->
                creditId(type, guid.substringBefore("://"), guid.substringAfter("://", ""), secret)
            }
            val count = if (watchAllowed) item.opt("viewCount") else null
            val added = item.serverAmount("addedAt")?.takeIf { it <= 32_503_680_000L }
            return ServerBrowseFacts(
                genres(item.optJSONArray("Genre"), secret) { (it as? JSONObject)?.opt("tag") as? String },
                added?.let { Instant.ofEpochSecond(it).atZone(ZoneOffset.UTC).toLocalDate() },
                date(item.opt("originallyAvailableAt")),
                (count as? Int)?.takeIf { it >= 0 }?.let { it > 0 },
                unambiguous(ids), watchAllowed,
            )
        }

        private fun date(value: Any?): LocalDate? {
            val raw = value as? String ?: return null
            if (raw.length !in 10..40 || raw[4] != '-') return null
            return runCatching {
                if (raw.length == 10) LocalDate.parse(raw)
                else Instant.parse(raw).atZone(ZoneOffset.UTC).toLocalDate()
            }.getOrNull()?.takeIf { it.year in 1800..2999 }
        }

        private fun genres(raw: JSONArray?, secret: String, name: (Any?) -> String?): List<String> {
            if (raw == null) return emptyList()
            return (0 until minOf(64, raw.length())).mapNotNull { index ->
                name(raw.opt(index))?.trim()?.takeIf { label ->
                    label.length in 1..64 && !label.contains(secret, ignoreCase = true) &&
                        label.none { it.isISOControl() || it in "/\\?#=:" || it in '\u202a'..'\u202e' }
                }
            }.distinctBy(::serverFold)
        }

        private val imdb = Regex("tt[0-9]{1,12}")
        private val tmdb = Regex("[1-9][0-9]{0,9}")
        private fun creditId(type: MediaType, source: String, value: String, secret: String): ServerCreditId? {
            if (secret.isNotEmpty() && value.contains(secret, ignoreCase = true)) return null
            return when {
                source == "imdb" && imdb.matches(value) -> ServerCreditId(type, value)
                source == "tmdb" && tmdb.matches(value) && value.toIntOrNull() != null -> ServerCreditId(type, "tmdb:$value")
                else -> null
            }
        }

        // Multiple distinct identifiers in one namespace leave the title ambiguous.
        private fun unambiguous(ids: Sequence<ServerCreditId>): Set<ServerCreditId> {
            val unique = ids.toSet()
            return if (unique.count { it.id.startsWith("tt") } > 1 || unique.count { it.id.startsWith("tmdb:") } > 1)
                emptySet() else unique
        }
    }
}

internal enum class ServerPlayedFilter { ALL, PLAYED, UNWATCHED, UNKNOWN }
internal enum class ServerDateFilter { ALL, ADDED, RELEASED, ADDED_UNKNOWN, RELEASED_UNKNOWN }

/** Keep unknown genre separate from a genre literally named "Unknown". */
internal data class ServerBrowseFilter(
    val query: String = "",
    val initial: String? = null,
    val genre: String? = null,
    val date: ServerDateFilter = ServerDateFilter.ALL,
    val status: ServerPlayedFilter = ServerPlayedFilter.ALL,
) {
    fun applyTo(rows: List<ServerRow>, today: LocalDate): List<ServerRow> {
        if (this == ServerBrowseFilter()) return rows
        val term = serverFold(query)
        val category = genre?.let(::serverFold)
        val first = today.minusDays(29)
        fun recent(value: LocalDate?) = value != null && value >= first && value <= today
        return rows.filter { row ->
            if (term.isNotEmpty() && !serverFold(row.title).contains(term)) return@filter false
            if (initial != null && serverInitial(row.title) != initial) return@filter false
            val facts = row.facts
            val genres = facts?.genres.orEmpty()
            if (category != null && (if (category.isEmpty()) genres.isNotEmpty()
                else genres.none { serverFold(it) == category })) return@filter false
            val matched = when (status) {
                ServerPlayedFilter.ALL -> true
                ServerPlayedFilter.PLAYED -> facts?.played == true
                ServerPlayedFilter.UNWATCHED -> facts?.played == false
                ServerPlayedFilter.UNKNOWN -> facts?.played == null
            }
            matched && when (date) {
                ServerDateFilter.ALL -> true
                ServerDateFilter.ADDED -> recent(facts?.added)
                ServerDateFilter.RELEASED -> recent(facts?.released)
                ServerDateFilter.ADDED_UNKNOWN -> facts?.added == null
                ServerDateFilter.RELEASED_UNKNOWN -> facts?.released == null
            }
        }
    }
}

private val latinAccents = Regex("(?<=\\p{IsLatin})\\p{M}+")
private fun serverFold(value: String): String {
    val decomposed = Normalizer.normalize(value.trim().uppercase(Locale.ROOT), Normalizer.Form.NFD)
    return Normalizer.normalize(latinAccents.replace(decomposed, ""), Normalizer.Form.NFC)
}

private fun serverInitial(title: String): String {
    val folded = serverFold(title)
    if (folded.isEmpty()) return "#"
    val point = folded.codePointAt(0)
    return if (Character.isLetter(point)) String(Character.toChars(point)) else "#"
}

internal fun serverInitials(rows: List<ServerRow>): List<String> =
    rows.map { serverInitial(it.title) }.distinct().sorted()

internal fun serverGenreChoices(rows: List<ServerRow>): List<String> =
    rows.flatMap { it.facts?.genres.orEmpty() }.distinctBy(::serverFold).sortedBy(::serverFold)

/** Only wire offsets advance paging. The first page of a search retains its origin for Back. */
internal class ServerBrowseCursor private constructor(
    val offset: Int,
    val term: String?,
    val previous: ServerBrowseCursor?,
    val returnTo: ServerBrowseCursor?,
    val pageNumber: Int,
) {
    constructor() : this(0, null, null, null, 1)

    // Retain initials and offsets only. Changing the shelf or search starts an independent index.
    private val visited: MutableMap<Int, List<String>> = previous?.visited ?: linkedMapOf()
    val initials get() = visited.values.flatten().distinct().sorted()

    fun index(page: ServerPage) {
        page.total?.let { total -> visited.keys.removeAll { it >= total } }
        visited.remove(offset)
        if (page.rows.isNotEmpty()) visited[offset] = serverInitials(page.rows)
        if (visited.size > SERVER_BROWSE_PAGE_LIMIT) visited.remove(visited.keys.first())
    }

    fun jumpToInitial(letter: String, page: ServerPage): ServerBrowseCursor? {
        if (letter in serverInitials(page.rows)) return null
        val target = visited.entries.filter { letter in it.value }.minOfOrNull { it.key } ?: return null
        if (target == offset || target >= (page.total ?: Int.MAX_VALUE)) return null
        return ServerBrowseCursor(target, term, this, returnTo, pageNumber + 1)
    }

    fun next(page: ServerPage): ServerBrowseCursor? = page.next?.takeIf { it > offset }
        ?.let { ServerBrowseCursor(it, term, this, returnTo, pageNumber + 1) }

    fun jump(position: String, page: ServerPage): ServerBrowseCursor? {
        val total = page.total ?: return null
        val number = position.toIntOrNull()?.takeIf { it in 1..total } ?: return null
        if (number - 1 == offset || number - 1 > Int.MAX_VALUE - ServerLibrary.PAGE_SIZE) return null
        return ServerBrowseCursor(number - 1, term, this, returnTo, pageNumber + 1)
    }

    fun search(text: String) = ServerBrowseCursor(0, text, null, returnTo ?: this, 1)

    // Screen-local anchors, discarded with the admitted library and never added to saved state.
    var firstVisible = 0
    var scrollOffset = 0
    var focused: Int? = null
}

internal fun validServerSearch(term: String) = term.length in 1..120 && term.isNotBlank() &&
    term.none(Char::isISOControl) && "://" !in term && !term.contains("X-Plex-Token", true) &&
    !term.contains("api_key=", true) && !term.contains("Authorization:", true)
