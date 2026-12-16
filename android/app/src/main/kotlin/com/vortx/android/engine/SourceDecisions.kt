package com.vortx.android.engine

import com.vortx.android.config.RemoteConfig
import org.json.JSONArray
import org.json.JSONObject

/** Queries may veto work. The host keeps all credentials, leases and source identities. */
internal object SourceDecisions {
    private fun enabled(key: String) = RemoteConfig.isFeatureOn(key, true)
    val orderingEnabled get() = enabled("sourceOrderPolicy")
    val creationEnabled get() = enabled("ownedResolution")
    val repairEnabled get() = enabled("playbackRepair")
    val warmingEnabled get() = enabled("directMediaWarm")
    val settlementEnabled get() = enabled("sourceSettlement")

    // Retain only a capability per shape. The viewer and every real decision are checked anew.
    private object Support {
        private fun matches(action: String, input: JSONObject, result: String): Boolean =
            SourcePolicy.resolve(action, input)?.raw("result")?.contentEquals(OHJson.literal(result)) == true

        val order by lazy { matches("order", JSONObject().put("scores", JSONArray(listOf(1, 2, 2, 4)))
            .put("groupLengths", JSONArray(listOf(3, 1))), "[1,2,0,3]") }
        val warm by lazy { matches("warm", JSONObject().put("positionMs", 1).put("durationMs", 360_002)
            .put("attempt", 1).put("expired", false).put("sameEpisode", false).put("live", false).put("current", true), "false") }
        val create by lazy { matches("create", JSONObject().put("current", true).put("explicit", true)
            .put("pending", true).put("owned", false), "false") }
        val renew by lazy { matches("renew", JSONObject().put("current", true).put("transferId", 1)
            .put("fileId", 0).put("sameSource", true)
            .put("handle", JSONObject().put("service", "torBox").put("transfer", true).put("file", false)), "false") }
        val settlement by lazy { matches("settle", JSONObject().put("current", true)
            .put("pending", true).put("deadline", false), "\"wait\"") }
    }

    private inline fun permits(key: String, action: String, supported: () -> Boolean, input: () -> JSONObject): Boolean {
        if (!enabled(key) || !supported() || !enabled(key)) return true
        val reply = SourcePolicy.resolve(action, input()) ?: return true
        val result = reply.raw("result")
        if (result.contentEquals(OHJson.literal("false"))) return false
        return !enabled(key) || result.contentEquals(OHJson.literal("true"))
    }

    fun warm(positionMs: Long, durationMs: Long, retry: Boolean, current: Boolean,
             sameEpisode: Boolean, live: Boolean): Boolean {
        if (!current || sameEpisode || live || positionMs <= 0 || positionMs >= durationMs ||
            durationMs - positionMs > 360_000) return false
        return permits("directMediaWarm", "warm", { Support.warm }) {
            JSONObject().put("positionMs", positionMs).put("durationMs", durationMs)
                .put("attempt", if (retry) 2 else 1).put("expired", retry)
                .put("sameEpisode", sameEpisode).put("live", live).put("current", current)
        }
    }

    fun create(current: Boolean, explicit: Boolean, pending: Boolean, owned: Boolean): Boolean {
        if (!current || !explicit || pending || owned) return false
        return permits("ownedResolution", "create", { Support.create }) {
            JSONObject().put("current", current).put("explicit", explicit).put("pending", pending).put("owned", owned)
        }
    }

    fun renew(current: Boolean, transfer: Int?, file: Int?, sameSource: Boolean): Boolean {
        if (!current || !sameSource) return false
        if (!repairEnabled) return true
        if (transfer == null || transfer <= 0 || file == null || file < 0) return false
        // Local ordinals for the single admitted pair. Do not send account identifiers.
        return permits("playbackRepair", "renew", { Support.renew }) {
            JSONObject().put("current", current).put("transferId", 1).put("fileId", 0).put("sameSource", sameSource)
                .put("handle", JSONObject().put("service", "torBox").put("transfer", true).put("file", true))
        }
    }

