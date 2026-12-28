package com.vortx.android.engine

import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.homeFolderExport
import com.vortx.android.model.InstalledAddon
import com.vortx.android.xperience.XperienceAddonBinding
import com.vortx.android.xperience.XperienceCollections
import com.vortx.android.xperience.XperienceImportNamespace
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class HomeGenreTest {
    private val original = "https://example.test/private-branch/manifest.json"
    private val manifest = """{"id":"cinema.public","types":["movie"],"resources":["catalog"],"catalogs":[
        {"type":"movie","id":"top","name":"Popular","extra":[{"name":"genre","options":["Drama","None","Sci-Fi & Fantasy","private-branch"]},{"name":"skip"}]}]}"""
    private fun addon(raw: String = manifest, url: String = original) =
        InstalledAddon(url, "Cinema", rawDescriptorJson = """{"transportUrl":"$url","manifest":$raw}""")
    private val row = HomeLayout.rowKey("$original|movie|top")
    private val namespace = UUID.randomUUID()
    private val source = """{"provider":"addon","addonId":"cinema.public","type":"movie","catalogId":"top","genre":"None"}"""
    private fun transfer(sources: String = source, raw: String = manifest, url: String = original): XperienceHomeLayout {
        val document = XperienceCollections.parse("""[{"id":"films","title":"Cinema","pinToTop":true,"folders":[
            {"id":"watch","title":"Watch","sources":[$sources]}]}]""".toByteArray())
        fun candidate(transport: String) = XperienceAddonBinding.Candidate.fromInstalled(
            XperienceAddonBinding.InstalledDescriptor("cinema.public", transport,
                listOf(XperienceAddonBinding.Catalog("movie", "top", true, false, true))))
        val binding = XperienceImportNamespace.Binding("cinema.public", candidate(original).transportFingerprint)
        val bindings = document.collections.single().folders.single().sources.associate { XperienceAddonBinding.key(it) to binding }
        val installed = XperienceInstalledCatalogSnapshot.capture(
            VortxNativeOwner(VortxAccountScope("account-fixture", "profile-a"), "profile-a", 9),
            "profile-a", listOf(candidate(url) to VortxResourceAddon.fromTransportUrl(url, raw)), emptySet(), emptyMap())
        return xperienceHomeLayout(namespace, document, bindings, installed)
    }

    @Test fun importedLiteralNoneRemainsFilteredAcrossHomeSaveAndPortableExport() {
        val plan = transfer()
        assertEquals(0, plan.skipped)
        val layout = checkNotNull(plan.merge(HomeLayout()))
        assertEquals(listOf(row), layout.folders.single().members)
        assertTrue(layout.folders.single().id in layout.pinned)
        val encoded = layout.encode()
        assertFalse(encoded.contains("private-branch"))
        val restored = HomeLayout.decode(encoded)
        val export = homeFolderExport(restored, listOf(addon()), emptySet())
        val bytes = checkNotNull(export.bytes)
        assertFalse(bytes.decodeToString().contains("example.test"))
        assertEquals("None", XperienceCollections.parse(bytes).collections.single().folders.single().sources.single().genre)
        assertNull(homeFolderExport(restored, listOf(addon(manifest.replace("None", "Other"))), emptySet()).bytes)
        assertNull(homeFolderExport(restored, listOf(addon(manifest.replace("cinema.public", "replacement"))), emptySet()).bytes)
    }

    @Test fun firstBoundFilterWinsAndHiddenOrIneligibleTransfersStaySkipped() {
        val plan = transfer(source + "," + source.replace("None", "Drama"))
        assertEquals(1, plan.skipped)
        assertTrue(plan.visible(setOf(row)).folders.isEmpty())
        assertEquals(HomeLayout(), plan.visible(setOf(row)).merge(HomeLayout()))
        assertTrue(transfer(raw = manifest.replace("None", "none")).folders.isEmpty())
        assertTrue(transfer(raw = manifest.replace("\"catalog\"", "\"stream\"")).folders.isEmpty())
        assertTrue(transfer(raw = manifest.replace("\"options\"", "\"isRequired\":true,\"options\"")).folders.isEmpty())
        assertTrue(transfer(url = original.replace("private-branch", "other")).folders.isEmpty())
    }

    @Test fun manualChoicesAreDeclaredExactBoundAndLocalOnly() {
        val entry = CatalogLayoutEditor.catalogs(listOf(addon())).single()
        assertEquals(listOf("Drama", "None", "Sci-Fi & Fantasy", "private-branch"), entry.genres.values.toList())
        val choice = entry.genres.filterValues { it == "None" }.keys.single()
        val layout = HomeLayout().selectGenre(row, choice)
        assertNotEquals(HomeLayout(), layout)
        assertEquals(HomeLayout(), layout.selectGenre(row, null))
        assertEquals(layout, HomeLayout.decode(layout.encode()))
        assertFalse(layout.encode().contains("None"))
        assertEquals(layout, layout.selectGenre(row, "raw"))
        assertTrue(choice !in CatalogLayoutEditor.catalogs(listOf(addon(url = original.replace("private-branch", "second")))).single().genres)
        for (raw in listOf(manifest.replace("\"catalog\"", "\"stream\""),
            manifest.replace("\"types\":[\"movie\"]", "\"types\":[\"series\"]"),
            manifest.replace("\"genre\"", "\"genre\"},{\"name\":\"genre\""),
            manifest.replace("\"Drama\"", "42"),
            manifest.replace("\"genre\"", "\"search\""))) {
            assertTrue(CatalogLayoutEditor.catalogs(listOf(addon(raw))).single().genres.isEmpty())
        }
        assertTrue(CatalogLayoutEditor.catalogs(listOf(addon(), addon())).single().genres.isEmpty())
        val secret = layout.selectGenre(row, entry.genres.filterValues { it == "private-branch" }.keys.single())
        val group = secret.group(HomeLayout.folderKey("group"), "Cinema", listOf(row))
        assertFalse(group.encode().contains("private-branch"))
        assertNull(homeFolderExport(group, listOf(addon()), emptySet()).bytes)
        val unfiltered = transfer(source.replace(",\"genre\":\"None\"", ""))
        assertTrue(checkNotNull(unfiltered.merge(layout)).genres.isEmpty())
    }

    @Test fun invalidOriginsAndConflictingManifestOptionsNeverOfferAFilter() {
        for (url in listOf("https://user@fixture.test/manifest.json", "file:///manifest.json",
            "https://fixture.test/config#fragment", "https://169.254.169.254/manifest.json",
            "https://fixture.test:0/manifest.json", "https://fixture.test:70000/manifest.json")) {
            assertTrue(url, CatalogLayoutEditor.catalogs(listOf(addon(url = url))).single().genres.isEmpty())
        }
        for (choice in listOf("https：／／example.test", "secret：12345", "auth=private", "bad?query",
            "https://example.test", "token=foo", "／manifest.json")) {
            val installed = addon(raw = manifest.replace("Drama", choice))
            assertFalse(choice, choice in CatalogLayoutEditor.catalogs(listOf(installed)).single().genres.values)
        }
    }

    @Test fun configuredSourcesAndReflectedOriginsCannotBecomePortableLabels() {
        val base = HomeLayout().group(HomeLayout.folderKey("test"), "Weekend", listOf(row))
        val installed = listOf(addon())
        for (name in listOf("example.test", "watch?tracking=one", "key＝sample", "https：／／elsewhere.test")) {
            assertNull(name, homeFolderExport(base.rename(base.folders.single().id, name), installed, emptySet()).bytes)
        }
    }

    @Test fun fullyQualifiedPrivateOriginsNeverExportWithOrWithoutAGenre() {
        for (host in listOf("bingecat.com.", "BiNgECaT.CoM.:443", "BINGECAT.COM", "BINGECAT.COM:443",
            "api.bingecat.com", "api.bingecat.com.")) {
            val url = "https://" + host + "/stremio/private-branch/manifest.json"
            val installed = addon(url = url)
            val entry = CatalogLayoutEditor.catalogs(listOf(installed)).single()
            assertEquals(HomeLayout.rowKey(url + "|movie|top"), entry.localId)
            val base = HomeLayout().group(HomeLayout.folderKey("group"), "Cinema", listOf(entry.localId))
            val selected = base.selectGenre(entry.localId, HomeLayout.genreKey(entry.localId, "cinema.public", "Drama"))
            for (layout in listOf(base, selected)) {
                val result = homeFolderExport(layout, listOf(installed), emptySet())
                assertEquals(host, 0, result.included)
                assertEquals(host, 1, result.omitted)
                assertNull(host, result.bytes)
            }
        }
    }

    @Test fun disabledOriginAndDecodedFragmentsRemainPrivateEvenWithADnsRootDot() {
        val dormant = addon(url = "https://MiXeD.example.:443/other%2Daccount/manifest.json?value=private%252Dchoice")
            .copy(isDisabled = true)
        val base = HomeLayout().group(HomeLayout.folderKey("group"), "Cinema", listOf(row))
        for (reflected in listOf("other-account", "private-choice", "mixed.example", "MixEd.EXAMPLE.")) {
            val installed = listOf(addon(manifest.replace("Drama", reflected)), dormant)
            val selected = base.selectGenre(row, HomeLayout.genreKey(row, "cinema.public", reflected))
            assertNull(reflected, homeFolderExport(selected, installed, emptySet()).bytes)
            val renamed = base.rename(base.folders.single().id, "Films from " + reflected)
            assertNull(reflected, homeFolderExport(renamed, installed, emptySet()).bytes)
            assertEquals(1, homeFolderExport(base, installed, emptySet()).included)
        }
    }

    @Test fun staleDeclarationsCannotDiscloseThePreviousGenreOrRebindAnInstallation() {
        val base = HomeLayout().group(HomeLayout.folderKey("group"), "Cinema", listOf(row))
            .selectGenre(row, HomeLayout.genreKey(row, "cinema.public", "Drama"))
        for (installed in listOf(
            addon(manifest.replace("\"resources\":[\"catalog\"]", "\"resources\":[{\"name\":\"catalog\",\"types\":[\"series\"]}]")),
            addon(manifest.replace("\"options\"", "\"isRequired\":true,\"options\"")),
            addon(manifest.replace("Drama", "drama")),
            addon(manifest.replace("cinema.public", "replacement")),
            addon().copy(isDisabled = true),
            addon(url = original.replace("private-branch", "different")).copy(transportUrl = original),
        )) {
            val result = homeFolderExport(base, listOf(installed), emptySet())
            assertNull(result.bytes)
            assertEquals(1, result.omitted)
            assertTrue(CatalogLayoutEditor.catalogs(listOf(installed)).none { base.genres[row] in it.genres })
        }
    }

    @Test fun accountSpecificBingeCatCoordinatesStayOutOfPortableFiles() {
        for (suffix in listOf("", "?session=hidden")) {
            val installed = addon(url = "https://bingecat.com/stremio/private-branch/manifest.json$suffix")
            val key = CatalogLayoutEditor.catalogs(listOf(installed)).single().localId
            val group = HomeLayout().group(HomeLayout.folderKey("group"), "Cinema", listOf(key))
            assertNull(homeFolderExport(group, listOf(installed), emptySet()).bytes)
        }
    }
}
