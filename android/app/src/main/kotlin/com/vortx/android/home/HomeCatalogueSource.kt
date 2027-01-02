package com.vortx.android.home

import com.vortx.android.engine.PublicAddressPolicy
import java.net.URI
import java.text.Normalizer
import org.json.JSONArray
import org.json.JSONObject

/** Manifest inspection only. No configuration links leave this boundary. */
internal object HomeCatalogueSource {
    data class Catalogue(
        val type: String, val id: String, val title: String, val options: Set<String>? = null,
        val genres: List<String> = emptyList(),
    )
    data class Manifest(
        val name: String? = null, val browse: List<Catalogue> = emptyList(), val searchOnly: Int = 0,
        val search: List<Catalogue> = emptyList(), val manifestId: String? = null,
    ) {
        fun genreOptions(row: String, catalog: Catalogue): Map<String, String> {
            val id = manifestId ?: return emptyMap()
            return catalog.genres.associateBy { HomeLayout.genreKey(row, id, it) }
        }
    }

    private val bingeCat = Regex(
        """(?i:https://bingecat\.com)(?::443)?/stremio/([a-zA-Z0-9_~-][a-zA-Z0-9_.~-]*={0,2})(?:/manifest\.json|/)?""",
    )

    fun isBingeCat(transport: String): Boolean {
        val id = bingeCat.matchEntire(transport)?.groupValues?.get(1) ?: return false
        return !id.equals("configure", true) && !id.equals("manifest.json", true)
    }

    /** Only the strict configured route above can receive a dedicated query. Unrecognised
     * paths, subdomains and alternate ports must never fall through to ordinary Search. */
    fun ordinarySearch(transport: String): Boolean {
        val uri = try { java.net.URI(transport) } catch (_: Exception) { return false }
        if (uri.scheme?.lowercase() !in setOf("http", "https") || uri.rawUserInfo != null) return false
        val host = uri.host?.trimEnd('.')?.lowercase() ?: return false
        return host.isNotEmpty() && host != "bingecat.com" && !host.endsWith(".bingecat.com")
    }

    /** Check installed transport syntax only. Resolution and redirects stay with the guarded resource transport. */
    fun genreTransport(transport: String): Boolean {
        if (transport.length > 8192) return false
        val uri = try { URI(transport) } catch (_: java.net.URISyntaxException) { return false }
        if (uri.scheme?.lowercase() !in setOf("http", "https") || uri.host.isNullOrBlank() ||
            uri.rawUserInfo != null || uri.rawFragment != null || uri.port !in -1..65535 || uri.port == 0 ||
            !uri.rawPath.endsWith("/manifest.json", ignoreCase = true)) return false
        return try {
            PublicAddressPolicy.requireAddonLiteralOrHostname(uri.host.removeSurrounding("[", "]"))
            true
        } catch (_: java.net.UnknownHostException) { false }
    }

    fun parse(
        raw: String, dedicated: Boolean = false, expectedTransport: String? = null, checkActive: () -> Unit = {},
    ): Manifest {
        checkActive()
        if (raw.length > 4 * 1024 * 1024) return Manifest()
        val descriptor = try { JSONObject(raw) } catch (_: Exception) { null }
            catch (_: StackOverflowError) { null } ?: return Manifest()
        if (expectedTransport != null && descriptor.has("transportUrl") && descriptor.opt("transportUrl") != expectedTransport)
            return Manifest()
        val manifest = descriptor.optJSONObject("manifest") ?: return Manifest()
        val catalogs = manifest.optJSONArray("catalogs") ?: return Manifest()
        if (catalogs.length() > HomeLayout.MAX_ROWS) return Manifest()
        val browse = mutableListOf<Catalogue>()
        val search = mutableListOf<Catalogue>()
        var searchOnly = 0
        val coordinates = hashSetOf<Pair<String, String>>()
        val duplicates = hashSetOf<Pair<String, String>>()
        for (index in 0 until catalogs.length()) {
            checkActive()
            val catalog = catalogs.optJSONObject(index) ?: continue
            val type = catalog.string("type")?.takeIf(HomeLayout::validLabel) ?: continue
            val id = catalog.string("id") ?: continue
            if (!coordinates.add(type to id)) duplicates += type to id
            if (dedicated && (!safeSegment(type) || !safeSegment(id) || !manifest.allowsCatalog(type))) continue
            val required = required(catalog) ?: continue
            if (required.any { it != "search" }) continue
            val title = catalog.string("name")?.takeIf(HomeLayout::validLabel) ?: id.takeIf(HomeLayout::validLabel) ?: continue
            val genres = if (required.isEmpty() && safeSegment(type) && safeSegment(id) &&
                manifest.has("resources") && manifest.allowsCatalog(type)) genreOptions(catalog) else emptyList()
            val row = Catalogue(type, id, title, genres = genres)
            if (required.isEmpty()) browse += row else searchOnly++
            val definition = searchDefinition(manifest, catalog, required) ?: continue
            search += row.copy(options = definition.options)
        }
        val eligible = if (duplicates.isEmpty()) browse else browse.map {
            if (it.type to it.id in duplicates) it.copy(genres = emptyList()) else it
        }
        return Manifest(manifest.string("name"), eligible, searchOnly, search, manifest.string("id"))
    }

