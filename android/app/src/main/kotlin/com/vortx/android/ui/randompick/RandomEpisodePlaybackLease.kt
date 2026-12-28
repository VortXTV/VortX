package com.vortx.android.ui.randompick

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import java.time.Instant

/** Explicit Random Play authority survives source loading, but not any owner/target change. */
internal class RandomEpisodePlaybackLease<O : Any>(
    val owner: O,
    val detailId: String,
    val detailType: MediaType,
    val episode: Episode,
    val request: Any,
    private var providerPlay: (() -> Boolean)? = null,
    private val admission: (MetaDetail) -> Boolean = { true },
) {
    // The source deadline and normal selection compete for the same deliberate Play.
    @Synchronized
    fun takeProviderPlay(forRequest: Any): (() -> Boolean)? {
        if (request !== forRequest) return null
        return providerPlay.also { providerPlay = null }
    }

    fun accepts(
        currentOwner: O?,
        currentRequest: Any?,
        selectedEpisodeId: String?,
        currentDetail: MetaDetail?,
        now: Instant,
    ): Boolean {
        if (owner != currentOwner || request !== currentRequest || selectedEpisodeId != episode.id) return false
        if (currentDetail == null || currentDetail.id != detailId || currentDetail.type != detailType) return false
        return admission(currentDetail) && RandomPickPolicy.episodeCandidates(currentDetail, now).any {
            it.id == episode.id && it.season == episode.season && it.episode == episode.episode
        }
    }
}
