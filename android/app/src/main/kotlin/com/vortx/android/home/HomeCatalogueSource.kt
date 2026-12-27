package com.vortx.android.home

import org.json.JSONArray
import org.json.JSONObject

/** Manifest inspection only. No configuration links leave this boundary. */
internal object HomeCatalogueSource {
    data class Catalogue(val type: String, val id: String, val title: String, val options: Set<String>? = null)
    data class Manifest(
        val name: String? = null, val browse: List<Catalogue> = emptyList(), val searchOnly: Int = 0,
        val search: List<Catalogue> = emptyList(), val manifestId: String? = null,
    )

    private val bingeCat = Regex(
        """(?i:https://bingecat\.com)(?::443)?/stremio/([a-zA-Z0-9_~-][a-zA-Z0-9_.~-]*={0,2})(?:/manifest\.json|/)?""",
    )

    fun isBingeCat(transport: String): Boolean {
        val id = bingeCat.matchEntire(transport)?.groupValues?.get(1) ?: return false
        return !id.equals("configure", true) && !id.equals("manifest.json", true)
    }

    fun parse(raw: String, dedicated: Boolean = false, checkActive: () -> Unit = {}): Manifest {
        checkActive()
        if (raw.length > 4 * 1024 * 1024) return Manifest()
        val manifest = try { JSONObject(raw).optJSONObject("manifest") } catch (_: Exception) { null }
            catch (_: StackOverflowError) { null } ?: return Manifest()
        val catalogs = manifest.optJSONArray("catalogs") ?: return Manifest()
        if (catalogs.length() > HomeLayout.MAX_ROWS) return Manifest()
        val browse = mutableListOf<Catalogue>()
        val search = mutableListOf<Catalogue>()
        var searchOnly = 0
        for (index in 0 until catalogs.length()) {
            checkActive()
            val catalog = catalogs.optJSONObject(index) ?: continue
            val type = catalog.string("type")?.takeIf(HomeLayout::validLabel) ?: continue
            val id = catalog.string("id") ?: continue
            if (dedicated && (!safeSegment(type) || !safeSegment(id) || !manifest.allowsCatalog(type))) continue
            val required = required(catalog) ?: continue
            if (required.any { it != "search" }) continue
            val title = catalog.string("name")?.takeIf(HomeLayout::validLabel) ?: id.takeIf(HomeLayout::validLabel) ?: continue
            val row = Catalogue(type, id, title)
            if (required.isEmpty()) browse += row else searchOnly++
            val modern = catalog.optJSONArray("extra")
            val legacy = catalog.optJSONArray("extraSupported")
            val declared = modern?.let { (0 until it.length()).mapNotNull(it::optJSONObject).filter { extra -> extra.opt("name") == "search" } }.orEmpty()
            if (declared.size > 1) continue
            val definition = declared.singleOrNull()
            if (definition != null || "search" in required || legacy != null && (0 until legacy.length()).any { legacy.opt(it) == "search" }) {
                val options = definition?.optJSONArray("options")
                if (definition?.has("options") == true && options == null) continue
                search += row.copy(options = options?.let { array -> (0 until array.length()).mapNotNull { array.opt(it) as? String }.toSet() })
            }
        }
        return Manifest(manifest.string("name"), browse, searchOnly, search, manifest.string("id"))
    }

    private fun safeSegment(value: String) = value != "." && value != ".." && value == value.trim() &&
        value.none { it.isISOControl() || it in "/\\?#%|" }

    private fun JSONObject.allowsType(type: String): Boolean {
        if (!has("types")) return true
        val types = optJSONArray("types") ?: return false
        return types.length() == 0 || (0 until types.length()).any { types.opt(it) == type }
    }

    private fun JSONObject.allowsCatalog(type: String): Boolean {
        if (!allowsType(type)) return false
        if (!has("resources")) return true
        val resources = optJSONArray("resources") ?: return false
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
