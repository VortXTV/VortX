package com.vortx.android.usenet

import com.vortx.android.engine.OHJson
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

/**
 * Legacy one-server credential shape. It remains available because old settings callers still use
 * [UsenetProviderStore.load] and [UsenetProviderStore.save]. New persistence uses the versioned list.
 */
internal data class UsenetProviderCredentials(
    val host: String,
    val port: Int,
    val username: String,
    val password: String,
    val maxConnections: Int,
    val useSSL: Boolean,
) {
    internal val isReadable: Boolean
        get() = UsenetProviderConfiguration.isBareHost(host) && username.isNotEmpty() && password.isNotEmpty() &&
            port in 1..65535 && maxConnections in 1..100

    val isValid: Boolean get() = isReadable && useSSL

    /** Never includes a login or password. Safe for bounded diagnostics. */
    val nntpEndpoint: String
        get() = "${if (useSSL) "nntps" else "nntp"}://${host.trim()}:${port.coerceIn(1, 65535)}/${maxConnections.coerceIn(1, 100)}"

    override fun toString(): String =
        "UsenetProviderCredentials(host=${host.trim()}, port=$port, username=<redacted>, password=<redacted>, maxConnections=$maxConnections, useSSL=$useSSL)"

    fun toJson(): JSONObject = JSONObject()
        .put("host", host).put("port", port).put("username", username).put("password", password)
        .put("maxConnections", maxConnections).put("useSSL", useSSL)

    companion object {
        /** Strict legacy decode: absence/mistyped fields are corruption, not an empty configuration. */
        fun fromJson(json: JSONObject): UsenetProviderCredentials? = runCatching {
            UsenetProviderCredentials(
                host = json.requiredString("host"),
                port = json.requiredInt("port"),
                username = json.requiredString("username"),
                password = json.requiredString("password"),
                maxConnections = json.requiredInt("maxConnections"),
                useSSL = json.requiredBoolean("useSSL"),
            ).takeIf { it.isReadable }
        }.getOrNull()
    }
}

internal enum class UsenetAutomaticUse(val wire: String) {
    UNMETERED("unmetered"), METERED("metered"), BLOCKED("blocked"), BACKUP("backup"),
}

/** One named saved NNTP account. Array order in [UsenetProviderServerList] is fallback priority. */
internal data class UsenetProviderServer(
    val id: String = UUID.randomUUID().toString(),
    val name: String,
    val host: String,
    val port: Int,
    val username: String,
    val password: String,
    val maxConnections: Int,
    val useSSL: Boolean,
    val enabled: Boolean = true,
    val automaticUse: UsenetAutomaticUse = UsenetAutomaticUse.UNMETERED,
) {
    val restricted: Boolean get() = enabled && automaticUse != UsenetAutomaticUse.UNMETERED
    internal val isReadable: Boolean get() = credentials.isReadable && id.isNotBlank() && name.trim().isNotEmpty()
    val isValid: Boolean get() = isReadable && useSSL
    val credentials: UsenetProviderCredentials get() = UsenetProviderCredentials(host, port, username, password, maxConnections, useSSL)
    val redactedSummary: String get() = "${name.trim()} — ${host.trim()}:$port ${if (useSSL) "SSL" else "plain"} ${if (enabled) "on" else "off"}"

    fun toJson(): JSONObject = JSONObject()
        .put("id", id).put("name", name).put("host", host).put("port", port)
        .put("username", username).put("password", password).put("maxConnections", maxConnections)
        .put("useSSL", useSSL).put("enabled", enabled)
        .apply { if (automaticUse != UsenetAutomaticUse.UNMETERED) put("automaticUse", automaticUse.wire) }

    companion object {
        const val LEGACY_ID = "legacy-usenet-provider"

        fun legacy(credentials: UsenetProviderCredentials): UsenetProviderServer = UsenetProviderServer(
            id = LEGACY_ID, name = credentials.host.trim(), host = credentials.host, port = credentials.port,
            username = credentials.username, password = credentials.password,
            maxConnections = credentials.maxConnections, useSSL = credentials.useSSL,
        )

        fun fromJson(json: JSONObject): UsenetProviderServer? = runCatching {
            UsenetProviderServer(
                id = json.requiredString("id"), name = json.requiredString("name"),
                host = json.requiredString("host"), port = json.requiredInt("port"),
                username = json.requiredString("username"), password = json.requiredString("password"),
                maxConnections = json.requiredInt("maxConnections"), useSSL = json.requiredBoolean("useSSL"),
                enabled = json.requiredBoolean("enabled"),
                automaticUse = if (json.has("automaticUse")) {
                    val value = json.requiredString("automaticUse")
                    UsenetAutomaticUse.entries.single { it.wire == value }
                } else UsenetAutomaticUse.UNMETERED,
            ).takeIf { it.isReadable }
        }.getOrNull()
    }
}

/** Called only on Save. Blanks never transfer a saved login to a different server. */
internal fun UsenetProviderServer?.editedForTls(
    name: String,
    host: String,
    port: Int,
    username: String,
    password: String,
    maxConnections: Int,
): UsenetProviderServer {
    val saved = this
    val sameEndpoint = saved != null && saved.host.trim() == host.trim() &&
        (saved.port == port || (!saved.useSSL && saved.port == 119 && port == 563))
    val login = username.ifBlank { if (sameEndpoint) saved.username else "" }
    val secret = password.ifBlank {
        if (sameEndpoint && saved.username == login) saved.password else ""
    }
    return UsenetProviderServer(
        id = saved?.id ?: UUID.randomUUID().toString(),
        name = name.trim(), host = host.trim(), port = port, username = login, password = secret,
        maxConnections = maxConnections, useSSL = true, enabled = saved?.enabled ?: true,
        automaticUse = saved?.automaticUse ?: UsenetAutomaticUse.UNMETERED,
    )
}

