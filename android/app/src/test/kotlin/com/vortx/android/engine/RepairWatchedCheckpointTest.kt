package com.vortx.android.engine

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertThrows
import org.junit.Assert.fail
import org.junit.Test
import java.nio.charset.Charset
import java.nio.file.Files
import javax.crypto.spec.SecretKeySpec

/** Exercises the actual extracted AES-GCM store and preflight against JVM temporary files. */
class RepairWatchedCheckpointTest {
    @Test fun `provider rechecks retain exact installed bytes across size boundaries`() {
        val directory = Files.createTempDirectory("android-source-read-").toFile()
        try {
            val scope = VortxAccountScope("account.fixture", "owner")
            val key = javax.crypto.KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
            val store = VortxEncryptedCheckpointStore(directory) { key }
            val file = directory.resolve("native-state-v1-${scope.digest}.sealed")
            var accepted = store.captureCheckpoint(scope)
            for (size in listOf(8191, 8192, 8193, 600_000)) {
                val text = "v".repeat(size - 28)
                accepted = store.compareAndCommitCheckpoint(scope, accepted, text)
                assertEquals(size.toLong(), file.length())
                assertEquals(text, store.captureCheckpoint(scope).plaintext)
                store.requireCurrentCheckpoint(scope, accepted)
                val bytes = file.readBytes()
                file.writeBytes(bytes.copyOf(size - 1))
                assertThrows(IllegalStateException::class.java) { store.requireCurrentCheckpoint(scope, accepted) }
                file.writeBytes(bytes + 0.toByte())
                assertThrows(IllegalStateException::class.java) { store.requireCurrentCheckpoint(scope, accepted) }
                file.writeBytes(bytes.copyOf().also { it[it.lastIndex] = (it.last().toInt() xor 1).toByte() })
                assertThrows(IllegalStateException::class.java) { store.requireCurrentCheckpoint(scope, accepted) }
                file.writeBytes(bytes)
            }
            java.io.RandomAccessFile(file, "rw").use { it.setLength(33_554_433L) }
            assertThrows(IllegalArgumentException::class.java) { store.captureCheckpoint(scope) }
        } finally { directory.deleteRecursively() }
    }

    @Test fun `sealed preflight survives store reconstruction and exact raw bytes win CAS`() {
        val directory = Files.createTempDirectory("repair-android-watched-checkpoint-").toFile()
        val scope = VortxAccountScope("account.fixture", "00000000-0000-0000-0000-00000000A11C")
        val key = SecretKeySpec(ByteArray(32) { (it * 7).toByte() }, "AES")
        val first = preflight(scope)
        val writer = VortxEncryptedCheckpointStore(directory) { key }
        writer.commitPreflight(first, null)

        val sealed = directory.listFiles()?.singleOrNull { it.name.endsWith(".sealed") }
        assertNotNull(sealed)
        assertFalse(sealed!!.readBytes().toString(Charset.forName("ISO-8859-1")).contains(first.raw))
        val reopened = VortxEncryptedCheckpointStore(directory) { key }.readPreflight(scope.accountID)
        assertNotNull(reopened)
        assertEquals(first.raw, reopened!!.raw)
        expectFailure { NativeMigrationPreflight.parse(VortxAccountScope("other", scope.ownerProfileID), first.raw) }

        val second = preflight(scope)
        expectFailure { writer.commitPreflight(second, null) }
        writer.commitPreflight(second, first)
        assertEquals(second.raw, VortxEncryptedCheckpointStore(directory) { key }.readPreflight(scope.accountID)!!.raw)
    }

    private fun preflight(scope: VortxAccountScope) = NativeMigrationPreflight.create(
        scope,
        NativeHostDocument.archive(JSONObject().put("safeFixture", "retained")),
        emptyList(),
    )

    private fun expectFailure(block: () -> Unit) {
        try { block(); fail("Expected exact preflight scope or CAS rejection") }
        catch (_: IllegalArgumentException) { }
    }
}
