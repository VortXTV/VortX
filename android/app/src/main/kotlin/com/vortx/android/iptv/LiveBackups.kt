package com.vortx.android.iptv

import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.model.AddonOrder
import com.vortx.android.model.Catalog
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MetaItem
import java.net.URI
import java.util.Collections
import java.util.IdentityHashMap
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** Directed station links. A backup can have its own unrelated list when opened directly. */
internal data class LiveBackupLinks(val primary: String, val stations: Set<String> = emptySet()) {
    init {
        require(digest.matches(primary) && primary !in stations && stations.all(digest::matches))
    }

    fun toggle(key: String) = when (key) {
        primary -> this
        in stations -> copy(stations = stations - key)
        else -> copy(stations = stations + key)
    }

    fun encode(): String? = stations.takeIf { it.isNotEmpty() }?.let {
        JSONObject().put("version", 1).put("stations", JSONArray(it)).toString().also { text ->
            require(text.length <= MAX_LENGTH)
        }
    }

    companion object {
        private val digest = Regex("[a-f0-9]{64}")
        private const val MAX_LENGTH = 4_000_000

        fun decode(primary: String, text: String?): LiveBackupLinks? {
            if (!digest.matches(primary)) return null
            if (text == null) return LiveBackupLinks(primary)
            if (text.length > MAX_LENGTH) return null
            return try {
                val data = JSONObject(text)
                if (data.opt("version") != 1) return null
                val saved = data.getJSONArray("stations")
                val unique = linkedSetOf<String>()
                for (i in 0 until saved.length()) {
                    val key = saved.opt(i) as? String ?: return null
                    if (!unique.add(key)) return null
                }
                LiveBackupLinks(primary, unique)
            } catch (_: JSONException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
        }
    }
}

/** Display ordinals distinguish equal station names without showing raw identifiers or manifest addresses. */
internal class LiveBackupChoice(
    val listing: LiveStationBoard.Listing, val playlist: Int, val position: Int, val group: String,
) {
    val key get() = listing.channel.stationKey
    fun matches(query: String) = listing.channel.name.contains(query, ignoreCase = true) ||
        listing.item.name.contains(query, ignoreCase = true) ||
        group.contains(query, ignoreCase = true)
}

internal fun List<LiveBackupChoice>.findBackups(text: String): List<LiveBackupChoice> {
    val query = text.trim()
    return if (query.isEmpty()) this else filter { it.matches(query) }
}

/** Join the visible board to the local installation. No guide, metadata or stream lookup is made here. */
internal class LiveBackupIndex(rows: List<Catalog>, board: LiveStationBoard, installed: List<InstalledAddon>) {
    private val byKey = linkedMapOf<String, LiveBackupChoice>()
    val choices: List<LiveBackupChoice>

    init {
        // A station can legitimately be in several groups. Reject repeated catalogue identities and
        // duplicate station IDs within one group before the normal display projection deduplicates them.
        val groups = installedGroups(installed)
        val repeated = rows.groupingBy { it.id }.eachCount()
        val rejected = mutableSetOf<Triple<String, String, String>>()
        val admitted = mutableMapOf<String, Set<MetaItem>>()
        for (row in rows) {
            val base = LiveGuidePolicy.listingBase(row) ?: continue
            val manifest = groups[row.id] ?: continue
            if (row.type?.lowercase() !in stationRows) continue
            val unique = mutableSetOf<Pair<String, String>>()
            for (item in row.items) {
                val id = item.type.id to item.id
                if (repeated[row.id] != 1 || !unique.add(id) || !item.isStation() || item.groupPreview?.sensitive == true ||
                    !manifest.offers("meta", item) || !manifest.offers("stream", item) ||
                    item.id != item.id.trim() || item.id.equals("null", ignoreCase = true) ||
                    item.id.any(Char::isISOControl) || item.serverTitleOnly || item.inferredEditorialType) {
                    rejected.add(Triple(base, item.type.id, item.id))
                }
            }
            if (repeated[row.id] == 1) {
                val membership = Collections.newSetFromMap(IdentityHashMap<MetaItem, Boolean>())
                membership.addAll(row.items)
                admitted[guideDigest(row.id)] = membership
            }
        }
        val playlists = mutableMapOf<String, Int>()
        for (rail in board.rows) {
            val source = rail.source ?: continue
            val membership = admitted[rail.id] ?: continue
            val playlist = playlists.getOrPut(source) { playlists.size + 1 }
            for (listing in rail.items) {
                if (listing.item !in membership) continue
                val channel = listing.channel
                if (Triple(channel.addonBase, channel.type, channel.id) in rejected || channel.stationKey in byKey) continue
                byKey[channel.stationKey] = LiveBackupChoice(listing, playlist, byKey.size + 1, rail.title)
            }
        }
        choices = byKey.values.toList()
    }

