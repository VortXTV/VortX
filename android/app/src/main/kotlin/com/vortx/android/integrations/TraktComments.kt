package com.vortx.android.integrations

import com.vortx.android.engine.OHJson
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import java.io.IOException
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response

/** Title IDs are the only catalogue strings allowed into a public URL. Never infer a season or episode. */
internal class TraktCommentTarget private constructor(val path: String, val season: Int? = null, val number: Int? = null) {
    companion object {
        private val imdb = Regex("tt[0-9]{7,10}")

        fun title(type: MediaType, id: String): TraktCommentTarget? {
            if (!imdb.matches(id) || id.none { it in '1'..'9' }) return null
            return when (type) {
                MediaType.MOVIE -> TraktCommentTarget("movies/$id")
                MediaType.SERIES -> TraktCommentTarget("shows/$id")
                else -> null
            }
        }
    }

    fun episode(videos: List<Episode>, selected: String?): TraktCommentTarget? {
        if (season != null || !path.startsWith("shows/") || selected.isNullOrBlank() || videos.size !in 1..10_000) return null
        val item = videos.singleOrNull { it.id == selected } ?: return null
        if (!item.hasExplicitSeason || !item.hasExplicitEpisode || item.season !in 0..9999 || item.episode !in 1..99999 ||
            videos.count { it.season == item.season && it.episode == item.episode } != 1) return null
        // Display coordinates alone cannot prove the parent of an opaque provider row.
        if (selected != "${path.substringAfter('/')}:${item.season}:${item.episode}") return null
        return TraktCommentTarget("$path/seasons/${item.season}/episodes/${item.episode}", item.season, item.episode)
    }
}

internal enum class TraktCommentSort(val route: String) { LIKES("likes"), NEWEST("newest"), OLDEST("oldest") }

internal sealed interface TraktCommentResult
internal class TraktCommentPage(val comments: List<TraktComment>, val more: Boolean) : TraktCommentResult
internal class TraktCommentThrottle(val seconds: Int) : TraktCommentResult
internal data object TraktCommentFailure : TraktCommentResult

internal class TraktComment private constructor(
    val id: Long,
    val author: String?,
    val review: Boolean,
    val spoiler: Boolean,
    val likes: Long?,
    val created: LocalDate?,
    private val text: String,
) {
    fun body(revealed: Boolean): String? = text.takeIf { revealed }

    companion object {
        private val marker = Regex("""\[\s*(?:/\s*)?spoiler|>!|!<|\|\|""", RegexOption.IGNORE_CASE)

        private fun clean(value: String) = value.filterNot {
            (it.isISOControl() && it !in "\n\t") || it in '\u202a'..'\u202e' ||
                it in '\u2066'..'\u2069' || it == '\u200e' || it == '\u200f' || it == '\u061c'
        }.trim()

        fun decode(bytes: ByteArray): TraktComment {
            val row = OHJson.Obj(bytes)
            val id = OHJson.integer(row.raw("id")).also { require(it > 0) }
            val text = row.text("comment").also { require(it.length <= 16_000) }.let(::clean)
            require(text.isNotBlank())
            val author = runCatching { clean(row.obj("user").text("username")) }.getOrNull()?.takeIf {
                it.length in 1..80 && it.none(Char::isISOControl)
            }
            val created = runCatching {
                Instant.parse(row.text("created_at").also { require(it.length in 20..40) }).atZone(ZoneOffset.UTC).toLocalDate()
            }.getOrNull()
            return TraktComment(
                id, author, row["review"]?.let(OHJson::utf8) == "true",
                row["spoiler"]?.let(OHJson::utf8) != "false" || marker.containsMatchIn(text),
                runCatching { OHJson.integer(row.raw("likes")) }.getOrNull(), created, text,
            )
        }
    }
}

