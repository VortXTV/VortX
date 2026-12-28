package com.vortx.android.ui.settings

import com.vortx.android.profile.ContinueWatchingOwnerGate

/** IDs survive translations. Identity, credentials and recovery are always reachable. */
internal enum class SettingsSlot(val id: String, val canHide: Boolean = true) {
    PROFILES("profiles", false), PICKER_TOOLS("picker_tools", false), ACCOUNT("account", false),
    STREMIO("stremio", false), METADATA("metadata", false), INTEGRATIONS("integrations", false),
    SERVICES("services", false), SERVERS("servers", false), LIVE("live", false),
    USENET("usenet", false), INDEXERS("indexers", false), DEBRID("debrid", false),
    BACKUP("backup", false), DIAGNOSTICS("diagnostics", false), ABOUT("about", false),
    APPEARANCE("appearance"), POSTERS("posters"), HOME("home"), ALERTS("alerts"), TABS("tabs"),
    ADDONS("addons"), PLAYBACK("playback"), SOURCES("sources"), DOWNLOADS("downloads"),
    LIBRARY("library"), COLLECTIONS("collections"), STATS("stats"), GALLERY("gallery"),
    AMBIENT("ambient"), DELAY("delay"), AUDIO("audio"), LOUDNESS("loudness"), CAPTIONS("captions"),
    EXTERNAL_SUBTITLES("external_subtitles"), VIDEO("video"), SKIP("skip"), PROVIDER("provider"),
    PERFORMANCE("performance"), EFFECTS("effects"), HISTORY("history"),
}

internal class SettingsEntry<T>(val slot: SettingsSlot, val title: String, val matches: Boolean, val body: T)

/** Built from the live, gated rows. Storage only influences placement, never row construction. */
internal class SettingsMenu<T>(private val query: String = "") {
    private val entries = linkedMapOf<SettingsSlot, SettingsEntry<T>>()
    val ids get() = entries.keys.toList()
    fun section(slot: SettingsSlot, title: String, matches: Boolean = true, body: T) {
        val titleMatch = query.isNotEmpty() && title.contains(query, ignoreCase = true)
        entries[slot] = SettingsEntry(slot, title, matches || titleMatch, body)
    }
    operator fun get(slot: SettingsSlot) = entries.getValue(slot)

    fun visible(
        layout: SettingsOrder,
        showAll: Boolean = false,
        searching: Boolean = false,
        simple: Boolean = false,
    ): List<SettingsEntry<T>> {
        val available = when {
            searching -> ids.filter { get(it).matches }
            simple && !showAll -> ids.filter { it in essentials || it in layout.pinned }
            else -> ids
        }
        return layout.rows(available, showAll, searching).map(::get)
    }

    private companion object {
        val essentials = setOf(
            SettingsSlot.PROFILES, SettingsSlot.PICKER_TOOLS, SettingsSlot.ACCOUNT, SettingsSlot.STREMIO,
            SettingsSlot.APPEARANCE, SettingsSlot.ADDONS, SettingsSlot.PLAYBACK, SettingsSlot.DOWNLOADS,
            SettingsSlot.BACKUP,
        )
    }
}

@ConsistentCopyVisibility
internal data class SettingsOrder private constructor(
    private val order: List<SettingsSlot>,
    val pinned: List<SettingsSlot>,
    val hidden: Set<SettingsSlot>,
) {
    fun rows(available: List<SettingsSlot>, showAll: Boolean = false, searching: Boolean = false): List<SettingsSlot> {
        if (searching) return available.distinct()
        return (pinned + order + available).distinct().filter { it in available && (showAll || it !in hidden) }
    }

    fun pin(slot: SettingsSlot) = copy(
        pinned = if (slot in pinned) pinned - slot else pinned + slot,
        hidden = hidden - slot,
    )

    fun hide(slot: SettingsSlot) = when {
        !slot.canHide -> this
        slot in hidden -> copy(hidden = hidden - slot)
        else -> copy(pinned = pinned - slot, hidden = hidden + slot)
    }

    fun move(available: List<SettingsSlot>, slot: SettingsSlot, delta: Int): SettingsOrder {
        if (delta != -1 && delta != 1) return this
        val pin = slot in pinned
        val group = rows(available).filter { (it in pinned) == pin }
        val index = group.indexOf(slot)
        if (index < 0) return this
        val other = group.getOrNull(index + delta) ?: return this
        // Swap only the two live neighbours, leaving temporarily unavailable rows in their saved slots.
        val revised = (if (pin) pinned else (order + available).distinct()).map {
            when (it) { slot -> other; other -> slot; else -> it }
        }
        return if (pin) copy(pinned = revised) else copy(order = revised)
    }

    fun encode(): String = listOf(order, pinned, hidden).joinToString("|", prefix = "v1|") { group ->
        group.joinToString(",") { it.id }
    }

    companion object {
        val Default = SettingsOrder(emptyList(), emptyList(), emptySet())
        private val known = SettingsSlot.entries.associateBy { it.id }

        fun decode(raw: String?): SettingsOrder {
            if (raw == null || raw.length > 4096) return Default
            val fields = raw.split('|', limit = 5)
            if (fields.size != 4 || fields.first() != "v1") return Default
            fun ids(index: Int) = fields[index].split(',').mapNotNull(known::get).distinct()
            val pins = ids(2)
            return SettingsOrder(ids(1), pins, ids(3).filter { it.canHide && it !in pins }.toSet())
        }
    }
}

internal class SettingsOrderSession(
    private val current: () -> Boolean,
    private val read: () -> String?,
    private val write: (String?) -> Unit,
) {
    private var retired = false
    val initial = ContinueWatchingOwnerGate.serialized {
        if (current()) SettingsOrder.decode(read()) else SettingsOrder.Default
    }

    fun retire() { retired = true }

    fun save(before: SettingsOrder, next: SettingsOrder): Boolean = ContinueWatchingOwnerGate.serialized {
        if (retired || !current() || SettingsOrder.decode(read()) != before) return@serialized false
        write(next.takeUnless { it == SettingsOrder.Default }?.encode())
        true
    }
}
