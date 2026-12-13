package com.vortx.android.pairing

import com.vortx.android.remote.CodecResult
import com.vortx.android.remote.DeviceCodecSupport
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Replays the shared send-to-TV vectors (scripts/tests/fixtures/send-to-tv-vectors.json, fixed TEST keys only)
 * against the Android envelope. The Apple and web twins replay the same file, so details sent from a phone open
 * the same way on every TV. Pure JVM: no relay, saved data or network.
 */
class SendToTvEnvelopeTest {
    private val vectors = JSONObject(sharedFixture("send-to-tv-vectors.json").readText())

    private fun pair(name: String): SendToTvKeyPair =
        requireNotNull(SendToTvKeyPair.fromPrivateKey(bytes(vectors.getJSONObject("keys").getJSONObject(name).getString("privateKey"))))

    private fun publicKey(name: String) = vectors.getJSONObject("keys").getJSONObject(name).getString("publicKey")

    private fun payloadOf(canonical: String): SendToTvPayload {
        val parsed = SendToTvEnvelope.parsePayload(canonical.toByteArray(Charsets.UTF_8))
        return requireNotNull((parsed as? CodecResult.Ok)?.value) { "${canonical.take(80)}: $parsed" }
    }

    private fun canonicalPayload(id: String) =
        objects(vectors.getJSONArray("payloads")).first { it.getString("id") == id }.getString("canonical")

    private fun encoded(payload: SendToTvPayload): String =
        (SendToTvEnvelope.encodePayload(payload) as CodecResult.Ok).value.toString(Charsets.UTF_8)

    @Test fun theVectorsFileIsTheOneThisTwinReads() {
        assertEquals("vortx.send-to-tv.vectors", vectors.getString("schema"))
        assertEquals(1, vectors.getInt("version"))
    }

    @Test fun constantsReasonsAndItemTypesMatchTheSharedFile() {
        val shared = vectors.getJSONObject("constants")
        val ours = mapOf<String, Any>(
            "version" to SendToTvEnvelope.VERSION, "salt" to SendToTvEnvelope.SALT, "info" to SendToTvEnvelope.INFO,
            "matchInfo" to SendToTvEnvelope.MATCH_INFO, "aad" to SendToTvEnvelope.AAD, "matchDigits" to SendToTvEnvelope.MATCH_DIGITS,
            "publicKeyBytes" to SendToTvEnvelope.PUBLIC_KEY_BYTES, "nonceBytes" to SendToTvEnvelope.NONCE_BYTES,
            "tagBytes" to SendToTvEnvelope.TAG_BYTES, "maxPayloadBytes" to SendToTvEnvelope.MAX_PAYLOAD_BYTES,
            "maxEnvelopeBytes" to SendToTvEnvelope.MAX_ENVELOPE_BYTES, "maxSubtitleBytes" to SendToTvEnvelope.MAX_SUBTITLE_BYTES,
            "maxItems" to SendToTvEnvelope.MAX_ITEMS, "maxUsenetProviders" to SendToTvEnvelope.MAX_USENET_PROVIDERS,
            "maxIndexers" to SendToTvEnvelope.MAX_INDEXERS, "maxAddons" to SendToTvEnvelope.MAX_ADDONS,
            "maxSubtitleFiles" to SendToTvEnvelope.MAX_SUBTITLE_FILES, "maxNameBytes" to SendToTvEnvelope.MAX_NAME_BYTES,
            "maxHostBytes" to SendToTvEnvelope.MAX_HOST_BYTES, "maxCredentialBytes" to SendToTvEnvelope.MAX_CREDENTIAL_BYTES,
            "maxUrlBytes" to SendToTvEnvelope.MAX_URL_BYTES, "maxApiKeyBytes" to SendToTvEnvelope.MAX_API_KEY_BYTES,
            "maxFileNameBytes" to SendToTvEnvelope.MAX_FILE_NAME_BYTES, "maxConnections" to SendToTvEnvelope.MAX_CONNECTIONS,
            "apiKeyServices" to SendToTvEnvelope.API_KEY_SERVICES,
        )
        assertEquals(keysOf(shared), ours.keys)
        for ((name, value) in ours) {
            when (val expected = shared.get(name)) {
                is JSONArray -> assertEquals(name, strings(expected), value)
                is Number -> assertEquals(name, expected.toLong(), (value as Number).toLong())
                else -> assertEquals(name, expected, value)
            }
        }
        assertEquals(strings(vectors.getJSONArray("reasons")), SendToTvReason.entries.map { it.wire })
        val types = vectors.getJSONObject("itemTypes")
        assertEquals(keysOf(types), SendToTvEnvelope.ITEM_FIELDS.keys)
        for ((type, fields) in SendToTvEnvelope.ITEM_FIELDS) {
            assertEquals(type, strings(types.getJSONObject(type).getJSONArray("required")), fields.required)
            assertEquals(type, strings(types.getJSONObject(type).getJSONArray("optional")), fields.optional)
        }
    }

