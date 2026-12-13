package com.vortx.android.engine

import com.vortx.android.backup.BinaryPlist
import com.vortx.android.backup.SettingsBackup
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import org.json.JSONTokener
import java.net.URI
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.util.Base64
import java.util.Date

/**
 * Credential-filtered, complete host-side archive; never a kernel input or a replacement cloud doc.
 * Unknown noncredential fields and device-local selectors are retained. The caller encrypts this
 * result, independently of the kernel snapshot, and keeps the original authenticated cloud carrier.
 */
internal object NativeHostDocument {
    private enum class HostRole {
        ORDINARY, LEGACY_VORTX, SUMMARY_ROWS, SUMMARY, MANIFEST, DISPLAY,
        PREFERENCES, PROFILES, PROFILE, FIELDS, REGISTER, IMPORT, COLLECTIONS, COLLECTION, FOLDERS, FOLDER,
    }
    private val importUUID = Regex("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
    private class UnreadablePreference(message: String) : IllegalArgumentException(archiveError(message))

    fun archive(document: JSONObject): JSONObject = Sanitizer().archive(document)

    /** Authenticated account restore may omit unreadable settings from its local inspected copy. */
    fun accountRestoreArchive(document: JSONObject): JSONObject =
        Sanitizer(holdUnreadableSettings = true).archive(document)

    /** Validation only: never silently sanitize retained import input or rewrite an old checkpoint. */
    fun requireCredentialFree(document: JSONObject, maximumNodes: Int = 100_000) {
        require(maximumNodes >= 100_000)
        requireArchive(Sanitizer(maximumNodes).archive(document).getJSONArray("excludedCredentialPaths").length() == 0,
            "Credential-bearing retained native host material requires reconciliation")
    }

    private class Sanitizer(private val maximumNodes: Int = 100_000, private val holdUnreadableSettings: Boolean = false) {
        private val excluded = mutableListOf<String>()
        private var nodes = 0
        private var inspectedBytes = 0L

        fun archive(document: JSONObject): JSONObject {
            val clean = json(document, "", 0, root = true) as JSONObject
            if (NativeWatchedMigrationStorage.KEYS.any(clean::has)) nativeWatchedDocumentSnapshot(clean)
            return JSONObject().put("document", clean).put("excludedCredentialPaths", JSONArray(excluded.distinct().sorted()))
        }

        private fun budget(depth: Int) {
            requireArchive(depth <= 64 && ++nodes <= maximumNodes, "Host document exceeds inspection limits")
        }

        private fun excluded(key: String, path: String): Boolean {
            // Add-on intent maps use the configured URL itself as a dictionary key. Case-sensitive
            // configuration segments are identities, not credential field names; inspect values only.
            val urlKey = runCatching { URI(key) }.getOrNull()
            if (urlKey?.scheme?.lowercase() in setOf("http", "https") && !urlKey?.host.isNullOrBlank()) return false
            val normalized = key.lowercase().filter(Char::isLetterOrDigit)
            if (key.lowercase().startsWith("kcfallback.") || normalized in credentialKeys) {
                excluded += path
                return true
            }
            requireArchive(!normalized.contains("secret") && !normalized.contains("credential") &&
                suspiciousSuffixes.none(normalized::endsWith), "Ambiguous credential-like field requires reconciliation")
            return false
        }

        private fun json(value: Any?, path: String, depth: Int, root: Boolean = false,
                         hostRole: HostRole = HostRole.ORDINARY): Any {
            budget(depth)
            return when (value) {
                null, JSONObject.NULL -> JSONObject.NULL
                is JSONObject -> if (recognizableBackup(value)) backupEnvelope(value, path, depth + 1)
                    else jsonObject(value, path, depth, root, hostRole = hostRole)
                is JSONArray -> JSONArray().also { result ->
                    for (index in 0 until value.length()) {
                        val row = value.get(index)
                        val role = when {
                            row !is JSONObject -> HostRole.ORDINARY
                            hostRole == HostRole.SUMMARY_ROWS && !row.has("manifest") &&
                                row.opt("name") is String && hasAddonTransport(row) -> HostRole.SUMMARY
                            hostRole == HostRole.COLLECTIONS && row.opt("folders") is JSONArray -> HostRole.COLLECTION
                            hostRole == HostRole.FOLDERS -> HostRole.FOLDER
                            else -> HostRole.ORDINARY
                        }
                        result.put(json(row, pointer(path, index.toString()), depth + 1, hostRole = role))
                    }
                }
                is String -> structuredString(value, path, depth, hostRole == HostRole.DISPLAY)
                is Boolean -> value
                is Number -> value.also { requireArchive(it.toDouble().isFinite(), "Nonfinite host document number") }
                else -> reject("Unsupported host document value")
            }
        }

        private fun jsonObject(value: JSONObject, path: String, depth: Int, root: Boolean = false,
                               skip: Set<String> = emptySet(), hostRole: HostRole = HostRole.ORDINARY): JSONObject = JSONObject().also { result ->
            val watched = if (NativeWatchedMigrationStorage.KEYS.any(value::has)) NativeWatchedMigrationStorage.read(value) else null
            if (watched != null) watched.writeTo(result)
            val descriptor = (value.opt("manifest") as? JSONObject)?.takeIf { hasAddonTransport(value) }
                ?.let { manifest -> listOf("id", "name", "version").all { (manifest.opt(it) as? String)?.isNotBlank() == true } } == true
            for (key in value.keys().asSequence().toList().sorted()) {
                if (key in skip || key in NativeWatchedMigrationStorage.KEYS) continue
                val childPath = pointer(path, key)
                if (excluded(key, childPath)) continue
                val child = value.get(key)
                val watchlistName = key == "name" && child is String && value.opt("id") is String && value.optString("type") in setOf("movie", "series") &&
                    value.opt("addedAt") is Number && path.split('/').any { it.startsWith("watchlist.") || it.startsWith("vortx.watchlist.") }
                val profileName = key == "name" && child is String &&
                    Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}").matches(value.optString("id")) &&
                    (value.opt("isOwner") is Boolean || value.opt("owner") is Boolean)
                // Stremio's canonical Mongo IDs are literal identifiers in these typed carriers.
                // Other values (including recognizable encoded secrets) still receive inspection.
                val streamingUID = child is String && Regex("[0-9a-f]{24}").matches(child) &&
                    (key == "verifiedStreamingUid" || key == "value" && value.optString("kind") == "own")
                // Website event IDs are literal 128-bit identities, not base64 payloads. Admit
                // only the exact typed event/receipt/provenance/V3 shapes; unknown strings and
                // every other field still pass through recursive credential inspection.
                val websiteAddonID = key == "eventId" && child is String && Regex("[0-9a-f]{32}").matches(child) &&
                    websiteAddonIdentity(value)
                // A plain title such as "Imported" can decode to a quote followed by invalid UTF-8.
                // Only recognise the direct title of an import row. Nested and future values stay strict.
                val importTitle = key == "title" && child is String &&
                    (hostRole == HostRole.COLLECTION || hostRole == HostRole.FOLDER) &&
                    !(value.opt("id") as? String).isNullOrBlank() && Regex("[A-Z][a-z]{2,63}").matches(child)
                val childRole = when {
                    root && key == "nativeHostPreferences" && child is JSONObject -> HostRole.PREFERENCES
                    (root || hostRole == HostRole.PREFERENCES) && key == "profiles" && child is JSONObject &&
                        preferenceEnvelope(value) -> HostRole.PROFILES
                    hostRole == HostRole.PROFILES && key.isNotBlank() && child is JSONObject &&
                        child.length() == 1 && child.opt("fields") is JSONObject -> HostRole.PROFILE
                    hostRole == HostRole.PROFILE && key == "fields" && child is JSONObject -> HostRole.FIELDS
                    hostRole == HostRole.FIELDS && key.startsWith("xperience.import.") && child is JSONObject &&
                        importRegister(key, child) -> HostRole.REGISTER
                    hostRole == HostRole.REGISTER && key == "value" && child is JSONObject -> HostRole.IMPORT
                    (root || hostRole == HostRole.IMPORT) && key == "collections" && child is JSONArray &&
                        importEnvelope(value) -> HostRole.COLLECTIONS
                    hostRole == HostRole.COLLECTION && key == "folders" && child is JSONArray -> HostRole.FOLDERS
                    root && key == "vortx" && child is JSONObject -> HostRole.LEGACY_VORTX
                    (root || hostRole == HostRole.LEGACY_VORTX) && key == "addons" && child is JSONArray -> HostRole.SUMMARY_ROWS
                    descriptor && key == "manifest" -> HostRole.MANIFEST
                    (descriptor || hostRole == HostRole.SUMMARY) && key == "name" && child is String -> HostRole.DISPLAY
                    hostRole == HostRole.MANIFEST && key in setOf("name", "description") && child is String -> HostRole.DISPLAY
                    else -> HostRole.ORDINARY
                }
                result.put(key, if (streamingUID || websiteAddonID || (profileName || watchlistName || importTitle) && cannotBeEncodedText(child)) child
                else if (key == "authenticatedOwnAccountSources")
                    validateNativeOwnAccountArchive(child as? JSONObject ?: reject("Malformed authenticated source archive"))
                else if (key == "nativeOwnAccountCandidates")
                    validateNativeOwnAccountCandidates(child as? JSONObject ?: reject("Malformed pending account candidates"))
                else if (root && key == "settings" && child != JSONObject.NULL)
                    settings(child, childPath, depth + 1) else json(child, childPath, depth + 1, hostRole = childRole))
            }
        }

        // Only the preview root and this exact object chain carry import titles. Re-parsed
        // strings have no role, even when their diagnostic path names a real profile field.
        private fun schemaOne(value: JSONObject) = value.opt("schemaVersion").let { it is Number && it.toString() == "1" }

        private fun preferenceEnvelope(value: JSONObject) = value.length() == 5 && schemaOne(value) &&
            value.opt("scope") is String && value.opt("ownerProfileId") is String && value.opt("globals") is JSONObject

        private fun importRegister(field: String, entry: JSONObject): Boolean {
            val id = entry.optJSONObject("value")?.opt("importID") as? String ?: return false
            val actor = entry.opt("actor") as? String ?: return false
            val clock = entry.opt("clock") as? Number ?: return false
            return entry.length() == 3 && field == "xperience.import.$id" && importUUID.matches(actor) &&
                runCatching { clock.toString().toBigDecimal().longValueExact() in 0..NativeHostPreferences.MAX_CLOCK }.getOrDefault(false)
        }

        private fun importEnvelope(value: JSONObject) = schemaOne(value) &&
            (value.opt("importID") as? String)?.matches(importUUID) == true &&
            value.opt("label") is String && value.opt("bindings") is JSONObject &&
            (value.opt("fingerprint") as? String)?.matches(Regex("[0-9a-f]{64}")) == true

        private fun websiteAddonIdentity(value: JSONObject): Boolean {
            val keys = value.keys().asSequence().toSet()
            val schemaOne = value.opt("schemaVersion") is Number && value.optDouble("schemaVersion") == 1.0
            val fields = setOf("schemaVersion", "eventId", "counter", "wallTime", "scope", "ownerProfileId", "profileId", "expectedBinding", "observed", "mutations")
            return value.opt("counter") is String && Regex("0|[1-9][0-9]{0,19}").matches(value.getString("counter")) && (
                schemaOne && (keys - "order" == fields ||
                    keys == setOf("schemaVersion", "eventId", "counter", "fingerprint", "scope", "ownerProfileId", "profileId", "expectedBinding") ||
                    keys == setOf("schemaVersion", "counter", "eventId", "fingerprint", "observedClock")) ||
                value.opt("version") is Number && value.optDouble("version") == 3.0 &&
                    keys == setOf("version", "counter", "eventId", "state", "wallTime", "legacyRemovedSeen", "legacyAddedSeen"))
        }

        /** Names such as "Independent" accidentally decode to quote + invalid UTF-8. This is a
         * schema-qualified literal name, not opaque backup Data. Real encoded JSON remains scanned. */
        private fun cannotBeEncodedText(value: String): Boolean {
            if (value.trimStart().firstOrNull() in setOf('{', '[', '"')) return false
            val candidate = value.filterNot { it in " \t\r\n" }
            val decoder = if (candidate.any { it == '-' || it == '_' }) Base64.getUrlDecoder() else Base64.getDecoder()
            val decoded = runCatching { decoder.decode(candidate) }.getOrNull() ?: return false
            val first = decoded.firstOrNull { (it.toInt() and 255).toChar() !in " \t\r\n" }?.let { (it.toInt() and 255).toChar() }
            return first in setOf('{', '[', '"') && runCatching { strictUtf8(decoded) }.isFailure
        }

        private fun settings(value: Any, path: String, depth: Int): String {
            budget(depth)
            val priorExclusions = excluded.size
            val encoded = value as? String ?: reject("Settings carrier is not an inspectable backup")
            val envelopeBytes = decodeBase64(encoded)
            val envelope = parseJson(strictUtf8(envelopeBytes)) as? JSONObject
                ?: reject("Settings envelope is not an object")
            val clean = backupEnvelope(envelope, path, depth + 1, holdUnreadableSettings)
            if (excluded.size == priorExclusions) return encoded
            return Base64.getEncoder().encodeToString(clean.toString().toByteArray(Charsets.UTF_8))
        }

        private fun backupEnvelope(envelope: JSONObject, path: String, depth: Int, restoreSettingsDomain: Boolean = false): JSONObject {
            budget(depth)
            val priorExclusions = excluded.size
            requireArchive(envelope.opt("schema") is Number && envelope.getDouble("schema") == 1.0,
                "Unsupported settings schema")
            // This validates the shipping envelope. Its RETURN VALUE is deliberately not used:
            // decodeDomain filters device-local NONsecret settings, which this archive must preserve.
            requireArchive(SettingsBackup.decodeDomain(envelope.toString().toByteArray(Charsets.UTF_8)) != null, "Settings backup cannot be inspected losslessly")
            val payload = envelope.opt("payloadBase64") as? String ?: reject("Missing settings payload")
            val rawDomain = BinaryPlist.decode(decodeBase64(payload)) as? Map<*, *>
                ?: reject("Settings payload is not a representable property-list dictionary")
            val domain = plist(rawDomain, pointer(path, "payloadBase64"), depth + 1, restoreSettingsDomain) as Map<*, *>
            val stringDomain = linkedMapOf<String, Any>()
            for ((key, child) in domain) stringDomain[key as? String ?: reject("Nonstring settings key")] = child ?: reject("Null settings value")
            val generated = SettingsBackup.encode(stringDomain, envelope.getString("bundleID"), envelope.getString("app"), Date(0))
                ?: reject("Sanitized settings cannot be represented losslessly")
            val generatedEnvelope = parseJson(strictUtf8(generated)) as JSONObject
            // Preserve every original noncredential envelope header, including unknown headers and the
            // exact createdAt spelling. Only the redacted payload and its truthful keyCount change.
            // Inspect the payload exactly once. Feeding this recognized envelope back through json()
            // would recurse into itself; ordinary headers still receive the full recursive inspection.
            val cleanEnvelope = jsonObject(envelope, path, depth + 1, skip = setOf("payloadBase64"))
            if (excluded.size == priorExclusions) return JSONObject(envelope.toString())
            cleanEnvelope.put("payloadBase64", generatedEnvelope.getString("payloadBase64"))
            cleanEnvelope.put("keyCount", stringDomain.size)
            return cleanEnvelope
        }

        private fun plist(value: Any, path: String, depth: Int, restoreSettingsDomain: Boolean = false): Any {
            budget(depth)
            return when (value) {
                is Map<*, *> -> linkedMapOf<String, Any>().also { result ->
                    val entries = value.entries.map { (key, child) ->
                        (key as? String ?: reject("Nonstring property-list key")) to (child ?: reject("Null property-list value"))
                    }.sortedBy { it.first }
                    for ((key, child) in entries) {
                        val childPath = pointer(path, key)
                        if (excluded(key, childPath)) continue
                        val priorExclusions = excluded.size
                        try {
                            result[key] = plist(child, childPath, depth + 1)
                        } catch (unreadable: UnreadablePreference) {
                            if (!restoreSettingsDomain || key == SettingsBackup.ROSTER_KEY) throw unreadable
                            // Discard the whole preference and its partial inspection. The cloud
                            // successor is built from the authenticated input, never this copy.
                            excluded.subList(priorExclusions, excluded.size).clear()
                            excluded.add("held:$childPath")
                        }
                    }
                }
                is List<*> -> value.mapIndexed { index, child ->
                    plist(child ?: reject("Null property-list array item"), pointer(path, index.toString()), depth + 1)
                }
                is ByteArray -> inspectData(value, path, depth + 1)
                is Date -> Date(value.time)
                is String -> structuredString(value, path, depth)
                is Boolean, is Long, is Int, is Short, is Byte -> value
                is Double -> value.also { requireArchive(it.isFinite(), "Nonfinite property-list number") }
                is Float -> value.also { requireArchive(it.isFinite(), "Nonfinite property-list number") }
                else -> reject("Unsupported property-list value")
            }
        }

        private fun structuredString(value: String, path: String, depth: Int, addonDisplay: Boolean = false): String {
            // Both settings and unknown document fields may carry nested JSON as STRING, including
            // strings inside JSON Data. Recurse while preserving the carrier, not just the first level.
            val trimmed = value.trimStart()
            if (trimmed.startsWith('{') || trimmed.startsWith('[') || trimmed.startsWith('"')) {
                val priorExclusions = excluded.size
                val parsed = try {
                    parseJson(value)
                } catch (malformed: UnreadablePreference) {
                    if (addonDisplay && literalAddonLabel(trimmed, path, depth)) return value
                    throw malformed
                }
                // Display roles never transfer into a carrier parsed from the string.
                val sanitized = json(parsed, path, depth + 1)
                val clean = if (sanitized is String) JSONObject.quote(sanitized) else sanitized.toString()
                return if (excluded.size == priorExclusions) value else clean
            }
            return encodedStructure(value, path, depth + 1) ?: value
        }

        /** Only schema-qualified, bounded plain labels can survive a failed JSON parse. */
        private fun literalAddonLabel(text: String, path: String, depth: Int): Boolean {
            if (text.length > 1024) return false
            var rest = text
            var tagged = false
            while (rest.startsWith('[') || rest.startsWith('{')) {
                val open = rest[0]
                val end = rest.indexOf(if (open == '[') ']' else '}', startIndex = 1)
                if (end !in 2..65) return false
                val tag = rest.substring(1, end).trim()
                if (tag.isEmpty() || tag.any { it.isISOControl() || it.category == CharCategory.FORMAT ||
                        it in forbiddenAddonTagCharacters } ||
                    (open == '[' && jsonScalar.matches(tag)) || hasDisplayCarrier(tag, path, depth)) return false
                rest = rest.substring(end + 1)
                if (rest.isNotEmpty() && !rest[0].isWhitespace() && rest[0] !in addonLabelSeparators) return false
                rest = rest.trimStart()
                tagged = true
            }
            val suffix = rest.dropWhile { it.isWhitespace() || it == '\uFEFF' || it in addonLabelSeparators }
            return tagged && !hasDisplayCarrier(suffix, path, depth)
        }

        private fun hasDisplayCarrier(text: String, path: String, depth: Int): Boolean =
            displayCarrierPrefix(text) || encodedStructure(text, path, depth + 1, ::recognizableDisplayCarrierBytes) != null

        /** Only recognizable structured base64 is a carrier; opaque ordinary strings remain exact. */
        private fun encodedStructure(value: String, path: String, depth: Int,
                                     recognizable: (ByteArray) -> Boolean = ::recognizableBytes): String? {
            budget(depth)
            // UUIDs (including random register actors) are identifiers, not base64url carriers.
            // Some random UUID bytes otherwise happen to start with a quote or JSON delimiter.
            if (Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}").matches(value)) return null
            // Website protocol SHA-256 evidence is opaque identity material, not an encoded
            // document. Keep this narrow: arbitrary lookalike strings still receive inspection.
            if (listOf("/valueHash", "/fingerprint", "/sourceDocumentSha256", "/profileOverlaySha256", "/typedCarrierFingerprint")
                    .any(path::endsWith) && Regex("[0-9a-f]{64}").matches(value)) return null
            if (Regex("[0-9a-f]{64}").matches(value) && (
                Regex(".*/nativeSync/legacyImport/acceptedFingerprints/[0-9]+").matches(path) ||
                Regex(".*/nativeSync/legacyImport/ownAccountSourceHistory/[^/]+/[0-9a-f]{64}").matches(path) ||
                Regex(".*/nativeSync/accountSlots/[^/]+/slots/[^/]+/sourceHistory/[0-9a-f]{64}").matches(path))) return null
            val candidate = value.filterNot { it in " \t\r\n" }
            if (candidate.isEmpty()) return null
            requireArchive(candidate.length <= 44 * 1024 * 1024, "Encoded host document exceeds inspection limits")
            val urlSafe = candidate.any { it == '-' || it == '_' }
            val decoder = if (urlSafe) Base64.getUrlDecoder() else Base64.getDecoder()
            val decoded = runCatching { decoder.decode(candidate) }.getOrElse {
                // An invalid suffix must not turn a recognizable encoded JSON/plist into an opaque
                // pass-through. Inspect the valid complete-quantum prefix before deciding it is plain.
                val prefix = candidate.takeWhile { it.isLetterOrDigit() && it.code < 128 || it in "+/-_" }
                val decodable = if (prefix.length % 4 == 1) prefix.dropLast(1) else prefix
                // Choose the recognition alphabet from the prefix, independent of the malformed
                // suffix. Both alphabet spellings can occur here, but neither makes it valid data.
                val normalized = decodable.replace('-', '+').replace('_', '/')
                val prefixBytes = runCatching { Base64.getDecoder().decode(normalized) }.getOrNull()
                if (prefixBytes != null && recognizable(prefixBytes)) throw UnreadablePreference("Malformed recognizable base64 structure")
                return null
            }
            inspectedBytes += decoded.size
            requireArchive(inspectedBytes <= 32L * 1024 * 1024, "Encoded host document exceeds inspection limits")
            val priorExclusions = excluded.size
            val clean = if (recognizable(decoded)) inspectData(decoded, path, depth + 1) else {
                // A base64 layer can itself wrap another base64 string. Only accept that inference if
                // recursive inspection actually recognizes a structured payload within the limits.
                val nested = runCatching { strictUtf8(decoded) }.getOrNull() ?: return null
                val inspected = encodedStructure(nested, path, depth + 1, recognizable) ?: return null
                inspected.toByteArray(Charsets.UTF_8)
            }
            if (excluded.size == priorExclusions) return value
            var encoder = if (urlSafe) Base64.getUrlEncoder() else Base64.getEncoder()
            if (!candidate.endsWith('=')) encoder = encoder.withoutPadding()
            return encoder.encodeToString(clean)
        }

        private fun inspectData(bytes: ByteArray, path: String, depth: Int): ByteArray {
            budget(depth)
            val priorExclusions = excluded.size
            if (bytes.isEmpty()) return bytes.copyOf()
            if (bytes.size >= 6 && bytes.copyOfRange(0, 6).contentEquals("bplist".toByteArray(Charsets.US_ASCII))) {
                val decoded = BinaryPlist.decode(bytes) ?: throw UnreadablePreference("Nested property-list data cannot be inspected")
                val clean = BinaryPlist.encode(plist(decoded, path, depth + 1)) ?: reject("Nested property-list data cannot be preserved")
                return if (excluded.size == priorExclusions) bytes.copyOf() else clean
            }
            val text = strictUtf8(bytes)
            if (!text.trimStart().startsWith('{') && !text.trimStart().startsWith('[') && !text.trimStart().startsWith('"')) {
                val clean = encodedStructure(text, path, depth + 1) ?: throw UnreadablePreference("Opaque settings data requires reconciliation")
                return if (excluded.size == priorExclusions) bytes.copyOf() else clean.toByteArray(Charsets.UTF_8)
            }
            val decoded = parseJson(text)
            if (decoded !is JSONObject && decoded !is JSONArray && decoded !is String)
                throw UnreadablePreference("Opaque settings data requires reconciliation")
            val sanitized = json(decoded, path, depth + 1)
            val clean = (if (sanitized is String) JSONObject.quote(sanitized) else sanitized.toString()).toByteArray(Charsets.UTF_8)
            return if (excluded.size == priorExclusions) bytes.copyOf() else clean
        }
    }

