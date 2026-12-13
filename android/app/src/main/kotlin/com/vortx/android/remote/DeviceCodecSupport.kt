package com.vortx.android.remote

import java.io.ByteArrayOutputStream
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Either the value or the one reason it was refused. [Ok] never prints its value, because a value can carry
 * credentials; a refusal is only a reason code, never key or message bytes.
 */
sealed interface CodecResult<out T, out R> {
    class Ok<out T>(val value: T) : CodecResult<T, Nothing> {
        override fun toString(): String = "Ok(redacted)"
    }

    data class Refused<out R>(val reason: R) : CodecResult<Nothing, R>
}

/** The fields a command or item type must carry and may carry, besides `type`. */
data class CodecFields(val required: List<String>, val optional: List<String> = emptyList())

/**
 * Shared building blocks for the device link command codec ([DeviceLinkWire]) and the send-to-TV envelope
 * (`com.vortx.android.pairing.SendToTvEnvelope`): the Android twin of DeviceCodecSupport.swift and deviceCodec.ts.
 * One canonical JSON form that every twin writes and accepts byte for byte (sorted keys, no spaces, safe integers
 * only, strict UTF-8), strict unpadded base64url, a constant time comparison, HKDF-SHA256 and AES-256-GCM.
 *
 * Dark: nothing in the app calls this yet. The relays that would carry these frames do not exist.
 */
object DeviceCodecSupport {
    const val MAX_SAFE_INTEGER = 9_007_199_254_740_991L

    /** The deepest nesting any codec needs: a payload object, its item list, one item object. */
    const val CANONICAL_MAX_DEPTH = 3

    private val random = SecureRandom()

    // The Unicode space separators, the line and paragraph separators and the byte order mark. Every twin uses this
    // one set, because each platform's own trim differs (only JavaScript drops U+FEFF). Controls are refused first.
    private val BLANK_CODE_POINTS: Set<Int> =
        setOf(0x20, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF) + (0x2000..0x200A)

    // ---- text rules ----

    /** False for a lone surrogate, which other platforms cannot hold in a string at all. */
    fun isWellFormed(text: String): Boolean {
        var i = 0
        while (i < text.length) {
            val unit = text[i]
            if (unit.isHighSurrogate()) {
                if (i + 1 >= text.length || !text[i + 1].isLowSurrogate()) return false
                i += 2
            } else if (unit.isLowSurrogate()) {
                return false
            } else {
                i += 1
            }
        }
        return true
    }

    /** C0 and C1 control characters, which no codec field accepts. */
    fun hasControl(text: String): Boolean = text.any { it.code <= 0x1F || it.code in 0x7F..0x9F }

    /** True when every character is a space of some kind, so a name would show as nothing. */
    fun isBlank(text: String): Boolean = text.all { it.code in BLANK_CODE_POINTS }

    /** Every character is printable ASCII from [low] (0x21 leaves out the space) to 0x7E. */
    fun isPrintableAscii(text: String, low: Int = 0x21): Boolean = text.all { it.code in low..0x7E }

    fun utf8(text: String): ByteArray = text.toByteArray(Charsets.UTF_8)

    /** Well formed text of [minimum] to [maximum] UTF-8 bytes with no control characters. */
    fun isBoundedText(value: Any?, minimum: Int, maximum: Int): Boolean {
        if (value !is String || !isWellFormed(value) || hasControl(value)) return false
        return utf8(value).size in minimum..maximum
    }

    fun inRange(value: Any?, low: Long, high: Long): Boolean = value is Long && value in low..high

    // ---- comparisons ----

    /** Equal lengths are compared without an early exit, so the time taken never depends on where bytes differ. */
    fun constantTimeEquals(a: ByteArray, b: ByteArray): Boolean {
        if (a.size != b.size) return false
        var difference = 0
        for (i in a.indices) difference = difference or (a[i].toInt() xor b[i].toInt())
        return difference == 0
    }

    fun constantTimeEquals(a: String, b: String): Boolean = constantTimeEquals(utf8(a), utf8(b))

    // ---- base64url, unpadded and canonical ----

