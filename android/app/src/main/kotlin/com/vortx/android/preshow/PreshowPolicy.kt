package com.vortx.android.preshow

import com.vortx.android.advisories.AdvisoryCategory
import com.vortx.android.advisories.AdvisorySnapshot
import com.vortx.android.advisories.AdvisorySubject
import com.vortx.android.advisories.Severity
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.player.PlayerLaunchPolicy
import com.vortx.android.player.warm.NextVideoBuffer
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Store four switches only. A damaged or newer format must leave Watch immediate. */
internal data class PreshowSettings(
    val enabled: Boolean = false,
    val ratings: Boolean = true,
    val facts: Boolean = true,
    val trailer: Boolean = false,
) {
    fun encode() = listOf(enabled, ratings, facts, trailer).joinToString("") { if (it) "1" else "0" }

    companion object {
        fun read(value: String?): PreshowSettings {
            if (value == null || value.length != 4 || value.any { it != '0' && it != '1' }) return PreshowSettings()
            return PreshowSettings(value[0] == '1', value[1] == '1', value[2] == '1', value[3] == '1')
        }
    }
}

internal sealed interface PreshowCard {
    data class Ratings(val certificate: String?, val score: Double?, val warnings: List<Pair<AdvisoryCategory, Severity>>) : PreshowCard
    data class Facts(val year: Int?, val minutes: Int?) : PreshowCard
    data object Trailer : PreshowCard
}

internal class PreshowPlan(val cards: List<PreshowCard>, val trailer: Boolean)

/** Use elapsed time rather than accumulating delayed ticks on a busy TV. */
internal class PreshowTimer(private val plan: PreshowPlan, recommendedMs: Long?) {
    private val interval = (recommendedMs ?: CARD_MS).coerceIn(CARD_MS, 10_000L)
    val durationMs = plan.cards.size * interval
    fun remaining(elapsed: Long) = durationMs - elapsed.coerceIn(0L, durationMs)
    fun card(elapsed: Long) = plan.cards[(elapsed.coerceIn(0L, durationMs - 1) / interval).toInt()]

    companion object { const val CARD_MS = 5_000L }
}

private val certificates = setOf("U", "PG", "12", "12A", "15", "18", "G", "PG-13", "R", "NC-17", "M", "MA15+", "R18+")
private val rating = Regex("""(?:[0-9](?:\.[0-9])?|10(?:\.0)?)""")
private val youtube = Regex("[A-Za-z0-9_-]{11}")
private val minutes = Regex("""([0-9]{1,4}) ?(?:min|m|minutes?)""", RegexOption.IGNORE_CASE)
private val hours = Regex("""([0-9]{1,2}) ?h(?: ?([0-5]?[0-9]) ?(?:m|min))?""", RegexOption.IGNORE_CASE)
private val clock = Regex("""([0-9]{1,2}):([0-5][0-9]):[0-5][0-9]""")

private fun filmMinutes(value: String?): Int? {
    if (value == null || value.length > 24) return null
    val count = minutes.matchEntire(value)?.groupValues?.get(1)?.toInt() ?: run {
        val fields = (hours.matchEntire(value) ?: clock.matchEntire(value))?.groupValues ?: return null
        fields[1].toInt() * 60 + (fields[2].toIntOrNull() ?: 0)
    }
    return count.takeIf { it in 1..1_440 }
}

/** Keep only the original film identity and a known certificate for this foreground visit. */
internal fun MetaItem.preshowPreview(): MetaItem? {
    if (type != MediaType.MOVIE || id.isBlank() || preferredEpisode != null || serverTitleOnly || inferredEditorialType ||
        continueWatchingPermit != null || continueWatchingAdmission != null || continueWatchingActivityAtMillis != null ||
        (progress ?: 0f) != 0f || (resumeSeconds ?: 0.0) != 0.0) return null
    return MetaItem(id, type, "", certificationLabel = certificationLabel?.takeIf { it in certificates })
}

internal fun preshowPlayer(player: PlayerEngineRouter.Override, bundled: Boolean) =
    player == PlayerLaunchPolicy.defaultPreference(bundled)

