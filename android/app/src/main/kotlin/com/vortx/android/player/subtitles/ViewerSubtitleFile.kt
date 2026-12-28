package com.vortx.android.player.subtitles

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.Charset
import java.nio.charset.CodingErrorAction
import java.util.Collections
import java.util.Locale

/**
 * The viewer's own subtitle file (design S6, task K9). The picked file is read once within
 * [SubtitleTimingContract.VIEWER_FILE_MAX_BYTES], its content decides the format (SRT, WebVTT, ASS, SSA or SAMI;
 * archives, pages and anything else are refused), its bytes are decoded (UTF-8, UTF-16, then Latin-1), and it
 * becomes plain text cues written out again as plain SRT. Only that SRT ever reaches a player, so an ASS file's
 * styles, fonts, pictures and drawings are never opened: the cost is that styling shows as plain text.
 *
 * Its timing key is the file kind and a hash of its bytes and any SAMI class, so the same file finds its saved timing whatever it
 * is called; the name is shown in the list only and is never part of the key or the identity. The identity is
 * an address on the reserved `.invalid` domain that nothing can fetch. No network and no storage here.
 */
internal object ViewerSubtitleFile {
    enum class Format(val label: String) { SRT("SRT"), VTT("VTT"), ASS("ASS"), SAMI("SAMI") }

    enum class Failure(val notice: SubtitleTimingNotice) {
        UNREADABLE(SubtitleTimingNotice.N_FILE_UNREADABLE),
        TOO_BIG(SubtitleTimingNotice.N_FILE_TOO_BIG),
    }

    sealed interface Result {
        /** A file ready to mount: plain SRT, its cues as drawn, the list title, the timing key and identity. */
        class Loaded internal constructor(
            val title: String,
            val subtitleKey: String,
            val identityUrl: String,
            val format: Format,
            cues: List<TimedCue>,
            srt: ByteArray,
            val localInput: LocalCueInput? = null,
        ) : Result {
            val cues: List<TimedCue> = Collections.unmodifiableList(ArrayList(cues))
            private val ownedSrt = srt.copyOf()

            /** UTF-8 plain SRT: numbered cues, plain text with markup characters escaped, nothing else. */
            fun srtBytes(): ByteArray = ownedSrt.copyOf()

            /** A server or download may also use this parser. Its bytes never acquire document provenance. */
            fun exportLocalSrt(offsetMs: Long, current: () -> Boolean = { true }): ByteArray? {
                if (localInput?.encoding == null || offsetMs !in -CueDraft.MAX_SHIFT..CueDraft.MAX_SHIFT ||
                    cues.size !in 1..SubtitleTimingContract.LINE_LIST_MAX_CUES || !current()) return null
                return plainSrt(cues, shiftMs = offsetMs, current = current)
            }

            // The title is a file name the viewer chose: it stays out of logs.
            override fun toString(): String = "Loaded($format, ${cues.size} cues)"
        }

        /** Distinct tracks from one document. Never auto-select a language from this list. */
        class Choices internal constructor(tracks: List<Loaded>) : Result {
            val tracks: List<Loaded> = Collections.unmodifiableList(ArrayList(tracks))
        }

        data class Refused(val failure: Failure) : Result
    }

    /** The reserved domain of every own-file identity (RFC 2606): no lookup can ever answer it. */
    const val IDENTITY_DOMAIN = "viewer-file.invalid"

    private const val LABEL_MAX_CHARS = 80
    private const val READ_CHUNK_BYTES = 8 * 1024
    private val TOO_BIG = Result.Refused(Failure.TOO_BIG)
    private val UNREADABLE = Result.Refused(Failure.UNREADABLE)

    /**
     * Too big: more than the bound, checked before anything else. Unreadable: empty, an archive, bytes that are
     * not text, or text that is not SRT, WebVTT, ASS, SSA or SAMI with at least one usable cue.
     */
    fun load(bytes: ByteArray, fileName: String): Result = parseFile(bytes, fileName, local = false)

    /** Called only by the player's direct document import, after its storage authority check. */
    fun loadLocal(bytes: ByteArray, fileName: String): Result = parseFile(bytes, fileName, local = true)