    fun b64url(data: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(data)

    /** Null for padding, the standard alphabet, stray low bits or any other non-canonical spelling. */
    fun unb64url(text: String): ByteArray? {
        if (text.length % 4 == 1 || text.any { !(it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it == '-' || it == '_') }) {
            return null
        }
        val decoded = try {
            Base64.getUrlDecoder().decode(text)
        } catch (_: IllegalArgumentException) {
            return null
        }
        return if (b64url(decoded) == text) decoded else null
    }

    // ---- canonical JSON ----

    private val byteOrder = Comparator<ByteArray> { a, b ->
        val length = minOf(a.size, b.size)
        for (i in 0 until length) {
            val difference = (a[i].toInt() and 0xFF) - (b[i].toInt() and 0xFF)
            if (difference != 0) return@Comparator difference
        }
        a.size - b.size
    }

    /**
     * The one byte form every twin writes for maps of String keys, lists, String, Long (Int is widened), Boolean
     * and null. Null when a value is outside that set, unsafe, nested too deep or not well formed.
     */
    fun canonicalEncode(value: Any?): ByteArray? {
        val out = StringBuilder()
        return if (encodeValue(value, 0, out)) utf8(out.toString()) else null
    }

    private fun encodeValue(value: Any?, depth: Int, out: StringBuilder): Boolean {
        when (value) {
            null -> out.append("null")
            is Boolean -> out.append(value.toString())
            is Int -> return encodeValue(value.toLong(), depth, out)
            is Long -> {
                if (value !in -MAX_SAFE_INTEGER..MAX_SAFE_INTEGER) return false
                out.append(value.toString())
            }
            is String -> {
                if (!isWellFormed(value)) return false
                appendString(value, out)
            }
            is List<*> -> {
                if (depth + 1 > CANONICAL_MAX_DEPTH) return false
                out.append('[')
                for ((index, element) in value.withIndex()) {
                    if (index > 0) out.append(',')
                    if (!encodeValue(element, depth + 1, out)) return false
                }
                out.append(']')
            }
            is Map<*, *> -> {
                if (depth + 1 > CANONICAL_MAX_DEPTH) return false
                val keys = value.keys.map { it as? String ?: return false }
                if (!keys.all(::isWellFormed)) return false
                out.append('{')
                for ((index, key) in keys.sortedWith(compareBy(byteOrder) { utf8(it) }).withIndex()) {
                    if (index > 0) out.append(',')
                    appendString(key, out)
                    out.append(':')
                    if (!encodeValue(value[key], depth + 1, out)) return false
                }
                out.append('}')
            }
            else -> return false
        }
        return true
    }

    /** Escapes exactly as JSON.stringify does: short forms for seven characters, \u00xx for other controls. */
    private fun appendString(text: String, out: StringBuilder) {
        out.append('"')
        for (ch in text) {
            when (ch.code) {
                0x22 -> out.append("\\\"")
                0x5C -> out.append("\\\\")
                0x08 -> out.append("\\b")
                0x0C -> out.append("\\f")
                0x0A -> out.append("\\n")
                0x0D -> out.append("\\r")
                0x09 -> out.append("\\t")
                in 0x00..0x1F -> out.append("\\u00").append(HEX[ch.code shr 4]).append(HEX[ch.code and 0xF])
                else -> out.append(ch)
            }
        }
        out.append('"')
    }

    private const val HEX = "0123456789abcdef"

    /** The object when [bytes] are exactly its own canonical form (strict UTF-8 included), else null. */
    fun canonicalParseObject(bytes: ByteArray): Map<String, Any?>? {
        val parser = CanonicalParser(bytes)
        @Suppress("UNCHECKED_CAST")
        return parser.parse() as? Map<String, Any?>
    }

    private object NotCanonical

    private class CanonicalParser(private val bytes: ByteArray) {
        private var position = 0

        fun parse(): Any? {
            val value = value(0)
            return if (value !== NotCanonical && position == bytes.size) value else NotCanonical
        }

        private fun at(index: Int): Int = if (index < bytes.size) bytes[index].toInt() and 0xFF else -1

        private fun literal(word: String, value: Any?): Any? {
            for (i in word.indices) if (at(position + i) != word[i].code) return NotCanonical
            position += word.length
            return value
        }

        private fun value(depth: Int): Any? = when (val byte = at(position)) {
            0x7B -> objectValue(depth + 1)
            0x5B -> arrayValue(depth + 1)
            0x22 -> string() ?: NotCanonical
            0x74 -> literal("true", true)
            0x66 -> literal("false", false)
            0x6E -> literal("null", null)
            else -> if (byte == 0x2D || byte in 0x30..0x39) integer() ?: NotCanonical else NotCanonical
        }

        private fun objectValue(depth: Int): Any? {
            if (depth > CANONICAL_MAX_DEPTH) return NotCanonical
            position += 1
            val out = LinkedHashMap<String, Any?>()
            if (at(position) == 0x7D) {
                position += 1
                return out
            }
            var previous: ByteArray? = null
            while (true) {
                val start = position
                val key = string() ?: return NotCanonical
                val keyBytes = bytes.copyOfRange(start, position)
                if (previous != null && byteOrder.compare(previous, keyBytes) >= 0) return NotCanonical
                previous = keyBytes
                if (at(position) != 0x3A) return NotCanonical
                position += 1
                val member = value(depth)
                if (member === NotCanonical) return NotCanonical
                out[key] = member
                val next = at(position)
                position += 1
                if (next == 0x7D) return out
                if (next != 0x2C) return NotCanonical
            }
        }

        private fun arrayValue(depth: Int): Any? {
            if (depth > CANONICAL_MAX_DEPTH) return NotCanonical
            position += 1
            val out = ArrayList<Any?>()
            if (at(position) == 0x5D) {
                position += 1
                return out
            }
            while (true) {
                val element = value(depth)
                if (element === NotCanonical) return NotCanonical
                out += element
                val next = at(position)
                position += 1
                if (next == 0x5D) return out
                if (next != 0x2C) return NotCanonical
            }
        }

        private fun string(): String? {
            if (at(position) != 0x22) return null
            position += 1
            val collected = ByteArrayOutputStream()
            while (true) {
                val byte = at(position)
                position += 1
                when {
                    byte < 0 -> return null
                    byte == 0x22 -> return strictUtf8(collected.toByteArray())
                    byte < 0x20 -> return null
                    byte != 0x5C -> collected.write(byte)
                    else -> collected.write(escape() ?: return null)
                }
            }
        }

        private fun escape(): Int? {
            val escape = at(position)
            position += 1
            SHORT_ESCAPES[escape]?.let { return it }
            if (escape != 0x75 || position + 4 > bytes.size) return null
            val digits = String(bytes, position, 4, Charsets.ISO_8859_1)
            position += 4
            if (!digits.startsWith("00") || !digits.all { it in HEX }) return null
            val unit = digits.toInt(16)
            return if (unit < 0x20 && unit !in SHORT_ESCAPED) unit else null
        }

        private fun integer(): Long? {
            val start = position
            if (at(position) == 0x2D) position += 1
            val first = position
            while (at(position) in 0x30..0x39) position += 1
            val digits = position - first
            if (digits == 0 || digits > 16) return null
            if (at(first) == 0x30 && (digits > 1 || first > start)) return null
            val value = String(bytes, start, position - start, Charsets.ISO_8859_1).toLong()
            return if (value in -MAX_SAFE_INTEGER..MAX_SAFE_INTEGER) value else null
        }
    }

    private val SHORT_ESCAPES = mapOf(0x22 to 0x22, 0x5C to 0x5C, 0x62 to 0x08, 0x66 to 0x0C, 0x6E to 0x0A, 0x72 to 0x0D, 0x74 to 0x09)
    private val SHORT_ESCAPED = setOf(0x08, 0x09, 0x0A, 0x0C, 0x0D)

    /** Decodes UTF-8 only when it is well formed: no overlong forms, encoded surrogates or values past U+10FFFF. */
    fun strictUtf8(data: ByteArray): String? {
        var i = 0
        fun continuation(index: Int, low: Int = 0x80, high: Int = 0xBF): Boolean =
            index < data.size && (data[index].toInt() and 0xFF) in low..high
        while (i < data.size) {
            val lead = data[i].toInt() and 0xFF
            val length = when {
                lead < 0x80 -> 1
                lead in 0xC2..0xDF -> if (continuation(i + 1)) 2 else return null
                lead == 0xE0 -> if (continuation(i + 1, 0xA0) && continuation(i + 2)) 3 else return null
                lead in 0xE1..0xEC || lead in 0xEE..0xEF -> if (continuation(i + 1) && continuation(i + 2)) 3 else return null
                lead == 0xED -> if (continuation(i + 1, 0x80, 0x9F) && continuation(i + 2)) 3 else return null
                lead == 0xF0 -> if (continuation(i + 1, 0x90) && continuation(i + 2) && continuation(i + 3)) 4 else return null
                lead in 0xF1..0xF3 -> if (continuation(i + 1) && continuation(i + 2) && continuation(i + 3)) 4 else return null
                lead == 0xF4 -> if (continuation(i + 1, 0x80, 0x8F) && continuation(i + 2) && continuation(i + 3)) 4 else return null
                else -> return null
            }
            i += length
        }
        return String(data, Charsets.UTF_8)
    }

    // ---- crypto ----

    fun randomBytes(count: Int): ByteArray = ByteArray(count).also(random::nextBytes)

    fun sha256(data: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(data)

    /** HKDF-SHA256 (RFC 5869), extract then expand, to [length] bytes. */
    fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
        val extract = Mac.getInstance("HmacSHA256")
        extract.init(SecretKeySpec(salt, "HmacSHA256"))
        val prk = extract.doFinal(ikm)
        val expand = Mac.getInstance("HmacSHA256")
        expand.init(SecretKeySpec(prk, "HmacSHA256"))
        val out = ByteArrayOutputStream()
        var previous = ByteArray(0)
        var counter = 1
        while (out.size() < length) {
            expand.update(previous)
            expand.update(info)
            previous = expand.doFinal(byteArrayOf(counter.toByte()))
            out.write(previous)
            counter += 1
        }
        return out.toByteArray().copyOf(length)
    }

    /** AES-256-GCM: ciphertext followed by the 16 byte tag. */
    fun aesGcmSeal(key: ByteArray, nonce: ByteArray, plaintext: ByteArray, aad: ByteArray): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        return cipher.doFinal(plaintext)
    }

    /** Null on any failure: wrong key, changed bytes or a different binding. */
    fun aesGcmOpen(key: ByteArray, nonce: ByteArray, sealed: ByteArray, aad: ByteArray): ByteArray? = try {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        cipher.doFinal(sealed)
    } catch (_: GeneralSecurityException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }
}
