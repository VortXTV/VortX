package com.vortx.android.usenet

import com.vortx.android.debrid.DebridService
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.engine.VortxResourceAddon
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class AddonUsenetRoutesTest {
    private val owner = VortxNativeOwner(VortxAccountScope("account.one", "owner"), "viewer", 1)
    private val installation = VortxResourceAddon.fromTransportUrl("https://addon.invalid/private-token/manifest.json")

    @Test fun serviceEditsRoundTripWithoutReenablingExplicitUsenetChoices() {
        val legacy = requireNotNull(AddonUsenetRoutes.decode("001"))
        assertEquals(DebridService.entries.toSet(), legacy.services)
        val restricted = legacy.copy(services = setOf(DebridService.PREMIUMIZE))
        val encoded = restricted.encode()
        assertEquals(restricted, AddonUsenetRoutes.decode(encoded))
        assertNull(AddonUsenetRoutes.decode(encoded.dropLast(1)))
        val store = AddonUsenetStore({ encoded }) { _, _ -> false }
        assertFalse(requireNotNull(store.capture("a")).admitsCloud())
        assertFalse(requireNotNull(store.capture("a")).routes.addon)
        assertFalse(requireNotNull(store.capture("a")).routes.saved)
        assertFalse(store.save(requireNotNull(store.capture("a")), legacy))
        assertTrue(requireNotNull(store.capture("a")).routes.services.isEmpty())
    }

    @Test fun slotsSeparateInstallationsAccountsAndViewersAcrossReloads() {
        val slot = AddonUsenetStore.slot(owner, installation.id)
        assertTrue(Regex("[0-9a-f]{64}").matches(slot))
        assertFalse(slot.contains("viewer") || slot.contains("private-token"))
        assertEquals(slot, AddonUsenetStore.slot(owner.copy(revision = 99), installation.id))
        assertNotEquals(slot, AddonUsenetStore.slot(owner.copy(profileID = "other"), installation.id))
        assertNotEquals(slot, AddonUsenetStore.slot(owner.copy(scope = VortxAccountScope("account.two", "owner")), installation.id))
        val other = VortxResourceAddon.fromTransportUrl("https://addon.invalid/other-token/manifest.json")
        assertNotEquals(slot, AddonUsenetStore.slot(owner, other.id))
    }

    @Test fun onlyAbsentSettingsUseExistingOrderAndCorruptionCannotEnableRoutes() {
        val data = mutableMapOf<String, String>()
        fun store() = AddonUsenetStore(data::get) { key, value -> data[key] = value; true }
        val first = store()
        assertEquals(AddonUsenetRoutes(), first.capture("slot")?.routes)
        for (value in listOf("", "on", "01", "1111", "012", "100 ")) {
            data["slot"] = value
            assertNull(first.capture("slot"))
        }
        assertNull(AddonUsenetStore({ error("unavailable") }, { _, _ -> true }).capture("slot"))
        data.clear()
        for (mask in 0..7) {
            val next = AddonUsenetRoutes((mask and 1) != 0, (mask and 2) != 0, (mask and 4) != 0)
            assertTrue(first.save(requireNotNull(first.capture("slot")), next))
            assertEquals(next, store().capture("slot")?.routes)
            assertTrue(Regex("[01]{3}").matches(data.getValue("slot")))
        }
    }

    @Test fun disableAndReenableCannotReviveStaleEditsOrRequestsAndDoesNotRetireSiblings() {
        val data = mutableMapOf<String, String>()
        val store = AddonUsenetStore(data::get) { key, value -> data[key] = value; true }
        val held = requireNotNull(store.capture("a"))
        val sibling = requireNotNull(store.capture("b"))
        assertTrue(store.save(held, AddonUsenetRoutes(torBox = false)))
        assertFalse(held.admitsCloud())
        assertFalse(store.save(held, AddonUsenetRoutes()))
        val disabled = requireNotNull(store.capture("a"))
        assertFalse(disabled.admitsCloud())
        assertTrue(store.save(disabled, AddonUsenetRoutes()))
        assertFalse(held.current())
        assertFalse(disabled.current())
        assertTrue(sibling.admitsCloud())
    }

    @Test fun failedWriteEvenAfterMemoryChangedBarsEveryRouteUntilExplicitRetry() {
        var stored = "000"
        var fail = true
        val store = AddonUsenetStore({ stored }) { _, value -> stored = value; !fail }
        val original = requireNotNull(store.capture("slot"))
        val beforeRead = store.witness("slot")
        assertFalse(store.save(original, AddonUsenetRoutes()))
        assertEquals("111", stored)
        assertFalse(beforeRead())
        assertFalse(original.current())
        val retry = requireNotNull(store.capture("slot"))
        assertEquals(AddonUsenetRoutes.blocked, retry.routes)
        assertFalse(retry.admitsCloud())
        fail = false
        // Even when the editor leaves every route off it must repair the actual persisted state.
        assertTrue(store.save(retry, retry.routes))
        assertEquals(AddonUsenetRoutes.blocked, AddonUsenetRoutes.decode(stored))
        assertFalse(retry.current())
        assertTrue(store.save(requireNotNull(store.capture("slot")), AddonUsenetRoutes()))
        assertTrue(requireNotNull(store.capture("slot")).admitsCloud())
    }

    @Test fun atomicSlotSurvivesReloadAndUnreadableOrMalformedStorageDoesNotMeanAbsent() {
        val root = java.nio.file.Files.createTempDirectory("addon-routes").toFile()
        try {
            val slot = AddonUsenetStore.slot(owner, installation.id)
            fun open() = AddonUsenetStore.files { root }
            val first = open()
            assertTrue(first.save(requireNotNull(first.capture(slot)), AddonUsenetRoutes(saved = false)))
            assertEquals("101", open().capture(slot)?.routes?.encode())
            val directory = File(root, AddonUsenetStore.DIRECTORY)
            val record = requireNotNull(directory.listFiles()).single()
            assertEquals(slot, record.name)
            assertEquals("101", record.readText())
            record.writeText("111x")
            val store = open()
            assertNull(store.capture(slot))
            val cancel = requireNotNull(store.edit(slot))
            assertTrue(cancel.replacingDamagedRecord)
            assertEquals(AddonUsenetRoutes.blocked, cancel.routes)
            assertEquals("111x", record.readText())
            val retry = requireNotNull(store.edit(slot))
            assertFalse(store.save(cancel, AddonUsenetRoutes()))
            assertTrue(store.save(retry, retry.routes))
            assertEquals(AddonUsenetRoutes.blocked, open().capture(slot)?.routes)
            record.writeText("01?")
            val stale = requireNotNull(store.edit(slot))
            record.writeText("001")
            assertFalse(store.save(stale, AddonUsenetRoutes()))
            assertEquals("001", record.readText())
            assertTrue(record.delete())
            assertTrue(directory.delete())
            directory.writeText("not a directory")
            assertNull(open().capture(slot))
            assertNull(open().edit(slot))
        } finally { root.deleteRecursively() }
    }

    @Test fun bothEditorsReachTheOriginalManagementSnapshotAndTheNativeResolverCarriesTheRoute() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path.kt").readText()
        for (file in listOf("ui/screens/AddonsScreen", "ui/tv/TvAddonsScreen")) {
            assertTrue(source(file).contains("AddonUsenetRouteAction(viewModel, addon"))
        }
        val editor = source("ui/screens/AddonUsenetRouteAction")
        assertTrue(editor.contains("store.edit(key)"))
        assertTrue(editor.contains("selected.replacingDamagedRecord"))
        assertTrue(editor.contains("store.save(selected, next)"))
        assertTrue(editor.contains("key == selected.slot"))
        val vm = source("ui/viewmodel/AddonsViewModel")
        assertTrue(vm.contains("managementSnapshot === snapshot) accepted = action(slot)"))
        val detail = source("ui/viewmodel/DetailViewModel")
        assertTrue(detail.contains("tappedRoutes?.invoke() != false"))
        assertTrue(detail.contains("withTappedRoutes(source, tappedRoutes) {"))
        assertTrue(detail.contains("withContext(tapped) { resolve() }"))
        assertTrue(detail.contains("it.slot == slot && it.admitsCloud()"))
        val resolver = source("engine/NativePlaybackResolver")
        assertTrue(resolver.contains("usenetServers = target.servers, source = source"))
        assertTrue(resolver.contains("source.sourceInstallation?.usenetRouteSlot"))
    }
}
