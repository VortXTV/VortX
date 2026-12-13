package com.vortx.android.home

import com.vortx.android.imports.MdbListUserLists
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.profile.ProfileStore
import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ImportedCatalogsTest {
    @Test
    fun `public Apple-shaped list decodes into normal playable items`() {
        val raw = """[{"id":"imported:trakt:me:marvel","title":"Marvel","provider":"trakt","sourceURL":"https://trakt.tv/users/me/lists/marvel","requiresConnection":false,"items":[{"id":"tt0371746","type":"movie","name":"Iron Man","poster":"https://img.example/iron.jpg"}]}]"""

        val decoded = ImportedCatalogCodec.decode(raw)

        assertEquals(1, decoded.size)
        assertEquals("tt0371746", decoded.single().items.single().id)
        assertEquals(MediaType.MOVIE, decoded.single().items.single().type)
    }

    @Test
    fun `base64 settings payload is accepted but private rows fail closed`() {
        val raw = """[{"id":"imported:trakt:me:private","title":"Private","provider":"trakt","sourceURL":"https://trakt.tv/users/me/lists/private","requiresConnection":true,"items":[{"id":"tt1","type":"movie","name":"Private"}]}]"""
        val encoded = Base64.getEncoder().encodeToString(raw.toByteArray())

        assertTrue(ImportedCatalogCodec.decode(encoded).isEmpty())
    }

    @Test
    fun `malformed ids urls and empty rows are rejected`() {
        val raw = """[
          {"id":"wrong","title":"Bad","provider":"trakt","sourceURL":"https://trakt.tv/x","items":[{"id":"tt1","type":"movie","name":"One"}]},
          {"id":"imported:trakt:me:ssrf","title":"Bad URL","provider":"trakt","sourceURL":"file:///etc/passwd","items":[{"id":"tt1","type":"movie","name":"One"}]},
          {"id":"imported:trakt:me:empty","title":"Empty","provider":"trakt","sourceURL":"https://trakt.tv/x","items":[{"id":"bad","type":"movie","name":"Bad"}]}
        ]"""

        assertTrue(ImportedCatalogCodec.decode(raw).isEmpty())
    }

    @Test
    fun `codec deduplicates and caps imported items`() {
        val items = (1..200).map { MetaItem("tt$it", MediaType.MOVIE, "Movie $it") } +
            MetaItem("tt1", MediaType.MOVIE, "Duplicate")
        val catalog = ImportedListCatalog(
            "imported:mdblist:user:list",
            "List",
            ImportedListProvider.MDBLIST,
            "https://mdblist.com/lists/user/list",
            items,
        )

        val decoded = ImportedCatalogCodec.decode(ImportedCatalogCodec.encode(listOf(catalog)))

        assertEquals(150, decoded.single().items.size)
        assertEquals(150, decoded.single().items.map(MetaItem::id).distinct().size)
    }

    @Test
    fun `imported rails follow media servers and replace stale rows`() {
        val base = listOf(
            Catalog("${MEDIA_ID}server:movie", "Server", listOf(item("tt1"))),
            Catalog("addon", "Popular", listOf(item("tt2"))),
            Catalog("${IMPORTED_CATALOG_PREFIX}old", "Old", listOf(item("tt3"))),
        )
        val catalog = ImportedListCatalog(
            "imported:letterboxd:user:new",
            "New",
            ImportedListProvider.LETTERBOXD,
            "https://letterboxd.com/user/list/new",
            listOf(item("tt4")),
        )

        val result = withImportedCatalogRails(base, importedCatalogRails(listOf(catalog)))

        assertEquals(listOf("Server", "New", "Popular"), result.map(Catalog::title))
    }

    @Test
    fun `live MDBList rows never paint on a Kids profile`() {
        val prefs = LayoutMemoryPreferences()
        val catalogs = ImportedCatalogs(prefs)
        catalogs.publishMdbListLive(listOf(live(101)))
        assertEquals(listOf(MdbListUserLists.rowId(101)), catalogs.catalogs.value.map(ImportedListCatalog::id))

        prefs.edit().putBoolean(ProfileStore.ACTIVE_KIDS_KEY, true).apply()
        assertTrue("switching to Kids hides live rows at once", catalogs.catalogs.value.isEmpty())
        catalogs.publishMdbListLive(listOf(live(101), live(102)))
        assertTrue("rows handed over while on Kids stay hidden", catalogs.catalogs.value.isEmpty())

        prefs.edit().putBoolean(ProfileStore.ACTIVE_KIDS_KEY, false).apply()
        assertEquals(
            listOf(MdbListUserLists.rowId(101), MdbListUserLists.rowId(102)),
            catalogs.catalogs.value.map(ImportedListCatalog::id),
        )
    }

    @Test
    fun `live MDBList rows are never stored, whatever the caller hands over`() {
        val prefs = LayoutMemoryPreferences()
        val catalogs = ImportedCatalogs(prefs)
        assertFalse("register refuses a live row id", catalogs.register(live(101)))
        assertNull(prefs.getString(ImportedCatalogs.KEY, null))

        val pasted = ImportedListCatalog(
            "imported:letterboxd:user:pasted",
            "Pasted",
            ImportedListProvider.LETTERBOXD,
            "https://letterboxd.com/user/list/pasted",
            listOf(item("tt5")),
        )
        assertTrue(catalogs.register(pasted))
        catalogs.publishMdbListLive(listOf(live(101)))
        catalogs.reorder(listOf(MdbListUserLists.rowId(101), pasted.id))
        catalogs.remove(MdbListUserLists.rowId(101))

        val raw = prefs.getString(ImportedCatalogs.KEY, null).orEmpty()
        assertFalse("no live row reaches storage", raw.contains(MdbListUserLists.ROW_ID_PREFIX))
        assertEquals(listOf(pasted.id), ImportedCatalogCodec.decode(raw).map(ImportedListCatalog::id))
        assertEquals(listOf(pasted.id, MdbListUserLists.rowId(101)), catalogs.catalogs.value.map(ImportedListCatalog::id))
    }

    @Test
    fun `the codec never writes or reads a live MDBList row`() {
        val pasted = ImportedListCatalog(
            "imported:mdblist:someone:films",
            "Films",
            ImportedListProvider.MDBLIST,
            "https://mdblist.com/lists/someone/films",
            listOf(item("tt6")),
        )
        val encoded = ImportedCatalogCodec.encode(listOf(live(101), pasted))
        assertFalse("a live row is never written", encoded.contains(MdbListUserLists.ROW_ID_PREFIX))
        assertEquals(listOf(pasted.id), ImportedCatalogCodec.decode(encoded).map(ImportedListCatalog::id))

        val planted = """[{"id":"${MdbListUserLists.rowId(7)}","title":"Planted","provider":"mdblist","sourceURL":"https://api.mdblist.com/lists/7","requiresConnection":false,"items":[{"id":"tt7","type":"movie","name":"Seven"}]}]"""
        assertTrue("a stored payload cannot plant a row that only hiding could remove", ImportedCatalogCodec.decode(planted).isEmpty())
        val prefs = LayoutMemoryPreferences(mapOf(ImportedCatalogs.KEY to planted))
        val catalogs = ImportedCatalogs(prefs)
        assertTrue(catalogs.catalogs.value.isEmpty())
        assertFalse(prefs.getString(ImportedCatalogs.KEY, null).orEmpty().contains(MdbListUserLists.ROW_ID_PREFIX))
    }

    private fun live(id: Int) = ImportedListCatalog(
        MdbListUserLists.rowId(id),
        "List $id",
        ImportedListProvider.MDBLIST,
        "https://api.mdblist.com/lists/$id",
        listOf(item("tt$id")),
    )

    private fun item(id: String) = MetaItem(id, MediaType.MOVIE, id)

    private companion object {
        const val MEDIA_ID = "vortx.home.mediaServers:"
    }
}
