package com.vortx.android.singularity

import android.content.Context
import com.vortx.android.config.RemoteConfig
import com.vortx.android.config.RemoteConfigDefaults
import com.vortx.android.engine.StreamRanking
import com.vortx.android.moat.MoatConsent
import com.vortx.android.net.VortXEdgeAuth
import com.vortx.android.player.TrackSelector
import com.vortx.android.player.subtitles.SubtitleReleaseFingerprint
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject

/**
 * Client for the community language index at `subtitles.vortx.tv/lang`: which audio and subtitle languages
 * viewers have actually seen for a title. The Kotlin port of Apple `app/SourcesShared/LanguageIndexClient.swift`,
 * matched on the routes, the wire shapes, the remote flags and the signing, so an Android read or contribution
 * is indistinguishable from an Apple one at the worker.
 *
 * Only language CODES travel: never a stream name, a file name, a link or anything about the viewer.
 *
 * GATES. `features.languageIndex` (baked on) is the master switch for the read and the contribution;
 * `features.languageIndexContribute` (baked on) pauses only the contribution. Both match Apple in name and
 * default ([RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_KEY]). On top of those, the read and the contribution
 * follow the one community switch ([MoatConsent]), whose contract is that a viewer
 * who turns it off neither gives to nor takes from the pool. Apple's client checks only the two flags; Android
 * keeps the stricter rule its consent contract already promises.
 *
 * SIGNING. Every request, the read included, carries the `X-VX-*` edge signature ([VortXEdgeAuth]) exactly as
 * Apple's `VortXEdgeAuth.sign(&req)` stamps it (METHOD, path and time; not the body-bound variant), so the worker
 * can admit only VortX builds when it switches to enforce mode. With no secret provisioned it is the observe-mode
 * stamp the worker already accepts.
 *
 * FAIL-SOFT. Any network, status, decode or size problem is no answer (null) for a read and a silent no-op for a
 * contribution. A shut gate never touches the network.
 */
object LanguageIndexClient {

    /** Aggregated availability for a content key: lower case language tag to the number of times seen. */
    data class LanguageAvailability(val audioLangs: Map<String, Int>, val subLangs: Map<String, Int>, val seenCount: Int)

    /** One "Also available in" chip: the upper case base code ("EN") and the viewer's own name for it. */
    data class Chip(val code: String, val label: String)

    /** Language codes split into audio claims and subtitle claims, each sorted and listed once. */
    data class Codes(val audio: List<String>, val sub: List<String>)

    /** What one call may do: the two remote flags, the community switch and the trust floor. */
    internal data class Gates(val enabled: Boolean, val contribute: Boolean, val consented: Boolean, val minSeen: Int)

    /** One request as the client builds it, signing headers included. Seam for fixture tests. */
    internal data class Request(val method: String, val url: String, val headers: Map<String, String>, val body: String?)

    /** A reply: the status and, for a success, the bounded body. */
    internal data class Response(val status: Int, val body: String?)

    /** Sends one request; null when there was no reply at all. */
    internal fun interface Http {
        suspend fun send(request: Request): Response?
    }

    /** Provenance values the worker weighs: codes read from the file's own tracks, or parsed from its name. */
    const val PROVENANCE_CONTAINER = "container"
    const val PROVENANCE_NAME = "name"
    private val provenances = setOf(PROVENANCE_CONTAINER, PROVENANCE_NAME)

    private const val TIMEOUT_MS = 8_000

    /** A read reply is a few hundred bytes; anything past this is not the index answering. */
    private const val MAX_RESPONSE_BYTES = 64 * 1024

    /** Languages kept per channel from one read, most seen first. Far more than any title has. */
    private const val MAX_INDEX_LANGUAGES = 64

    private const val MAX_CONTENT_KEY_LENGTH = 128
    private val languageTag = Regex("^[a-z]{2,3}(?:[-_][a-z0-9]{1,8})*$")
    private val imdbTitle = Regex("^tt\\d+$")

    @Volatile internal var http: Http = UrlConnectionHttp

    private val ledger = ContributionLedger()

