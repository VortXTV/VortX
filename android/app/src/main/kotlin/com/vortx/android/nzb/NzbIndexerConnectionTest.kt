package com.vortx.android.nzb

import com.vortx.android.diagnostics.DiagnosticsLog
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.SocketTimeoutException
import java.net.URI
import java.net.URL
import javax.net.ssl.SSLException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

/**
 * The Test button in the indexer editor on Android phone and TV. Apple runs the same test with the same wording
 * (NZBIndexerConnectionTest.swift); both replay scripts/fixtures/nzb-indexer-test-v1.json.
 *
 * At most two requests share one time budget:
 *  1. caps (`t=caps`) proves the address is a Newznab API and reads which searches it offers. A key or account
 *     refusal, a limit, or a transport failure settles the test here.
 *  2. a one-item search (`t=search&limit=1`) proves the API key, because most indexers answer caps without one.
 *     When caps is not offered or fails, this search alone decides.
 * Only fixed Newznab codes and HTTP statuses reach the user (100 to 102 and 910 are key or account problems, 500
 * and 501 are limits, as for playback refusals); the indexer's description text never does. HTTP 401 or 403 means
 * the key only when the answer is empty or a Newznab document: a web page in its place (a firewall, VPN or region
 * block) is a blocked connection, so nobody re-copies a key that works. The key and the request URLs are never
 * logged.
 */
