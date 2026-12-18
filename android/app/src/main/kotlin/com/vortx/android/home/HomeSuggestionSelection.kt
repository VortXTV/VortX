package com.vortx.android.home

import com.vortx.android.config.RemoteConfig
import com.vortx.android.engine.OHJson
import com.vortx.android.engine.SourcePolicy
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import org.json.JSONObject

/** Rank only already-admitted suggestions. The cache holds anonymous ordinals, never cards. */
internal class HomeSuggestionSelection(
    private val resolve: (JSONObject) -> List<HomeProjection.Selection>? = Companion::query,
    // Local ranking only. The runtime must return the exact host selection or the host wins.
    private val trial: () -> Boolean = { RemoteConfig.isFeatureOn("homeProjection", true) },
) {
    private data class Cached(
        val input: HomeProjection.Suggestions, val trial: Boolean, val result: List<HomeProjection.Selection>,
    )
    private var cache: Cached? = null

    /** Use the actual arranged and admitted cards. A hidden or restricted pin must not suppress a pick. */
    fun applyToAdmitted(
        permit: HomeTaste.Permit,
        admitted: List<Catalog>,
        interests: List<Catalog>,
        editorial: List<Catalog>,
        watchedLead: MetaItem?,
        isLive: (HomeTaste.Permit) -> Boolean,
    ): List<Catalog> {
        val topSlot = admitted.indexOfFirst { it.id == TOP_PICKS_CATALOG_ID }
        val watchedSlot = admitted.indexOfFirst { it.id == BECAUSE_YOU_WATCHED_CATALOG_ID }
        if (topSlot < 0 && watchedSlot < 0) return admitted
        val pinIds = buildSet {
            interests.filter { HomeRail.forCatalog(it) == HomeRail.FOR_YOU }.forEach { add(it.id) }
            editorial.forEach { add(it.id) }
        }
        val history = admitted.getOrNull(watchedSlot)?.let {
            if (it.items.firstOrNull() == watchedLead) it else it.copy(title = HomeRail.BECAUSE_YOU_WATCHED.title)
        }
        val (top, watched) = visible(permit, admitted.getOrNull(topSlot)?.items.orEmpty(), history,
            admitted.filter { it.id in pinIds }, watchedSlot >= 0 && (topSlot < 0 || watchedSlot < topSlot), isLive)
        return admitted.mapIndexedNotNull { index, row ->
            when (index) {
                topSlot -> if (top.isEmpty()) null else row.copy(items = top)
                watchedSlot -> watched
                else -> row
            }
        }
    }

    fun visible(
        permit: HomeTaste.Permit?,
        top: List<MetaItem>,
        watched: Catalog?,
        pinned: List<Catalog>,
        watchedFirst: Boolean,
        isLive: (HomeTaste.Permit) -> Boolean = { it.choice.viewer.epoch.isActive },
    ): Pair<List<MetaItem>, Catalog?> {
        if (permit == null || !permit.choice.enabled || !isLive(permit)) return emptyList<MetaItem>() to null
        val picks = if (permit.top) top else emptyList()
        val history = if (permit.watched) watched?.items.orEmpty() else emptyList()
        if (picks.isEmpty() && history.isEmpty()) return emptyList<MetaItem>() to null
        fun key(item: MetaItem) = if (item.inferredEditorialType) null else HomeProjection.identity(item.type.id, item.id)
        val visible = pinned.asSequence().filter {
            when (HomeRail.forCatalog(it)) {
                HomeRail.FOR_YOU, HomeRail.EDITORIAL_COLLECTIONS -> true
                else -> false
            }
        }.flatMap { it.items.asSequence() }.mapNotNull(::key)
        val input = HomeProjection.suggestions(picks.map(::key), history.map(::key), watchedFirst, pinned = visible)
        val enabled = trial()
        val projected = cache?.takeIf { it.input == input && it.trial == enabled }?.result
            ?: HomeProjection.project(true, true, input.excluded, input.rows, enabled, resolve)
                .also { cache = Cached(input, enabled, it) }
        // Picker, profile and consent tokens can rotate during a native call.
        if (!isLive(permit)) return emptyList<MetaItem>() to null
        fun selected(slot: Int, items: List<MetaItem>) =
            projected.firstOrNull { it.slot == slot }?.items.orEmpty().map { items[it] }
        val first = if (watchedFirst) 1 else 0
        val retained = selected(1 - first, history)
        return selected(first, picks) to watched?.takeIf { retained.isNotEmpty() }?.copy(
            title = if (history.first() in retained) watched.title else HomeRail.BECAUSE_YOU_WATCHED.title,
            items = retained,
        )
    }

    companion object {
        fun query(input: JSONObject): List<HomeProjection.Selection>? =
            SourcePolicy.resolve("homeProjection", input)?.get("result")?.let(::decode)

        fun decode(bytes: ByteArray): List<HomeProjection.Selection>? = try {
            fun index(raw: ByteArray): Int {
                val text = OHJson.utf8(raw)
                return text.toInt().also { require(it >= 0 && it.toString() == text) }
            }
            val result = OHJson.Obj(bytes)
            require(result.keys == setOf("rows"))
            OHJson.array(result.raw("rows")).map {
                val row = OHJson.Obj(it)
                require(row.keys == setOf("slot", "items"))
                HomeProjection.Selection(index(row.raw("slot")), OHJson.array(row.raw("items")).map(::index))
            }
        } catch (_: Exception) {
            null
        }
    }
}
