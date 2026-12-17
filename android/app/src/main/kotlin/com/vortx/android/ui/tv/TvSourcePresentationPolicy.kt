package com.vortx.android.ui.tv

import com.vortx.android.sources.SourcePage
import com.vortx.android.sources.SourcePages
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.components.sourceAuthoredText

/** Render identities are distinct even when two installed add-ons share a display name. */
internal fun tvSourceGroupKey(group: StreamGroup, index: Int): String =
    group.base.ifBlank { "$index|${group.addon}" }

/** A single installation can have both an embedded batch and an add-on response. */
internal fun tvSourceGroupKeys(groups: List<StreamGroup>): List<String> {
    val seen = mutableMapOf<String, Int>()
    return groups.mapIndexed { index, group ->
        val key = tvSourceGroupKey(group, index)
        val occurrence = seen[key] ?: 0
        seen[key] = occurrence + 1
        if (occurrence == 0) key else "$key\u0000$occurrence"
    }
}

/** A manual D-pad move, newer tab click or removed add-on revokes an asynchronous focus request. */
internal data class TvSourceJumpLease(val groupKey: String?, val requestRevision: Int, val focusRevision: Long) {
    fun stillOwns(currentRequestRevision: Int, currentFocusRevision: Long, groupKeys: List<String>): Boolean =
        requestRevision == currentRequestRevision && focusRevision == currentFocusRevision &&
            (groupKey == null || groupKey in groupKeys)
}

internal sealed interface TvSourceItem {
    data class Header(val key: String, val addon: String, val count: Int, val collapsed: Boolean) : TvSourceItem
    data class Row(
        val source: StreamSource, val addon: String, val groupKey: String,
        val pinOrigin: com.vortx.android.sources.SourcePinOrigin? = null,
    ) : TvSourceItem
    data class More(val key: String, val page: SourcePage) : TvSourceItem {
        override fun toString() = "TvSourceMore($page)"
    }
}

/**
 * Keep the incoming user order and a global row budget. A jump may expose one additional small window in
 * its target section; reaching a late add-on therefore never requires building every preceding source.
 */
internal fun tvSourceWindow(
    groups: List<StreamGroup>,
    collapsed: Set<String>,
    renderLimit: Int,
    jumpGroupKey: String?,
    sort: (List<StreamSource>) -> List<StreamSource> = { it },
): List<TvSourceItem> = tvSourceWindow(groups, collapsed, SourcePages(renderLimit, TV_SOURCE_JUMP_WINDOW), jumpGroupKey, sort)

internal fun tvSourceWindow(
    groups: List<StreamGroup>,
    collapsed: Set<String>,
    renderLimit: SourcePages,
    jumpGroupKey: String?,
    sort: (List<StreamSource>) -> List<StreamSource> = { it },
): List<TvSourceItem> = buildList {
    val pages = renderLimit.cursor()
    val keys = tvSourceGroupKeys(groups)
    groups.forEachIndexed { index, group ->
        val key = keys[index]
        val folded = key in collapsed
        add(TvSourceItem.Header(key, group.addon, group.streams.size, folded))
        val page = pages.page(group, folded, if (key == jumpGroupKey) TV_SOURCE_JUMP_WINDOW else 0)
        if (!folded) {
            if (page.shown > 0) sort(group.streams).take(page.shown).forEach { add(TvSourceItem.Row(it, group.addon, key, group.pinOrigin)) }
            if (page.remaining > 0) add(TvSourceItem.More(key, page))
        }
    }
}

/**
 * The add-on's own release text a source row prints, or null for a compact row. Compact source rows
 * (Sources settings, Display) keep only the parsed quality, add-on, size and seeders line, as the phone row does.
 */
internal fun tvSourceReleaseText(source: StreamSource, compact: Boolean): String? =
    if (compact) null else sourceAuthoredText(source.title, source.description)

internal fun tvSourceSectionIndex(items: List<TvSourceItem>, groupKey: String): Int? =
    items.indexOfFirst { it is TvSourceItem.Header && it.key == groupKey }.takeIf { it >= 0 }

private const val TV_SOURCE_JUMP_WINDOW = 40