    fun get(key: String) = byKey[key]

    /** Never follow a backup's own links, infer a reverse link, or silently pick a replacement. */
    fun options(links: LiveBackupLinks, current: String): List<LiveBackupChoice> {
        val primary = byKey[links.primary] ?: return emptyList()
        if (current !in byKey || (current != links.primary && current !in links.stations)) return emptyList()
        return buildList {
            if (current != links.primary) add(primary)
            for (key in links.stations) if (key != current) byKey[key]?.let(::add)
        }
    }

    internal companion object {
        private val stationRows = setOf("tv", "channel", "channels", "live", "linear", "iptv")

        // A provider may advertise streams only for films or for a different set of station IDs.
        // Short declarations use the manifest scope. Resource objects can narrow that scope.
        internal fun JSONObject.offers(name: String, item: MetaItem): Boolean {
            val resources = optJSONArray("resources") ?: return false
            return (0 until resources.length()).any { i ->
                val scope = when (val entry = resources.opt(i)) {
                    name -> this
                    is JSONObject -> entry.takeIf { it.opt("name") == name } ?: return@any false
                    else -> return@any false
                }
                if (scope !== this && !LivePublicationAccess.permits(scope, false)) return@any false
                val types = (if (scope.has("types")) scope else this).optJSONArray("types") ?: return@any false
                if ((0 until types.length()).none { types.opt(it) == item.type.id }) return@any false
                val ids = if (scope.has("idPrefixes")) scope else this
                if (ids.isNull("idPrefixes")) return@any true
                val prefixes = ids.optJSONArray("idPrefixes") ?: return@any false
                prefixes.length() == 0 || (0 until prefixes.length()).any { index ->
                    val prefix = prefixes.opt(index)
                    prefix is String && item.id.startsWith(prefix)
                }
            }
        }

        internal fun permitsTuning(visit: LiveChannelVisit, installed: List<InstalledAddon>): Boolean {
            val channel = visit.station.channel
            if (installed.none { it.transportUrl == channel.addonBase && LiveRecordRights.viewingInstallation(it) })
                return false
            val row = visit.board.data.firstOrNull { visit.station.belongsTo(it) && it.items.any { item -> item === visit.item } }
                ?: return false
            if (row.type?.lowercase() !in stationRows || visit.board.data.count { it.id == row.id } != 1 ||
                row.items.singleOrNull { it.type.id == channel.type && it.id == channel.id } !== visit.item) return false
            val manifest = installedGroups(installed)[row.id] ?: return false
            return manifest.offers("meta", visit.item) && manifest.offers("stream", visit.item)
        }

        internal fun installedGroups(installed: List<InstalledAddon>): Map<String, JSONObject> {
            val groups = mutableMapOf<String, JSONObject>()
            val duplicate = mutableSetOf<String>()
            for (candidates in installed.groupBy { AddonOrder.normalize(it.transportUrl) }.values) {
                val provider = candidates.singleOrNull() ?: continue
                if (provider.isDisabled || !provider.hasCatalogs || !provider.providesMeta || !provider.providesStreams) continue
                val base = provider.transportUrl
                val uri = runCatching { URI(base) }.getOrNull() ?: continue
                if (uri.host.isNullOrEmpty() || uri.scheme?.lowercase() !in setOf("https", "http")) continue
                val raw = try { JSONObject(provider.rawDescriptorJson) } catch (_: JSONException) { continue }
                if (raw.opt("transportUrl") != base) continue
                val manifest = raw.optJSONObject("manifest") ?: continue
                if (!LivePublicationAccess.permits(raw, false) || !LivePublicationAccess.permits(manifest, false)) continue
                val catalogs = manifest.optJSONArray("catalogs") ?: continue
                for (i in 0 until catalogs.length()) {
                    val row = catalogs.optJSONObject(i) ?: continue
                    val type = row.opt("type") as? String ?: continue
                    val id = row.opt("id") as? String ?: continue
                    val key = CatalogLayoutKey.of(base, type, id)
                    if (groups.put(key, manifest) != null ||
                        !LivePublicationAccess.permits(row, type == "movie" || type == "series")) duplicate.add(key)
                }
            }
            return groups - duplicate
        }
    }
}
