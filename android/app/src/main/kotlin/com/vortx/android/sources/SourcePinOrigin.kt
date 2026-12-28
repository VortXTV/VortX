package com.vortx.android.sources

import com.vortx.android.singularity.SourceIndexClient
import com.vortx.android.torbox.TorBoxSearch
import org.json.JSONObject
import java.net.URI
import java.util.Base64
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** Group provenance for an explicit preference only. Never authorises playback or stores a configured URL. */
@ConsistentCopyVisibility
data class SourcePinOrigin private constructor(
    private val profile: String?,
    private val installation: String,
    private val uniqueNames: Set<String>,
    private val ambiguousNames: Set<String> = emptySet(),
) {
    override fun toString(): String = "SourcePinOrigin"

    // A local group may be constructed before the viewer is known. Memoise once per group, not per row.
    @Volatile private var localDigest: Pair<String, String>? = null

    internal fun token(viewer: String): String? {
        if (viewer.isBlank() || viewer == SourcePinStore.DEFAULT_PROFILE) return null
        if (profile != null) return installation.takeIf { profile == viewer }
        localDigest?.takeIf { it.first == viewer }?.let { return it.second }
        return digest(installation, "pin-local-v1:" + viewer).also { localDigest = viewer to it }
    }

    internal fun hasLegacyCollision(pin: ResolvedPin): Boolean =
        pin.pin.installation == null && profile == pin.profile && pin.pin.addon.lowercase() in ambiguousNames

    internal fun matches(pin: ResolvedPin): Boolean {
        val actual = token(pin.profile) ?: return false
        val expected = pin.pin.installation
        return if (expected != null) actual == expected else pin.pin.addon.lowercase() in uniqueNames
    }

    companion object {
        // A pre-binding preference could have come from either native group even when it returned no rows.
        private val localLabels = setOf(SourceIndexClient.GROUP_ADDON.lowercase(), TorBoxSearch.GROUP_ADDON.lowercase())

        /** Includes disabled installations and add-ons that returned no rows. A visible subset cannot prove uniqueness. */
        internal fun installed(viewer: String, descriptors: List<JSONObject>): Map<String, SourcePinOrigin> {
            if (viewer.isBlank() || viewer == SourcePinStore.DEFAULT_PROFILE) return emptyMap()
            data class Candidate(val url: String, val token: String?, val aliases: Set<String>)
            val all = descriptors.map { descriptor ->
                val url = descriptor.optString("transportUrl")
                val uri = runCatching { URI(url) }.getOrNull()
                val name = descriptor.optJSONObject("manifest")?.opt("name") as? String
                val aliases = listOfNotNull(uri?.host, name).filter { it.isNotBlank() }.map { it.lowercase() }.toSet()
                val token = uri?.let(::canonical)?.let { digest(it, "playback-install-v1:" + viewer) }
                Candidate(url, token, aliases)
            }
            val tokens = all.groupingBy { it.token }.eachCount()
            val names = all.flatMap { it.aliases }.groupingBy { it }.eachCount()
            return buildMap {
                for (candidate in all) {
                    val token = candidate.token ?: continue
                    if (tokens[token] != 1) continue
                    val unique = candidate.aliases.filterTo(mutableSetOf()) { names[it] == 1 && it !in localLabels }
                    val ambiguous = candidate.aliases.filterTo(mutableSetOf()) { names.getValue(it) > 1 }
                    put(candidate.url, SourcePinOrigin(viewer, token, unique, ambiguous))
                }
            }
        }

        /** Called by local group producers, never from a stream's provider-controlled display name. */
        internal fun local(id: String): SourcePinOrigin? {
            val valid = when {
                id == TorBoxSearch.GROUP_ID || id == SourceIndexClient.GROUP_ID -> true
                id.startsWith("jsplugin:") -> id.substringAfter(':').isNotBlank()
                id.startsWith("mediaserver:") || id.startsWith("nzbindexer:") -> {
                    val uuid = id.substringAfter(':')
                    runCatching { UUID.fromString(uuid).toString().equals(uuid, ignoreCase = true) }.getOrDefault(false)
                }
                else -> false
            }
            return if (valid) SourcePinOrigin(null, id, emptySet()) else null
        }

        // Same namespace and canonical path as Apple's PlaybackInstallation.pinToken.
        private fun canonical(uri: URI): String? {
            val scheme = uri.scheme?.lowercase() ?: return null
            val host = uri.host?.lowercase() ?: return null
            if (scheme !in setOf("http", "https") || uri.rawUserInfo != null || uri.rawFragment != null) return null
            return buildString {
                append(scheme).append("://").append(host)
                if (uri.port >= 0) append(':').append(uri.port)
                val path = uri.rawPath.removeSuffix("/manifest.json")
                if (path != "/") append(path)
                uri.rawQuery?.let { append('?').append(it) }
            }
        }

        private fun digest(value: String, namespace: String): String {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(namespace.toByteArray(), mac.algorithm))
            return Base64.getEncoder().encodeToString(mac.doFinal(value.toByteArray()))
        }
    }
}
