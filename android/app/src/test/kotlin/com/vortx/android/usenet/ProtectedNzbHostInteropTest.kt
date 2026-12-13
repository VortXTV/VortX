package com.vortx.android.usenet

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Opt in with a reviewed host library containing protected control. Never submit a provider request. */
class ProtectedNzbHostInteropTest {
    @get:Rule val directory = TemporaryFolder()

    @Test fun dedicatedRepairStartsWithoutAnOriginAndExcludesASecondLaunch() = runBlocking {
        assumeTrue("Requires a protected JNI test library", System.getenv("VORTX_JNI_PROTECTED") == "1")
        System.load(requireNotNull(System.getenv("VORTX_JNI_LIBRARY")))
        repeat(2) {
            val commands = ProtectedNzbCommands()
            val owner = requireNotNull(commands.startRecovery { true })
            try {
                assertTrue(owner.port == 0 && owner.launch.downloadRecovery && owner.launch.selectedGapBytes)
                assertTrue(ProtectedNzbCommands().startRecovery { true } == null)
                assertFalse(commands.forgetMemory(owner))
                assertTrue(commands.retire(owner))
            } finally {
                assertTrue(commands.stop(owner))
            }
        }
    }

    @Test fun protectedHostNegotiatesSavedRolesAndRetiresTheExactOwner() = runBlocking {
        assumeTrue("Requires a protected JNI test library", System.getenv("VORTX_JNI_PROTECTED") == "1")
        System.load(requireNotNull(System.getenv("VORTX_JNI_LIBRARY")))
        val commands = ProtectedNzbCommands()
        val initial = requireNotNull(commands.start(directory.newFolder().absolutePath, 134217728L, 35) { true })
        var active = initial
        try {
            val primary = UsenetProviderServer("one", "One", "one.invalid", 563, "user", "fixture", 4, true)
            val reserve = primary.copy(id = "two", host = "two.invalid", automaticUse = UsenetAutomaticUse.BACKUP)
            val policy = requireNotNull(NativeNzbInputs.RestrictedSaved.from(listOf(reserve, primary)))
            assertTrue(initial.launch.permits(policy))
            assertTrue(initial.launch.preparationBudgetMs)
            if (initial.launch.downloadRecovery) {
                // No operation has been authorised. Even valid-sized buffers confer no authority.
                assertTrue(initial.launch.selectedGapBytes)
                val recovered = com.vortx.android.engine.VortxServer.nativeRecoverV1(
                    "{}".toByteArray(), byteArrayOf(1), ByteArray(64))
                assertTrue(recovered == null)
            }
            assertTrue(commands.retire(initial))
            active = requireNotNull(commands.attach(initial) { true })
            assertNotEquals(initial.token, active.token)
            assertFalse(commands.forgetMemory(initial))
            assertFalse(commands.stop(initial))
            assertTrue(commands.forgetMemory(active))
        } finally {
            assertTrue(commands.stop(active))
        }
    }
}
