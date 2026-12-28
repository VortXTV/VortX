package com.vortx.android.player.subtitles

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** The source is immutable. A sparse model response never renumbers subsequent lines. */
internal object LocalCaptionTranslation {
    private const val BATCH = 16

    private fun valid(text: String) = text.length <= 4096 && text.isNotBlank() &&
        text.none { it == '\ufffd' || (it != '\n' && it.isISOControl()) } &&
        !text.codePoints().anyMatch { it in 0xd800..0xdfff }

    fun validate(cues: List<TimedCue>) {
        require(cues.size in 1..SubtitleTimingContract.LINE_LIST_MAX_CUES)
        var size = 0
        for (cue in cues) {
            require(valid(cue.text) && cue.startMs >= 0 && cue.startMs < cue.endMs &&
                cue.endMs <= SubtitleTimingContract.CUE_TIMELINE_MAX_MS && cue.endMs - cue.startMs <= 120_000L)
            size += cue.text.toByteArray().size
            require(size <= 1_048_576)
        }
    }

    suspend fun translate(
        cues: List<TimedCue>, current: () -> Boolean,
        batch: suspend (List<String>) -> Map<Int, String>,
    ): List<TimedCue> {
        suspend fun checkOwner() {
            currentCoroutineContext().ensureActive()
            if (!current()) throw CancellationException()
        }
        checkOwner()
        validate(cues)
        val output = ArrayList<TimedCue>()
        var bytes = 0
        for (base in cues.indices step BATCH) {
            checkOwner()
            val group = cues.subList(base, minOf(cues.size, base + BATCH))
            val replies = batch(group.map { it.text })
            checkOwner()
            require(replies.keys.all { it in group.indices })
            for (index in group.indices) {
                val text = replies[index]?.takeUnless(String::isEmpty) ?: continue
                require(valid(text))
                bytes += text.toByteArray().size
                require(bytes <= 2_097_152)
                output.add(group[index].copy(text = text))
            }
        }
        require(output.isNotEmpty())
        return output
    }
}
