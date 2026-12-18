package com.vortx.android.engine

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SourcePatternProfileTest {
    private val scope = VortxAccountScope("account.00000000-0000-0000-0000-000000000123", "00000000-0000-0000-0000-00000000A11C")
    private val field = "sources.avoid.v1"
    private fun local(n: Int) = NativeHostPreferences.local(scope)
        .put("actor", "00000000-0000-0000-0000-00000000000$n")
    private fun put(local: JSONObject, value: Any) =
        NativeHostPreferences.recordProfileFields(scope, local, scope.ownerProfileID, JSONObject().put(field, value))
    private fun fields(local: JSONObject) = local.getJSONObject("document").getJSONObject("profiles")
        .getJSONObject(scope.ownerProfileID).getJSONObject("fields")
    private fun merge(local: JSONObject, remote: JSONObject) =
        NativeHostPreferences.merge(scope, local, remote.getJSONObject("document"))

    @Test fun profileImportsCannotPublishPatternsOrTurnADeletionBackIntoAnEdit() {
        val imported = JSONObject().put(scope.ownerProfileID, JSONObject().put("avatar", "moon")
            .put(field, "v1\nprivate"))
        val updated = NativeHostPreferences.recordProfiles(scope, local(1), JSONObject(), imported)
        assertEquals("moon", fields(updated).getJSONObject("avatar").getString("value"))
        assertFalse(fields(updated).has(field))
        val deleted = put(put(local(2), "v1\nweb-dl"), JSONObject.NULL)
        val replay = NativeHostPreferences.recordProfiles(scope, deleted, JSONObject(), imported)
        assertTrue(fields(replay).getJSONObject(field).isNull("value"))
    }

    @Test fun sharedPatternsNeverMaterialiseAsFlatProfilePreferences() {
        val roster = JSONObject().put(scope.ownerProfileID, JSONObject().put("name", "A").put("deleted", false))
        val updated = put(local(1), "v1\nremux")
        val projected = NativeHostPreferences.projectProfiles(updated, JSONObject(), roster)
        assertEquals(0, projected.length())
        val previous = JSONObject().put(scope.ownerProfileID, JSONObject().put("name", "A").put(field, "stale"))
        val clean = NativeHostPreferences.projectProfiles(updated, previous, roster)
        assertFalse(clean.getJSONObject(scope.ownerProfileID).has(field))
        assertEquals("A", clean.getJSONObject(scope.ownerProfileID).getString("name"))
    }

    @Test fun concurrentEditsConvergeAndOlderEventsCannotRestoreRemovedTerms() {
        val a = put(local(1), "v1\nremux")
        val b = put(local(2), "v1\nh.265")
        val winner = merge(a, b)
        assertTrue(NativeHostPreferences.equal(winner.getJSONObject("document"), merge(b, a).getJSONObject("document")))
        assertEquals("v1\nh.265", fields(winner).getJSONObject(field).getString("value"))
        val erased = put(winner, JSONObject.NULL)
        assertTrue(fields(merge(erased, a)).getJSONObject(field).isNull("value"))
        val conflict = JSONObject(a.toString())
        fields(conflict).getJSONObject(field).put("value", "v1\nab")
        assertTrue(runCatching { merge(a, conflict) }.isFailure)
    }
    @Test fun tombstonesAndNewerEventsCannotReuseAnOldEditAndUnknownFormatsStayReadOnly() {
        val entry = fields(put(local(1), "v1\nremux")).getJSONObject(field)
        val first = NativeAccountCoordinator.PatternRevision.read(entry)
        val newer = NativeAccountCoordinator.PatternRevision.read(JSONObject(entry.toString()).put("clock", 10))
        assertFalse(first == newer)
        assertFalse(first.toString().contains("remux"))
        val removed = NativeAccountCoordinator.PatternRevision.read(JSONObject(entry.toString()).put("value", JSONObject.NULL))
        assertFalse(removed == NativeAccountCoordinator.PatternRevision.read(null))
        assertTrue(removed.list.terms.isEmpty())
        for (bad in listOf("v2\nremux", "v1\nREMUX", "v1\nhttp://example.invalid", 5, JSONObject())) {
            assertTrue(runCatching { NativeAccountCoordinator.PatternRevision.read(entry.put("value", bad)) }.isFailure)
        }
    }
}
