package com.vortx.android.iptv

import com.vortx.android.iptv.LiveStationBoard.Listing
import com.vortx.android.iptv.LiveStationBoard.Rail
import java.text.Normalizer
import java.util.Locale
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

internal const val MAX_STATION_LABEL = 80
internal const val MAX_STATION_GROUPS = 64
internal const val MAX_STATION_MEMBERS = 20_000

private val unsafeLabel = Regex("""[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]|://|//|www\.|(?:mailto|magnet|data|file):|[a-f0-9]{64}""",
    RegexOption.IGNORE_CASE)

internal fun validStationLabel(value: String) = value.length in 1..MAX_STATION_LABEL &&
    value.isNotBlank() && value.trim() == value && !unsafeLabel.containsMatchIn(value)

internal fun stationLabelKey(value: String) =
    Normalizer.normalize(value.trim(), Normalizer.Form.NFC).lowercase(Locale.ROOT)

internal fun stationDigest(value: String) = value.also {
    require(it.length == 64 && it.all { c -> c in '0'..'9' || c in 'a'..'f' })
}

internal fun stationIds(ids: Collection<String>) = JSONArray().also { result -> ids.forEach { result.put(stationDigest(it)) } }
internal fun stationIds(ids: JSONArray) = List(ids.length()) { stationDigest(ids.getString(it)) }

/** Replace only visible slots. Missing stations keep their position until the source offers them again. */
internal fun mergeStationOrder(previous: List<String>, visible: Set<String>, next: List<String>): List<String> {
    val pending = next.iterator()
    return buildList {
        previous.forEach { if (it !in visible) add(it) else if (pending.hasNext()) add(pending.next()) }
        while (pending.hasNext()) add(pending.next())
    }
}

/** Each group follows one provider row or holds exact station digests, never a copy of provider metadata. */
internal data class LiveCustomGroup(
    val id: String, val title: String, val follow: String? = null, val members: List<String> = emptyList(),
) {
    fun withVisibleMembers(visible: Set<String>, ordered: List<String>) =
        copy(follow = null, members = mergeStationOrder(members, visible, ordered))
}

internal data class LiveHomeGroup(val source: String, val group: String)

/** The selected Home row and the favourites order span playlists, but never viewers. */
internal data class LiveStationChoices(val home: LiveHomeGroup? = null, val favouriteOrder: List<String> = emptyList()) {
    fun encode(): String? {
        if (this == LiveStationChoices()) return null
        require(favouriteOrder.size <= LiveTVLibraryPolicy.FAVOURITE_LIMIT && favouriteOrder.toSet().size == favouriteOrder.size)
        return JSONObject().put("version", 1).put("favourites", stationIds(favouriteOrder)).also { saved ->
            home?.let { saved.put("source", stationDigest(it.source)).put("group", stationDigest(it.group)) }
        }.toString()
    }

    companion object {
        fun decode(raw: String?): LiveStationChoices? {
            if (raw == null) return LiveStationChoices()
            if (raw.length > 36_000) return null
            return try {
                val saved = JSONObject(raw)
                if (saved.opt("version") != 1 || saved.has("source") != saved.has("group")) return null
                val home = if (saved.has("source")) LiveHomeGroup(stationDigest(saved.getString("source")),
                    stationDigest(saved.getString("group"))) else null
                LiveStationChoices(home, stationIds(saved.getJSONArray("favourites"))).also { it.encode() }
            } catch (_: JSONException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
        }
    }
}

internal data class LiveStationDraft(val layout: LiveChannelLayout, val choices: LiveStationChoices) {
    fun reset(source: String) = LiveStationDraft(LiveChannelLayout(), choices.copy(home = choices.home?.takeUnless {
        it.source == source
    }))