    /** Free-form and required extras remain available only in their original explicit browser. */
    private fun genreOptions(catalog: JSONObject): List<String> {
        val extras = catalog.optJSONArray("extra") ?: return emptyList()
        val genre = (0 until extras.length()).mapNotNull(extras::optJSONObject)
            .singleOrNull { it.opt("name") == "genre" } ?: return emptyList()
        val options = genre.optJSONArray("options") ?: return emptyList()
        if (options.length() !in 1..256) return emptyList()
        return List(options.length()) { options.opt(it) as? String ?: return emptyList() }
            .filter(::validGenre).distinct()
    }

    fun validGenre(value: String): Boolean {
        if (!HomeLayout.validName(value) || value.toByteArray().decodeToString() != value) return false
        val canonical = Normalizer.normalize(value, Normalizer.Form.NFKC)
        return HomeLayout.validName(canonical) && canonical.none { it in "\\?#=%@|" }
    }

    class SearchDefinition(val options: Set<String>?)

    /** The picker and both query paths agree on required extras, type and resource declarations.
     * A malformed option list never means an unrestricted search or a retryable catalog. */
    fun searchDefinition(manifest: JSONObject, catalog: JSONObject, required: Set<String>? = required(catalog)): SearchDefinition? {
        val type = catalog.string("type") ?: return null
        if (type != type.trim() || catalog.string("id") == null || !manifest.allowsCatalog(type, search = true) ||
            required == null || required.any { it != "search" }) return null
        val modern = catalog.optJSONArray("extra")
        val names = mutableSetOf<String>()
        var options: Set<String>? = null
        if (modern != null) for (index in 0 until modern.length()) {
            val extra = modern.optJSONObject(index) ?: return null
            val name = extra.string("name") ?: return null
            if (name != "search" && name != "skip") continue
            if (!names.add(name)) return null
            if (extra.has("options")) {
                val values = extra.optJSONArray("options") ?: return null
                val strings = (0 until values.length()).map { values.opt(it) as? String ?: return null }
                if (name == "search") options = strings.toSet()
            }
        }
        if (catalog.has("extraSupported")) {
            val legacy = catalog.optJSONArray("extraSupported") ?: return null
            for (index in 0 until legacy.length()) names.add(legacy.opt(index) as? String ?: return null)
        }
        return if ("search" in names || "search" in required) SearchDefinition(options) else null
    }

    private fun safeSegment(value: String) = value != "." && value != ".." && value == value.trim() &&
        value.none { it.isISOControl() || it in "/\\?#%|" }

    private fun JSONObject.allowsType(type: String): Boolean {
        if (!has("types")) return true
        val types = optJSONArray("types") ?: return false
        return types.length() == 0 || (0 until types.length()).any { types.opt(it) == type }
    }

    fun catalogAllowed(manifest: JSONObject, type: String) = manifest.allowsCatalog(type)

    private fun JSONObject.allowsCatalog(type: String, search: Boolean = false): Boolean {
        if (!allowsType(type)) return false
        if (!has("resources")) return true
        val resources = optJSONArray("resources") ?: return false
        // Native snapshots can represent an omitted global list with []. Search still
        // requires an explicit per-catalog search extra and obeys every nonempty restriction.
        if (search && resources.length() == 0) return true
        return (0 until resources.length()).any { index ->
            when (val resource = resources.opt(index)) {
                "catalog" -> true
                is JSONObject -> resource.opt("name") == "catalog" && resource.allowsType(type)
                else -> false
            }
        }
    }

    private fun JSONObject.string(name: String) = (opt(name) as? String)?.takeIf { it.isNotBlank() && it.length <= 1024 }

    private fun required(catalog: JSONObject): Set<String>? {
        val names = mutableSetOf<String>()
        if (catalog.has("extra")) {
            val extras = catalog.opt("extra") as? JSONArray ?: return null
            for (index in 0 until extras.length()) {
                val extra = extras.optJSONObject(index) ?: return null
                val name = extra.string("name") ?: return null
                if (extra.has("isRequired") && extra.opt("isRequired") !is Boolean) return null
                if (extra.optBoolean("isRequired")) names.add(name)
            }
        }
        if (catalog.has("extraRequired")) {
            val legacy = catalog.opt("extraRequired") as? JSONArray ?: return null
            for (index in 0 until legacy.length()) names += legacy.opt(index) as? String ?: return null
        }
        return names
    }
}
