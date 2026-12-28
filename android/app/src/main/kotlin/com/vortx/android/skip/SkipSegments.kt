package com.vortx.android.skip

import kotlin.math.roundToInt
import kotlin.math.roundToLong

/// Skip-segment model + resolver, a line-for-line Kotlin port of `app/Sources/Player/SkipSegments.swift`.
/// Pure value types and pure functions (no Android, no network), so this unit-tests identically to the
/// Swift original and is shared by the crowd fetch ([SkipTimestampService]) and the player skip button.

/// One entry from mpv's `chapter-list` (a title and its start time, in seconds). Mirrors Apple `MPVChapter`.
data class MpvChapter(val title: String, val start: Double)

/** A profile can keep an intro or recap manual without changing the shared delay. */
internal data class AutoSkipKinds(val intro: Boolean = true, val recap: Boolean = true)

/// A skippable span the player offers to jump past. Mirrors Apple `SkipSegment`.
data class SkipSegment(val kind: Kind, val start: Double, val end: Double, val serverPrompt: Boolean = false,
                       val manualOnly: Boolean = false, val promptVisible: Boolean = true,
                       val automatic: Boolean? = null) {
    // Checking the selected server for cues never consents to an automatic seek.
    internal fun automaticDelaySeconds(configured: Int, kinds: AutoSkipKinds = AutoSkipKinds()): Double = when {
        serverPrompt || manualOnly || automatic == false -> 0.0
        automatic == true -> (configured.takeIf { it > 0 } ?: AutoSkipCountdownPolicy.DEFAULT_DELAY_SECONDS).toDouble()
        kind == Kind.INTRO && !kinds.intro -> 0.0
        kind == Kind.RECAP && !kinds.recap -> 0.0
        else -> configured.toDouble()
    }

    enum class Kind(val raw: String) {
        INTRO("intro"), RECAP("recap"), CREDITS("credits"), PREVIEW("preview");

        companion object {
            // A protected scene has no skippable kind.
            fun fromRaw(raw: String): Kind? = entries.firstOrNull { it.raw == raw }
        }
    }

    val id: String get() = "${kind.raw}-${start.toInt()}"

    val label: String get() = when (kind) {
        Kind.INTRO -> "Skip Intro"
        Kind.RECAP -> "Skip Recap"
        Kind.CREDITS -> "Skip Credits"
        Kind.PREVIEW -> "Skip Preview"
    }
}

/** A null kind is protection only. It is never submitted or displayed as a skip action. */
data class SegmentCandidate(
    val kind: SkipSegment.Kind?,
    val start: Double,
    val end: Double,
    val source: Source,
    val confidence: Double,
    val releaseMatched: Boolean = false,
    val identityMatched: Boolean = false,
    val boundedTiming: Boolean = true,
) {
    enum class Source(val priority: Int) {
        CHAPTER(0), CROWD_API(1), SERVER(2), MANUAL(3), INCOMPLETE_CACHE(-1),
    }

    val manualOnly: Boolean get() = source == Source.CROWD_API && (!releaseMatched || confidence <= 0.0)

    companion object {
        // A pre-scene cache supplies no trustworthy tail boundary and no interval to subtract.
        val incompleteCache = SegmentCandidate(null, 0.0, 0.0, Source.INCOMPLETE_CACHE, 0.0)

        fun story(start: Double, end: Double?, source: Source) =
            SegmentCandidate(null, start, end ?: Double.POSITIVE_INFINITY, source, 1.0)
    }
}

/** Prompt timing is presentation only. Keys, automatic countdowns and seeks keep the original segment. */
internal class IntroPromptTiming(private val starts: Map<SkipSegment, Double>) {
    fun at(segments: List<SkipSegment>, positionMs: Long): SkipSegment? {
        val current = SkipSegments.activeAt(segments, positionMs)
        if (starts.isEmpty()) return current
        val seconds = positionMs / 1000.0
        if (current != null) {
            val start = starts[current] ?: return current
            return current.takeIf { seconds >= start }
        }
        // Never cross a later marker, or reuse an early window after its source or timing changed.
        val next = segments.asSequence().filter { it.start > seconds }.minByOrNull { it.start } ?: return null
        return next.takeIf { seconds >= (starts[it] ?: it.start) }
    }

    fun adjusts(segment: SkipSegment) = segment in starts