    fun deleteGroup(source: String, id: String) = copy(
        layout = layout.copy(customGroups = layout.customGroups.filterNot { it.id == id },
            hiddenGroups = layout.hiddenGroups - id, groupOrder = layout.groupOrder - id, channelOrder = layout.channelOrder - id),
        choices = choices.copy(home = choices.home?.takeUnless { it == LiveHomeGroup(source, id) }),
    )
}

/** One bounded undo snapshot for each editor transaction, including batch and reset. */
internal data class LiveStationHistory(val now: LiveStationDraft, val last: LiveStationDraft? = null) {
    fun change(next: LiveStationDraft) = if (next == now) this else LiveStationHistory(next, now)
    fun undo() = last?.let { LiveStationHistory(it) } ?: this
}

internal fun LiveChannelLayout.visibility(ids: Set<String>, groups: Boolean, hide: Boolean): LiveChannelLayout = when {
    !groups -> copy(hiddenChannels = if (hide) hiddenChannels + ids else hiddenChannels - ids)
    hide -> copy(hiddenGroups = hiddenGroups + ids)
    else -> copy(hiddenGroups = hiddenGroups - ids, knownGroups = knownGroups?.plus(ids))
}

internal fun LiveChannelLayout.stripPrefix(original: String): String {
    val text = prefix ?: return original
    if (!original.startsWith(text, ignoreCase = true)) return original
    return original.drop(text.length).trimStart().ifBlank { original }
}

internal fun LiveChannelLayout.displayName(listing: Listing) =
    channelNames[listing.channel.stationKey] ?: stripPrefix(listing.item.name)

internal fun LiveChannelLayout.labelAvailable(
    providers: List<Rail>, value: String, station: String? = null, group: String? = null,
): Boolean {
    if (!validStationLabel(value)) return false
    val key = stationLabelKey(value)
    if (station != null) {
        return channelNames.none { (id, label) -> id != station && stationLabelKey(label) == key } &&
            providers.none { rail -> rail.items.any { it.channel.stationKey != station && stationLabelKey(displayName(it)) == key } }
    }
    return groupNames.none { (id, name) -> id != group && stationLabelKey(name) == key } &&
        customGroups.none { it.id != group && stationLabelKey(it.title) == key } &&
        providers.none { it.id != group && stationLabelKey(groupNames[it.id] ?: it.title) == key }
}

/** Derive local groups from the visible provider memberships, never from saved material or another list. */
internal fun LiveChannelLayout.editorGroups(providers: List<Rail>): List<Rail> {
    if (customGroups.isEmpty()) return groups(providers)
    val byId = providers.associateBy { it.id }
    val visible = linkedMapOf<String, Listing>()
    val followed = mutableMapOf<String, List<Listing>>()
    for (rail in providers) {
        if (groupHidden(rail.id)) continue
        val current = channels(rail).filterNot { it.channel.stationKey in hiddenChannels }
        current.forEach { visible.putIfAbsent(it.channel.stationKey, it) }
        followed[rail.id] = current
    }
    val custom = customGroups.mapNotNull { group ->
        if (group.id in byId) return@mapNotNull null
        val items = if (group.follow != null) followed[group.follow].orEmpty() else group.members.mapNotNull(visible::get)
        Rail(group.id, group.title, items, providers.firstOrNull()?.source)
    }
    return groups(providers + custom)
}

internal fun LiveChannelLayout.projectedGroups(providers: List<Rail>): List<Rail?> {
    val custom = customGroups.mapTo(mutableSetOf()) { it.id }
    val labels = java.util.IdentityHashMap<Listing, Listing>()
    fun named(listing: Listing) = labels.getOrPut(listing) {
        val name = displayName(listing)
        if (listing.channel.name == name) listing else listing.copy(
            channel = listing.channel.copy(name = name, providerName = listing.item.name))
    }
    // Several user groups may follow the same very large provider list.
    val rendered = java.util.IdentityHashMap<List<Listing>, List<Listing>>()
    return editorGroups(providers).map { rail ->
        if (groupHidden(rail.id)) return@map null
        val ordered = channels(rail)
        val visible = rendered.getOrPut(ordered) {
            ordered.mapNotNull { if (it.channel.stationKey in hiddenChannels) null else named(it) }
        }
        if (visible.isEmpty() && (rail.items.isNotEmpty() || rail.id in custom)) null
        else rail.copy(title = groupNames[rail.id] ?: rail.title, items = visible)
    }
}

/** Global Search never turns a provider's loose type/ID hit into a station route. */
internal fun LiveStationBoard.searchStations(
    query: String, numbers: Map<String, Int>, checkActive: () -> Unit = {},
): List<Listing> {
    if (query.isBlank()) return emptyList()
    return GuideBrowse.search(channels, emptyMap(), 0, query, false, GuideFilter.STATIONS, numbers, checkActive)
        .mapNotNull { match ->
            byKey[match.channel.key]?.takeIf { it.channel.addonBase.isNotEmpty() && it.item.isStation() }
        }
}