internal class NzbIndexerConnectionTest(
    private val transport: NzbTestTransport = UrlConnectionNzbTestTransport,
    private val client: NzbIndexerClient = NzbIndexerClient(),
    private val timeoutMs: Long = TIMEOUT_MS,
    /** Monotonic milliseconds. */
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    /** Throws only [CancellationException] (the editor closed); every network outcome is part of the report. */
    suspend fun run(endpoint: String, apiKey: String, isCurrent: suspend () -> Boolean = { true }): NzbIndexerTestReport {
        val url = NzbIndexerEndpointPolicy.validate(endpoint).getOrNull()
            ?: return NzbIndexerTestReport(NzbIndexerTestOutcome.InvalidAddress, null, emptyList())
        val key = apiKey.trim()
        if (key.isEmpty() || key.toByteArray().size > MAX_KEY_BYTES) {
            return NzbIndexerTestReport(NzbIndexerTestOutcome.MissingKey, null, emptyList())
        }
        val capsUrl = client.capsRequest(url, key)
        val searchUrl = client.testSearchRequest(url, key)
        val start = clock()
        val requests = mutableListOf<NzbTestStep>()
        var quota: NzbQuota? = null
        fun stale() = NzbIndexerTestReport(NzbIndexerTestOutcome.ProfileChanged, null, requests.toList())
        suspend fun send(step: NzbTestStep, target: URI): Answer? {
            if (!isCurrent()) return null
            currentCoroutineContext().ensureActive()
            val left = timeoutMs - (clock() - start)
            if (left <= 0) return Answer.Transport(NzbTestFailure.TIMED_OUT)
            requests += step
            val reply = transport.fetch(target, left.coerceAtMost(Int.MAX_VALUE.toLong()).toInt())
            currentCoroutineContext().ensureActive()
            (reply as? NzbTestReply.Http)?.quota?.let { quota = it }
            return answer(reply, step)
        }
        val caps = send(NzbTestStep.CAPS, capsUrl) ?: return stale()
        val outcome = settled(caps) ?: decide((caps as? Answer.Capabilities)?.capabilities,
            send(NzbTestStep.SEARCH, searchUrl) ?: return stale())
        if (!isCurrent()) return stale()
        val report = NzbIndexerTestReport(outcome, clock() - start, requests.toList(), quota)
        DiagnosticsLog.log(
            "usenet",
            "indexer test host=${url.host.lowercase()} result=${outcome.key}" +
                (outcome.code?.let { " code=$it" } ?: "") + (outcome.status?.let { " status=$it" } ?: "") +
                " requests=${requests.joinToString(",") { it.wire }} elapsed=${report.elapsedMs}ms",
        )
        return report
    }

    /** What one answer said, before the test decides what it means. */
    private sealed interface Answer {
        data class Capabilities(val capabilities: NzbIndexerCapabilities) : Answer
        data object Releases : Answer
        data class Refusal(val code: Int) : Answer
        data class Http(val status: Int) : Answer
        /** HTTP 401 or 403 with a body that is neither empty nor Newznab: something in front of the indexer said no. */
        data class Blocked(val status: Int) : Answer
        data object NotNewznab : Answer
        data class Transport(val failure: NzbTestFailure) : Answer
    }

    /** A Newznab refusal is read from the body whatever the HTTP status, since some indexers send it with 401/403. */
    private fun answer(reply: NzbTestReply, step: NzbTestStep): Answer = when (reply) {
        is NzbTestReply.Failed ->
            if (reply.failure == NzbTestFailure.TOO_LARGE) Answer.NotNewznab else Answer.Transport(reply.failure)
        is NzbTestReply.Http -> {
            val succeeded = reply.code in 200..299
            try {
                when (step) {
                    NzbTestStep.CAPS -> when (val caps = client.parseCaps(reply.body)) {
                        is NzbIndexerClient.CapsResponse.Error -> Answer.Refusal(caps.code)
                        is NzbIndexerClient.CapsResponse.Caps ->
                            if (succeeded) Answer.Capabilities(caps.capabilities) else Answer.Http(reply.code)
                    }
                    NzbTestStep.SEARCH -> when (val search = client.parse(reply.body)) {
                        is NzbIndexerClient.Response.Error -> Answer.Refusal(search.code)
                        is NzbIndexerClient.Response.Releases -> if (succeeded) Answer.Releases else Answer.Http(reply.code)
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                when {
                    succeeded -> Answer.NotNewznab
                    (reply.code == 401 || reply.code == 403) && !reply.body.isBlank() -> Answer.Blocked(reply.code)
                    else -> Answer.Http(reply.code)
                }
            }
        }
    }

    private fun ByteArray.isBlank(): Boolean = all { it == 0x20.toByte() || it == 0x09.toByte() || it == 0x0A.toByte() || it == 0x0D.toByte() }

    /** Answers that settle the test wherever they appear: key and account refusals, blocks, limits, transport failures. */
    private fun settled(answer: Answer): NzbIndexerTestOutcome? = when (answer) {
        is Answer.Refusal -> when (answer.code) {
            100 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.Key)
            101 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.Suspended)
            102 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.NotAllowed)
            910 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.ApiDisabled)
            500 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.RequestLimit)
            501 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.DownloadLimit)
            else -> null
        }
        is Answer.Http -> when (answer.status) {
            401, 403 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.Key)
            429 -> NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.RequestLimit)
            else -> null
        }
        is Answer.Blocked -> NzbIndexerTestOutcome.Blocked(answer.status)
        is Answer.Transport -> when (answer.failure) {
            NzbTestFailure.TIMED_OUT -> NzbIndexerTestOutcome.TimedOut
            NzbTestFailure.INSECURE -> NzbIndexerTestOutcome.Insecure
            NzbTestFailure.REDIRECTED -> NzbIndexerTestOutcome.Redirected
            NzbTestFailure.UNREACHABLE, NzbTestFailure.TOO_LARGE -> NzbIndexerTestOutcome.Unreachable
        }
        is Answer.Capabilities, Answer.Releases, Answer.NotNewznab -> null
    }

    /** The search's answer, read with what caps said (null when caps was not offered or failed). */
    private fun decide(capabilities: NzbIndexerCapabilities?, search: Answer): NzbIndexerTestOutcome =
        settled(search) ?: when (search) {
            Answer.Releases -> NzbIndexerTestOutcome.Working(capabilities)
            is Answer.Refusal ->
                if (capabilities != null) NzbIndexerTestOutcome.SearchRefused(search.code, capabilities)
                else NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.Other(search.code))
            is Answer.Http -> when {
                search.status >= 500 -> NzbIndexerTestOutcome.ServerTrouble(search.status)
                capabilities != null -> NzbIndexerTestOutcome.UnexpectedAnswer(search.status)
                else -> NzbIndexerTestOutcome.NotNewznab
            }
            is Answer.Capabilities, Answer.NotNewznab, is Answer.Transport, is Answer.Blocked -> NzbIndexerTestOutcome.NotNewznab
        }

    internal companion object {
        const val TIMEOUT_MS = 20_000L
        const val MAX_KEY_BYTES = 4_096

        /**
         * The same rule as Apple, pinned by the fixture's keyChoices. In order: a changed account or profile stops
         * the test; an address the policy refuses is reported; a typed key is sent, trimmed; a blank key tests the
         * saved key, but only while the address is still on the saved indexer's site (same scheme, host and port),
         * the same rule that stops the test following a redirect off that site. [savedKey] is called only when its
         * answer is about to be sent, so a key never leaves for a site it was not saved for.
         */
        fun start(
            profileCurrent: Boolean,
            endpoint: String,
            typedKey: String,
            savedEndpoint: String?,
            savedKey: () -> String?,
        ): NzbTestStart {
            if (!profileCurrent) return NzbTestStart.Settle(NzbIndexerTestOutcome.ProfileChanged)
            val address = NzbIndexerEndpointPolicy.validate(endpoint).getOrNull()
                ?: return NzbTestStart.Settle(NzbIndexerTestOutcome.InvalidAddress)
            val typed = typedKey.trim()
            if (typed.isNotEmpty()) return NzbTestStart.Send(typed)
            savedEndpoint ?: return NzbTestStart.Settle(NzbIndexerTestOutcome.MissingKey)
            val saved = NzbIndexerEndpointPolicy.validate(savedEndpoint).getOrNull()
            if (saved == null || site(saved) != site(address)) return NzbTestStart.Settle(NzbIndexerTestOutcome.SavedKeyOtherSite)
            val key = savedKey()?.trim().orEmpty()
            return if (key.isEmpty()) NzbTestStart.Settle(NzbIndexerTestOutcome.MissingKey) else NzbTestStart.Send(key)
        }

        /** Scheme, host and port, with the default port filled in, for addresses that passed the endpoint policy. */
        private fun site(uri: URI): String {
            val scheme = uri.scheme.lowercase()
            val port = if (uri.port == -1) (if (scheme == "https") 443 else 80) else uri.port
            return "$scheme://${uri.host.lowercase()}:$port"
        }
    }
}

