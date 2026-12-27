package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.home.HomeLayout
import com.vortx.android.xperience.XperienceAddonBinding
import com.vortx.android.xperience.XperienceCollections
import com.vortx.android.xperience.XperienceImportNamespace
import java.util.UUID

/** A device-local copy of the saved folder arrangement. Never carries a request endpoint or a title list. */
internal data class XperienceHomeLayout(
    val folders: List<HomeLayout.Folder>, val pinned: Set<String>, val skipped: Int,
) {
    fun merge(previous: HomeLayout): HomeLayout? = previous.importFolders(folders, pinned)

    fun visible(hidden: Set<String>): XperienceHomeLayout {
        if (hidden.isEmpty()) return this
        val shown = folders.mapNotNull { folder ->
            val members = if (folder.id in hidden) emptyList() else folder.members.filterNot(hidden::contains)
            members.takeIf { it.isNotEmpty() }?.let { folder.copy(members = it) }
        }
        return XperienceHomeLayout(shown, pinned.intersect(shown.map { it.id }.toSet()),
            skipped + folders.sumOf { it.members.size } - shown.sumOf { it.members.size })
    }
}

/**
 * Only an original saved binding can identify a Home row. A genre request would have different contents
 * from that row, so filtered and unavailable sources stay in the existing live collection browser.
 */
internal fun xperienceHomeLayout(
    namespace: UUID,
    document: XperienceCollections.Document,
    bindings: Map<String, XperienceImportNamespace.Binding>,
    installed: XperienceInstalledCatalogSnapshot,
    checkActive: () -> Unit = {},
): XperienceHomeLayout {
    val seen = hashSetOf<String>()
    val folders = mutableListOf<HomeLayout.Folder>()
    val pinned = mutableSetOf<String>()
    var skipped = 0
    for (collection in document.collections.sortedByDescending { it.pinToTop }) {
        for (folder in collection.folders) {
            checkActive()
            val title = folder.title.trim()
            if (!HomeLayout.validName(title)) { skipped += folder.sources.size; continue }
            val members = mutableListOf<String>()
            for (source in folder.sources) {
                checkActive()
                val binding = bindings[XperienceAddonBinding.key(source)]
                if (binding == null || !source.isAddon || source.genre != null) { skipped++; continue }
                val resolved = installed.resolve(source, XperienceAddonBinding.Mapping(binding.manifestID, binding.transportFingerprint))
                if (resolved !is XperienceAddonBinding.Resolution.Resolved) { skipped++; continue }
                val addon = installed.pairedAddon(resolved.candidate)
                val key = CatalogLayoutKey.of(addon.transportUrl, checkNotNull(source.type), checkNotNull(source.catalogId))
                val row = HomeLayout.rowKey(key)
                if (seen.add(row)) members += row else skipped++
            }
            if (members.isEmpty()) continue
            val id = HomeLayout.folderKey("xperience:$namespace:${collection.id.length}:${collection.id}:${folder.id}")
            folders += HomeLayout.Folder(id, title, members)
            if (collection.pinToTop) pinned += id
        }
    }
    return XperienceHomeLayout(folders, pinned, skipped)
}
