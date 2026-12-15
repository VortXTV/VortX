package com.vortx.android.pairing

import com.google.crypto.tink.subtle.X25519
import com.vortx.android.remote.CodecFields
import com.vortx.android.remote.CodecResult
import com.vortx.android.remote.DeviceCodecSupport
import com.vortx.android.remote.DeviceCodecSupport.inRange
import com.vortx.android.remote.DeviceCodecSupport.isBlank
import com.vortx.android.remote.DeviceCodecSupport.isBoundedText
import com.vortx.android.remote.DeviceCodecSupport.isPrintableAscii
import com.vortx.android.remote.DeviceCodecSupport.utf8
import java.security.InvalidKeyException

/** Why an envelope or payload was refused. Only the code is shown or recorded, never the details inside. */
enum class SendToTvReason(val wire: String) {
    MALFORMED("malformed"),
    UNSUPPORTED_VERSION("unsupportedVersion"),
    TOO_LARGE("tooLarge"),
    BAD_KEY("badKey"),
    UNREADABLE("unreadable"),
    INVALID_PAYLOAD("invalidPayload"),
    ;

    companion object {
        fun fromWire(wire: String): SendToTvReason? = entries.firstOrNull { it.wire == wire }
    }
}

/** One thing sent to the TV. Passwords, keys and add-on addresses never print. */
sealed interface SendToTvItem {
    val type: String

    data class UsenetProvider(
        val name: String,
        val host: String,
        val port: Int,
        val useSSL: Boolean,
        val username: String,
        val password: String,
        val maxConnections: Int,
    ) : SendToTvItem {
        override val type: String get() = "usenetProvider"

        override fun toString(): String =
            "UsenetProvider(name=$name, host=$host, port=$port, useSSL=$useSSL, username=redacted, password=redacted, " +
                "maxConnections=$maxConnections)"
    }

    data class Indexer(val name: String, val endpoint: String, val apiKey: String) : SendToTvItem {
        override val type: String get() = "indexer"

        override fun toString(): String = "Indexer(name=$name, endpoint=redacted, apiKey=redacted)"
    }

    /** An add-on address can carry a private configuration, so it never prints. */
    data class Addon(val url: String) : SendToTvItem {
        override val type: String get() = "addon"

        override fun toString(): String = "Addon(url=redacted)"
    }

    /** [service] is one of [SendToTvEnvelope.API_KEY_SERVICES]. */
    data class ApiKey(val service: String, val key: String) : SendToTvItem {
        override val type: String get() = "apiKey"

        override fun toString(): String = "ApiKey(service=$service, key=redacted)"
    }

    class SubtitleFile(val fileName: String, data: ByteArray, val language: String? = null) : SendToTvItem {
        private val bytes = data.copyOf()

        val data: ByteArray get() = bytes.copyOf()

        override val type: String get() = "subtitleFile"

        override fun equals(other: Any?): Boolean =
            other is SubtitleFile && other.fileName == fileName && other.language == language && other.bytes.contentEquals(bytes)

        override fun hashCode(): Int = (fileName.hashCode() * 31 + (language?.hashCode() ?: 0)) * 31 + bytes.contentHashCode()

        override fun toString(): String = "SubtitleFile(fileName=$fileName, language=$language, bytes=${bytes.size})"
    }
}

/** List order is kept: the first usenet server stays the primary on the TV. */
data class SendToTvPayload(val items: List<SendToTvItem>)

/** A one time X25519 key pair: the TV's session, or a phone's key for one send. The private key never prints. */
class SendToTvKeyPair private constructor(val publicKey: String, privateKey: ByteArray) {
    private val privateKey = privateKey.copyOf()

    /** The shared secret with [peer], or null for a non-canonical, low order or otherwise unusable key. */
    internal fun agree(peer: ByteArray): ByteArray? {
        if (!SendToTvEnvelope.isCanonicalPublicKey(peer)) return null
        val secret = try {
            X25519.computeSharedSecret(privateKey, peer)
        } catch (_: InvalidKeyException) {
            return null
        }
        return secret.takeIf { bytes -> bytes.any { it.toInt() != 0 } }
    }

