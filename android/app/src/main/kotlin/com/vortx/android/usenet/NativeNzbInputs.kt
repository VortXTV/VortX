package com.vortx.android.usenet

import com.vortx.android.engine.PublicAddressPolicy
import org.json.JSONArray
import org.json.JSONObject
import java.net.URI
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.util.Locale

/** Transient transport inputs, never a preference/archive representation. Keep configured bytes intact. */
internal object NativeNzbInputs {
    const val MAX_MIRRORS = 8
    const val MAX_SERVERS = 16

    fun mirrors(single: String?, plural: List<String>): List<String> {
        val ordered = buildList { if (single != null) add(single); addAll(plural) }.distinct()
        require(ordered.size <= MAX_MIRRORS) { "Too many NZB mirrors" }
        ordered.forEach { raw ->
            val uri = uri(raw)
            require(uri.scheme?.lowercase(Locale.ROOT) in setOf("http", "https") && uri.host != null &&
                uri.rawUserInfo == null && uri.rawFragment == null && uri.port != 0 && uri.port <= 65535) {
                "Invalid NZB mirror"
            }
        }
        return ordered
    }

    // Ingest keeps all configured entries. Dropping one here would erase the reason to deny a cloud create.
    fun servers(values: List<String>): List<String> {
        require(values.size <= MAX_SERVERS) { "Too many NNTP servers" }
        values.forEach { raw ->
            val uri = uri(raw)
            require(uri.scheme?.lowercase(Locale.ROOT) in setOf("nntp", "nntps") && uri.host != null &&
                uri.port != 0 && uri.port <= 65535 && uri.rawQuery == null && uri.rawFragment == null &&
                uri.rawPath.matches(Regex("/[0-9]{1,3}")) && uri.rawPath.drop(1).toInt() in 1..100) {
                "Invalid NNTP server"
            }
            // URI preserves raw userinfo; validate decoded control characters without normalizing '+' or escapes.
            uri.rawUserInfo?.split(':', limit = 2)?.forEach { component ->
                val decoded = try { decodeCredential(component) }
                catch (_: Exception) { throw IllegalArgumentException("Invalid NNTP credential encoding") }
                require(decoded.toByteArray(Charsets.UTF_8).size <= 1024 && decoded.none(Char::isISOControl)) {
                    "Invalid NNTP credential encoding"
                }
            }
        }
        return values.toList()
    }

    fun strings(document: JSONObject, key: String): List<String> {
        if (!document.has(key) || document.isNull(key)) return emptyList()
        val array = document.opt(key) as? JSONArray ?: throw IllegalArgumentException("Invalid Usenet array")
        // Bound before allocation, including duplicate entries (no truncation).
        require(array.length() <= if (key == "servers") MAX_SERVERS else MAX_MIRRORS) { "Usenet array is too large" }
        return (0 until array.length()).map { array.opt(it) as? String ?: throw IllegalArgumentException("Invalid Usenet array entry") }
    }

