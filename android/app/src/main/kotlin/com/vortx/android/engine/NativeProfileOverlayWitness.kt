package com.vortx.android.engine

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.math.BigDecimal
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest

internal class NativeAccountLimitExceeded(message: String) : IllegalArgumentException(message)

/** A synced title can be present in the old library, import baseline and current register.
 * Credit just the flat fields in those row slots, never an arbitrary sibling array, nested
 * settings or encoded payload. Every value still goes through the same credential inspection. */
internal object NativeAccountRows {
    const val TOTAL = 1_000_000
    const val OTHER = 250_000
    private val profileID = Regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")

    enum class Scan { SNAPSHOT, ARCHIVE, FILE }

    // A cold kernel state contains the validated register and one additional
    // presentation of its rows. Unrelated host fields earn no extra native work.
    class FileLimits(document: JSONObject, scope: VortxAccountScope) {
        private val rows = allowance(JSONObject().put("nativeSync", document.optJSONObject("nativeSync")), Scan.FILE, scope)
        val native = minOf(TOTAL, 100_000 + rows)
        val projected = minOf(TOTAL, 100_000 + 2 * rows)
    }

    private val text = setOf("id", "metaId", "videoId", "type", "name", "kind", "poster", "lastWatched", "v")
    private val flags = setOf("removed", "temp", "watched", "currentVideoWatched")
    private val library = setOf("id", "type", "name", "kind", "poster", "lastWatched", "t", "d", "v",
        "removed", "temp", "watched", "timesWatched", "currentVideoWatched")
    private val events = setOf("metaId", "videoId", "type", "name", "poster", "positionMs", "durationMs",
        "lastPlayedAtMs", "timesWatched", "watched", "markedAtMs", "resetAtMs", "removedAtMs", "updatedAt")
    private val clocks = setOf("removed_at", "resume_at", "times_watched", "resume_ms", "watched_at", "reset_at")
    private val stamps = setOf("addedAt", "valueAt", "removedAt")

    private fun id(row: JSONObject, key: String) = (row.opt(key) as? String)?.takeIf {
        it.isNotBlank() && it.none(Char::isISOControl)
    }

    // The importer keys episodes by video ID. A movie may only have its title ID.
    fun watchKey(row: JSONObject): String? {
        val meta = id(row, "metaId") ?: return null
        if (row.opt("type") == "movie" && !row.has("videoId")) return meta
        return if (row.opt("type") == "movie" || row.opt("type") == "series") id(row, "videoId") else null
    }

