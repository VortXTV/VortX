package com.vortx.android.ui.badges

import java.io.File
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody
import okio.Buffer
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SourceBadgePackTest {
    private val fixture = """{"version":1,"style":"tinted","order":["quality","range","audio","sourceType","codec","direct","size","seeders","languages"],"hidden":[],"tints":{"audio":"#E9AC55"}}"""
    private val catalog = BadgeCatalogue(JSONObject(File("src/main/res/raw/source_badges.json").readText()))

    @Test fun strictCrossClientRoundTripContainsOnlyPresentation() {
        val pack = checkNotNull(BadgePack.decode(fixture))
        assertEquals("tinted", pack.style)
        assertEquals(badgeCategories, pack.order)
        assertEquals(mapOf("audio" to "#E9AC55"), pack.tints)
        val output = pack.toggle("quality").move("size", -1)
        assertEquals(output, BadgePack.decode(output.json()))
        assertEquals(setOf("version", "style", "order", "hidden", "tints"), JSONObject(output.json()).keys().asSequence().toSet())
        assertEquals(pack, BadgePack.decode(fixture.lowercase().replace("sourcetype", "sourceType")))
        assertEquals(pack, BadgePack.decode(fixture.padEnd(65536)))
    }

    @Test fun malformedPackCannotBePartiallyApplied() {
        val original = checkNotNull(BadgePack.decode(fixture))
        listOf(
            fixture + " garbage", fixture.padEnd(65537), " ".repeat(65535) + "é",
            fixture.replaceFirst(":1", ":true"), fixture.replaceFirst(":1", ":1.0"), fixture.replaceFirst(":1", ":2"),
            fixture.replaceFirst(":1", ":1,\"version\":1"), fixture.replaceFirst(":1", ":1,\"extension\":{}"),
            fixture.replaceFirst("\"style\"", "style"), fixture.replace("tinted", "custom"),
            fixture.replace("\"quality\",", ""), fixture.replace("quality", "audio"), fixture.replace("quality", "warning"),
            fixture.replace("[]", "[\"cached\"]"), fixture.replace("[]", "[\"quality\",\"quality\"]"),
            fixture.replace("[]", "[null]"), fixture.replace("[]", "{}"), fixture.replace("[]", "null"),
            fixture.replace("\"audio\":", "\"warning\":"), fixture.replace("#E9AC55", "#zz0022"),
            fixture.replace("\"#E9AC55\"", "null"), fixture.replace("#E9AC55", "E9AC55"),
            fixture.replace("\"audio\":", "\"audio\":\"#123456\",\"audio\":"),
            fixture.replace("\"hidden\":[],", ""), fixture.replace("\"tints\"", "\"colours\""),
            fixture.replaceFirst(":1", ":2,\"filters\":[{\"name\":\"Audio\",\"isEnabled\":true}]"),
            "{'filters': []}", """{"filters":[{"name":"anything","isEnabled":true}]}""",
        ).forEach { input ->
            assertNull(input.take(200), BadgePack.preview(input, original))
            assertEquals(BadgePack("tinted", tints = mapOf("audio" to "#E9AC55")), original)
        }
    }

    @Test fun customColourInputRequiresSixHexDigitsAndKeepsLeadingZeros() {
        assertEquals("#00ACFF", badgeColourInput("#00acff"))
        assertEquals("#00ACFF", badgeColourInput("00acff"))
        for (invalid in listOf("", "#abcd", "##00ACFF", "red", "#abcd1234", "4.2 GB")) {
            assertNull(badgeColourInput(invalid))
        }
    }

    @Test fun presetAndRemoteMovesPreserveCustomTintsAndBoundaries() {
        val initial = checkNotNull(BadgePack.decode(fixture))
        val essentials = initial.preset(BadgePreset.Essentials)
        assertEquals(listOf("quality", "range", "audio", "size", "languages"), essentials.order.filterNot(essentials.hidden::contains))
        assertEquals(essentials, essentials.move("quality", -1))
        assertEquals(essentials, essentials.move("languages", 1))
        assertEquals(essentials, essentials.toggle("size").toggle("size"))
        assertEquals("audio", essentials.move("audio", -1).order[1])
        val technical = essentials.preset(BadgePreset.Technical)
        assertEquals(listOf("quality", "codec"), technical.order.take(2))
        assertEquals(initial, technical.preset(BadgePreset.All))
        assertEquals(technical, BadgePack.decode(technical.json()))
        assertEquals(initial.tints, technical.tints)
        assertEquals(initial.style, technical.style)
    }

    @Test fun crossCategoryOrderingKeepsWarningsAndOmitsHiddenFactsFromSpeech() {
        val pack = BadgePack("classic", badgeCategories.reversed(), setOf("audio", "quality"))
        val pills = listOf("DV", "HDR10+", "ATMOS 7.1", "CAM", "Unrecognised")
        val facts = listOf("Remux", "HEVC", "Direct", "4.2 GB", "1 seeder", "EN ES")
        val rendered = pack.arrange(catalog, "4K", pills, facts)
        assertEquals(listOf("CAM", "Unrecognised", "EN ES", "1 seeder", "4.2 GB", "Direct", "HEVC", "Remux", "DV", "HDR10+"),
            rendered.map { it.raw })
        val spoken = rendered.joinToString { it.spoken }
        assertTrue(spoken.contains("Cam recording"))
        assertTrue(spoken.contains("Dolby Vision"))
        assertFalse(spoken.contains("Atmos"))
        assertFalse(spoken.contains("4K"))
        assertEquals(listOf("CAM", "Unrecognised"), pack.copy(hidden = badgeCategories.toSet())
            .arrange(catalog, "4K", pills, facts).map { it.raw })
        assertTrue(pack.arrange(catalog, null, emptyList(), emptyList()).isEmpty())
        assertEquals("ATMOS 7.1", pills[2])
    }

    @Test fun projectedFiltersKeepOnlyKnownPresentationAndNeverCarryMatchersOrArt() {
        val external = """{"filters":[{"name":"Dolby Vision","isEnabled":true,"tagColor":"#aaFF00","pattern":"(a+)+$","art":"https://example.invalid/a"},
            {"name":"Size","isEnabled":false},{"name":"Unknown","isEnabled":true},{"name":"CAM","isEnabled":false}]}"""
        val base = BadgePack("plain", tints = mapOf("codec" to "#001122"))
        val preview = checkNotNull(BadgePack.preview(external, base))
        assertEquals(2, preview.projected)
        assertEquals(2, preview.skipped)
        assertEquals("tinted", preview.pack.style)
        assertEquals(listOf("range", "size"), preview.pack.order.take(2))
        assertEquals(setOf("size"), preview.pack.hidden)
        assertEquals(mapOf("range" to "#AAFF00"), preview.pack.tints)
        assertFalse(preview.pack.json().contains("pattern"))
        assertFalse(preview.pack.json().contains("example.invalid"))
        assertNull(BadgePack.decode(external))
        assertNull(BadgePack.preview(external.replace("true", "\"true\""), base))
        assertEquals(0, checkNotNull(BadgePack.preview(fixture, base)).projected)
    }

    @Test fun rejectAnInvalidMappedColourEvenAfterAValidCategoryWithoutChangingTheDraft() {
        val base = BadgePack("plain", badgeCategories.reversed(), setOf("languages"), mapOf("audio" to "#001122"))
        val saved = base.json()
        val external = """{"filters":[{"name":"Size","isEnabled":false,"tagColor":"#112233"},
            {"name":"DV","isEnabled":true,"tagColor":VALUE}]}"""
        val badStrings = listOf("invalid", "", "ffffff", "#abc", "#12345678", "#1234ＦＦ").map(JSONObject::quote)
        for (value in badStrings + listOf("12", "true", "[]", "{}")) {
            assertNull(value, BadgePack.preview(external.replace("VALUE", value), base))
            assertEquals(saved, base.json())
        }
        val valid = checkNotNull(BadgePack.preview(external.replace("VALUE", "null"), base))
        assertEquals(mapOf("size" to "#112233"), valid.pack.tints)
        assertEquals(setOf("size"), valid.pack.hidden)
        assertEquals(listOf("size", "range") + badgeCategories.filterNot { it in setOf("size", "range") }, valid.pack.order)
    }

    @Test fun firstRecognisedFilterOwnsTheCategoryAndEveryFilterHasTypedFields() {
        val external = """{"filters":[{"name":"DV","isEnabled":false,"tagColor":"#abcdef"},
            {"name":"HDR","isEnabled":true,"tagColor":"#000000"},
            {"name":"Audio Format","isEnabled":true,"tagColor":"#aabbee"},
            {"name":"Unknown","isEnabled":true,"tagColor":"unsupported"}]}"""
        val draft = BadgePack("classic", badgeCategories.reversed(), setOf("quality"), mapOf("codec" to "#123456"))
        val review = checkNotNull(BadgePack.preview(external, draft))
        assertEquals(2, review.projected)
        assertEquals(2, review.skipped)
        assertEquals(listOf("range", "audio", "quality"), review.pack.order.take(3))
        assertEquals(setOf("range"), review.pack.hidden)
        assertEquals(mapOf("range" to "#ABCDEF", "audio" to "#AABBEE"), review.pack.tints)
        assertEquals(review, BadgePack.preview(external.replace("#000000", "unsupported"), draft))
        assertNull(BadgePack.preview(external.replace(JSONObject.quote("#000000"), "12"), draft))
        assertNull(BadgePack.preview(external.replace(JSONObject.quote("unsupported"), "true"), draft))
    }

    @Test fun explicitHttpsImportRejectsUnsafeAddressesBeforeOpeningAConnection() {
        val valid = checkNotNull(BadgePackDownload.request("https://example.org/badges.json"))
        assertTrue(valid.isHttps)
        assertNull(valid.header("Authorization"))
        assertNull(valid.header("Cookie"))
        listOf("file:///data/private", "http://example.org/file", "https://user:pass@example.org/x",
            "https://127.0.0.1", "https://10.0.1.1/test", "https://[::1]/", "https://localhost/test",
            "https://example.org/a#secret", "https://example.org/a?token=secret", "https://example.org:8443/a",
            "https://example.org\\@localhost/example", "https://example.org/" + "a".repeat(4096)).forEach {
            assertNull(it, BadgePackDownload.request(it))
        }
    }

    @Test fun oneShotResponseMustBeBoundedUtf8AndNeverARedirect() {
        val request = checkNotNull(BadgePackDownload.request("https://example.org/layout.json"))
        fun result(bytes: ByteArray, code: Int = 200) = Response.Builder().request(request).code(code)
            .message("Test").protocol(Protocol.HTTP_1_1).body(bytes.toResponseBody())
            .build().use { BadgePackDownload.preview(it, BadgePack()) }
        assertEquals(BadgePack.decode(fixture), result(fixture.toByteArray())?.pack)
        assertNull(result(fixture.toByteArray(), 302))
        assertNull(result(fixture.padEnd(65537).toByteArray()))
        assertNull(result(byteArrayOf(0xC0.toByte(), 0xAF.toByte())))
    }

    @Test fun unadvertisedLengthCannotBypassTheDownloadLimit() {
        val request = checkNotNull(BadgePackDownload.request("https://example.org/no-length.json"))
        val data = Buffer().writeUtf8(fixture.padEnd(2 * BadgePack.MAX_BYTES))
        val body = object : ResponseBody() {
            override fun contentLength() = -1L
            override fun contentType() = null
            override fun source() = data
        }
        val response = Response.Builder().request(request).code(200).message("OK").protocol(Protocol.HTTP_1_1)
            .body(body).build()
        response.use { assertNull(BadgePackDownload.preview(it, BadgePack())) }
        assertTrue(data.size >= BadgePack.MAX_BYTES)
    }

    @Test fun evenCanonicalSavedLayoutsUseTheExplicitNineCategoryOrder() {
        val pills = listOf("DV", "ATMOS 7.1")
        val facts = listOf("1.1 GB", "1 seeder", "EN ES", "Direct", "HEVC", "WEB")
        for (style in listOf("classic", "plain", "tinted")) {
            val rows = BadgePack(style).arrange(catalog, "4K", pills, facts)
            assertEquals(listOf("4K", "DV", "ATMOS 7.1", "WEB", "HEVC", "Direct", "1.1 GB", "1 seeder", "EN ES"),
                rows.map { it.raw })
        }
    }

    @Test fun localPresentationKeyIsDistinctAcrossOwnersAndOutsideTheLegacyPicker() {
        val own = checkNotNull(BadgeKeys.forProfile("A", "main"))
        assertFalse(own.pack in own.names)
        assertNotEquals(own.pack, BadgeKeys.forProfile("B", "main")!!.pack)
        assertNotEquals(own.pack, BadgeKeys.forProfile("A", "other")!!.pack)
        assertEquals(own.pack, BadgeKeys.forProfile("A", "main")!!.pack)
    }
}