    private val credentialKeys = setOf("auth", "authkey", "password", "apikey", "apikeys", "authorization", "bearer", "datakey",
        "token", "accesstoken", "refreshtoken", "authtoken", "clientsecret", "credentials", "nativeprovidercredentials")
    private val suspiciousSuffixes = listOf("token", "password", "authkey", "apikey")
    private val forbiddenAddonTagCharacters = """[]{}"'\:=;<,`"""
    private const val addonLabelSeparators = ":-.,!?)"
    private val jsonScalar = Regex("""(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)""")

    private fun hasAddonTransport(value: JSONObject): Boolean {
        val url = (value.opt("transportUrl") as? String)?.let { runCatching { URI(it) }.getOrNull() }
        return url?.scheme?.lowercase() in setOf("http", "https") && !url?.host.isNullOrBlank()
    }

    private fun displayCarrierPrefix(text: String): Boolean =
        text.firstOrNull() in listOf('{', '[', '"', '\'') ||
            text.startsWith("bplist") || text.startsWith("<?xml") || text.startsWith("<plist")

    private fun recognizableDisplayCarrierBytes(bytes: ByteArray): Boolean {
        if (recognizableBytes(bytes)) return true
        // Treat a BOM or UTF-16/32 padding as carrier syntax. This only makes display admission stricter.
        val significant = bytes.toString(Charsets.UTF_8).filterNot { it == '\u0000' }
            .trimStart { it.isWhitespace() || it == '\uFEFF' || it == '\uFFFD' }
        return displayCarrierPrefix(significant)
    }

