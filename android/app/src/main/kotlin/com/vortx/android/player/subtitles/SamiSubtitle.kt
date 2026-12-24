package com.vortx.android.player.subtitles

import java.util.Locale

/**
 * A small, text-only SAMI reader. No HTML renderer, resource loader or CSS interpreter. A paragraph
 * changes one class, so an intervening sync in another language must not end that class's line.
 * All bounds apply to the whole file, including tracks the viewer may never select.
 */
internal object SamiSubtitle {
    private const val MAX_TRACKS = 16
    private const val MAX_HEADER = 64 * 1024
    private const val MAX_TAG = 256
    private const val MAX_TAGS = 8 * SubtitleReferencePresentationCore.maximumCues
    private const val LAST_LINE_MS = 3_000L
    private val sync = Regex("""(?i)sync\s+start\s*=\s*(["']?)([0-9]{1,10})\1""")
    private val paragraph = Regex("""(?i:p)(?:\s+(?i:class)\s*=\s*(["']?)([a-zA-Z0-9_-]{1,32})\1)?""")
    private val style = Regex("""(?i)<style(?:\s+type\s*=\s*(["']?)text/css\1)?>""")
    private val rule = Regex("""\.([a-zA-Z0-9_-]{1,32})\s*\{([^{}]{1,1024})\}""")
    private val language = Regex("""[a-zA-Z]{2,3}(?:-[a-zA-Z0-9]{2,8}){0,3}""")
    private val name = Regex("""[\p{L}\p{M}\p{N} _()-]{1,32}""")
    private val whitespace = Regex("""\s+""")
    private val nonBreakingSpace = Regex("""(?i)&(?:nbsp|#0*160|#x0*a0);""")

    class Track(val id: String, val label: String, val cues: List<TimedCue>)

    /** Only short, plain display names or language codes are read from the optional style block. */
    private fun labels(header: String): Map<String, String>? {
        var css = header.trim()
        if (css.startsWith("<title>", true)) {
            val end = css.indexOf("</title>", ignoreCase = true)
            if (end < 0 || '<' in css.substring(7, end)) return null
            css = css.substring(end + 8).trim()
        }
        if (css.isEmpty()) return emptyMap()
        val begin = style.matchAt(css, 0) ?: return null
        if (!css.endsWith("</style>", true)) return null
        css = css.substring(begin.value.length, css.length - 8).trim().removePrefix("<!--").removeSuffix("-->")
        if ('<' in css || '>' in css || '@' in css || '(' in css) return null
        val names = mutableMapOf<String, String>()
        for (match in rule.findAll(css)) {
            val key = match.groupValues[1].lowercase(Locale.ROOT)
            if (key in names || names.size >= MAX_TRACKS) return null
            val fields = match.groupValues[2].split(';').associate {
                it.substringBefore(':').trim().lowercase(Locale.ROOT) to it.substringAfter(':', "").trim()
            }
            val tag = fields["lang"]?.takeIf(language::matches)
            names[key] = tag?.let { Locale.forLanguageTag(it).displayName }?.takeIf(String::isNotBlank)
                ?: fields["name"]?.takeIf(name::matches).orEmpty()
        }
        return names
    }

    private class Channel(val spelling: String) {
        val cues = mutableListOf<TimedCue>()
        var lastChange = -1L
        var active = ""
    }

    fun parse(text: String, toPlainText: (String) -> String): List<Track>? {
        val input = text.trim()
        if (!input.startsWith("<sami>", true) || !input.endsWith("</sami>", true)) return null
        var at = 6
        fun skipSpaces() { while (at < input.length && input[at].isWhitespace()) at++ }
        skipSpaces()
        var names = emptyMap<String, String>()
        if (input.startsWith("<head>", at, true)) {
            at += 6
            val end = input.indexOf("</head>", at, true)
            if (end < 0 || end - at > MAX_HEADER) return null
            names = labels(input.substring(at, end)) ?: return null
            at = end + 7
            skipSpaces()
        }
        if (!input.startsWith("<body>", at, true)) return null
        at += 6
        val channels = linkedMapOf<String, Channel>()
        var current: Channel? = null
        val raw = StringBuilder()
        var time = -1L
        var hasParagraph = false
        var count = 0
        var tags = 0

        fun close(channel: Channel, end: Long): Boolean {
            if (channel.active.isEmpty()) return true
            if (end <= channel.lastChange || ++count > SubtitleReferencePresentationCore.maximumCues) return false
            channel.cues.add(TimedCue(channel.lastChange, end, channel.active))
            channel.active = ""
            return true
        }
        fun flush(): Boolean {
            val channel = current ?: return true
            if (channel.lastChange == time || !close(channel, time)) return false
            val value = raw.lineSequence().map {
                whitespace.replace(toPlainText(nonBreakingSpace.replace(it, " ")), " ").trim()
            }.filter(String::isNotEmpty).joinToString("\n")
            if ("{\\" in value || value.any { it.isISOControl() && it != '\n' }) return false
            channel.active = value
            channel.lastChange = time
            current = null
            raw.clear()
            return true
        }
        // A sync with no paragraphs is an explicit end marker for all active lines.
        fun finishSync(): Boolean = flush() && (hasParagraph || channels.values.all { close(it, time) })

        while (at < input.length) {
            val open = input.indexOf('<', at)
            if (open < 0 || ++tags > MAX_TAGS) return null
            if (current != null) {
                if (open - at + raw.length > SubtitleReferencePresentationCore.maximumTextBytes) return null
                raw.append(input.substring(at, open).replace('\r', ' ').replace('\n', ' '))
            } else if ((at until open).any { !input[it].isWhitespace() }) return null
            val end = input.indexOf('>', open + 1)
            if (end < 0 || end - open > MAX_TAG) return null
            val tag = input.substring(open + 1, end).trim()
            at = end + 1
            when (tag.lowercase(Locale.ROOT)) {
                "/body" -> {
                    if (!finishSync()) return null
                    skipSpaces()
                    if (at != input.length - 7) return null
                    break
                }
                "/p" -> if (current == null || !flush()) return null
                "/sync" -> if (time < 0 || !flush()) return null
                "br", "br/", "br /" -> if (current != null) raw.append('\n') else return null
                "b", "i", "u", "/b", "/i", "/u" -> if (current == null) return null
                else -> {
                    val marker = sync.matchEntire(tag)
                    if (marker != null) {
                        if (!finishSync()) return null
                        val next = marker.groupValues[2].toLong()
                        if (next < time || next > SubtitleReferencePresentationCore.maximumEndMs) return null
                        time = next
                        hasParagraph = false
                    } else {
                        val p = paragraph.matchEntire(tag) ?: return null
                        if (time < 0 || !flush()) return null
                        val spelling = p.groupValues[2]
                        val id = spelling.lowercase(Locale.ROOT)
                        if (channels.isNotEmpty() && id.isEmpty() != ("" in channels)) return null
                        if (id !in channels && channels.size == MAX_TRACKS) return null
                        current = channels.getOrPut(id) { Channel(spelling) }
                        hasParagraph = true
                    }
                }
            }
        }
        return channels.mapNotNull { (id, channel) ->
            if (!close(channel, minOf(channel.lastChange + LAST_LINE_MS, SubtitleReferencePresentationCore.maximumEndMs))) return null
            if (channel.cues.isEmpty()) return@mapNotNull null
            val label = listOfNotNull(channel.spelling, names[id]).filter(String::isNotBlank).joinToString(" · ")
            Track(id, label, channel.cues)
        }.takeIf { it.isNotEmpty() }
    }
}
