package com.vortx.android.sync

import com.vortx.android.engine.OHJson
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.readWebsiteRosterCheckpointKey
import com.vortx.android.profile.UserProfile
import javax.crypto.SecretKey
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Real VortxCore JNI, real NativeAccountCoordinator and the real interactive VortXSyncManager sign-in.
 * A fresh, signed-out Android device signs in to an account whose only backup was written by the
 * vortx.tv dashboard (household create/join, or a removed last API key). Before the fix every
 * reconcile choice failed silently on the full-roster guard and the card showed the generic retry
 * notice. Each choice must now adopt a one-owner roster, publish it with CAS and keep every
 * dashboard-owned sibling byte for byte. Only OS session persistence and the HTTP wire are substituted.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class HouseholdOnlyBackupReconcileJniTest {
    private val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "🍿", isOwner = true)

    /** What an Android 12+ device with no prior state for this account returns from the direct lookup. */
    private val keystore2NoKey: (VortxAccountScope) -> SecretKey? = { null }
    /** An Android 8-11 (or OEM) keystore, where the vetted direct lookup cannot certify a null result. */
    private val legacyKeystoreNoKey: (VortxAccountScope) -> SecretKey? = {
        readWebsiteRosterCheckpointKey(30, "android.security.keystore.AndroidKeyStoreProvider",
            "android.security.keystore.AndroidKeyStoreSpi", directGetKey = { null }, aliasPresent = { false })
    }

    private fun reconcile(original: String, lookup: (VortxAccountScope) -> SecretKey? = keystore2NoKey,
                          choose: suspend VortXSyncManager.(PickerAccountSnapshot) -> Boolean) = runBlocking {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        val server = ReconcileBackupServer(original.toByteArray(Charsets.UTF_8))
        try {
            ReconcileJniDevice(server, lookup).use { device ->
                val signedIn = device.signInToExistingBackup()
                assertTrue("Reconcile choice must finish instead of showing the generic retry notice",
                    device.manager.choose(signedIn))
                assertNull(device.manager.syncProblem.value)
            }
            assertTrue("The adopted owner roster must be published with CAS", server.accepted.isNotEmpty())
            val published = OHJson.Obj(server.plaintext())
            val rows = OHJson.array(published.obj("vortx").raw("roster"))
            assertEquals(1, rows.size)
            assertEquals(owner, UserProfile.decodeProfile(JSONObject(OHJson.utf8(rows.single()))))
            assertArrayEquals(OHJson.literal("0"), published.obj("vortx").raw("rosterModified"))
            // Dashboard-owned siblings are retained byte for byte, never re-serialized.
            val source = OHJson.Obj(original.toByteArray(Charsets.UTF_8))
            for (sibling in source.keys) assertArrayEquals(sibling, source.raw(sibling), published.raw(sibling))
        } finally { Dispatchers.resetMain() }
    }

    @Test fun `household only backup merge both publishes owner roster and keeps household bytes`() =
        reconcile(HOUSEHOLD) { mergeBoth(it) }

    @Test fun `household only backup use account data publishes owner roster and keeps household bytes`() =
        reconcile(HOUSEHOLD) { useAccountData(it) }

    @Test fun `household only backup keep this device publishes owner roster and keeps household bytes`() =
        reconcile(HOUSEHOLD) { importThisDeviceLibraryAndPush(it) }

    @Test fun `household only backup on a pre keystore2 device certifies local absence from the alias fallback`() =
        reconcile(HOUSEHOLD, legacyKeystoreNoKey) { useAccountData(it) }

    @Test fun `dashboard backup emptied of its last channel adopts owner roster`() {
        reconcile("{}") { mergeBoth(it) }
        reconcile("""{"addons":[],"library":[{"_id":"tt0816692","type":"movie","name":"Interstellar"}]}""") { mergeBoth(it) }
    }

    @Test fun `an unrecognized backup is refused with a specific notice instead of the generic retry`() = runBlocking {
        Dispatchers.setMain(UnconfinedTestDispatcher())
        val unknown = """{"futureAccountCarrier":{"opaque":true}}"""
        val hidden = java.util.Base64.getEncoder().encodeToString("""{"token":"fixture"}""".toByteArray())
        val unsafe = """{"vortx":{"roster":[${owner.encode()}],"rosterModified":1,"library":[{"id":"tt0816692","type":"movie","name":"$hidden","t":0,"d":0}]}}"""
        try {
            for (original in listOf(unknown, unsafe)) {
                val server = ReconcileBackupServer(original.toByteArray(Charsets.UTF_8))
                ReconcileJniDevice(server, keystore2NoKey).use { device ->
                    val signedIn = device.signInToExistingBackup()
                    if (original == unsafe) assertFalse(device.manager.mergeBoth(signedIn))
                    else assertFalse(device.manager.useAccountData(signedIn))
                    assertEquals(SYNC_FAILED_NOTICE, device.manager.syncProblem.value)
                }
                assertTrue("A refused backup is never rewritten", server.accepted.isEmpty())
                assertArrayEquals(original.toByteArray(Charsets.UTF_8), server.plaintext())
            }
        } finally { Dispatchers.resetMain() }
    }

    private companion object {
        const val SYNC_FAILED_NOTICE = "This account's synced data couldn't open on this device. " +
            "Your saved data and pending changes are preserved. Export diagnostics, then retry sync."
        const val HOUSEHOLD = """{"household":{"wrappedHhKey":"c3ludGhldGljLXdyYXBwZWQtaGgta2V5LW9ubHk=","hhKeyVersion":1}}"""
    }
}
