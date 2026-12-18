package com.vortx.android.usenet

import java.security.MessageDigest
import org.junit.Assert.*
import org.junit.Test

/** Sparse synthetic documents, never provider files. No allocation scales with the claimed length. */
internal class RecoveryFileFixture(val length: Long = 128, parityBytes: Long = 64) {
    var live = true
    var accepted = true
    var allocations = 0
    var publications = 0
    var prepares = 0
    var syncs = 0
    var reads = 0
    var largestRead = 0
    var revokedAt = Long.MAX_VALUE
    var afterPrepare: () -> Unit = {}
    var beforePublish: () -> Unit = {}
    var format = "mp4"
    val original = File(31, length)
    val parity = File(32, parityBytes, "PAR2\u0000PKT".toByteArray())
    val output = File(33, 0, "0000ftypmp42".toByteArray())
    var expected = hash(output.prefix)

    inner class File(
        override var number: Int, size: Long, var prefix: ByteArray = byteArrayOf(),
    ) : RecoveryFiles.Output {
        val destination = number == 33
        var info = RecoveryFiles.Stamp(7, number.toLong(), size, 8, 9, 3, 4,
            if (destination) 0x180 else 0x1a4, 17, 1, true, true, false,
            if (destination) 2 else 0, 0)
        var closed = 0
        var maxRead = Int.MAX_VALUE
        var failAt = Long.MAX_VALUE
        override fun stamp(): RecoveryFiles.Stamp = info.also { assertEquals(0, closed) }
        override fun sync() { syncs++ }
        override fun prepare(extension: String): Boolean {
            prepares++
            assertEquals(format, extension)
            info = info.copy(changeNanos = info.changeNanos + 1)
            afterPrepare()
            return true
        }
        override fun readAt(position: Long, bytes: ByteArray, offset: Int, count: Int): Int {
            assertEquals(0, closed)
            assertNotSame("No second pass over the damaged input", original, this)
            if (destination) {
                reads++
                largestRead = maxOf(largestRead, count)
                if (position >= revokedAt) live = false
            }
            if (position >= failAt) return 0
            if (position >= info.size) return -1
            val take = minOf(count.toLong(), maxRead.toLong(), info.size - position).toInt()
            bytes.fill(0, offset, offset + take)
            if (position < prefix.size) prefix.copyInto(bytes, offset, position.toInt(),
                minOf(prefix.size, position.toInt() + take))
            return take
        }
        override fun close() { assertEquals(0, closed++) }
    }

