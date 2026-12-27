package com.vortx.android.home

import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.engine.VortxNativeRead
import com.vortx.android.model.InstalledAddon
import com.vortx.android.profile.LayoutMemoryPreferences
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The Customize Home catalog list on phone and TV: what it lists, in which order, and what an edit saves. */
class CatalogLayoutEditorTest {
    private val cinemeta = addon("https://v3-cinemeta.strem.io/manifest.json", "Cinemeta",
        catalog("movie", "top", "Popular"), catalog("series", "top", "Popular"),
        catalog("movie", "search", "Search", required = "search"))
    private val configured = addon("https://addon.example.test/providers=one,two|sort=size/manifest.json", "Extras",
        catalog("movie", "top", "Popular"), catalog("anime", "winter", "Winter Anime"))
    private val off = addon("https://off.example.test/manifest.json", "Turned off", catalog("movie", "new", "New"), disabled = true)

    private val cinemetaMovies = "https://v3-cinemeta.strem.io/manifest.json|movie|top"
    private val cinemetaSeries = "https://v3-cinemeta.strem.io/manifest.json|series|top"
    private val extrasMovies = "https://addon.example.test/providers=one,two|sort=size/manifest.json|movie|top"
    private val extrasAnime = "https://addon.example.test/providers=one,two|sort=size/manifest.json|anime|winter"

    @Test fun `lists every Home catalog of the enabled add-ons in add-on order`() {
        val entries = CatalogLayoutEditor.entries(listOf(cinemeta, configured, off), CatalogLayout())
        assertEquals(listOf(cinemetaMovies, cinemetaSeries, extrasMovies, extrasAnime), entries.map { it.key })
        assertEquals(listOf("Popular", "Popular", "Popular", "Winter Anime"), entries.map { it.name })
        assertEquals(listOf("movie", "series", "movie", "anime"), entries.map { it.type })
        assertEquals(listOf("Cinemeta", "Cinemeta", "Extras", "Extras"), entries.map { it.addonName })
    }

    @Test fun mixedBingeCatInventoryRetainsSeparateInstallsAndSkipsDisabledOrRequiredRows() {
        fun configured(base: String) = addon("https://bingecat.com/stremio/$base/manifest.json", "BingeCat",
            catalog("movie", "legacy-search", "Legacy search").put("extraRequired", JSONArray().put("search")),
            catalog("movie", "search", "Query", "search"), catalog("series", "normal", "New"))
        val source = configured("one")
        val result = CatalogLayoutEditor.inventory(listOf(source, configured("two"), configured("off").copy(isDisabled = true)))
        assertEquals(4, result.bingeCatSearch)
        assertTrue(result.bingeCatInstalled)
        assertEquals(listOf(1, 2), result.entries.map { it.installation })
        assertEquals(2, result.entries.map { it.localId }.distinct().size)
        assertTrue(result.entries.all { it.bingeCat && it.name == "New" && "bingecat.com" !in it.toString() })
        val disabled = CatalogLayoutEditor.inventory(listOf(source.copy(isDisabled = true)))
        assertFalse(disabled.bingeCatInstalled)
        assertTrue(disabled.entries.isEmpty())
    }

    @Test fun catalogueAndAddonNamesDoNotDisplayConfigurationLinks() {
        val unsafe = "https://bingecat.com/stremio/nope/manifest.json"
        val source = addon(unsafe, unsafe, catalog("movie", "top", unsafe),
            catalog("series", "token=hidden", "token=hidden"), catalog(unsafe, "unsafe", "Unsafe"))
        val rows = CatalogLayoutEditor.inventory(listOf(source)).entries
        assertTrue(rows.none { listOf(it.type, it.name, it.addonName).any { label -> "bingecat.com" in label || "hidden" in label } })
        assertEquals("top", rows.first().name)
    }

    @Test fun `titles read like Home rows on Apple`() {
        val labels = mapOf("movie" to "Movies", "series" to "Shows")
        fun title(name: String, type: String) = CatalogLayoutEditor.title(name, type, labels[type])
        assertEquals("Popular Movies", title("Popular", "movie"))
        assertEquals("Popular Shows", title("Popular", "series"))
        assertEquals("Top Movies", title("Top Movies", "movie"))
        assertEquals("Winter Anime", title("Winter Anime", "anime"))
        assertEquals("New movie picks", title("New movie picks", "movie"))
    }