    override fun toString(): String = "SendToTvKeyPair(publicKey=$publicKey)"

    companion object {
        fun generate(): SendToTvKeyPair {
            val raw = X25519.generatePrivateKey()
            return SendToTvKeyPair(DeviceCodecSupport.b64url(X25519.publicFromPrivate(raw)), raw)
        }

        /** Restores a key pair from its raw 32 byte private key, or null for any other size. */
        fun fromPrivateKey(raw: ByteArray): SendToTvKeyPair? {
            if (raw.size != 32) return null
            val public = try {
                X25519.publicFromPrivate(raw)
            } catch (_: InvalidKeyException) {
                return null
            }
            return SendToTvKeyPair(DeviceCodecSupport.b64url(public), raw)
        }
    }
}

class SendToTvSealed(val envelope: String, val matchCode: String) {
    override fun toString(): String = "SendToTvSealed(matchCode=$matchCode)"
}

data class SendToTvOpened(val payload: SendToTvPayload, val matchCode: String, val senderPublicKey: String)

/**
 * Send to TV: the end to end envelope that carries usenet servers, indexers, add-on addresses, API keys and a
 * subtitle file from a phone to a TV, so nobody types a password with a remote. The Android twin of
 * SendToTVEnvelope.swift and sendToTv.ts, held to the same bytes by scripts/tests/fixtures/send-to-tv-vectors.json.
 *
 * It reuses the existing pairing primitive (X25519, HKDF-SHA256, AES-256-GCM with the nonce in front, as in
 * `com.vortx.android.sync.VortXPairingCrypto`) under its own salt and info, with both public keys bound into the
 * derivation. The TV shows a QR code with its one time public key; the phone seals to it and both screens show a six
 * digit matching code derived from the shared secret, so a relay that swapped keys cannot make the codes agree. The
 * TV saves nothing until the viewer confirms the codes match, and drops its key pair after the first accepted send.
 *
 * Dark: nothing in the app calls this yet. The relay that would carry the envelope does not exist.
 */
object SendToTvEnvelope {
    const val VERSION = 1
    const val SALT = "vortx-send-to-tv-salt-v1"
    const val INFO = "vortx-send-to-tv-v1"
    const val MATCH_INFO = "vortx-send-to-tv-match-v1"
    const val AAD = "vortx/send-to-tv/v1"
    const val MATCH_DIGITS = 6
    const val PUBLIC_KEY_BYTES = 32
    const val NONCE_BYTES = 12
    const val TAG_BYTES = 16
    const val MAX_PAYLOAD_BYTES = 3_145_728
    const val MAX_ENVELOPE_BYTES = 4_195_328
    const val MAX_SUBTITLE_BYTES = 2_097_152
    const val MAX_ITEMS = 32
    const val MAX_USENET_PROVIDERS = 16
    /** What the indexer stores on every TV hold: 8 indexers, names up to 100 bytes. Server names share the name limit. */
    const val MAX_INDEXERS = 8
    const val MAX_ADDONS = 30
    const val MAX_SUBTITLE_FILES = 1
    const val MAX_NAME_BYTES = 100
    const val MAX_HOST_BYTES = 253
    const val MAX_CREDENTIAL_BYTES = 256
    const val MAX_URL_BYTES = 2048
    const val MAX_API_KEY_BYTES = 512
    const val MAX_FILE_NAME_BYTES = 255
    const val MAX_CONNECTIONS = 100
    val API_KEY_SERVICES = listOf("allDebrid", "fanart", "mdblist", "premiumize", "realDebrid", "skipdb", "tmdb", "torBox")