    /** Contributions run here, not on the page that found them, so leaving the page never cuts a send off half way. */
    private val contributions = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    // MARK: - Gates

    /**
     * Whether the feature is on (the master flag). The detail screens read this to skip the whole chip compute,
     * the TMDB check included, when it is off, as Apple's `LanguageIndexClient.isEnabled` does.
     */
    val isEnabled: Boolean
        get() = RemoteConfig.isFeatureOn(
            RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_KEY,
            RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX,
        )

    /** The gates for one call from the remote flags, the community switch and the trust floor. */
    internal fun gates(isFeatureOn: (String, Boolean) -> Boolean, consented: Boolean, minSeen: Int): Gates = Gates(
        enabled = isFeatureOn(RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_KEY, RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX),
        contribute = isFeatureOn(
            RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_CONTRIBUTE_KEY,
            RemoteConfigDefaults.FEATURE_LANGUAGE_INDEX_CONTRIBUTE,
        ),
        consented = consented,
        minSeen = minSeen,
    )

    private fun liveGates(context: Context): Gates = gates(
        isFeatureOn = RemoteConfig::isFeatureOn,
        consented = MoatConsent.contributeAndConsume(context),
        minSeen = RemoteConfig.current().langIndexMinSeen,
    )

    private fun baseUrl(): String =
        RemoteConfig.current().endpoint("subtitles") ?: RemoteConfigDefaults.ENDPOINT_SUBTITLES

    /**
     * The index key for a title page: `imdb:tt…` for an IMDb title id, null for anything else. Only a real `tt` id
     * qualifies, because the shared key builder reads bare digits as an IMDb number and would turn `tmdb:movie:550`
     * into someone else's `tt550`. Series key on the show, as on Apple: the page lists sources across episodes.
     */
    fun titleContentKey(titleId: String?): String? {
        val id = titleId?.trim()?.lowercase() ?: return null
        if (!imdbTitle.matches(id)) return null
        return SubtitleReleaseFingerprint.contentKey(id)
    }

    // MARK: - Read: GET /lang/<content_key>

    /** The community's languages for [contentKey], or null (no answer, too little signal, or a gate shut). */
    suspend fun fetch(context: Context, contentKey: String): LanguageAvailability? =
        fetch(contentKey, liveGates(context), baseUrl(), http)

    internal suspend fun fetch(contentKey: String, gates: Gates, base: String, http: Http): LanguageAvailability? {
        if (!gates.enabled || !gates.consented) return null
        val url = langUrl(base, contentKey) ?: return null
        val response = send(http, signed("GET", url, mapOf("accept" to "application/json"), body = null)) ?: return null
        if (response.status !in 200..299) return null
        return parseAvailability(response.body, gates.minSeen)
    }

    /**
     * The reply as availability. The structure must be Apple's (`audioLangs` and `subLangs` objects, a
     * `seenCount` number); a single entry that is not a language tag with a whole, non-negative count is skipped
     * rather than failing the whole reply. Below [minSeen] the index has said too little to trust.
     */
    internal fun parseAvailability(body: String?, minSeen: Int): LanguageAvailability? {
        val root = body?.let { runCatching { JSONObject(it) }.getOrNull() } ?: return null
        val audio = counts(root, "audioLangs") ?: return null
        val subs = counts(root, "subLangs") ?: return null
        val rawSeen = root.opt("seenCount")
        val seen = if (rawSeen == null || rawSeen == JSONObject.NULL) 0 else wholeCount(rawSeen) ?: return null
        if (seen < minSeen) return null
        return LanguageAvailability(audioLangs = audio, subLangs = subs, seenCount = seen)
    }

    private fun counts(root: JSONObject, field: String): Map<String, Int>? {
        val value = root.opt(field)
        if (value == null || value == JSONObject.NULL) return emptyMap()
        val entries = value as? JSONObject ?: return null
        val out = HashMap<String, Int>()
        for (raw in entries.keys()) {
            val tag = raw.trim().lowercase()
            if (!languageTag.matches(tag)) continue
            val count = wholeCount(entries.opt(raw)) ?: continue
            out[tag] = saturatingSum(out[tag] ?: 0, count)
        }
        if (out.size <= MAX_INDEX_LANGUAGES) return out
        return out.entries
            .sortedWith(compareByDescending<Map.Entry<String, Int>> { it.value }.thenBy { it.key })
            .take(MAX_INDEX_LANGUAGES)
            .associate { it.key to it.value }
    }