/** Versioned encrypted document. Missing is the only state represented by an empty list. */
internal data class UsenetProviderServerList(
    val version: Int = CURRENT_VERSION,
    val servers: List<UsenetProviderServer>,
) {
    val enabledServers: List<UsenetProviderServer> get() = servers.filter { it.enabled }
    private val firstEligible: UsenetProviderServer? get() = enabledServers.firstOrNull { it.isValid }
    val firstEnabledCredentials: UsenetProviderCredentials? get() =
        if (servers.any { it.restricted }) null else firstEligible?.credentials
    val legacySaveTarget: UsenetProviderServer? get() =
        firstEligible ?: enabledServers.firstOrNull() ?: servers.firstOrNull()

    // A blocked row may stay in the list, move down in priority, be disabled or be removed.
    // Any new, re-enabled or edited account must use TLS.
    fun canSaveOver(previous: List<UsenetProviderServer>): Boolean =
        isReadable(this) && servers.all { row ->
            row.useSSL || row in previous || (!row.enabled && row.copy(enabled = true) in previous)
        }

    fun toJson(): JSONObject {
        // A v2 reader ignores unknown fields. A disabled restriction must survive re-enabling
        // on another build, so only a completely unrestricted list may use the old envelope.
        val guarded = servers.any { it.automaticUse != UsenetAutomaticUse.UNMETERED }
        val storageVersion = if (guarded && version == CURRENT_VERSION) POLICY_VERSION else version
        val rows = JSONArray()
        for (server in servers) {
            val row = server.toJson()
            if (guarded) row.put("automaticUse", server.automaticUse.wire)
            rows.put(row)
        }
        return JSONObject().put("version", storageVersion).put("servers", rows)
    }

    companion object {
        const val CURRENT_VERSION = 2
        private const val POLICY_VERSION = 3
        const val MAX_SERVERS = 16

        /** A version marker is authoritative: malformed/future documents cannot be treated as legacy. */
        fun decode(raw: String): UsenetProviderServerList? = runCatching {
            val document = JSONObject(raw)
            if (document.has("version")) {
                // Platform JSONObject accepts duplicate keys and rounds decimal version numbers.
                val guarded = when (OHJson.integer(OHJson.Obj(raw.toByteArray()).raw("version"))) {
                    CURRENT_VERSION.toLong() -> false
                    POLICY_VERSION.toLong() -> true
                    else -> return null
                }
                val array = document.requiredArray("servers")
                if (array.length() > MAX_SERVERS) return null
                val servers = ArrayList<UsenetProviderServer>(array.length())
                for (index in 0 until array.length()) {
                    val row = array.requiredObject(index)
                    if (guarded && !row.has("automaticUse")) return null
                    val server = UsenetProviderServer.fromJson(row) ?: return@runCatching null
                    // Earlier metered/excluded records may still be v2. Backups always require v3.
                    if (!guarded && server.automaticUse == UsenetAutomaticUse.BACKUP) return null
                    servers += server
                }
                if (guarded && servers.none { it.automaticUse != UsenetAutomaticUse.UNMETERED }) return null
                // Normalise to the in-memory list. The next write derives its envelope again, so
                // an explicit edit removing the final restriction restores v2 compatibility.
                UsenetProviderServerList(servers = servers).takeIf(::isReadable)
            } else {
                if (document.has("servers") || document.has("automaticUse")) return null
                UsenetProviderCredentials.fromJson(document)?.let { UsenetProviderServerList(servers = listOf(UsenetProviderServer.legacy(it))) }
            }
        }.getOrNull()

        private fun isReadable(list: UsenetProviderServerList): Boolean =
            list.version == CURRENT_VERSION && list.servers.size <= MAX_SERVERS &&
                list.servers.all { it.isReadable } && list.servers.map { it.id }.toSet().size == list.servers.size

        fun isValid(list: UsenetProviderServerList): Boolean =
            isReadable(list) && list.servers.all { it.useSSL }
    }
}

/** Pure validation helpers shared by settings, persistence and resolver policy. */
internal object UsenetProviderConfiguration {
    fun isBareHost(raw: String): Boolean {
        val host = raw.trim()
        if (host.isEmpty() || host.length > 253 || host.startsWith('.') || host.endsWith('.') ||
            host.any { !it.isLetterOrDigit() && it != '.' && it != '-' }) return false
        val labels = host.split('.')
        return labels.isNotEmpty() && labels.all { label ->
            label.isNotEmpty() && label.length <= 63 && !label.startsWith('-') && !label.endsWith('-')
        }
    }
}

private fun JSONObject.requiredString(key: String): String = get(key) as? String ?: throw IllegalArgumentException("$key must be a string")
private fun JSONObject.requiredInt(key: String): Int {
    val number = get(key) as? Number ?: throw IllegalArgumentException("$key must be an integer")
    val decimal = number.toDouble()
    val whole = number.toLong()
    return whole.takeIf {
        decimal.isFinite() && decimal == whole.toDouble() && it in Int.MIN_VALUE..Int.MAX_VALUE
    }?.toInt() ?: throw IllegalArgumentException("$key must be an integer")
}
private fun JSONObject.requiredBoolean(key: String): Boolean = get(key) as? Boolean ?: throw IllegalArgumentException("$key must be a boolean")
private fun JSONObject.requiredArray(key: String): JSONArray = get(key) as? JSONArray ?: throw IllegalArgumentException("$key must be an array")
private fun JSONArray.requiredObject(index: Int): JSONObject = get(index) as? JSONObject ?: throw IllegalArgumentException("server must be an object")
