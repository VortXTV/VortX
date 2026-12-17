package com.vortx.android.home

import org.json.JSONArray
import org.json.JSONObject

/** Slots are local to one call. Only a host-verified match gets a nonzero identity. */
internal object HomeProjection {
    data class Item(val identity: Int, val taste: Int = 0, val allowed: Boolean = true)
    data class Row(val personalised: Boolean, val cap: Int, val items: List<Item>, val allowed: Boolean = true)
    data class Selection(val slot: Int, val items: List<Int>)

    /** Only movie or series identities resolved by the recommendations source are comparable. */
    fun identity(type: String, id: String): String? {
        if (type != "movie" && type != "series" || id.length !in 9..12 || !id.startsWith("tt") ||
            id.drop(2).any { it !in '0'..'9' } || id.drop(2).all { it == '0' }) return null
        return "$type:$id"
    }

    data class Suggestions(val rows: List<Row>, val excluded: Set<Int>)

    fun suggestions(
        top: List<String?>, watched: List<String?>, watchedFirst: Boolean,
        favourites: Set<String> = emptySet(), pinned: Sequence<String> = emptySequence(),
    ): Suggestions {
        val numbers = mutableMapOf<String, Int>()
        val lists = if (watchedFirst) listOf(watched, top) else listOf(top, watched)
        val rows = lists.map { list ->
            Row(true, 20, list.map { key ->
                if (key == null) Item(0)
                else Item(numbers.getOrPut(key) { numbers.size + 1 }, if (key in favourites) 1 else 0)
            })
        }
        // Only overlapping pins get an ordinal. Unrelated changes leave the projection cache valid.
        return Suggestions(rows, pinned.mapNotNullTo(mutableSetOf()) { numbers[it] })
    }

    /** The host supplies pinned row order. Exclusions and ranking apply only to suggestions. */
    fun project(
        viewerEligible: Boolean,
        tasteEnabled: Boolean,
        excluded: Set<Int>,
        rows: List<Row>,
        trial: Boolean,
        query: (JSONObject) -> List<Selection>? = { null },
    ): List<Selection> {
        if (!viewerEligible || rows.isEmpty()) return emptyList()
        val seen = (excluded - 0).toMutableSet()
        val result = rows.mapIndexedNotNull { slot, row ->
            if (!row.allowed || row.cap <= 0 || row.personalised && !tasteEnabled) return@mapIndexedNotNull null
            val allowed = row.items.indices.filter { row.items[it].allowed }
            val order = if (row.personalised) allowed.sortedByDescending { row.items[it].taste } else allowed
            val picked = buildList {
                for (index in order) {
                    val identity = row.items[index].identity
                    if (row.personalised && identity != 0 && !seen.add(identity)) continue
                    add(index)
                    if (size == row.cap) break
                }
            }
            if (picked.isEmpty()) null else Selection(slot, picked)
        }
        if (!trial || !tasteEnabled || result.isEmpty() || rows.size > 4096 || excluded.size > 4096 ||
            rows.sumOf { it.items.size.toLong() } > 4096L) return result
        val encoded = JSONArray(rows.mapIndexed { slot, row ->
            val items = JSONArray(row.items.mapIndexed { index, item ->
                JSONObject().put("slot", index).put("identity", item.identity)
                    .put("taste", item.taste).put("allowed", item.allowed)
            })
            JSONObject().put("slot", slot).put("personalised", row.personalised)
                .put("cap", row.cap).put("allowed", row.allowed).put("items", items)
        })
        val request = JSONObject().put("viewerEligible", viewerEligible).put("tasteEnabled", tasteEnabled)
            .put("excluded", JSONArray((excluded - 0).sorted())).put("rows", encoded)
        return query(request)?.takeIf { it == result } ?: result
    }
}