    /** Two non-negative counts added, stopping at [Int.MAX_VALUE] rather than wrapping round to a negative. */
    private fun saturatingSum(a: Int, b: Int): Int = if (b > Int.MAX_VALUE - a) Int.MAX_VALUE else a + b

    /** A whole, non-negative JSON number as an Int (capped); anything else (a fraction, a string) is null. */
    private fun wholeCount(value: Any?): Int? {
        val number = if (value is Int) value.toLong() else if (value is Long) value else return null
        return if (number < 0) null else number.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
    }

    // MARK: - Contribute: POST /lang/contribute

    /**
     * Tell the index which languages [contentKey] is available in. Codes are folded ([foldLanguage]), each told once
     * per title and provenance while the app runs ([ContributionLedger]): Apple re-sends the whole growing set
     * every time more sources arrive, which counts the first languages again and again. Fire and forget.
     */
    suspend fun contribute(
        context: Context,
        contentKey: String,
        audioLangs: List<String>,
        subLangs: List<String>,
        provenance: String,
    ) {
        contribute(contentKey, audioLangs, subLangs, provenance, liveGates(context), baseUrl(), http, ledger)
    }

    /**
     * [contribute] on the app's own scope, for a caller that must neither wait on the network nor be able to cut
     * the send off: a detail page's effect restarts each time more sources arrive, and the page can close at any
     * moment. Never throws.
     */
    fun contributeLater(
        context: Context,
        contentKey: String,
        audioLangs: List<String>,
        subLangs: List<String>,
        provenance: String,
    ) {
        val app = context.applicationContext
        contributions.launch {
            try {
                contribute(app, contentKey, audioLangs, subLangs, provenance)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Fail-soft by contract: a contribution that cannot be made is simply not made.
            }
        }
    }

    /** Returns whether a contribution was accepted (a 2xx reply). */
    internal suspend fun contribute(
        contentKey: String,
        audioLangs: List<String>,
        subLangs: List<String>,
        provenance: String,
        gates: Gates,
        base: String,
        http: Http,
        ledger: ContributionLedger,
    ): Boolean {
        if (!gates.enabled || !gates.contribute || !gates.consented) return false
        if (provenance !in provenances) return false
        val url = langUrl(base, CONTRIBUTE_SEGMENT) ?: return false
        if (langUrl(base, contentKey) == null) return false
        val audio = ledger.reserve(contentKey, provenance, AUDIO, normalize(audioLangs))
        val subs = ledger.reserve(contentKey, provenance, SUB, normalize(subLangs))
        if (audio.isEmpty() && subs.isEmpty()) return false
        val body = JSONObject()
            .put("content_key", contentKey)
            .put("audioLangs", JSONArray(audio))
            .put("subLangs", JSONArray(subs))
            .put("provenance", provenance)
            .toString()
        // A cancellation leaves this call with the codes still reserved: the POST may already have landed.
        val response = send(http, signed("POST", url, mapOf("content-type" to "application/json"), body))
        if (response != null && response.status in 200..299) return true
        ledger.release(contentKey, provenance, AUDIO, audio)
        ledger.release(contentKey, provenance, SUB, subs)
        return false
    }

    private const val CONTRIBUTE_SEGMENT = "contribute"
    private const val AUDIO = "a"
    private const val SUB = "s"

    /**
     * The codes each title has told the index, or is telling it right now, per provenance and channel, for this run
     * of the app. A code is reserved BEFORE it is sent, so two overlapping sends never carry it twice, and a send
     * cut off after it left (the page closed mid-flight) is not repeated, since the worker may already have counted
     * it. Only a send that definitely did not land (an error status, no reply) gives its codes back. Bounded: the
     * least recently used titles are forgotten first, which at worst repeats one contribution.
     */
    internal class ContributionLedger(private val capacity: Int = 256) {
        private val told = object : LinkedHashMap<String, MutableSet<String>>(16, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, MutableSet<String>>?): Boolean =
                size > capacity
        }