    @Test fun eachTestKeyPairHasTheSharedPublicKeyAndNeverPrintsItsPrivateKey() {
        val keys = vectors.getJSONObject("keys")
        for (name in keysOf(keys)) {
            val pair = pair(name)
            assertEquals(name, keys.getJSONObject(name).getString("publicKey"), pair.publicKey)
            assertFalse(name, pair.toString().contains(keys.getJSONObject(name).getString("privateKey")))
        }
        assertEquals(null, SendToTvKeyPair.fromPrivateKey(ByteArray(31)))
    }

    @Test fun theTvAndThePhoneDeriveTheSameShortMatchingCode() {
        for (vector in objects(vectors.getJSONArray("matchCodes"))) {
            val expected = CodecResult.Ok(vector.getString("matchCode"))
            val onTv = SendToTvEnvelope.matchCodeOnTv(pair(vector.getString("tv")), publicKey(vector.getString("sender")))
            val onPhone = SendToTvEnvelope.matchCodeOnSender(pair(vector.getString("sender")), publicKey(vector.getString("tv")))
            assertEquals(expected.value, (onTv as CodecResult.Ok).value)
            assertEquals(expected.value, (onPhone as CodecResult.Ok).value)
        }
        assertTrue(SendToTvEnvelope.matchCodesEqual("969691", "969691"))
        assertFalse(SendToTvEnvelope.matchCodesEqual("969691", "969692"))
        assertFalse(SendToTvEnvelope.matchCodesEqual("969691", "96969"))
    }

    @Test fun everyPayloadEncodesToTheSharedCanonicalBytesAndParsesBack() {
        for (vector in objects(vectors.getJSONArray("payloads"))) {
            assertEquals(vector.getString("id"), vector.getString("canonical"), encoded(payloadOf(vector.getString("canonical"))))
        }
    }

    @Test fun aPayloadWrittenByHandGivesTheSameBytesAndHidesItsSecrets() {
        val addon = SendToTvPayload(listOf(SendToTvItem.Addon("http://192.168.1.20:7000/manifest.json")))
        assertEquals(canonicalPayload("one add-on"), encoded(addon))
        val subtitle = payloadOf(canonicalPayload("one subtitle file")).items.single() as SendToTvItem.SubtitleFile
        assertTrue(subtitle.data.toString(Charsets.UTF_8).contains("Hello there."))
        assertEquals(null, subtitle.language)
        val everything = payloadOf(canonicalPayload("everything at once"))
        for (item in everything.items) {
            val printed = item.toString()
            // A one letter password such as "x" turns up inside any text, so short secrets rely on the marker alone.
            fun hidden(secret: String) = printed.contains("redacted") && (secret.length < 4 || !printed.contains(secret))
            when (item) {
                is SendToTvItem.UsenetProvider -> assertTrue(printed, hidden(item.password) && hidden(item.username))
                is SendToTvItem.Indexer -> assertTrue(printed, hidden(item.apiKey))
                is SendToTvItem.ApiKey -> assertTrue(printed, hidden(item.key))
                is SendToTvItem.Addon -> assertTrue(printed, hidden(item.url))
                is SendToTvItem.SubtitleFile -> assertFalse(printed, printed.contains("Hello there."))
            }
        }
        assertFalse(everything.toString().contains("0123456789abcdef"))
    }

    @Test fun sealingWithTheFixedKeysGivesTheSharedEnvelopeAndCode() {
        for (vector in objects(vectors.getJSONArray("seal"))) {
            val sealed = SendToTvEnvelope.sealForTvUsingFixedKeys(
                payloadOf(vector.getString("payload")), publicKey("tv"),
                bytes(vectors.getJSONObject("keys").getJSONObject("sender").getString("privateKey")), bytes(vector.getString("nonce")),
            )
            val value = requireNotNull((sealed as? CodecResult.Ok)?.value) { "${vector.getString("id")}: $sealed" }
            assertEquals(vector.getString("id"), vector.getString("envelope"), value.envelope)
            assertEquals(vector.getString("id"), vector.getString("matchCode"), value.matchCode)
        }
    }

