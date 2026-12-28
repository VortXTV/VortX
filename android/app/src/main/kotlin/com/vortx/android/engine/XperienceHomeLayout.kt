package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutKey
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeCatalogueSource
import com.vortx.android.xperience.XperienceAddonBinding
import com.vortx.android.xperience.XperienceCollections
import com.vortx.android.xperience.XperienceImportNamespace
import java.util.UUID

/** A device-local copy of the saved folder arrangement. Never carries a request endpoint or a title list. */
internal data class XperienceHomeLayout(
    val folders: List<HomeLayout.Folder>, val pinned: Set<String>, val skipped: Int,
    val genres: Map<String, String> = emptyMap(),
) {
    fun merge(previous: HomeLayout): HomeLayout? = previous.importFolders(folders, pinned, genres)

    fun visible(hidden: Set<String>): XperienceHomeLayout {
        if (hidden.isEmpty()) return this
        val shown = folders.mapNotNull { folder ->
            val members = if (folder.id in hidden) emptyList() else folder.members.filterNot(hidden::contains)
            members.takeIf { it.isNotEmpty() }?.let { folder.copy(members = it) }
        }
        val members = shown.flatMapTo(hashSetOf()) { it.members }
        return XperienceHomeLayout(shown, pinned.intersect(shown.map { it.id }.toSet()),
            skipped + folders.sumOf { it.members.size } - members.size, genres.filterKeys(members::contains))
    }
}

/** Only the original saved binding may identify a row and its exact optional Home genre. */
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
    val genres = mutableMapOf<String, String>()
    val manifests = mutableMapOf<String, HomeCatalogueSource.Manifest>()
    for (collection in document.collections.sortedByDescending { it.pinToTop }) {
        for (folder in collection.folders) {
            checkActive()
            val title = folder.title.trim()
            if (!HomeLayout.validName(title)) { skipped += folder.sources.size; continue }
            val members = mutableListOf<String>()
            for (source in folder.sources) {
                checkActive()
                val binding = bindings[XperienceAddonBinding.key(source)]
                if (binding == null || !source.isAddon) { skipped++; continue }
                val resolved = installed.resolve(source, XperienceAddonBinding.Mapping(binding.manifestID, binding.transportFingerprint))
                if (resolved !is XperienceAddonBinding.Resolution.Resolved) { skipped++; continue }
                val addon = installed.pairedAddon(resolved.candidate)
                val key = CatalogLayoutKey.of(addon.transportUrl, checkNotNull(source.type), checkNotNull(source.catalogId))
                val row = HomeLayout.rowKey(key)
                if (row in seen) { skipped++; continue }
                val genre = source.genre
                if (genre != null) {
                    val manifest = manifests.getOrPut(addon.id) {
                        HomeCatalogueSource.parse("""{"manifest":${addon.manifestJson}}""", checkActive = checkActive)
                    }
                    val catalog = manifest.browse.singleOrNull { it.id == source.catalogId && it.type == source.type }
                    if (!HomeCatalogueSource.genreTransport(addon.transportUrl) || manifest.manifestId != binding.manifestID ||
                        catalog == null || genre !in catalog.genres) {
                        skipped++; continue
                    }
                    genres[row] = HomeLayout.genreKey(row, binding.manifestID, genre)
                }
                seen += row
                members += row
            }
            if (members.isEmpty()) continue
            val id = HomeLayout.folderKey("xperience:$namespace:${collection.id.length}:${collection.id}:${folder.id}")
            folders += HomeLayout.Folder(id, title, members)
            if (collection.pinToTop) pinned += id
        }
    }
    return XperienceHomeLayout(folders, pinned, skipped, genres)
}