    /** Every item type with its required and optional fields (besides `type`). */
    val ITEM_FIELDS: Map<String, CodecFields> = linkedMapOf(
        "usenetProvider" to CodecFields(listOf("host", "maxConnections", "name", "password", "port", "useSSL", "username")),
        "indexer" to CodecFields(listOf("apiKey", "endpoint", "name")),
        "addon" to CodecFields(listOf("url")),
        "apiKey" to CodecFields(listOf("key", "service")),
        "subtitleFile" to CodecFields(listOf("data", "fileName"), listOf("language")),
    )

    private val HOST_LABEL = Regex("^[A-Za-z0-9-]+$")
    private val LANGUAGE = Regex("^[A-Za-z0-9-]{2,35}$")
    private const val MATCH_MODULUS = 1_000_000L

    // ---- payload rules ----

    private fun isName(value: Any?): Boolean = isBoundedText(value, 1, MAX_NAME_BYTES) && !isBlank(value as String)

    private fun isBareHost(value: Any?): Boolean {
        if (value !is String || value.length !in 1..MAX_HOST_BYTES || !isPrintableAscii(value)) return false
        return value.split(".").all { it.length in 1..63 && !it.startsWith("-") && !it.endsWith("-") && HOST_LABEL.matches(it) }
    }

    private fun isUrl(value: Any?, schemes: List<String>): Boolean {
        if (value !is String || value.length > MAX_URL_BYTES || !isPrintableAscii(value)) return false
        return schemes.any { value.startsWith(it) && value.length > it.length && value[it.length] != '/' }
    }

    private fun isAsciiKey(value: Any?, maximum: Int): Boolean = value is String && value.length in 1..maximum && isPrintableAscii(value)

    private fun isFileName(value: Any?): Boolean =
        isBoundedText(value, 1, MAX_FILE_NAME_BYTES) && (value as String).let {
            !isBlank(it) && '/' !in it && '\\' !in it && it != "." && it != ".."
        }

    private fun isValidItem(item: Any?): Boolean {
        if (item !is Map<*, *>) return false
        val type = item["type"] as? String ?: return false
        val shape = ITEM_FIELDS[type] ?: return false
        val present = item.keys.filterIsInstance<String>().toSet() - "type"
        if (present.size != item.size - 1 || !present.containsAll(shape.required)) return false
        if (!(shape.required + shape.optional).containsAll(present)) return false
        return when (type) {
            "usenetProvider" -> isName(item["name"]) && isBareHost(item["host"]) && inRange(item["port"], 1, 65_535) &&
                item["useSSL"] is Boolean && inRange(item["maxConnections"], 1, MAX_CONNECTIONS.toLong()) &&
                isBoundedText(item["username"], 1, MAX_CREDENTIAL_BYTES) && isBoundedText(item["password"], 1, MAX_CREDENTIAL_BYTES)
            "indexer" -> isName(item["name"]) && isUrl(item["endpoint"], listOf("https://")) &&
                isAsciiKey(item["apiKey"], MAX_CREDENTIAL_BYTES)
            "addon" -> isUrl(item["url"], listOf("https://", "http://"))
            "apiKey" -> item["service"] in API_KEY_SERVICES && isAsciiKey(item["key"], MAX_API_KEY_BYTES)
            "subtitleFile" -> {
                val data = (item["data"] as? String)?.let(DeviceCodecSupport::unb64url)
                val language = item["language"]
                isFileName(item["fileName"]) && (!item.containsKey("language") || (language is String && LANGUAGE.matches(language))) &&
                    data != null && data.size in 1..MAX_SUBTITLE_BYTES
            }
            else -> false
        }
    }

