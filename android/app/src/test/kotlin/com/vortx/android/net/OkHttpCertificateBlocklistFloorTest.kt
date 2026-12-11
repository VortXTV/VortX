package com.vortx.android.net

import okhttp3.OkHttp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * OkHttp 5.5.1 is the first release that refuses the eight compromised eMudhra intermediate
 * certificates. Sources: the OkHttp 5.5.1 changelog entry
 * (https://github.com/square/okhttp/blob/parent-5.5.1/CHANGELOG.md#version-551) and the Mozilla
 * dev-security-policy thread it links
 * (https://groups.google.com/a/mozilla.org/g/dev-security-policy/c/0R3XLJL6FuE/m/0XofdebrAAAJ).
 * OkHttp published no CVE or GHSA for this change. Devices with Google Play Services also get a
 * platform update, but Fire TV and other AOSP builds only get that refusal from the OkHttp copy we
 * ship. This checks the version that actually resolves onto the classpath, so a transitive downgrade
 * or a lowered catalog pin fails here. The catalog pin itself is checked by
 * scripts/tests/test_android_build_pins.py.
 */
class OkHttpCertificateBlocklistFloorTest {

    @Test
    fun resolvedOkHttpRefusesTheCompromisedIntermediates() {
        assertTrue(
            "OkHttp ${OkHttp.VERSION} predates the 5.5.1 certificate blocklist",
            compareVersions(releaseParts(OkHttp.VERSION), BLOCKLIST_FLOOR) >= 0,
        )
    }

    @Test
    fun floorComparisonRejectsTheUnpatchedRelease() {
        assertTrue(compareVersions(releaseParts("5.5.0"), BLOCKLIST_FLOOR) < 0)
        assertTrue(compareVersions(releaseParts("5.4.9"), BLOCKLIST_FLOOR) < 0)
        assertEquals(0, compareVersions(releaseParts("5.5.1"), BLOCKLIST_FLOOR))
        assertTrue(compareVersions(releaseParts("5.6.0"), BLOCKLIST_FLOOR) > 0)
        assertTrue(compareVersions(releaseParts("6.0.0-alpha.1"), BLOCKLIST_FLOOR) > 0)
    }

    private fun releaseParts(version: String): List<Int> {
        val match = Regex("""^(\d+)\.(\d+)\.(\d+)""").find(version)
            ?: error("Unrecognised OkHttp version: $version")
        return match.groupValues.drop(1).map(String::toInt)
    }

    private fun compareVersions(left: List<Int>, right: List<Int>): Int =
        left.zip(right).map { (a, b) -> a.compareTo(b) }.firstOrNull { it != 0 } ?: 0

    private companion object {
        val BLOCKLIST_FLOOR = listOf(5, 5, 1)
    }
}
