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
) {
    val filtersVisibility get() = hiddenGroups.isNotEmpty() || hiddenChannels.isNotEmpty() || knownGroups != null

    fun groupHidden(id: String) = id in hiddenGroups || (knownGroups != null && id !in knownGroups)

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

    /** Only digests are admitted, in keys as well as values. Reset removes the entire slot. */
    fun encode(): String? {
        if (this == LiveChannelLayout()) return null
        fun array(ids: Collection<String>) = JSONArray().also { result -> ids.forEach { result.put(checked(it)) } }
        val orders = JSONObject()
        channelOrder.forEach { (group, order) -> orders.put(checked(group), array(order)) }
        return JSONObject().put("version", 1)
            .put("groups", array(hiddenGroups)).put("channels", array(hiddenChannels))
            .put("known", knownGroups?.let(::array)).put("order", array(groupOrder)).put("within", orders)
            .toString().also { require(it.length <= MAX_LENGTH) }
    }

    companion object {
        private const val MAX_LENGTH = 4_000_000
        private fun checked(id: String) = id.also {
            require(it.length == 64 && it.all { c -> c in '0'..'9' || c in 'a'..'f' })
        }

        fun decode(text: String?): LiveChannelLayout? {
            if (text == null) return LiveChannelLayout()
            if (text.length > MAX_LENGTH) return null
            return try {
                fun ids(array: JSONArray) = List(array.length()) { checked(array.getString(it)) }
                val saved = JSONObject(text)
                if (saved.optInt("version") != 1) return null
                val orders = saved.getJSONObject("within")
                LiveChannelLayout(
                    ids(saved.getJSONArray("groups")).toSet(), ids(saved.getJSONArray("channels")).toSet(),
                    if (saved.has("known")) ids(saved.getJSONArray("known")).toSet() else null,
                    ids(saved.getJSONArray("order")),
                    orders.keys().asSequence().associate { checked(it) to ids(orders.getJSONArray(it)) },
                )
            } catch (_: JSONException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
        }
    }
}

/** Keep other providers in their original slots, including unidentifiable rows which cannot be edited. */
internal fun arrangedLiveRows(
    original: List<Rail>, playlists: Map<String, List<Rail>>, layouts: Map<String, LiveChannelLayout>,
): List<Rail> {
    val ordered = playlists.mapValues { (source, groups) -> (layouts[source]?.groups(groups) ?: groups).iterator() }
    return original.mapNotNull { slot ->
        val source = slot.source ?: return@mapNotNull slot
        val group = ordered.getValue(source).next()
        val layout = layouts[source] ?: return@mapNotNull group
        if (layout.groupHidden(group.id)) return@mapNotNull null
        val visible = layout.channels(group).filterNot { it.channel.stationKey in layout.hiddenChannels }
        if (visible.isEmpty() && group.items.isNotEmpty()) null else group.copy(items = visible)
    }
}
