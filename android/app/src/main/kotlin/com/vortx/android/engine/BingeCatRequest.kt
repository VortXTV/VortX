package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.home.HomeCatalogueSource
import com.vortx.android.home.HomeLayout
import com.vortx.android.model.MetaItem

/** Resolve one exact displayed row against a fresh enabled registry. Never pass a query to general search. */
internal fun bingeCatRequest(
    installed: List<VortxResourceAddon>, row: String, query: String?, checkActive: () -> Unit = {},
): Pair<VortxResourceRequest, List<VortxResourceAddon>>? {
    val term = query?.trim()
    if (term != null && (term.length !in 2..256 || term.any(Char::isISOControl))) return null
    var match: Pair<VortxResourceRequest, List<VortxResourceAddon>>? = null
    for (addon in installed) {
        checkActive()
        if (!HomeCatalogueSource.isBingeCat(addon.transportUrl)) continue
        val raw = addon.manifestJson ?: continue
        val manifest = HomeCatalogueSource.parse("""{"manifest":$raw}""", true, checkActive = checkActive)
        val rows = if (term == null) manifest.browse else manifest.search
        for (candidate in rows) {
            val key = CatalogLayoutKey.of(addon.transportUrl, candidate.type, candidate.id)
            if (HomeLayout.rowKey(key) != row) continue
            if (match != null || term != null && candidate.options != null && term !in candidate.options) return null
            val extra = term?.let { listOf("search" to it) }.orEmpty()
            match = VortxResourceRequest(VortxResourceRequest.Resource.CATALOG, candidate.type, candidate.id, extra) to listOf(addon)
        }
    }
    return match
}

internal class HomeCataloguePage(
    val items: List<MetaItem>,
    val current: () -> Boolean,
    val next: (suspend () -> Result<HomeCataloguePage>)?,
)