    private fun parseFile(bytes: ByteArray, fileName: String, local: Boolean): Result {
        if (bytes.size > SubtitleTimingContract.VIEWER_FILE_MAX_BYTES) return TOO_BIG
        if (bytes.isEmpty() || isArchive(bytes)) return UNREADABLE
        val (text, encoding) = decode(bytes) ?: return UNREADABLE
        val input = if (!local) null else if ('\uFFFD' in text) LocalCueInput.UNCERTAIN else encoding
        if (text.trimStart().startsWith("<sami>", ignoreCase = true)) return sami(text, bytes, fileName, input)
        val parsed = parse(text, fileName) ?: return UNREADABLE
        val srt = plainSrt(parsed.cues) ?: return UNREADABLE
        val key = SubtitleTimingMemory.fileSubtitleKey(bytes) ?: return UNREADABLE
        val checked = if (input != null && !parsed.complete) LocalCueInput.INCOMPLETE else input
        return Result.Loaded(title(fileName, parsed.format), key, identityUrl(key), parsed.format, parsed.cues, srt, checked)
    }

    private fun sami(text: String, bytes: ByteArray, fileName: String, input: LocalCueInput?): Result {
        val classes = SamiSubtitle.parse(text, ::decodeEntities) ?: return UNREADABLE
        val document = SubtitleTimingMemory.fileSubtitleKey(bytes) ?: return UNREADABLE
        val name = title(fileName, Format.SAMI)
        var remaining = SubtitleReferencePresentationCore.maximumSrtBytes
        val tracks = classes.map { track ->
            if (track.cues.any { usableCue(it.startMs, it.endMs, it.text) == null }) return UNREADABLE
            val srt = plainSrt(track.cues, remaining) ?: return TOO_BIG
            remaining -= srt.size
            // Keep timing for the same class across renames, even with identical text in two classes.
            val key = SubtitleTimingMemory.fileSubtitleKey("sami\u0000$document\u0000${track.id}".toByteArray())
                ?: return UNREADABLE
            val label = if (track.label.isEmpty()) name else title("${track.label} · $name", Format.SAMI)
            Result.Loaded(label, key, identityUrl(key), Format.SAMI, track.cues, srt, input)
        }
        return tracks.singleOrNull() ?: Result.Choices(tracks)
    }

    /**
     * The whole stream, or null as soon as it passes [maxBytes]: at most one byte past the bound is ever read.
     * Read errors are the caller's to report.
     */
    fun readCapped(input: InputStream, maxBytes: Int = SubtitleTimingContract.VIEWER_FILE_MAX_BYTES): ByteArray? {
        val out = ByteArrayOutputStream(minOf(maxBytes, READ_CHUNK_BYTES * 8).coerceAtLeast(0))
        val buffer = ByteArray(READ_CHUNK_BYTES)
        var total = 0L
        while (true) {
            val wanted = minOf(buffer.size.toLong(), maxBytes + 1L - total).toInt()
            val count = input.read(buffer, 0, wanted)
            if (count < 0) break
            total += count
            if (total > maxBytes) return null
            out.write(buffer, 0, count)
        }
        return out.toByteArray()
    }

    /** `https://<hash>.viewer-file.invalid/`: made from the key alone, so it holds nothing of the name. */
    private fun identityUrl(subtitleKey: String): String =
        "https://${subtitleKey.removePrefix(SubtitleTimingContract.SUBTITLE_KEY_FILE)}.$IDENTITY_DOMAIN/"

    // ---- Bytes ---------------------------------------------------------------------------------------------

    private val ARCHIVE_SIGNATURES: List<ByteArray> = listOf(
        bytesOf(0x50, 0x4B, 0x03, 0x04), bytesOf(0x50, 0x4B, 0x05, 0x06), bytesOf(0x50, 0x4B, 0x07, 0x08), // zip
        bytesOf(0x52, 0x61, 0x72, 0x21, 0x1A, 0x07), // rar
        bytesOf(0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C), // 7z
        bytesOf(0x1F, 0x8B), // gzip
    )

    private fun bytesOf(vararg values: Int) = ByteArray(values.size) { values[it].toByte() }