    fun leads(segment: SkipSegment, positionMs: Long): Boolean {
        val first = starts[segment] ?: return false
        val now = positionMs / 1000.0
        return now >= first && now < segment.start
    }

    fun acceptsCorrection(pressed: SkipSegment, current: SkipSegment, positionMs: Long): Boolean {
        if (!adjusts(current) || pressed == current) return true
        // A held tap can follow improved evidence for the same active window, never a new lead.
        val now = positionMs / 1000.0
        return now >= current.start && now >= pressed.start && now < pressed.end
    }

    companion object {
        val Original = IntroPromptTiming(emptyMap())
        const val LIMIT = 10
        fun clamp(seconds: Int) = seconds.coerceIn(-LIMIT, LIMIT)

        fun previewSecond(seconds: Int): Int {
            val example = SkipSegment(SkipSegment.Kind.INTRO, 20.0, 50.0)
            val timing = SkipTimeline(listOf(example), 0.0).introPrompts(seconds)
            return (timing.starts[example] ?: example.start).toInt()
        }
    }
}

enum class CreditScenes { MID, POST, BOTH, UNSPECIFIED }

data class SkipTimeline(
    val segments: List<SkipSegment>,
    val protectedUntil: Double,
    private val storyEnds: List<Double>? = listOf(protectedUntil),
    val creditScenes: CreditScenes? = null,
    // Resolved skip spans exclude protected stories. Keep their real intervals for scrub previews.
    private val stories: List<SegmentCandidate> = emptyList(),
) {
    internal fun permitsPreview(firstMs: Long, lastMs: Long): Boolean {
        if (storyEnds == null || (protectedUntil > 0.0 && stories.isEmpty())) return false
        val first = firstMs / 1000.0
        val last = lastMs / 1000.0
        return stories.none { first < it.end && last >= it.start } &&
            segments.none { (it.kind == SkipSegment.Kind.CREDITS || it.kind == SkipSegment.Kind.PREVIEW) &&
                first < it.end && last >= it.start }
    }

    internal fun introPrompts(
        seconds: Int,
        waitingForMarkers: Boolean = false,
    ): IntroPromptTiming {
        val offset = IntroPromptTiming.clamp(seconds)
        if (offset == 0 || offset < 0 && (waitingForMarkers || storyEnds == null)) return IntroPromptTiming.Original
        val starts = buildMap {
            for (span in segments) {
                if (span.kind != SkipSegment.Kind.INTRO) continue
                val startMs = (span.start * 1000).roundToLong()
                val lastMs = maxOf(startMs, (span.end * 1000).roundToLong() - 1000L)
                val requested = (startMs + offset * 1000L).coerceIn(0L, lastMs) / 1000.0
                val barrier = storyEnds.orEmpty().filter { it <= span.start }.maxOrNull() ?: 0.0
                val first = maxOf(requested, barrier)
                if (first != span.start) put(span, first)
            }
        }
        return IntroPromptTiming(starts)
    }

    // Open-ended protection remains until the separate, confirmed natural end.
    fun holdsAdvance(positionMs: Long) = positionMs / 1000.0 < protectedUntil

    // Do not let the usual 1% EOF tolerance consume a story. Keep the final decoder tick margin.
    fun endsBeforeStory(positionMs: Long, durationMs: Long, pending: Boolean = false) =
        (pending || holdsAdvance(positionMs)) && durationMs > 0 && positionMs < durationMs - 2_000L
}

object SegmentResolver {
    fun resolve(
        candidates: List<SegmentCandidate>,
        duration: Double,
        chapters: List<MpvChapter> = emptyList(),
    ): List<SkipSegment> = timeline(candidates, duration, chapters).segments