/** What a press of Test does before any request: the key it sends, or the line that settles it first. */
internal sealed interface NzbTestStart {
    data class Send(val apiKey: String) : NzbTestStart {
        /** Never print the key, even by accident in a log line. */
        override fun toString(): String = "Send(apiKey=<${apiKey.length} characters>)"
    }
    data class Settle(val outcome: NzbIndexerTestOutcome) : NzbTestStart
}

internal enum class NzbTestStep(val wire: String) { CAPS("caps"), SEARCH("search") }

internal enum class NzbTestFailure(val wire: String) {
    TIMED_OUT("timedOut"), UNREACHABLE("unreachable"), INSECURE("insecure"), REDIRECTED("redirected"), TOO_LARGE("tooLarge"),
}

/** One request's result, reduced to what the test reads. */
internal sealed interface NzbTestReply {
    class Http(val code: Int, val body: ByteArray, val quota: NzbQuota? = null) : NzbTestReply
    data class Failed(val failure: NzbTestFailure) : NzbTestReply
}

/** Sends one request with the time left in the budget. Throws only when the test is cancelled. */
internal fun interface NzbTestTransport { suspend fun fetch(url: URI, timeoutMs: Int): NzbTestReply }

/** What an indexer's caps document says it can search. A kind it does not list reads as unavailable. */
internal data class NzbIndexerCapabilities(
    val movieSearch: Boolean,
    val tvSearch: Boolean,
    val support: NzbSearchSupport = NzbSearchSupport(),
) {
    /** Stable name shared with Apple and the fixture. */
    val key: String get() = when {
        movieSearch && tvSearch -> "both"
        movieSearch -> "movieOnly"
        tvSearch -> "tvOnly"
        else -> "neither"
    }
}

internal sealed interface NzbIndexerRefusal {
    data object Key : NzbIndexerRefusal
    data object Suspended : NzbIndexerRefusal
    data object NotAllowed : NzbIndexerRefusal
    data object ApiDisabled : NzbIndexerRefusal
    data object RequestLimit : NzbIndexerRefusal
    data object DownloadLimit : NzbIndexerRefusal
    data class Other(val code: Int) : NzbIndexerRefusal
}

internal sealed interface NzbIndexerTestOutcome {
    /** Stable name shared with Apple, the fixture and the diagnostics line. */
    val key: String
    val code: Int? get() = null
    val status: Int? get() = null
    val capabilities: NzbIndexerCapabilities? get() = null
    val isSuccess: Boolean get() = false

