package com.vortx.android.sources

import android.content.SharedPreferences
import com.vortx.android.sync.NativeSettingsFence

/** Imported Avoid terms are always literal, even if the viewer uses regular expressions for manual keywords. */
class SourcePatternList private constructor(
    internal val terms: List<String>,
    internal val exceptions: Set<String>,
) {
    private val effective = terms.filterNot { it in exceptions }
    internal val active get() = effective.isNotEmpty()
    internal val count get() = effective.size
    internal val cacheSuffix by lazy {
        if (active) "|patterns=" + SourceQuickFilterMemory.ownerTag(effective.joinToString("\n")) else ""
    }
    internal val export get() = terms.joinToString("\n")
    internal val encoded get() = "v1\n$export\n\n" + exceptions.joinToString("\n")

    /** StreamRanking supplies the same cleaned, lowercased title line as for the manual keywords. */
    internal fun matches(text: String) = effective.any { text.contains(it) }

    /** Replacements keep local exceptions even when a previously ignored term temporarily disappears. */
    internal fun preview(input: String): SourcePatternList? =
        parse(input)?.let { SourcePatternList(it, exceptions) }

    internal fun except(term: String, ignore: Boolean): SourcePatternList? {
        if (term !in terms && term !in exceptions) return null
        val next = if (ignore) exceptions + term else exceptions - term
        return if (next.size <= MAX_TERMS) SourcePatternList(terms, next) else null
    }

    override fun equals(other: Any?) =
        other is SourcePatternList && terms == other.terms && exceptions == other.exceptions
    override fun hashCode() = 31 * terms.hashCode() + exceptions.hashCode()

    companion object {
        internal val EMPTY = SourcePatternList(emptyList(), emptySet())
        internal const val MAX_INPUT = 2048
        private const val MAX_TERMS = 32
        private const val MAX_TERM_LENGTH = 48

        private fun parse(input: String): List<String>? {
            if (input.length !in 1..MAX_INPUT) return null
            val terms = linkedSetOf<String>()
            for (line in input.replace("\r\n", "\n").split('\n')) {
                val term = line.trim(' ').lowercase()
                if (term.isEmpty()) continue
                if (term.length > MAX_TERM_LENGTH || term.none { it.isLetterOrDigit() } ||
                    term.any { !it.isLetterOrDigit() && it !in " ._+-" }) return null
                terms += term
                if (terms.size > MAX_TERMS) return null
            }
            return terms.toList().takeIf { it.isNotEmpty() }
        }

        internal fun decode(raw: String?): SourcePatternList? {
            if (raw == null) return EMPTY
            if (raw.length > 2 * MAX_INPUT + 5 || !raw.startsWith("v1\n")) return null
            val parts = raw.drop(3).split("\n\n", limit = 2)
            if (parts.size != 2) return null
            val terms = parse(parts[0]) ?: return null
            val exceptions = if (parts[1].isEmpty()) emptySet() else parse(parts[1])?.toSet() ?: return null
            return SourcePatternList(terms, exceptions).takeIf { it.encoded == raw }
        }
    }
}

/** A separate entry under the existing device-only source limits namespace. No flat keyword or sync writes. */
internal class SourcePatternStore(
    private val prefs: SharedPreferences,
    private val current: () -> SourceLimitViewer? = ::sourceLimitViewer,
) {
    private val SourceLimitViewer.patternKey get() = "$key.patterns"

    fun read(viewer: SourceLimitViewer? = current()): SourcePatternList? {
        if (viewer == null || viewer != current()) return null
        val raw = try { prefs.getString(viewer.patternKey, null) } catch (_: ClassCastException) { return null }
        return SourcePatternList.decode(raw)?.takeIf { viewer == current() }
    }

    fun export(viewer: SourceLimitViewer, expected: SourcePatternList): String? =
        expected.export.takeIf { it.isNotEmpty() && expected == read(viewer) }

    fun save(viewer: SourceLimitViewer, expected: SourcePatternList, next: SourcePatternList): Boolean =
        synchronized(writeLock) {
            if (read(viewer) != expected) return false
            try {
                val editor = prefs.edit()
                if (next == SourcePatternList.EMPTY) editor.remove(viewer.patternKey)
                else editor.putString(viewer.patternKey, next.encoded)
                if (viewer != current()) return false
                editor.apply()
            } catch (_: NativeSettingsFence.RestoreFlatSettingsBusy) {
                return false
            }
            read(viewer) == next
        }

    private companion object { val writeLock = Any() }
}
