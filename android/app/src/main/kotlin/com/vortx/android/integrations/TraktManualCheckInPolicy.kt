package com.vortx.android.integrations

import com.vortx.android.engine.OHJson
import com.vortx.android.model.MediaType
import java.time.Instant
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Episode

/** Pure identity and async-ownership rules for the user-initiated detail check-in. */
internal object TraktManualCheckInPolicy {
    private var inFlightOwner: Owner? = null
    sealed interface Target {
        data class Movie(val id: String) : Target
        data class EpisodeTarget(val id: String, val season: Int, val episode: Int) : Target
    }

    data class Owner(
        val accountEpoch: Long,
        val profileId: String,
        val titleId: String,
        val target: Target,
    )

    enum class RequestState { IDLE, IN_FLIGHT, SUCCESS, CONFLICT, FAILURE }

    fun target(detail: MetaDetail, primaryEpisode: Episode?): Target? {
        val id = TraktPersonal.title(detail.type, detail.id)?.canonicalId ?: return null
        if (detail.type == MediaType.MOVIE) return Target.Movie(id)
        if (detail.type != MediaType.SERIES) return null
        val selected = primaryEpisode ?: return null
        // Season zero is valid only when the selected primary episode explicitly carries it (specials).
        if (detail.videos.singleOrNull { it.id == selected.id } != selected ||
            TraktPersonal.episode(detail, selected.id) == null) return null
        return Target.EpisodeTarget(id, selected.season, selected.episode)
    }

    /** A status alone cannot prove which item Trakt accepted. Nullable subject fields must
     * resolve to the exact original title and, for a series, both explicit coordinates. */
    fun confirmed(target: Target, status: Int?, body: String?): Boolean {
        if (body == null || body.length !in 1..32_768) return false
        return try {
            val row = OHJson.Obj(OHJson.literal(body))
            if (status == 409) return Instant.parse(row.text("expires_at")).isAfter(Instant.now())
            require(status == 201 && OHJson.integer(row.raw("id")) > 0)
            Instant.parse(row.text("watched_at"))
            fun absent(key: String) = row[key]?.let { OHJson.utf8(it) == "null" } != false
            val (subject, expected) = when (target) {
                is Target.Movie -> {
                    require(absent("show") && absent("episode"))
                    "movie" to target.id
                }
                is Target.EpisodeTarget -> {
                    require(absent("movie"))
                    val episode = row.obj("episode")
                    require(OHJson.integer(episode.raw("season")) == target.season.toLong() &&
                        OHJson.integer(episode.raw("number")) == target.episode.toLong())
                    "show" to target.id
                }
            }
            val ids = row.obj(subject).obj("ids")
            if (expected.startsWith("tt")) ids.text("imdb") == expected
            else OHJson.integer(ids.raw("tmdb")) == expected.removePrefix("tmdb:").toLong()
        } catch (_: Exception) { false }
    }

    fun canOffer(configured: Boolean, optedIn: Boolean, ownerProfile: Boolean, connected: Boolean,
                 target: Target?): Boolean = configured && optedIn && ownerProfile && connected && target != null

    @Synchronized
    fun begin(state: RequestState, owner: Owner): RequestState? {
        if ((state != RequestState.IDLE && state != RequestState.CONFLICT) || inFlightOwner != null) return null
        inFlightOwner = owner
        return RequestState.IN_FLIGHT
    }

    @Synchronized
    fun finish(owner: Owner) {
        if (inFlightOwner == owner) inFlightOwner = null
    }

    fun completion(current: Owner, requestOwner: Owner, result: RequestState): RequestState? =
        result.takeIf { current == requestOwner && result != RequestState.IN_FLIGHT && result != RequestState.IDLE }
}