/** Independent, cookie-free public reads. Only the server cooldown survives the dialog. */
internal class TraktCommentReader(
    private val clientId: String,
    private val now: () -> Long = System::currentTimeMillis,
    private val transport: Call.Factory = OkHttpClient.Builder()
        .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        .callTimeout(15, TimeUnit.SECONDS).build(),
) {
    companion object {
        private const val LIMIT = 10
        private const val MAX_PAGE = 1000
        private const val MAX_BYTES = 512L * 1024
        private val publicId = Regex("[A-Za-z0-9_-]{1,128}")
        fun configured(id: String) = publicId.matches(id)
    }

    private val resumeAt = AtomicLong()

    suspend fun read(
        target: TraktCommentTarget, sort: TraktCommentSort, page: Int, current: () -> Boolean,
    ): TraktCommentResult? {
        if (!configured(clientId) || page !in 1..MAX_PAGE || !current()) return null
        val wait = resumeAt.get() - now()
        if (wait > 0) return TraktCommentThrottle(((wait + 999) / 1000).toInt())
        val request = Request.Builder()
            .url("https://api.trakt.tv/${target.path}/comments/${sort.route}?page=$page&limit=$LIMIT")
            .get()
            .header("trakt-api-version", "2")
            .header("trakt-api-key", clientId)
            .header("Content-Type", "application/json")
            .header("Accept", "application/json")
            .header("Cache-Control", "no-store")
            .build()
        val answer = try {
            execute(request, page, current)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            TraktCommentFailure
        }
        return answer.takeIf { current() }
    }

    private suspend fun execute(request: Request, page: Int, current: () -> Boolean): TraktCommentResult =
        suspendCancellableCoroutine { continuation ->
            val call = transport.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            if (!continuation.isActive || !current()) {
                call.cancel()
                continuation.resume(TraktCommentFailure)
                return@suspendCancellableCoroutine
            }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) = continuation.resume(TraktCommentFailure)

                override fun onResponse(call: Call, response: Response) {
                    val result = try {
                        response.use { decode(request, page, it) }
                    } catch (_: Exception) { TraktCommentFailure }
                    continuation.resume(result)
                }
            })
        }

    private fun decode(request: Request, page: Int, response: Response): TraktCommentResult {
        require(response.request.url == request.url && response.priorResponse == null)
        if (response.code == 429) {
            val clock = now()
            val value = response.header("Retry-After").orEmpty()
            val seconds = value.toLongOrNull() ?: runCatching {
                val deadline = ZonedDateTime.parse(value, DateTimeFormatter.RFC_1123_DATE_TIME).toInstant().toEpochMilli()
                (deadline - clock + 999) / 1000
            }.getOrNull()
            val pause = seconds?.takeIf { it > 0 }?.coerceAtMost(86_400) ?: 60L
            resumeAt.updateAndGet { maxOf(it, clock + pause * 1000) }
            return TraktCommentThrottle(pause.toInt())
        }
        val body = response.body
        require(response.code == 200 && body.contentType()?.let { it.type == "application" && it.subtype == "json" } == true)
        require(body.contentLength() <= MAX_BYTES && !body.source().request(MAX_BYTES + 1))
        val rows = OHJson.array(body.source().readByteArray())
        fun header(name: String): Int? {
            val values = response.headers("X-Pagination-$name")
            if (values.isEmpty()) return null
            val value = values.single()
            return value.toInt().also { require(it >= 0 && it.toString() == value) }
        }
        val limit = header("Limit") ?: LIMIT
        val count = header("Page-Count")
        require((header("Page") ?: page) == page && limit in 1..LIMIT && rows.size <= limit)
        require(rows.isEmpty() || count == null || page <= count)
        val comments = rows.mapNotNull { runCatching { TraktComment.decode(it) }.getOrNull() }
        require(rows.isEmpty() || comments.isNotEmpty())
        require(comments.distinctBy { it.id }.size == comments.size)
        val more = rows.isNotEmpty() && page < MAX_PAGE && (count?.let { page < it } ?: (rows.size == limit))
        return TraktCommentPage(comments, more)
    }
}
