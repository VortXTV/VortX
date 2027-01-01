package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleTimingFixtures
import com.vortx.android.player.subtitles.SubtitleTimingFixtures.keyNames
import com.vortx.android.player.subtitles.SubtitleTimingNotice
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleTimingStatus
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The S1 surface on Android (design 5.10, task K6), read from the maintained sources: the contract copy in the
 * string resources, the chrome's use of it, the list rows and the notice. No Compose or player runs here.
 */
class SubtitleTimingChromeContractTest {
    private val contract = JSONObject(SubtitleTimingFixtures.file("subtitle-timing-contract.json").readText())
    private val copy = contract.getJSONObject("copy")
    /** strings.xml, plus the line search words kept in a resource file of their own. */
    private val strings = source("src/main/res/values/strings.xml") + source("src/main/res/values/strings_subtitle_line_search.xml")
    private val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
    private val timingChrome = source("src/main/kotlin/com/vortx/android/player/SubtitleTimingChrome.kt")
    private val earBar = source("src/main/kotlin/com/vortx/android/player/SubtitleEarTimingBar.kt")

    /** The roles the surface draws (S1, the S3 tools and the S6 TV information row); the setting comes later. */
    private val surfaceRoles = setOf("notice", "status", "stepLabel", "badge", "header", "tool", "info")

    @Test fun everyContractStringHasItsExactTextInTheStringResources() {
        val resources = Regex("""<string name="(subtitle_timing_[a-z0-9_]+)"[^>]*>(.*?)</string>""")
            .findAll(strings).associate { it.groupValues[1] to unescape(it.groupValues[2]) }
        for (id in copy.keyNames()) {
            val entry = copy.getJSONObject(id)
            assertEquals(id, entry.getString("text"), resources[resourceName(id)])
            if (entry.has("detail")) assertEquals("$id detail", entry.getString("detail"), resources[resourceName("${id}_DETAIL")])
        }
    }

    @Test fun everySurfaceStringIdIsReferencedByTheChrome() {
        val surface = chrome + timingChrome + earBar
        // R_RATIO_OFF is the frame rate list's first choice (S2); R_ADD_FILE ends the subtitle list (S6).
        val ids = copy.keyNames().filter { id ->
            copy.getJSONObject(id).getString("role") in surfaceRoles || SubtitleTimingRow.entries.any { it.name == id } ||
                id == "R_RATIO_OFF" || id == "R_ADD_FILE"
        }
        assertTrue(ids.size >= SubtitleTimingNotice.entries.size + SubtitleTimingStatus.entries.size + SubtitleTimingRow.entries.size + 2)
        for (id in ids) {
            assertTrue("$id is not drawn from its resource", surface.contains("R.string.${resourceName(id)}"))
            if (copy.getJSONObject(id).has("detail")) {
                assertTrue("$id detail is not drawn from its resource", surface.contains("R.string.${resourceName("${id}_DETAIL")}"))
            }
        }
        // Every machine copy value maps to its own resource, so a new id cannot fall back to the contract text.
        for (value in SubtitleTimingNotice.entries + SubtitleTimingStatus.entries + SubtitleTimingRow.entries) {
            val name = (value as Enum<*>).name
            assertTrue("$name has no mapping", timingChrome.contains("$name -> R.string.${resourceName(name)}"))
        }
    }

    @Test fun theOldSubtitleSyncLinesAreGoneAndTheAudioSyncRowsStay() {
        val removed = "Sync unavailable. External subtitles only."
        assertFalse(strings.contains(removed))
        assertFalse(chrome.contains(removed))
        for (name in listOf("player_subtitle_sync_unavailable", "player_subtitle_sync\"", "player_subtitle_reset_sync",
            "player_subtitle_earlier_half", "player_subtitle_later_half", "player_subtitle_earlier_fine", "player_subtitle_later_fine")) {
            assertFalse("$name must be replaced by the contract copy", strings.contains("name=\"$name"))
        }
        assertFalse(chrome.contains("copy.unavailable"))
        // The audio delay section keeps its own header and reset row.
        val audio = chrome.substringAfter("private fun audioSyncOptions(").substringBefore("\n}\n")
        assertTrue(audio.contains("SheetOption(\"Sync\", false, enabled = false, isHeader = true)"))
        val reset = audio.substringAfter("if (delaySeconds != 0.0) {", "").substringBefore("\n        }")
        assertTrue(reset.contains("SheetOption(\"Reset sync\", false, dismissOnPick = false,"))
        assertTrue(reset.contains("delayRow = DelayRow.RESET) { onAdjust(-delaySeconds) }"))
        // Never built in this wave: no negative mark, message or switch.
        for (text in listOf("May not fit", "may not fit", "Switched to a subtitle")) {
            assertFalse(text, strings.contains(text) || chrome.contains(text) || timingChrome.contains(text))
        }
    }

    @Test fun theTimingPageIsAStatusRowUnderTheTimingHeaderThenTheRowsFromTheMachine() {
        val page = chrome.substringAfter("private fun subtitleSettingsOptions(").substringBefore("SubtitleStyle.fonts.forEach")
        assertTrue(page.contains("SheetOption(copy.timing, false, enabled = false, isHeader = true)"))
        assertTrue(page.contains("timing.statusRows.forEach"))
        assertTrue(page.contains("enabled = false, isStatus = true"))
        assertTrue(page.contains("timing.rows.forEach"))
        assertTrue(page.contains("onTimingRow(row)"))
        assertFalse(page.contains("onAdjust("))
        // The step rows show the viewer's own value, not the player delay.
        assertTrue(page.contains("formatDelay(timing.handSeconds)"))
    }

