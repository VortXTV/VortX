package com.vortx.android.player.subtitles

import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import java.net.URI
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The viewer's own subtitle file (design S6, task K9): read once within the bound, told apart by its content,
 * decoded, and always handed on as plain SRT under a key made from its bytes and an address nothing can fetch.
 * The same cases as Apple's ViewerSubtitleFileTests (task A9), plus the source contract that an own file never
 * reaches the community pool.
 */
class ViewerSubtitleFileTest {
    private fun loaded(bytes: ByteArray, name: String = "movie.srt"): ViewerSubtitleFile.Result.Loaded {
        val result = ViewerSubtitleFile.load(bytes, name)
        assertTrue("expected a loaded file, got $result", result is ViewerSubtitleFile.Result.Loaded)
        return result as ViewerSubtitleFile.Result.Loaded
    }

    private fun refused(bytes: ByteArray, name: String = "movie.srt"): ViewerSubtitleFile.Failure {
        val result = ViewerSubtitleFile.load(bytes, name)
        assertTrue("expected a refusal, got $result", result is ViewerSubtitleFile.Result.Refused)
        return (result as ViewerSubtitleFile.Result.Refused).failure
    }

    private fun srtText(file: ViewerSubtitleFile.Result.Loaded) = String(file.srtBytes(), Charsets.UTF_8)

    private val srt = """
        1
        00:00:01,000 --> 00:00:02,500
        <i>Hello</i> there

        2
        00:00:03,000 --> 00:00:04,000
        {\an8}Top line
        Tom &amp; Jerry

    """.trimIndent()

    // ---- Formats, always emitted as plain SRT ---------------------------------------------------------------

    @Test fun anSrtFileIsAcceptedAndEmittedAsPlainSrt() {
        val file = loaded(srt.toByteArray())
        assertEquals(ViewerSubtitleFile.Format.SRT, file.format)
        assertEquals(listOf(TimedCue(1_000, 2_500, "Hello there"), TimedCue(3_000, 4_000, "Top line\nTom & Jerry")), file.cues)
        assertEquals(
            "1\n00:00:01,000 --> 00:00:02,500\nHello there\n\n2\n00:00:03,000 --> 00:00:04,000\nTop line\nTom &amp; Jerry\n\n",
            srtText(file),
        )
    }

