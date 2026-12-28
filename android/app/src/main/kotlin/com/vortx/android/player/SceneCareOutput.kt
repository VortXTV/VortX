package com.vortx.android.player

import androidx.media3.common.text.Cue

/** Each accepted effect returns a release handle for exactly that request. */
internal interface SceneOutput {
    fun sceneMute(load: Long): (() -> Unit)?
    fun sceneWords(load: Long, words: Set<String>): (() -> Unit)?
}

/** Leave timing, bitmaps, cue position and the track's original text alone. Never rewrite any file. */
internal fun maskSceneCues(cues: List<Cue>, words: SceneWords?): List<Cue> {
    if (words == null) return cues
    return cues.map { cue ->
        val text = cue.text?.toString() ?: return@map cue
        val masked = words.mask(text)
        if (masked == text) cue else cue.buildUpon().setText(masked).build()
    }
}
