package com.vortx.android.player.subtitles

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SamiSubtitleTest {
    private val bilingual = """
        <SAMI>
          <HEAD><TITLE>Example</TITLE><STYLE TYPE="text/css"><!--
            P { font-size: 14pt; }
            .ENCC { Name: English; lang: en-US; SAMIType: CC; }
            .KRCC { Name: Korean; lang: ko-KR; SAMIType: CC; }
          --></STYLE></HEAD>
          <BODY>
            <SYNC Start=100><P Class=ENCC>Hello<BR>world<P Class='KRCC'>안녕
            <SYNC Start=750><P Class=encc>&nbsp;
            <SYNC Start="900"><P Class="KRCC">다음</P>
            <SYNC Start=1750><P Class=KRCC>&#160;
          </BODY>
        </SAMI>
    """.trimIndent()

    private fun choices(file: String, name: String = "episode.smi") =
        (ViewerSubtitleFile.load(file.toByteArray(), name) as ViewerSubtitleFile.Result.Choices).tracks

    private fun body(cues: String) = "<sami><body>$cues</body></sami>"

    private fun refused(file: String) {
        assertTrue(ViewerSubtitleFile.load(file.toByteArray(), "bad.sami") is ViewerSubtitleFile.Result.Refused)
    }

    @Test fun bilingualFileOffersAChoice() {
        val (english, korean) = choices(bilingual)
        assertTrue(english.title.contains("ENCC"))
        assertTrue(korean.title.contains("KRCC"))
        assertEquals(ViewerSubtitleFile.Format.SAMI, english.format)
        assertEquals(listOf(TimedCue(100, 750, "Hello\nworld")), english.cues)
        assertEquals(listOf(TimedCue(100, 900, "안녕"), TimedCue(900, 1750, "다음")), korean.cues)
        assertFalse(english.srtBytes().decodeToString().contains("안녕"))
        assertFalse(korean.srtBytes().decodeToString().contains("Hello"))
        assertFalse(english.toString().contains("episode"))
        assertFalse(english.toString().contains("Hello"))
    }

    @Test fun identicalWordsAndLanguageStillHaveDistinctStableOffsetsAfterRename() {
        val file = bilingual.replace("KRCC", "ENSDH").replace("ko-KR", "en-US").replace("Korean", "English")
            .replace("안녕", "Hello<BR>world").replace("<P Class=encc>&nbsp;", "<P Class=encc>&nbsp;<P Class=ENSDH>&nbsp;")
            .substringBefore("<SYNC Start=\"900\"") + "</BODY></SAMI>"
        val tracks = choices(file)
        assertEquals(2, tracks.size)
        assertEquals(tracks.first().cues, tracks.last().cues)
        assertNotEquals(tracks.first().title, tracks.last().title)
        assertNotEquals(tracks.first().identityUrl, tracks.last().identityUrl)
        val offsets = tracks.mapIndexed { index, track ->
            SubtitleTimingMemory.timingKey("movie:tt1234", track.subtitleKey)!! to (index + 1) * 100
        }.toMap()
        assertEquals(2, offsets.size)
        assertEquals(listOf(100, 200), choices(file, "renamed.SAMI").map {
            assertTrue(it.identityUrl.endsWith(".viewer-file.invalid/"))
            assertFalse(it.identityUrl.contains("renamed"))
            offsets[SubtitleTimingMemory.timingKey("movie:tt1234", it.subtitleKey)]
        })
        assertNotEquals(tracks.first().subtitleKey, choices(file.replace("Hello", "Hi")).first().subtitleKey)
    }

    @Test fun utf16SingleTrackStripsFormattingAndEscapesPlainText() {
        val file = body("<sync start='0'><p><i>A &amp; B</i><br/>你好 &lt;tag&gt;<sync start=1200><p>&#xA0;")
        val track = ViewerSubtitleFile.load(file.toByteArray(Charsets.UTF_16), "example.SMI") as ViewerSubtitleFile.Result.Loaded
        assertEquals(listOf(TimedCue(0, 1200, "A & B\n你好 <tag>")), track.cues)
        assertEquals("1\n00:00:00,000 --> 00:00:01,200\nA &amp; B\n你好 &lt;tag&gt;\n\n", track.srtBytes().decodeToString())
    }

    @Test fun unnamedOrEmptyClassesCannotCreateAmbiguousChoices() {
        val file = body("<SYNC Start=50><P Class=Blank>&nbsp;<P Class=Actual>A<SYNC Start=100><P Class=Actual></P>")
        val track = ViewerSubtitleFile.load(file.toByteArray(), "one.smi") as ViewerSubtitleFile.Result.Loaded
        assertEquals(listOf(TimedCue(50, 100, "A")), track.cues)
        assertTrue(track.title.contains("Actual"))
        refused(body("<SYNC Start=0><P>A<P Class=English>B"))
        refused(body("<SYNC Start=0><P Class=CC>A<P Class=cc>B"))
        refused(body("<SYNC Start=0><P Class=cc>&nbsp;"))
    }

    @Test fun aTerminalSyncClosesAllRemainingLinesAndAnUnterminatedLineHasAFiniteTail() {
        val file = body("<SYNC Start=0><P Class=A>First<P Class=B>Uno<SYNC Start=900>")
        assertEquals(listOf(900L, 900L), choices(file).map { it.cues.single().endMs })
        val last = body("<SYNC Start=800><P>Last")
        val track = ViewerSubtitleFile.load(last.toByteArray(), "last.sami") as ViewerSubtitleFile.Result.Loaded
        assertEquals(TimedCue(800, 3800, "Last"), track.cues.single())
    }

    @Test fun refusesActiveMarkupOutsideResourcesMalformedDocumentsAndBadTimes() {
        val line = "<SYNC Start=0><P Class=Text>Line"
        listOf("<script>alert(1)</script>", "<img src='https://example.invalid/'>", "<object>", "<iframe>",
            "<P Class=Other onclick=run()>a", "{\\an1}caption", "<", "<br extra>", "<SYNC Start=-1><P>later",
            "<SYNC Start=100000000><P Class=Text>later", "<SYNC Start=0><P Class=Text>duplicate",
            "<SYNC Start=5><P Class=Other>next<SYNC Start=4><P Class=Text>earlier").forEach {
            refused(body(line + it))
        }
        refused("<html>" + body(line) + "</html>")
        refused(body(line).removeSuffix("</sami>"))
        refused(bilingual.replace("<TITLE>Example</TITLE>", "<script>oops</script>"))
        refused(bilingual.replace("font-size: 14pt", "background: url(https://example.invalid)"))
    }

    @Test fun aggregateExpansionAndTagCountsAreBounded() {
        val text = "&".repeat(3000)
        val lines = (1..300).joinToString("") { "<sync start=$it><p class=A>$text<p class=B>$text" }
        val result = ViewerSubtitleFile.load(body(lines).toByteArray(), "big.smi")
        assertEquals(ViewerSubtitleFile.Result.Refused(ViewerSubtitleFile.Failure.TOO_BIG), result)
        refused(body("<sync start=1><p>X" + "<b></b>".repeat(50_000)))
    }

    @Test fun anEmptyClassDoesNotEraseAnotherClassOrExtendAMissingFinalClear() {
        val mixed = body("<sync start=10><p class=A>Short<p class=B>Long<sync start=8300><p class=B>&nbsp;")
        assertEquals(listOf(3010L, 8300L), choices(mixed).map { it.cues.single().endMs })
    }

    @Test fun boundedAcrossAllTracksAndTags() {
        refused(body("<sync start=0>" + (1..17).joinToString("") { "<P Class=C$it>$it" }))
        refused(body("<sync start=0><p>" + "가".repeat(6_000)))
        refused(body("<sync start=0><p class=" + "A".repeat(100_000) + ">hi"))
        refused(body((1..6001).joinToString("") { "<sync start=$it><p class=A>a<p class=B>b" }))
        refused(bilingual.replace("Example", "x".repeat(70_000)))
    }
}
