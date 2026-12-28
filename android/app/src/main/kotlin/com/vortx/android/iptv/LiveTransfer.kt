package com.vortx.android.iptv

import com.vortx.android.engine.OHJson
import org.json.JSONArray
import org.json.JSONObject

internal const val LIVE_TRANSFER_LIMIT = 64 * 1024
private const val FORMAT = "vortx.live.1"
private const val DOMAIN = "$FORMAT\u0000"

private fun validTransferPart(value: String) = value.isNotBlank() && value == value.trim() &&
    value.none(Char::isISOControl) && value.length <= 8192 && value.toByteArray().decodeToString() == value

/** These are portable, installation-qualified fingerprints. Never encode native storage keys or display labels. */
private class TransferStation(val channel: LiveGuideChannel) {
    val source = guideDigest(DOMAIN + channel.addonBase)
    val token = guideDigest("$DOMAIN${channel.addonBase}\u0000${channel.type}\u0000${channel.id}")
}

private data class TransferGroup(val source: String, val members: List<String>)

private class TransferText(val favourites: List<String>, val groups: List<TransferGroup>) {
    init {
        require(favourites.isNotEmpty() || groups.isNotEmpty())
        require(favourites.size <= LiveTVLibraryPolicy.FAVOURITE_LIMIT && favourites.distinct().size == favourites.size)
        require(groups.size <= MAX_STATION_GROUPS && groups.all { it.members.isNotEmpty() })
        require(groups.distinct().size == groups.size)
    }

    fun encode(): String {
        val snapshots = JSONArray()
        for (group in groups) snapshots.put(JSONObject().put("source", group.source).put("members", stationIds(group.members)))
        return JSONObject().put("format", FORMAT).put("favourites", stationIds(favourites)).put("groups", snapshots)
            .toString().also { require(it.length <= LIVE_TRANSFER_LIMIT) }
    }

    companion object {
        fun parse(text: String): TransferText {
            require(text.length in 1..LIVE_TRANSFER_LIMIT && text.all { it.code < 128 })
            // Android's JSONObject accepts duplicate keys, comments and trailing values. Enforce a single strict document.
            val root = OHJson.Obj(text.toByteArray())
            require(root.keys == setOf("format", "favourites", "groups") && root.text("format") == FORMAT)
            fun ids(bytes: ByteArray) = OHJson.array(bytes).map { stationDigest(OHJson.text(it)) }.also {
                require(it.distinct().size == it.size)
            }
            val snapshots = OHJson.array(root.raw("groups"))
            require(snapshots.size <= MAX_STATION_GROUPS)
            return TransferText(ids(root.raw("favourites")), snapshots.map { raw ->
                val group = OHJson.Obj(raw)
                require(group.keys == setOf("source", "members"))
                TransferGroup(stationDigest(group.text("source")), ids(group.raw("members")))
            })
        }
    }
}

internal class LiveTransferPreview(
    val matched: List<LiveGuideChannel>, val missing: Int,
    val original: List<String>, val favourites: List<String>,
    val before: Map<String, LiveChannelLayout>, val changes: Map<String, LiveChannelLayout>,
) {
    val addedFavourites = favourites.size - original.size
    val addedGroups = changes.entries.sumOf { (source, layout) ->
        layout.customGroups.size - before.getValue(source).customGroups.size
    }
    val canMerge get() = addedFavourites > 0 || addedGroups > 0
}

/** Only current visible, unambiguous stations from enabled installations are matches.
 * Following a provider group transfers today's visible membership as a local, editable snapshot. */
internal class LiveTransfer(private val board: LiveStationBoard, index: LiveBackupIndex) {
    private val byStation = index.choices.mapNotNull { choice ->
        val channel = choice.listing.channel
        if (board.searchProjection || channel.guideIdentityDisputed || !validTransferPart(channel.addonBase) ||
            !validTransferPart(channel.type) || !validTransferPart(channel.id)) null else TransferStation(channel)
    }.associateBy { it.channel.stationKey }

