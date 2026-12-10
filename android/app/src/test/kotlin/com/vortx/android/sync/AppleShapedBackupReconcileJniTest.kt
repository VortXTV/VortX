package com.vortx.android.sync

import com.vortx.android.backup.SettingsBackup
import com.vortx.android.engine.NativeHostPreferences
import com.vortx.android.engine.OHJson
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeRuntime
import com.vortx.android.engine.nativeLegacyMaterial
import com.vortx.android.profile.UserProfile
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Apple-authored account backups, built only from the Apple writer's documented wire shapes and
 * synthetic values, opened by a fresh Android device with the real JNI kernel. Covers a pre-native
 * Apple account (settings plist roster, fractional roster clock, dashboard summary), the same
 * account after a native client upgraded it, and a fresh Apple 0.5.7 account seed.
 *
 * Limit: native carriers here are produced by the shared kernel through Android's material
 * projector. Apple's own projector parity is covered by the shared profile material vectors.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AppleShapedBackupReconcileJniTest {
    private val child = "10000000-0000-0000-0000-000000000001"
    private val namespace = "account.00000000-0000-0000-0000-000000000123"

    /** JSONEncoder().encode(UserProfile) on Apple: every non-optional field, optionals omitted. */
    private fun appleWireRow(id: String, name: String, avatar: String, isOwner: Boolean) = JSONObject()
        .put("id", id).put("name", name).put("avatar", avatar).put("accentID", "ember").put("oled", false)
        .put("textScale", 1).put("isOwner", isOwner).put("usesOwnAccount", false).put("familyEdit", false)
        .put("isKids", false).put("addonPreferences", JSONObject())

    /** VortXSyncManager.vortxSummary on Apple: the lossy dashboard row. */
    private fun appleSummaryRow(id: String, name: String, avatar: String, isOwner: Boolean) = JSONObject()
        .put("id", id).put("name", name).put("locked", false).put("main", isOwner).put("familyEdit", false)
        .put("pinHash", "").put("disabledAddons", JSONArray())
        .put("settings", JSONObject().put("avatar", avatar).put("accent", "ember").put("oled", false)
            .put("textScale", 1).put("isKids", false))

    /** A pre-native Apple account: settings plist roster plus the vortx summary and full roster carriers. */
    private fun applePreNativeDocument(): JSONObject {
        val modified = 1_765_300_000.125
        val roster = JSONArray().put(appleWireRow(UserProfile.OWNER_ID, "Main", "🍿", true))
            .put(appleWireRow(child, "Den", "🦊", false))
        val domain = linkedMapOf<String, Any>("stremiox.profiles" to roster.toString().toByteArray(Charsets.UTF_8),
            "stremiox.profiles.modified" to modified, "stremiox.profiles.active" to UserProfile.OWNER_ID,
            "stremiox.autoSkip" to true)
        val settings = Base64.getEncoder().encodeToString(
            requireNotNull(SettingsBackup.encode(domain, bundleId = "com.vortx.fixture", app = "VortX")))
        val summary = JSONArray().put(appleSummaryRow(UserProfile.OWNER_ID, "Main", "🍿", true))
            .put(appleSummaryRow(child, "Den", "🦊", false))
        return JSONObject().put("settings", settings).put("vortx", JSONObject().put("profiles", summary)
            .put("roster", JSONArray(roster.toString())).put("rosterModified", modified)
            .put("activeProfile", UserProfile.OWNER_ID).put("updatedAt", 1_765_300_000_125L))
    }

    /** Apple's fresh-account seed after its first native publication. */
    private fun appleFreshNativeDocument(): JSONObject {
        val scope = VortxAccountScope(namespace, UserProfile.OWNER_ID)
        val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "🍿", isOwner = true)
        val seed = JSONObject().put("nativeAccountBootstrap", "authenticated-empty-v1").put("vortx", JSONObject()
            .put("roster", JSONArray().put(appleWireRow(UserProfile.OWNER_ID, "Main", "🍿", true)))
            .put("rosterModified", 0))
        val nativeSync = VortxNativeRuntime.create(reconcileJniBindings(), scope.ownerProfileID, "Main").use { candidate ->
            val material = nativeLegacyMaterial(seed, listOf(owner), 0.0)
            for (action in listOf(JSONObject().put("type", "bind_sync_scope").put("scope", scope.accountID),
                JSONObject().put("type", "import_legacy_sync").put("scope", scope.accountID)
                    .put("ownerProfileId", scope.ownerProfileID).put("material", material))) {
                check(JSONObject(candidate.dispatch(action.toString())).getBoolean("ok"))
            }
            JSONObject(candidate.stateJson()).getJSONObject("nativeSync")
        }
        return seed.put("nativeSync", nativeSync).put("nativeHostPreferences", NativeHostPreferences.empty(scope))
            .put("profileEditResults", JSONObject().put("conflicts", JSONArray()).put("addonConflicts", JSONArray()))
    }

    /** Use and Merge mount without a synchronous PUT; any publication must carry the native account. */
    private fun publishedRosterIds(server: ReconcileBackupServer): Set<String> {
        val published = OHJson.Obj(server.plaintext())
        if (server.accepted.isNotEmpty()) assertTrue("A publication must carry the native account", published["nativeSync"] != null)
        return OHJson.array(published.obj("vortx").raw("roster")).map { OHJson.Obj(it).text("id") }.toSet()
    }

    private fun choose(server: ReconcileBackupServer, action: suspend VortXSyncManager.(PickerAccountSnapshot) -> Boolean) {
        ReconcileJniDevice(server) { null }.use { device ->
            runBlocking {
                val signedIn = device.signInToExistingBackup()
                assertTrue("Reconcile choice must finish", device.manager.action(signedIn))
                assertNull(device.manager.syncProblem.value)
            }
        }
    }

    private fun withMain(block: () -> Unit) {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        try { block() } finally { Dispatchers.resetMain() }
    }

    @Test fun `pre native apple account adopts on a fresh android device for every choice`() = withMain {
        for (action in listOf<suspend VortXSyncManager.(PickerAccountSnapshot) -> Boolean>(
            { useAccountData(it) }, { mergeBoth(it) }, { importThisDeviceLibraryAndPush(it) })) {
            val server = ReconcileBackupServer(applePreNativeDocument().toString().toByteArray(Charsets.UTF_8))
            choose(server, action)
            assertEquals(setOf(UserProfile.OWNER_ID, child), publishedRosterIds(server))
        }
    }

    @Test fun `natively upgraded apple account opens on a second fresh android device`() = withMain {
        for (action in listOf<suspend VortXSyncManager.(PickerAccountSnapshot) -> Boolean>(
            { useAccountData(it) }, { mergeBoth(it) })) {
            val server = ReconcileBackupServer(applePreNativeDocument().toString().toByteArray(Charsets.UTF_8))
            choose(server) { importThisDeviceLibraryAndPush(it) }
            assertTrue("The first native client must publish the upgraded account", server.accepted.isNotEmpty())
            assertTrue(OHJson.Obj(server.plaintext())["nativeSync"] != null)
            choose(server, action)
            assertEquals(setOf(UserProfile.OWNER_ID, child), publishedRosterIds(server))
        }
    }

    @Test fun `fresh apple account seed opens on a fresh android device`() = withMain {
        for (action in listOf<suspend VortXSyncManager.(PickerAccountSnapshot) -> Boolean>(
            { useAccountData(it) }, { mergeBoth(it) })) {
            val server = ReconcileBackupServer(appleFreshNativeDocument().toString().toByteArray(Charsets.UTF_8))
            choose(server, action)
            assertEquals(setOf(UserProfile.OWNER_ID), publishedRosterIds(server))
        }
    }
}
