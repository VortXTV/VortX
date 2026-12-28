package com.vortx.android.player

import com.vortx.android.player.subtitles.SubtitleReferencePresentationCore
import com.vortx.android.player.subtitles.TimedCue
import java.text.Normalizer
import java.util.Locale

internal fun acceptsReadingLanguage(language: String?): Boolean =
    when (language.orEmpty().trim().lowercase(Locale.ROOT).substringBefore('-').substringBefore('_')) {
        "", "und", "unknown", "zh", "zho", "chi", "cmn", "chs", "cht", "chinese", "mandarin" -> true
        else -> false
    }

/** A transient reading of one displayed caption. Unknowns stay visible and cannot be bookmarked as guesses. */
internal class CaptionReading(val pinyin: String, val words: Map<String, String?>)

internal class CaptionPronunciation(
    private val imported: Map<String, String> = emptyMap(),
    private val platform: (String) -> String? = { null },
) {
    fun read(text: String): CaptionReading? {
        if (text.length > MAX_TEXT || text.codePoints().anyMatch {
                val script = Character.UnicodeScript.of(it)
                script == Character.UnicodeScript.HIRAGANA || script == Character.UnicodeScript.KATAKANA ||
                    script == Character.UnicodeScript.HANGUL
            }) return null
        val words = linkedMapOf<String, String?>()
        val syllables = mutableListOf<String>()
        var offset = 0
        while (offset < text.length) {
            val first = text.codePointAt(offset)
            val next = offset + Character.charCount(first)
            if (!Character.isIdeographic(first)) {
                offset = next
                continue
            }
            // Multi-character overrides take precedence over individual pronunciations.
            var end = next
            var match = text.substring(offset, next)
            for (i in 2..MAX_WORD) {
                if (end >= text.length || !Character.isIdeographic(text.codePointAt(end))) break
                end += Character.charCount(text.codePointAt(end))
                val word = text.substring(offset, end)
                if (word in imported || word in basics) match = word
            }
            if (match !in words) {
                words[match] = imported[match] ?: basics[match] ?: if (match in ambiguous) null else
                    platform(match)?.let { validated(match, it) }
            }
            syllables.add(words[match] ?: "[$match]")
            offset += match.length
        }
        return if (words.isEmpty()) null else CaptionReading(syllables.joinToString(" "), words)
    }

    companion object {
        const val MAX_BYTES = 64 * 1024
        const val MAX_TEXT = 512
        private const val MAX_WORD = 12
        private val syllable = Regex("[a-züāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜńňǹḿ]{1,8}")
        private val ambiguous = setOf("行", "长", "長", "重", "乐", "樂", "还", "還", "得", "了", "着", "著",
            "地", "都", "为", "為", "觉", "覺", "便", "好", "数", "數", "调", "調", "只", "种", "種")
        // Original starter phrases for older Android versions and common context-dependent readings.
        private val basics = mapOf(
            "你好" to "nǐ hǎo", "您好" to "nín hǎo", "大家好" to "dà jiā hǎo", "好吃" to "hǎo chī",
            "好看" to "hǎo kàn", "爱好" to "ài hào", "愛好" to "ài hào", "早上好" to "zǎo shang hǎo",
            "谢谢" to "xiè xie", "謝謝" to "xiè xie", "再见" to "zài jiàn", "再見" to "zài jiàn",
            "对不起" to "duì bu qǐ", "對不起" to "duì bu qǐ", "没关系" to "méi guān xi", "沒關係" to "méi guān xi",
            "朋友" to "péng you", "我们" to "wǒ men", "我們" to "wǒ men", "今天" to "jīn tiān",
            "昨天" to "zuó tiān", "明天" to "míng tiān", "现在" to "xiàn zài", "現在" to "xiàn zài",
            "中国" to "zhōng guó", "中國" to "zhōng guó", "中文" to "zhōng wén", "北京" to "běi jīng",
            "重庆" to "chóng qìng", "重慶" to "chóng qìng", "重要" to "zhòng yào", "重新" to "chóng xīn",
            "银行" to "yín háng", "銀行" to "yín háng", "行走" to "xíng zǒu", "旅行" to "lǚ xíng",
            "音乐" to "yīn yuè", "音樂" to "yīn yuè", "快乐" to "kuài lè", "快樂" to "kuài lè",
            "长大" to "zhǎng dà", "長大" to "zhǎng dà", "长江" to "cháng jiāng", "長江" to "cháng jiāng",
            "还有" to "hái yǒu", "還有" to "hái yǒu", "还钱" to "huán qián", "還錢" to "huán qián",
            "什么" to "shén me", "什麼" to "shén me", "知道" to "zhī dào", "可以" to "kě yǐ",
            "电影" to "diàn yǐng", "電影" to "diàn yǐng", "字幕" to "zì mù", "学习" to "xué xí", "學習" to "xué xí",
            "喜欢" to "xǐ huan", "喜歡" to "xǐ huan", "睡觉" to "shuì jiào", "睡覺" to "shuì jiào",
            "我" to "wǒ", "你" to "nǐ", "他" to "tā", "她" to "tā", "爱" to "ài", "愛" to "ài",
            "是" to "shì", "不" to "bù", "在" to "zài", "有" to "yǒu", "吗" to "ma", "嗎" to "ma",
            "人" to "rén", "天" to "tiān", "家" to "jiā", "水" to "shuǐ", "走" to "zǒu", "去" to "qù",
        )

        fun validated(word: String, reading: String): String? {
            if (word.length !in 1..MAX_WORD * 2 || reading.length !in 1..MAX_WORD * 10 ||
                !word.codePoints().allMatch(Character::isIdeographic)) return null
            val value = Normalizer.normalize(reading.lowercase(Locale.ROOT), Normalizer.Form.NFC)
            val parts = value.split(' ')
            return value.takeIf { parts.size == word.codePointCount(0, word.length) && parts.size <= MAX_WORD &&
                parts.all(syllable::matches) }
        }

        /** UTF-8 TSV. Reject a bad row or duplicate instead of installing half an override list. */
        fun dictionary(bytes: ByteArray): Map<String, String>? {
            if (bytes.size !in 1..MAX_BYTES) return null
            val result = linkedMapOf<String, String>()
            for (row in bytes.toString(Charsets.UTF_8).removePrefix("\uFEFF").lineSequence()) {
                if (row.isEmpty()) continue
                val word = row.substringBefore('\t')
                val pinyin = validated(word, row.substringAfter('\t', "")) ?: return null
                if (result.put(word, pinyin) != null || result.size > 2048) return null
            }
            return result.takeIf { it.isNotEmpty() }
        }
    }
}

