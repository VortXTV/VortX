package com.vortx.android.remote

import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Replays the shared device link vectors (scripts/tests/fixtures/device-link-vectors.json, fixed TEST keys only)
 * against the Android codec. The Apple and web twins replay the same file, so a command sealed on one device opens
 * the same way on every other. Pure JVM: no socket, relay, saved data or network.
 */
class DeviceLinkWireTest {
    private val vectors = JSONObject(sharedFixture("device-link-vectors.json").readText())
    private val key = bytes(vectors.getString("commandKey"))
    private val registry: Map<String, ByteArray> = objects(vectors.getJSONArray("registry"))
        .associate { it.getString("deviceId") to bytes(it.getString("publicKey")) }

    private fun identity(name: String): DeviceLinkIdentity =
        requireNotNull(DeviceLinkIdentity.fromSeed(bytes(vectors.getJSONObject("identities").getJSONObject(name).getString("seed"))))

    private fun receiverId(name: String) = vectors.getJSONObject("identities").getJSONObject(name).getString("deviceId")

    private fun open(wire: String, receiver: String) =
        DeviceLinkWire.open(wire, key, receiverId(receiver)) { registry[it] }

    private fun commandFor(id: String): DeviceLinkCommand = requireNotNull(
        DeviceLinkWire.parseCommand(objects(vectors.getJSONArray("commands")).first { it.getString("id") == id }
            .getString("canonical").toByteArray(Charsets.UTF_8)),
    )

    @Test fun theVectorsFileIsTheOneThisTwinReads() {
        assertEquals("vortx.device-link.vectors", vectors.getString("schema"))
        assertEquals(1, vectors.getInt("version"))
    }

    @Test fun constantsReasonsAndCommandTypesMatchTheSharedFile() {
        val shared = vectors.getJSONObject("constants")
        val ours = mapOf<String, Any>(
            "version" to DeviceLinkWire.VERSION, "keySalt" to DeviceLinkWire.KEY_SALT, "keyInfo" to DeviceLinkWire.KEY_INFO,
            "domain" to DeviceLinkWire.DOMAIN, "deviceIdDomain" to DeviceLinkWire.DEVICE_ID_DOMAIN,
            "deviceIdBytes" to DeviceLinkWire.DEVICE_ID_BYTES, "nonceBytes" to DeviceLinkWire.NONCE_BYTES,
            "tagBytes" to DeviceLinkWire.TAG_BYTES, "signatureBytes" to DeviceLinkWire.SIGNATURE_BYTES,
            "publicKeyBytes" to DeviceLinkWire.PUBLIC_KEY_BYTES, "maxCommandBytes" to DeviceLinkWire.MAX_COMMAND_BYTES,
            "maxWireBytes" to DeviceLinkWire.MAX_WIRE_BYTES, "freshnessWindowMs" to DeviceLinkWire.FRESHNESS_WINDOW_MS,
            "nonceMemory" to DeviceLinkWire.NONCE_MEMORY, "senderMemory" to DeviceLinkWire.SENDER_MEMORY,
            "maxPositionMs" to DeviceLinkWire.MAX_POSITION_MS, "maxSubtitleDelayMs" to DeviceLinkWire.MAX_SUBTITLE_DELAY_MS,
            "maxSleepMinutes" to DeviceLinkWire.MAX_SLEEP_MINUTES, "maxIdBytes" to DeviceLinkWire.MAX_ID_BYTES,
            "maxSourceKeyBytes" to DeviceLinkWire.MAX_SOURCE_KEY_BYTES, "maxTrackIdBytes" to DeviceLinkWire.MAX_TRACK_ID_BYTES,
            "maxKeyboardBytes" to DeviceLinkWire.MAX_KEYBOARD_BYTES,
            "subtitleSizePercent" to listOf(DeviceLinkWire.SUBTITLE_SIZE_PERCENT.first, DeviceLinkWire.SUBTITLE_SIZE_PERCENT.last),
            "backgroundOpacityPercent" to listOf(
                DeviceLinkWire.BACKGROUND_OPACITY_PERCENT.first, DeviceLinkWire.BACKGROUND_OPACITY_PERCENT.last,
            ),
            "audioPresets" to DeviceLinkCommand.AudioPreset.Preset.entries.map { it.wire },
            "maxSafeInteger" to DeviceCodecSupport.MAX_SAFE_INTEGER,
        )
        assertEquals(keysOf(shared), ours.keys)
        for ((name, value) in ours) {
            val expected = shared.get(name)
            if (expected is JSONArray) {
                assertEquals(name, elements(expected).map { if (it is Number) it.toLong() else it }, (value as List<*>).map {
                    if (it is Number) it.toLong() else it
                })
            } else if (expected is Number) {
                assertEquals(name, expected.toLong(), (value as Number).toLong())
            } else {
                assertEquals(name, expected, value)
            }
        }
        assertEquals(strings(vectors.getJSONArray("reasons")), DeviceLinkReason.entries.map { it.wire })
        val types = vectors.getJSONObject("commandTypes")
        assertEquals(keysOf(types), DeviceLinkWire.COMMAND_FIELDS.keys)
        for ((type, fields) in DeviceLinkWire.COMMAND_FIELDS) {
            assertEquals(type, strings(types.getJSONObject(type).getJSONArray("required")), fields.required)
            assertEquals(type, strings(types.getJSONObject(type).getJSONArray("optional")), fields.optional)
        }
    }

