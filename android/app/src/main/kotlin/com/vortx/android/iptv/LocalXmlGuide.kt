package com.vortx.android.iptv

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.StringReader
import java.nio.ByteBuffer
import java.time.OffsetDateTime
import java.time.format.DateTimeFormatter
import java.time.format.ResolverStyle
import java.util.Locale
import javax.xml.parsers.SAXParserFactory
import org.json.JSONArray
import org.xml.sax.Attributes
import org.xml.sax.InputSource
import org.xml.sax.helpers.DefaultHandler

/** Only display text, instants and the event classification survive import. No file grants, source IDs, URLs or guide artwork. */
internal data class LocalXmlGuide(val channels: List<Channel>) {
    data class Channel(val key: String, val names: Map<String, String>, val listings: List<Listing>) {
        fun label(language: String) = requireNotNull(names.preferred(language))

        fun programmes(station: String, language: String): List<LiveGuideProgramme> {
            val counts = listings.groupingBy { it.start }.eachCount()
            val sports = names.values.any(GuideBrowse::category)
            return listings.mapIndexed { i, show ->
                LiveGuideProgramme("local.$key.$i", requireNotNull(show.titles.preferred(language)), show.start, show.end,
                    show.details.preferred(language), stationKey = station, displayOnly = true,
                    eventCategory = true.takeIf { sports || show.event || show.titles.values.any(GuideBrowse::eventTitle) },
                    ambiguousSlot = counts[show.start] != 1)
            }
        }
    }

    data class Listing(
        val start: Long, val end: Long, val titles: Map<String, String>, val details: Map<String, String>, val event: Boolean,
    )

    override fun toString() = "LocalXmlGuide"

    fun encode(): JSONArray {
        validate()
        fun texts(values: Map<String, String>) = JSONArray().also { array ->
            values.forEach { (language, text) -> array.put(JSONArray().put(language).put(text)) }
        }
        return JSONArray().also { array ->
            channels.forEach { channel ->
                val listings = JSONArray()
                channel.listings.forEach {
                    listings.put(JSONArray().put(it.start).put(it.end).put(texts(it.titles)).put(texts(it.details)).put(it.event))
                }
                array.put(JSONArray().put(channel.key).put(texts(channel.names)).put(listings))
            }
        }
    }

    private fun validate() {
        require(channels.size in 1..MAX_CHANNELS && channels.distinctBy { it.key }.size == channels.size)
        require(channels.sumOf { it.listings.size } in 1..MAX_LISTINGS)
        fun texts(values: Map<String, String>, limit: Int) {
            require(values.size <= MAX_LANGUAGES)
            for ((language, value) in values) {
                require(validLanguage(language) && value.isNotBlank() && value.length <= limit)
                require(!value.contains("://") && !value.any(Char::isISOControl))
            }
        }
        for (channel in channels) {
            require(channel.key.matches(Regex("[a-f0-9]{64}")) && channel.names.isNotEmpty())
            texts(channel.names, 128)
            var previous = Long.MIN_VALUE
            for (show in channel.listings) {
                require(show.start in MIN_TIME..MAX_TIME && show.start >= previous && show.end in (show.start + 1)..MAX_TIME)
                require(show.end - show.start <= 7 * 86_400_000L && show.titles.isNotEmpty())
                previous = show.start
                texts(show.titles, 512)
                texts(show.details, 2048)
            }
        }
    }