    @Test fun everyOpenVectorReachesTheSharedOutcome() {
        for (vector in objects(vectors.getJSONArray("open"))) {
            val id = vector.getString("id")
            val opened = SendToTvEnvelope.openOnTv(vector.getString("envelope"), pair(vector.getString("tv")))
            if (vector.getString("outcome") == "opened") {
                val value = requireNotNull((opened as? CodecResult.Ok)?.value) { "$id: $opened" }
                assertEquals(id, vector.getString("matchCode"), value.matchCode)
                assertEquals(id, publicKey("sender"), value.senderPublicKey)
                assertEquals(id, vector.getString("payload"), encoded(value.payload))
            } else {
                assertEquals(id, CodecResult.Refused(SendToTvReason.fromWire(vector.getString("outcome"))), opened)
            }
        }
    }

    @Test fun anEnvelopeOverTheSizeLimitIsTooLargeBeforeAnythingIsParsed() {
        val limit = SendToTvEnvelope.MAX_ENVELOPE_BYTES
        assertEquals(CodecResult.Refused(SendToTvReason.TOO_LARGE), SendToTvEnvelope.openOnTv("a".repeat(limit + 1), pair("tv")))
    }

    @Test fun aSubtitleFileAtTheLimitTravelsAndOneByteMoreIsRefusedBeforeSealing() {
        val limit = SendToTvEnvelope.MAX_SUBTITLE_BYTES
        val tv = pair("tv")
        fun file(size: Int) = SendToTvPayload(listOf(SendToTvItem.SubtitleFile("Big.ass", ByteArray(size) { 65 })))
        val sealed = (SendToTvEnvelope.sealForTv(file(limit), tv.publicKey) as CodecResult.Ok).value
        val opened = (SendToTvEnvelope.openOnTv(sealed.envelope, tv) as CodecResult.Ok).value
        assertEquals(limit, (opened.payload.items.single() as SendToTvItem.SubtitleFile).data.size)
        assertEquals(sealed.matchCode, opened.matchCode)
        assertEquals(CodecResult.Refused(SendToTvReason.INVALID_PAYLOAD), SendToTvEnvelope.sealForTv(file(limit + 1), tv.publicKey))
    }

    @Test fun sealingRefusesBadPayloadsAndBadTvKeys() {
        val tvKey = publicKey("tv")
        val addon = SendToTvItem.Addon("https://a.example/x")
        fun refused(items: List<SendToTvItem>, key: String = tvKey) = SendToTvEnvelope.sealForTv(SendToTvPayload(items), key)
        val invalid = CodecResult.Refused(SendToTvReason.INVALID_PAYLOAD)
        assertEquals(invalid, refused(emptyList()))
        assertEquals(invalid, refused(listOf(SendToTvItem.Addon("ftp://addon.example/manifest.json"))))
        assertEquals(invalid, refused(listOf(SendToTvItem.ApiKey("tmdb", "a b"))))
        assertEquals(CodecResult.Refused(SendToTvReason.BAD_KEY), refused(listOf(addon), DeviceCodecSupport.b64url(ByteArray(32))))
        assertEquals(CodecResult.Refused(SendToTvReason.MALFORMED), refused(listOf(addon), "short"))
        val usenet = SendToTvItem.UsenetProvider("N", "news.example.net", 563, true, "u", Char(0xD800).toString(), 4)
        assertEquals(invalid, refused(listOf(usenet)))
    }

    @Test fun freshKeysOnBothSidesRoundTripAndAgreeOnTheCode() {
        val session = SendToTvKeyPair.generate()
        val payload = payloadOf(canonicalPayload("everything at once"))
        val sealed = (SendToTvEnvelope.sealForTv(payload, session.publicKey) as CodecResult.Ok).value
        assertTrue(sealed.matchCode.matches(Regex("^[0-9]{6}$")))
        val opened = (SendToTvEnvelope.openOnTv(sealed.envelope, session) as CodecResult.Ok).value
        assertEquals(sealed.matchCode, opened.matchCode)
        assertEquals(encoded(payload), encoded(opened.payload))
        assertEquals(CodecResult.Refused(SendToTvReason.UNREADABLE), SendToTvEnvelope.openOnTv(sealed.envelope, SendToTvKeyPair.generate()))
    }

    private companion object {
        fun bytes(text: String): ByteArray = requireNotNull(DeviceCodecSupport.unb64url(text)) { "fixture base64url" }

        fun keysOf(value: JSONObject): Set<String> = value.keys().asSequence().toSet()

        fun objects(array: JSONArray): List<JSONObject> = (0 until array.length()).map(array::getJSONObject)

        fun strings(array: JSONArray): List<String> = (0 until array.length()).map(array::getString)

        /** The shared fixtures live at the repository root; Gradle runs unit tests from the module directory. */
        fun sharedFixture(name: String): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/tests/fixtures/$name") }
                .firstOrNull(File::isFile) ?: error("Shared send-to-TV fixture $name is unavailable")
        }
    }
}
