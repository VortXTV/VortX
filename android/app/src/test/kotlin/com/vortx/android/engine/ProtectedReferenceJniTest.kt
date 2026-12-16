package com.vortx.android.engine

import com.vortx.android.player.ReferenceDevice
import com.vortx.android.player.ReferenceTrial
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

/** An explicit host JNI test. No Android player, network or provider credentials. */
class ProtectedReferenceJniTest {
    @Test fun onlyTheExactCurrentReferenceIsApproved() {
        assumeTrue(System.getenv("VORTX_EXPECT_PROTECTED_REFERENCE") == "1")
        System.load(requireNotNull(System.getenv("VORTX_JNI_LIBRARY")))
        val handle = VortxCore.nativeInitRuntime("""{"ownerId":"owner","ownerName":"Fixture"}""")
        assertNotEquals(0L, handle)
        try {
            val state = requireNotNull(VortxCore.nativeGetStateJson(handle))
            fun admitted(change: (JSONObject) -> Unit): Boolean =
                ReferenceTrial(7, { 25L }, { true }, { true }).authorise("owner", ReferenceDevice(true, true, true)) {
                    change(it)
                    JSONObject(requireNotNull(VortxCore.nativeResolveJson(handle, it.toString())))
                }
            assertTrue(admitted { })
            assertFalse(admitted { it.put("asset", "other") })
            assertFalse(admitted { it.put("profileId", "other") })
            assertFalse(admitted { it.put("explicitPlay", false) })
            assertFalse(admitted { it.put("ageMs", 30000) })
            assertFalse(admitted { it.put("outputAllowed", false) })
            assertFalse(admitted { it.put("licence", true) })
            assertEquals(state, VortxCore.nativeGetStateJson(handle))
        } finally {
            VortxCore.nativeEngineFree(handle)
        }
    }
}
