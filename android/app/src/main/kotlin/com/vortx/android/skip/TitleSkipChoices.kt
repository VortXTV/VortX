package com.vortx.android.skip

import com.vortx.android.skip.SegmentCandidate.Source
import com.vortx.android.skip.SkipSegment.Kind
import java.security.MessageDigest
import kotlin.math.abs
import kotlin.math.roundToLong

/** The verified catalogue identity intentionally drops video id, episode, release and provider. */
internal class TitleSkipKey private constructor(val digest: String, val series: Boolean) {
    companion object {
        fun forViewer(slot: String, title: MountedSkipIdentity): TitleSkipKey {
            val series = title.episode != null
            val framed = "skip-v1|${slot.length}|$slot|$series|${title.metaId}"
            val digest = MessageDigest.getInstance("SHA-256").digest(framed.toByteArray())
                .joinToString("") { "%02x".format(it) }
            return TitleSkipKey(digest, series)
        }
    }
}

internal enum class SkipMode(val code: Char) { INHERIT('i'), AUTO('a'), ASK('p'), NEVER('n') }

internal data class SegmentChoice(val mode: SkipMode = SkipMode.INHERIT, val prompt: Boolean = true)

internal data class TitleSkipChoices(
    val intro: SegmentChoice = SegmentChoice(),
    val recap: SegmentChoice = SegmentChoice(),
    val credits: SegmentChoice = SegmentChoice(),
    val requireAgreement: Boolean = false,
    val recovering: Boolean = false,
) {
    operator fun get(kind: Kind): SegmentChoice = when (kind) {
        Kind.INTRO -> intro
        Kind.RECAP -> recap
        Kind.CREDITS -> credits
        Kind.PREVIEW -> SegmentChoice()
    }

    fun with(kind: Kind, choice: SegmentChoice): TitleSkipChoices = when (kind) {
        Kind.INTRO -> copy(intro = choice)
        Kind.RECAP -> copy(recap = choice)
        Kind.CREDITS -> copy(credits = choice)
        Kind.PREVIEW -> this
    }

    fun encode() = buildString {
        append('1')
        for (choice in listOf(intro, recap, credits)) {
            append(choice.mode.code)
            append(if (choice.prompt) '1' else '0')
        }
        append(if (requireAgreement) '1' else '0')
    }

    companion object {
        // A missing record inherits the profile. An unreadable one may have disabled automatic skips.
        private val ask = SegmentChoice(SkipMode.ASK)
        val Unreadable = TitleSkipChoices(ask, ask, ask, recovering = true)

        fun decode(raw: String): TitleSkipChoices? {
            if (raw.length != 8 || raw[0] != '1' || listOf(2, 4, 6, 7).any { raw[it] !in "01" }) return null
            val choices = listOf(1, 3, 5).map { i ->
                val mode = SkipMode.entries.singleOrNull { it.code == raw[i] } ?: return null
                SegmentChoice(mode, raw[i + 1] == '1')
            }
            return TitleSkipChoices(choices[0], choices[1], choices[2], raw[7] == '1')
        }
    }
}

internal enum class CueEvidence { PENDING, UNSUPPORTED, SINGLE, AGREED, CONFLICT }

internal data class TitleSkipPlan(
    val timeline: SkipTimeline, val evidence: Map<SkipSegment, CueEvidence>, val observations: List<SegmentCandidate>,
)

/** Only the current load supplies these candidates. Keep the resolver's original, story-clipped targets. */
internal fun TitleSkipChoices.plan(
    candidates: List<SegmentCandidate>, duration: Double, chapters: List<MpvChapter> = emptyList(),
    waiting: Boolean = false,
): TitleSkipPlan {
    val resolved = SegmentResolver.timeline(candidates, duration, chapters)
    val evidence = mutableMapOf<SkipSegment, CueEvidence>()
    val bounded = (candidates + SkipSegments.chapterCandidates(chapters, duration)).filter {
        it.kind != null && it.boundedTiming && it.start >= 0.0 && it.end <= duration &&
            it.confidence > 0 && it.confidence <= 1 && it.source != Source.INCOMPLETE_CACHE &&
            SegmentResolver.resolve(listOf(it), duration).isNotEmpty()
    }
    val spans = resolved.segments.map { span ->
        if (span.kind == Kind.PREVIEW) return@map span
        val choice = this[span.kind]
        val status = when {
            waiting -> CueEvidence.PENDING
            span.serverPrompt || span.manualOnly -> CueEvidence.UNSUPPORTED
            else -> span.assess(bounded)
        }
        val automatic = when {
            status != CueEvidence.AGREED && (status != CueEvidence.SINGLE || requireAgreement) -> false
            choice.mode == SkipMode.INHERIT -> null
            else -> choice.mode == SkipMode.AUTO
        }
        val applied = span.copy(promptVisible = choice.prompt && choice.mode != SkipMode.NEVER, automatic = automatic)
        evidence[applied] = status
        applied
    }
    return TitleSkipPlan(resolved.copy(segments = spans), evidence, bounded)
}

private fun SkipSegment.assess(bounded: List<SegmentCandidate>): CueEvidence {
    val matching = bounded.filter { it.kind == kind }
    if (matching.isEmpty()) return CueEvidence.UNSUPPORTED
    // Never let a mirror and its public source count as independent clocks. The second clock is
    // the mounted file itself. Compare both raw edges before story clipping can hide a disagreement.
    fun SegmentCandidate.agrees(other: SegmentCandidate) =
        comparableSkipEdge((start * 1000).roundToLong(), (other.start * 1000).roundToLong()) &&
            comparableSkipEdge((end * 1000).roundToLong(), (other.end * 1000).roundToLong())
    val chapters = matching.filter { it.source == Source.CHAPTER }
    // A bounded title estimate can veto a seek but cannot count towards agreement.
    val remote = matching.filter { it.source != Source.CHAPTER }
    if (bounded.any { it.kind != kind && it.start < end && start < it.end } ||
        remote.any { one -> remote.any { !one.agrees(it) } } ||
        chapters.isNotEmpty() && remote.any { one -> chapters.none { one.agrees(it) } }) {
        return CueEvidence.CONFLICT
    }
    val here = matching.filter { it.start < end && start < it.end }
    // The winner itself needs a supported clock, including when its end was clipped at a story.
    if (here.none { abs(it.start - start) < 0.001 && it.end >= end - 0.001 &&
            (it.source == Source.CHAPTER || it.source == Source.CROWD_API && it.releaseMatched) }) {
        return CueEvidence.UNSUPPORTED
    }
    if (here.any { one -> here.any { !one.agrees(it) } }) return CueEvidence.CONFLICT
    return if (here.any { it.source == Source.CHAPTER } && here.any { it.source == Source.CROWD_API && it.releaseMatched && it.identityMatched })
        CueEvidence.AGREED else CueEvidence.SINGLE
}