    @Test fun theCommandKeyComesFromTheAccountVaultKeyAndNothingShorter() {
        assertArrayEquals(key, DeviceLinkWire.commandKeyFromVault(bytes(vectors.getString("vaultKey"))))
        assertNull(DeviceLinkWire.commandKeyFromVault(ByteArray(31)))
    }

    @Test fun eachTestIdentityHasTheSharedPublicKeyAndADeviceIdBoundToIt() {
        val identities = vectors.getJSONObject("identities")
        for (name in keysOf(identities)) {
            val expected = identities.getJSONObject(name)
            val id = identity(name)
            assertEquals(name, expected.getString("publicKey"), DeviceCodecSupport.b64url(id.publicKey))
            assertEquals(name, expected.getString("deviceId"), id.deviceId)
            assertEquals(name, expected.getString("deviceId"), DeviceLinkWire.deviceIdFor(id.publicKey))
            assertFalse("an identity never prints its key", id.toString().contains(expected.getString("seed")))
        }
        assertNull(DeviceLinkIdentity.fromSeed(ByteArray(31)))
        assertNull(DeviceLinkWire.deviceIdFor(ByteArray(31)))
    }

    @Test fun theNextSequenceNeverRepeatsEvenAfterARestartThatLostTheCounter() {
        for (vector in objects(vectors.getJSONArray("nextSequence"))) {
            val next = if (vector.isNull("next")) null else vector.getLong("next")
            assertEquals(vector.toString(), next, DeviceLinkWire.nextSequence(vector.getLong("previous"), vector.getLong("nowMs")))
        }
    }

    @Test fun everyCommandEncodesToTheSharedCanonicalBytesAndParsesBack() {
        for (vector in objects(vectors.getJSONArray("commands"))) {
            val command = requireNotNull(DeviceLinkWire.parseCommand(vector.getString("canonical").toByteArray(Charsets.UTF_8))) {
                vector.getString("id")
            }
            assertEquals(vector.getString("id"), vector.getString("canonical"), text(DeviceLinkWire.encodeCommand(command)))
        }
    }

    @Test fun typedCommandsWrittenByHandGiveTheSameBytes() {
        val canonical = objects(vectors.getJSONArray("commands")).associate { it.getString("id") to it.getString("canonical") }
        val cases = listOf(
            "seek" to DeviceLinkCommand.Seek(754_321),
            "subtitles off" to DeviceLinkCommand.SubtitleTrack(null),
            "phone keyboard" to DeviceLinkCommand.KeyboardText("Pâtisserie \"rêve\" \\ " + String(Character.toChars(0x2B50)), false),
            "open the title only" to DeviceLinkCommand.Open("tt0111161"),
            "subtitle style" to DeviceLinkCommand.SubtitleStyle(sizePercent = 120, textColor = "FFD60A", backgroundOpacityPercent = 40),
            "play" to DeviceLinkCommand.Play,
            "move playback here" to DeviceLinkCommand.MovePlaybackHere,
        )
        for ((id, command) in cases) assertEquals(id, canonical[id], text(DeviceLinkWire.encodeCommand(command)))
        assertNull(DeviceLinkWire.encodeCommand(DeviceLinkCommand.KeyboardText(Char(0xD800).toString(), false)))
        assertNull(DeviceLinkWire.encodeCommand(DeviceLinkCommand.SeekBy(0)))
        assertNull(DeviceLinkWire.encodeCommand(DeviceLinkCommand.SubtitleStyle()))
    }

