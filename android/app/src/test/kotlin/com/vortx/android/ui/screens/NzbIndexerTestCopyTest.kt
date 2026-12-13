package com.vortx.android.ui.screens

import com.vortx.android.R
import com.vortx.android.nzb.NzbIndexerCapabilities
import com.vortx.android.nzb.NzbIndexerClientCapsTest
import com.vortx.android.nzb.NzbIndexerRefusal
import com.vortx.android.nzb.NzbIndexerTestOutcome
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Test button's words on Android phone and TV match Apple's exactly: every line of the shared fixture's copy
 * is its string resource in res/values/strings_usenet_test.xml, and every outcome shows its own line. Also checks
 * that the phone and TV settings routes really pass the test, which they never did before.
 */
class NzbIndexerTestCopyTest {
    private val copy = JSONObject(NzbIndexerClientCapsTest.fixtureFile().readText()).getJSONObject("copy")
    private val resources = Regex("""<string name="(usenet_test_[a-z_]+)"[^>]*>(.*?)</string>""", RegexOption.DOT_MATCHES_ALL)
        .findAll(source("src/main/res/values/strings_usenet_test.xml"))
        .associate { it.groupValues[1] to unescape(it.groupValues[2]) }

    @Test fun everyFixtureLineIsItsExactStringResource() {
        val keys = copy.keys().asSequence().toList()
        for (key in keys) {
            val text = resources[resourceName(key)] ?: error("missing string ${resourceName(key)}")
            val placeholder = when (key) {
                "searchRefused", "refusedOther" -> "{code}"
                "serverTrouble", "unexpectedAnswer", "blocked" -> "{status}"
                else -> "{seconds}"
            }
            assertEquals(key, copy.getString(key), text.replace("%1\$d", placeholder).replace("%1\$s", placeholder))
        }
        assertEquals("no string without a fixture line", keys.map(::resourceName).toSet(), resources.keys)
        resources.values.forEach { assertFalse("no long dashes: $it", it.contains('\u2014') || it.contains('\u2013')) }
    }