    fun export(favourites: List<String>): String? = try {
        val saved = board.favourites(favourites).mapNotNull { byStation[it.channel.stationKey]?.token }
        val groups = linkedSetOf<TransferGroup>()
        var count = saved.size
        for (rail in board.rows) {
            val source = rail.source ?: continue
            val layout = board.layouts[source] ?: continue
            if (layout.customGroups.none { it.id == rail.id } || layout.groupHidden(rail.id)) continue
            val members = linkedSetOf<String>()
            var playlist: String? = null
            for (entry in rail.items) {
                val station = byStation[entry.channel.stationKey] ?: continue
                if (guideDigest(station.channel.addonBase) != source) continue
                playlist = station.source
                members.add(station.token)
                require(members.size <= LIVE_TRANSFER_LIMIT / 64)
            }
            if (playlist != null && groups.add(TransferGroup(playlist, members.toList()))) {
                count += members.size
                require(groups.size <= MAX_STATION_GROUPS && count <= LIVE_TRANSFER_LIMIT / 64)
            }
        }
        TransferText(saved, groups.toList()).encode()
    } catch (_: IllegalArgumentException) {
        null
    }

    fun preview(text: String, favourites: List<String>, groupLabel: String): LiveTransferPreview? = try {
        val transfer = TransferText.parse(text)
        val byToken = byStation.values.associateBy { it.token }
        val matched = linkedMapOf<String, LiveGuideChannel>()
        val missing = mutableSetOf<String>()
        fun match(token: String, source: String? = null): LiveGuideChannel? {
            val station = byToken[token]
            if (station == null) {
                missing.add(token)
                return null
            }
            require(source == null || source == station.source)
            matched[token] = station.channel
            return station.channel
        }
        val saved = board.favourites(favourites).mapTo(mutableSetOf()) { it.channel.key }
        val next = favourites + transfer.favourites.mapNotNull { match(it)?.key?.takeIf(saved::add) }
        require(next.size <= LiveTVLibraryPolicy.FAVOURITE_LIMIT)
        val before = mutableMapOf<String, LiveChannelLayout>()
        val changes = mutableMapOf<String, LiveChannelLayout>()
        var ordinal = 0
        for (snapshot in transfer.groups) {
            val joined = snapshot.members.mapNotNull { match(it, snapshot.source) }
            val first = joined.firstOrNull() ?: continue
            val source = guideDigest(first.addonBase)
            val members = joined.map { it.stationKey }
            val rails = board.playlists.getValue(source)
            val layout = changes[source] ?: board.layouts[source] ?: LiveChannelLayout()
            val id = guideDigest("live-import:" + snapshot.source + snapshot.members.joinToString(""))
            if (id in layout.hiddenGroups || layout.customGroups.any { it.id == id || it.members == members } ||
                board.rows.any { row -> row.source == source && layout.customGroups.any { it.id == row.id } &&
                    row.items.map { it.channel.stationKey } == members }) continue
            require(rails.none { it.id == id } && layout.customGroups.size < MAX_STATION_GROUPS)
            var title: String
            do {
                title = "$groupLabel ${++ordinal}"
                require(validStationLabel(title))
            } while (!layout.labelAvailable(rails, title))
            before.putIfAbsent(source, layout)
            changes[source] = layout.copy(customGroups = layout.customGroups + LiveCustomGroup(id, title, members = members))
        }
        changes.values.forEach { it.encode() }
        LiveTransferPreview(matched.values.toList(), missing.size, favourites, next, before, changes)
    } catch (_: Exception) {
        null
    }
}

internal fun readLiveTransferText(stream: java.io.InputStream, size: Long, current: () -> Boolean): String? {
    if (size !in 1L..LIVE_TRANSFER_LIMIT.toLong() || !current()) return null
    val bytes = ByteArray(size.toInt())
    var at = 0
    while (at < bytes.size) {
        if (!current()) return null
        val count = stream.read(bytes, at, bytes.size - at)
        if (count <= 0) return null
        at += count
    }
    if (!current() || stream.read() != -1 || bytes.any { it < 0 }) return null
    return bytes.decodeToString().takeIf { current() }
}