/** Only a manual word pick writes here. The owner guard also fences same-profile return visits. */
internal class ReadingGlossary(
    private val read: () -> String?,
    private val write: (String?) -> Unit,
    private val admit: (() -> Boolean) -> Boolean,
) {
    private var snapshot: String? = null
    var words: Map<String, String> = emptyMap()
        private set
    val available = admit {
        try {
            val raw = read()
            val parsed = if (raw == null) emptyMap() else raw.takeIf { it.length <= CaptionPronunciation.MAX_BYTES }
                ?.let { CaptionPronunciation.dictionary(it.toByteArray()) }?.takeIf { it.size <= LIMIT }
                ?: return@admit false
            snapshot = raw
            words = parsed
            true
        } catch (_: RuntimeException) { false }
    }

    fun put(word: String, pinyin: String): Boolean {
        val value = CaptionPronunciation.validated(word, pinyin) ?: return false
        if (words.size >= LIMIT || word in words) return false
        return change(words + (word to value))
    }

    fun remove(word: String) = word in words && change(words - word)

    private fun change(next: Map<String, String>) = available && admit {
        try {
            if (snapshot != read()) return@admit false
            val value = next.entries.joinToString("\n") { "${it.key}\t${it.value}" }.ifEmpty { null }
            write(value)
            if (read() != value) return@admit false
            words = next
            snapshot = value
            true
        } catch (_: RuntimeException) { false }
    }

    companion object { const val LIMIT = 100 }
}

/** The second file has its own timebase. Reuse the renderer's overlap and seek index. */
internal class ReadingTrack(cues: List<TimedCue>) {
    private val lines = cues.sortedBy { it.startMs }
    private val index = SubtitleReferencePresentationCore.IntervalIndex(lines.map {
        SubtitleReferencePresentationCore.SourceCue(it.startMs, it.endMs, it.text)
    })
    private val clock = SubtitleReferencePresentationCore.BoundaryClock()
    private var visible: String? = null

    fun at(positionMs: Long, offsetMs: Long): String? {
        if (positionMs < 0) return null
        val time = positionMs - offsetMs
        if (clock.changed(index, index.boundaryAt(time))) {
            visible = index.lookup(time).take(4).joinToString("\n") {
                lines[it].text.take(CaptionPronunciation.MAX_TEXT)
            }.takeIf(String::isNotBlank)
        }
        return visible
    }
}

/** Even a cold transliterator can finish after a seek. Recheck the cue and the original choice. */
internal class ReadingSampler {
    private var previous: String? = null

    suspend fun sample(
        rendered: suspend () -> String?,
        current: () -> Boolean,
        convert: suspend (String) -> CaptionReading?,
        publish: (CaptionReading?) -> Unit,
    ) {
        val text = if (current()) rendered() else null
        if (!current()) {
            previous = null
            publish(null)
            return
        }
        if (previous == text) return
        previous = null
        publish(null)
        if (text == null) return
        val converted = convert(text)
        if (current() && rendered() == text && current()) {
            previous = text
            publish(converted)
        }
    }
}
