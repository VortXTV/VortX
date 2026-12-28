package com.vortx.android.party

import java.util.Base64
import org.json.JSONObject
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Same AES-256-GCM combined nonce/ciphertext/tag and AAD as the Apple codec. */
internal object WatchPartyWire {
    private val random = SecureRandom()
    private const val MAX_POSITION = 86_400_000L
    const val LOBBY = "vortx_lobby_v1"
    val browse = Control("browse", LOBBY, 0)

    data class Selection(val type: String, val id: String, val title: String, val overview: String,
        val poster: String, val season: Int, val episode: Int, val match: String? = null) {
        fun valid() = (type == "movie" || type == "series") && catalogId.matches(id) &&
            title.isNotBlank() && displayText(title, 240) && displayText(overview, 1400) &&
            (poster.isEmpty() || artwork.matches(poster)) && season in 0..99_999 && episode in 0..99_999 &&
            (match == null || WatchPartySourceMatch.valid(match))

        fun json(): JSONObject = JSONObject().put("type", type).put("id", id).put("title", title)
            .put("overview", overview).put("poster", poster).put("season", season).put("episode", episode)
            .also { if (match != null) it.put("match", match) }

        override fun toString() = "PartySelection(redacted)"

        companion object {
            private val catalogId = Regex("[A-Za-z0-9:_-]{1,128}")
            private val artwork = Regex("""/[a-zA-Z0-9_-]{1,96}[.](jpg|png|webp)""")
            private val unsafe = Regex("""(?i)(?:[a-z0-9_-]{24,}|[a-z0-9_-]+\.[a-z]{2,}\b|www\.|://|\beyj[a-z0-9_-]*\.[a-z0-9_-]+\.[a-z0-9_-]+|(?:https?|ftp|file|data|javascript|magnet|mailto|(?:(?:access|refresh|auth|id)[_ -]?)?token|pass(?:word|wd)?|bearer|authorization|(?:api|auth|session)[_ -]?key|(?:client[_ -]?)?secret|signature|cookie|credential|session[_ -]?id)\s*[:=]|\bbearer\s+\S|(?:^|\s)#{1,6}\s|__|~~)""", RegexOption.IGNORE_CASE)
            fun displayText(value: String, limit: Int): Boolean {
                if (value.length > limit || !Charsets.UTF_8.newEncoder().canEncode(value) ||
                    value.toByteArray().size > limit) return false
                val normalized = java.text.Normalizer.normalize(value, java.text.Normalizer.Form.NFKC)
                var index = 0
                while (index < normalized.length) {
                    val point = Character.codePointAt(normalized, index)
                    when (Character.getType(point)) {
                        Character.CONTROL.toInt(), Character.FORMAT.toInt(), Character.LINE_SEPARATOR.toInt(),
                        Character.PARAGRAPH_SEPARATOR.toInt() -> return false
                    }
                    if (point < 65536 && point.toChar() in "/\\@=<>[]*\u0060\ufffd") return false
                    index += Character.charCount(point)
                }
                return !unsafe.containsMatchIn(normalized)
            }

            fun parse(value: JSONObject): Selection {
                require(value.length() == if (value.has("match")) 8 else 7)
                fun coordinate(key: String) = value.strictLong(key).also { require(it <= 99_999) }.toInt()
                return Selection(value.strictString("type"), value.strictString("id"), value.strictString("title"),
                    value.strictString("overview"), value.strictString("poster"), coordinate("season"),
                    coordinate("episode"), if (value.has("match")) value.strictString("match") else null)
                    .also { require(it.valid()) }
            }
        }
    }

    data class PlaybackAdjustment(val seekToMs: Long?)

