package com.vortx.android.deeplink

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets
import java.security.MessageDigest

/**
 * A link that opens VortX at a title, an episode of it and a moment in it: the Android twin of Apple's
 * `VortXLink` and the web `vortxLink.ts`, held to one shared vectors file
 * (scripts/tests/fixtures/vortx-link-vectors.json).
 *
 * [play] asks for the title page with Play ready; it never starts playback by itself.
 */
data class VortXDeepLink(
    val type: MediaType,
    val id: String,
    val season: Int? = null,
    val episode: Int? = null,
    /** Seconds into the title (or the episode); null for no time. */
    val startSeconds: Int? = null,
    val play: Boolean = false,
) {
    /** The title page target. A linked episode is exact: it is never moved on to the next unwatched one. */
    fun toMetaItem(): MetaItem = MetaItem(
        id = id,
        type = type,
        name = id,
        preferredEpisode = if (season != null && episode != null) PreferredEpisode(season, episode) else null,
    )

    /** The app form `vortx://open?...`, or null when the parser would refuse this link. */
    fun appUrl(): String? {
        val fields = canonicalFields() ?: return null
        return buildString {
            append("vortx://open?type=").append(type.id).append("&id=").append(VortXDeepLinks.encode(id))
            fields.forEach { (name, _, value) -> append('&').append(name).append('=').append(value) }
        }
    }

    /** The web form `https://vortx.tv/watch/<type>/<id>`, or null when the parser would refuse this link. */
    fun webUrl(): String? {
        val fields = canonicalFields() ?: return null
        return buildString {
            append("https://vortx.tv/watch/").append(type.id).append('/').append(VortXDeepLinks.encode(id))
            if (fields.isNotEmpty()) append('?').append(fields.joinToString("&") { (_, name, value) -> "$name=$value" })
        }
    }

    /** The optional fields as (app name, web name, value) in written order, or null when the link would not read back. */
    private fun canonicalFields(): List<Triple<String, String, String>>? {
        val time = startSeconds?.takeIf { it != 0 }
        VortXDeepLinks.validatedLink(type.id, id, season, episode, time, play) ?: return null
        return buildList {
            if (season != null && episode != null) {
                add(Triple("season", "s", season.toString()))
                add(Triple("episode", "e", episode.toString()))
            }
            time?.let { add(Triple("t", "t", it.toString())) }
            if (play) add(Triple("play", "play", "1"))
        }
    }
}

data class VortXDeepLinkEvent(
    val target: VortXDeepLink,
    val sequence: Long,
)

/**
 * Intent admission and UI acknowledgement are separate. A delivered Intent cannot replay after
 * recreation, and its validated plain title remains pending until the shell opens Detail.
 */
internal class DeepLinkDeliveryState(
    restoredConsumedDeliveryId: String? = null,
    restoredPendingType: String? = null,
    restoredPendingId: String? = null,
    restoredPendingSequence: Long = 0L,
    restoredLaunchFingerprint: String? = null,
    restoredLatestFingerprint: String? = null,
    restoredPendingSeason: Int? = null,
    restoredPendingEpisode: Int? = null,
    restoredPendingSeconds: Int? = null,
    restoredPendingPlay: Boolean = false,
) {
    sealed interface IntentAdmission {
        data class Accepted(val event: VortXDeepLinkEvent) : IntentAdmission
        data object Replay : IntentAdmission
        data object Invalid : IntentAdmission
    }

    var consumedDeliveryId: String? = restoredConsumedDeliveryId?.takeIf { it.isNotBlank() }
        private set
    var launchFingerprint: String? = restoredLaunchFingerprint?.takeIf(::isTitleFingerprint)
        private set
    var latestFingerprint: String? = restoredLatestFingerprint?.takeIf(::isTitleFingerprint)
        private set

    var pendingEvent: VortXDeepLinkEvent? =
        if (consumedDeliveryId != null && restoredPendingSequence > 0L) {
            VortXDeepLinks.validatedLink(restoredPendingType, restoredPendingId, restoredPendingSeason,
                restoredPendingEpisode, restoredPendingSeconds, restoredPendingPlay)?.let {
                VortXDeepLinkEvent(it, restoredPendingSequence)
            }
        } else null
        private set

    private var sequence = pendingEvent?.sequence ?: 0L

    fun route(
        deliveryId: String,
        rawUrl: String?,
        coldLaunch: Boolean = false,
        retainedDeliveryId: String? = null,
    ): IntentAdmission {
        if (consumedDeliveryId == deliveryId ||
            (coldLaunch && retainedDeliveryId != null && consumedDeliveryId == retainedDeliveryId)) {
            return IntentAdmission.Replay
        }
        val title = VortXDeepLinks.parse(rawUrl) ?: return IntentAdmission.Invalid
        val fingerprint = titleFingerprint(title)
        // Android may recreate from the original raw launch Intent without our private marker.
        // Keep the cold launch fingerprint even when a newer warm Intent replaces the pending title.
        if (coldLaunch && consumedDeliveryId != null &&
            (latestFingerprint == null || fingerprint == launchFingerprint || fingerprint == latestFingerprint)) {
            return IntentAdmission.Replay
        }
        if (sequence == Long.MAX_VALUE) return IntentAdmission.Invalid
        val event = VortXDeepLinkEvent(title, ++sequence)
        if (coldLaunch) launchFingerprint = fingerprint
        latestFingerprint = fingerprint
        consumedDeliveryId = deliveryId
        pendingEvent = event
        return IntentAdmission.Accepted(event)
    }

    fun acknowledge(event: VortXDeepLinkEvent): Boolean {
        if (pendingEvent !== event) return false
        pendingEvent = null
        return true
    }
}

