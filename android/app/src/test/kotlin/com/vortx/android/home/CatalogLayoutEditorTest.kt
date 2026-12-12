package com.vortx.android.home

import com.vortx.android.model.InstalledAddon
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

    @Test fun `a broken manifest lists nothing for that add-on and never throws`() {
        val broken = InstalledAddon("https://broken.example.test/manifest.json", "Broken", rawDescriptorJson = "not json")
        assertTrue(CatalogLayoutEditor.entries(listOf(broken), CatalogLayout()).isEmpty())
    }

    @Test fun `hide can be undone and shows the catalog again`() {
        val store = CatalogLayoutStore(com.vortx.android.profile.LayoutMemoryPreferences(), capture = {})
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
        val store = CatalogLayoutStore(com.vortx.android.profile.LayoutMemoryPreferences(), capture = {})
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
        assertNull("nothing to reset", CatalogLayoutEditor.resetOrder(CatalogLayoutStore(com.vortx.android.profile.LayoutMemoryPreferences(), capture = {})))
    }

    @Test fun `a move keeps the moved catalog and the unseen keys`() {
        val store = CatalogLayoutStore(com.vortx.android.profile.LayoutMemoryPreferences(), capture = {})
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
        assertTrue(holder.contains("CatalogLayoutEditor.entries("))
        assertTrue(holder.contains("catalogRepository"))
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
        }
        assertTrue(phone.contains("SnackbarHost"))
        assertTrue(tv.contains("contentDescription"))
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