    data class Control(val action: String, val mediaId: String, val positionMs: Long, val selection: Selection? = null) {
        val playback get() = action == "play" || action == "pause" || action == "seek"
        fun needsSeek(current: Long, target: Long) =
            action == "seek" || kotlin.math.abs(current - target) > (if (action == "pause") 250L else 1500L)
        fun adjustment(current: Long, duration: Long, timing: WatchPartyLocalTiming? = null): PlaybackAdjustment? {
            if (!playback || duration <= 0L || positionMs !in 0L..86_400_000L || positionMs >= duration) return null
            // Another cut can end earlier. Keep a five-second margin on long titles,
            // without rewinding a guest already aligned to the host or that margin.
            val adjusted = (positionMs + (timing?.offsetMs ?: 0L)).coerceAtLeast(0L)
            val requested = if (adjusted < duration) adjusted else positionMs
            val target = if (duration > 30_000L) minOf(requested, duration - 5_000L) else requested
            val local = current.coerceAtLeast(0L)
            if (duration > 30_000L && requested > duration - 5_000L &&
                positionMs >= duration - 5_000L && local >= duration - 5_000L &&
                !needsSeek(local, positionMs)) return PlaybackAdjustment(null)
            fun outside(point: Long) = if (timing?.pending == true && action != "seek")
                kotlin.math.abs(local - point) > 50L else needsSeek(local, point)
            return PlaybackAdjustment(target.takeIf { outside(requested) && outside(it) })
        }
        override fun toString() = "WatchPartyControl(action=$action, positionMs=$positionMs)"
    }
    fun opaque(value: String, minimum: Int = 22, maximum: Int = 128) =
        value.length in minimum..maximum && value.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it == '_' || it == '-' }
    fun randomToken(): String = encodeUrl(ByteArray(24).also(random::nextBytes))
    fun roomKey(): ByteArray = ByteArray(32).also(random::nextBytes)
    fun encodeUrl(value: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(value)
    fun decodeUrl(value: String): ByteArray? = runCatching {
        require(opaque(value, 1, 128))
        Base64.getUrlDecoder().decode(value).also { require(encodeUrl(it) == value) }
    }.getOrNull()
    fun titleToken(videoId: String): String? {
        val bytes = runCatching {
            val encoded = Charsets.UTF_8.newEncoder()
                .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
                .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
                .encode(java.nio.CharBuffer.wrap(videoId))
            ByteArray(encoded.remaining()).also { encoded.get(it) }
        }.getOrNull() ?: return null
        if (bytes.isEmpty() || bytes.size > 512) return null
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update("vortx/watch-party/title/v1\n".toByteArray(Charsets.UTF_8))
        return encodeUrl(digest.digest(bytes))
    }
    private fun valid(c: Control): Boolean {
        if (c.action == "browse") return c == browse
        if (c.mediaId == LOBBY || c.positionMs !in 0..MAX_POSITION) return false
        if (c.selection == null) return c.playback && opaque(c.mediaId, 1, 256)
        return WatchPartySourceMatch.valid(c.mediaId) && c.selection.valid() &&
            (c.playback || (c.action == "select" && c.positionMs == 0L && c.selection.match == null))
    }
    private fun aad(room: String, term: Long, sequence: Long): ByteArray {
        require(opaque(room) && term in 1..MAX_SAFE_INTEGER && sequence in 1..MAX_SAFE_INTEGER)
        return "vortx/watch-party/v1\n$room\n$term\n$sequence".toByteArray(Charsets.UTF_8)
    }
    fun seal(control: Control, key: ByteArray, room: String, term: Long, sequence: Long): String {
        require(key.size == 32 && valid(control))
        val nonce = ByteArray(12).also(random::nextBytes)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad(room, term, sequence))
        val plain = JSONObject().put("action", control.action).put("mediaId", control.mediaId).put("positionMs", control.positionMs)
        control.selection?.let { plain.put("selection", it.json()) }
        val clear = plain.toString().toByteArray(Charsets.UTF_8)
        require(clear.size <= 6144 - 28)
        return Base64.getEncoder().encodeToString(nonce + cipher.doFinal(clear))
    }
    fun open(encoded: String, key: ByteArray, room: String, term: Long, sequence: Long): Control {
        require(key.size == 32 && encoded.length in 1..8192 && encoded.all { it.isLetterOrDigit() && it.code < 128 || it in "+/=" })
        val bytes = Base64.getDecoder().decode(encoded)
        require(bytes.size in 29..6144 && Base64.getEncoder().encodeToString(bytes) == encoded)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
        cipher.updateAAD(aad(room, term, sequence))
        val clear = cipher.doFinal(bytes.copyOfRange(12, bytes.size))
        val text = Charsets.UTF_8.newDecoder().decode(java.nio.ByteBuffer.wrap(clear)).toString().trim()
        // Android's lenient JSONObject collapses duplicates. Count only structural separators,
        // ignoring e.g. a colon or an escaped quote in the description.
        var quoted = false
        var escaped = false
        var fields = 0
        for (char in text) {
            if (escaped) escaped = false
            else if (quoted && char == '\\') escaped = true
            else if (char == '"') quoted = !quoted
            else if (!quoted && char == ':') fields++
            else if (!quoted) require(char !in "'/=;#")
        }
        require(!quoted && text.startsWith('{') && text.endsWith('}'))
        val tokener = org.json.JSONTokener(text)
        val json = tokener.nextValue() as JSONObject
        require(tokener.nextClean() == '\u0000')
        val child = if (json.has("selection")) json.getJSONObject("selection") else null
        require(json.length() == if (child == null) 3 else 4)
        require(fields == json.length() + (child?.length() ?: 0))
        return Control(json.strictString("action"), json.strictString("mediaId"), json.strictLong("positionMs"),
            child?.let(Selection::parse)).also { require(valid(it)) }
    }
}