private fun isTitleFingerprint(value: String): Boolean =
    value.length == 64 && value.all { it in '0'..'9' || it in 'a'..'f' }

/**
 * A plain title keeps the fingerprint earlier versions saved; a link with an episode, a time or a play request adds
 * them, so a link to another episode of the same title is a new link rather than a replay.
 */
private fun titleFingerprint(title: VortXDeepLink): String {
    val extras = listOfNotNull(
        title.season?.let { "s$it" }, title.episode?.let { "e$it" }, title.startSeconds?.let { "t$it" },
        "play".takeIf { title.play },
    )
    val text = (listOf(title.type.id + ':' + title.id) + extras).joinToString("\n")
    val canonical = text.toByteArray(StandardCharsets.UTF_8)
    return MessageDigest.getInstance("SHA-256").digest(canonical).joinToString("") { byte ->
        (byte.toInt() and 0xff).toString(16).padStart(2, '0')
    }
}

object VortXDeepLinks {
    const val MAX_ID_SCALARS = 256
    const val MAX_DIGITS = 6
    const val MAX_SEASON = 9999
    const val MAX_EPISODE = 99999
    const val MAX_SECONDS = 86400

    /** The owner decision for links: a link never starts playback without the viewer pressing Play. */
    const val STARTS_PLAYBACK_WITHOUT_A_TAP = false

    private const val SCHEME = "vortx"
    private val WEB_HOSTS = setOf("vortx.tv", "www.vortx.tv")
    private const val WATCH_PREFIX = "/watch/"

    private data class Names(val season: String, val episode: String, val seconds: String, val play: String)
    private val APP_NAMES = Names("season", "episode", "t", "play")
    private val WEB_NAMES = Names("s", "e", "t", "play")

    /** What the shell does with a link once the profile is settled: open the page, wait, or forget the link. */
    enum class Admission { OPEN, HOLD, DROP }

    /**
     * The twin of Apple's `TopShelfPlan.linkDecision` for an open link. A Kids profile only opens a title from a link
     * when it is in its own Continue Watching, and waits until that list has loaded; any other profile opens it.
     */
    fun admission(isKids: Boolean, selectionLoaded: Boolean, inContinueWatching: Boolean): Admission = when {
        !isKids -> Admission.OPEN
        !selectionLoaded -> Admission.HOLD
        inContinueWatching -> Admission.OPEN
        else -> Admission.DROP
    }

    /**
     * The link [rawUrl] names, or null when it is not one of ours or does not validate. Reads the app form
     * `vortx://open?type=&id=` (season, episode, t, play) and the web form `https://vortx.tv/watch/<type>/<id>`
     * (s, e, t, play). The scheme and host compare without regard to case; the manifest filter itself only admits
     * the lowercase app form, and no https filter is registered until the site serves its association file.
     */
    fun parse(rawUrl: String?): VortXDeepLink? = runCatching { read(rawUrl ?: return null) }.getOrNull()

    private fun read(raw: String): VortXDeepLink? {
        if (raw.isEmpty() || raw.any { it.code !in 0x21..0x7E }) return null
        val beforeFragment = raw.substringBefore('#')
        val mark = beforeFragment.indexOf('?')
        val head = if (mark >= 0) beforeFragment.substring(0, mark) else beforeFragment
        val query = if (mark >= 0) beforeFragment.substring(mark + 1) else null
        val separator = head.indexOf("://")
        if (separator < 0) return null
        val scheme = head.substring(0, separator).lowercase()
        val rest = head.substring(separator + 3)
        val slash = rest.indexOf('/')
        val authority = (if (slash >= 0) rest.substring(0, slash) else rest).lowercase()
        val path = if (slash >= 0) rest.substring(slash) else ""

        if (scheme == SCHEME) {
            if (authority != "open" || (path.isNotEmpty() && path != "/") || query == null) return null
            val values = fields(query)
            return title(values["type"], values["id"], values, APP_NAMES)
        }
        if (scheme == "https" && authority in WEB_HOSTS) {
            val values = query?.let(::fields) ?: emptyMap()
            if (!path.startsWith(WATCH_PREFIX)) return null
            var parts = path.substring(WATCH_PREFIX.length).split('/')
            if (parts.size == 3 && parts[2].isEmpty()) parts = parts.dropLast(1)
            if (parts.size != 2 || parts[0].isEmpty() || parts[1].isEmpty()) return null
            return title(decode(parts[0]), decode(parts[1]), values, WEB_NAMES)
        }
        return null
    }