        /** The [codes] not yet told for this title, now reserved for the caller's send. */
        fun reserve(contentKey: String, provenance: String, channel: String, codes: List<String>): List<String> =
            synchronized(told) {
                val already = told.getOrPut(key(contentKey, provenance, channel)) { HashSet() }
                codes.filter(already::add)
            }

        /** Gives back [codes] a send reserved but definitely did not deliver, so a later send tries them again. */
        fun release(contentKey: String, provenance: String, channel: String, codes: List<String>) {
            if (codes.isEmpty()) return
            synchronized(told) { told[key(contentKey, provenance, channel)]?.removeAll(codes.toSet()) }
        }

        private fun key(contentKey: String, provenance: String, channel: String) = "$contentKey|$provenance|$channel"
    }

    /** Folded codes ([foldLanguage]), each once, sorted; an empty or undetermined code says nothing. */
    private fun normalize(codes: List<String>): List<String> =
        codes.mapNotNull(::foldLanguage).distinct().sorted()

    // MARK: - Language codes

    /** Codes that name no particular language: undetermined, several, none, not yet coded. */
    private val noParticularLanguage = setOf("und", "mul", "zxx", "mis")

    /** Withdrawn two letter codes and the ones that replaced them; some devices still report the old ones. */
    private val withdrawnCodes = mapOf("iw" to "he", "in" to "id", "ji" to "yi")

    /** The device's own three letter (ISO 639-2/T) code for every two letter language it knows: `tat` is `tt`. */
    private val twoLetterByThree: Map<String, String> by lazy {
        val out = HashMap<String, String>()
        for (two in Locale.getISOLanguages()) {
            val three = runCatching { Locale.forLanguageTag(two).isO3Language }.getOrNull()?.lowercase(Locale.ROOT)
            if (three != null && three.length == 3) out.putIfAbsent(three, withdrawnCodes[two] ?: two)
        }
        out
    }

    /**
     * One code per language, for the chips and for the index: lower case, region and script dropped, and a three
     * letter code folded into its two letter code where one exists. The shared player table
     * ([TrackSelector.twoLetterFromTable]) is asked first, so the spellings Matroska writes (`fre`, `ger`) and the
     * legacy subtitle codes (`pob`) fold exactly as the player folds them; then the device's own language list
     * (`tat` to `tt`, `jav` to `jv`). A three letter code with no two letter form (`yue`, `cmn`) keeps its own code
     * rather than being cut to its first two letters, which would name another language (`ta` is Tamil, not
     * Tatar). Withdrawn codes take their current spelling (`iw` to `he`). Null for an empty, undetermined or
     * malformed code.
     */
    fun foldLanguage(raw: String?): String? {
        val base = raw?.trim()?.lowercase(Locale.ROOT)?.split('-', '_')?.first() ?: return null
        if (base.length !in 2..3 || !base.all { it in 'a'..'z' } || base in noParticularLanguage) return null
        val folded = when (base.length) {
            2 -> base
            else -> TrackSelector.twoLetterFromTable(base) ?: twoLetterByThree[base] ?: base
        }
        return withdrawnCodes[folded] ?: folded
    }

    // MARK: - Transport

    /** `<base>/lang/<segment>`, the segment percent-encoded as one opaque path segment (a `/` cannot split it). */
    private fun langUrl(base: String, segment: String): String? {
        if (segment.isBlank() || segment.length > MAX_CONTENT_KEY_LENGTH) return null
        return base.trimEnd('/') + "/lang/" + encodeSegment(segment)
    }

    private fun encodeSegment(segment: String): String {
        val out = StringBuilder()
        for (byte in segment.toByteArray(Charsets.UTF_8)) {
            val character = (byte.toInt() and 0xFF).toChar()
            if (character.isLetterOrDigit() && character.code < 0x80 || character in "-._~:@") {
                out.append(character)
            } else {
                out.append('%').append("%02X".format(byte.toInt() and 0xFF))
            }
        }
        return out.toString()
    }

    /** The request with the edge signature stamped for its method and path, as Apple stamps it. */
    private fun signed(method: String, url: String, headers: Map<String, String>, body: String?): Request? {
        val parsed = runCatching { URL(url) }.getOrNull() ?: return null
        val signature = VortXEdgeAuth.signingHeaders(method, parsed)
        val stamped = if (signature == null) headers else headers + mapOf(
            VortXEdgeAuth.tsHeaderName() to signature.ts,
            VortXEdgeAuth.kidHeaderName() to signature.kid,
            VortXEdgeAuth.sigHeaderName() to signature.sig,
        )
        return Request(method, url, stamped, body)
    }

    private suspend fun send(http: Http, request: Request?): Response? {
        request ?: return null
        return try {
            http.send(request)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
    }

    /** The app's transport: one bounded HttpURLConnection exchange on the IO dispatcher, never a redirect. */
    private object UrlConnectionHttp : Http {
        override suspend fun send(request: Request): Response? = withContext(Dispatchers.IO) {
            var connection: HttpURLConnection? = null
            try {
                connection = (URL(request.url).openConnection() as HttpURLConnection).apply {
                    requestMethod = request.method
                    connectTimeout = TIMEOUT_MS
                    readTimeout = TIMEOUT_MS
                    useCaches = false
                    instanceFollowRedirects = false
                    request.headers.forEach { (name, value) -> setRequestProperty(name, value) }
                }
                request.body?.let { body ->
                    connection.doOutput = true
                    connection.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
                }
                val status = connection.responseCode
                val text = if (status in 200..299) connection.inputStream.use(::boundedText) else null
                Response(status, text)
            } catch (_: IOException) {
                null
            } finally {
                connection?.disconnect()
            }
        }

        private fun boundedText(input: InputStream): String? {
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                val size = input.read(buffer)
                if (size < 0) return out.toString(Charsets.UTF_8.name())
                if (size > MAX_RESPONSE_BYTES - out.size()) return null
                out.write(buffer, 0, size)
            }
        }
    }

    // MARK: - Codes from stream names

    /**
     * Explicit subtitle-context markers, Apple's list. A name carrying one describes subtitle languages, so its
     * codes are subtitle claims. A bare "sub" is checked on word boundaries separately.
     */
    private val subtitleMarkers = listOf(
        "subtitle", "subtitles", "vostfr", "korsub", "legendado", "multisub", "multi-sub",
        "esub", "esubs", "msub", "msubs", "hardsub", "softsub", "hc sub", "with subs",
    )
    private val bareSub = Regex("(?<![a-z])subs?(?![a-z])")

    /**
     * Split the language codes in stream names into audio claims and subtitle claims, Apple's
     * `audioSubCodes(fromNames:)`. Codes come from [StreamRanking.languageCodesAdvertised], the ranker's own token
     * map, so the chips and the ranker never disagree about what a name says.
     */
    fun audioSubCodes(names: List<String>): Codes {
        val audio = sortedSetOf<String>()
        val sub = sortedSetOf<String>()
        for (name in names) {
            if (name.isEmpty()) continue
            val lowered = name.lowercase()
            val codes = StreamRanking.languageCodesAdvertised(lowered)
            if (codes.isEmpty()) continue
            if (isSubtitleContext(lowered)) sub += codes else audio += codes
        }
        return Codes(audio.toList(), sub.toList())
    }

    private fun isSubtitleContext(lowered: String): Boolean =
        subtitleMarkers.any { lowered.contains(it) } || bareSub.containsMatchIn(lowered)

    // MARK: - Chips

    /**
     * The "Also available in" chips: every language the sources name, this device played, or the community has
     * seen, once each, ordered by how often the community has seen it and then by name, capped at [limit].
     * Apple's `availabilityChips`, with codes folded first ([foldLanguage]) so `eng`, `en` and `en-US` are one
     * English chip, and the community counts folded the same way.
     */
    fun availabilityChips(
        observedAudio: List<String>,
        observedSub: List<String>,
        availability: LanguageAvailability?,
        limit: Int = 8,
        label: (String) -> String = { displayLabel(it) },
    ): List<Chip> = chips(observedAudio + observedSub, communityCounts(availability), emptySet(), limit, label)

    /**
     * The ordered, capped chips for [observed] codes plus every language the community counted, except the
     * community-only languages in [contradicted]: a claim both witnesses ruled out is not brought back by the
     * same weak community mention that failed to save it.
     */
    private fun chips(
        observed: List<String>,
        weights: Map<String, Int>,
        contradicted: Set<String>,
        limit: Int,
        label: (String) -> String,
    ): List<Chip> {
        val codes = LinkedHashSet<String>()
        observed.mapNotNullTo(codes, ::foldLanguage)
        weights.keys.filterNotTo(codes) { it in contradicted }
        val labels = codes.associateWith(label)
        return codes
            .sortedWith(
                compareByDescending<String> { weights[it] ?: 0 }
                    .thenBy { labels.getValue(it) }
                    .thenBy { it },
            )
            .take(limit.coerceAtLeast(0))
            .map { Chip(code = it.uppercase(Locale.ROOT), label = labels.getValue(it)) }
    }

    /**
     * Like [availabilityChips], but an audio language a release NAME claims is dropped when both witnesses
     * contradict it: TMDB's spoken languages leave it out AND the community has seen it fewer than [minSeen] times.
     * Apple's `verifiedAvailabilityChips` (the Korean film whose release name says English).
     *
     * A missing witness (null) never contradicts. Subtitle claims are never dropped. A language this device heard
     * in a file it played ([verifiedAudio]) is a fact, not a claim, so it is never dropped either; the caller
     * passes a played file's tracks INSTEAD of its name's claims, so verified wins over claimed.
     */
    fun verifiedAvailabilityChips(
        observedAudio: List<String>,
        observedSub: List<String>,
        availability: LanguageAvailability?,
        tmdbSpoken: Set<String>?,
        minSeen: Int,
        limit: Int = 8,
        verifiedAudio: List<String> = emptyList(),
        verifiedSub: List<String> = emptyList(),
        label: (String) -> String = { displayLabel(it) },
    ): List<Chip> {
        val spoken = tmdbSpoken?.mapNotNull(::foldLanguage)?.toSet()
        val community = communityCounts(availability)
        val heard = verifiedAudio.mapNotNull(::foldLanguage).toSet()
        val (surviving, dropped) = observedAudio.mapNotNull(::foldLanguage).partition { code ->
            val tmdbContradicts = spoken != null && code !in spoken
            val communityContradicts = availability != null && (community[code] ?: 0) < minSeen
            code in heard || !(tmdbContradicts && communityContradicts)
        }
        return chips(
            observed = surviving + verifiedAudio + observedSub + verifiedSub,
            weights = community,
            contradicted = dropped.toSet(),
            limit = limit,
            label = label,
        )
    }

    /** Community counts per folded code ([foldLanguage]), audio and subtitles together, never wrapping round. */
    private fun communityCounts(availability: LanguageAvailability?): Map<String, Int> {
        availability ?: return emptyMap()
        val out = HashMap<String, Int>()
        for ((raw, count) in availability.audioLangs.entries + availability.subLangs.entries) {
            val code = foldLanguage(raw) ?: continue
            out[code] = saturatingSum(out[code] ?: 0, count.coerceAtLeast(0))
        }
        return out
    }

    /**
     * The language's name in the viewer's language ("English", "Français"), each word capitalised as Apple's
     * `.capitalized` does; the upper case code when the device has no name for it.
     */
    fun displayLabel(code: String, locale: Locale = Locale.getDefault()): String {
        val name = Locale.forLanguageTag(code).getDisplayLanguage(locale).trim()
        if (name.isEmpty() || name.equals(code, ignoreCase = true)) return code.uppercase(Locale.ROOT)
        return name.split(' ').joinToString(" ") { word ->
            word.replaceFirstChar { if (it.isLowerCase()) it.titlecase(locale) else it.toString() }
        }
    }
}