    companion object {
        const val MAX_BYTES = 1_048_576
        private const val MAX_CHANNELS = 256
        private const val MAX_LISTINGS = 4096
        private const val MAX_LANGUAGES = 12
        private const val MIN_TIME = -62_135_596_800_000L
        private const val MAX_TIME = 253_402_300_799_999L
        val SOURCE = guideDigest("local-xmltv")
        private val languageTag = Regex("[a-zA-Z]{2,3}(?:-[a-zA-Z0-9]{2,8}){0,3}")
        fun validLanguage(value: String) = value.isEmpty() || languageTag.matches(value)

        private fun Map<String, String>.preferred(language: String): String? {
            val primary = language.substringBefore('-')
            return entries.firstOrNull { it.key.equals(language, true) && language.isNotEmpty() }?.value
                ?: entries.firstOrNull { primary.isNotEmpty() && it.key.equals(primary, true) }?.value
                ?: entries.firstOrNull { primary.isNotEmpty() && it.key.substringBefore('-').equals(primary, true) }?.value
                ?: values.firstOrNull()
        }

        private val clock = DateTimeFormatter.ofPattern("uuuuMMddHHmmss xx", Locale.ROOT)
            .withResolverStyle(ResolverStyle.STRICT)

        private fun instant(text: String): Long {
            require(text.matches(Regex("[0-9]{14} [+-][0-9]{4}")))
            val at = OffsetDateTime.parse(text, clock)
            require(at.year in 1..9999)
            return at.toInstant().toEpochMilli()
        }

        fun decode(array: JSONArray): LocalXmlGuide {
            require(array.length() in 1..MAX_CHANNELS)
            fun texts(values: JSONArray): Map<String, String> = buildMap {
                require(values.length() <= MAX_LANGUAGES)
                for (i in 0 until values.length()) {
                    val pair = values.getJSONArray(i)
                    require(pair.length() == 2 && put(pair.get(0) as String, pair.get(1) as String) == null)
                }
            }
            var count = 0
            val channels = List(array.length()) { n ->
                val channel = array.getJSONArray(n)
                val rows = channel.getJSONArray(2)
                count += rows.length()
                require(channel.length() == 3 && count <= MAX_LISTINGS)
                Channel(channel.get(0) as String, texts(channel.getJSONArray(1)), List(rows.length()) { index ->
                    val show = rows.getJSONArray(index)
                    require(show.length() == 5)
                    Listing(show.getLong(0), show.getLong(1), texts(show.getJSONArray(2)), texts(show.getJSONArray(3)),
                        show.get(4) as Boolean)
                })
            }
            return LocalXmlGuide(channels).also { it.validate() }
        }

        /** Decode once as strict UTF-8 before XML parsing. The small supported subset excludes declarations,
         * DTDs, CDATA, stylesheet instructions and namespaces, regardless of parser feature support on a TV. */
        fun read(input: InputStream, checkActive: () -> Unit = {}): LocalXmlGuide {
            val bytes = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                checkActive()
                val count = input.read(buffer, 0, minOf(buffer.size, MAX_BYTES + 1 - bytes.size()))
                if (count == -1) break
                require(count > 0 && bytes.size() + count <= MAX_BYTES)
                bytes.write(buffer, 0, count)
            }
            val text = Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes.toByteArray())).toString().removePrefix("\uFEFF")
            require("<!" !in text && '\u0000' !in text)
            val body = if (text.startsWith("<?xml ")) {
                val header = text.substringBefore("?>")
                require(header.length <= 160)
                val declared = Regex("""encoding\s*=\s*['"]([^'"]+)['"]""").find(header)?.groupValues?.get(1)
                require(declared == null || declared.equals("UTF-8", ignoreCase = true))
                text.substringAfter("?>")
            } else text
            require("<?" !in body)
            val handler = XmlGuideReader(checkActive)
            val reader = SAXParserFactory.newInstance().apply { isNamespaceAware = true }.newSAXParser().xmlReader
            reader.setEntityResolver { _, _ -> throw IllegalArgumentException() }
            reader.contentHandler = handler
            reader.errorHandler = handler
            reader.parse(InputSource(StringReader(text)))
            checkActive()
            return handler.result().also { it.validate() }
        }

        private class XmlGuideReader(val checkActive: () -> Unit) : DefaultHandler() {
            private val channels = linkedMapOf<String, MutableMap<String, String>>()
            private val programmes = mutableMapOf<String, MutableList<Listing>>()
            // Keep the full SAX transcript, including ignored attributes and elements, only until
            // this record ends. NUL cannot occur in XML text, so tag and attribute boundaries are exact.
            private val seen = hashSetOf<String>()
            private val record = StringBuilder()
            private var depth = 0
            private var elements = 0
            private var listings = 0
            private var key = ""
            private var kind = ""
            private var start = 0L
            private var end = 0L
            private var titles = linkedMapOf<String, String>()
            private var details = linkedMapOf<String, String>()
            private val text = StringBuilder()
            private var collecting: MutableMap<String, String>? = null
            private var language = ""
            private var category = false
            private var event = false

            override fun startElement(uri: String, name: String, qualified: String, attrs: Attributes) {
                if (++elements % 64 == 0) checkActive()
                require(uri.isEmpty() && ++depth <= 12 && elements <= 50_000 && attrs.length <= 32 && collecting == null && !category)
                if (depth == 2) record.setLength(0)
                if (depth >= 2) {
                    record.append('\u0000').append('<').append(name)
                    for (i in 0 until attrs.length) {
                        require(attrs.getURI(i).isNullOrEmpty())
                        record.append('\u0000').append(attrs.getLocalName(i)).append('\u0000').append(attrs.getValue(i))
                    }
                    record.append('\u0000').append('>')
                }
                fun attribute(field: String) = requireNotNull(attrs.getValue(field))
                when (depth) {
                    1 -> require(name == "tv")
                    2 -> {
                        kind = name
                        require(kind == "channel" || kind == "programme")
                        val id = attribute(if (kind == "channel") "id" else "channel")
                        require(id.isNotBlank() && id.length <= 256 && id == id.trim() && !id.any(Char::isISOControl))
                        key = guideDigest("xmltv-channel:$id")
                        if (kind == "channel") {
                            require(channels.size < MAX_CHANNELS && channels.put(key, linkedMapOf()) == null)
                        } else {
                            require(++listings <= MAX_LISTINGS && key in channels)
                            start = instant(attribute("start"))
                            end = instant(attribute("stop"))
                            titles = linkedMapOf()
                            details = linkedMapOf()
                            event = false
                        }
                    }
                    3 -> {
                        category = kind == "programme" && name == "category"
                        collecting = when {
                            kind == "channel" && name == "display-name" -> channels.getValue(key)
                            kind == "programme" && name == "title" -> titles
                            kind == "programme" && name == "desc" -> details
                            else -> null
                        }
                        language = attrs.getValue("lang").orEmpty().lowercase(Locale.ROOT)
                        text.setLength(0)
                    }
                }
            }

            override fun characters(chars: CharArray, offset: Int, length: Int) {
                if (depth >= 2) record.append(chars, offset, length)
                if (collecting != null || category) {
                    require(text.length + length <= 4096)
                    text.append(chars, offset, length)
                }
            }

            override fun endElement(uri: String, name: String, qualified: String) {
                if (depth == 3) {
                    if (category && GuideBrowse.category(text.toString())) event = true
                    category = false
                    collecting?.let { values ->
                        val value = text.toString().trim().replace(Regex("[\r\n\t]+"), " ")
                        if (value.isNotEmpty()) {
                            values.putIfAbsent(language, value)
                            require(values.size <= MAX_LANGUAGES)
                        }
                    }
                    collecting = null
                }
                if (depth >= 2) record.append('\u0000').append('/').append(name).append('\u0000')
                if (depth == 2 && kind == "programme" && seen.add(guideDigest(record.toString()))) {
                    programmes.getOrPut(key) { mutableListOf() }.add(Listing(start, end, titles, details, event))
                }
                depth--
            }

            fun result() = LocalXmlGuide(channels.map { (id, names) ->
                Channel(id, names, programmes[id].orEmpty().sortedBy { it.start })
            })
        }
    }
}