    @Test fun commandsThatCarryPrivateTextNeverPrintIt() {
        val typed = DeviceLinkCommand.KeyboardText("hunter2", true)
        assertFalse(typed.toString().contains("hunter2"))
        val source = DeviceLinkCommand.Open("tt1", sourceKey = "https://debrid.example/token-abc")
        assertFalse(source.toString().contains("token-abc"))
    }

    @Test fun sealingWithTheFixedNonceGivesTheSharedWireByteForByte() {
        val sender = identity("sender")
        for (vector in objects(vectors.getJSONArray("seal"))) {
            val command = requireNotNull(DeviceLinkWire.parseCommand(vector.getString("command").toByteArray(Charsets.UTF_8)))
            val sealed = DeviceLinkWire.sealUsingFixedNonce(
                command, key, sender, vector.getString("to"), vector.getLong("sequence"), vector.getLong("sentAtMs"),
                bytes(vector.getString("nonce")),
            )
            assertEquals(vector.getString("id"), vector.getString("wire"), (sealed as CodecResult.Ok).value)
        }
    }

    @Test fun everyOpenVectorReachesTheSharedOutcome() {
        for (vector in objects(vectors.getJSONArray("open"))) {
            val id = vector.getString("id")
            val opened = open(vector.getString("wire"), vector.getString("receiver"))
            if (vector.getString("outcome") == "opened") {
                val value = requireNotNull((opened as? CodecResult.Ok)?.value) { "$id: $opened" }
                assertEquals(id, vector.getString("from"), value.from)
                assertEquals(id, vector.getLong("sequence"), value.sequence)
                assertEquals(id, vector.getLong("sentAtMs"), value.sentAtMs)
                assertEquals(id, vector.getString("nonce"), value.nonce)
                assertEquals(id, vector.getString("command"), text(DeviceLinkWire.encodeCommand(value.command)))
            } else {
                assertEquals(id, CodecResult.Refused(DeviceLinkReason.fromWire(vector.getString("outcome"))), opened)
            }
        }
    }

    @Test fun aWireOverTheSizeLimitIsTooLargeBeforeAnythingIsParsed() {
        val limit = DeviceLinkWire.MAX_WIRE_BYTES
        assertEquals(CodecResult.Refused(DeviceLinkReason.TOO_LARGE), open("{" + "a".repeat(limit), "receiver"))
        val wide = "é".repeat(limit / 2) + "a"
        assertTrue("under the limit in characters", wide.length <= limit)
        assertEquals(CodecResult.Refused(DeviceLinkReason.TOO_LARGE), open(wide, "receiver"))
    }

    @Test fun sealingRefusesBadCommandsAndBadHeadersWithoutSendingAnything() {
        val sender = identity("sender")
        val to = receiverId("receiver")
        fun seal(command: DeviceLinkCommand, key: ByteArray = this.key, to: String = receiverId("receiver"), sequence: Long = 1,
                 sentAtMs: Long = 1) = DeviceLinkWire.seal(command, key, sender, to, sequence, sentAtMs)
        val invalid = CodecResult.Refused(DeviceLinkReason.INVALID_COMMAND)
        val malformed = CodecResult.Refused(DeviceLinkReason.MALFORMED)
        assertEquals(invalid, seal(DeviceLinkCommand.KeyboardText("a".repeat(513), false)))
        assertEquals(invalid, seal(DeviceLinkCommand.Open("tt1", sourceKey = "a".repeat(4097))))
        assertEquals(malformed, seal(DeviceLinkCommand.Play, sequence = 0))
        assertEquals(malformed, seal(DeviceLinkCommand.Play, sentAtMs = DeviceCodecSupport.MAX_SAFE_INTEGER + 1))
        assertEquals(malformed, seal(DeviceLinkCommand.Play, to = to.substring(1)))
        assertEquals(malformed, seal(DeviceLinkCommand.Play, key = ByteArray(16)))
    }