    private fun startsWith(bytes: ByteArray, prefix: ByteArray): Boolean =
        bytes.size >= prefix.size && prefix.indices.all { bytes[it] == prefix[it] }

    private fun isArchive(bytes: ByteArray) = ARCHIVE_SIGNATURES.any { startsWith(bytes, it) }

    private val UTF8_MARK = bytesOf(0xEF, 0xBB, 0xBF)
    private val UTF16LE_MARK = bytesOf(0xFF, 0xFE)
    private val UTF16BE_MARK = bytesOf(0xFE, 0xFF)

    /** What browsers decode for "Latin-1"; plain ISO 8859-1 where the platform lacks it. */
    private val LATIN1: Charset = runCatching { Charset.forName("windows-1252") }.getOrDefault(Charsets.ISO_8859_1)

    /**
     * A byte order mark picks UTF-8 or UTF-16; a zero byte in either of the first two positions marks UTF-16
     * without one; otherwise strict UTF-8, then Latin-1. Null when UTF-16 without a mark does not decode or the
     * text holds NUL, which only binary data (a picture, an archive) produces.
     */
    private fun decode(bytes: ByteArray): Pair<String, LocalCueInput>? {
        val decoded = when {
            startsWith(bytes, UTF8_MARK) -> String(bytes, UTF8_MARK.size, bytes.size - UTF8_MARK.size, Charsets.UTF_8) to LocalCueInput.UTF8
            startsWith(bytes, UTF16LE_MARK) -> String(bytes, 2, bytes.size - 2, Charsets.UTF_16LE) to LocalCueInput.UTF16LE
            startsWith(bytes, UTF16BE_MARK) -> String(bytes, 2, bytes.size - 2, Charsets.UTF_16BE) to LocalCueInput.UTF16BE
            bytes.size >= 4 && bytes[0] != ZERO && bytes[1] == ZERO ->
                (strict(bytes, Charsets.UTF_16LE) ?: return null) to LocalCueInput.UTF16LE
            bytes.size >= 4 && bytes[0] == ZERO && bytes[1] != ZERO ->
                (strict(bytes, Charsets.UTF_16BE) ?: return null) to LocalCueInput.UTF16BE
            else -> strict(bytes, Charsets.UTF_8)?.let { it to LocalCueInput.UTF8 }
                ?: (String(bytes, LATIN1) to LocalCueInput.UNCERTAIN)
        }
        return decoded.takeUnless { it.first.contains('\u0000') }
    }

    private const val ZERO: Byte = 0