    private fun recognizableBackup(value: JSONObject): Boolean = value.opt("format") == SettingsBackup.FORMAT_TAG ||
        value.has("payloadBase64") && (value.has("bundleID") || value.has("keyCount"))
    private fun recognizableBytes(bytes: ByteArray): Boolean {
        if (bytes.size >= 6 && bytes.copyOfRange(0, 6).contentEquals("bplist".toByteArray(Charsets.US_ASCII))) return true
        val first = bytes.firstOrNull { it.toInt() !in listOf(9, 10, 13, 32) }?.toInt()
        return first == '{'.code || first == '['.code || first == '"'.code
    }

    private fun pointer(path: String, key: String): String = path + "/" + key.replace("~", "~0").replace("/", "~1")
    private fun decodeBase64(value: String): ByteArray = runCatching { Base64.getDecoder().decode(value) }
        .getOrElse { reject("Invalid base64 settings carrier") }
    private fun strictUtf8(bytes: ByteArray): String = try {
        Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes)).toString()
    } catch (_: CharacterCodingException) {
        throw UnreadablePreference("Opaque or invalid UTF-8 settings data")
    }
    private fun parseJson(value: String): Any = try {
        val reader = JSONTokener(value)
        val parsed = reader.nextValue()
        if (reader.nextClean() != '\u0000') throw UnreadablePreference("Opaque or malformed structured settings data")
        parsed
    } catch (_: JSONException) { throw UnreadablePreference("Opaque or malformed structured settings data") }
    private fun requireArchive(condition: Boolean, message: String) { if (!condition) reject(message) }
    private fun archiveError(message: String) = "Native host archive reconciliation required: $message"
    private fun reject(message: String): Nothing = throw IllegalArgumentException(archiveError(message))
}
