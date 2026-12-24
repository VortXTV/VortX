package com.vortx.android.sources

import android.content.SharedPreferences
import com.vortx.android.sync.NativeSettingsFence
import java.text.Normalizer
import kotlinx.coroutines.flow.StateFlow

internal const val SHARED_PATTERN_FIELD = "sources.avoid.v1"

/** Imported Avoid terms are always literal, even if the viewer uses regular expressions for manual keywords. */
class SourcePatternList private constructor(
    internal val terms: List<String>,
    internal val exceptions: Set<String>,
) {
    private val effective = terms.filterNot { it in exceptions }
    // Keep local spellings and exceptions intact. Only matching needs canonical equivalents.
    private val matchTerms = effective.map { Normalizer.normalize(it, Normalizer.Form.NFC) }
    internal val active get() = effective.isNotEmpty()
    internal val count get() = effective.size
    internal val cacheSuffix by lazy {
        if (active) "|patterns=" + SourceQuickFilterMemory.ownerTag(effective.joinToString("\n")) else ""
    }
    internal val export get() = terms.joinToString("\n")
    // Only a reviewed list can be encoded. Device exceptions and imported lists have separate stores.
    internal val wire get() = if (terms.isEmpty()) null else "v1\n$export"

    internal fun withShared(shared: SourcePatternList, ignored: SourcePatternList, kids: Boolean): SourcePatternList {
        val applied = if (kids) shared.terms else shared.terms - ignored.terms.toSet()
        return if (applied.isEmpty()) this else SourcePatternList((effective + applied).distinct(), emptySet())
    }

    internal val encoded get() = "v1\n$export\n\n" + exceptions.joinToString("\n")

    /** StreamRanking supplies the same cleaned, lowercased title line as for the manual keywords. */
    internal fun matches(text: String): Boolean {
        if (matchTerms.isEmpty()) return false
        val title = Normalizer.normalize(text, Normalizer.Form.NFC)
        return matchTerms.any { title.contains(it) }
    }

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

        private fun parse(input: String, shared: Boolean = false): List<String>? {
            if (input.length !in 1..MAX_INPUT) return null
            val terms = linkedSetOf<String>()
            for (line in input.replace("\r\n", "\n").split('\n')) {
                val lower = line.trim(' ').lowercase()
                // Shared bytes must agree with clients using canonical string equality.
                val term = if (shared) Normalizer.normalize(lower, Normalizer.Form.NFC) else lower
                if (term.isEmpty()) continue
                if (term.length > MAX_TERM_LENGTH || term.none { it.isLetterOrDigit() } ||
                    term.any { !it.isLetterOrDigit() && it !in " ._+-" }) return null
                terms += term
                if (terms.size > MAX_TERMS) return null
            }
            return terms.toList().takeIf { it.isNotEmpty() }
        }

        internal fun sharedPreview(input: String) =
            parse(input, shared = true)?.let { SourcePatternList(it, emptySet()) }

        internal fun shared(raw: String?): SourcePatternList? {
            if (raw == null) return EMPTY
            if (raw.length > MAX_INPUT + 3 || !raw.startsWith("v1\n")) return null
            return sharedPreview(raw.drop(3))?.takeIf { it.wire == raw }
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
        return localList(viewer)?.takeIf { viewer == current() }
    }

    private fun localList(viewer: SourceLimitViewer): SourcePatternList? {
        val raw = try { prefs.getString(viewer.patternKey, null) } catch (_: ClassCastException) { return null }
        return SourcePatternList.decode(raw)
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

    private val SourceLimitViewer.syncKey get() = "$key.patternSync"

    private fun optedIn(viewer: SourceLimitViewer) =
        try { prefs.getString(viewer.syncKey, null) == "1" } catch (_: ClassCastException) { false }

    private fun localExceptions(viewer: SourceLimitViewer) =
        try { SourcePatternList.shared(prefs.getString(viewer.syncKey + ".except", null)) }
        catch (_: ClassCastException) { null }

    fun enabled(viewer: SourceLimitViewer) = viewer == current() && optedIn(viewer) && viewer == current()

    fun exceptions(viewer: SourceLimitViewer): SourcePatternList? {
        if (viewer != current() || !optedIn(viewer)) return null
        return localExceptions(viewer)?.takeIf { viewer == current() && optedIn(viewer) }
    }

    private fun put(viewer: SourceLimitViewer, key: String, raw: String?): Boolean {
        if (viewer != current()) return false
        return try {
            val editor = prefs.edit()
            if (raw == null) editor.remove(key) else editor.putString(key, raw)
            if (viewer != current()) return false
            editor.apply()
            viewer == current()
        } catch (_: NativeSettingsFence.RestoreFlatSettingsBusy) { false }
    }

    fun setEnabled(viewer: SourceLimitViewer, next: Boolean): Boolean = synchronized(writeLock) {
        if (enabled(viewer) == next) return false
        if (!put(viewer, viewer.syncKey, if (next) "1" else null)) return false
        SourcePatternSync.invalidate()
        enabled(viewer) == next
    }

    fun toggleException(viewer: SourceLimitViewer, expected: SourcePatternList, term: String): Boolean =
        synchronized(writeLock) {
            if (exceptions(viewer) != expected) return false
            val terms = if (term in expected.terms) expected.terms - term else expected.terms + term
            val next = if (terms.isEmpty()) SourcePatternList.EMPTY
                else SourcePatternList.sharedPreview(terms.joinToString("\n"))?.takeIf { it.terms == terms } ?: return false
            put(viewer, viewer.syncKey + ".except", next.wire) && exceptions(viewer) == next
        }

    fun rankingPatterns(
        kids: Boolean,
        projection: StateFlow<SourcePatternSync.Snapshot?> = SourcePatternSync.state,
    ): SourcePatternList {
        val viewer = current() ?: return SourcePatternList.EMPTY
        // Compute the viewer digest only at entry and exit, never per term or preference.
        val local = localList(viewer) ?: SourcePatternList.EMPTY
        val snapshot = if (optedIn(viewer)) {
            SourcePatternSync.observe(viewer)
            projection.value?.takeIf { it.viewer == viewer }
        } else null
        // A future or damaged local mask stays read-only. It cannot disable the shared list.
        val ignored = if (snapshot == null || kids || snapshot.kids) SourcePatternList.EMPTY
            else localExceptions(viewer) ?: SourcePatternList.EMPTY
        if (viewer != current()) return SourcePatternList.EMPTY
        val latest = projection.value
        if (snapshot == null || latest?.viewer != viewer ||
            latest.generation != snapshot.generation || !optedIn(viewer)) return local
        return local.withShared(latest.capture.revision.list, ignored, kids || latest.kids)
    }

    private companion object { val writeLock = Any() }
}

/** Only after a confirmed removal. Use the captured account even if another profile is now active. */
internal fun forgetSourcePatterns(prefs: SharedPreferences, owner: String?, profile: String) {
    val key = sourceLimitKey(owner, profile) ?: return
    prefs.edit().remove("$key.patterns").remove("$key.patternSync").remove("$key.patternSync.except").apply()
}
