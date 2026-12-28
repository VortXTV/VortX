package com.vortx.android.player

import com.vortx.android.skip.SegmentCandidate
import java.text.Normalizer

internal enum class SceneAction { WARN, MUTE, SKIP }
internal enum class SceneNotice { WARN, MUTED, SKIPPED }

internal data class SceneRange(val startMs: Long, val endMs: Long, val action: SceneAction) {
    fun valid(durationMs: Long): Boolean =
        startMs in 0 until endMs && endMs <= durationMs && endMs - startMs >= 1_000 &&
            (action != SceneAction.SKIP || endMs <= durationMs - 5_000)
}

internal data class ScenePlan(
    val enabled: Boolean = false,
    val ranges: List<SceneRange> = emptyList(),
    val maskWords: Boolean = false,
    val words: Set<String> = emptySet(),
) {
    val mask get() = if (maskWords) words else emptySet()
    val empty get() = ranges.isEmpty() && words.isEmpty()

    fun valid(durationMs: Long) = durationMs in 1..86_400_000L && ranges.size <= 32 &&
        ranges.all { it.valid(durationMs) } && ranges.zipWithNext().all { (a, b) -> a.endMs <= b.startMs } &&
        words.size <= 32 && words.all { it.length in 1..48 && sceneToken.matches(it) && it == canonical(it) } &&
        (!maskWords || words.isNotEmpty())

    override fun toString() = "ScenePlan"
}

/** Draft operations are reversible until the viewer explicitly saves the list. */
internal class SceneEdits(initial: ScenePlan) {
    var plan = initial
        private set
    private val deleted = ArrayDeque<SceneRange>()
    val canUndo get() = deleted.isNotEmpty()

    fun put(previous: SceneRange?, range: SceneRange, durationMs: Long): Boolean {
        if (previous != null && previous !in plan.ranges) return false
        val retained = plan.ranges.filterNot { it == previous }
        val candidate = plan.copy(ranges = (retained + range).sortedBy { it.startMs })
        if (!candidate.valid(durationMs)) return false
        deleted.clear()
        plan = candidate
        return true
    }

    fun remove(range: SceneRange): Boolean {
        if (range !in plan.ranges) return false
        deleted.addLast(range)
        plan = plan.copy(ranges = plan.ranges - range)
        return true
    }

    fun undo(): Boolean {
        val range = deleted.removeLastOrNull() ?: return false
        plan = plan.copy(ranges = (plan.ranges + range).sortedBy { it.startMs })
        return true
    }
}

internal fun sceneTime(text: String): Long? {
    val raw = text.trim()
    if (raw.length !in 1..14) return null
    val parts = raw.substringBefore('.').split(':')
    if (parts.size !in 1..3) return null
    var seconds = 0L
    for ((index, piece) in parts.withIndex()) {
        if (piece.isEmpty() || piece.length > 5 || !piece.all { it in '0'..'9' }) return null
        val n = piece.toInt()
        if (index > 0 && (piece.length != 2 || n >= 60)) return null
        seconds = seconds * 60 + n
    }
    val fraction = raw.substringAfter('.', "0")
    if (fraction.length !in 1..3 || !fraction.all { it in '0'..'9' }) return null
    return (seconds * 1000 + fraction.padEnd(3, '0').toInt()).takeIf { it <= 86_400_000L }
}

internal fun sceneStamp(ms: Long): String {
    val seconds = ms / 1_000
    val hours = if (seconds < 3_600) "" else "${seconds / 3_600}:"
    val minutes = (seconds / 60 % 60).toString().padStart(2, '0')
    val rest = (seconds % 60).toString().padStart(2, '0')
    val fraction = if (ms % 1000L == 0L) "" else "." + (ms % 1000L).toString().padStart(3, '0')
    return "$hours$minutes:$rest$fraction"
}

// Match complete Unicode words. The input never becomes a regular expression.
private val sceneToken = Regex("""[\p{L}\p{M}\p{N}_]++(?:['’\-][\p{L}\p{M}\p{N}_]++)*+""")
private fun canonical(text: String) = Normalizer.normalize(text.lowercase(), Normalizer.Form.NFC)