    private fun title(rawType: String?, rawId: String?, values: Map<String, String>, names: Names): VortXDeepLink? {
        val season = number(values[names.season], 0..MAX_SEASON) ?: return null
        val episode = number(values[names.episode], 1..MAX_EPISODE) ?: return null
        val seconds = number(values[names.seconds], 0..MAX_SECONDS) ?: return null
        val play = when (values[names.play]) {
            null, "0" -> false
            "1" -> true
            else -> return null
        }
        return validatedLink(rawType, rawId?.let(::trimAscii), season.value, episode.value,
            seconds.value?.takeIf { it != 0 }, play)
    }

    /** A present value that is not valid refuses the link, so absent and invalid must stay apart. */
    private class Present(val value: Int?)

    private fun number(raw: String?, range: IntRange): Present? {
        raw ?: return Present(null)
        if (raw.length !in 1..MAX_DIGITS || raw.any { it !in '0'..'9' }) return null
        return raw.toInt().takeIf { it in range }?.let(::Present)
    }

    /** The same title rules apply to fresh links, restored deliveries and links about to be written. */
    internal fun validatedLink(
        rawType: String?,
        id: String?,
        season: Int?,
        episode: Int?,
        startSeconds: Int?,
        play: Boolean,
    ): VortXDeepLink? {
        val title = validatedTitle(rawType, id) ?: return null
        if ((season == null) != (episode == null)) return null
        if (season != null && (title.type != MediaType.SERIES || season !in 0..MAX_SEASON)) return null
        if (episode != null && episode !in 1..MAX_EPISODE) return null
        if (startSeconds != null && startSeconds !in 1..MAX_SECONDS) return null
        if (startSeconds != null && title.type == MediaType.SERIES && season == null) return null
        return title.copy(season = season, episode = episode, startSeconds = startSeconds, play = play)
    }

    /** The plain title rules: movie or series, and an id of 1 to 256 scalars with no padding or control character. */
    internal fun validatedTitle(rawType: String?, id: String?): VortXDeepLink? {
        val type = when (rawType) {
            "movie" -> MediaType.MOVIE
            "series" -> MediaType.SERIES
            else -> return null
        }
        if (id.isNullOrEmpty() || id != trimAscii(id) || id.codePointCount(0, id.length) > MAX_ID_SCALARS) return null
        if (id.any { it.code < 0x20 || it.code == 0x7F }) return null
        return VortXDeepLink(type, id)
    }

    /** ASCII white space (tab, line feed, vertical tab, form feed, carriage return and space) off each end only. */
    private fun trimAscii(value: String): String = value.trim { it == ' ' || it.code in 0x09..0x0D }

    /** Every UTF-8 byte except letters, digits, `-`, `.`, `_`, `~` and `:` is percent encoded, in upper case hex. */
    internal fun encode(value: String): String = buildString {
        value.toByteArray(StandardCharsets.UTF_8).forEach { byte ->
            val code = byte.toInt() and 0xff
            val char = code.toChar()
            if (char in 'A'..'Z' || char in 'a'..'z' || char in '0'..'9' || char in "-._~:") append(char)
            else append('%').append(HEX[code shr 4]).append(HEX[code and 0x0f])
        }
    }

    private const val HEX = "0123456789ABCDEF"

    /** Query fields split on `&` and the first `=`; empty fields are skipped and the first repeated name wins. */
    private fun fields(rawQuery: String): Map<String, String> = buildMap {
        rawQuery.split('&').filter { it.isNotEmpty() }.forEach { field ->
            val separator = field.indexOf('=')
            val rawName = if (separator >= 0) field.substring(0, separator) else field
            val rawValue = if (separator >= 0) field.substring(separator + 1) else ""
            val name = decode(rawName)
            val value = decode(rawValue)
            if (name !in this) put(name, value)
        }
    }

    /** RFC 3986 decoding as strict UTF-8: `+` is data, never a space, and a bad escape throws. */
    private fun decode(value: String): String {
        val output = StringBuilder(value.length)
        var index = 0
        while (index < value.length) {
            if (value[index] != '%') {
                output.append(value[index++])
                continue
            }

            val bytes = ByteArrayOutputStream()
            while (index < value.length && value[index] == '%') {
                if (index + 2 >= value.length) throw IllegalArgumentException("Incomplete percent escape")
                val high = Character.digit(value[index + 1], 16)
                val low = Character.digit(value[index + 2], 16)
                if (high < 0 || low < 0) throw IllegalArgumentException("Invalid percent escape")
                bytes.write((high shl 4) or low)
                index += 3
            }

            val decoder = StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
            output.append(decoder.decode(ByteBuffer.wrap(bytes.toByteArray())))
        }
        return output.toString()
    }
}