    fun allowance(document: JSONObject, scan: Scan, scope: VortxAccountScope? = null, material: Boolean = false): Int {
        var nodes = 0
        fun isTitle(row: JSONObject) = row.opt("type") == "movie" || row.opt("type") == "series"
        // The parser visits keys too. The archive makes an extra probe for encoded strings.
        fun cost(value: Any) = when (scan) {
            Scan.SNAPSHOT -> 2
            Scan.ARCHIVE -> if (value !is String) 1 else when (value.firstOrNull { !it.isWhitespace() }) {
                '{', '[', '"' -> 1
                else -> 2
            }
            Scan.FILE -> 1
        }
        fun columns(row: JSONObject, known: Set<String>) {
            row.keys().forEach { key ->
                if (key !in known) return@forEach
                val value = row.get(key)
                val typed = when (value) {
                    JSONObject.NULL -> true
                    is String -> key in text || key == "watched"
                    is Boolean -> key in flags
                    is Number -> key !in text && key !in flags
                    else -> false
                }
                if (typed) nodes += cost(value)
            }
        }
        fun title(row: JSONObject) {
            if (isTitle(row) && id(row, "id") != null) {
                nodes++
                columns(row, library)
            }
        }
        fun event(row: JSONObject, context: String? = null) {
            val key = watchKey(row) ?: return
            if (context == null || context == key) {
                nodes++
                columns(row, events)
            }
        }
        fun rows(values: JSONArray?, visit: (JSONObject) -> Unit) {
            if (values != null) for (i in 0 until values.length()) values.optJSONObject(i)?.let(visit)
        }
        fun profiles(root: JSONObject, key: String, visit: (Any) -> Unit) {
            val buckets = root.optJSONObject(key) ?: return
            buckets.keys().forEach { if (profileID.matches(it)) visit(buckets.get(it)) }
        }
        fun baseline(root: JSONObject) {
            profiles(root, "libraries") { rows((it as? JSONObject)?.optJSONArray("items"), ::title) }
            profiles(root, "watches") { rows(it as? JSONArray) { row -> event(row) } }
        }
        if (material) {
            if (document.opt("roster") is JSONArray && document.opt("identityLinks") is JSONObject) baseline(document)
            return nodes
        }
        val legacy = document.optJSONObject("vortx")
        rows(document.optJSONArray("library"), ::title)
        rows(legacy?.optJSONArray("library"), ::title)
        legacy?.optJSONObject("ownerWatched")?.let { history ->
            history.keys().forEach { key ->
                val row = history.optJSONObject(key) ?: return@forEach
                if (id(row, "t") != null && id(row, "v") != null && id(row, "a") != null &&
                    row.opt("w") is Boolean && (row.opt("u") as? Number)?.toDouble()?.let { it > 0 } == true) {
                    nodes += 1 + cost(row.get("t")) + cost(row.get("v")) + cost(row.get("a")) +
                        cost(row.get("w")) + cost(row.get("u"))
                }
            }
        }
        val native = document.optJSONObject("nativeSync") ?: return nodes
        val schema = native.opt("schemaVersion")
        if (schema !is Number || schema.toString() !in setOf("1", "2", "3", "4", "5", "6") ||
            native.opt("scope") !is String || !profileID.matches(native.optString("ownerProfileId")) ||
            scope != null && (native.opt("scope") != scope.accountID || native.opt("ownerProfileId") != scope.ownerProfileID))
            return nodes
        native.optJSONObject("legacyImport")?.optJSONObject("baseline")?.let(::baseline)
        profiles(native, "libraries") { bucket ->
            if (bucket !is JSONObject) return@profiles
            val records = bucket.optJSONObject("records") ?: return@profiles
            val matched = hashSetOf<String>()
            records.keys().forEach { key ->
                val record = records.optJSONObject(key) ?: return@forEach
                val value = record.optJSONObject("value") ?: return@forEach
                val identity = id(value, "id") ?: return@forEach
                if (isTitle(value) && key == value.getString("type") + ":" + identity) {
                    nodes++
                    columns(value, library)
                    columns(record, stamps)
                    matched.add(key)
                }
            }
            bucket.optJSONObject("order")?.optJSONArray("ids")?.let { ids ->
                for (i in 0 until ids.length()) {
                    val key = ids.opt(i) as? String ?: continue
                    if (matched.remove(key)) nodes += if (scan == Scan.ARCHIVE) cost(key) else 1
                }
            }
        }
        profiles(native, "watches") { bucket ->
            if (bucket !is JSONObject) return@profiles
            bucket.optJSONObject("contexts")?.let { contexts ->
                contexts.keys().forEach { key ->
                    val row = contexts.optJSONObject(key) ?: return@forEach
                    event(row, key)
                }
            }
            bucket.optJSONObject("log")?.let { log ->
                log.keys().forEach { key ->
                    val row = log.optJSONObject(key) ?: return@forEach
                    if (key.isNotBlank() && row.opt("resume_ms") is Number) columns(row, clocks)
                }
            }
        }
        return minOf(nodes, TOTAL)
    }
}

/** Shared overlay-only v1 framing. Never use ordinary JSON serialization as this digest's input.
 * Raw JSON must pass [parse] BEFORE Android's org.json can round an unsafe original number. */
internal object NativeProfileOverlayWitness {
    const val MAX_BYTES = 16_777_216

    private val domain = "vortx.profile-overlay/1\u0000".toByteArray(Charsets.US_ASCII)

