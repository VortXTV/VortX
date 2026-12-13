package com.vortx.android.home

import com.vortx.android.model.InstalledAddon
import org.json.JSONArray
import org.json.JSONObject

/**
 * The catalog list behind Customize Home on phone and TV. It lists the Home catalogs of this profile's
 * enabled add-ons (the same keys the Home board uses), with the saved order first and hidden catalogs
 * kept in place so they can be shown again, exactly like Apple's catalog manager.
 */
object CatalogLayoutEditor {
    data class Entry(val key: String, val name: String, val type: String, val addonName: String, val hidden: Boolean)

    fun entries(addons: List<InstalledAddon>, layout: CatalogLayout): List<Entry> = arranged(catalogs(addons), layout)

    /**
     * Every Home catalog of the enabled [addons], in their order, each listed once. This reads every manifest,
     * so the editor does it once per load and keeps the result.
     */
    fun catalogs(addons: List<InstalledAddon>): List<Entry> {
        val seen = HashSet<String>()
        return addons.filterNot { it.isDisabled }.flatMap { addon -> homeCatalogs(addon).filter { seen.add(it.key) } }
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

    /** Catalogs that can be a Home row: well formed, and needing no search text or other required input. */
    private fun homeCatalogs(addon: InstalledAddon): List<Entry> {
        val manifest = runCatching { JSONObject(addon.rawDescriptorJson).optJSONObject("manifest") }.getOrNull()
            ?: return emptyList()
        val catalogs = manifest.optJSONArray("catalogs") ?: return emptyList()
        val addonName = manifest.optString("name").ifBlank { addon.name }
        return (0 until catalogs.length()).mapNotNull { index ->
            val catalog = catalogs.optJSONObject(index) ?: return@mapNotNull null
            val type = catalog.optString("type")
            val id = catalog.optString("id")
            if (type.isBlank() || id.isBlank() || needsInput(catalog)) return@mapNotNull null
            Entry(CatalogLayoutKey.of(addon.transportUrl, type, id), catalog.optString("name").ifBlank { id }, type, addonName,
                hidden = false)
        }
    }

    private fun needsInput(catalog: JSONObject): Boolean {
        val extras: JSONArray = catalog.optJSONArray("extra") ?: return false
        return (0 until extras.length()).any { extras.optJSONObject(it)?.optBoolean("isRequired") == true }
    }
}