    data class Working(override val capabilities: NzbIndexerCapabilities?) : NzbIndexerTestOutcome {
        override val key get() = "working"
        override val isSuccess get() = true
    }
    data class SearchRefused(override val code: Int, override val capabilities: NzbIndexerCapabilities?) : NzbIndexerTestOutcome {
        override val key get() = "searchRefused"
    }
    data class Refused(val refusal: NzbIndexerRefusal) : NzbIndexerTestOutcome {
        override val key get() = when (refusal) {
            NzbIndexerRefusal.Key -> "refusedKey"
            NzbIndexerRefusal.Suspended -> "refusedSuspended"
            NzbIndexerRefusal.NotAllowed -> "refusedNotAllowed"
            NzbIndexerRefusal.ApiDisabled -> "refusedApiDisabled"
            NzbIndexerRefusal.RequestLimit -> "refusedRequestLimit"
            NzbIndexerRefusal.DownloadLimit -> "refusedDownloadLimit"
            is NzbIndexerRefusal.Other -> "refusedOther"
        }
        override val code get() = (refusal as? NzbIndexerRefusal.Other)?.code
    }
    data object NotNewznab : NzbIndexerTestOutcome { override val key get() = "notNewznab" }
    data class ServerTrouble(override val status: Int) : NzbIndexerTestOutcome { override val key get() = "serverTrouble" }
    data class UnexpectedAnswer(override val status: Int) : NzbIndexerTestOutcome { override val key get() = "unexpectedAnswer" }
    data class Blocked(override val status: Int) : NzbIndexerTestOutcome { override val key get() = "blocked" }
    data object Unreachable : NzbIndexerTestOutcome { override val key get() = "unreachable" }
    data object TimedOut : NzbIndexerTestOutcome { override val key get() = "timedOut" }
    data object Insecure : NzbIndexerTestOutcome { override val key get() = "insecure" }
    data object Redirected : NzbIndexerTestOutcome { override val key get() = "redirected" }
    data object InvalidAddress : NzbIndexerTestOutcome { override val key get() = "invalidAddress" }
    data object MissingKey : NzbIndexerTestOutcome { override val key get() = "missingKey" }
    data object SavedKeyOtherSite : NzbIndexerTestOutcome { override val key get() = "savedKeyOtherSite" }
    data object ProfileChanged : NzbIndexerTestOutcome { override val key get() = "profileChanged" }
}

/** [elapsedMs] is null when nothing was sent (the address or key was refused first). */
internal data class NzbIndexerTestReport(
    val outcome: NzbIndexerTestOutcome,
    val elapsedMs: Long?,
    val requests: List<NzbTestStep>,
    val quota: NzbQuota? = null,
)

/** Tenths of a second, rounded half up in whole numbers so Apple prints exactly the same figure. */
internal fun nzbTestSeconds(milliseconds: Long): String {
    val tenths = maxOf(1L, (maxOf(0L, milliseconds) + 50) / 100)
    return "${tenths / 10}.${tenths % 10}"
}

/**
 * The live test transport: the saved address only (redirects are reported, never followed, as for searches),
 * a bounded answer read within the time left, and a typed reason for every transport failure.
 */
internal object UrlConnectionNzbTestTransport : NzbTestTransport {
    override suspend fun fetch(url: URI, timeoutMs: Int): NzbTestReply = withContext(Dispatchers.IO) {
        val deadline = System.nanoTime() / 1_000_000 + timeoutMs
        var connection: HttpURLConnection? = null
        try {
            currentCoroutineContext().ensureActive()
            connection = (URL(url.toASCIIString()).openConnection() as HttpURLConnection).apply {
                connectTimeout = timeoutMs; readTimeout = timeoutMs; instanceFollowRedirects = false; requestMethod = "GET"
            }
            val code = connection.responseCode
            if (code in 300..399) return@withContext NzbTestReply.Failed(NzbTestFailure.REDIRECTED)
            val stream = (if (code in 200..299) connection.inputStream else connection.errorStream) ?: ByteArrayInputStream(ByteArray(0))
            stream.use { input ->
                ByteArrayOutputStream().use { out ->
                    val buffer = ByteArray(8_192)
                    var total = 0
                    while (true) {
                        currentCoroutineContext().ensureActive()
                        if (System.nanoTime() / 1_000_000 > deadline) return@withContext NzbTestReply.Failed(NzbTestFailure.TIMED_OUT)
                        val count = input.read(buffer)
                        if (count < 0) break
                        total += count
                        if (total > NzbIndexerClient.MAX_RESPONSE_BYTES) return@withContext NzbTestReply.Failed(NzbTestFailure.TOO_LARGE)
                        out.write(buffer, 0, count)
                    }
                    NzbTestReply.Http(code, out.toByteArray(), NzbQuota.read(code, header = connection::getHeaderField))
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: SocketTimeoutException) {
            NzbTestReply.Failed(NzbTestFailure.TIMED_OUT)
        } catch (_: SSLException) {
            NzbTestReply.Failed(NzbTestFailure.INSECURE)
        } catch (_: Exception) {
            NzbTestReply.Failed(NzbTestFailure.UNREACHABLE)
        } finally {
            connection?.disconnect()
        }
    }
}