    /** Null when the canonical payload object is a valid v1 payload, otherwise why it is refused. */
    private fun payloadReason(payload: Map<String, Any?>?): SendToTvReason? {
        val version = payload?.get("v")
        if (payload == null || version !is Long || version < 1) return SendToTvReason.INVALID_PAYLOAD
        if (version != VERSION.toLong()) return SendToTvReason.UNSUPPORTED_VERSION
        val items = payload["items"]
        if (payload.keys != setOf("items", "v") || items !is List<*> || items.size !in 1..MAX_ITEMS) return SendToTvReason.INVALID_PAYLOAD
        if (!items.all(::isValidItem)) return SendToTvReason.INVALID_PAYLOAD
        val typed = items.filterIsInstance<Map<*, *>>()
        fun count(type: String) = typed.count { it["type"] == type }
        val services = typed.filter { it["type"] == "apiKey" }.map { it["service"] }
        val urls = typed.filter { it["type"] == "addon" }.map { it["url"] }
        val withinLimits = count("usenetProvider") <= MAX_USENET_PROVIDERS && count("indexer") <= MAX_INDEXERS &&
            count("addon") <= MAX_ADDONS && count("subtitleFile") <= MAX_SUBTITLE_FILES &&
            services.toSet().size == services.size && urls.toSet().size == urls.size
        return if (withinLimits) null else SendToTvReason.INVALID_PAYLOAD
    }

    private fun SendToTvItem.wireFields(): Map<String, Any?> = when (this) {
        is SendToTvItem.UsenetProvider -> linkedMapOf(
            "type" to type, "name" to name, "host" to host, "port" to port.toLong(), "useSSL" to useSSL,
            "username" to username, "password" to password, "maxConnections" to maxConnections.toLong(),
        )
        is SendToTvItem.Indexer -> linkedMapOf("type" to type, "name" to name, "endpoint" to endpoint, "apiKey" to apiKey)
        is SendToTvItem.Addon -> linkedMapOf("type" to type, "url" to url)
        is SendToTvItem.ApiKey -> linkedMapOf("type" to type, "service" to service, "key" to key)
        is SendToTvItem.SubtitleFile -> linkedMapOf<String, Any?>("type" to type, "fileName" to fileName, "data" to DeviceCodecSupport.b64url(data))
            .also { fields -> language?.let { fields["language"] = it } }
    }

    private fun itemFrom(fields: Map<*, *>): SendToTvItem = when (fields["type"]) {
        "usenetProvider" -> SendToTvItem.UsenetProvider(
            fields["name"] as String, fields["host"] as String, (fields["port"] as Long).toInt(), fields["useSSL"] as Boolean,
            fields["username"] as String, fields["password"] as String, (fields["maxConnections"] as Long).toInt(),
        )
        "indexer" -> SendToTvItem.Indexer(fields["name"] as String, fields["endpoint"] as String, fields["apiKey"] as String)
        "addon" -> SendToTvItem.Addon(fields["url"] as String)
        "apiKey" -> SendToTvItem.ApiKey(fields["service"] as String, fields["key"] as String)
        else -> SendToTvItem.SubtitleFile(
            fields["fileName"] as String,
            requireNotNull(DeviceCodecSupport.unb64url(fields["data"] as String)) { "checked by isValidItem" },
            fields["language"] as String?,
        )
    }

    /** The canonical bytes of a valid payload, or why it cannot travel. */
    fun encodePayload(payload: SendToTvPayload): CodecResult<ByteArray, SendToTvReason> {
        val plain = mapOf("items" to payload.items.map { it.wireFields() }, "v" to VERSION.toLong())
        payloadReason(plain)?.let { return CodecResult.Refused(it) }
        val encoded = DeviceCodecSupport.canonicalEncode(plain) ?: return CodecResult.Refused(SendToTvReason.INVALID_PAYLOAD)
        return if (encoded.size > MAX_PAYLOAD_BYTES) CodecResult.Refused(SendToTvReason.TOO_LARGE) else CodecResult.Ok(encoded)
    }

    /** The payload in [bytes] when they are its exact canonical form and every item is in bounds. */
    fun parsePayload(bytes: ByteArray): CodecResult<SendToTvPayload, SendToTvReason> {
        if (bytes.size > MAX_PAYLOAD_BYTES) return CodecResult.Refused(SendToTvReason.TOO_LARGE)
        val value = DeviceCodecSupport.canonicalParseObject(bytes)
        payloadReason(value)?.let { return CodecResult.Refused(it) }
        val items = (value?.get("items") as List<*>).filterIsInstance<Map<*, *>>()
        return CodecResult.Ok(SendToTvPayload(items.map(::itemFrom)))
    }

