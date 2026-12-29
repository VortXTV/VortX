package com.vortx.android.player.warm

import com.vortx.android.model.PlaybackContext
import okhttp3.HttpUrl

/** Query coordinates can contradict an independently selected file. They never prove its identity. */
internal sealed interface EpisodeLinkQuery {
    data object Absent : EpisodeLinkQuery
    data object Invalid : EpisodeLinkQuery
    data class Numbered(val season: Int, val episode: Int) : EpisodeLinkQuery

    fun agreesWith(season: Int?, episode: Int?): Boolean = when (this) {
        Absent -> true
        Invalid -> false
        is Numbered -> this.season == season && this.episode == episode
    }

    fun agreesWith(context: PlaybackContext?): Boolean {
        val episode = context?.takeIf { it.isSeriesEpisode && it.hasExplicitSeason && it.hasExplicitEpisode }
        return agreesWith(episode?.season, episode?.episode)
    }

    companion object {
        fun isCoordinate(key: String) = key == "s" || key == "season" || key == "e" || key == "episode"

        // A signed delivery timestamp may coexist with the long form of the episode number.
        fun isEpoch(value: String?) = value != null && value.length >= 10 && value.all { it in '0'..'9' } &&
            (value.toLongOrNull() ?: 0L) >= 1_000_000_000L
    }
}

internal fun HttpUrl.episodeQuery(): EpisodeLinkQuery {
    var season: Int? = null
    var episode: Int? = null
    var seenE = false
    for (i in 0 until querySize) {
        val key = queryParameterName(i).lowercase()
        if (!EpisodeLinkQuery.isCoordinate(key)) continue
        val value = queryParameterValue(i) ?: return EpisodeLinkQuery.Invalid
        if (key == "e") {
            if (seenE) return EpisodeLinkQuery.Invalid
            seenE = true
            if (EpisodeLinkQuery.isEpoch(value)) continue
        }
        if (value.length !in 1..9 || !value.all { it in '0'..'9' }) return EpisodeLinkQuery.Invalid
        val number = value.toInt()
        if (key == "s" || key == "season") {
            if (season != null) return EpisodeLinkQuery.Invalid
            season = number
        } else {
            if (episode != null || number == 0) return EpisodeLinkQuery.Invalid
            episode = number
        }
    }
    if (season == null && episode == null) return EpisodeLinkQuery.Absent
    if (season == null || episode == null) return EpisodeLinkQuery.Invalid
    return EpisodeLinkQuery.Numbered(season, episode)
}