    @Test fun addOnCommunityAndOwnFileRowsCanShowSelectedAndOnlyTheFitsBadge() {
        // The subtitle rows only: the add row and the TV information row that end the list are not subtitles.
        val list = chrome.substringAfter("addonSubtitles.forEach { sub ->").substringBefore("if (onAddSubtitleFile != null)")
        assertFalse(list.contains("selected = false"))
        assertEquals(3, Regex("""selected = subtitleTiming\.isActive\(""").findAll(list).count())
        assertEquals(3, Regex("""detail = subtitleTiming\.fitsBadge\(""").findAll(list).count())
        assertTrue(list.contains("val key = StreamSubtitleChoices.timingKey(sub)"))
        val row = list.substringBefore("pooledSubtitles.forEach")
        assertTrue(row.contains("selected = subtitleTiming.isActive(key)"))
        assertTrue(row.contains("detail = subtitleTiming.fitsBadge(key, subtitleTimingStrings.fitsBadge)"))
        assertTrue(list.contains("SubtitleTimingMemory.poolSubtitleKey(sub.id.toString())"))
        assertTrue(list.contains("subtitleTiming.isActive(file.subtitleKey)"))
        assertTrue(timingChrome.contains("R.string.subtitle_timing_b_fits"))
    }

    @Test fun theLinePickerSearchesItsLinesAndKeepsTheTvFocusTrap() {
        val sheet = chrome.substringAfter("private fun SubtitleLinePickerSheet(").substringBefore("\n}\n")
        assertTrue("the sheet keeps the TV focus trap", "tvOverlayFocusTrapModifier(isTvPlayer)" in sheet)
        assertTrue("a search box over the lines", "OutlinedTextField(" in sheet)
        // The rows are the picker's own (SubtitleLinePickerRowsTest checks what they hold): the sheet draws them,
        // marks and focuses the one they name, and says so when they find nothing.
        assertTrue("the rows come from the picker's search", "picker.rows(query, selected)" in sheet)
        assertTrue("the list draws those rows", "itemsIndexed(rows.shown," in sheet)
        assertFalse("never every line under a search", "itemsIndexed(lines" in sheet)
        assertTrue("the marked row is the one the rows name", "line.index == rows.focus" in sheet)
        assertTrue("focus goes to that row", "position == rows.focusPosition" in sheet)
        assertTrue("a search with no match is the rows' to say", "if (rows.findsNothing)" in sheet)
        // A remote is one press from the search wherever its focus is: Left from any line.
        assertTrue("the search box can take focus", "modifier = Modifier.fillMaxWidth().focusRequester(searchFocus)" in sheet)
        assertTrue("Left from a line goes to the search box", "focusProperties { left = searchFocus }" in sheet)
        assertTrue("the box is named by its prompt", "strings.lineSearch" in sheet)
        assertTrue("the clear control is named for TalkBack", "contentDescription = strings.lineSearchClear" in sheet)
        assertTrue("a search with no match says so", "strings.lineNoMatch" in sheet)
        assertTrue("TalkBack hears that nothing matches", "LiveRegionMode.Polite" in sheet)
        assertTrue("the search survives a rotation", "rememberSaveable" in sheet)
        assertTrue("Back clears a search before it closes the sheet",
            Regex("""BackHandler\s*\{\s*if \(query""").containsMatchIn(sheet))
        assertTrue("names and made-up words are never corrected", "autoCorrectEnabled = false" in sheet)
        for (id in listOf("T_LINE_SEARCH", "T_LINE_SEARCH_CLEAR", "T_LINE_NO_MATCH")) {
            assertTrue("$id is read from its resource", "R.string.${resourceName(id)}" in timingChrome)
        }
    }

    @Test fun theNoticeIsOnePillOverThePictureAndNeverADialog() {
        val pill = timingChrome.substringAfter("internal fun SubtitleTimingNoticePill(")
        // A system toast is named by its API; the shared toast-style glass is an ordinary modifier.
        for (modal in listOf("Dialog(", "AlertDialog", "Popup(", "Toast.makeText", "android.widget.Toast", "Snackbar",
            "ModalBottomSheet")) {
            assertFalse(modal, pill.contains(modal))
        }
        assertTrue(pill.contains("liveRegion = LiveRegionMode.Polite"))
        assertTrue(pill.contains("SubtitleTimingContract.NOTICE_SECONDS"))
        // Drawn once, outside the controls that auto-hide.
        assertEquals(1, Regex("""SubtitleTimingNoticePill\(""").findAll(chrome).count())
        val beforePill = chrome.substringBefore("SubtitleTimingNoticePill(")
        assertTrue(beforePill.substringAfterLast("if (controlsVisible)").contains("TransportBar("))
    }

    private fun resourceName(id: String) = "subtitle_timing_${id.lowercase()}"

    /** The Android resource text the viewer sees: outer quotes removed and escapes resolved. */
    private fun unescape(raw: String): String {
        val unquoted = if (raw.length >= 2 && raw.startsWith('"') && raw.endsWith('"')) raw.substring(1, raw.length - 1) else raw
        return unquoted.replace("\\'", "'").replace("\\\"", "\"").replace("&amp;", "&").replace("&lt;", "<")
    }

    private fun source(relative: String): String =
        listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Could not find actual $relative")
}
