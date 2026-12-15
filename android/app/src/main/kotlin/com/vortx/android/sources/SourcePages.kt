package com.vortx.android.sources

import com.vortx.android.model.StreamGroup

/** The exact installation id can contain a private configuration URL. Never display or save it. */
internal data class SourcePageKey(val instance: String, val occurrence: Int) {
    override fun toString() = "SourcePageKey(redacted)"
}

internal data class SourcePage(val key: SourcePageKey, val shown: Int, val total: Int) {
    val remaining get() = total - shown
    val label get() = "Show more · $shown of $total shown · $remaining left"
}

/** Preserve the bounded initial paint. Only the tapped section gets a larger window. */
internal class SourcePages(
    private val initial: Int,
    private val step: Int,
    private val limits: Map<SourcePageKey, Int> = emptyMap(),
) {
    fun expand(page: SourcePage): SourcePages = SourcePages(initial, step,
        limits + (page.key to (page.shown + minOf(step, page.remaining))))

    fun cursor() = Cursor()

    inner class Cursor {
        private var budget = initial.coerceAtLeast(0)
        private val seen = mutableMapOf<String, Int>()

        fun page(group: StreamGroup, collapsed: Boolean, jump: Int = 0): SourcePage {
            val id = group.sourceInstanceId
            val ordinal = seen[id] ?: 0
            seen[id] = ordinal + 1
            val key = SourcePageKey(id, ordinal)
            val total = group.streams.size
            if (collapsed) return SourcePage(key, 0, total)
            val regular = minOf(total, budget)
            budget -= regular
            return SourcePage(key, minOf(total, maxOf(regular, jump, limits[key] ?: 0)), total)
        }
    }
}
