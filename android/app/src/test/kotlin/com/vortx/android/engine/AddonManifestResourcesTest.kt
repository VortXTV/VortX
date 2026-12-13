package com.vortx.android.engine

import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The shared manifest resource vectors (test-fixtures/addon-manifest-resources.json). Apple runs the same file
 * in app/Tests/AddonManifestResourcesTests.swift, so both platforms recognise player and library resources the
 * same way and both leave them alone.
 */
class AddonManifestResourcesTest {
    private val fixture by lazy { JSONObject(fixtureFile().readText()) }

    @Test fun `VortX acts on the same resources on every platform`() {
        assertEquals(1, fixture.getInt("version"))
        assertEquals(fixture.getJSONArray("actedOn").strings(), AddonManifestResources.ACTED_ON.map { it.wire })
        assertFalse(AddonResourceKind.PLAYER in AddonManifestResources.ACTED_ON)
        assertFalse(AddonResourceKind.LIBRARY in AddonManifestResources.ACTED_ON)
    }

    @Test fun `every fixture manifest is recognised exactly`() {
        for (vector in fixture.getJSONArray("cases").objects()) {
            val name = vector.getString("name")
            val summary = AddonManifestResources.summary(vector.getJSONObject("manifest"))
            val expected = vector.getJSONArray("expected").objects().map { row ->
                AddonDeclaredResource(
                    name = row.getString("name"),
                    kind = if (row.isNull("kind")) null else AddonResourceKind.fromWire(row.getString("kind")),
                    types = row.getJSONArray("types").strings(),
                    idPrefixes = row.getJSONArray("idPrefixes").strings(),
                )
            }
            assertEquals("$name: resources in order", expected, summary.resources)
            assertEquals("$name: player", vector.getBoolean("declaresPlayer"), summary.declaresPlayer)
            assertEquals("$name: library", vector.getBoolean("declaresLibrary"), summary.declaresLibrary)
            assertEquals("$name: unknown names", vector.getJSONArray("unknown").strings(), summary.unknownNames)
            assertEquals("$name: acted on", vector.getJSONArray("actedOn").strings(), summary.actedOnNames)
        }
    }

    @Test fun `recognition never widens what the fetcher calls`() {
        val tracker = JSONObject("""{"id":"org.example.scrobbler","name":"Example","resources":["player","library"]}""")
        val summary = AddonManifestResources.summary(tracker)
        assertTrue(summary.declaresPlayer && summary.declaresLibrary)
        assertTrue(summary.actedOnNames.isEmpty())
    }

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }
    private fun JSONArray.strings(): List<String> = (0 until length()).map { getString(it) }

    private fun fixtureFile(): File {
        val start = System.getProperty("user.dir") ?: "."
        var directory = File(start).canonicalFile
        repeat(6) {
            val candidate = File(directory, "test-fixtures/addon-manifest-resources.json")
            if (candidate.isFile) return candidate
            directory.parentFile?.let { directory = it }
        }
        error("test-fixtures/addon-manifest-resources.json was not found from $start")
    }
}