    fun hash(prefix: ByteArray): String {
        // Huge sizes in the admission cases never reach publication.
        if (length > 10L * 1024 * 1024) return "a".repeat(64)
        val md = MessageDigest.getInstance("SHA-256")
        val total = length.coerceAtLeast(0)
        md.update(prefix, 0, minOf(prefix.size.toLong(), total).toInt())
        val zero = ByteArray(16384)
        var left = total - prefix.size
        while (left > 0) {
            val count = minOf(left, zero.size.toLong()).toInt()
            md.update(zero, 0, count)
            left -= count
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    fun extra(number: Int = 34, size: Long = 64L) = File(number, size, parity.prefix.copyOf())
    fun inputs(parts: List<File> = listOf(parity), opening: (File) -> Unit = {}) =
        RecoveryFiles(expected, 17, { original }, parts.map { part -> { opening(part); part } }, { size, allowed ->
        assertTrue(allowed())
        assertEquals(length, size)
        allocations++
        output.takeIf { accepted }
    }) { extension, size, current ->
        assertEquals(length, size)
        assertEquals(format, extension)
        beforePublish()
        if (current()) { publications++; true } else false
    }

    fun solved() {
        output.info = output.info.copy(size = length, modifiedNanos = 8, changeNanos = 9)
    }

    fun closed() {
        assertEquals(1, original.closed)
        assertEquals(1, parity.closed)
        assertEquals(1, output.closed)
    }
}

class RecoveryDescriptorTest {
    @Test fun optionalVolumeBridgeKeepsTheSingleDescriptorContract() {
        val api = com.vortx.android.engine.VortxServer::class.java
        assertEquals(Boolean::class.javaPrimitiveType, api.getDeclaredMethod("nativeRecoverDescriptorsV2",
            ByteArray::class.java, Int::class.java, Int::class.java, Int::class.java).returnType)
        assertEquals(Int::class.javaPrimitiveType, api.getDeclaredMethod("nativeRecoveryVolumeLimitV2").returnType)
        assertEquals(Boolean::class.javaPrimitiveType, api.getDeclaredMethod("nativeRecoverVolumesV2",
            ByteArray::class.java, Int::class.java, IntArray::class.java, Int::class.java).returnType)
    }

    @Test fun changedBorrowedDescriptorNumberCannotAuthorisePublication() {
        val f = RecoveryFileFixture()
        f.inputs().recover({ true }) { _, _, _, _ ->
            f.solved()
            f.parity.number = 51
            true
        }?.use { assertFalse(it.publish { true }) }
        assertEquals(0, f.publications)
        f.closed()
    }

    private val limit = 16L shl 30
    private val parityLimit = 512L shl 20

    @Test fun onlyACompleteUnambiguousSetIsAcceptedFromThePicker() {
        fun pick(multiple: Boolean, data: String?, vararg items: String?) =
            RepairOptIn.picked(multiple, data, items.size.takeIf { it > 0 }) { items[it] }
        assertEquals(listOf("a"), pick(false, "a"))
        assertEquals(listOf("a"), pick(false, "a", "a"))
        assertNull(pick(false, "a", "a", "b"))
        assertNull(pick(true, "a"))
        assertNull(pick(true, "a", "a"))
        assertNull(pick(true, "a", "a", "a"))
        assertNull(pick(true, "a", "a", null))
        assertNull(pick(true, "foreign", "a", "b"))
        assertEquals(listOf("b", "a"), pick(true, "a", "b", "a"))
        assertEquals(listOf("b", "a"), pick(true, null, "b", "a"))
        assertNull(RepairOptIn.picked(true, "a", 33) { throw AssertionError("oversize") })
        assertEquals(32, RepairOptIn.picked(true, null, 32) { it.toString() }?.size)
    }

    @Test fun orderedSetUsesOneScratchAndExactlyTheAggregateLimit() {
        for (count in listOf(2, 32)) {
            val f = RecoveryFileFixture(parityBytes = parityLimit - (count - 1) * 64L)
            val parts = listOf(f.parity) + List(count - 1) { f.extra(34 + it) }
            val copy = checkNotNull(f.inputs(parts).recover({ true }) { size, original, parity, output ->
                assertEquals(f.length, size)
                assertEquals(31, original)
                assertEquals(33, output)
                assertArrayEquals(parts.map { it.number }.toIntArray(), parity)
                assertTrue(parts.all { it.closed == 0 })
                f.solved()
                true
            })
            assertTrue(copy.use { it.publish { true } })
            assertTrue(parts.all { it.closed == 1 })
            assertEquals(1, f.allocations)
            assertEquals(1, f.publications)
            f.closed()
        }
    }

    @Test fun invalidOrReplacedVolumesCannotPassASecondCheck() {
        for (mode in listOf("empty", "tooMany", "over", "short", "huge", "wrong", "alias", "number",
            "slice", "write", "outputAlias", "revoked", "openFailure", "rebound", "after", "commit")) {
            val f = RecoveryFileFixture()
            val last = f.extra()
            val parts = when (mode) {
                "empty" -> emptyList()
                "tooMany" -> List(33) { f.extra(34 + it) }
                else -> listOf(f.parity, last)
            }
            last.info = with(last.info) {
                when (mode) {
                    "over" -> copy(size = parityLimit - 63)
                    "short" -> copy(size = 63)
                    "huge" -> copy(size = Long.MAX_VALUE)
                    "alias" -> copy(inode = f.parity.info.inode)
                    "slice" -> copy(whole = false)
                    "write" -> copy(access = 2)
                    "outputAlias" -> copy(inode = f.output.info.inode)
                    else -> this
                }
            }
            if (mode == "number") last.number = f.parity.number
            if (mode == "wrong") last.prefix = "not PAR2".toByteArray()
            if (mode == "commit") f.beforePublish = { last.info = last.info.copy(modifiedNanos = 99) }
            val input = f.inputs(parts) {
                if (it === last && mode == "revoked") f.live = false
                if (it === last && mode == "openFailure") throw java.io.IOException()
            }
            val copy = try {
                input.recover({ f.live }) { _, _, _, _ ->
                    assertTrue(mode, mode in setOf("rebound", "after", "commit"))
                    if (mode == "rebound") last.number++
                    f.solved()
                    true
                }
            } catch (_: java.io.IOException) {
                assertEquals("openFailure", mode)
                null
            }
            if (mode == "after") last.info = last.info.copy(inode = 99)
            assertFalse(mode, copy?.use { it.publish { true } } == true)
            assertEquals(mode, 0, f.publications)
            if (mode in setOf("empty", "tooMany")) {
                assertEquals(0, f.original.closed)
                assertTrue(parts.all { it.closed == 0 })
            } else {
                assertEquals(1, f.original.closed)
                assertEquals(1, f.parity.closed)
                assertEquals(mode, if (mode == "openFailure") 0 else 1, last.closed)
                assertEquals(mode, f.allocations, f.output.closed)
            }
        }
    }

    @Test fun exactLimitsUseLongsAndNeverExtendAConfiguredDiskGrant() {
        for (size in listOf(12L, RecoveryInput.LIMIT + 1L, 2L shl 30, (2L shl 30) + 1, (3L shl 30) + 1, limit)) {
            val need = size * 2
            val untouched = RecoveryFiles.allowance(size, null to need)
            if (size <= 2L shl 30) assertEquals(size to need, untouched) else assertNull(untouched)
            assertEquals(size to need, RecoveryFiles.allowance(size, size to need))
            assertNull(RecoveryFiles.allowance(size, size - 1 to need))
            assertNull(RecoveryFiles.allowance(size, null to need - 1))
            assertNull(RecoveryFiles.allowance(size, 0L to Long.MAX_VALUE))
            assertNull(RecoveryFiles.allowance(size, size to null))
        }
        for (size in listOf(-1L, 0L, 11L, limit + 1, Long.MAX_VALUE))
            assertNull(RecoveryFiles.allowance(size, null to Long.MAX_VALUE))
    }

    @Test fun rejectsNonRegularSharedWritableLinkedSlicedAliasedOrUnboundedFiles() {
        for (mode in listOf("pipe", "slice", "writable", "world", "group", "hardlink", "cursor", "append",
            "alias", "unknown", "large", "small", "missing", "largeParity", "smallParity", "wrongParity",
            "noSpace", "outputExists", "outputNotOwned", "outputMode", "outputAlias", "outputReadOnly",
            "outputAppend", "zeroDigest", "permission")) {
            val f = RecoveryFileFixture(when (mode) {
                "large" -> limit + 1
                "small" -> 11
                "unknown" -> -1
                else -> 128
            }, when (mode) {
                "largeParity" -> parityLimit + 1
                "smallParity" -> 63
                else -> 64
            })
            f.original.info = with(f.original.info) {
                when (mode) {
                    "pipe" -> copy(regular = false)
                    "slice" -> copy(whole = false)
                    "writable" -> copy(access = 2)
                    "world" -> copy(permissions = 0x1a6)
                    "group" -> copy(permissions = 0x1b0)
                    "hardlink" -> copy(links = 2)
                    "cursor" -> copy(position = 1)
                    "append" -> copy(append = true)
                    "missing" -> copy(links = 0)
                    else -> this
                }
            }
            when (mode) {
                "alias" -> f.parity.info = f.parity.info.copy(inode = f.original.info.inode)
                "wrongParity" -> f.parity.prefix = "not PAR2".toByteArray()
                "noSpace" -> f.accepted = false
                "zeroDigest" -> f.expected = "0".repeat(64)
            }
            f.output.info = with(f.output.info) {
                when (mode) {
                    "outputExists" -> copy(size = 1)
                    "outputNotOwned" -> copy(uid = 42)
                    "outputMode" -> copy(permissions = 0x1a4)
                    "outputAlias" -> copy(inode = f.parity.info.inode)
                    "outputReadOnly" -> copy(access = 0)
                    "outputAppend" -> copy(append = true)
                    else -> this
                }
            }
            val result = f.inputs().recover({ mode != "permission" }) { _, _, _, _ -> fail(mode); false }
            assertNull(mode, result)
            assertEquals(mode, 0, f.publications)
            if (mode == "zeroDigest") assertEquals(0, f.original.closed) else assertEquals(1, f.original.closed)
            if (f.allocations == 1 && f.accepted) assertEquals(1, f.output.closed)
        }
    }

    @Test fun largeNumbersReachTheSolverButDenialCannotBePublished() {
        val f = RecoveryFileFixture(limit, parityLimit)
        var calls = 0
        assertNull(f.inputs().recover({ true }) { length, video, parity, output ->
            assertEquals(limit, length)
            assertEquals(listOf(31, 32, 33), listOf(video, parity.single(), output))
            calls++
            false
        })
        assertEquals(1, calls)
        assertEquals(0, f.reads)
        f.closed()
    }

    @Test fun readbackAvoidsAPermissionAndCatalogueLookupPerChunkButStillStopsDuringVerification() {
        for (revoke in listOf(false, true)) {
            val f = RecoveryFileFixture(RecoveryInput.LIMIT + 7L)
            if (revoke) f.revokedAt = 12
            var checks = 0
            val pending = checkNotNull(f.inputs().recover({ true }) { _, _, _, _ -> f.solved(); true })
            assertEquals(!revoke, pending.use { it.publish { checks++; f.live } })
            assertTrue("expensive current checks $checks", checks in 3..10)
            assertTrue(if (revoke) f.reads <= 17 else f.reads >= 33)
            assertEquals(if (revoke) 0 else 1, f.publications)
            f.closed()
        }
    }

    @Test fun streamingRechecksDigestFormatStampAndConsentRightThroughCommit() {
        for (mode in listOf("accept", "mkv", "shortReads", "staleBefore", "changedParity", "shortWrite",
            "changedInode", "badType", "badHash", "shortRead", "alteredDuringPrepare",
            "revokedDuringRead", "staleAtPublish", "revokedAtPublish", "modifiedAfterVerification")) {
            val f = RecoveryFileFixture(if (mode == "accept") RecoveryInput.LIMIT + 29L else 786433L)
            when (mode) {
                "mkv" -> {
                    f.format = "mkv"
                    f.output.prefix = byteArrayOf(0x1a, 0x45, 0xdf.toByte(), 0xa3.toByte())
                    f.expected = f.hash(f.output.prefix)
                }
                "badType" -> {
                    f.output.prefix = "<html>".toByteArray()
                    f.expected = f.hash(f.output.prefix)
                }
                "badHash" -> f.expected = "a".repeat(64)
                "shortRead" -> f.output.failAt = 42
                "shortReads" -> { f.output.maxRead = 7; f.parity.maxRead = 3 }
                "revokedDuringRead" -> f.revokedAt = 12
                "alteredDuringPrepare" -> f.afterPrepare = { f.output.info = f.output.info.copy(modifiedNanos = 37) }
                "staleAtPublish" -> f.beforePublish = { f.parity.info = f.parity.info.copy(changeNanos = 8) }
                "modifiedAfterVerification" -> f.beforePublish = { f.output.info = f.output.info.copy(changeNanos = 7) }
                "revokedAtPublish" -> f.beforePublish = { f.live = false }
            }
            val pending = f.inputs().recover({ f.live }) { _, _, _, _ ->
                f.solved()
                when (mode) {
                    "staleBefore" -> f.original.info = f.original.info.copy(modifiedNanos = 11)
                    "changedParity" -> f.parity.info = f.parity.info.copy(size = 1024)
                    "shortWrite" -> f.output.info = f.output.info.copy(size = f.length - 1)
                    "changedInode" -> f.output.info = f.output.info.copy(inode = 1234)
                }
                true
            }
            val ok = mode in listOf("accept", "mkv", "shortReads")
            assertEquals(mode, ok, pending?.use { it.publish { f.live } } == true)
            assertEquals(mode, if (ok) 1 else 0, f.publications)
            assertTrue(mode, f.largestRead <= 256 * 1024)
            f.closed()
        }
    }
}
