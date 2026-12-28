package com.vortx.android.engine

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.crypto.KeyGenerator
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class FirstFileInstallTest {
    private fun inAppStorage(check: (Path) -> Unit) {
        val root = InstrumentationRegistry.getInstrumentation().targetContext.noBackupFilesDir
        val directory = Files.createTempDirectory(root.toPath(), "first-save-")
        try { check(directory) } finally { directory.toFile().deleteRecursively() }
    }

    @Test fun firstCheckpointCanBeReopenedAndUpdatedInAppStorage() = inAppStorage { dir ->
        val key = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        val scope = VortxAccountScope("fixture-account", "owner")
        fun store() = VortxEncryptedCheckpointStore(dir.toFile()) { key }
        val first = store()
        val absent = first.captureCheckpoint(scope)
        assertNull(absent.plaintext)
        first.compareAndCommitCheckpoint(scope, absent, "first")
        val reopened = store()
        assertEquals("first", reopened.readRetained(scope))
        assertTrue(runCatching { first.compareAndCommitCheckpoint(scope, absent, "stale") }.isFailure)
        reopened.compareAndCommitCheckpoint(scope, reopened.captureCheckpoint(scope), "second")
        assertEquals("second", store().readRetained(scope))
        assertEquals(1, dir.toFile().listFiles()!!.size)
    }

    @Test fun onlyOneConcurrentPublisherWinsAndTheOtherKeepsItsStage() = inAppStorage { dir ->
        val record = dir.resolve("record")
        val gate = CountDownLatch(1)
        val pool = Executors.newFixedThreadPool(2)
        val sources = listOf("first", "second").map { Files.write(dir.resolve(it), it.toByteArray()) }
        try {
            val attempts = sources.map { staged ->
                pool.submit<Boolean> {
                    check(gate.await(5, TimeUnit.SECONDS))
                    try { FirstFileInstall.move(staged, record); true }
                    catch (_: FileAlreadyExistsException) { false }
                }
            }
            gate.countDown()
            val won = attempts.map { it.get(10, TimeUnit.SECONDS) }
            assertEquals(1, won.count { it })
            val winner = sources[won.indexOf(true)]
            val other = sources[won.indexOf(false)]
            assertEquals(winner.fileName.toString(), record.toFile().readText())
            assertFalse(Files.exists(winner))
            assertEquals(other.fileName.toString(), other.toFile().readText())
        } finally { pool.shutdownNow() }
    }

    @Test fun danglingDestinationIsNeverReplacedOrFollowed() = inAppStorage { dir ->
        val staged = Files.write(dir.resolve("staged"), byteArrayOf(42))
        val absent = dir.resolve("missing")
        val destination = Files.createSymbolicLink(dir.resolve("record"), absent)
        val error = runCatching { FirstFileInstall.move(staged, destination) }.exceptionOrNull()
        assertTrue(error is FileAlreadyExistsException)
        assertEquals(absent, Files.readSymbolicLink(destination))
        assertTrue(Files.notExists(absent))
        assertArrayEquals(byteArrayOf(42), Files.readAllBytes(staged))
    }
}