internal fun sceneWords(input: String): Set<String>? {
    if (input.length > 1_632) return null
    if (input.isBlank()) return emptySet()
    val words = input.split(',')
    if (words.size > 32) return null
    return words.mapTo(linkedSetOf()) {
        val word = canonical(it.trim())
        if (word.length !in 1..48 || !sceneToken.matches(word)) return null
        word
    }
}

internal class SceneWords(private val chosen: Set<String>) {
    fun mask(text: String): String = if (chosen.isEmpty()) text else sceneToken.replace(text) {
        val word = it.value
        if (word.length <= 144 && canonical(word) in chosen) "•".repeat(word.length) else word
    }
}

// Include the original candidates. The resolved skip list deliberately omits protected scenes.
internal fun allowSceneSkip(range: SceneRange, durationMs: Long, markers: List<SegmentCandidate>, waiting: Boolean): Boolean =
    !waiting && range.action == SceneAction.SKIP && range.valid(durationMs) &&
        markers.none { it.source == SegmentCandidate.Source.INCOMPLETE_CACHE ||
            it.start * 1_000 < range.endMs && it.end * 1_000 > range.startMs }

/** Releasing an old or duplicate handle can never affect a later mute. */
internal class SceneSound {
    private var releaseCurrent: (() -> Unit)? = null

    @Synchronized
    fun take(start: () -> Boolean, restore: () -> Unit): (() -> Unit)? {
        if (releaseCurrent != null || !start()) return null
        val lease = { restore() }
        releaseCurrent = lease
        return { synchronized(this) { if (releaseCurrent === lease) release() } }
    }

    @Synchronized
    fun release() {
        val restore = releaseCurrent ?: return
        releaseCurrent = null
        restore()
    }
}

/** One playback load. Position callbacks drive this state machine, never a timer or history. */
internal class SceneGuard(initialRevision: Long? = null) {
    private var revision = initialRevision
    private var landing = false
    private var inside: SceneRange? = null
    private var yielded = false
    private var warnOnly = false
    private var restore: (() -> Unit)? = null
    private var closed = false

    private fun release() {
        val end = restore
        restore = null
        end?.invoke()
    }

    val muting get() = restore != null

    fun suspendActions() = release()

    fun manualSound() {
        if (inside?.action == SceneAction.MUTE) {
            yielded = true
            warnOnly = false
        }
        release()
    }

    fun close() {
        closed = true
        release()
    }

    fun advance(
        plan: ScenePlan, position: Long, seekRevision: Long, pending: Boolean, active: Boolean,
        maySkip: (SceneRange) -> Boolean, mute: () -> (() -> Unit)?, seek: (Long) -> Boolean,
        menuOpen: Boolean = false,
    ): SceneNotice? {
        if (closed) return null
        if (pending || revision?.let { it != seekRevision } == true) landing = true
        revision = seekRevision
        if (pending || !plan.enabled || position < 0) {
            release()
            inside = null
            if (!pending) landing = false
            return null
        }
        val range = plan.ranges.firstOrNull { position in it.startMs until it.endMs }
        if (range != inside || landing) {
            release()
            inside = range
            warnOnly = false
            // A deliberate seek into a range plays through it. Re-arm on a later natural entry.
            yielded = landing && range != null
            landing = false
        }
        if (!active) {
            release()
            return null
        }
        if (range == null) return SceneNotice.WARN.takeIf {
            plan.ranges.any { it.action == SceneAction.WARN && it.startMs - position in 1..3_000 }
        }
        if (range.action == SceneAction.WARN || warnOnly) return SceneNotice.WARN
        if (yielded) return null
        if (range.action == SceneAction.SKIP) {
            yielded = true
            if (!menuOpen && maySkip(range) && seek(range.endMs)) return SceneNotice.SKIPPED
        } else {
            if (restore == null) restore = mute()
            if (restore != null) return SceneNotice.MUTED
        }
        warnOnly = true
        return SceneNotice.WARN
    }
}
