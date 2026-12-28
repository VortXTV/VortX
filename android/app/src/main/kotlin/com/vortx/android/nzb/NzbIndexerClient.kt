package com.vortx.android.nzb

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.xml.sax.Attributes
import org.xml.sax.EntityResolver
import org.xml.sax.InputSource
import org.xml.sax.helpers.DefaultHandler
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URI
import java.net.URLEncoder
import java.net.URL
import java.util.Locale
import javax.xml.parsers.SAXParserFactory
import kotlin.coroutines.coroutineContext

internal fun NzbIndexerConfig.hasSupportedId(search: NzbSearch): Boolean {
    val support = searchPlan?.support ?: return false
    return if (search.isEpisode) support.episodeId && NzbSearch.imdbDigits(search.seriesImdbId) != null
    else support.movieId && NzbSearch.imdbDigits(search.movieImdbId) != null
}

// A download quota (501), unsupported search type (203), timeout or empty result cannot pause searches.
private fun Throwable?.refusesSearch() = this === NzbFailure.HttpRefused ||
    this is NzbFailure.Api && code in setOf(100, 101, 102, 500, 910)

/** BOTH can return a useful ID result and an explicit refusal on its title leg. */
internal class NzbSearchReport(val result: Result<List<NzbRelease>>,
    val refused: Boolean = result.exceptionOrNull().refusesSearch(), val quota: NzbQuota? = null)