internal const val MAX_SAFE_INTEGER = 9_007_199_254_740_991L
internal fun JSONObject.strictString(key: String): String = (get(key) as? String) ?: error("Invalid party response")
internal fun JSONObject.strictLong(key: String): Long {
    val raw = get(key)
    require(raw is Int || raw is Long) { "Invalid party response" }
    return (raw as Number).toLong().also { require(it in 0..MAX_SAFE_INTEGER) }
}
internal fun JSONObject.opaqueString(key: String): String = strictString(key).also { require(WatchPartyWire.opaque(it)) }

/** A comparison hint for eligible public sources only. It grants no playback permission. */
internal object WatchPartySourceMatch {
    // SHA-256 without base64url padding has two zero bits in its final character.
    private val digest = Regex("[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]")
    fun valid(value: String): Boolean = value.length == 43 && digest.matches(value)

    fun token(titleToken: String, videoHash: String?, videoSize: Long?,
              infoHash: String?, fileIdx: Int?, filename: String?): String? {
        if (!valid(titleToken) || !hex(videoHash, 16) || !hex(infoHash, 40)) return null
        if (videoSize != null && videoSize <= 0) return null
        if (fileIdx != null && (infoHash == null || fileIdx < 0)) return null
        val identity = when {
            videoHash != null && videoSize != null -> "video\n${videoHash.lowercase()}\n$videoSize"
            infoHash != null && fileIdx != null -> "torrent\n${infoHash.lowercase()}\n$fileIdx"
            infoHash == null && filename != null && videoSize != null && releaseName(filename) -> "file\n$filename\n$videoSize"
            else -> return null
        }
        val input = "vortx/watch-party/source/v1\n$titleToken\n$identity"
        return Base64.getUrlEncoder().withoutPadding().encodeToString(MessageDigest.getInstance("SHA-256").digest(input.toByteArray()))
    }

    private fun hex(value: String?, length: Int): Boolean =
        value == null || (value.length == length && value.any { it != '0' } &&
            value.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' })

    private val basename = Regex("""[a-z0-9\[(][a-z0-9 ._'()\[\]-]*\.(mkv|mp4|m4v|avi|webm|mov|ts|m2ts|mpg|mpeg)""")
    private val words = Regex("[a-z0-9]+")
    private val marker = Regex("""(19|20)[0-9]{2}|s[0-9]{1,4}e[0-9]{1,5}|(480|576|720|1080|1440|2160|4320)p|[48]k|bluray|webrip|webdl|remux|hdtv|dvdrip""")
    private val letters = Regex("[a-z]{2}")
    private val excluded = setOf("http", "https", "www", "com", "net", "org", "sample", "trailer")
    private val generic = setOf("video", "movie", "film", "file", "stream", "episode", "season", "series", "title", "download", "part", "disc", "cd", "untitled")

    // Require a title before a release marker. Preserve the original name byte for byte in the digest.
    private fun releaseName(name: String): Boolean {
        if (name.length > 255 || name.any { it.code >= 128 } || ".." in name) return false
        val lower = name.lowercase()
        if (!basename.matches(lower)) return false
        val tokens = words.findAll(lower).map { it.value }.toList()
        if (tokens.any { it in excluded }) return false
        var titled = false
        for (word in tokens) {
            if (marker.matches(word)) return titled
            if (word !in generic && letters.containsMatchIn(word)) titled = true
        }
        return false
    }
}
