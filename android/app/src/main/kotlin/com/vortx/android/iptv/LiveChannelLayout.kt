package com.vortx.android.iptv

import com.vortx.android.iptv.LiveStationBoard.Rail
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** One viewer's choices for one exact playlist. A null baseline means new groups are visible. */
internal data class LiveChannelLayout(
    val hiddenGroups: Set<String> = emptySet(),
    val hiddenChannels: Set<String> = emptySet(),
    val knownGroups: Set<String>? = null,
    val groupOrder: List<String> = emptyList(),
    val channelOrder: Map<String, List<String>> = emptyMap(),
    val channelNames: Map<String, String> = emptyMap(),
    val groupNames: Map<String, String> = emptyMap(),
    val stationNumbers: Map<String, Int> = emptyMap(),
    val prefix: String? = null,
    val customGroups: List<LiveCustomGroup> = emptyList(),
) {
    val filtersVisibility get() = hiddenGroups.isNotEmpty() || hiddenChannels.isNotEmpty() || knownGroups != null

    fun groupHidden(id: String) = id in hiddenGroups || (knownGroups != null && id !in knownGroups && customGroups.none { it.id == id })

    fun hideNew(enabled: Boolean, groups: List<Rail>): LiveChannelLayout {
        if (enabled == (knownGroups != null)) return this
        if (enabled) return copy(knownGroups = groups.mapTo(mutableSetOf()) { it.id })
        // Turning the rule off affects future arrivals. Keep today's hidden groups hidden.
        return copy(knownGroups = null, hiddenGroups = hiddenGroups + groups.mapNotNull { it.id.takeIf(::groupHidden) })
    }

    fun toggleGroup(id: String) = if (groupHidden(id)) {
        copy(hiddenGroups = hiddenGroups - id, knownGroups = knownGroups?.plus(id))
    } else copy(hiddenGroups = hiddenGroups + id)

    fun toggleChannel(id: String) =
        copy(hiddenChannels = if (id in hiddenChannels) hiddenChannels - id else hiddenChannels + id)

    /** Unranked arrivals follow the saved order in their original order. No repeated indexOf on long lists. */
    private inline fun <T> ordered(items: List<T>, order: List<String>?, id: (T) -> String): List<T> {
        if (order.isNullOrEmpty()) return items
        val remaining = items.associateByTo(linkedMapOf(), id)
        return buildList(items.size) {
            order.forEach { remaining.remove(it)?.let(::add) }
            addAll(remaining.values)
        }
    }

    fun groups(groups: List<Rail>) = ordered(groups, groupOrder) { it.id }
    fun channels(group: Rail) = ordered(group.items, channelOrder[group.id]) { it.channel.stationKey }

    fun move(groupId: String?, ids: List<String>, index: Int, step: Int): LiveChannelLayout {
        val to = index + step
        if (to !in ids.indices || index !in ids.indices) return this
        val moved = ids.toMutableList().apply { add(to, removeAt(index)) }
        return if (groupId == null) copy(groupOrder = moved)
        else copy(channelOrder = channelOrder + (groupId to moved))
    }

    private fun validate() {
        require(prefix == null || validStationLabel(prefix))
        require(customGroups.size <= MAX_STATION_GROUPS)
        require(customGroups.sumOf { it.members.size.toLong() } <= MAX_STATION_MEMBERS)
        val ids = customGroups.mapTo(mutableSetOf()) { stationDigest(it.id) }
        require(ids.size == customGroups.size)
        for (group in customGroups) {
            require(group.follow == null || group.members.isEmpty() && stationDigest(group.follow) !in ids)
            require(group.members.distinct().size == group.members.size)
        }
        for (names in listOf(channelNames.values, groupNames.values + customGroups.map { it.title })) {
            require(names.all(::validStationLabel) && names.map(::stationLabelKey).distinct().size == names.size)
        }
        require(stationNumbers.values.all { it in 1..9999 } && stationNumbers.values.toSet().size == stationNumbers.size)
    }

    /** Only user-entered display text and digests are persisted. Provider labels remain on the board. */
    fun encode(): String? {
        if (this == LiveChannelLayout()) return null
        validate()
        fun fields(values: Map<String, *>) = JSONObject().also { result ->
            values.forEach { (key, value) -> result.put(stationDigest(key), value) }
        }
        val custom = JSONArray()
        customGroups.forEach { group ->
            custom.put(JSONObject().put("id", group.id).put("title", group.title)
                .put("follow", group.follow).put("members", stationIds(group.members)))
        }
        return JSONObject().put("version", 2)
            .put("groups", stationIds(hiddenGroups)).put("channels", stationIds(hiddenChannels))
            .put("known", knownGroups?.let(::stationIds)).put("order", stationIds(groupOrder))
            .put("within", fields(channelOrder.mapValues { stationIds(it.value) }))
            .put("names", fields(channelNames)).put("titles", fields(groupNames)).put("numbers", fields(stationNumbers))
            .put("prefix", prefix).put("custom", custom)
            .toString().also { require(it.length <= MAX_LENGTH) }
    }

    companion object {
        private const val MAX_LENGTH = 4_000_000

        fun decode(text: String?): LiveChannelLayout? {
            if (text == null) return LiveChannelLayout()
            if (text.length > MAX_LENGTH) return null
            return try {
                val saved = JSONObject(text)
                val version = saved.opt("version")
                if (version != 1 && version != 2) return null
                fun <T> fields(key: String, read: (JSONObject, String) -> T): Map<String, T> {
                    val values = saved.getJSONObject(key)
                    return values.keys().asSequence().associate { stationDigest(it) to read(values, it) }
                }
                val layout = LiveChannelLayout(
                    stationIds(saved.getJSONArray("groups")).toSet(), stationIds(saved.getJSONArray("channels")).toSet(),
                    if (saved.has("known")) stationIds(saved.getJSONArray("known")).toSet() else null,
                    stationIds(saved.getJSONArray("order")), fields("within") { obj, id -> stationIds(obj.getJSONArray(id)) },
                )
                if (version == 1) return layout
                val custom = saved.getJSONArray("custom")
                require(custom.length() <= MAX_STATION_GROUPS)
                layout.copy(
                    channelNames = fields("names") { obj, id -> obj.getString(id) },
                    groupNames = fields("titles") { obj, id -> obj.getString(id) },
                    stationNumbers = fields("numbers") { obj, id -> requireNotNull(obj.opt(id) as? Int) },
                    prefix = if (saved.has("prefix")) saved.getString("prefix") else null,
                    customGroups = List(custom.length()) { index ->
                        val row = custom.getJSONObject(index)
                        LiveCustomGroup(row.getString("id"), row.getString("title"),
                            if (row.has("follow")) row.getString("follow") else null, stationIds(row.getJSONArray("members")))
                    },
                ).also { it.validate() }
            } catch (_: JSONException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
        }
    }
}

/** Preserve interleaved provider slots. Any additional local rows follow the source’s last slot. */
internal fun arrangedLiveRows(
    original: List<Rail>, playlists: Map<String, List<Rail>>, layouts: Map<String, LiveChannelLayout>,
): List<Rail> {
    val ordered = playlists.mapValues { (source, groups) -> (layouts[source]?.projectedGroups(groups) ?: groups).iterator() }
    return buildList {
        for (slot in original) {
            val source = slot.source
            if (source == null) {
                add(slot)
                continue
            }
            val rows = ordered.getValue(source)
            rows.next()?.let(::add)
            if (slot === playlists.getValue(source).last()) while (rows.hasNext()) rows.next()?.let(::add)
        }
    }
}
