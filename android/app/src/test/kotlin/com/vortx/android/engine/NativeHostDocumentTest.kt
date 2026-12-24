package com.vortx.android.engine

import com.vortx.android.backup.BinaryPlist
import com.vortx.android.backup.SettingsBackup
import com.vortx.android.xperience.XperienceCollections
import com.vortx.android.xperience.XperienceImportNamespace
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.util.Base64
import java.util.Date

class NativeHostDocumentTest {
    private fun blob(domain: Map<String, Any>, edit: (JSONObject) -> Unit = {}): String {
        val bytes = requireNotNull(SettingsBackup.encode(domain, "tv.vortx", "VortX", Date(0)))
        val envelope = JSONObject(String(bytes, Charsets.UTF_8)); edit(envelope)
        return Base64.getEncoder().encodeToString(envelope.toString().toByteArray(Charsets.UTF_8))
    }
    private fun envelope(blob: String) = JSONObject(String(Base64.getDecoder().decode(blob), Charsets.UTF_8))
    private fun rawDomain(blob: String): Map<*, *> = BinaryPlist.decode(Base64.getDecoder().decode(envelope(blob).getString("payloadBase64"))) as Map<*, *>
    private fun paths(result: JSONObject): List<String> = result.getJSONArray("excludedCredentialPaths").let { rows ->
        (0 until rows.length()).map(rows::getString)
    }
    private fun failure(document: JSONObject, phrase: String) {
        val error = runCatching { NativeHostDocument.archive(document) }.exceptionOrNull()
        assertTrue("Expected '$phrase', got $error", error is IllegalArgumentException && error.message.orEmpty().contains(phrase))
    }