    @Test fun `saved order leads, hidden catalogs stay listed so they can be shown again`() {
        val layout = CatalogLayout(hidden = setOf(cinemetaSeries), order = listOf(extrasAnime, cinemetaSeries))
        val entries = CatalogLayoutEditor.entries(listOf(cinemeta, configured), layout)
        assertEquals(listOf(extrasAnime, cinemetaSeries, cinemetaMovies, extrasMovies), entries.map { it.key })
        assertEquals(listOf(false, true, false, false), entries.map { it.hidden })
    }

    @Test fun `a move saves the whole visible order`() {
        val keys = CatalogLayoutEditor.entries(listOf(cinemeta, configured), CatalogLayout()).map { it.key }
        assertEquals(listOf(cinemetaSeries, cinemetaMovies, extrasMovies, extrasAnime), CatalogLayoutPolicy.moving(keys, 1, 0))
        assertNull(CatalogLayoutPolicy.moving(keys, 0, -1))
        assertNull(CatalogLayoutPolicy.moving(keys, 3, 4))
    }

    @Test fun `group by add-on matches whole add-on URLs`() {
        val shuffled = listOf(extrasAnime, cinemetaSeries, extrasMovies, cinemetaMovies)
        assertEquals(listOf(cinemetaSeries, cinemetaMovies, extrasAnime, extrasMovies),
            CatalogLayoutPolicy.groupedByAddon(shuffled, listOf(cinemeta, configured).map { it.transportUrl }))
    }

