package com.vortx.android.player.subtitles

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/** A subtitle file dropped on the player on an Android tablet (design S6): which drags and items it takes. */
class SubtitleFileDropTest {
    @Test fun `a drop takes a file named like a subtitle file`() {
        listOf("Movie.srt", "MOVIE.SRT", "show.s01e01.en.vtt", "a.ass", "a.ssa", "film.smi", "Film.SAMI", "primary:Download/Show.srt")
            .forEach { assertTrue(it, SubtitleFileDrop.takes(it)) }
    }

    @Test fun `a drop refuses anything else, and a name that is only an ending`() {
        listOf("", "srt", ".srt", "folder/.srt", "movie.txt", "movie.srt.zip", "movie.mkv", "film.srt/cover", "movie.")
            .forEach { assertFalse(it, SubtitleFileDrop.takes(it)) }
        assertFalse(SubtitleFileDrop.takes(null))
    }

    @Test fun `Android accepts the Apple endings plus SAMI sidecars`() {
        val apple = File(repositoryRoot(), "app/SourcesShared/ViewerSubtitleFile.swift").readText()
        val declared = Regex("""static let dropExtensions: Set<String> = \[([^\]]*)]""").find(apple)
            ?.groupValues?.get(1) ?: error("Apple dropExtensions moved")
        assertEquals(Regex("\"([a-z]+)\"").findAll(declared).map { it.groupValues[1] }.toSet() + setOf("smi", "sami"), SubtitleFileDrop.EXTENSIONS)
    }

    @Test fun `a drag that may hold a subtitle file is offered the player`() {
        listOf("application/x-subrip", "text/vtt", "text/x-ssa", "text/x-ass", "application/octet-stream",
            "application/x-sami", "text/sami", "text/plain", "TEXT/PLAIN; charset=utf-8", "text/uri-list")
            .forEach { assertTrue(it, SubtitleFileDrop.mayCarry(listOf(it))) }
        assertTrue(SubtitleFileDrop.mayCarry(listOf("image/png", "application/x-subrip")))
    }

    @Test fun `pictures, videos, pages and app links are never offered the player`() {
        listOf("image/png", "video/x-matroska", "audio/mpeg", "text/html", "text/vnd.android.intent", "application/pdf")
            .forEach { assertFalse(it, SubtitleFileDrop.mayCarry(listOf(it))) }
        assertFalse(SubtitleFileDrop.mayCarry(emptyList()))
    }

    @Test fun `only shared documents are looked at, in order and within the bound`() {
        assertEquals(listOf("content://docs/1", "CONTENT://docs/2"), SubtitleFileDrop.candidates(listOf(
            null, "file:///sdcard/a.srt", "https://example.test/a.srt", "content://docs/1", "CONTENT://docs/2", "text")))
        val many = (1..20).map { "content://docs/$it" }
        assertEquals(many.take(SubtitleFileDrop.MAX_ITEMS), SubtitleFileDrop.candidates(many))
    }

    @Test fun `the first item named like a subtitle file is read, and the grant is always given back`() {
        val loaded = ViewerSubtitleFile.load("1\n00:00:01,000 --> 00:00:02,000\nHello\n".toByteArray(), "a.srt")
        var released = 0
        val read = mutableListOf<String>()
        val result = SubtitleFileDrop.readFirst(listOf("poster", "episode", "subs", "more"),
            nameOf = { mapOf("poster" to "poster.png", "episode" to null, "subs" to "Episode.SRT", "more" to "b.vtt")[it] },
            read = { read += it; loaded },
            release = { released++ })
        assertSame(loaded, result)
        assertEquals(listOf("subs"), read)
        assertEquals(1, released)
    }

    @Test fun `a drop with no subtitle file reads nothing, says nothing and gives the grant back`() {
        var released = 0
        val result = SubtitleFileDrop.readFirst(listOf("a", "b"), nameOf = { "$it.png" },
            read = { throw AssertionError("nothing is read") }, release = { released++ })
        assertNull(result)
        assertEquals(1, released)
    }

    @Test fun `a failing read still gives the grant back`() {
        var released = 0
        val failure = runCatching {
            SubtitleFileDrop.readFirst(listOf("a"), nameOf = { "a.srt" }, read = { error("provider died") },
                release = { released++ })
        }
        assertTrue(failure.isFailure)
        assertEquals(1, released)
    }

    private fun repositoryRoot(): File {
        val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        return generateSequence(start) { it.parentFile }.firstOrNull { File(it, "app/SourcesShared").isDirectory }
            ?: error("The repository root is unavailable")
    }
}