    @Test fun `imported collection titles survive preview and storage without exempting other strings`() {
        val document = XperienceCollections.parse(
            """[{"id":"c","title":"Imported","folders":[{"id":"f","title":"Imported","sources":[]}]}]""".toByteArray())
        val edit = XperienceImportNamespace.append(document, "Saved")
        fun payload() = JSONObject(OHJson.utf8(edit.value()))
        fun account(field: String, value: Any = payload()): JSONObject {
            val entry = JSONObject().put("actor", edit.namespace.toString()).put("clock", 1).put("value", value)
            val profile = JSONObject().put("fields", JSONObject().put(field, entry))
            return NativeHostPreferences.empty(VortxAccountScope("viewer.scope", edit.namespace.toString()))
                .put("profiles", JSONObject().put("viewer", profile))
        }

        for (source in listOf(payload(), account(edit.field), JSONObject().put("nativeHostPreferences", account(edit.field)))) {
            val result = NativeHostDocument.archive(source)
            assertTrue(NativeHostPreferences.equal(source, result.getJSONObject("document")))
            assertTrue(paths(result).isEmpty())
        }
        failure(account(edit.field + ".other"), "UTF-8")
        failure(JSONObject().put("future", account(edit.field)), "UTF-8")
        failure(JSONObject().put("future", JSONObject().put("nativeHostPreferences", account(edit.field))), "UTF-8")
        failure(account(edit.field, payload().toString()), "UTF-8")
        failure(account(edit.field, Base64.getEncoder().encodeToString(edit.value())), "UTF-8")
        failure(account(edit.field).put("schemaVersion", java.math.BigDecimal("1.0000000000000001")), "UTF-8")
        failure(payload().put("schemaVersion", java.math.BigDecimal("1.0000000000000001")), "UTF-8")
        failure(JSONObject().put("collections", payload().getJSONArray("collections")), "UTF-8")
        failure(payload().put("future", "Imported"), "UTF-8")
        val foreign = payload()
        foreign.getJSONArray("collections").getJSONObject(0).put("future", JSONObject().put("title", "Imported"))
        failure(foreign, "UTF-8")
        val secret = """{"password":"synthetic"}"""
        val encoded = Base64.getEncoder().encodeToString(secret.toByteArray())
        for (text in listOf(secret, encoded)) {
            val value = payload()
            value.getJSONArray("collections").getJSONObject(0).put("title", text)
            assertEquals(listOf("/collections/0/title/password"), paths(NativeHostDocument.archive(value)))
            assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.requireCredentialFree(value) }
        }
        val malformed = payload()
        malformed.getJSONArray("collections").getJSONObject(0).put("title", encoded + "!")
        failure(malformed, "Malformed recognizable base64")
    }

    private fun addonSummary(name: String) = JSONObject()
        .put("transportUrl", "https://addons.example/CaseSensitive/manifest.json")
        .put("name", name)

    private fun addonDescriptor(name: String, description: String) = addonSummary(name)
        .put("manifest", JSONObject().put("id", "fixture.addon").put("name", name)
            .put("version", "1.0.0").put("description", description))

    @Test fun `native account source archive keeps tagged producer summaries and complete descriptors`() {
        val summary = addonSummary("[4K] [HDR] Movies")
        val descriptor = addonDescriptor("[TB⚡] Cinema", "{Community}: Film and TV")
        val source = JSONObject()
            .put("addons", JSONArray().put(summary))
            .put("vortx", JSONObject().put("addons", JSONArray().put(descriptor).put(summary)))
        val before = source.toString()
        val archived = nativeLegacySourceArchive(source)

        assertEquals(before, source.toString())
        assertTrue(NativeHostPreferences.equal(source, archived.getJSONObject("document")))
        assertTrue(paths(archived).isEmpty())
        // Complete descriptor display fields also appear in typed import material and registers.
        NativeHostDocument.requireCredentialFree(JSONObject().put("register", JSONObject().put("descriptor", descriptor)))
    }

    @Test fun `only owned summary arrays and qualified descriptor fields accept literal labels`() {
        val name = "[4K] Movies"
        val summary = addonSummary(name)
        val invalid = listOf(
            JSONObject().put("unknown", JSONObject().put("addons", JSONArray().put(summary))),
            JSONObject().put("addons", JSONArray().put(addonSummary(name).put("manifest", JSONObject.NULL))),
            JSONObject().put("addons", JSONArray().put(addonSummary(name).put("transportUrl", "file:///manifest.json"))),
            JSONObject().put("addons", JSONArray().put(addonSummary(name).put("manifest", JSONObject().put("name", name)))),
            JSONObject().put("addons", JSONArray().put(addonSummary("Fixture").put("future", name))),
            JSONObject().put("addons", JSONArray().put(addonSummary(JSONObject.quote(name)))),
        )
        invalid.forEach { failure(it, "structured settings data") }
    }

    @Test fun `structured or encoded data cannot hide behind an add-on display label`() {
        val secret = """{"token":"fixture-hidden","keep":true}"""
        val encoded = Base64.getEncoder().encodeToString(secret.toByteArray())
        val encodedWithBom = Base64.getEncoder().encodeToString(("\uFEFF" + secret).toByteArray())
        val encodedUtf16 = Base64.getEncoder().encodeToString(secret.toByteArray(Charsets.UTF_16LE))
        val tokenTag = "eyJ0b2tlbiI6InN5bnRoZXRpYyJ9"
        val wrappedTokenTag = Base64.getEncoder().withoutPadding().encodeToString(tokenTag.toByteArray())
        val malformed = listOf(
            "[RD] - $secret", "[RD]: \uFEFF$encoded", "[RD] [4K] $encodedWithBom",
            "[RD] $encodedUtf16", "[RD] bplist00broken", "[RD] - <?xml broken",
            "[true] trailing", "[RD] [123]", "[RD] \"quoted\"", "[[RD]] Movies",
            "[$tokenTag] Movies", "[RD] [$wrappedTokenTag] Movies", "[$tokenTag!] Movies", "[$secret] Movies",
            "[\uFEFF$tokenTag] Movies", "[eyJ0b2tlbiI6Ij8+Pz8ifQ!_] Movies",
        )
        for (label in malformed) {
            val source = JSONObject().put("addons", JSONArray().put(addonSummary(label)))
            assertTrue(runCatching { nativeLegacySourceArchive(source) }.isFailure)
        }
        for (carrier in listOf(secret, encoded)) {
            val descriptor = addonDescriptor("[4K] Movies", carrier).put("apiKey", "fixture-sibling")
            val source = JSONObject().put("descriptor", descriptor)
            val archive = NativeHostDocument.archive(source)
            assertEquals(listOf("/descriptor/apiKey", "/descriptor/manifest/description/token"), paths(archive))
            assertFalse(archive.toString().contains("fixture-hidden"))
            assertFalse(archive.toString().contains("fixture-sibling"))
            assertTrue(runCatching { NativeHostDocument.requireCredentialFree(source) }.isFailure)
        }
    }

    @Test fun `known credential carriers omitted with escaped deterministic paths no source mutation`() {
        val source = JSONObject().put("apiKeys", JSONObject().put("realdebrid", "hidden-value"))
            .put("nativeProviderCredentials", JSONObject().put("fields", JSONObject().put("tmdb", "hidden-register")))
            .put("a/b~c", JSONObject().put("access_token", "hidden-nested").put("keep", "yes"))
            .put("nativeSync", JSONObject().put("schemaVersion", 1).put("key", "movie:authToken"))
            .put("activeProfile", "device-selection")
        val before = source.toString(); val result = NativeHostDocument.archive(source)
        assertEquals(before, source.toString())
        assertEquals(listOf("/apiKeys", "/a~1b~0c/access_token", "/nativeProviderCredentials"), paths(result))
        assertFalse(result.toString().contains("hidden-register"))
        assertFalse(result.toString().contains("hidden-value")); assertFalse(result.toString().contains("hidden-nested"))
        val document = result.getJSONObject("document")
        assertEquals("movie:authToken", document.getJSONObject("nativeSync").getString("key"))
        assertEquals("device-selection", document.getString("activeProfile"))
        assertEquals(result.toString(), NativeHostDocument.archive(source).toString())
    }

    private fun libraryRow(title: String) = JSONObject().put("id", "tt0816692").put("type", "movie")
        .put("name", title).put("poster", "").put("v", "").put("t", 120).put("d", 600)
        .put("lastWatched", "2026-01-01T00:00:00.123Z")

    @Test fun `watch context names and row budgets require the actual movie or episode identity`() {
        val profile = "10000000-0000-0000-0000-000000000001"
        fun document(key: String, row: JSONObject): JSONObject {
            val watch = JSONObject().put("contexts", JSONObject().put(key, row))
            val native = JSONObject().put("schemaVersion", 3).put("scope", "account.fixture")
                .put("ownerProfileId", profile).put("watches", JSONObject().put(profile, watch))
            return JSONObject().put("nativeSync", native)
        }
        fun allowance(source: JSONObject) = NativeAccountRows.allowance(source, NativeAccountRows.Scan.FILE)
        val episode = JSONObject().put("metaId", "tt1").put("videoId", "tt1:1:2").put("type", "series").put("name", "It")
        val movie = JSONObject().put("metaId", "tt2").put("type", "movie").put("name", "Interstellar")
        for ((key, row) in listOf("tt1:1:2" to episode, "tt2" to movie)) {
            val source = document(key, row)
            NativeHostDocument.requireCredentialFree(source)
            assertEquals(1 + row.length(), allowance(source))
        }
        for (bad in listOf(document("tt1", episode), document("tt3", movie),
            document("tt2", JSONObject(movie.toString()).put("videoId", JSONObject.NULL)),
            document("tt2", JSONObject(movie.toString()).put("videoId", "")),
            document("tt2", JSONObject(movie.toString()).put("type", "series")))) {
            assertEquals(0, allowance(bad))
            assertTrue(runCatching { NativeHostDocument.requireCredentialFree(bad) }.isFailure)
        }
        val hidden = document("tt1:1:2", episode.put("extra", JSONObject().put("token", "synthetic-hidden")))
        assertTrue(runCatching { NativeHostDocument.requireCredentialFree(hidden) }.isFailure)
    }

    @Test fun `movie names survive account credential inspection exactly`() {
        val child = "10000000-0000-0000-0000-000000000001"
        for (name in listOf("Film", "Interstellar", "Inception", "Iron Man", "It", "It: Chapter Two", "Wyatt Earp",
            "Inside Out", "[REC] 2", "[Oshi no Ko]: The Movie")) {
            val rows = JSONArray().put(libraryRow(name))
            val bucket = JSONObject().put("library", rows)
            val source = JSONObject().put("library", rows).put("vortx", JSONObject().put("library", rows)
                .put("byProfile", JSONObject().put(child, bucket)))
            val archive = nativeLegacySourceArchive(source)
            assertTrue(paths(archive).isEmpty())
            val clean = archive.getJSONObject("document")
            val v = clean.getJSONObject("vortx")
            for (container in listOf(clean, v, v.getJSONObject("byProfile").getJSONObject(child))) {
                assertEquals(name, container.getJSONArray("library").getJSONObject(0).getString("name"))
            }
        }
    }

    @Test fun `display names do not bless unrelated fields or nested credential carriers`() {
        val secret = """{"token":"synthetic-private-value"}"""
        fun encode(s: String) = Base64.getEncoder().encodeToString(s.toByteArray())
        val encoded = encode(secret)
        val plist = Base64.getEncoder().encodeToString(requireNotNull(BinaryPlist.encode(mapOf("authKey" to "synthetic-private-value"))))
        fun library(row: JSONObject) = JSONObject().put("library", JSONArray().put(row))
        fun refused(doc: JSONObject) {
            assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.requireCredentialFree(doc) }
        }
        for (title in listOf(secret, encoded, encode(encoded), encoded + "!", plist, JSONObject.quote(secret),
            "[HD] " + encoded, "[HD] " + secret, "[HD] " + plist, "[$encoded] Movie", "[true] title", "[unclosed")) {
            refused(library(libraryRow(title)))
        }
        for (suffix in listOf(secret, encoded, "$encoded!", encode(encoded), plist, "\uFEFF$encoded")) {
            refused(library(libraryRow("It: $suffix")))
            refused(library(libraryRow("It:\u00A0$suffix")))
            refused(library(libraryRow("It | $suffix")))
            refused(library(libraryRow("It \u2014 $suffix")))
            refused(library(libraryRow("Interstellar: $suffix")))
        }
        for (title in listOf("Inception", "Interstellar", "[REC] 2", encoded)) {
            refused(library(libraryRow("Film").put("future", title)))
            refused(library(libraryRow(title).apply { remove("id") }))
            refused(library(libraryRow(title).put("type", "other")))
            refused(JSONObject().put("unknown", library(libraryRow(title))))
            refused(JSONObject().put("library", JSONArray().put(libraryRow(title).toString())))
            refused(JSONObject().put("vortx", JSONObject().put("byProfile", JSONObject().put("unknown", library(libraryRow(title))))))
        }
        val source = library(libraryRow("Interstellar").put("extra", JSONObject().put("token", "synthetic-private-value")))
        assertEquals(listOf("/library/0/extra/token"), paths(NativeHostDocument.archive(source)))
        assertThrows(IllegalArgumentException::class.java) { nativeLegacySourceArchive(source) }
    }

    @Test fun `an invalid trailer cannot disguise a structured display value`() {
        val owner = "00000000-0000-0000-0000-00000000A11C"
        val secret = """{"token":"synthetic-private-value"}"""
        for (raw in listOf(secret, "[$secret]", JSONObject.quote(secret), JSONObject.quote("ordinary"))) {
            val bytes = raw.toByteArray() + 0xff.toByte()
            val disguised = Base64.getEncoder().encodeToString(bytes)
            for (name in listOf(disguised, "$disguised!")) {
                val row = libraryRow(name)
                for (doc in listOf(JSONObject().put("library", JSONArray().put(row)),
                    JSONObject().put("profile", JSONObject().put("name", name).put("id", owner).put("isOwner", true)),
                    JSONObject().put("watchlist.movie.dHQwODE2Njky", libraryRow(name).put("addedAt", 1)))) {
                    assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.requireCredentialFree(doc) }
                }
            }
        }
    }

    @Test fun `a name needs a direct schema and a matching identity`() {
        val owner = "00000000-0000-0000-0000-00000000A11C"
        val profile = JSONObject().put("name", "It").put("id", owner).put("isOwner", true)
        val row = libraryRow("It")
        val saved = JSONObject().put("kind", "profile_saved_overlay").put("profileId", owner)
            .put("receipt", JSONObject(row.toString()).apply { put("_id", remove("id")) })
        val pending = JSONObject().put("schemaVersion", 1).put("ownerProfileId", owner).put("scope", "test")
            .put("receipts", JSONArray().put(saved))
        val libs = JSONObject().put(owner, JSONObject().put("items", JSONArray().put(row)))
        val native = JSONObject().put("ownerProfileId", owner).put("libraries", libs)
        val future = JSONObject().put("watchlist.movie.dHQwODE2Njky", JSONObject().put("future", libraryRow("It").put("addedAt", 1)))
        for (doc in listOf(pending, future,
            JSONObject().put("future", profile.toString()),
            JSONObject().put("future", Base64.getEncoder().encodeToString(profile.toString().toByteArray())),
            JSONObject().put("result", JSONArray().put(row)),
            JSONObject().put("nativeSync", native.put("schemaVersion", java.math.BigDecimal("1.0000000000000001"))),
            JSONObject().put("vortx", JSONObject().put("byProfile", JSONObject().put("10000000-0000-0000-0000-000000000001",
                JSONObject().put("ownerHistory", JSONArray().put(row))))))) {
            assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.requireCredentialFree(doc) }
        }
    }

    @Test fun `a typed bootstrap digest is identity and does not exempt the aggregate`() {
        val hash = "e9" + "a".repeat(62)
        val receipt = JSONObject().put("aggregate", JSONObject().put("editedAt", 1))
            .put("legacyImportFingerprint", hash)
        NativeHostDocument.requireCredentialFree(receipt)
        receipt.getJSONObject("aggregate").put("token", "synthetic-private-value")
        assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.requireCredentialFree(receipt) }
        assertThrows(IllegalArgumentException::class.java) {
            NativeHostDocument.requireCredentialFree(JSONObject().put("legacyImportFingerprint", hash))
        }
    }

    @Test fun `configured URLs and literal library key values are never redacted`() {
        val url = "https://example.com/Token-AbC/manifest.json?apiKey=ConfiguredValue"
        val source = JSONObject().put("addons", JSONArray().put(JSONObject().put("transportUrl", url)))
            .put("library", JSONArray().put(JSONObject().put("key", "movie:password")))
            .put("vortx", JSONObject().put("deletedAddonsTs", JSONObject().put(url, JSONObject().put("removedAt", 123.5))))
        val result = NativeHostDocument.archive(source)
        assertEquals(url, result.getJSONObject("document").getJSONArray("addons").getJSONObject(0).getString("transportUrl"))
        assertEquals("movie:password", result.getJSONObject("document").getJSONArray("library").getJSONObject(0).getString("key"))
        assertEquals(123.5, result.getJSONObject("document").getJSONObject("vortx").getJSONObject("deletedAddonsTs").getJSONObject(url).getDouble("removedAt"), 0.0)
        assertTrue(paths(result).isEmpty())
    }

    @Test fun `settings retain nonsecret device keys dates roster Data and unknown envelope metadata`() {
        val date = Date(1720000000123)
        val roster = "[{\"id\":\"profile\",\"name\":\"Viewer\",\"pin\":\"sha256:hash\"}]".toByteArray()
        val sourceBlob = blob(linkedMapOf("stremiox.profiles" to roster, "stremiox.serverURL" to "http://127.0.0.1:11470",
            "stremiox.profiles.active" to "profile", "unknown.date" to date, "unknown.number" to 42L,
            "kcfallback.account" to "must-remove", "unknown.future" to listOf(true, "hello"))) {
            it.put("futureHeader", JSONObject().put("version", 7)).put("createdAt", "2026-01-01T00:00:00.123456Z")
        }
        val result = NativeHostDocument.archive(JSONObject().put("settings", sourceBlob))
        val cleanBlob = result.getJSONObject("document").getString("settings")
        val domain = rawDomain(cleanBlob)
        assertEquals("http://127.0.0.1:11470", domain["stremiox.serverURL"])
        assertEquals("profile", domain["stremiox.profiles.active"]); assertEquals(date, domain["unknown.date"])
        assertEquals(42L, domain["unknown.number"]); assertEquals(listOf(true, "hello"), domain["unknown.future"])
        assertTrue(domain["stremiox.profiles"] is ByteArray)
        assertEquals("Viewer", JSONArray(String(domain["stremiox.profiles"] as ByteArray)).getJSONObject(0).getString("name"))
        assertFalse(domain.containsKey("kcfallback.account"))
        assertEquals(listOf("/settings/payloadBase64/kcfallback.account"), paths(result))
        assertEquals("2026-01-01T00:00:00.123456Z", envelope(cleanBlob).getString("createdAt"))
        assertEquals(7, envelope(cleanBlob).getJSONObject("futureHeader").getInt("version"))
        assertEquals(domain.size, envelope(cleanBlob).getInt("keyCount"))
    }

    @Test fun `nested JSON and plist Data remain Data while credentials are excluded`() {
        val innerJson = "{\"accessToken\":\"secret-json\",\"nested\":{\"key\":\"keep\"}}".toByteArray()
        val innerPlist = requireNotNull(BinaryPlist.encode(mapOf("password" to "secret-plist", "date" to Date(0), "safe" to listOf(1L, false))))
        val sourceBlob = blob(mapOf("jsonData" to innerJson, "plistData" to innerPlist,
            "jsonString" to "{\"refreshToken\":\"secret-string\",\"value\":12}"))
        val result = NativeHostDocument.archive(JSONObject().put("settings", sourceBlob))
        val clean = rawDomain(result.getJSONObject("document").getString("settings"))
        val json = JSONObject(String(clean["jsonData"] as ByteArray))
        assertFalse(json.has("accessToken")); assertEquals("keep", json.getJSONObject("nested").getString("key"))
        val plist = BinaryPlist.decode(clean["plistData"] as ByteArray) as Map<*, *>
        assertFalse(plist.containsKey("password")); assertEquals(Date(0), plist["date"])
        assertTrue(clean["jsonString"] is String); assertEquals(12, JSONObject(clean["jsonString"] as String).getInt("value"))
        assertEquals(listOf("/settings/payloadBase64/jsonData/accessToken", "/settings/payloadBase64/jsonString/refreshToken",
            "/settings/payloadBase64/plistData/password"), paths(result))
    }

    @Test fun `opaque corrupt and unsupported settings are explicit failures`() {
        failure(JSONObject().put("settings", "not base64!"), "base64")
        failure(JSONObject().put("settings", JSONObject()), "inspectable")
        failure(JSONObject().put("settings", blob(mapOf("opaque" to byteArrayOf(1, 2, 3)))), "Opaque settings data")
        failure(JSONObject().put("settings", blob(mapOf("invalidUtf8" to byteArrayOf(0xc3.toByte(), 0x28)))), "UTF-8")
        failure(JSONObject().put("settings", blob(mapOf("safe" to "yes")) { it.put("schema", 99) }), "Unsupported settings schema")
    }

    @Test fun `account restore holds unreadable preferences in the inspected copy only`() {
        val roster = """[{"id":"profile","name":"Viewer"}]""".toByteArray()
        val brokenKey = "stremiox.seriesSourceSticky.fixture/~"
        val sourceBlob = blob(mapOf(SettingsBackup.ROSTER_KEY to roster, "vortx.theme" to "dark",
            brokenKey to mapOf("accessToken" to "fixture", "bingeGroup" to "["),
            "opaque" to byteArrayOf(0xc3.toByte(), 0x28), "kcfallback.account" to "fixture")) {
            it.put("futureHeader", JSONObject().put("version", 7))
        }
        val source = JSONObject().put("settings", sourceBlob)
        val archive = nativeLegacySourceArchive(source, holdUnreadableSettings = true)
        val inspected = archive.getJSONObject("document")
        val clean = inspected.getString("settings")
        val domain = rawDomain(clean)

        assertEquals(sourceBlob, source.getString("settings"))
        assertEquals(setOf(SettingsBackup.ROSTER_KEY, "vortx.theme"), domain.keys)
        assertArrayEquals(roster, domain[SettingsBackup.ROSTER_KEY] as ByteArray)
        assertEquals("dark", domain["vortx.theme"])
        assertEquals(2, envelope(clean).getInt("keyCount"))
        assertEquals(7, envelope(clean).getJSONObject("futureHeader").getInt("version"))
        assertEquals(listOf("/settings/payloadBase64/kcfallback.account", "held:/settings/payloadBase64/opaque",
            "held:/settings/payloadBase64/stremiox.seriesSourceSticky.fixture~1~0"), paths(archive))
        NativeHostDocument.requireCredentialFree(inspected)
        assertThrows(IllegalArgumentException::class.java) { nativeLegacySourceArchive(source) }
        assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.requireCredentialFree(source) }
    }

    @Test fun `account restore still rejects unreadable roster and settings envelope`() {
        val unreadable = listOf(
            JSONObject().put("settings", blob(mapOf(SettingsBackup.ROSTER_KEY to "[".toByteArray()))),
            JSONObject().put("settings", blob(mapOf("broken" to "[")) { it.put("schema", 99) }),
            JSONObject().put("settings", "not base64!"),
            JSONObject().put("otherCarrier", envelope(blob(mapOf("broken" to "[")))),
            JSONObject().put("unknown", "["),
        )
        for (source in unreadable) {
            assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.accountRestoreArchive(source) }
        }
    }

    @Test fun `large title lists retain every row but never shield credentials or untyped siblings`() {
        val scope = VortxAccountScope("account.test", "00000000-0000-0000-0000-000000000001")
        val titles = JSONArray()
        repeat(15_000) { titles.put(JSONObject().put("type", "movie").put("id", "tt$it").put("name", "Film $it")) }
        val source = JSONObject().put("vortx", JSONObject().put("library", titles))
        failure(source, "inspection limits")
        val retained = NativeHostDocument.archiveAccount(source, scope, false)
        val library = retained.getJSONObject("document").getJSONObject("vortx").getJSONArray("library")
        assertEquals(15_000, library.length())
        assertEquals("Film 14999", library.getJSONObject(14_999).getString("name"))
        val last = titles.getJSONObject(14_999)
        last.put("password", "fixture")
        assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.requireAccountCredentialFree(source, scope) }
        last.remove("password")
        last.put("extra", JSONArray().apply { repeat(100_000) { put(JSONObject.NULL) } })
        assertThrows(IllegalArgumentException::class.java) { NativeHostDocument.archiveAccount(source, scope, true) }
    }

    @Test fun `account restore still rejects ambiguous credentials and inspection limit failures`() {
        var tooDeep: Any = "value"
        repeat(68) { tooDeep = listOf(tooDeep) }
        val invalid = listOf(
            blob(mapOf("broken" to mapOf("ambiguousToken" to "fixture"))),
            blob(mapOf("deep" to tooDeep)),
        )
        for (value in invalid) {
            assertThrows(IllegalArgumentException::class.java) {
                NativeHostDocument.accountRestoreArchive(JSONObject().put("settings", value))
            }
        }
    }

    @Test fun `ambiguous secret-like unmatched field fails rather than guessing`() {
        for (key in listOf("serviceToken", "secretMaterial", "credentialHints", "providerAuthKey")) {
            failure(JSONObject().put(key, "sensitive-value-must-not-be-in-error"), "Ambiguous credential-like")
            failure(JSONObject().put("settings", blob(mapOf(key to "hidden"))), "Ambiguous credential-like")
        }
    }

    @Test fun `JSON arrays and nested structures scrub all known vocabulary`() {
        val names = listOf("auth", "authKey", "password", "apiKey", "apiKeys", "authorization", "bearer", "dataKey",
            "token", "accessToken", "refreshToken", "authToken", "clientSecret", "credentials")
        val array = JSONArray(names.map { JSONObject().put(it, "hidden").put("safe", true) })
        val result = NativeHostDocument.archive(JSONObject().put("rows", array))
        assertEquals(names.size, paths(result).size)
        assertFalse(result.getJSONObject("document").toString().contains("hidden"))
        assertEquals(names.size, result.getJSONObject("document").getJSONArray("rows").length())
    }

    @Test fun `empty Data and null unknown fields are preserved safely`() {
        val result = NativeHostDocument.archive(JSONObject().put("future", JSONObject.NULL).put("settings", blob(mapOf("empty" to byteArrayOf()))))
        assertTrue(result.getJSONObject("document").isNull("future"))
        assertArrayEquals(byteArrayOf(), rawDomain(result.getJSONObject("document").getString("settings"))["empty"] as ByteArray)
    }

    @Test fun `JSON inside JSON strings is inspected recursively in settings Data and root document`() {
        val nested = JSONObject().put("accessToken", "nested-secret").put("safe", "yes").toString()
        val wrapped = JSONObject().put("nested", nested).toString()
        val source = JSONObject().put("futureStructuredString", wrapped)
            .put("settings", blob(mapOf("jsonData" to wrapped.toByteArray(Charsets.UTF_8))))
        val result = NativeHostDocument.archive(source)
        val clean = result.getJSONObject("document")
        assertEquals("yes", JSONObject(JSONObject(clean.getString("futureStructuredString")).getString("nested")).getString("safe"))
        assertFalse(clean.getString("futureStructuredString").contains("nested-secret"))
        val data = rawDomain(clean.getString("settings"))["jsonData"] as ByteArray
        val child = JSONObject(JSONObject(String(data, Charsets.UTF_8)).getString("nested"))
        assertFalse(child.has("accessToken")); assertEquals("yes", child.getString("safe"))
        assertEquals(listOf("/futureStructuredString/nested/accessToken", "/settings/payloadBase64/jsonData/nested/accessToken"), paths(result))
        failure(JSONObject().put("futureStructuredString", "{uninspectable"), "structured settings data")
    }

    @Test fun `noncredential structured strings Data and whole settings preserve exact original bytes`() {
        val structured = " { \"z\" : 1, \"a\" : [ true, false ] } "
        val data = structured.toByteArray(Charsets.UTF_8)
        val sourceBlob = blob(mapOf("futureData" to data, "futureString" to structured))
        val result = NativeHostDocument.archive(JSONObject().put("future", structured).put("settings", sourceBlob))
        assertEquals(structured, result.getJSONObject("document").getString("future"))
        assertEquals(sourceBlob, result.getJSONObject("document").getString("settings"))
        assertTrue(paths(result).isEmpty())

        // A different credential field forces settings re-encoding; unrelated Data/String must still
        // retain their exact bytes and spacing, not merely an equivalent parsed object.
        val redacted = NativeHostDocument.archive(JSONObject().put("settings", blob(mapOf("futureData" to data,
            "futureString" to structured, "kcfallback.account" to "hidden"))))
        val domain = rawDomain(redacted.getJSONObject("document").getString("settings"))
        assertArrayEquals(data, domain["futureData"] as ByteArray); assertEquals(structured, domain["futureString"])
    }

    @Test fun `base64 JSON and plist strings outside settings scrub known credentials recursively`() {
        fun encoded(text: String) = Base64.getEncoder().encodeToString(text.toByteArray(Charsets.UTF_8))
        val json = encoded(JSONObject().put("authKey", "hidden-json").put("safe", true).toString())
        val plist = Base64.getEncoder().encodeToString(requireNotNull(BinaryPlist.encode(mapOf("password" to "hidden-plist", "when" to Date(0), "count" to 8L))))
        val array = encoded(JSONArray().put(JSONObject().put("refreshToken", "hidden-array").put("key", "movie:tt123")).toString())
        val result = NativeHostDocument.archive(JSONObject().put("futureJson", json).put("futurePlist", plist).put("futureArray", array))
        val clean = result.getJSONObject("document")
        assertTrue(envelope(clean.getString("futureJson")).getBoolean("safe")); assertFalse(envelope(clean.getString("futureJson")).has("authKey"))
        val decodedPlist = BinaryPlist.decode(Base64.getDecoder().decode(clean.getString("futurePlist"))) as Map<*, *>
        assertFalse(decodedPlist.containsKey("password")); assertEquals(Date(0), decodedPlist["when"]); assertEquals(8L, decodedPlist["count"])
        val decodedArray = JSONArray(String(Base64.getDecoder().decode(clean.getString("futureArray")), Charsets.UTF_8))
        assertFalse(decodedArray.getJSONObject(0).has("refreshToken")); assertEquals("movie:tt123", decodedArray.getJSONObject(0).getString("key"))
        assertEquals(listOf("/futureArray/0/refreshToken", "/futureJson/authKey", "/futurePlist/password"), paths(result))
    }

    @Test fun `nested backup envelopes inspect plist payloads and preserve unknown headers in every carrier`() {
        val backup = blob(mapOf("kcfallback.account" to "hidden", "stremiox.serverURL" to "http://127.0.0.1:11470", "future" to 9L)) {
            it.put("futureHeader", JSONObject().put("stable", "yes"))
        }
        val source = JSONObject().put("objectCarrier", envelope(backup)).put("textCarrier", envelope(backup).toString())
            .put("base64Carrier", backup)
        val result = NativeHostDocument.archive(source).getJSONObject("document")
        val carriers = listOf(result.getJSONObject("objectCarrier"), JSONObject(result.getString("textCarrier")), envelope(result.getString("base64Carrier")))
        for (carrier in carriers) {
            val domain = BinaryPlist.decode(Base64.getDecoder().decode(carrier.getString("payloadBase64"))) as Map<*, *>
            assertFalse(domain.containsKey("kcfallback.account")); assertEquals(9L, domain["future"])
            assertEquals("http://127.0.0.1:11470", domain["stremiox.serverURL"])
            assertEquals("yes", carrier.getJSONObject("futureHeader").getString("stable")); assertEquals(2, carrier.getInt("keyCount"))
        }
        val archived = NativeHostDocument.archive(source)
        assertEquals(listOf("/base64Carrier/payloadBase64/kcfallback.account", "/objectCarrier/payloadBase64/kcfallback.account",
            "/textCarrier/payloadBase64/kcfallback.account"), paths(archived))
    }

    @Test fun `base64 structures recurse inside settings strings Data and encoded JSON string wrappers`() {
        fun encoded(text: String) = Base64.getEncoder().encodeToString(text.toByteArray(Charsets.UTF_8))
        val nested = JSONObject().put("accessToken", "hidden").put("value", "keep").toString()
        val encodedJsonString = encoded(JSONObject.quote(nested))
        val doubleEncoded = encoded(encoded(nested))
        val source = JSONObject().put("quoted", encodedJsonString).put("double", doubleEncoded)
            .put("settings", blob(mapOf("futureString" to encoded(nested), "futureData" to encoded(nested).toByteArray(Charsets.UTF_8))))
        val result = NativeHostDocument.archive(source)
        val clean = result.getJSONObject("document")
        val decodedQuoted = org.json.JSONTokener(String(Base64.getDecoder().decode(clean.getString("quoted")), Charsets.UTF_8)).nextValue() as String
        assertEquals("keep", JSONObject(decodedQuoted).getString("value")); assertFalse(JSONObject(decodedQuoted).has("accessToken"))
        val decodedDouble = JSONObject(String(Base64.getDecoder().decode(Base64.getDecoder().decode(clean.getString("double"))), Charsets.UTF_8))
        assertEquals("keep", decodedDouble.getString("value")); assertFalse(decodedDouble.has("accessToken"))
        val domain = rawDomain(clean.getString("settings"))
        assertFalse(envelope(domain["futureString"] as String).has("accessToken"))
        assertFalse(envelope(String(domain["futureData"] as ByteArray, Charsets.UTF_8)).has("accessToken"))
        assertEquals(listOf("/double/accessToken", "/quoted/accessToken", "/settings/payloadBase64/futureData/accessToken",
            "/settings/payloadBase64/futureString/accessToken"), paths(result))
    }

    @Test fun `opaque ordinary strings URLs and unchanged base64 retain exact original bytes`() {
        val safeJson = " { \"future\" : [1, 2, 3] } "
        val encoded = Base64.getEncoder().withoutPadding().encodeToString(safeJson.toByteArray(Charsets.UTF_8))
        val opaque = Base64.getEncoder().encodeToString(byteArrayOf(0xff.toByte(), 1, 2, 3))
        val url = "https://example.com/Config%2FAbC/manifest.json?opaque=$encoded"
        val source = JSONObject().put("safe", " \n$encoded\n ").put("opaque", opaque).put("text", "Ordinary viewing preference")
            .put("url", url).put("futureBackup", blob(mapOf("safe" to safeJson)))
        val result = NativeHostDocument.archive(source)
        for (key in source.keys()) assertEquals(source.getString(key), result.getJSONObject("document").getString(key))
        assertTrue(paths(result).isEmpty())
        val direct = envelope(source.getString("futureBackup"))
        val archivedDirect = NativeHostDocument.archive(JSONObject().put("direct", direct)).getJSONObject("document").getJSONObject("direct")
        assertEquals(direct.getString("payloadBase64"), archivedDirect.getString("payloadBase64"))
    }

    @Test fun `malformed recognizable base64 JSON plist and nested backups fail closed`() {
        fun encoded(text: String) = Base64.getEncoder().encodeToString(text.toByteArray(Charsets.UTF_8))
        failure(JSONObject().put("future", encoded("{uninspectable")), "structured settings data")
        failure(JSONObject().put("future", encoded("{\"safe\":true}") + "!"), "Malformed recognizable base64")
        failure(JSONObject().put("future", "ey!"), "Malformed recognizable base64")
        failure(JSONObject().put("future", encoded("bplist00malformed")), "property-list data cannot be inspected")
        failure(JSONObject().put("future", blob(mapOf("safe" to true)) { it.put("schema", 999) }), "Unsupported settings schema")
        failure(JSONObject().put("future", envelope(blob(mapOf("safe" to true))).put("payloadBase64", "invalid!")), "cannot be inspected losslessly")
        failure(JSONObject().put("future", encoded("[\"unterminated")), "structured settings data")
    }

    @Test fun `recursive encoded and object carriers retain bounded inspection`() {
        var nested = JSONObject().put("safe", "yes")
        repeat(70) { nested = JSONObject().put("nested", nested) }
        val encoded = Base64.getEncoder().encodeToString(nested.toString().toByteArray(Charsets.UTF_8))
        failure(JSONObject().put("future", encoded), "inspection limits")
    }

    @Test fun `direct and double quoted JSON strings inspect recursively and retain string layers`() {
        val payload = "{\"authKey\":\"quoted-secret\",\"safe\":true}"
        val quoted = JSONObject.quote(payload)
        val result = NativeHostDocument.archive(JSONObject().put("single", quoted).put("double", JSONObject.quote(quoted)))
        val clean = result.getJSONObject("document")
        fun unquote(value: String) = org.json.JSONTokener(value).nextValue() as String
        assertTrue(JSONObject(unquote(clean.getString("single"))).getBoolean("safe"))
        assertFalse(JSONObject(unquote(clean.getString("single"))).has("authKey"))
        assertFalse(JSONObject(unquote(unquote(clean.getString("double")))).has("authKey"))
        assertEquals(listOf("/double/authKey", "/single/authKey"), paths(result))
        failure(JSONObject().put("future", "\"unterminated"), "structured settings data")
    }
}
