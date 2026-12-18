package com.vortx.android.usenet

import org.junit.Assert.*
import org.junit.Test
import java.security.MessageDigest

class RecoveryInputTest {
    @Test fun requirementsDescribeTheActualPerFileLimitAndUnsupportedSources() {
        val size = RecoveryInput.LIMIT / (1024 * 1024)
        assertEquals(8, size)
        for (term in listOf("raw MP4 or MKV", "original length", "Archive entries cannot", "verified start",
                            "missing parts", "matching PAR2", "SHA-256", "Each local file", "$size MiB",
                            "16 GiB", "512 MiB", "older engines", "twice the video size", "200 MiB", "Streaming cache")) {
            assertTrue(term, (RecoveryInput.requirements + RecoveryInput.limits(null)).contains(term))
        }
        assertTrue(RepairOptIn.PROTECTED_NOTE.contains("unavailable while protected playback is active"))
    }

    @Test fun confirmationShowsOnlyTheLimitForTheSuccessfullyProbedRuntime() {
        val old = RecoveryInput.limits(1)
        val files = RecoveryInput.limits(2)
        assertTrue(old.contains("8 MiB") && !old.contains("16 GiB") && old.contains("four times"))
        assertTrue(files.contains("16 GiB") && files.contains("512 MiB") && !files.contains("8 MiB"))
        assertTrue(files.contains("twice the video size") && files.contains("200 MiB"))
        assertTrue(files.contains("2 GiB") && files.contains("Streaming cache"))
        assertTrue(RecoveryInput.limits(null).contains("older engines"))
    }

    @Test fun optionalDescriptorBridgeUsesPrimitiveWholeFileHandles() {
        val methods = com.vortx.android.engine.VortxServer::class.java
        val available = methods.getDeclaredMethod("nativeDescriptorRecoveryAvailableV2")
        val repair = methods.getDeclaredMethod("nativeRecoverDescriptorsV2", ByteArray::class.java,
            Integer.TYPE, Integer.TYPE, Integer.TYPE)
        for (method in listOf(available, repair)) {
            assertEquals(java.lang.Boolean.TYPE, method.returnType)
            assertTrue(java.lang.reflect.Modifier.isNative(method.modifiers))
        }
    }

    private val media = byteArrayOf(0x1a, 0x45, 0xdf.toByte(), 0xa3.toByte()).copyOf(40)
    private val packets = "PAR2\u0000PKT".toByteArray().copyOf(64)
    private fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes)
        .joinToString("") { "%02x".format(it) }

    @Test fun knownExactLocalLengthsOnlyAndCloseClearsOriginalAndParity() {
        for (length in listOf(-1L, 0L, 39L, 41L, RecoveryInput.LIMIT + 1L)) {
            assertTrue(runCatching { RecoveryInput.read(media.inputStream(), length) { true } }.isFailure)
        }
        var polls = 0
        assertTrue(runCatching { RecoveryInput.read(media.inputStream(), 40) { ++polls < 3 } }.isFailure)
        val input = RecoveryInput(RecoveryInput.read(media.inputStream(), 40) { true }, packets.copyOf(), hash(media))
        assertTrue(input.valid())
        assertEquals("mkv", input.verifiedContainer(media))
        assertNull(input.verifiedContainer(ByteArray(media.size)))
        assertNull(input.allowance(null to null))
        assertNull(input.allowance(0L to 500L))
        assertNull(input.allowance(200L to 159L))
        assertEquals(40L * 1024 * 1024 to Long.MAX_VALUE, input.allowance(null to Long.MAX_VALUE))
        assertFalse(input.toString().contains(input.digest))
        input.close()
        assertTrue(input.original.all { it == 0.toByte() } && input.parity.all { it == 0.toByte() })
    }

    @Test fun documentsRequireAnApprovedExactLengthAndAConfirmedDamagedOriginalBeforeParity() {
        for (mode in listOf("denied", "revoked", "healthy", "damaged", "changed", "readFailure")) {
            var permit = mode != "denied"
            var parityReads = 0
            val raw = media.copyOf().also { if (mode != "healthy") it[7] = 1 }
            val result = runCatching {
                RecoveryInput.open(hash(media), { it == media.size.toLong() && permit }, {
                    if (mode == "denied") error("read without disk allowance")
                    if (mode == "revoked") permit = false
                    if (mode == "changed") raw.copyOf(30) else raw
                }, {
                    parityReads++
                    if (mode == "readFailure") error("document revoked")
                    packets.copyOf()
                }, media.size.toLong())
            }.getOrNull()
            assertEquals(mode, mode == "damaged", result != null)
            assertEquals(mode, if (mode == "damaged" || mode == "readFailure") 1 else 0, parityReads)
            result?.close()
            if (mode !in listOf("changed", "denied")) assertTrue(raw.all { it == 0.toByte() })
        }
    }

    @Test fun noDigestInferenceFromParityOrFilename() {
        for (digest in listOf("", "0".repeat(64), "a".repeat(63), "f".repeat(65), "g".repeat(64)))
            assertFalse(RecoveryInput(media, packets, digest).valid())
        assertFalse(RecoveryInput(media, ByteArray(64), hash(media)).valid())
        assertFalse(RecoveryInput(media, packets.copyOf(RecoveryInput.LIMIT + 1), hash(media)).valid())
        val text = "<html>fixture</html>".toByteArray()
        assertNull(RecoveryInput(text, packets, hash(text)).verifiedContainer(text))
    }
}