internal fun PreshowSettings.plan(
    route: MetaItem, detail: MetaDetail, advisory: AdvisorySnapshot? = null,
): PreshowPlan? {
    if (!enabled || detail.id != route.id || detail.type != MediaType.MOVIE || detail.hasEpisodeChoices ||
        detail.videos.size > 1 || detail.videos.any { it.id.isBlank() || it.hasExplicitSeason || it.hasExplicitEpisode } ||
        (detail.libraryItem?.timeOffsetMs ?: 0L) != 0L) return null
    val preview = route.preshowPreview() ?: return null
    val offer = trailer && detail.hasManualTrailer && (detail.trailerYouTubeId?.let(youtube::matches) != false)
    val cards = buildList {
        if (ratings) {
            val certificate = preview.certificationLabel
            val score = detail.imdbRating?.takeIf { it.length <= 4 && rating.matches(it) }?.toDouble()?.takeIf { it > 0 }
            val warnings = advisory?.let { detail.visibleWarnings(it) }.orEmpty()
            if (certificate != null || score != null || warnings.isNotEmpty()) add(PreshowCard.Ratings(certificate, score, warnings))
        }
        if (facts) {
            val year = detail.releaseInfo?.takeIf { it.length == 4 }?.toIntOrNull()?.takeIf { it in 1888..2100 }
            val runtime = filmMinutes(detail.runtime)
            if (year != null || runtime != null) add(PreshowCard.Facts(year, runtime))
        }
        if (isEmpty() && offer) add(PreshowCard.Trailer)
    }
    return if (cards.isEmpty()) null else PreshowPlan(cards, offer)
}

private fun MetaDetail.visibleWarnings(snapshot: AdvisorySnapshot): List<Pair<AdvisoryCategory, Severity>> {
    if (!snapshot.settings.atStart) return emptyList()
    val subject = AdvisorySubject.title(type.id, id) ?: return emptyList()
    val personal = snapshot.guides[subject] ?: return emptyList()
    val values = contentAdvisories?.get(subject) ?: return emptyList()
    return snapshot.settings.copy(spoilers = false).present(values, personal)
        .filterNot { it.personal || it.hidden }
        .mapNotNull { row -> row.severity?.let { row.category to it } }
        .sortedByDescending { it.second.ordinal }.take(2)
}

/** A delayed tap may never become consent for a different release, add-on, or new resolver attempt. */
internal class PreshowTarget private constructor(val source: StreamSource, private val request: Long, private val attempt: Long) {
    private val expires = source.url?.toHttpUrlOrNull()?.let { NextVideoBuffer.expiresAt(it) }

    fun matches(best: StreamSource?, generation: Long?, revision: Long, now: Long = System.currentTimeMillis()) =
        generation == request && revision == attempt && best === source && (expires == null || now < expires)

    companion object {
        fun capture(source: StreamSource?, request: Long?, attempt: Long): PreshowTarget? {
            // The position of an external player or server edition is known only after resolution.
            if (request == null || source == null || source.isMediaServer || !source.isFeatureCandidate ||
                source.externalUrl != null) return null
            return PreshowTarget(source, request, attempt)
        }
    }
}

/** Main-thread only. Consume before callbacks, including reentrant Back, Skip and timeout. */
internal class PreshowVisit(
    val plan: PreshowPlan,
    val current: () -> Boolean,
    private val play: () -> Unit,
    private val preview: suspend () -> Playable?,
) {
    private var pending = true
    private var requested = false
    private var stop: (() -> Unit)? = null
    var previewing = false
        private set

    fun startPreview(): Boolean {
        if (!pending || !plan.trailer || previewing || !current()) return false
        previewing = true
        return true
    }

    fun bindPreview(release: () -> Unit): Boolean {
        if (!pending || !previewing || stop != null || !current()) return false
        stop = release
        return true
    }

    suspend fun resolvePreview(): Playable? {
        if (!pending || !previewing || requested || !current()) return null
        requested = true
        val clip = preview() ?: return null
        return clip.takeIf { pending && current() && it.isTrailer && !it.isLive && !it.isTorrent &&
            it.privateSession == null && it.playbackLease == null && it.mediaRef == null }
    }

    fun cancel() {
        pending = false
        val release = stop
        stop = null
        release?.invoke()
    }

    fun finish(fromPreview: Boolean = previewing) {
        if (!pending || fromPreview != previewing) return
        cancel()
        if (current()) play()
    }

    companion object { const val PREVIEW_MS = 15_000L }
}
