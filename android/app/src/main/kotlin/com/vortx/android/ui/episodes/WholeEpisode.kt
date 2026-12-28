package com.vortx.android.ui.episodes

import com.vortx.android.engine.automaticSuccessor
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import java.security.MessageDigest

internal enum class WholeKind { RECAP, FILLER }

internal data class EpisodeRule(val hide: Boolean = false, val omit: Boolean = false)

// The only accepted identities are series:season:episode and the Kitsu absolute form.
// Keep them distinct even if the listed season and number happen to agree.
internal data class EpisodeKey(val series: String, val season: Int, val number: Int, val absolute: Boolean)

internal data class EpisodeBook(
    val recap: EpisodeRule = EpisodeRule(),
    val filler: EpisodeRule = EpisodeRule(),
    val labels: Map<EpisodeKey, WholeKind> = emptyMap(),
) {
    fun rule(kind: WholeKind?) = when (kind) {
        WholeKind.RECAP -> recap
        WholeKind.FILLER -> filler
        null -> null
    }
}

internal fun episodeDigest(value: String): String =
    MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).toHexString()

private val catalogueId = Regex("""(?:tt[0-9]{1,14}|(?:tmdb|tvdb|kitsu|anidb|anilist|mal):(?:(?:tv|series):)?[1-9][0-9]{0,11})""")

/** A browsing projection only. Never rewrite the list used for history, downloads, manual Play or Finder. */
internal class EpisodeIndex(
    private val series: String,
    val videos: List<Episode>,
    val book: EpisodeBook,
    private val resume: String? = null,
) {
    private val seriesKey = episodeDigest(series)
    val supported = catalogueId.matches(series)
    private val ordered = videos.filter { it.season > 0 }.sortedWith(compareBy({ it.season }, { it.episode }))
    private val positions = ordered.indices.associateBy { ordered[it].id }
    private val ids = videos.groupingBy { it.id }.eachCount()
    private val coordinates = videos.groupingBy { it.season to it.episode }.eachCount()
    val hasLabels = book.labels.keys.any { it.series == seriesKey }
    val hasHidden = book.labels.any { (key, kind) -> key.series == seriesKey && book.rule(kind)?.hide == true }

    fun key(row: Episode): EpisodeKey? {
        if (!supported || row.season <= 0 || row.episode <= 0 || !row.hasExplicitSeason || !row.hasExplicitEpisode ||
            ids[row.id] != 1 || coordinates[row.season to row.episode] != 1 ||
            ordered[positions[row.id] ?: return null] != row || !row.mayAutoAdvance()) return null
        val absolute = series.startsWith("kitsu:") && row.season == 1 && row.id == "$series:${row.episode}"
        if (!absolute && row.id != "$series:${row.season}:${row.episode}") return null
        return EpisodeKey(seriesKey, row.season, row.episode, absolute)
    }

    fun kind(row: Episode) = if (hasLabels) key(row)?.let(book.labels::get) else null
    fun edited(row: Episode, kind: WholeKind?): EpisodeBook? {
        val key = key(row) ?: return null
        return book.copy(labels = if (kind == null) book.labels - key else book.labels + (key to kind))
    }

    fun clearSeries() = book.copy(labels = book.labels.filterKeys { it.series != seriesKey })
    fun hidden(row: Episode) = row.id != resume && book.rule(kind(row))?.hide == true
    fun visible(rows: List<Episode>) = if (hasLabels) rows.filterNot(::hidden) else rows

    /** Use saved identities directly. A newly duplicated row can no longer be edited, but a
     * previous opt-out must still apply, even when the user reveals hidden rows to browse. */
    fun shuffleExclusions(): Set<String> = if (!hasLabels) emptySet() else buildSet {
        for ((key, kind) in book.labels) {
            if (key.series != seriesKey) continue
            val rule = book.rule(kind) ?: continue
            if (rule.hide || rule.omit) {
                add(if (key.absolute) "$series:${key.number}" else "$series:${key.season}:${key.number}")
            }
        }
    }

    /** Each crossed edge must independently pass the ordinary successor policy. Never search past a gap. */
    fun next(from: String): Episode? {
        val first = automaticSuccessor(videos, from) ?: return null
        fun omit(row: Episode) = row.id != resume && book.rule(kind(row))?.omit == true
        if (!omit(first)) return first
        val start = positions[from] ?: return null
        if (key(ordered[start]) == null) return first
        var previous = first
        for (i in start + 2 until ordered.size) {
            val candidate = ordered[i]
            if (key(candidate) == null ||
                automaticSuccessor(listOf(previous, candidate), previous.id) == null) return null
            if (!omit(candidate)) return candidate
            previous = candidate
        }
        return null
    }
}

internal fun MetaDetail.protectedEpisode(): String? =
    libraryItem?.takeIf { it.timeOffsetMs > 0 && it.videoId !in watchedVideoIds }?.videoId

/** Keep the existing resume safe even if normal progress for the playing item replaces it.
 * A new resume elsewhere in the series or a changed inventory needs a fresh advance plan. */
internal class EpisodeVisit(detail: MetaDetail, playing: String?) {
    private data class Progress(val mounted: String?, val outgoing: String?)
    @Volatile private var progress = Progress(playing, null)
    private val series = detail.id
    private val rows = detail.videos
    val resume = detail.protectedEpisode()

    // The mounted player supplies playing. A pending handoff can already be selecting another ID.
    fun accepts(live: MetaDetail, mounting: String? = null): Boolean {
        if (live.id != series || live.videos !== rows || live.hasEpisodeChoices) return false
        val incoming = live.protectedEpisode() ?: return true
        val playing = progress
        return incoming == resume || incoming == playing.mounted || incoming == playing.outgoing || incoming == mounting
    }

    // Keep the previous offset only until the first library update for the new episode.
    // A later resume chosen before this session remains protected across multiple advances.
    fun mounted(playing: String?, live: MetaDetail) {
        val previous = progress
        val outgoing = live.protectedEpisode()?.takeIf {
            it != playing && (it == previous.mounted || it == previous.outgoing)
        }
        progress = Progress(playing, outgoing)
    }
}

/** A single player visit. A delayed resolution cannot inherit another visit's approvals. */
internal class EpisodeAdvance(private val index: EpisodeIndex?, private val current: () -> Boolean) {
    @Volatile private var retired = false
    fun retire() { retired = true }
    private fun live() = !retired && current()

    fun next(rows: List<Episode>, from: String): Episode? =
        if (index != null && rows === index.videos && live()) index.next(from)?.takeIf { live() } else null

    fun accepts(rows: List<Episode>, from: String, target: String, deliberate: Boolean): Boolean {
        if (index == null || rows !== index.videos || !live()) return false
        // Keyboard Next may still deliberately play the adjacent labelled episode.
        return (index.next(from)?.id == target || deliberate && automaticSuccessor(rows, from)?.id == target) && live()
    }
}
