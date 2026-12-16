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
        val input: List<HomeProjection.Row>, val trial: Boolean, val result: List<HomeProjection.Selection>,
    )
    private var cache: Cached? = null

    fun visible(
        permit: HomeTaste.Permit?,
        top: List<MetaItem>,
        watched: Catalog?,
        interests: List<Catalog>,
        watchedFirst: Boolean,
        isLive: (HomeTaste.Permit) -> Boolean = { it.choice.viewer.epoch.isActive },
    ): Pair<List<MetaItem>, Catalog?> {
        if (permit == null || !permit.choice.enabled || !isLive(permit)) return emptyList<MetaItem>() to null
        val picks = if (permit.top) top else emptyList()
        val history = if (permit.watched) watched?.items.orEmpty() else emptyList()
        if (picks.isEmpty() && history.isEmpty()) return emptyList<MetaItem>() to null
        fun key(item: MetaItem) = HomeProjection.identity(item.type.id, item.id)
        val favourites = interests.asSequence().filter { HomeRail.forCatalog(it) == HomeRail.FOR_YOU }
            .flatMap { it.items.asSequence() }.mapNotNull(::key).toSet()
        val rows = HomeProjection.suggestions(picks.map(::key), history.map(::key), watchedFirst, favourites)
        val enabled = trial()
        val projected = cache?.takeIf { it.input == rows && it.trial == enabled }?.result
            ?: HomeProjection.project(true, true, emptySet(), rows, enabled, resolve)
                .also { cache = Cached(rows, enabled, it) }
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