    @Test fun `a profile with its own add-on ranking lists and groups catalogs in the order its Home uses`() {
        // A profile that shares the main profile's add-ons and reorders them keeps only its own ranking; the
        // account order stays Cinemeta, Extras, Turned off. Home follows the ranking, so the editor must too.
        val read = sharedProfileRead(ranking = listOf(configured.transportUrl, cinemeta.transportUrl),
            disabled = listOf(off.transportUrl))
        val repository = NativeCatalogRepository(sessionProvider = { error("rows come from the supplied read") })
        val rows = repository.homeCatalogAddonRows(read, listOf(cinemeta, configured, off).map { JSONObject(it.rawDescriptorJson) })
        assertEquals(listOf(configured, cinemeta, off).map { it.transportUrl }, rows.map { it.transportUrl })
        assertEquals(listOf(false, false, true), rows.map { it.isDisabled })

        // Before any order is saved, the list reads exactly like this profile's Home.
        val entries = CatalogLayoutEditor.entries(rows, CatalogLayout())
        assertEquals(listOf(extrasMovies, extrasAnime, cinemetaMovies, cinemetaSeries), entries.map { it.key })

        // Grouping follows the same ranking, so it never syncs the account order over this profile's own.
        val store = CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {})
        CatalogLayoutEditor.groupByAddon(store, listOf(cinemetaSeries, extrasAnime, cinemetaMovies, extrasMovies),
            rows.map { it.transportUrl })
        assertEquals(listOf(extrasAnime, extrasMovies, cinemetaSeries, cinemetaMovies), store.state.value.order)
    }

    @Test fun `with no ranking of its own the list follows the account order`() {
        val read = sharedProfileRead(ranking = null, disabled = emptyList())
        val repository = NativeCatalogRepository(sessionProvider = { error("rows come from the supplied read") })
        val rows = repository.homeCatalogAddonRows(read, listOf(cinemeta, configured).map { JSONObject(it.rawDescriptorJson) })
        assertEquals(listOf(cinemeta, configured).map { it.transportUrl }, rows.map { it.transportUrl })
    }

    @Test fun `the Undo for a hidden catalog sits on that catalog's own row`() {
        val entry = CatalogLayoutEditor.entries(listOf(cinemeta), CatalogLayout()).first()
        assertEquals(cinemetaMovies, CatalogLayoutEditor.undoRowKey(CatalogLayoutEditor.Change.Hid(entry)))
        assertNull("a reorder is undone from the header", CatalogLayoutEditor.undoRowKey(
            CatalogLayoutEditor.Change.Reordered(emptyList(), grouped = true)))
        assertNull(CatalogLayoutEditor.undoRowKey(null))
    }

    @Test fun `a broken manifest lists nothing for that add-on and never throws`() {
        val broken = InstalledAddon("https://broken.example.test/manifest.json", "Broken", rawDescriptorJson = "not json")
        assertTrue(CatalogLayoutEditor.entries(listOf(broken), CatalogLayout()).isEmpty())
    }

    @Test fun `hide can be undone and shows the catalog again`() {
        val store = CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {})
        val entry = CatalogLayoutEditor.entries(listOf(cinemeta), store.state.value).first()
        val change = CatalogLayoutEditor.toggle(store, entry)
        assertEquals(setOf(cinemetaMovies), store.state.value.hidden)
        CatalogLayoutEditor.undo(store, change)
        assertEquals(emptySet<String>(), store.state.value.hidden)
        // Showing a hidden catalog again needs no undo.
        store.setHidden(cinemetaMovies, hidden = true)
        val shown = CatalogLayoutEditor.entries(listOf(cinemeta), store.state.value).first()
        assertNull(CatalogLayoutEditor.toggle(store, shown))
        assertEquals(emptySet<String>(), store.state.value.hidden)
    }

    @Test fun `reset and group can be undone and keep catalogs this device cannot see`() {
        val store = CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {})
        val saved = listOf(extrasAnime, cinemetaSeries, "https://elsewhere.example.test/manifest.json|movie|x")
        store.setOrder(saved)
        val reset = CatalogLayoutEditor.resetOrder(store)
        assertEquals(emptyList<String>(), store.state.value.order)
        CatalogLayoutEditor.undo(store, reset)
        assertEquals(saved, store.state.value.order)

        val keys = CatalogLayoutEditor.entries(listOf(cinemeta, configured), store.state.value).map { it.key }
        val grouped = CatalogLayoutEditor.groupByAddon(store, keys, listOf(cinemeta, configured).map { it.transportUrl })
        assertEquals(listOf(cinemetaSeries, cinemetaMovies, extrasAnime, extrasMovies, saved.last()), store.state.value.order)
        CatalogLayoutEditor.undo(store, grouped)
        assertEquals(saved, store.state.value.order)
        assertNull("nothing to reset", CatalogLayoutEditor.resetOrder(CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {})))
    }

    @Test fun `a move keeps the moved catalog and the unseen keys`() {
        val store = CatalogLayoutStore(LayoutMemoryPreferences(), LayoutMemoryPreferences(), capture = {})
        store.setOrder(listOf("https://elsewhere.example.test/manifest.json|movie|x"))
        val keys = CatalogLayoutEditor.entries(listOf(cinemeta), store.state.value).map { it.key }
        CatalogLayoutEditor.move(store, keys, index = 1, delta = -1)
        assertEquals(listOf(cinemetaSeries, cinemetaMovies, "https://elsewhere.example.test/manifest.json|movie|x"),
            store.state.value.order)
        CatalogLayoutEditor.move(store, keys, index = 0, delta = -1)
        assertEquals(cinemetaSeries, store.state.value.order.first())
    }

    @Test fun `phone and TV editors share one editor state, readable labels and undo after hide`() {
        val holder = source("ui/components/CatalogLayoutEditorState.kt")
        assertTrue(holder.contains("CatalogLayoutStore.shared("))
        assertTrue(holder.contains("CatalogLayoutEditor.arranged("))
        assertTrue(holder.contains("catalogRepository"))
        assertTrue("the editor lists catalogs in the order Home uses", holder.contains("repository.homeCatalogAddons()"))
        assertFalse(holder.contains("repository.installedAddons()"))
        assertTrue("Try again reloads", holder.contains("LaunchedEffect(state, state.loadRequest) { state.load() }"))
        val phone = source("ui/screens/CustomizeHomeScreen.kt")
        val tv = source("ui/tv/TvCustomizeHomeScreen.kt")
        for (screen in listOf(phone, tv)) {
            assertTrue(screen.contains("rememberCatalogLayoutEditorState("))
            assertTrue(screen.contains("R.string.catalog_layout_undo"))
            assertTrue(screen.contains("R.string.catalog_layout_move_up"))
            assertTrue(screen.contains("R.string.catalog_layout_move_down"))
            assertTrue(screen.contains("R.string.catalog_layout_group"))
            assertTrue(screen.contains("R.string.catalog_layout_reset"))
            assertTrue(screen.contains("R.string.catalog_layout_hide_description"))
            assertFalse("new copy lives in strings_catalog_layout.xml", screen.contains("\"Undo\""))
            assertTrue("a failed load offers Try again", screen.contains("R.string.catalog_layout_retry"))
            assertTrue(screen.contains("editor::retry"))
            assertTrue("a signed-out viewer is asked to sign in", screen.contains("R.string.catalog_layout_sign_in"))
            assertTrue(screen.contains("CatalogLayoutEditorState.LoadProblem.SIGN_IN"))
        }
        assertTrue(phone.contains("SnackbarHost"))
        assertTrue(tv.contains("contentDescription"))
        // On TV the Undo for a hidden catalog is on that row, one press from the toggle, and the header only
        // offers the Undo for its own group and reset actions.
        assertTrue(tv.contains("CatalogLayoutEditor.undoRowKey(editor.lastChange) == entry.key"))
        assertTrue(tv.contains("editor.lastChange as? CatalogLayoutEditor.Change.Reordered"))
        assertFalse(tv.contains("editor.lastChange?.let"))
        val strings = File(repositoryAndroidApp(), "src/main/res/values/strings_catalog_layout.xml").readText()
        assertFalse("no em or en dashes in copy", strings.contains('\u2014') || strings.contains('\u2013'))
        assertTrue(strings.contains("name=\"catalog_layout_note_title\""))
    }

    @Test fun `phone and TV Home show the one-time note and let it be dismissed`() {
        for ((screenPath, notePath) in listOf("ui/screens/HomeScreen.kt" to "ui/components/CatalogLayoutNote.kt",
                "ui/tv/TvHomeScreen.kt" to "ui/tv/TvCatalogLayoutNote.kt")) {
            val screen = source(screenPath)
            assertTrue(screenPath, screen.contains("catalogLayoutNote.collectAsStateWithLifecycle()"))
            assertTrue(screenPath, screen.contains("dismissCatalogLayoutNote"))
            val note = source(notePath)
            assertTrue(notePath, note.contains("R.string.catalog_layout_note_title"))
            assertTrue(notePath, note.contains("R.string.catalog_layout_note_dismiss"))
        }
        // Phone: a note that arrives after Home is drawn lands above the row on top, so Home scrolls it into
        // view for a viewer still at the top.
        val phone = source("ui/screens/HomeScreen.kt")
        assertTrue(phone.contains("state = homeListState"))
        assertTrue(phone.contains("CatalogLayoutNoteTiming.revealOnPhone(homeListState.firstVisibleItemIndex)"))
        assertTrue(phone.contains("homeListState.animateScrollToItem(0)"))
        // TV: the dialog takes focus, so it opens only as Home first shows rows on a visit, never mid-browse.
        val tv = source("ui/tv/TvHomeScreen.kt")
        assertTrue(tv.contains("CatalogLayoutNoteTiming.tvArrival(noteOnArrival, homeShown, catalogLayoutNote)"))
        assertTrue(tv.contains("if (noteOnArrival == true && catalogLayoutNote && interestsPicker == null) TvCatalogLayoutNote("))
    }

    private fun source(path: String) = File(repositoryAndroidApp(), "src/main/kotlin/com/vortx/android/$path").readText()

    private fun repositoryAndroidApp(): File {
        var directory = File(System.getProperty("user.dir") ?: ".").canonicalFile
        repeat(6) {
            if (File(directory, "src/main/res/values").isDirectory) return directory
            val nested = File(directory, "app")
            if (File(nested, "src/main/res/values").isDirectory) return nested
            val android = File(directory, "android/app")
            if (File(android, "src/main/res/values").isDirectory) return android
            directory.parentFile?.let { directory = it }
        }
        error("android/app was not found")
    }

    /** profile-b shares profile-a's add-ons and may keep a ranking of its own. */
    private fun sharedProfileRead(ranking: List<String>?, disabled: List<String>): VortxNativeRead {
        val main = JSONObject().put("addons", "own").put("settings", JSONObject().put("disabledAddons", JSONArray(disabled)))
        val shared = JSONObject().put("addons", "share_primary").put("settings", JSONObject().put("disabledAddons", JSONArray()))
        val host = JSONObject()
        if (ranking != null) host.put("profile-b", JSONObject().put("addonPreferences", JSONObject()
            .put("rankingOverride", JSONObject().put("addonOrder", JSONArray(ranking)))))
        val state = JSONObject()
            .put("roster", JSONObject().put("profiles", JSONObject().put("profile-a", main).put("profile-b", shared)))
            .put("hostProfilePreferences", host)
        return VortxNativeRead(VortxNativeOwner(VortxAccountScope("account-fixture", "profile-a"), "profile-b", 7), state)
    }

    private fun catalog(type: String, id: String, name: String, required: String? = null): JSONObject =
        JSONObject().put("type", type).put("id", id).put("name", name).apply {
            if (required != null) put("extra", JSONArray().put(JSONObject().put("name", required).put("isRequired", true)))
        }

    private fun addon(url: String, name: String, vararg catalogs: JSONObject, disabled: Boolean = false): InstalledAddon {
        val manifest = JSONObject().put("name", name).put("catalogs", JSONArray().apply { catalogs.forEach(::put) })
        return InstalledAddon(url, name, isDisabled = disabled,
            rawDescriptorJson = JSONObject().put("transportUrl", url).put("manifest", manifest).toString())
    }
}