    fun timeline(
        candidates: List<SegmentCandidate>,
        duration: Double,
        chapters: List<MpvChapter> = emptyList(),
    ): SkipTimeline {
        if (!duration.isFinite() || duration <= 0) return SkipTimeline(emptyList(), 0.0)
        val all = candidates + SkipSegments.chapterCandidates(chapters, duration)
        val incomplete = all.any { it.source == SegmentCandidate.Source.INCOMPLETE_CACHE }
        val stories = all.filter { it.kind == null && it.start.isFinite() && it.start >= 0.0 &&
            it.start < duration && it.end > it.start }.sortedBy { it.start }
        val pool = all.mapNotNull { clamp(it, duration, stories) }.toMutableList()
        // Keep this file’s distinct recap and opening if a title estimate crosses their boundary.
        val opening = pool.filter { it.source == SegmentCandidate.Source.CHAPTER &&
            (it.kind == SkipSegment.Kind.INTRO || it.kind == SkipSegment.Kind.RECAP) }
        if (opening.any { it.kind == SkipSegment.Kind.INTRO } && opening.any { it.kind == SkipSegment.Kind.RECAP }) {
            pool.removeAll { span ->
                if (span.source != SegmentCandidate.Source.CROWD_API ||
                    (span.kind != SkipSegment.Kind.INTRO && span.kind != SkipSegment.Kind.RECAP)) return@removeAll false
                val matched = opening.filter { it.start < span.end && span.start < it.end }
                matched.isEmpty() || matched.any { it.kind != span.kind }
            }
        }
        // Only a winning span can exclude an overlapping neighbour, even in a chain of conflicts.
        pool.sortWith(compareByDescending<SegmentCandidate> {
            if (it.source == SegmentCandidate.Source.MANUAL || it.source == SegmentCandidate.Source.SERVER)
                it.source.priority else 0
        }.thenBy { it.manualOnly }.thenByDescending { it.confidence }.thenByDescending { it.source.priority }
            .thenBy { it.start }.thenBy { it.end }.thenBy { it.kind })
        val result = mutableListOf<SkipSegment>()
        for (span in pool) {
            val kind = span.kind ?: continue
            if (result.any { it.start < span.end && span.start < it.end }) continue
            val tail = kind == SkipSegment.Kind.CREDITS || kind == SkipSegment.Kind.PREVIEW
            result.add(SkipSegment(kind, span.start, span.end, span.source == SegmentCandidate.Source.SERVER,
                span.manualOnly || (incomplete && tail)))
        }
        val boundary = if (incomplete) Double.POSITIVE_INFINITY else stories.maxOfOrNull {
            if (it.end.isFinite()) minOf(it.end, duration) else it.end
        } ?: 0.0
        // EOF needs the final story end. A leading prompt also needs earlier story boundaries.
        return SkipTimeline(result.sortedBy { it.start }, boundary, if (incomplete) null else stories.map { it.end },
            SkipSegments.creditScenes(stories, chapters, duration), stories)
    }

    private fun clamp(c: SegmentCandidate, duration: Double, stories: List<SegmentCandidate>): SegmentCandidate? {
        if (!c.start.isFinite() || !c.end.isFinite() || !c.confidence.isFinite()) return null
        if (c.source == SegmentCandidate.Source.SERVER && (c.start < 0.0 || c.end > duration)) return null
        fun ms(value: Double) = (value * 1000.0).roundToLong() / 1000.0
        val start = ms(c.start.coerceIn(0.0, duration))
        var end = ms(c.end.coerceIn(0.0, duration))
        if (end - start < 5) return null
        when (c.kind) {
            null -> return null
            SkipSegment.Kind.INTRO, SkipSegment.Kind.RECAP ->
                if (!(end - start <= 1200 && end <= duration * 0.6)) return null
            SkipSegment.Kind.CREDITS, SkipSegment.Kind.PREVIEW ->
                if (start < duration * 0.5) return null
        }
        stories.firstOrNull { it.end > start && it.start < end }?.let { scene ->
            end = ms(scene.start)
            if (end <= start) return null
        }
        return c.copy(start = start, end = end)
    }
}

object SkipSegments {
    fun activeAt(segments: List<SkipSegment>, positionMs: Long): SkipSegment? {
        val seconds = positionMs.coerceAtLeast(0L) / 1000.0
        return segments.asSequence().filter { seconds >= it.start && seconds < it.end }.minByOrNull { it.start }
    }

    fun manualTarget(segments: List<SkipSegment>, positionMs: Long, kind: SkipSegment.Kind): SkipSegment? =
        manualTarget(segments, positionMs, kind, IntroPromptTiming.Original)

    internal fun manualTarget(
        segments: List<SkipSegment>, positionMs: Long, kind: SkipSegment.Kind, timing: IntroPromptTiming,
    ): SkipSegment? = timing.at(segments, positionMs)?.takeIf { it.kind == kind }

    private val punctuation = Regex("[^\\p{L}\\p{N}]+")

    private val storyIndex = Regex(" [1-9][0-9]?$")
    private val storyTitles = setOf(
        "post credits", "post credit", "postcredits", "post credit scene", "post credits scene",
        "mid credit", "mid credits", "mid credit scene", "mid credits scene", "after credits", "after credits scene",
        "stinger", "scène post générique", "escena post créditos", "エンドカード後", "彩蛋",
    )

