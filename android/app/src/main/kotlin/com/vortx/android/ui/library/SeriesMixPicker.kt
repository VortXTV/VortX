package com.vortx.android.ui.library

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.random.Random

/** Only an explicit Start, Next or Redraw reads episode metadata. No preview writes history. */
internal class SeriesMixPicker(
    private val current: () -> Boolean,
    private val readSaved: suspend () -> List<MixSeries>,
    private val readEpisodes: suspend (MixSeries) -> List<MixEpisode>,
    private val nextInt: (Int) -> Int = Random.Default::nextInt,
) {
    private suspend fun requireViewer() {
        currentCoroutineContext().ensureActive()
        check(current())
    }

    suspend fun saved(): Map<String, MixSeries> {
        requireViewer()
        val rows = readSaved()
        val saved = withContext(Dispatchers.Default) { rows.filter { it.eligible() }.associateBy { it.key } }
        requireViewer()
        return saved
    }

    suspend fun admits(preview: MixPreview): Boolean {
        val allowed = saved()
        return allowed[preview.series.key] == preview.series && preview.mix.shows.count { it.key in allowed } >= 2
    }

    suspend fun draw(mix: SeriesMix, previous: MixPreview? = null): MixPreview? = withTimeoutOrNull(25_000) {
        val permitted = saved()
        val redraw = previous?.takeIf { it.mix == mix }
        val pivot = redraw?.series?.key ?: mix.lastShow
        val start = mix.shows.indexOfFirst { it.key == pivot } + 1
        val rotation = (mix.shows.drop(start) + mix.shows.take(start)).filter { it.key in permitted }
        if (rotation.size < 2) return@withTimeoutOrNull null
        for (show in rotation) {
            requireViewer()
            val series = permitted.getValue(show.key)
            val episodes = withTimeoutOrNull(6_000) {
                withContext(Dispatchers.Default) { readEpisodes(series).eligibleFor(show.mode, series.id) }
            }.orEmpty()
            requireViewer()
            if (episodes.isEmpty()) continue
            val episode = if (show.mode == MixMode.SHUFFLE) {
                val prior = redraw?.takeIf { it.series == series }?.episode?.point
                val choices = episodes.filter { it.point != show.last }.ifEmpty { episodes }
                val options = choices.filter { it.point != prior }.ifEmpty { choices }
                options[if (options.size == 1) 0 else nextInt(options.size)]
            } else {
                episodes.firstOrNull { show.last == null || it.point > show.last } ?: episodes.first()
            }
            return@withTimeoutOrNull MixPreview(mix, series, episode).takeIf { admits(it) }
        }
        null
    }
}
