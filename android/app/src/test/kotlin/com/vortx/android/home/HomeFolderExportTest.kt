package com.vortx.android.home

import com.vortx.android.model.InstalledAddon
import com.vortx.android.xperience.XperienceCollections
import java.util.concurrent.CancellationException
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class HomeFolderExportTest {
    private fun addon(config: String, vararg ids: String, manifestId: String = "cinema.public", disabled: Boolean = false): InstalledAddon {
        val url = "https://example.test/$config/manifest.json?auth=blue%2Dcode"
        val catalogs = JSONArray()
        ids.forEach { id -> catalogs.put(JSONObject().put("id", id).put("type", "movie").put("name", "Title")) }
        val descriptor = JSONObject().put("transportUrl", url)
            .put("manifest", JSONObject().put("id", manifestId).put("catalogs", catalogs))
        return InstalledAddon(url, "Fixture", rawDescriptorJson = descriptor.toString(), isDisabled = disabled)
    }
    private val source = addon("private-branch", "recent", "old", "trending")
    private val rows = CatalogLayoutEditor.catalogs(listOf(source))
    private val folder = HomeLayout.folderKey("local")
    private val layout = HomeLayout().group(folder, "Movie night", rows.map { it.localId }).togglePin(folder)
    private fun export(next: HomeLayout, addons: List<InstalledAddon>, hidden: Set<String> = emptySet()) =
        homeFolderExport(next, addons, hidden)

    @Test fun exportRoundTripsThroughTheActualImporterAndSkipsLocalChoicesAndSecrets() {
        val visible = layout.toggleHidden(rows[1].localId)
        val result = export(visible, listOf(source), setOf(rows[2].localId))
        val bytes = checkNotNull(result.bytes)
        val collection = XperienceCollections.parse(bytes).collections.single()
        assertTrue(collection.pinToTop)
        assertEquals("Movie night", collection.title)
        assertEquals("ROWS", collection.viewMode)
        val binding = collection.folders.single().sources.single()
        assertEquals("cinema.public", binding.addonId)
        assertEquals("recent", binding.catalogId)
        assertEquals(1, result.included)
        assertEquals(2, result.omitted)
        for (secret in listOf("blue", "private-branch", "example.test", "://", "manifest.json", "auth=", folder, "r:"))
            assertFalse(bytes.decodeToString().contains(secret))
        assertNull(export(layout.toggleHidden(folder), listOf(source)).bytes)
        assertNull(export(layout, listOf(source.copy(isDisabled = true))).bytes)
        assertNull(export(HomeLayout(), listOf(source)).bytes)
    }

    @Test fun literalProtocolPrefixDoesNotSuppressPublicManifestIds() {
        val standard = addon("private-branch", "recent", manifestId = "com.stremio.cinemeta")
        val other = addon("irrelevant", "other").copy(transportUrl = "https://bingecat.com/stremio/private-key/manifest.json")
        assertEquals(1, export(layout, listOf(standard, other)).included)
    }

    @Test fun exactCoordinatesMustBeUniqueAndCannotEmbedAnyInstalledConfiguration() {
        val twin = addon("other-install", "recent", "old", "trending")
        assertNull(export(layout, listOf(source, twin)).bytes)
        val hidden = addon("priv%61te", "disabled", disabled = true)
        val unsafe = addon("another", "recent.PRIVATE", "feed.blue-code", "bearer", "00".repeat(25), "session-key", "safe")
        val keys = CatalogLayoutEditor.catalogs(listOf(unsafe)).map { it.localId }
        val next = HomeLayout().group(folder, "Film", keys)
        val result = export(next, listOf(hidden, unsafe))
        val document = XperienceCollections.parse(checkNotNull(result.bytes))
        assertEquals("safe", document.collections.single().folders.single().sources.single().catalogId)
        assertNull(export(next.rename(folder, "Recent private films"), listOf(hidden, unsafe)).bytes)
        assertFalse(HomeLayout.validName("cookie=hidden"))
        assertFalse(HomeLayout.validName("auth=hidden"))
        for (unsafeName in listOf("Family @ home", "auth:XX4455", "passcode=hidden", "Ｓｅｓｓｉｏｎ＝private")) {
            val invalid = next.copy(folders = next.folders.map { it.copy(name = unsafeName) })
            assertNull(export(invalid, listOf(unsafe)).bytes)
        }
        assertThrows(CancellationException::class.java) {
            homeFolderExport(layout, listOf(source), emptySet()) { throw CancellationException() }
        }
    }
}