    // ---- keys and codes ----

    /** X25519 public keys must be canonical: the top bit clear and the value below 2^255 - 19. */
    internal fun isCanonicalPublicKey(key: ByteArray): Boolean {
        if (key.size != PUBLIC_KEY_BYTES || (key[31].toInt() and 0x80) != 0) return false
        if ((key[31].toInt() and 0xFF) != 0x7F || (key[0].toInt() and 0xFF) < 0xED) return true
        return (1..30).any { (key[it].toInt() and 0xFF) != 0xFF }
    }

    private class Derived(val key: ByteArray, val matchCode: String)

    private fun derive(secret: ByteArray, tvPublic: ByteArray, senderPublic: ByteArray): Derived {
        val salt = utf8(SALT)
        val key = DeviceCodecSupport.hkdfSha256(secret, salt, utf8(INFO) + tvPublic + senderPublic, 32)
        val code = DeviceCodecSupport.hkdfSha256(secret, salt, utf8(MATCH_INFO) + tvPublic + senderPublic, 4)
        val number = code.fold(0L) { total, byte -> (total shl 8) or (byte.toLong() and 0xFF) }
        return Derived(key, (number % MATCH_MODULUS).toString().padStart(MATCH_DIGITS, '0'))
    }

    private fun matchCode(ours: SendToTvKeyPair, peerText: String, oursIsTv: Boolean): CodecResult<String, SendToTvReason> {
        val own = DeviceCodecSupport.unb64url(ours.publicKey)
        val peer = DeviceCodecSupport.unb64url(peerText)
        if (own?.size != PUBLIC_KEY_BYTES || peer == null || peer.size != PUBLIC_KEY_BYTES) {
            return CodecResult.Refused(SendToTvReason.MALFORMED)
        }
        val secret = ours.agree(peer) ?: return CodecResult.Refused(SendToTvReason.BAD_KEY)
        val derived = if (oursIsTv) derive(secret, own, peer) else derive(secret, peer, own)
        return CodecResult.Ok(derived.matchCode)
    }

    /** The code the TV shows once a phone's public key arrives. */
    fun matchCodeOnTv(tv: SendToTvKeyPair, senderPublicKey: String): CodecResult<String, SendToTvReason> =
        matchCode(tv, senderPublicKey, oursIsTv = true)

    /** The code the phone shows for the TV it scanned. */
    fun matchCodeOnSender(sender: SendToTvKeyPair, tvPublicKey: String): CodecResult<String, SendToTvReason> =
        matchCode(sender, tvPublicKey, oursIsTv = false)

    /** For a screen that asks the viewer to type the other screen's code: compares without an early exit. */
    fun matchCodesEqual(a: String, b: String): Boolean = DeviceCodecSupport.constantTimeEquals(a, b)

    // ---- sealing and opening ----

    /** Phone side: seals the payload to the TV's scanned public key with a fresh key pair and nonce. */
    fun sealForTv(payload: SendToTvPayload, tvPublicKey: String): CodecResult<SendToTvSealed, SendToTvReason> =
        seal(payload, tvPublicKey, SendToTvKeyPair.generate(), DeviceCodecSupport.randomBytes(NONCE_BYTES))

    /** Shared vectors only: a fixed sender key and nonce make the envelope repeatable, which the app must never be. */
    fun sealForTvUsingFixedKeys(
        payload: SendToTvPayload,
        tvPublicKey: String,
        senderPrivateKey: ByteArray,
        nonce: ByteArray,
    ): CodecResult<SendToTvSealed, SendToTvReason> {
        val sender = SendToTvKeyPair.fromPrivateKey(senderPrivateKey) ?: return CodecResult.Refused(SendToTvReason.BAD_KEY)
        return seal(payload, tvPublicKey, sender, nonce)
    }