/** Small, bounded Newznab RSS client. Request URLs with the API key are never returned or logged. */
internal class NzbIndexerClient(
    private val clock: () -> Long,
    private val transport: NzbTransport,
) {
    constructor(transport: NzbTransport = UrlConnectionNzbTransport) :
        this({ System.nanoTime() / 1_000_000L }, transport)

    suspend fun search(
        config: NzbIndexerConfig, apiKey: String, search: NzbSearch, isCurrent: () -> Boolean = { true },
    ): Result<List<NzbRelease>> = searchReport(config, apiKey, search, isCurrent).result

    suspend fun searchReport(
        config: NzbIndexerConfig, apiKey: String, search: NzbSearch, isCurrent: () -> Boolean,
    ): NzbSearchReport {
        var quota: NzbQuota? = null
        fun observed(response: NzbHttpResponse): Response {
            response.quota?.let { quota = it }
            return decodeResponse(response)
        }
        return try {
            require(config.isValidMetadata() && apiKey.isNotBlank() && search.isValid())
            val endpoint = NzbIndexerEndpointPolicy.validate(config.endpoint).getOrThrow()
            val mode = config.searchPlan?.mode ?: NzbSearchMode.AUTO
            val hasId = config.hasSupportedId(search)
            val auto = mode == NzbSearchMode.AUTO
            val titleAllowed = config.searchPlan?.support?.title != false
            fun matching(rows: List<NzbRelease>, allowUnmarked: Boolean = false) = if (!search.isEpisode) rows else rows.filter {
                matchesEpisode(it.title, requireNotNull(search.season), requireNotNull(search.episode), allowUnmarked)
            }
            suspend fun send(target: URI, deadline: Long? = null): Response {
                coroutineContext.ensureActive()
                if (!isCurrent()) throw NzbFailure.Transport
                if (deadline == null) return observed(transport.fetch(target, TIMEOUT_MS))

                // A conflicting list cannot buy another full timeout while source selection waits.
                val remaining = (deadline - clock()).coerceAtMost(TIMEOUT_MS.toLong())
                if (remaining <= 0) throw NzbFailure.Transport
                val response = withTimeoutOrNull(remaining) {
                    transport.fetch(target, remaining.toInt())
                } ?: throw NzbFailure.Transport
                if (clock() >= deadline) throw NzbFailure.Transport
                return observed(response)
            }
            var releases = emptyList<NzbRelease>()
            var refused = false
            var useTitle = mode == NzbSearchMode.TITLE || mode == NzbSearchMode.BOTH
            var retryDeadline: Long? = null
            if (auto || (mode != NzbSearchMode.TITLE && hasId)) {
                val typed = request(endpoint, apiKey, search, fallback = false, idOnly = !auto)
                val started = clock()
                when (val primary = send(typed)) {
                    is Response.Releases -> {
                        releases = matching(primary.releases, allowUnmarked = auto)
                        // Retry only when every usable episode row explicitly conflicts.
                        if (auto && titleAllowed && search.isEpisode && primary.releases.isNotEmpty() && releases.isEmpty()) {
                            retryDeadline = started + TIMEOUT_MS
                            useTitle = true
                        }
                    }
                    is Response.Error -> {
                        // Only an unavailable optional function permits falling back to text.
                        if (primary.code != 203 || !titleAllowed || mode == NzbSearchMode.ID) throw NzbFailure.Api(primary.code)
                        useTitle = true
                    }
                }
            }
            if (useTitle) {
                val fallback = request(endpoint, apiKey, search, fallback = true)
                try {
                    when (val response = send(fallback, retryDeadline)) {
                        is Response.Releases -> {
                            val text = matching(response.releases)
                            releases = if (mode == NzbSearchMode.BOTH) (releases + text).distinctBy { it.enclosureUrl } else text
                        }
                        is Response.Error -> throw NzbFailure.Api(response.code)
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    if (releases.isEmpty()) throw error
                    refused = error.refusesSearch()
                }
            }
            NzbSearchReport(Result.success(releases.take(MAX_RESULTS)), refused, quota)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Throwable) {
            NzbSearchReport(Result.failure(error), quota = quota)
        }
    }

    internal fun request(endpoint: URI, apiKey: String, search: NzbSearch, fallback: Boolean, idOnly: Boolean = false): URI {
        require(apiKey.isNotBlank() && search.isValid())
        val endpoint = NzbIndexerEndpointPolicy.validate(endpoint).getOrThrow()
        val params = linkedMapOf("limit" to MAX_RESULTS.toString(), "o" to "xml", "apikey" to apiKey)
        if (fallback) {
            params["t"] = "search"
            params["q"] = if (search.isEpisode) search.title + " S%02dE%02d".format(Locale.ROOT, search.season, search.episode) else search.title
        } else if (search.isEpisode) {
            params["t"] = "tvsearch"
            if (!idOnly) params["q"] = search.title
            NzbSearch.imdbDigits(search.seriesImdbId)?.let { params["imdbid"] = it }
            params["season"] = "S%02d".format(Locale.ROOT, search.season)
            params["ep"] = search.episode.toString()
        } else {
            params["t"] = "movie"
            if (!idOnly) params["q"] = search.title
            NzbSearch.imdbDigits(search.movieImdbId)?.let { params["imdbid"] = it }
            if (!idOnly) search.year?.let { params["year"] = it.toString() }
        }
        val query = params.entries.joinToString("&") { (key, value) -> "${encode(key)}=${encode(value)}" }
        // The five-argument URI constructor treats an already-percent-encoded query as data and can
        // double-escape `%`. Endpoint policy has already excluded queries/fragments/userinfo.
        return URI.create(endpoint.toASCIIString() + "?" + query)
    }

    /** The connection test's caps request (`t=caps`). The key is sent because some indexers want it even here. */
    internal fun capsRequest(endpoint: URI, apiKey: String): URI = testRequest(endpoint, apiKey, linkedMapOf("t" to "caps"))

    /**
     * The connection test's key check: the latest single release, with no query text. Caps alone cannot prove the
     * key, because most indexers answer caps without one.
     */
    internal fun testSearchRequest(endpoint: URI, apiKey: String): URI =
        testRequest(endpoint, apiKey, linkedMapOf("t" to "search", "limit" to "1"))

    private fun testRequest(endpoint: URI, apiKey: String, params: LinkedHashMap<String, String>): URI {
        require(apiKey.isNotBlank())
        val validated = NzbIndexerEndpointPolicy.validate(endpoint).getOrThrow()
        params["o"] = "xml"
        params["apikey"] = apiKey
        val query = params.entries.joinToString("&") { (key, value) -> "${encode(key)}=${encode(value)}" }
        return URI.create(validated.toASCIIString() + "?" + query)
    }

    private fun decodeResponse(response: NzbHttpResponse): Response {
        if (response.code == 401 || response.code == 403 || response.code == 429) throw NzbFailure.HttpRefused
        if (response.code !in 200..299) throw NzbFailure.Transport
        if (response.body.size > MAX_RESPONSE_BYTES) throw NzbFailure.TooLarge
        return parse(response.body)
    }

    internal fun parse(bytes: ByteArray): Response {
        val handler = RssHandler()
        parseSafely(bytes, handler)
        return handler.errorCode?.let(Response::Error) ?: Response.Releases(handler.releases)
    }

    /**
     * A caps document, or the indexer's numeric refusal. The refusal's description text is never read: only fixed
     * codes reach the user, as with the engine's refusal codes.
     */
    internal fun parseCaps(bytes: ByteArray): CapsResponse {
        val handler = CapsHandler()
        parseSafely(bytes, handler)
        return handler.errorCode?.let(CapsResponse::Error)
            ?: CapsResponse.Caps(NzbIndexerCapabilities(handler.movieSearch, handler.tvSearch, handler.support))
    }

    private fun parseSafely(bytes: ByteArray, handler: DefaultHandler) {
        if (bytes.size > MAX_RESPONSE_BYTES || containsXmlDeclarationAttack(bytes)) throw NzbFailure.Malformed
        try {
            SAXParserFactory.newInstance().apply {
                isNamespaceAware = false
                setFeature("http://apache.org/xml/features/disallow-doctype-decl", true)
                setFeature("http://xml.org/sax/features/external-general-entities", false)
                setFeature("http://xml.org/sax/features/external-parameter-entities", false)
                setFeature("http://apache.org/xml/features/nonvalidating/load-external-dtd", false)
            }.newSAXParser().xmlReader.apply {
                contentHandler = handler
                entityResolver = EntityResolver { _, _ -> InputSource(ByteArrayInputStream(ByteArray(0))) }
                parse(InputSource(ByteArrayInputStream(bytes)))
            }
        } catch (failure: NzbFailure) {
            throw failure
        } catch (_: Exception) {
            throw NzbFailure.Malformed
        }
    }

    private fun containsXmlDeclarationAttack(bytes: ByteArray): Boolean {
        val text = when {
            bytes.hasPrefix(0xFF.toByte(), 0xFE.toByte()) -> bytes.toString(Charsets.UTF_16LE)
            bytes.hasPrefix(0xFE.toByte(), 0xFF.toByte()) -> bytes.toString(Charsets.UTF_16BE)
            else -> bytes.toString(Charsets.UTF_8)
        }
        return text.contains("<!DOCTYPE", true) || text.contains("<!ENTITY", true)
    }

    private class RssHandler : DefaultHandler() {
        val releases = mutableListOf<NzbRelease>()
        var errorCode: Int? = null
        private var rootSeen = false
        private var validRoot = false
        private var inItem = false
        private var readingTitle = false
        private var title: StringBuilder? = null
        private var enclosure: String? = null
        private var enclosureBytes: Long? = null
        private var releaseBytes: Long? = null

        private fun bytes(value: String?) = value?.takeIf { it.length in 1..19 && it.all { c -> c in '0'..'9' } }
            ?.toLongOrNull()

        override fun startElement(uri: String?, localName: String?, qName: String?, attributes: Attributes) {
            val name = (localName?.takeIf(String::isNotEmpty) ?: qName.orEmpty()).substringAfter(':').lowercase()
            if (!rootSeen) {
                rootSeen = true
                validRoot = name == "rss" || name == "error"
                if (name == "error") {
                    val code = attributes.getValue("code") ?: throw NzbFailure.Malformed
                    if (qName != "error" || code.length != 3 || code.any { it !in '0'..'9' }) throw NzbFailure.Malformed
                    errorCode = code.toInt()
                }
            } else if (name == "error" || errorCode != null) throw NzbFailure.Malformed
            if (!validRoot) throw NzbFailure.Malformed
            if (name == "item") {
                inItem = true
                title = attributes.getValue("title")?.take(MAX_TITLE_BYTES)?.let(::StringBuilder)
                enclosure = null
                enclosureBytes = null
                releaseBytes = null
            }
            if (inItem && name == "title" && title == null) { title = StringBuilder(); readingTitle = true }
            if (inItem && name == "enclosure") {
                validEnclosure(attributes.getValue("url"))?.let {
                    enclosure = it
                    enclosureBytes = bytes(attributes.getValue("length"))
                }
            }
            // Some indexers use enclosure length for the NZB file itself, not the release.
            if (inItem && qName.equals("newznab:attr", ignoreCase = true) && attributes.getValue("name").equals("size", true)) {
                bytes(attributes.getValue("value"))?.let { releaseBytes = it }
            }
        }

        override fun characters(ch: CharArray, start: Int, length: Int) {
            val target = title ?: return
            if (!readingTitle || target.length >= MAX_TITLE_BYTES) return
            target.append(ch, start, minOf(length, MAX_TITLE_BYTES - target.length))
        }

        override fun endElement(uri: String?, localName: String?, qName: String?) {
            val name = (localName?.takeIf(String::isNotEmpty) ?: qName.orEmpty()).substringAfter(':').lowercase()
            if (name == "title") readingTitle = false
            if (name != "item") return
            inItem = false
            val safeTitle = title?.toString()?.trim().orEmpty()
            val safeUrl = enclosure
            if (safeTitle.isNotEmpty() && safeUrl != null && releases.size < MAX_RESULTS) releases += NzbRelease(safeTitle, safeUrl, releaseBytes ?: enclosureBytes)
        }

        private fun validEnclosure(raw: String?): String? {
            val value = raw ?: return null
            return runCatching { URI(value) }.getOrNull()?.takeIf { uri ->
            value.toByteArray().size <= MAX_ENCLOSURE_BYTES && uri.scheme.equals("https", true) &&
                !uri.host.isNullOrBlank() && uri.userInfo == null && uri.fragment == null &&
                !uri.rawQuery.orEmpty().contains(Regex("(^|&)(apikey|api_key)=", RegexOption.IGNORE_CASE))
            }?.toString()
        }
    }

    /** Reads only what the connection test needs from caps: the root, any refusal code, and the two search kinds. */
    private class CapsHandler : DefaultHandler() {
        var errorCode: Int? = null
        var movieSearch = false
        var tvSearch = false
        var support = NzbSearchSupport()
        private var depth = 0
        private var inSearching = false
        private val declarations = mutableSetOf<String>()
        private var rootSeen = false

        override fun startElement(uri: String?, localName: String?, qName: String?, attributes: Attributes) {
            val element = (localName?.takeIf(String::isNotEmpty) ?: qName.orEmpty()).lowercase()
            val name = element.substringAfter(':')
            if (!rootSeen) {
                rootSeen = true
                if (name != "caps" && name != "error") throw NzbFailure.Malformed
                // A refusal without a numeric code carries nothing the test may show; it is no Newznab answer.
                if (name == "error") errorCode = attributes.getValue("code")?.toIntOrNull() ?: throw NzbFailure.Malformed
            }
            depth++
            if (depth == 2) inSearching = element == "searching"
            val available = attributes.getValue("available").equals("yes", ignoreCase = true)
            if (name == "movie-search") movieSearch = available
            if (name == "tv-search") tvSearch = available
            if (depth != 3 || !inSearching || element !in listOf("search", "movie-search", "tv-search")) return
            val allowed = declarations.add(name) && available
            val params = attributes.getValue("supportedParams").orEmpty().lowercase().split(',').map { it.trim() }
            when (name) {
                "search" -> support = support.copy(title = allowed && "q" in params)
                "movie-search" -> support = support.copy(movieId = allowed && "imdbid" in params)
                "tv-search" -> support = support.copy(episodeId = allowed && params.containsAll(listOf("imdbid", "season", "ep")))
            }
        }
        override fun endElement(uri: String?, localName: String?, qName: String?) { depth-- }
    }

    internal sealed interface Response { data class Releases(val releases: List<NzbRelease>) : Response; data class Error(val code: Int) : Response }
    internal sealed interface CapsResponse { data class Caps(val capabilities: NzbIndexerCapabilities) : CapsResponse; data class Error(val code: Int) : CapsResponse }
    private fun encode(value: String): String = URLEncoder.encode(value, Charsets.UTF_8.name()).replace("+", "%20")

    // A partial label or a pack may disprove a typed result, but cannot prove a text result.
    private fun matchesEpisode(title: String, season: Int, episode: Int, allowUnmarked: Boolean): Boolean {
        var possible = allowUnmarked
        for (hit in episodeLabels.findAll(title)) {
            val fields = hit.groupValues
            when {
                fields[6].isNotEmpty() -> {
                    val start = fields[6].toInt()
                    val end = fields[7].toIntOrNull() ?: start
                    if (season !in start..end) possible = false
                }
                fields[8].isNotEmpty() -> if (fields[8].toInt() != episode) possible = false
                else -> {
                    possible = false
                    if (fields[1].ifEmpty { fields[3] }.toInt() != season) continue
                    val episodes = fields[2].ifEmpty { fields[4] }.lowercase().split('e').map { it.toInt() }
                    if (episode in episodes) return true
                    val end = fields[5].lowercase().substringAfterLast('e').toIntOrNull()
                    if (end != null && episode in episodes.last()..end) return true
                }
            }
        }
        return possible
    }

    internal companion object {
        const val MAX_RESPONSE_BYTES = 1_500_000
        const val MAX_RESULTS = 50
        const val TIMEOUT_MS = 15_000
        const val MAX_TITLE_BYTES = 8_192
        const val MAX_ENCLOSURE_BYTES = 8_192

        // Groups 1 to 4 cover S02E03 and 2x03, 5 ends a range, 6 and 7 describe a season pack,
        // and 8 is an episode number without a season.
        // A range can repeat the same season. Bare ends allow two digits to exclude labels like -720.
        private val episodeLabels = Regex(
            "(?i)(?:s(?:eason)?[ ._-]*([0-9]{1,5})[ ._-]*e(?:p(?:isode)?)?[ ._-]*([0-9]{1,6}(?:e[0-9]{1,6})*+)(?![0-9])" +
                "|(?<![a-z0-9])([0-9]{1,2})x([0-9]{1,3})(?![a-z0-9]))" +
                "(?:-((?:s\\1)?e[0-9]{1,6}|[0-9]{1,2})(?![a-z0-9]))?" +
                "|(?<![a-z0-9])(?:s(?:eason)?[ ._-]*([0-9]{1,5})(?:-s?([0-9]{1,2}))?|e(?:p(?:isode)?)?[ ._-]*([0-9]{1,6}))(?![a-z0-9])"
        )
    }
}

private fun ByteArray.hasPrefix(first: Byte, second: Byte): Boolean = size >= 2 && this[0] == first && this[1] == second

internal sealed class NzbFailure(message: String) : Exception(message) {
    data object Transport : NzbFailure("transport")
    data object HttpRefused : NzbFailure("http refusal")
    data object TooLarge : NzbFailure("too large")
    data object Malformed : NzbFailure("malformed")
    data class Api(val code: Int) : NzbFailure("api $code")
}
internal data class NzbHttpResponse(val code: Int, val body: ByteArray, val quota: NzbQuota? = null)
internal fun interface NzbTransport { suspend fun fetch(url: URI, timeoutMs: Int): NzbHttpResponse }

internal object UrlConnectionNzbTransport : NzbTransport {
    override suspend fun fetch(url: URI, timeoutMs: Int): NzbHttpResponse = withContext(Dispatchers.IO) {
        coroutineContext.ensureActive()
        var connection: HttpURLConnection? = null
        try {
            connection = (URL(url.toASCIIString()).openConnection() as HttpURLConnection).apply { connectTimeout = timeoutMs; readTimeout = timeoutMs; instanceFollowRedirects = false; requestMethod = "GET" }
            val code = connection.responseCode
            val quota = NzbQuota.read(code, header = connection::getHeaderField)
            // An error page may stall or exceed the body cap. The status already settles a search.
            if (code !in 200..299) return@withContext NzbHttpResponse(code, ByteArray(0), quota)
            NzbHttpResponse(code, connection.inputStream.use { input ->
                ByteArrayOutputStream().use { out ->
                    val buffer = ByteArray(8_192); var total = 0
                    while (true) { coroutineContext.ensureActive(); val count = input.read(buffer); if (count < 0) break; total += count; if (total > NzbIndexerClient.MAX_RESPONSE_BYTES) throw NzbFailure.TooLarge; out.write(buffer, 0, count) }
                    out.toByteArray()
                }
            }, quota)
        } catch (cancelled: CancellationException) { throw cancelled
        } catch (failure: NzbFailure) { throw failure
        } catch (_: Exception) { throw NzbFailure.Transport
        } finally { connection?.disconnect() }
    }
}