    private fun strict(bytes: ByteArray, charset: Charset): String? = try {
        charset.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes)).toString()
    } catch (_: CharacterCodingException) {
        null
    }

    // ---- Format --------------------------------------------------------------------------------------------

    // Playback tolerates skipped and truncated blocks. Export must not silently drop or normalize a bad time.
    private class Parsed(val format: Format) {
        val cues = ArrayList<TimedCue>()
        var complete = true

        fun add(cue: TimedCue?) {
            if (cue == null) complete = false else cues.add(cue)
        }
    }

    private val VTT_HEADER = Regex("^WEBVTT(?:[ \t\n]|$)")
    private val ASS_SECTION = Regex("^\\[(?:script info|events)][ \t]*$", setOf(RegexOption.IGNORE_CASE, RegexOption.MULTILINE))
    private val SRT_TIMING = Regex("^[ \t]*\\d+:\\d{2}:\\d{2}[,.]\\d{1,3}[ \t]*-->[ \t]*\\d+:\\d{2}:\\d{2}[,.]\\d{1,3}", RegexOption.MULTILINE)
    private val VTT_TIMING = Regex("^[ \t]*(?:\\d+:)?\\d{2}:\\d{2}\\.\\d{3}[ \t]*-->", RegexOption.MULTILINE)

    /**
     * The content decides the format; a name or type can lie. A file that opens with markup (an HTML error
     * page, an XML document) is never a subtitle. The name only admits a WebVTT file that lacks its header,
     * when it ends in .vtt and the text has WebVTT timing lines.
     */
    private fun parse(text: String, fileName: String): Parsed? {
        val head = text.removePrefix("﻿").replace("\r\n", "\n").replace('\r', '\n').trimStart()
        if (head.isEmpty() || head.startsWith("<")) return null
        // A script heading quoted inside an earlier timed cue is part of that cue.
        val script = ASS_SECTION.find(head)?.range?.first ?: Int.MAX_VALUE
        val timing = SRT_TIMING.find(head)?.range?.first ?: Int.MAX_VALUE
        val format = when {
            VTT_HEADER.containsMatchIn(head) -> Format.VTT
            timing < script -> Format.SRT
            fileName.trim().lowercase(Locale.ROOT).endsWith(".vtt") &&
                (VTT_TIMING.find(head)?.range?.first ?: Int.MAX_VALUE) < script -> Format.VTT
            script != Int.MAX_VALUE -> Format.ASS
            else -> return null
        }
        val parsed = Parsed(format)
        if (format == Format.ASS) assCues(head, parsed) else blockCues(head, parsed)
        if (parsed.cues.isEmpty()) return null
        parsed.cues.sortWith(compareBy<TimedCue>({ it.startMs }, { it.endMs }))
        return parsed
    }

    // ---- SRT and WebVTT ------------------------------------------------------------------------------------

    private val VTT_METADATA_BLOCK = Regex("^(?:WEBVTT|NOTE|STYLE|REGION)(?:[ \t]|$)")
    private val TIMESTAMP = Regex("^(?:(\\d+):)?(\\d{1,2}):(\\d{1,2})[,.](\\d{1,3})$")
    // A tag or block never spans another opener, so no start position scans past the next one: a long line of
    // unclosed openers in an untrusted file is read in linear time, never once per opener (as the web parser).
    private val MARKUP_TAG = Regex("<[^<>]*>")
    private val OVERRIDE_BLOCK = Regex("\\{\\\\[^{}]*\\}")
    private val ENTITY = Regex("&(amp|lt|gt|quot|apos|#39|nbsp|lrm|rlm);")
    private val ENTITY_TEXT = mapOf(
        "amp" to "&", "lt" to "<", "gt" to ">", "quot" to "\"", "apos" to "'", "#39" to "'", "nbsp" to " ",
        "lrm" to "‎", "rlm" to "‏",
    )

    /**
     * SRT and WebVTT share one block grammar: blocks separated by blank lines, an optional index or cue id, a
     * timing line, then the cue text. WebVTT header, NOTE, STYLE and REGION blocks are skipped whole. At most
     * LINE_LIST_MAX_CUES usable cues are kept, the first ones in the file.
     */
    private fun blockCues(text: String, parsed: Parsed) {
        val block = ArrayList<String>()
        fun flush() {
            if (block.isEmpty()) return
            if (VTT_METADATA_BLOCK.containsMatchIn(block.first().trim())) {
                if (block.any { "-->" in it }) parsed.complete = false
            } else parsed.add(blockCue(block, parsed))
            block.clear()
        }
        for (line in text.lineSequence()) {
            if (parsed.cues.size >= SubtitleTimingContract.LINE_LIST_MAX_CUES) {
                if (line.isNotBlank()) {
                    parsed.complete = false
                    break
                }
                continue
            }
            if (line.all { it == ' ' || it == '\t' }) flush() else block.add(line)
        }
        flush()
    }

    private fun blockCue(lines: List<String>, parsed: Parsed): TimedCue? {
        val at = lines.indexOfFirst { it.contains("-->") }
        if (at < 0) return null
        if (at > 1 || lines.indices.any {
                it > at && "-->" in lines[it] && TIMESTAMP.matches(lines[it].substringBefore("-->").trim())
            }) parsed.complete = false
        val arrow = lines[at].indexOf("-->")
        val startMs = timestampMs(lines[at].substring(0, arrow), TIMESTAMP, parsed) ?: return null
        val endMs = timestampMs(lines[at].substring(arrow + 3).trim().split(' ', '\t').first(), TIMESTAMP, parsed) ?: return null
        return usableCue(startMs, endMs, plainCueText(lines.subList(at + 1, lines.size)))
    }

    private fun decodeEntities(text: String): String =
        ENTITY.replace(text) { ENTITY_TEXT.getValue(it.groupValues[1]) }

    /** Tags and ASS-style override blocks removed, then the common entities decoded in one pass. */
    private fun plainCueText(lines: List<String>): String = lines.asSequence()
        .map { line ->
            val bare = OVERRIDE_BLOCK.replace(MARKUP_TAG.replace(line, ""), "")
            decodeEntities(bare).trim()
        }
        .filter { it.isNotEmpty() }
        .joinToString("\n")

    private fun timestampMs(value: String, pattern: Regex, parsed: Parsed): Long? {
        val match = pattern.matchEntire(value.trim()) ?: return null
        val hours = match.groupValues[1].ifEmpty { "0" }.toLongOrNull() ?: return null
        val minutes = match.groupValues[2].toLongOrNull() ?: return null
        val seconds = match.groupValues[3].toLongOrNull() ?: return null
        if (minutes >= 60 || seconds >= 60) parsed.complete = false
        val fraction = match.groupValues[4].ifEmpty { "0" }.padEnd(3, '0').toLongOrNull() ?: return null
        if (hours > SubtitleReferencePresentationCore.maximumEndMs / MS_PER_HOUR) return null
        return ((hours * 60 + minutes) * 60 + seconds) * 1000 + fraction
    }

    private const val MS_PER_HOUR = 3_600_000L

    // ---- ASS and SSA ---------------------------------------------------------------------------------------

    private val ASS_DEFAULT_FIELDS = listOf("layer", "start", "end", "style", "name", "marginl", "marginr", "marginv", "effect", "text")
    private val ASS_TIME = Regex("^(\\d+):(\\d{1,2}):(\\d{1,2})(?:[.,](\\d{1,3}))?$")
    private val ASS_DRAWING_SCALE = Regex("\\\\p(\\d+)")
    private val ASS_LINE_BREAK = Regex("\\\\[Nn]")

    /**
     * The Dialogue lines of the [Events] section, in the field order its Format line names. Every other section
     * ([Script Info], the styles, [Fonts], [Graphics]) is read past, so nothing an ASS file names is kept.
     */
    private fun assCues(text: String, parsed: Parsed) {
        var fields = ASS_DEFAULT_FIELDS
        var inEvents = false
        for (raw in text.lineSequence()) {
            val line = raw.trim()
            if (line.startsWith("[")) {
                inEvents = line.equals("[events]", ignoreCase = true)
                continue
            }
            val colon = line.indexOf(':')
            if (!inEvents || colon < 0) continue
            val value = line.substring(colon + 1).trim()
            when (line.substring(0, colon).trim().lowercase(Locale.ROOT)) {
                "format" -> fields = value.split(',').map { it.trim().lowercase(Locale.ROOT) }
                "dialogue" -> {
                    if (parsed.cues.size >= SubtitleTimingContract.LINE_LIST_MAX_CUES) {
                        parsed.complete = false
                        break
                    }
                    parsed.add(assCue(value, fields, parsed))
                }
            }
        }
    }

    /** One Dialogue value. The text is the last field and keeps its commas. */
    private fun assCue(value: String, fields: List<String>, parsed: Parsed): TimedCue? {
        val textAt = fields.indexOf("text")
        if (textAt != fields.size - 1) return null
        val parts = value.split(',', limit = fields.size)
        if (parts.size < fields.size) return null
        val startMs = parts.getOrNull(fields.indexOf("start"))?.let { timestampMs(it, ASS_TIME, parsed) } ?: return null
        val endMs = parts.getOrNull(fields.indexOf("end"))?.let { timestampMs(it, ASS_TIME, parsed) } ?: return null
        return usableCue(startMs, endMs, assText(parts[textAt]))
    }

    /**
     * Override blocks ({...}) are dropped, and so is everything drawn while a block has switched drawing mode on
     * (\p1 and up, until \p0): that text is vector commands, not words. \h is a space, \N and \n break lines.
     * Everything else, "<" included, is literal text in ASS. A '{' with another '{' before its '}' is literal too,
     * so each search stops at the next opener and a line of unclosed openers is read in linear time.
     */
    private fun assText(raw: String): String {
        val kept = StringBuilder()
        var drawing = false
        var cursor = 0
        while (cursor < raw.length) {
            val close = if (raw[cursor] == '{') blockEnd(raw, cursor + 1) else -1
            if (close < 0) {
                if (!drawing) kept.append(raw[cursor])
                cursor += 1
                continue
            }
            ASS_DRAWING_SCALE.findAll(raw.substring(cursor + 1, close)).lastOrNull()?.let { scale ->
                drawing = (scale.groupValues[1].toIntOrNull() ?: 1) > 0
            }
            cursor = close + 1
        }
        return kept.toString().replace("\\h", " ").split(ASS_LINE_BREAK)
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .joinToString("\n")
    }

    /** The '}' that closes the block opened just before [from], or -1 when the line ends or opens another first. */
    private fun blockEnd(raw: String, from: Int): Int {
        for (index in from until raw.length) {
            when (raw[index]) {
                '}' -> return index
                '{' -> return -1
            }
        }
        return -1
    }

    // ---- Plain SRT -----------------------------------------------------------------------------------------

    /**
     * A cue the players can show: it starts at or after zero, ends after it starts and within the drawn
     * timeline, and keeps some text that stays within the per-cue bound once escaped. Anything else is skipped.
     */
    private fun usableCue(startMs: Long, endMs: Long, text: String): TimedCue? {
        if (startMs < 0 || endMs <= startMs || endMs > SubtitleReferencePresentationCore.maximumEndMs) return null
        if (text.isEmpty() || !SubtitleReferencePresentationCore.validText(escape(text))) return null
        return TimedCue(startMs, endMs, text)
    }

    /** Markup characters become entities, so no cue text can open a tag or a second cue. */
    private fun escape(text: String): String = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

    private fun plainSrt(
        cues: List<TimedCue>, limit: Int = SubtitleReferencePresentationCore.maximumSrtBytes,
        shiftMs: Long = 0, current: (() -> Boolean)? = null,
    ): ByteArray? {
        val out = StringBuilder()
        var previous = -1L
        cues.forEachIndexed { index, cue ->
            val start = cue.startMs + shiftMs
            val end = cue.endMs + shiftMs
            if (current != null) {
                if (index % 64 == 0 && !current() || start < previous || start < 0 || end <= start ||
                    end > SubtitleReferencePresentationCore.maximumEndMs || cue.text.isBlank() ||
                    cue.text.contains("{\\") || cue.text.contains("\n\n") || cue.text.contains('\r') ||
                    !SubtitleReferencePresentationCore.validText(cue.text)) return null
                previous = start
            }
            out.append(index + 1).append('\n')
                .append(srtTime(start)).append(" --> ").append(srtTime(end)).append('\n')
                .append(escape(cue.text)).append("\n\n")
            if (out.length > limit) return null
        }
        return out.toString().toByteArray(Charsets.UTF_8).takeIf { it.size in 1..limit && current?.invoke() != false }
    }

    private fun srtTime(ms: Long): String = String.format(
        Locale.ROOT, "%02d:%02d:%02d,%03d", ms / MS_PER_HOUR, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000,
    )

    // ---- Title ---------------------------------------------------------------------------------------------

    /** C0 and C1 controls and the bidirectional marks, embeddings, overrides and isolates: none belongs in a title. */
    private val TITLE_CONTROLS = Regex("[\\u0000-\\u001f\\u007f-\\u009f\\u061c\\u200e\\u200f\\u202a-\\u202e\\u2066-\\u2069]")
    private val WHITESPACE_RUN = Regex("\\s+")

    /**
     * The file name as one line of plain text: controls and direction marks removed (a whitespace control becomes
     * a space), whitespace runs one space, cut to LABEL_MAX_CHARS without splitting a character. When nothing is
     * left, the format's name.
     */
    private fun title(fileName: String, format: Format): String {
        val clean = TITLE_CONTROLS.replace(fileName) { if (it.value[0].isWhitespace()) " " else "" }
            .replace(WHITESPACE_RUN, " ").trim()
        var end = minOf(clean.length, LABEL_MAX_CHARS)
        if (end < clean.length && end > 0 && clean[end - 1].isHighSurrogate()) end -= 1
        return clean.substring(0, end).trimEnd().ifEmpty { format.label }
    }
}
