package com.vortx.android.home

import com.vortx.android.model.InstalledAddon
import com.vortx.android.xperience.XperienceCollections
import java.net.URI
import java.net.URLDecoder
import java.text.Normalizer
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject

internal class HomeFolderExport(val bytes: ByteArray?, val included: Int, val omitted: Int)

private val coordinate = Regex("[a-zA-Z0-9][a-zA-Z0-9._:-]{0,95}")
private val credential = Regex(
    "auth|cookie|session|credential|token|secret|password|api[-_]?key|bearer|[a-z0-9]{24,}|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}",
    RegexOption.IGNORE_CASE,
)
private val privateField = Regex(
    """[%@]|(?:auth(?:orization)?|access|session|cookie|token|password|pwd|passcode|signature|secret|api[_-]?key|key|credentials?)\s*[:=]|bearer\s+""",
    RegexOption.IGNORE_CASE,
)
private fun normalized(value: String) = Normalizer.normalize(value, Normalizer.Form.NFKC).lowercase(Locale.ROOT)

/** Configurations can be reflected in unrelated labels and catalogue IDs. Screen against every installed URL. */
private fun configurationFragments(installed: List<InstalledAddon>): Set<String>? {
    val parts = hashSetOf<String>()
    fun decode(raw: String): Boolean {
        var value = raw
        repeat(3) {
            if ('%' in value) value = URLDecoder.decode(value.replace("+", "%2B"), "UTF-8")
        }
        if ('%' in value || '\uFFFD' in value) return false
        for (part in value.split('/', '?', '#', '&', '=', ';', ':')) {
            if (part.isNotEmpty()) parts += normalized(part)
            if (parts.size > HomeLayout.MAX_ROWS) return false
        }
        return true
    }
    try {
        for (addon in installed) {
            val url = addon.transportUrl
            if (url.length > 8192 || url.any { it.isWhitespace() || it == '\\' }) return null
            val uri = URI(url)
            if (!uri.scheme.equals("https", true) || uri.host.isNullOrBlank() ||
                uri.rawUserInfo != null || uri.rawFragment != null) return null
            val rawPath = if (HomeCatalogueSource.isBingeCat(url)) uri.rawPath.removePrefix("/stremio/") else uri.rawPath
            val path = rawPath.removeSuffix("/").split('/')
            val values = if (path.last().equals("manifest.json", true)) path.dropLast(1) else path
            if (values.any { !decode(it) }) return null
            for (pair in uri.rawQuery?.split('&').orEmpty()) {
                val value = pair.substringAfter('=').ifBlank { pair.substringBefore('=') }
                if (!decode(value.replace('+', ' '))) return null
            }
        }
    } catch (_: IllegalArgumentException) { return null }
    catch (_: java.net.URISyntaxException) { return null }
    return parts
}

/** Export only visible, uniquely bindable public coordinates, never a configuration or an installation key. */
internal fun homeFolderExport(
    layout: HomeLayout, installed: List<InstalledAddon>, hidden: Set<String>, checkActive: () -> Unit = {},
): HomeFolderExport {
    checkActive()
    val total = layout.folders.sumOf { it.members.size }
    val empty = HomeFolderExport(null, 0, total)
    val fragments = configurationFragments(installed) ?: return empty
    fun public(value: String): Boolean {
        val canonical = normalized(value)
        return !privateField.containsMatchIn(canonical) && fragments.none { it in canonical }
    }
    data class Source(val row: String, val fields: List<String>)
    val sources = mutableListOf<Source>()
    for (addon in installed) {
        checkActive()
        if (addon.isDisabled) continue
        val manifest = HomeCatalogueSource.parse(addon.rawDescriptorJson, HomeCatalogueSource.isBingeCat(addon.transportUrl), checkActive)
        val id = manifest.manifestId ?: continue
        for (catalog in manifest.browse) {
            val key = CatalogLayoutKey.of(addon.transportUrl, catalog.type, catalog.id)
            sources += Source(HomeLayout.rowKey(key), listOf(id, catalog.type, catalog.id))
            if (sources.size > HomeLayout.MAX_ROWS) return empty
        }
    }
    val counts = sources.groupingBy { it.fields }.eachCount()
    val keys = sources.groupingBy { it.row }.eachCount()
    val collections = JSONArray()
    var included = 0
    for (section in layout.sections(sources) { it.row }) {
        val folder = section.folder ?: continue
        val id = "folder-" + HomeLayout.folderKey("portable:${folder.id}").removePrefix("f:")
        if (!HomeLayout.validName(folder.name) || !public(folder.name) || !public(id)) continue
        val members = JSONArray()
        for ((row, fields) in section.rows) {
            checkActive()
            if (row in hidden || keys[row] != 1 || counts[fields] != 1 ||
                fields.any { !coordinate.matches(it) || credential.containsMatchIn(it) || !public(it) }) continue
            val (addonId, type, catalogId) = fields
            members.put(JSONObject().put("provider", "addon").put("addonId", addonId)
                .put("type", type).put("catalogId", catalogId))
            included++
        }
        if (members.length() == 0) continue
        val group = JSONObject().put("id", id).put("title", folder.name).put("sources", members)
        collections.put(JSONObject().put("id", id).put("title", folder.name)
            .put("pinToTop", folder.id in layout.pinned).put("viewMode", "ROWS").put("folders", JSONArray().put(group)))
    }
    checkActive()
    if (included == 0) return empty
    val bytes = collections.toString().toByteArray()
    if (bytes.size > XperienceCollections.MAX_BYTES) return empty
    try { XperienceCollections.parse(bytes) } catch (_: XperienceCollections.Rejected) { return empty }
    checkActive()
    return HomeFolderExport(bytes, included, total - included)
}