    private fun seal(
        payload: SendToTvPayload,
        tvPublicKey: String,
        sender: SendToTvKeyPair,
        nonce: ByteArray,
    ): CodecResult<SendToTvSealed, SendToTvReason> {
        val tvPublic = DeviceCodecSupport.unb64url(tvPublicKey)
        val senderPublic = DeviceCodecSupport.unb64url(sender.publicKey)
        if (tvPublic?.size != PUBLIC_KEY_BYTES || senderPublic?.size != PUBLIC_KEY_BYTES || nonce.size != NONCE_BYTES ||
            tvPublic == null || senderPublic == null
        ) {
            return CodecResult.Refused(SendToTvReason.MALFORMED)
        }
        val plain = when (val encoded = encodePayload(payload)) {
            is CodecResult.Ok -> encoded.value
            is CodecResult.Refused -> return encoded
        }
        val secret = sender.agree(tvPublic) ?: return CodecResult.Refused(SendToTvReason.BAD_KEY)
        val derived = derive(secret, tvPublic, senderPublic)
        val box = nonce + DeviceCodecSupport.aesGcmSeal(derived.key, nonce, plain, utf8(AAD))
        val envelope = DeviceCodecSupport.canonicalEncode(
            mapOf("box" to DeviceCodecSupport.b64url(box), "sender" to sender.publicKey, "v" to VERSION.toLong()),
        ) ?: return CodecResult.Refused(SendToTvReason.MALFORMED)
        return CodecResult.Ok(SendToTvSealed(envelope.toString(Charsets.UTF_8), derived.matchCode))
    }

    /** TV side: opens an envelope with the session key pair shown in the QR code. */
    fun openOnTv(envelopeText: String, tv: SendToTvKeyPair): CodecResult<SendToTvOpened, SendToTvReason> {
        if (envelopeText.length > MAX_ENVELOPE_BYTES) return CodecResult.Refused(SendToTvReason.TOO_LARGE)
        val data = utf8(envelopeText)
        if (data.size > MAX_ENVELOPE_BYTES) return CodecResult.Refused(SendToTvReason.TOO_LARGE)
        val envelope = DeviceCodecSupport.canonicalParseObject(data)
        val version = envelope?.get("v")
        if (envelope == null || version !is Long || version < 1) return CodecResult.Refused(SendToTvReason.MALFORMED)
        if (version != VERSION.toLong()) return CodecResult.Refused(SendToTvReason.UNSUPPORTED_VERSION)
        if (envelope.keys != setOf("box", "sender", "v")) return CodecResult.Refused(SendToTvReason.MALFORMED)
        val senderText = envelope["sender"] as? String
        val sender = senderText?.let(DeviceCodecSupport::unb64url)
        val box = (envelope["box"] as? String)?.let(DeviceCodecSupport::unb64url)
        val overhead = NONCE_BYTES + TAG_BYTES
        if (senderText == null || sender == null || sender.size != PUBLIC_KEY_BYTES || box == null ||
            box.size !in overhead + 1..overhead + MAX_PAYLOAD_BYTES
        ) {
            return CodecResult.Refused(SendToTvReason.MALFORMED)
        }
        val tvPublic = DeviceCodecSupport.unb64url(tv.publicKey)
        if (tvPublic == null || tvPublic.size != PUBLIC_KEY_BYTES) return CodecResult.Refused(SendToTvReason.BAD_KEY)
        val secret = tv.agree(sender) ?: return CodecResult.Refused(SendToTvReason.BAD_KEY)
        val derived = derive(secret, tvPublic, sender)
        val nonce = box.copyOfRange(0, NONCE_BYTES)
        val plain = DeviceCodecSupport.aesGcmOpen(derived.key, nonce, box.copyOfRange(NONCE_BYTES, box.size), utf8(AAD))
            ?: return CodecResult.Refused(SendToTvReason.UNREADABLE)
        return when (val payload = parsePayload(plain)) {
            is CodecResult.Ok -> CodecResult.Ok(SendToTvOpened(payload.value, derived.matchCode, senderText))
            is CodecResult.Refused -> payload
        }
    }
}