    @Test fun scriptHeadingsAndDialogueInsideATimedCueStayLiteral() {
        val body = "Dialogue: left --> right\n[Events]\nDialogue: 0,0:00:10.00,0:00:12.00,Default,,0,0,0,,quoted"
        val text = "1\n00:00:01.000 --> 00:00:02.000\n$body"
        for (prefix in listOf("", "WEBVTT\n\n")) {
            val file = loaded((prefix + text).toByteArray())
            assertEquals(if (prefix.isEmpty()) ViewerSubtitleFile.Format.SRT else ViewerSubtitleFile.Format.VTT, file.format)
            assertEquals(listOf(TimedCue(1000, 2000, body)), file.cues)
        }
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused("Dialogue: left --> right".toByteArray()))
        val latin = "1\n00:00:01,000 --> 00:00:02,000\nCafé".toByteArray(Charsets.ISO_8859_1)
        assertEquals(0, latin.size % 2)
        assertEquals("Café", loaded(latin).cues.single().text)
    }

    @Test fun aWebVttFileIsAcceptedAndEmittedAsPlainSrt() {
        val vtt = """
            WEBVTT Kind: captions

            NOTE written by hand

            STYLE
            ::cue { color: red }

            00:01.000 --> 00:02.000 align:start position:10%
            <v Bob>Hi</v> <c.loud>you</c>

            second-cue
            00:00:03.500 --> 00:00:04.000
            There

        """.trimIndent()
        val file = loaded(vtt.toByteArray(), "movie.vtt")
        assertEquals(ViewerSubtitleFile.Format.VTT, file.format)
        assertEquals(listOf(TimedCue(1_000, 2_000, "Hi you"), TimedCue(3_500, 4_000, "There")), file.cues)
        assertEquals("1\n00:00:01,000 --> 00:00:02,000\nHi you\n\n2\n00:00:03,500 --> 00:00:04,000\nThere\n\n", srtText(file))
        assertFalse(srtText(file).contains("WEBVTT"))
    }

    @Test fun aWebVttFileWithoutItsHeaderIsAcceptedOnlyWhenItsNameSaysVtt() {
        // Minutes and seconds only: a timing line with hours is SRT's shape too, and SRT is read whatever the name.
        val headerless = "00:01.000 --> 00:02.000\nHi\n".toByteArray()
        assertEquals(ViewerSubtitleFile.Format.VTT, loaded(headerless, "clip.vtt").format)
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(headerless, "clip.txt"))
    }

    @Test fun anAssFileIsAcceptedSortedAndEmittedAsPlainSrt() {
        val ass = """
            [Script Info]
            ScriptType: v4.00+

            [V4+ Styles]
            Format: Name, Fontname, Fontsize, PrimaryColour
            Style: Default,Arial,48,&H00FFFFFF

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            Dialogue: 0,0:00:05.00,0:00:06.00,Default,,0,0,0,,Later, with a comma
            Dialogue: 0,0:00:01.00,0:00:02.50,Default,,0,0,0,,{\i1}Hello{\i0}\Nworld\hagain
            Comment: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,not shown
            Dialogue: 0,0:00:07.00,0:00:08.00,Default,,0,0,0,,a < b & c > d
        """.trimIndent()
        val file = loaded(ass.toByteArray(), "movie.ass")
        assertEquals(ViewerSubtitleFile.Format.ASS, file.format)
        assertEquals(
            listOf(TimedCue(1_000, 2_500, "Hello\nworld again"), TimedCue(5_000, 6_000, "Later, with a comma"),
                TimedCue(7_000, 8_000, "a < b & c > d")),
            file.cues,
        )
        assertEquals(
            "1\n00:00:01,000 --> 00:00:02,500\nHello\nworld again\n\n2\n00:00:05,000 --> 00:00:06,000\n" +
                "Later, with a comma\n\n3\n00:00:07,000 --> 00:00:08,000\na &lt; b &amp; c &gt; d\n\n",
            srtText(file),
        )
    }

    @Test fun anSsaFileIsAcceptedAsAss() {
        val ssa = "[Script Info]\nScriptType: v4.00\n\n[Events]\nFormat: Marked, Start, End, Style, Name, MarginL, " +
            "MarginR, MarginV, Effect, Text\nDialogue: Marked=0,0:00:01.00,0:00:02.00,*Default,,0000,0000,0000,,Old style\n"
        val file = loaded(ssa.toByteArray(), "old.ssa")
        assertEquals(ViewerSubtitleFile.Format.ASS, file.format)
        assertEquals(listOf(TimedCue(1_000, 2_000, "Old style")), file.cues)
    }

    @Test fun anAssFileThatNamesAnExternalFontOrPictureIsEmittedWithNoReferenceToIt() {
        val ass = """
            [Script Info]
            ScriptType: v4.00+

            [V4+ Styles]
            Format: Name, Fontname, Fontsize
            Style: Default,SecretFont,48

            [Fonts]
            fontname: secretfont_0.ttf
            M3=!N:2P0`(8D10\(T9V+FB`;0RYGVN78D`;[0@#_WQ<2&9-E4%

            [Graphics]
            filename: poster.png
            M%=!N:2P0`(8D10\(T9V+FB`;0RYGVN78D`;[0@#_WQ<2&9-E4%

            [Events]
            Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
            Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,{\fnSecretFont\fs40}Line one
            Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,{\p1}m 0 0 l 100 0 100 100 0 100{\p0}
            Dialogue: 0,0:00:05.00,0:00:06.00,Default,,0,0,0,,{\fn@poster.png}Line two
        """.trimIndent()
        val file = loaded(ass.toByteArray(), "styled.ass")
        assertEquals(listOf(TimedCue(1_000, 2_000, "Line one"), TimedCue(5_000, 6_000, "Line two")), file.cues)
        val out = srtText(file)
        for (reference in listOf("SecretFont", "secretfont", ".ttf", "poster", ".png", "[Fonts]", "[Graphics]",
            "fontname", "filename", "\\fn", "\\p", "{", "}", "m 0 0", "Style:")) {
            assertFalse("the plain file still names $reference", out.contains(reference))
        }
    }

    // ---- Untrusted markup -------------------------------------------------------------------------------------

    private fun srtLine(line: String) = "1\n00:00:01,000 --> 00:00:02,000\n$line\n"

    private fun assLine(line: String) = "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, " +
        "Effect, Text\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,$line\n"

    @Test(timeout = 60_000) fun aLineOfUnclosedTagsOrOverrideBlocksIsReadInLinearTime() {
        // A picked file is untrusted: a markup pattern that scans to the end of the line from every opener would
        // take hours on one long line of unclosed '<' or '{'. The whole line is still read; it is over the per-cue
        // bound, so only the short cue after it is kept.
        val size = 1 shl 20
        val budgetMs = 3_000L
        val after = "2\n00:00:03,000 --> 00:00:04,000\nAfter\n"
        fun timed(label: String, text: String, expected: List<TimedCue>) {
            val started = System.nanoTime()
            val file = loaded(text.toByteArray(), "long.srt")
            val elapsedMs = (System.nanoTime() - started) / 1_000_000
            assertTrue("$label took $elapsedMs ms", elapsedMs < budgetMs)
            assertEquals(label, expected, file.cues)
        }
        val kept = listOf(TimedCue(3_000, 4_000, "After"))
        timed("unclosed <", srtLine("a" + "<".repeat(size)) + "\n" + after, kept)
        timed("unclosed {\\", srtLine("a" + "{\\".repeat(size / 2)) + "\n" + after, kept)
        timed("unclosed { in ASS", assLine("a" + "{".repeat(size)) +
            "Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,After\n", kept)
    }

    @Test fun markupIsRemovedAsTheWebParserRemovesIt() {
        // The same text as webapp/src/lib/subtitleCues.ts for the same lines: a tag or block never spans another
        // opener, so an opener with no close before the next one is kept as text.
        val cases = listOf(
            srtLine("<<i>a</i> < b <b>c</b>") to "<a < b c",
            srtLine("{\\an8}x{\\i1}y{{\\b1}z") to "xy{z",
            srtLine("<b{\\i1}>x<i>{\\b1}y</i>{\\an8<z>") to "xy{\\an8",
            srtLine("a" + "<".repeat(4_000)) to "a" + "<".repeat(4_000),
            srtLine("a" + "{\\".repeat(4_000)) to "a" + "{\\".repeat(4_000),
            assLine("{\\i1}x{{\\b1}y{") to "x{y{",
            assLine("a < b {<i>} c") to "a < b  c",
            assLine("a" + "{".repeat(16_000)) to "a" + "{".repeat(16_000),
        )
        for ((text, expected) in cases) {
            assertEquals(text.take(80), listOf(TimedCue(1_000, 2_000, expected)), loaded(text.toByteArray()).cues)
        }
    }

    // ---- Refused ----------------------------------------------------------------------------------------------

    @Test fun archivesAreRefusedEvenWhenTheyHoldAStoredSubtitle() {
        val stored = byteArrayOf(0x50, 0x4B, 0x03, 0x04) + "movie.srt".toByteArray() + srt.toByteArray()
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(stored, "movie.zip"))
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(stored, "movie.srt"))
        val rar = "Rar!".toByteArray() + byteArrayOf(0x1A, 0x07, 0x00) + srt.toByteArray()
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(rar))
        val gzip = byteArrayOf(0x1F, 0x8B.toByte(), 0x08, 0x00) + srt.toByteArray()
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(gzip))
        val sevenZip = byteArrayOf(0x37, 0x7A, 0xBC.toByte(), 0xAF.toByte(), 0x27, 0x1C) + srt.toByteArray()
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(sevenZip))
    }

    @Test fun htmlIsRefusedWhateverItHolds() {
        val page = "<!DOCTYPE html>\n<html><body>\n1\n00:00:01,000 --> 00:00:02,000\nHi\n</body></html>"
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(page.toByteArray()))
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused("\n  <html><p>00:00:01,000 --> 00:00:02,000</p>".toByteArray()))
    }

    @Test fun emptyBlankAndUntimedFilesAreRefused() {
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(ByteArray(0)))
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused(" \n\r\n\t".toByteArray()))
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused("Just some notes about the film.\n".toByteArray()))
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused("WEBVTT\n\nNOTE nothing timed\n".toByteArray(), "a.vtt"))
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE,
            refused("[Script Info]\n\n[Events]\nFormat: Start, End, Text\n".toByteArray(), "a.ass"))
        // Binary data with a NUL in it is never text.
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE,
            refused(byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D), "a.png"))
        // Timing lines that never end after they start keep no cue.
        assertEquals(ViewerSubtitleFile.Failure.UNREADABLE, refused("1\n00:00:02,000 --> 00:00:01,000\nBackwards\n".toByteArray()))
    }

    @Test fun aFileOverTheBoundIsTooBigBeforeAnythingElseAndOneAtTheBoundIsRead() {
        val max = SubtitleTimingContract.VIEWER_FILE_MAX_BYTES
        assertEquals(8_388_608, max)
        assertEquals(ViewerSubtitleFile.Failure.TOO_BIG, refused(ByteArray(max + 1) { 'a'.code.toByte() }))
        // Over the bound wins over unreadable: the size is checked first.
        assertEquals(ViewerSubtitleFile.Failure.TOO_BIG, refused(ByteArray(max + 1)))
        val body = srt.toByteArray()
        val atBound = body + ByteArray(max - body.size - 1) { ' '.code.toByte() } + byteArrayOf('\n'.code.toByte())
        assertEquals(max, atBound.size)
        assertEquals(2, loaded(atBound).cues.size)
    }

    @Test fun readingStopsOneByteOverTheBound() {
        val endless = object : InputStream() {
            var served = 0
            override fun read(): Int { served += 1; return 'a'.code }
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                java.util.Arrays.fill(b, off, off + len, 'a'.code.toByte())
                served += len
                return len
            }
        }
        assertNull(ViewerSubtitleFile.readCapped(endless, maxBytes = 1_000))
        assertTrue("read ${endless.served} bytes", endless.served <= 1_001 + 8_192)
        val exact = ByteArray(1_000) { 'b'.code.toByte() }
        assertArrayEquals(exact, ViewerSubtitleFile.readCapped(ByteArrayInputStream(exact), maxBytes = 1_000))
        assertArrayEquals(ByteArray(0), ViewerSubtitleFile.readCapped(ByteArrayInputStream(ByteArray(0)), maxBytes = 1_000))
    }

    // ---- Encodings --------------------------------------------------------------------------------------------

    private val textWithAccents = "1\n00:00:01,000 --> 00:00:02,000\nÇa va? Señor, 日本 ’quote’\n"

    @Test fun utf16WithAndWithoutAByteOrderMarkIsDecoded() {
        val expected = listOf(TimedCue(1_000, 2_000, "Ça va? Señor, 日本 ’quote’"))
        val le = byteArrayOf(0xFF.toByte(), 0xFE.toByte()) + textWithAccents.toByteArray(Charsets.UTF_16LE)
        val be = byteArrayOf(0xFE.toByte(), 0xFF.toByte()) + textWithAccents.toByteArray(Charsets.UTF_16BE)
        assertEquals(expected, loaded(le).cues)
        assertEquals(expected, loaded(be).cues)
        assertEquals(expected, loaded(textWithAccents.toByteArray(Charsets.UTF_16LE)).cues)
        assertEquals(expected, loaded(textWithAccents.toByteArray(Charsets.UTF_16BE)).cues)
        // The emitted file is always UTF-8.
        assertTrue(srtText(loaded(le)).contains("Ça va? Señor, 日本 ’quote’"))
    }

    @Test fun utf8WithAByteOrderMarkAndLatin1AreDecoded() {
        val bom = byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte()) + textWithAccents.toByteArray()
        assertEquals("Ça va? Señor, 日本 ’quote’", loaded(bom).cues.single().text)
        val latin1 = "1\n00:00:01,000 --> 00:00:02,000\nCafé crème, Señor\n".toByteArray(Charsets.ISO_8859_1)
        assertEquals("Café crème, Señor", loaded(latin1).cues.single().text)
        assertArrayEquals("Café crème, Señor".toByteArray(Charsets.UTF_8),
            srtText(loaded(latin1)).lines()[2].toByteArray(Charsets.UTF_8))
    }

    // ---- Identity and key -------------------------------------------------------------------------------------

    @Test fun theIdentityIsAnAddressOnTheReservedInvalidDomainThatHoldsNothingOfTheName() {
        val file = loaded(srt.toByteArray(), "Private Holiday Video.srt")
        val uri = URI(file.identityUrl)
        assertEquals("https", uri.scheme)
        assertNotNull(uri.host)
        assertTrue(uri.host, uri.host.endsWith(".invalid"))
        assertFalse(file.identityUrl.contains("Private", ignoreCase = true))
        assertFalse(file.identityUrl.contains("Holiday", ignoreCase = true))
        assertFalse(file.subtitleKey.contains("Holiday", ignoreCase = true))
    }

    @Test fun theSameBytesGiveTheSameKeyWhateverTheNameAndOtherBytesAnother() {
        val first = loaded(srt.toByteArray(), "a.srt")
        val again = loaded(srt.toByteArray(), "renamed copy.srt")
        assertEquals(first.subtitleKey, again.subtitleKey)
        assertEquals(first.identityUrl, again.identityUrl)
        assertTrue(first.subtitleKey.startsWith(SubtitleTimingContract.SUBTITLE_KEY_FILE))
        assertEquals(SubtitleTimingMemory.fileSubtitleKey(srt.toByteArray()), first.subtitleKey)
        val other = loaded((srt + "\n3\n00:00:09,000 --> 00:00:10,000\nMore\n").toByteArray(), "a.srt")
        assertNotEquals(first.subtitleKey, other.subtitleKey)
        assertNotEquals(first.identityUrl, other.identityUrl)
    }

    @Test fun theTitleIsTheCleanedFileNameOrTheFormatName() {
        assertEquals("Movie (2020).en.srt", loaded(srt.toByteArray(), "  Movie‮ (2020)\u0007.en.srt\n").title)
        assertEquals("SRT", loaded(srt.toByteArray(), " ‏ ").title)
        val long = "x".repeat(200) + ".srt"
        assertEquals(80, loaded(srt.toByteArray(), long).title.length)
        assertEquals("a b.srt", loaded(srt.toByteArray(), "a \t\n b.srt").title)
    }

    // ---- Source contract: an own file never reaches the community pool -----------------------------------------

    @Test fun ownFileIdsNeverReachTheCommunityPool() {
        val pool = source("src/main/kotlin/com/vortx/android/player/subtitles/SubtitlePoolClient.kt")
        for (name in listOf("ViewerSubtitleFile", "SUBTITLE_KEY_FILE", "fileSubtitleKey", "\"file:", "ownSubtitle")) {
            assertFalse("the pool client names $name", pool.contains(name))
        }
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        // The own-file paths of the player: picking it from its row, adding a picked file and mounting it.
        assertTrue(screen.contains("onSelectOwnSubtitleFile = { file -> selectOwnSubtitleFile(file) }"))
        for (start in listOf("fun selectOwnSubtitleFile(", "fun addOwnSubtitleFile(", "suspend fun mountOwnSubtitleFileRaw(",
            "private fun readOwnSubtitleFile(")) {
            assertTrue("missing $start", screen.contains(start))
            val body = screen.substringAfter(start).take(2_400).substringBefore("\n    fun ").substringBefore("\n    suspend fun ")
            for (pooled in listOf("SubtitlePoolClient", "rememberSeriesSubtitle", "pooledSubtitles", "MoatConsent")) {
                assertFalse("$start reaches $pooled", body.contains(pooled))
            }
        }
        // The third admitted kind: an own file is mounted as FILE under its own key, never as a pool or add-on entry.
        val admit = screen.substringAfter("fun mountAddonSubtitle(").substringBefore("val preparationCancelled")
        assertTrue(admit.contains("SubtitleKind.FILE"))
        assertTrue(admit.contains("ownFile.subtitleKey"))
        // Nothing on Android ever posts a hand delay or uploads a file to the pool.
        val main = listOf(File("src/main/kotlin"), File("app/src/main/kotlin"), File("android/app/src/main/kotlin"))
            .first(File::isDirectory)
        main.walkTopDown().filter { it.isFile && it.extension == "kt" }.forEach { file ->
            val text = file.readText()
            assertFalse(file.name, text.contains("SubtitlePoolClient.upload("))
            assertFalse(file.name, text.contains("SubtitlePoolClient.postOffset("))
        }
        // The "only my languages" filter runs over add-on rows only; an own file is never handed to it.
        val filtered = screen.substringAfter("TrackSelector.keepingPreferredSubtitleLanguages(").substringBefore(")")
        assertFalse(filtered.contains("own", ignoreCase = true))
    }

    @Test fun thePickerRowIsShownOnlyWhenAPickerCanAnswerAndTvShowsTheInformationRowInstead() {
        val screen = source("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt")
        assertTrue(screen.contains("ActivityResultContracts.OpenDocument()"))
        assertTrue(screen.contains("addCategory(Intent.CATEGORY_OPENABLE)"))
        // Opening the picker is not the viewer leaving the player: it never sends the player to picture-in-picture.
        assertTrue(screen.contains("addFlags(Intent.FLAG_ACTIVITY_NO_USER_ACTION)"))
        // The row is offered only when the very intent the picker launches resolves on this device.
        val opener = screen.substringAfter("private object OpenableSubtitleDocument").substringBefore("private fun canPickSubtitleDocument")
        assertTrue(opener.contains(".requireDocumentPicker(context)"))
        assertTrue(screen.contains("OpenableSubtitleDocument.createIntent(context, arrayOf(\"*/*\"))"))
        assertTrue(screen.contains("rememberLauncherForActivityResult(OpenableSubtitleDocument)"))
        assertTrue(screen.contains("onAddSubtitleFile = if (ownSubtitlePickerAvailable)"))
        assertTrue(screen.contains("ViewerSubtitleFile.readCapped("))
        val chrome = source("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt")
        val list = chrome.substringAfter("addonSubtitles.forEach { sub ->").substringBefore("if (secondarySubtitleAvailable")
        assertTrue(list.contains("ownSubtitleFiles.forEach { file ->"))
        assertTrue(list.contains("if (onAddSubtitleFile != null)"))
        assertTrue(list.contains("else if (isTvPlayer)"))
        assertTrue(list.contains("subtitleTimingStrings.addFile"))
        assertTrue(list.contains("subtitleTimingStrings.ownFilesTv"))
        val manifest = source("src/main/AndroidManifest.xml")
        assertTrue(manifest.contains("<action android:name=\"android.intent.action.OPEN_DOCUMENT\" />"))
    }

    private fun source(relative: String): String =
        listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Could not find actual $relative")
}