    fun digest(value: JSONObject): String = digestBytes(encode(value))
    internal fun digestRaw(bytes: ByteArray): String = digestBytes(encode(parse(bytes)))
    private fun digestBytes(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256")
        .digest(bytes).joinToString("") { "%02x".format(it) }

    /** Strict, duplicate-rejecting JSON reader retaining original numbers as BigDecimal. It is
     * intentionally independent of the platform/JVM org.json parser's differing numeric behavior.
     * Non-overlay numbers can remain larger; the witness encoder checks its own exact scope. */
    fun parseDocument(bytes: ByteArray): JSONObject = parse(bytes) as? JSONObject ?: error("Account document must be an object")
    /** Actual decrypted native-account ingress. Preflight scoped overlay values while numeric
     * lexemes are still exact; later platform JSONObject copies cannot bless rounded overflow. */
    fun parseAccountDocument(bytes: ByteArray): JSONObject = parseAccount(bytes).also(::checkOverlays)

    /** Only whole accounts get a collection allowance. Small overlays and standalone
     * inputs retain their independent byte, depth and key/value limits. */
    fun parseAccountSnapshot(bytes: ByteArray, preflight: Boolean = false, retainedScope: VortxAccountScope? = null): JSONObject =
        parseSnapshot(bytes, preflight, NativeAccountRows.OTHER, retainedScope)

    // A first website roster has no native history yet. Keep its stricter limit
    // on everything except recognized title rows, including the new owner row.
    fun parseWebsiteSnapshot(bytes: ByteArray): JSONObject = parseSnapshot(bytes, false, 100_000)

    private fun parseSnapshot(bytes: ByteArray, preflight: Boolean, otherLimit: Int, retainedScope: VortxAccountScope? = null): JSONObject {
        // Only a local checkpoint can hold both an admitted watched journal and a full
        // account. Allow at most one 7 MiB base64 cloud payload's decoded size in addition
        // to the journal. Neither ordinary documents nor the journal can exceed 16 MiB.
        val limit = if (retainedScope == null) MAX_BYTES else MAX_BYTES + 7 * 1024 * 1024 / 4 * 3
        if (bytes.size > limit) throw NativeAccountLimitExceeded("Account exceeds byte limit")
        val parser = reader(bytes, NativeAccountRows.TOTAL, limit)
        val document = parser.read() as? JSONObject ?: error("Account snapshot must be an object")
        val source = if (preflight) document.getJSONObject("hostArchive").getJSONObject("document") else document
        if (parser.nodes > otherLimit &&
            parser.nodes - NativeAccountRows.allowance(source, NativeAccountRows.Scan.SNAPSHOT) > otherLimit)
            throw NativeAccountLimitExceeded("Account structure exceeds limit")
        if (bytes.size > MAX_BYTES) {
            // Only the exact, digest-checked pool for this account and owner earns space.
            // Inline, orphaned, malformed or foreign records never extend the budget.
            NativeWatchedMigrationStorage.read(source).requireScope(requireNotNull(retainedScope))
            val pool = source.optJSONObject(NativeWatchedMigrationStorage.SOURCES)
            val pooledBytes = pool?.keys()?.asSequence()?.sumOf { pool.getString(it).length } ?: 0
            if (bytes.size - pooledBytes > MAX_BYTES) throw NativeAccountLimitExceeded("Retained account exceeds byte limit")
        }
        checkOverlays(source)
        return document
    }

    private fun checkOverlays(document: JSONObject) {
        fun member(parent: JSONObject?, key: String): JSONObject? = if (parent == null || !parent.has(key)) null
            else parent.optJSONObject(key) ?: error("Malformed account overlay branch")
        val profiles = member(member(document, "vortx"), "byProfile")
        val removed = member(member(member(document, "webProgress"), "removed"), "byProfile")
        val ids = profiles?.keys()?.asSequence().orEmpty().toSet() + removed?.keys()?.asSequence().orEmpty().toSet()
        ids.forEach { digest(exactOverlay(profiles, removed, it)) }
    }
    /** Whole-account framing has a separate byte/depth bound matching the raw carrier. Each JSON
     * node consumes at least one original byte, so the byte count also bounds parser allocations.
     * Overlay digests above still enforce their original 100k-node/depth-64 scope. Unknown native
     * or future account data does not become an overlay merely by sharing the encrypted envelope. */
    private fun parseAccount(bytes: ByteArray): JSONObject {
        require(bytes.size <= OHJson.MAX) { "Account JSON exceeds limit" }
        val text = Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
        return Parser(text, 128, bytes.size).read() as? JSONObject ?: error("Account document must be an object")
    }
    /** Borrow the original parsed nodes for immediate validation only. Do NOT call the ordinary
     * source-copy helper: Android JSONObject(String) would round its BigDecimal values first. */
    internal fun exactOverlay(profiles: JSONObject?, removed: JSONObject?, id: String): JSONObject {
        fun member(parent: JSONObject?): Any? {
            if (parent == null) return null
            val matches = parent.keys().asSequence().filter { it.equals(id, true) }.toList()
            require(matches.isEmpty() || matches == listOf(id)) { "Ambiguous overlay identity" }
            return if (parent.has(id)) parent.get(id) else null
        }
        return JSONObject().also { slice ->
            member(profiles)?.let { bucket ->
                require(bucket is JSONObject) { "Malformed account profile overlay" }
                slice.put("vortx", JSONObject().put("byProfile", JSONObject().put(id, bucket)))
            }
            member(removed)?.let { removals ->
                require(removals is JSONArray) { "Malformed account profile removals" }
                slice.put("webProgress", JSONObject().put("removed", JSONObject().put("byProfile", JSONObject().put(id, removals))))
            }
        }
    }
    internal fun parse(bytes: ByteArray): Any = reader(bytes, 100_000).read()

    private fun reader(bytes: ByteArray, nodeLimit: Int, byteLimit: Int = MAX_BYTES): Parser {
        require(bytes.size <= byteLimit) { "Overlay JSON exceeds limit" }
        val text = Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
        return Parser(text, maxNodes = nodeLimit)
    }

    internal fun encode(value: Any?): ByteArray {
        val output = ByteArrayOutputStream()
        var nodes = 0
        fun bytes(bytes: ByteArray) {
            require(output.size().toLong() + bytes.size <= MAX_BYTES) { "Overlay encoding exceeds limit" }
            output.write(bytes)
        }
        fun tag(tag: Char) = bytes(byteArrayOf(tag.code.toByte()))
        fun count(value: Int) = bytes(ByteBuffer.allocate(4).putInt(value).array())
        fun item(value: Any?, depth: Int) {
            require(depth <= 64 && ++nodes <= 100_000) { "Overlay structure exceeds limit" }
            when (value) {
                null, JSONObject.NULL -> tag('n')
                is Boolean -> tag(if (value) 't' else 'f')
                is String -> { val encoded = utf8(value); tag('s'); count(encoded.size); bytes(encoded) }
                is Number -> {
                    val number = exactBinary64(value.toString())
                    require(number.isFinite()) { "Nonfinite overlay number" }
                    tag('d'); bytes(ByteBuffer.allocate(8).putDouble(if (number == 0.0) 0.0 else number).array())
                }
                is JSONArray -> {
                    require(value.length() <= 100_000 - nodes) { "Overlay node limit exceeded" }
                    tag('a'); count(value.length())
                    for (index in 0 until value.length()) item(value.get(index), depth + 1)
                }
                is JSONObject -> {
                    require(value.length() <= (100_000 - nodes) / 2) { "Overlay node limit exceeded" }
                    val entries = value.keys().asSequence().map { it to utf8(it) }.toList().sortedWith { a, b ->
                        var result = 0
                        for (index in 0 until minOf(a.second.size, b.second.size)) {
                            result = (a.second[index].toInt() and 255).compareTo(b.second[index].toInt() and 255)
                            if (result != 0) break
                        }
                        if (result == 0) a.second.size.compareTo(b.second.size) else result
                    }
                    tag('o'); count(entries.size)
                    entries.forEach { (key, _) -> item(key, depth + 1); item(value.get(key), depth + 1) }
                }
                else -> error("Unsupported overlay JSON value")
            }
        }
        bytes(domain); item(value, 0)
        return output.toByteArray()
    }

    private fun utf8(value: String): ByteArray {
        var size = 0L; var index = 0
        while (index < value.length) {
            val char = value[index++]
            size += when {
                char.code < 128 -> 1
                char.code < 2048 -> 2
                char.isHighSurrogate() -> {
                    require(index < value.length && value[index++].isLowSurrogate()) { "Invalid Unicode scalar" }; 4
                }
                char.isLowSurrogate() -> error("Invalid Unicode scalar")
                else -> 3
            }
            require(size <= MAX_BYTES) { "Overlay text exceeds limit" }
        }
        return value.toByteArray(Charsets.UTF_8)
    }

    /** Compare original decimal magnitude without BigDecimal's artificial 32-bit exponent cap.
     * Conversion itself uses the platform's correctly-rounded IEEE754 parser (ties to even). */
    private fun exactBinary64(token: String): Double {
        require(Regex("-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?").matches(token)) { "Invalid JSON number" }
        val unsigned = token.removePrefix("-")
        val parts = unsigned.split('e', 'E', limit = 2)
        val mantissa = parts[0]; val digits = mantissa.replace(".", "")
        val first = digits.indexOfFirst { it != '0' }
        if (first < 0) return 0.0
        val exponentText = parts.getOrNull(1).orEmpty()
        val exponentDigits = exponentText.removePrefix("-").removePrefix("+").trimStart('0')
        val negativeExponent = exponentText.startsWith('-')
        val exponent = if (exponentDigits.length > 10) {
            require(negativeExponent) { "Unsafe overlay number" }; return 0.0
        } else (exponentDigits.toLongOrNull() ?: 0L) * if (negativeExponent) -1L else 1L
        val order = exponent + (mantissa.indexOf('.').takeIf { it >= 0 } ?: mantissa.length) - first - 1L
        require(order <= 15) { "Unsafe overlay number" }
        if (order == 15L) {
            val significant = digits.substring(first)
            val integer = significant.take(16).padEnd(16, '0')
            require(integer < "9007199254740991" || integer == "9007199254740991" && significant.drop(16).all { it == '0' }) {
                "Unsafe overlay number"
            }
        }
        return if (order < -324) 0.0 else token.toDouble()
    }

    private class ExactNumber(private val token: String) : Number() {
        override fun toByte() = toDouble().toInt().toByte()
        override fun toShort() = toDouble().toInt().toShort()
        override fun toInt() = toDouble().toInt()
        override fun toLong() = toDouble().toLong()
        override fun toFloat() = token.toFloat()
        override fun toDouble() = token.toDouble()
        override fun toString() = token
    }

    private class Parser(private val text: String, private val maxDepth: Int = 64, private val maxNodes: Int = 100_000) {
        private var position = 0
        var nodes = 0
            private set
        fun read(): Any {
            val value = value(0); whitespace()
            require(position == text.length) { "Trailing overlay JSON" }
            return value
        }
        private fun whitespace() { while (position < text.length && text[position] in " \t\r\n") position++ }
        private fun take(expected: Char) {
            whitespace(); require(position < text.length && text[position++] == expected) { "Malformed overlay JSON" }
        }
        private fun visit(depth: Int) {
            if (depth > maxDepth || ++nodes > maxNodes) throw NativeAccountLimitExceeded("JSON structure exceeds limit")
        }
        private fun value(depth: Int): Any {
            visit(depth)
            whitespace(); require(position < text.length) { "Missing overlay JSON value" }
            return when (text[position]) {
                '{' -> {
                    position++; whitespace(); val result = JSONObject(); val names = hashSetOf<String>()
                    if (position < text.length && text[position] == '}') { position++; result }
                    else {
                        while (true) {
                            visit(depth + 1)
                            whitespace(); val key = string(); require(names.add(key)) { "Duplicate overlay JSON key" }
                            take(':'); result.put(key, value(depth + 1)); whitespace()
                            if (position < text.length && text[position] == '}') { position++; break }
                            take(',')
                        }; result
                    }
                }
                '[' -> {
                    position++; whitespace(); val result = JSONArray()
                    if (position < text.length && text[position] == ']') { position++; result }
                    else {
                        while (true) {
                            result.put(value(depth + 1)); whitespace()
                            if (position < text.length && text[position] == ']') { position++; break }
                            take(',')
                        }; result
                    }
                }
                '"' -> string()
                't' -> keyword("true", true)
                'f' -> keyword("false", false)
                'n' -> keyword("null", JSONObject.NULL)
                '-', in '0'..'9' -> number()
                else -> error("Invalid overlay JSON token")
            }
        }
        private fun keyword(word: String, result: Any): Any {
            require(text.startsWith(word, position)) { "Invalid overlay JSON token" }; position += word.length; return result
        }
        private fun number(): Number {
            val start = position
            if (text[position] == '-') position++
            require(position < text.length)
            if (text[position] == '0') position++ else {
                require(text[position] in '1'..'9')
                while (position < text.length && text[position] in '0'..'9') position++
            }
            if (position < text.length && text[position] == '.') {
                position++; val first = position
                while (position < text.length && text[position] in '0'..'9') position++
                require(position > first)
            }
            if (position < text.length && text[position] in "eE") {
                position++; if (position < text.length && text[position] in "+-") position++
                val first = position
                while (position < text.length && text[position] in '0'..'9') position++
                require(position > first)
            }
            val token = text.substring(start, position)
            return runCatching { BigDecimal(token) }.getOrElse { ExactNumber(token) }
        }
        private fun string(): String {
            require(position < text.length && text[position++] == '"') { "Expected JSON string" }
            val result = StringBuilder()
            while (position < text.length) {
                val char = text[position++]
                if (char == '"') return result.toString().also { utf8(it) }
                require(char >= ' ') { "Unescaped JSON control character" }
                if (char != '\\') result.append(char) else {
                    require(position < text.length)
                    when (val escape = text[position++]) {
                        '"', '\\', '/' -> result.append(escape)
                        'b' -> result.append('\b')
                        'f' -> result.append('\u000c')
                        'n' -> result.append('\n')
                        'r' -> result.append('\r')
                        't' -> result.append('\t')
                        'u' -> {
                            require(position + 4 <= text.length)
                            val hex = text.substring(position, position + 4)
                            require(hex.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' })
                            result.append(hex.toInt(16).toChar()); position += 4
                        }
                        else -> error("Invalid JSON escape")
                    }
                }
            }
            error("Unterminated JSON string")
        }
    }
}
