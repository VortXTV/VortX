package com.vortx.android.xperience

import com.vortx.android.engine.OHJson
import java.util.UUID
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class XperienceImportClockTest {
    private val document = XperienceCollections.parse(
        """[{"id":"c","title":"Clock","folders":[],"future":{"n":1.2300e+2,"z":-0.0}}]""".toByteArray(),
    )
    private val edit = XperienceImportNamespace.append(document, "Clock",
        UUID.fromString("00000000-0000-0000-0000-000000000501"))
    private val future = """{"wide":18446744073709551615,"z":-0,"n":1.2300e+2}""".toByteArray()

    private fun register(clock: String, version: String = "1"): ByteArray {
        val value = OHJson.Obj(edit.value()).set("schemaVersion", version.toByteArray()).set("futureValue", future)
        return OHJson.Obj().set("clock", clock.toByteArray())
            .set("actor", OHJson.quote("00000000-0000-0000-0000-000000000222"))
            .set("value", value.encoded()).encoded()
    }

    @Test fun exactIntegralClockSpellingsPreserveOriginalEvidenceAndUnknownValues() {
        for (clock in listOf("0", "0.0", "1e0", "1.0", "10E-1", "0.01e+2", "9.007199254740991e15")) {
            val event = register(clock)
            val saved = XperienceImportNamespace.read(edit.field, event)
            assertArrayEquals(event, saved.register())
            val family = mapOf(edit.field to event)
            assertArrayEquals(event, XperienceImportNamespace.readAll(family).single().register())
            assertTrue(XperienceImportNamespace.readIsolated(family).single() is XperienceImportNamespace.Observation.Supported)
            val update = saved.replacement(document, "Changed", saved.bindings)
            assertArrayEquals(event, update.expectedRegister())
            assertArrayEquals(future, OHJson.Obj(update.value()).raw("futureValue"))
            assertTrue(update.baselineMatches(event))
            assertFalse(update.baselineMatches(register("2")))
        }
    }

    @Test fun admissionRejectsFractionalNegativeAndOversizedClocksAndKeepsVersionsStrict() {
        fun rejected(event: ByteArray) {
            val failure = runCatching { XperienceImportNamespace.read(edit.field, event) }.exceptionOrNull()
            assertTrue(failure is XperienceCollections.Rejected)
            val observation = XperienceImportNamespace.readIsolated(mapOf(edit.field to event)).single()
            assertTrue(observation is XperienceImportNamespace.Observation.ReadOnly)
        }
        for (token in listOf("-0", "-0.0", "-1e0", "1e-1", "9007199254740990.5", "9007199254740992",
                "9.007199254740992e15", "1e" + "0".repeat(19), "null", "true", "\"1e0\"")) {
            rejected(register(token))
        }
        for (version in listOf("1.0", "1e0", "10e-1", "2", "\"1\"")) rejected(register("1e0", version))
    }
}
