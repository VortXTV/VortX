package com.vortx.android.engine

import com.vortx.android.home.HomeLayout
import com.vortx.android.xperience.XperienceAddonBinding
import com.vortx.android.xperience.XperienceCollections
import com.vortx.android.xperience.XperienceImportNamespace
import org.junit.Assert.*
import org.junit.Test
import java.util.UUID
import java.util.concurrent.CancellationException

class XperienceHomeLayoutTest {
    private val first = "https://example.test/first-secret/manifest.json"
    private val second = "https://example.test/second-secret/manifest.json"
    private val namespace = UUID.randomUUID()
    private val document = XperienceCollections.parse("""[
        {"id":"c","title":"Cinema","pinToTop":true,"folders":[
          {"id":"films","title":"Films","sources":[
            {"provider":"addon","addonId":"org.fixture","type":"movie","catalogId":"top"},
            {"provider":"addon","addonId":"org.fixture","type":"movie","catalogId":"top","genre":"Drama"},
            {"provider":"addon","addonId":"org.fixture","type":"series","catalogId":"top"},
            {"provider":"unsupported","type":"movie","catalogId":"any"}]},
          {"id":"duplicate","title":"Duplicate","sources":[
            {"provider":"addon","addonId":"org.fixture","type":"movie","catalogId":"top"}]}]}
        ]""".toByteArray())
    private val source = document.collections.single().folders.first().sources.first()
    private fun candidate(url: String) = XperienceAddonBinding.Candidate.fromInstalled(
        XperienceAddonBinding.InstalledDescriptor("org.fixture", url,
            listOf(XperienceAddonBinding.Catalog("movie", "top", true, false, true))))
    private val binding = XperienceImportNamespace.Binding("org.fixture", candidate(second).transportFingerprint)
    private val mappings = mapOf(XperienceAddonBinding.key(source) to binding)
    private fun registry(vararg urls: String) = XperienceInstalledCatalogSnapshot.capture(
        VortxNativeOwner(VortxAccountScope("account-fixture", "profile-a"), "profile-a", 9),
        "profile-a", urls.map { candidate(it) to VortxResourceAddon.fromTransportUrl(it) }, emptySet(), emptyMap())

    @Test fun savedBindingAloneChoosesAnInstallationAndFilteredRowsNeverWiden() {
        val plan = xperienceHomeLayout(namespace, document, mappings, registry(first, second))
        assertEquals(4, plan.skipped)
        val updated = plan.merge(HomeLayout())!!
        val folder = updated.folders.single()
        assertEquals("Films", folder.name)
        assertEquals(listOf(HomeLayout.rowKey("$second|movie|top")), folder.members)
        assertTrue(folder.id in updated.pinned)
        assertEquals(updated, plan.merge(updated))
        assertFalse(updated.encode().contains("secret"))
        assertFalse(updated.encode().contains("org.fixture"))
    }

    @Test fun hiddenCatalogueCannotCreateAnInvisibleHomeFolder() {
        val plan = xperienceHomeLayout(namespace, document, mappings, registry(first, second))
        val hidden = plan.visible(setOf(HomeLayout.rowKey("$second|movie|top")))
        assertTrue(hidden.folders.isEmpty())
        assertTrue(hidden.pinned.isEmpty())
        assertEquals(5, hidden.skipped)
        assertEquals(HomeLayout(), hidden.merge(HomeLayout()))
    }

    @Test fun missingOrRetiredBindingsNeverRetargetEvenASingleMatch() {
        assertTrue(xperienceHomeLayout(namespace, document, mappings, registry(first)).folders.isEmpty())
        assertTrue(xperienceHomeLayout(namespace, document, emptyMap(), registry(second)).folders.isEmpty())
        assertThrows(CancellationException::class.java) {
            xperienceHomeLayout(namespace, document, mappings, registry(first, second)) { throw CancellationException() }
        }
    }
}
