package com.vortx.android.library

import com.vortx.android.model.LibraryPortability
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.InputStream
import org.junit.Assert.*
import org.junit.Test

class LibraryTransferTest {
    @Test fun exportedLibraryRoundTripsThroughTheBoundedReader() {
        val rows = listOf(LibraryPortability.Item("tt123", "series", "Lumière", lastWatched = "fixture",
            videoId = "tt123:1:2", timeOffsetMs = 42_000, watchedVideoIds = listOf("tt123:1:1")))
        val bytes = LibraryTransfer.encodeExport(rows, "Synthetic")
        val output = ByteArrayOutputStream()
        LibraryTransfer.writeExport(bytes, { true }) { output }
        val restored = LibraryTransfer.readImport(ByteArrayInputStream(output.toByteArray())) { true }
        assertEquals(rows, restored)
    }

    private class EndlessFile : InputStream() {
        var received = 0
        override fun read() = error("Expected chunked reads")
        override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
            received += length
            return length
        }
    }

    @Test fun importReadsOnlyOneExcessByteAndNeverDecodesAnOversizeFile() {
        val source = EndlessFile()
        val error = runCatching { LibraryTransfer.readImport(source) { true } }.exceptionOrNull()
        assertTrue(error is LibraryTransfer.FileLimit)
        assertEquals(LibraryTransfer.MAX_FILE_BYTES + 1, source.received)
    }

    @Test fun importStopsReadingImmediatelyOnAccessRevocation() {
        val source = EndlessFile()
        assertTrue(runCatching { LibraryTransfer.readImport(source) { source.received == 0 } }.isFailure)
        assertEquals(64 * 1024, source.received)
    }

    @Test fun retiredViewerCannotTruncateADestinationOrWriteAfterASlowOpen() {
        val bytes = "synthetic".toByteArray()
        var opens = 0
        val output = ByteArrayOutputStream()
        var current = false
        assertTrue(runCatching { LibraryTransfer.writeExport(bytes, { current }) { opens++; output } }.isFailure)
        assertEquals(0, opens)
        current = true
        assertTrue(runCatching {
            LibraryTransfer.writeExport(bytes, { current }) { opens++; current = false; output }
        }.isFailure)
        assertEquals(1, opens)
        assertEquals(0, output.size())
    }

    @Test fun providerWriteCannotContinueAfterAccessIsRevoked() {
        val bytes = ByteArray(180_000) { it.toByte() }
        val output = ByteArrayOutputStream()
        assertTrue(runCatching {
            LibraryTransfer.writeExport(bytes, { output.size() == 0 }) { output }
        }.isFailure)
        assertTrue(output.size() in 1 until bytes.size)
        output.reset()
        LibraryTransfer.writeExport(bytes, { true }) { output }
        assertArrayEquals(bytes, output.toByteArray())
    }
}