    @Test fun everyOutcomeShowsItsOwnLine() {
        val both = NzbIndexerCapabilities(movieSearch = true, tvSearch = true)
        val outcomes = listOf(
            NzbIndexerTestOutcome.Working(both), NzbIndexerTestOutcome.SearchRefused(201, both),
            NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.Key), NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.Suspended),
            NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.NotAllowed), NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.ApiDisabled),
            NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.RequestLimit), NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.DownloadLimit),
            NzbIndexerTestOutcome.Refused(NzbIndexerRefusal.Other(900)), NzbIndexerTestOutcome.NotNewznab,
            NzbIndexerTestOutcome.ServerTrouble(502), NzbIndexerTestOutcome.UnexpectedAnswer(418), NzbIndexerTestOutcome.Blocked(403),
            NzbIndexerTestOutcome.Unreachable, NzbIndexerTestOutcome.TimedOut, NzbIndexerTestOutcome.Insecure,
            NzbIndexerTestOutcome.Redirected, NzbIndexerTestOutcome.InvalidAddress, NzbIndexerTestOutcome.MissingKey,
            NzbIndexerTestOutcome.SavedKeyOtherSite, NzbIndexerTestOutcome.ProfileChanged,
        )
        for (outcome in outcomes) {
            assertEquals(outcome.key, stringId(resourceName(outcome.key)), NzbIndexerTestCopy.headline(outcome))
            assertEquals("${outcome.key} arguments", listOfNotNull(outcome.code, outcome.status), NzbIndexerTestCopy.headlineArgs(outcome).toList())
            assertEquals("${outcome.key} success", outcome.key == "working", outcome.isSuccess)
        }
        assertEquals("every outcome line is used", copy.keys().asSequence().filterNot {
            it.startsWith("capabilities") || it in setOf("timeTaken", "button", "running", "hint", "note")
        }.toSet(), outcomes.map { it.key }.toSet())
        mapOf(
            NzbIndexerCapabilities(true, true) to "capabilitiesBoth", NzbIndexerCapabilities(true, false) to "capabilitiesMovieOnly",
            NzbIndexerCapabilities(false, true) to "capabilitiesTvOnly", NzbIndexerCapabilities(false, false) to "capabilitiesNeither",
        ).forEach { (capabilities, key) -> assertEquals(key, stringId(resourceName(key)), NzbIndexerTestCopy.capabilities(capabilities)) }
    }

    @Test fun phoneAndTvSettingsPassTheTestAndTheEditorShowsIt() {
        val configured = source("src/main/kotlin/com/vortx/android/ui/screens/ConfiguredUsenetSettings.kt")
        assertTrue("the configured screen passes a revision-bound test", configured.contains("testIndexer = { draft, typedKey, scope, revision ->"))
        assertTrue("the shared rule picks the key", configured.contains("NzbIndexerConnectionTest.start("))
        assertTrue("a changed account or profile stops the test", configured.contains("store.isCurrent(scope)"))
        assertTrue("a blank key tests the saved key from the displayed revision", configured.contains("store.keyFor(draft.id, scope, revision)"))
        assertTrue("each test request rechecks the displayed revision", configured.contains("nzbReadMatchesRevision(store.read(scope), revision)"))
        assertTrue(configured.contains("NzbIndexerConnectionTest()"))
        assertTrue(source("src/main/kotlin/com/vortx/android/ui/VortXApp.kt").contains("ConfiguredNzbIndexerSettingsScreen("))
        assertTrue(source("src/main/kotlin/com/vortx/android/ui/tv/TvSettingsScreen.kt").contains("ConfiguredNzbIndexerSettingsScreen("))
        val editor = source("src/main/kotlin/com/vortx/android/ui/screens/NzbIndexerSettingsScreen.kt")
        assertFalse("the old pass or fail wording is gone", editor.contains("Connection succeeded") || editor.contains("Connection failed"))
        assertTrue(editor.contains("R.string.usenet_test_button"))
        assertTrue(editor.contains("NzbIndexerTestResult("))
        val result = source("src/main/kotlin/com/vortx/android/ui/screens/NzbIndexerTestResult.kt")
        assertTrue("TalkBack hears the result when it arrives", result.contains("liveRegion = LiveRegionMode.Polite"))
        assertTrue("Android TV can focus the result", result.contains(".focusable()"))
    }

    /**
     * Material3's AlertDialog gives its body a bounded box and never scrolls it, so on a 960x540 Android TV screen
     * the result row (added at the very bottom) fell below the dialog's edge where nobody could reach it. Unit tests
     * here cannot lay out a dialog (no device and no Robolectric), so this pins the structure that keeps the result
     * in sight: a scrolling body, the result directly under the Test button, an arriving result scrolled into view,
     * and a visible highlight whenever D-pad focus lands on it.
     */
    @Test fun theEditorKeepsTheResultInSightOnASmallTvScreen() {
        val editor = source("src/main/kotlin/com/vortx/android/ui/screens/NzbIndexerSettingsScreen.kt")
            .substringAfter("private fun NzbIndexerEditor(")
        val firstColumn = editor.substringAfter("text = {").lines().map(String::trim).filterNot { it.startsWith("//") }
            .joinToString(" ").substringBefore(") {").trim()
        assertTrue("the editor's body is a scrolling column: $firstColumn",
            firstColumn.startsWith("Column(") && firstColumn.contains(".verticalScroll(rememberScrollState())"))
        val button = editor.indexOf("OutlinedButton(")
        val result = editor.indexOf("NzbIndexerTestResult(")
        val note = editor.indexOf("R.string.usenet_test_note")
        assertTrue("the result sits directly under the Test button, above the note", button in 0 until result && result < note)
        assertTrue("an arriving result is scrolled into view",
            editor.contains(".bringIntoViewRequester(resultAnchor)") && editor.contains("resultAnchor.bringIntoView()"))
        val row = source("src/main/kotlin/com/vortx/android/ui/screens/NzbIndexerTestResult.kt")
        val focusWatch = row.indexOf(".onFocusChanged")
        assertTrue("a focused result shows a highlight", focusWatch >= 0 && row.contains(".border("))
        assertTrue("the highlight watches the result's own focus stop", focusWatch < row.indexOf(".focusable()"))
    }

    private fun resourceName(key: String) = "usenet_test_" + key.replace(Regex("([A-Z])")) { "_" + it.value.lowercase() }
    private fun stringId(name: String): Int = R.string::class.java.getField(name).getInt(null)
    private fun unescape(raw: String) = raw.trim().replace("\\'", "'").replace("\\\"", "\"").replace("&amp;", "&").replace("&lt;", "<")

    private fun source(relative: String): String {
        val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        return generateSequence(start) { it.parentFile }
            .flatMap { sequenceOf(File(it, relative), File(it, "android/app/$relative"), File(it, "app/$relative")) }
            .firstOrNull(File::isFile)?.readText() ?: error("$relative is unavailable")
    }
}
