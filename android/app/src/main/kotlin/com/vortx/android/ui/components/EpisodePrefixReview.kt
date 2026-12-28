package com.vortx.android.ui.components

import com.vortx.android.engine.TvSeriesPlan
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import java.util.concurrent.atomic.AtomicBoolean

/** One explicit confirmation. The same admission must survive the repository's final write guard. */
internal class EpisodePrefixReview(
    val shown: MetaDetail,
    val episode: Episode,
    private val admitted: () -> Boolean,
) {
    private val open = AtomicBoolean(true)
    private val saving = AtomicBoolean(false)

    fun close() { open.set(false) }

    fun current(): Boolean {
        if (open.get() && !admitted()) close()
        return open.get()
    }

    fun claim(plan: TvSeriesPlan): Boolean =
        plan.mark && plan.title == shown.id && plan.prefix?.endpoint == episode.id && plan.ids.isNotEmpty() &&
            current() && saving.compareAndSet(false, true)
}