    /** A literal refusal is final. Hostnames still have to pass the transport's dial checks. */
    fun permittedHost(raw: String): Boolean {
        val host = raw.trim().removeSurrounding("[", "]").lowercase(Locale.ROOT).trimEnd('.')
        if (host.isBlank() || host == "localhost" || host.endsWith(".localhost") || host.endsWith(".local")) return false
        return runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(host) }.isSuccess
    }

    private fun plainLogin(endpoint: URI) =
        endpoint.rawUserInfo != null && !endpoint.scheme.equals("nntps", ignoreCase = true)

    fun hasPlainLogin(values: List<String>) = values.any { runCatching { plainLogin(uri(it)) }.getOrDefault(false) }

    /** Keep authorised backups in the original order, including duplicates. Transport still requires all. */
    fun eligibleServers(values: List<String>): List<String> {
        require(values.size <= MAX_SERVERS) { "Too many NNTP servers" }
        return values.filter { raw ->
            runCatching {
                val endpoint = uri(servers(listOf(raw)).single())
                !plainLogin(endpoint) && permittedHost(endpoint.host)
            }.getOrDefault(false)
        }
    }

    /** The legacy Kotlin resolver never tries add-on NNTP and supplies no provider coverage receipt. */
    fun cloudOnly(read: UsenetProviderRead?, addon: List<String>): Boolean = addon.isEmpty() && when (read) {
        is UsenetProviderRead.Available -> read.servers.enabledServers.isEmpty()
        is UsenetProviderRead.UnavailableOrCorrupt -> false
        is UsenetProviderRead.Missing, null -> true
    }

    fun savedLoginBlock(read: UsenetProviderRead?): UsenetLoginBlock? = when (read) {
        is UsenetProviderRead.UnavailableOrCorrupt -> UsenetLoginBlock.STORE_UNAVAILABLE
        is UsenetProviderRead.Available -> when {
            read.servers.enabledServers.any { !it.useSSL } -> UsenetLoginBlock.TLS_REQUIRED
            read.servers.enabledServers.any { it.restricted } -> UsenetLoginBlock.RESTRICTED
            read.servers.enabledServers.any { savedEndpoint(it) == null } -> UsenetLoginBlock.STORE_UNAVAILABLE
            else -> null
        }
        is UsenetProviderRead.Missing, null -> null
    }

    fun saved(values: List<UsenetProviderServer>): List<String> {
        val enabled = values.filter { it.enabled }
        require(enabled.size <= MAX_SERVERS && enabled.all { it.isReadable }) { "Invalid saved NNTP server" }
        if (enabled.any { it.restricted }) return emptyList()
        return enabled.mapNotNull(::savedEndpoint)
    }

    fun needsBackupPrimary(rows: List<UsenetProviderServer>): Boolean =
        rows.any { it.enabled && it.automaticUse == UsenetAutomaticUse.BACKUP } &&
            rows.none { it.enabled && savedEndpoint(it) != null }

    /** Only a negotiated saved create can carry this complete, ordered set. Never prune or deduplicate it. */
    class RestrictedSaved private constructor(
        val servers: List<String>, val usage: List<UsenetAutomaticUse>, val fingerprint: String,
    ) {
        val requiredFlags = if (UsenetAutomaticUse.BACKUP in usage) 3 else 1

        companion object {
            fun from(rows: List<UsenetProviderServer>): RestrictedSaved? {
                val enabled = rows.filter { it.enabled }
                if (enabled.size !in 1..MAX_SERVERS || enabled.none { it.restricted } ||
                    enabled.none { it.automaticUse == UsenetAutomaticUse.UNMETERED }) return null
                val urls = enabled.map { endpoint(it) ?: return null }
                val fields = enabled.flatMap {
                    listOf(it.id, it.host, it.port.toString(), it.username, it.maxConnections.toString(), it.automaticUse.wire)
                }
                return RestrictedSaved(urls, enabled.map { it.automaticUse },
                    com.vortx.android.downloads.ServerDownloads.digest("limits", *fields.toTypedArray()))
            }
        }
    }

    fun savedEndpoint(server: UsenetProviderServer): String? =
        if (server.automaticUse == UsenetAutomaticUse.UNMETERED) endpoint(server) else null

    /** A readable saved login may still exceed the wire limits. Reject only that attempt. */
    private fun endpoint(server: UsenetProviderServer): String? {
        if (!server.isValid || !permittedHost(server.host) || server.username.length > 1024 ||
            server.password.length > 1024) return null
        return runCatching {
            val user = encode(server.username)
            val password = encode(server.password)
            servers(listOf("nntps://$user:$password@${server.host.trim()}:${server.port}/${server.maxConnections}")).single()
        }.getOrNull()
    }

    /** A subset can play, but cannot prove that the release is missing everywhere. */
    fun lookupServers(values: List<UsenetProviderServer>): List<String> =
        runCatching { saved(values) }.getOrNull()?.takeIf { it.size == values.count { row -> row.enabled } }.orEmpty()

    private fun uri(raw: String): URI {
        require(raw.isNotEmpty() && raw.length <= 8192 && raw.none { it.isWhitespace() || it.isISOControl() }) { "Invalid Usenet URL" }
        require(Charsets.UTF_8.newEncoder().canEncode(raw)) { "Invalid Usenet URL" }
        return try { URI(raw) } catch (_: Exception) { throw IllegalArgumentException("Invalid Usenet URL") }
    }

    private fun encode(value: String): String = buildString {
        require(Charsets.UTF_8.newEncoder().canEncode(value)) { "Invalid NNTP credential encoding" }
        value.toByteArray(Charsets.UTF_8).forEach { byte ->
            val code = byte.toInt() and 255
            if (code in 65..90 || code in 97..122 || code in 48..57 || code in listOf(45, 46, 95, 126)) append(code.toChar())
            else append("%%%02X".format(code))
        }
    }

    private fun decodeCredential(value: String): String {
        val bytes = value.toByteArray(Charsets.UTF_8)
        val output = ByteArrayOutputStream(bytes.size)
        var index = 0
        while (index < bytes.size) {
            if (bytes[index] == '%'.code.toByte()) {
                require(index + 2 < bytes.size)
                output.write(String(bytes, index + 1, 2, Charsets.US_ASCII).toInt(16))
                index += 3
            } else output.write(bytes[index++].toInt())
        }
        return Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(output.toByteArray())).toString()
    }
}