    /** Called only for an otherwise eligible publication, outside the session lock. */
    fun allowSelection(selectionReady: Boolean, timedOut: Boolean, current: () -> Boolean): Boolean {
        if (!selectionReady) return false
        if (!settlementEnabled) return true
        val answer = settlement(current(), pending = timedOut, deadline = timedOut)
        return answer != "wait" && current()
    }

    fun settlement(current: Boolean, pending: Boolean, deadline: Boolean): String? {
        if (!current) return "wait"
        if (!settlementEnabled) return null
        if (pending && !deadline) return "wait"
        if (!Support.settlement || !settlementEnabled) return null
        val reply = SourcePolicy.resolve("settle", JSONObject().put("current", current)
            .put("pending", pending).put("deadline", deadline)) ?: return null
        val answer = runCatching { reply.text("result") }.getOrNull() ?: return null
        if (answer == "wait") return "wait"
        if (!settlementEnabled) return null
        return answer.takeIf { it == "complete" && !pending || it == "deadline" && deadline && pending }
    }

    /** Provider-confirmed files only. This comparison never changes publication or playback. */
    fun observe(rows: List<Pair<String, Int>>, pending: Boolean, deadline: Boolean): String? {
        if (!settlementEnabled || rows.size !in 1..4096) return null
        val keys = HashMap<String, Int>()
        val facts = JSONArray()
        for ((key, height) in rows) {
            if (key.isEmpty() || height !in 0..4320) return null
            val ordinal = keys.getOrPut(key) { keys.size + 1 }
            facts.put(JSONObject().put("file", ordinal).put("height", height).put("cached", true))
        }
        val expected = if (!pending) "complete" else if (deadline) "deadline" else "wait"
        if (!Support.settlement || !settlementEnabled) return null
        val reply = SourcePolicy.resolve("settle", JSONObject().put("current", true)
            .put("pending", pending).put("deadline", deadline)
            .put("floor", 1080).put("minimum", 3).put("facts", facts)) ?: return null
        return runCatching {
            val result = reply.obj("result")
            require(result.keys == setOf("settlement", "raw", "observation") && result.text("settlement") == expected)
            val raw = result.raw("raw").decodeToString()
            require(raw == "true" || raw == "false")
            val observed = result.text("observation")
            require(observed == (if (deadline) "deadline" else "waiting") ||
                (!deadline && !pending && observed == "sufficient"))
            "cache readiness raw=$raw distinct=$observed"
        }.getOrNull()?.takeIf { settlementEnabled }
    }

    /** A strict stable sequence of exactly the requested length is a permutation of that group. */
    fun order(scores: List<Int>, groupLengths: List<Int>): List<Int>? {
        if (!orderingEnabled || scores.size !in 2..4096 || groupLengths.any { it !in 0..scores.size }) return null
        val lengths = groupLengths.filter { it > 0 }
        if (lengths.sum() != scores.size || lengths.none { it > 1 }) return null
        if (!Support.order || !orderingEnabled) return null
        val result = SourcePolicy.order(scores, lengths) ?: return null
        // Exact JSON was checked at the envelope. Accept only flat unsigned integer
        // tokens here without allocating a second list of byte slices and strings.
        if (result.firstOrNull()?.toInt() != '['.code || result.lastOrNull()?.toInt() != ']'.code) return null
        val order = ArrayList<Int>(scores.size)
        var value = -1
        for (i in 1 until result.size) {
            when (val byte = result[i].toInt()) {
                in 48..57 -> {
                    value = maxOf(0, value) * 10 + byte - 48
                    if (value >= scores.size) return null
                }
                ','.code, ']'.code -> {
                    if (value < 0 || order.size >= scores.size) return null
                    order.add(value)
                    value = -1
                }
                9, 10, 13, 32 -> continue
                else -> return null
            }
        }
        if (order.size != scores.size) return null
        var start = 0
        for (length in lengths) {
            var previous = -1
            for (position in start until start + length) {
                val index = order[position]
                if (index !in start until start + length) return null
                if (previous >= 0 && (scores[previous] < scores[index] ||
                        scores[previous] == scores[index] && previous >= index)) return null
                previous = index
            }
            start += length
        }
        return order.takeIf { orderingEnabled }
    }
}
