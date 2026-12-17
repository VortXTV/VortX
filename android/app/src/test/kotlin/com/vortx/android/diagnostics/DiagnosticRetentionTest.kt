package com.vortx.android.diagnostics

import java.io.File
import java.io.RandomAccessFile
import java.nio.file.Files
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DiagnosticRetentionTest {
    @get:Rule val scratch = TemporaryFolder()
    private val recent = "recent 日🌞\n"
    private val recentBytes = recent.toByteArray().size
    private val added = "new\n"
    private val limit = recentBytes + added.toByteArray().size

    @Test fun exactBudgetAndMultibyteCut() {
        val file = scratch.newFile()
        file.writeText("old\n" + recent)
        assertEquals(recent, DiagnosticFiles.snapshot(file, recentBytes))
        assertEquals("", DiagnosticFiles.snapshot(file, recentBytes - 1))
        DiagnosticFiles.append(file, added, limit, recentBytes)
        assertEquals(recent + added, file.readText())
        assertEquals(limit.toLong(), file.length())
    }

    @Test fun interruptedWritesLeaveNoJoinedOrTemporaryRecords() {
        val file = scratch.newFile("test.log")
        val pending = scratch.newFile("test.log.pending")
        file.writeText("previous\ntorn")
        pending.writeText("interrupted")
        DiagnosticFiles.discardPending(file)
        assertFalse(pending.exists())
        assertEquals("previous\n", DiagnosticFiles.snapshot(file, limit))
        DiagnosticFiles.append(file, added, limit, recentBytes)
        assertEquals("previous\n" + added, file.readText())
        assertFalse(pending.exists())
    }

    @Test fun oversizedLegacyFileUsesOnlyTheByteWindow() {
        val file = scratch.newFile()
        RandomAccessFile(file, "rw").use {
            it.setLength(128L * 1024 * 1024)
            it.seek(it.length())
            it.write(("\n" + recent).toByteArray())
        }
        assertEquals(recent, DiagnosticFiles.snapshot(file, recentBytes))
        DiagnosticFiles.append(file, added, limit, recentBytes)
        assertEquals(recent + added, file.readText())
    }

    @Test fun onlyRecognizedExpiredSharesAreDeleted() {
        val folder = scratch.newFolder()
        val now = 2_000_000_000_000L
        val cutoff = now - TimeUnit.DAYS.toMillis(1)
        fun share(name: String, date: Long = cutoff - 1000) = File(folder, name).apply {
            writeText("sample")
            assertTrue(setLastModified(date))
        }
        val stale = share("VortX-diagnostics-100.txt")
        val boundary = share("VortX-diagnostics-101.txt", cutoff)
        val fresh = share("VortX-diagnostics-102.txt", now)
        val unrelated = share("other.txt")
        val notes = share("VortX-diagnostics-notes.txt")
        val empty = share("VortX-diagnostics-.txt")
        val link = File(folder, "VortX-diagnostics-103.txt")
        Files.createSymbolicLink(link.toPath(), unrelated.toPath())
        val alias = File(scratch.root, "alias")
        Files.createSymbolicLink(alias.toPath(), folder.toPath())
        DiagnosticFiles.expireExports(alias, now)
        assertTrue(stale.exists())
        DiagnosticFiles.expireExports(folder, now)
        assertFalse(stale.exists())
        for (kept in listOf(boundary, fresh, unrelated, notes, empty, link)) assertTrue(kept.exists())
    }
}
