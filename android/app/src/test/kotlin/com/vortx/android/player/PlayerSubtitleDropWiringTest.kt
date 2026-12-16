package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The player surface on an Android phone or tablet takes a subtitle file dropped from another app and hands it to
 * the same document import the subtitle list's Add subtitle file row uses (design S6). Real host-source joins, not
 * Compose or framework execution.
 */
class PlayerSubtitleDropWiringTest {
    private val screen = source("PlayerScreen.kt")
    private val drop = source("PlayerSubtitleDrop.kt")

    @Test fun `the whole player is the drop target on phone and tablet only`() {
        val layer = screen.substringAfter("SubtitleFileDropLayer(").substringBefore("emberAccent = emberAccent)")
        listOf("!isTvPlayer", "!currentPlayable.isTrailer", "!pip.isInPip", "!controlsLocked", "!stillWatchingPrompt")
            .forEach { assertTrue("drop enabled without $it", layer.contains(it)) }
        assertTrue(layer.contains("activity = hostActivity, onDropped = importOwnSubtitleFile"))
        assertEquals(1, Regex(Regex.escape("SubtitleFileDropLayer(")).findAll(screen).count())
        // Drawn inside the player's own box, after the video and its tap layer, with no pointer input of its own.
        val body = drop.substringAfter("internal fun BoxScope.SubtitleFileDropLayer(").substringBefore("\n}\n")
        assertTrue(body.contains("Box(Modifier.matchParentSize().subtitleFileDrop(target, enabled))"))
        assertTrue(body.contains("SubtitleFileDropHint(visible = enabled && target.hovering, emberAccent = emberAccent)"))
        assertFalse(body.contains("pointerInput"))
        val modifier = drop.substringAfter("internal fun Modifier.subtitleFileDrop(").substringBefore("\n\n")
        assertTrue(modifier.contains("if (!enabled) this else dragAndDropTarget("))
        assertTrue(modifier.contains("SubtitleFileDrop.mayCarry(event.mimeTypes())"))
    }

    @Test fun `a multi-track import asks before it changes any row or mount`() {
        val add = screen.substringAfter("fun addOwnSubtitleFile(document: OwnSubtitleDocument) {")
            .substringBefore("val ownSubtitleFilePicker")
        val choose = add.indexOf("is ViewerSubtitleFile.Result.Choices -> subtitleImports.choose(request, result)")
        val confirm = add.indexOf("if (!current()) return@launch", choose)
        val rows = add.indexOf("ownSubtitleFiles =")
        assertTrue(choose >= 0 && confirm > choose && rows > confirm && add.indexOf("selectOwnSubtitleFile(file)") > rows)
        assertTrue(add.contains("subtitleImports.current(request, engine::isSubtitleSelectionCurrent)"))
        val picker = source("PlayerChrome.kt").substringAfter("private fun SubtitleFileTrackPicker(")
            .substringBefore("private fun ControlSelectionSheet(")
        assertTrue(picker.contains("stringResource(R.string.subtitle_sami_choose_track)"))
        assertTrue(picker.contains("prompt.tracks.map { track ->"))
        assertTrue(picker.contains("imports.answer(prompt, track)"))
        assertTrue(picker.contains("imports.answer(prompt, null)"))
    }

    @Test fun `a drop and a picked file share one document import`() {
        val add = screen.substringAfter("fun addOwnSubtitleFile(document: OwnSubtitleDocument) {")
            .substringBefore("val ownSubtitleFilePicker")
        assertTrue(add.contains("document.read(resolver) { uri -> readOwnSubtitleFile(resolver, uri) }"))
        assertTrue(add.contains("} ?: return@launch"))
        assertTrue(add.contains("selectOwnSubtitleFile(file)"))
        assertTrue("a document whose read never ran still gives its grant back",
            add.contains("}.invokeOnCompletion { document.release() }"))
        assertTrue(screen.contains(
            "val importOwnSubtitleFile: (OwnSubtitleDocument) -> Unit = { document -> addOwnSubtitleFile(document) }"))
        val picker = screen.substringAfter("val ownSubtitleFilePicker = rememberLauncherForActivityResult(")
            .substringBefore("fun openOwnSubtitlePicker()")
        assertTrue(picker.contains("if (uri != null) importOwnSubtitleFile(PickedSubtitleFile(uri))"))
        val importCalls = Regex(Regex.escape("addOwnSubtitleFile(")).findAll(screen).count() - 1
        assertEquals("one call site of the import", 1, importCalls)
    }

    @Test fun `another app's document is read under the drop's grant, released once read`() {
        val onDrop = drop.substringAfter("override fun onDrop(event: DragAndDropEvent): Boolean {").substringBefore("\n    }\n")
        val candidates = onDrop.indexOf("SubtitleFileDrop.candidates(")
        val grant = onDrop.indexOf("requestDragAndDropPermissions(drag)")
        assertTrue("the grant is asked for during the drop, only for shared documents", candidates in 0 until grant)
        val read = drop.substringAfter("class DroppedSubtitleFile(").substringAfter("override fun read(")
            .substringBefore("override fun release()")
        assertTrue(read.contains("SubtitleFileDrop.readFirst(uris,"))
        assertTrue(read.contains("release = ::release"))
        val release = drop.substringAfter("override fun release() {").substringBefore("\n    }\n")
        assertTrue("a grant is released exactly once", release.contains("released.compareAndSet(false, true)"))
        assertFalse("nothing is fetched", drop.contains("http"))
    }

    @Test fun `the drop hint shows only while a file hovers, and is announced`() {
        val hint = drop.substringAfter("internal fun BoxScope.SubtitleFileDropHint(").substringBefore("\n}\n")
        assertTrue(hint.contains("liveRegion = LiveRegionMode.Polite"))
        assertTrue(hint.contains("stringResource(R.string.subtitle_drop_hint)"))
        val strings = File("src/main/res/values/strings_subtitle_drop.xml").readText()
        assertTrue(strings.contains("<string name=\"subtitle_drop_hint\">Drop to add this subtitle file</string>"))
    }

    private fun source(name: String) = File("src/main/kotlin/com/vortx/android/player/$name").readText()
}