    private fun storyTitle(title: String) = title.lowercase().replace(punctuation, " ").trim().replace(storyIndex, "")

    /** Only a positive post_credit span or a complete chapter label gives the viewer a hint. */
    internal fun creditScenes(stories: List<SegmentCandidate>, chapters: List<MpvChapter>, duration: Double): CreditScenes? {
        if (stories.isEmpty()) return null
        var mid = false
        var post = stories.any { it.source == SegmentCandidate.Source.CROWD_API }
        var unspecified = false
        for (chapter in chapters) {
            if (!chapter.start.isFinite() || chapter.start < 0 || chapter.start >= duration) continue
            val label = storyTitle(chapter.title)
            if (label !in storyTitles) continue
            when {
                label.startsWith("mid ") -> mid = true
                label == "stinger" || label == "彩蛋" -> unspecified = true
                else -> post = true
            }
        }
        return when {
            mid && post -> CreditScenes.BOTH
            mid -> CreditScenes.MID
            post -> CreditScenes.POST
            unspecified -> CreditScenes.UNSPECIFIED
            else -> null
        }
    }

    /** Match the whole chapter name so an ordinary title like "Ending a friendship" is not a cue. */
    fun chapterCandidates(chapters: List<MpvChapter>, duration: Double): List<SegmentCandidate> {
        if (chapters.isEmpty() || !duration.isFinite() || duration <= 0) return emptyList()
        val sorted = chapters.filter { it.start.isFinite() && it.start >= 0 && it.start < duration }.sortedBy { it.start }
        val candidates = mutableListOf<SegmentCandidate>()
        var end = duration
        for (i in sorted.indices.reversed()) {
            val chapter = sorted[i]
            if (i + 1 < sorted.size && sorted[i + 1].start > chapter.start) end = sorted[i + 1].start
            val title = chapter.title.lowercase().replace(punctuation, " ").trim()
            if (title.replace(storyIndex, "") in storyTitles) {
                candidates.add(SegmentCandidate.story(chapter.start, end, SegmentCandidate.Source.CHAPTER))
                continue
            }
            val kind = when (title) {
                "opening", "intro", "opening credits", "opening theme", "op", "vorspann", "générique de début",
                "apertura", "オープニング", "片头", "片頭" -> SkipSegment.Kind.INTRO
                "recap", "previously", "previously on", "récapitulatif", "resumen", "前回まで", "前情提要" -> SkipSegment.Kind.RECAP
                "ending", "outro", "credits", "closing", "closing credits", "end credits", "ending credits",
                "ending theme", "ed", "crédits", "générique de fin", "abspann", "créditos", "エンディング", "片尾" -> SkipSegment.Kind.CREDITS
                "preview", "next episode", "next episode preview", "vorschau", "avance", "次回予告" -> SkipSegment.Kind.PREVIEW
                else -> continue
            }
            candidates.add(SegmentCandidate(kind, chapter.start, end, SegmentCandidate.Source.CHAPTER, 0.8))
        }
        return candidates.asReversed()
    }

    fun detect(chapters: List<MpvChapter>, duration: Double): List<SkipSegment> =
        SegmentResolver.resolve(chapterCandidates(chapters, duration), duration)
}

/// Pure helper for drawing chapter boundary ticks on the seek bar (both players share it). Side-effect-free
/// so it unit-tests like the skip logic above. Mirrors Apple `ChapterMarks`.
object ChapterMarks {

    /// Chapter start times as fractions of the runtime (0..1), for tick marks along the scrubber. Drops the
    /// implicit leading chapter (start < 1s) and any marker within 5s of the end (cosmetic noise), then
    /// collapses fractions that round to the same 0.1% position so a stable-key list over the result never
    /// has duplicates.
    fun fractions(chapters: List<MpvChapter>, duration: Double): List<Double> {
        if (duration <= 0) return emptyList()
        val seen = HashSet<Int>()
        val out = mutableListOf<Double>()
        for (start in chapters.map { it.start }.sorted()) {
            if (start <= 1 || start >= duration - 5) continue
            val key = ((start / duration) * 1000).roundToInt()
            if (key <= 0 || key >= 1000 || !seen.add(key)) continue
            out.add(key / 1000.0)
        }
        return out
    }
}