    @Test fun aFreshIdentityRoundTripsAndRandomNoncesDifferEveryTime() {
        val fresh = DeviceLinkIdentity.generate()
        val receiver = identity("receiver")
        val nonces = mutableSetOf<String>()
        for (sequence in 1L..8L) {
            val sealed = DeviceLinkWire.seal(commandFor("seek"), key, fresh, receiver.deviceId, sequence, 1_765_432_100_000)
            val opened = DeviceLinkWire.open((sealed as CodecResult.Ok).value, key, receiver.deviceId) {
                if (it == fresh.deviceId) fresh.publicKey else null
            }
            val value = (opened as CodecResult.Ok).value
            assertEquals(DeviceLinkCommand.Seek(754_321), value.command)
            nonces += value.nonce
        }
        assertEquals(8, nonces.size)
        val restored = requireNotNull(DeviceLinkIdentity.fromSeed(fresh.exportSeed()))
        assertEquals(fresh.deviceId, restored.deviceId)
    }

    @Test fun replayedAndStaleCommandsAreRefusedInOrderWithTheSharedHighWaterLeftBehind() {
        for (scenario in objects(vectors.getJSONArray("replay"))) {
            val guard = DeviceLinkReplayGuard(longs(scenario.getJSONObject("highWater")))
            for ((index, step) in objects(scenario.getJSONArray("steps")).withIndex()) {
                val received = DeviceLinkWire.receive(step.getString("wire"), key, receiverId("receiver"), guard, step.getLong("nowMs")) {
                    registry[it]
                }
                val outcome = if (received is CodecResult.Refused) received.reason.wire else "opened"
                assertEquals("${scenario.getString("id")} step $index", step.getString("outcome"), outcome)
            }
            assertEquals(scenario.getString("id"), longs(scenario.getJSONObject("highWaterAfter")), guard.highWater)
        }
    }

    @Test fun theGuardForgetsTheLeastRecentlyHeardSenderFirstButStillRemembersItsNonces() {
        val guard = DeviceLinkReplayGuard()
        val shared = vectors.getJSONObject("guard")
        for ((index, step) in objects(shared.getJSONArray("steps")).withIndex()) {
            val reason = guard.admit(
                step.getString("from"), step.getLong("sequence"), step.getString("nonce"), step.getLong("sentAtMs"), step.getLong("nowMs"),
            )
            assertEquals("guard step $index", step.getString("outcome"), reason?.wire ?: "opened")
        }
        assertEquals(longs(shared.getJSONObject("highWaterAfter")), guard.highWater)
    }

    @Test fun aRefusedOpenNeverRecordsAnythingInTheGuard() {
        val guard = DeviceLinkReplayGuard()
        val notMine = objects(vectors.getJSONArray("open")).first { it.getString("outcome") == "notForThisDevice" }
        val received = DeviceLinkWire.receive(notMine.getString("wire"), key, receiverId("other"), guard, 1_765_432_100_000) { registry[it] }
        assertEquals(CodecResult.Refused(DeviceLinkReason.NOT_FOR_THIS_DEVICE), received)
        assertTrue(guard.highWater.isEmpty())
    }

    private companion object {
        fun bytes(text: String): ByteArray = requireNotNull(DeviceCodecSupport.unb64url(text)) { "fixture base64url" }

        fun text(bytes: ByteArray?): String? = bytes?.toString(Charsets.UTF_8)

        fun keysOf(value: JSONObject): Set<String> = value.keys().asSequence().toSet()

        fun elements(array: JSONArray): List<Any?> = (0 until array.length()).map(array::get)

        fun objects(array: JSONArray): List<JSONObject> = (0 until array.length()).map(array::getJSONObject)

        fun strings(array: JSONArray): List<String> = (0 until array.length()).map(array::getString)

        fun longs(value: JSONObject): Map<String, Long> = keysOf(value).associateWith(value::getLong)

        /** The shared fixtures live at the repository root; Gradle runs unit tests from the module directory. */
        fun sharedFixture(name: String): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/tests/fixtures/$name") }
                .firstOrNull(File::isFile) ?: error("Shared device link fixture $name is unavailable")
        }
    }
}
