package com.vortx.android.home

import com.vortx.android.model.InstalledAddon

/**
 * The catalog list behind Customize Home on phone and TV. It lists the Home catalogs of this profile's
 * enabled add-ons (the same keys the Home board uses), with the saved order first and hidden catalogs
 * kept in place so they can be shown again, exactly like Apple's catalog manager.
 */
object CatalogLayoutEditor {
    data class Entry(
        val key: String, val name: String, val type: String, val addonName: String, val hidden: Boolean,
        val bingeCat: Boolean = false, val installation: Int? = null,
        val genres: Map<String, String> = emptyMap(),
    ) {
        val localId = HomeLayout.rowKey(key)
        override fun toString() = "Catalogue($localId)"
    }
    internal data class Inventory(
        val entries: List<Entry>, val bingeCatInstalled: Boolean, val bingeCatSearch: Int, val queries: List<Entry>,
    )

    fun entries(addons: List<InstalledAddon>, layout: CatalogLayout): List<Entry> = arranged(catalogs(addons), layout)

    /**
     * Every Home catalog of the enabled [addons], in their order, each listed once. This reads every manifest,
     * so the editor does it once per load and keeps the result.
     */
    fun catalogs(addons: List<InstalledAddon>): List<Entry> = inventory(addons).entries

    internal fun inventory(addons: List<InstalledAddon>, checkActive: () -> Unit = {}): Inventory {
        val seen = HashSet<String>()
        val entries = mutableListOf<Entry>()
        val queries = mutableListOf<Entry>()
        var installed = false
        var search = 0
        val enabled = addons.filterNot { it.isDisabled }
        val sameNames = enabled.groupingBy { it.name }.eachCount()
        val transports = enabled.groupingBy { it.transportUrl }.eachCount()
        for ((index, addon) in enabled.withIndex()) {
            checkActive()
            val bingeCat = HomeCatalogueSource.isBingeCat(addon.transportUrl)
            if (bingeCat) installed = true
            val manifest = HomeCatalogueSource.parse(addon.rawDescriptorJson, bingeCat, addon.transportUrl, checkActive)
            if (bingeCat) search += manifest.searchOnly
            val addonName = manifest.name?.takeIf(HomeLayout::validLabel) ?: addon.name.takeIf(HomeLayout::validLabel).orEmpty()
            val installation = (index + 1).takeIf { (sameNames[addon.name] ?: 0) > 1 }
            if (bingeCat) manifest.search.forEach { catalog ->
                val key = CatalogLayoutKey.of(addon.transportUrl, catalog.type, catalog.id)
                queries += Entry(key, catalog.title, catalog.type, addonName, false, true, installation)
            }
            val filterable = transports[addon.transportUrl] == 1 && manifest.browse.any { it.genres.isNotEmpty() } &&
                HomeCatalogueSource.genreTransport(addon.transportUrl)
            for (catalog in manifest.browse) {
                val key = CatalogLayoutKey.of(addon.transportUrl, catalog.type, catalog.id)
                if (seen.add(key)) {
                    val genres = if (filterable)
                        manifest.genreOptions(HomeLayout.rowKey(key), catalog) else emptyMap()
                    entries += Entry(key, catalog.title, catalog.type, addonName, false, bingeCat, installation, genres)
                }
            }
        }
        return Inventory(entries, installed, search, queries.distinctBy { it.localId })
    }

    /** [catalogs] under [layout]: the saved order first, and hidden catalogs kept in place and marked. */
    fun arranged(catalogs: List<Entry>, layout: CatalogLayout): List<Entry> =
        CatalogLayoutPolicy.arrange(catalogs, hidden = emptySet(), order = layout.order) { it.key }
            .map { it.copy(hidden = it.key in layout.hidden) }

    /** An edit the viewer can take back from the Undo prompt. */
    sealed interface Change {
        data class Hid(val entry: Entry) : Change
        data class Reordered(val previous: List<String>, val grouped: Boolean) : Change
    }

    /** The catalog whose own row offers the Undo for [change]: the one just hidden. A reorder is undone from the header. */
    fun undoRowKey(change: Change?): String? = (change as? Change.Hid)?.entry?.key

    /** Hide a shown catalog (undoable) or show a hidden one again (nothing to undo). */
    fun toggle(store: CatalogLayoutStore, entry: Entry): Change? {
        store.setHidden(entry.key, hidden = !entry.hidden)
        return if (entry.hidden) null else Change.Hid(entry)
    }

    /** Move the catalog at [index] by [delta] places in the editor's list and save that order. */
    fun move(store: CatalogLayoutStore, keys: List<String>, index: Int, delta: Int) {
        CatalogLayoutPolicy.moving(keys, index, index + delta)?.let(store::saveVisibleOrder)
    }

    fun groupByAddon(store: CatalogLayoutStore, keys: List<String>, bases: List<String>): Change {
        val previous = store.state.value.order
        store.saveVisibleOrder(CatalogLayoutPolicy.groupedByAddon(keys, bases))
        return Change.Reordered(previous, grouped = true)
    }

    /** Home follows the add-on order again; null when there was no saved order to clear. */
    fun resetOrder(store: CatalogLayoutStore): Change? {
        val previous = store.state.value.order
        if (previous.isEmpty()) return null
        store.resetOrder()
        return Change.Reordered(previous, grouped = false)
    }

    fun undo(store: CatalogLayoutStore, change: Change?) {
        when (change) {
            is Change.Hid -> store.setHidden(change.entry.key, hidden = false)
            is Change.Reordered -> store.setOrder(change.previous)
            null -> Unit
        }
    }

    /**
     * A catalog's Home title: its name followed by the type label, unless the name already says it
     * ("Popular" becomes "Popular Movies", "Top Movies" stays), the rule Apple's Home board uses. Types with
     * no label keep the bare name.
     */
    fun title(name: String, type: String, typeLabel: String?): String {
        if (typeLabel.isNullOrBlank()) return name
        val lower = name.lowercase()
        return if (lower.contains(type.lowercase()) || lower.contains(typeLabel.lowercase())) name else "$name $typeLabel"
    }

}
