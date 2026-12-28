package com.vortx.android.notifications

import com.vortx.android.deeplink.VortXDeepLinks
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.UserProfile
import java.security.MessageDigest
import java.time.Instant
import java.time.OffsetDateTime
import java.time.ZoneId
import java.util.UUID

/** Keep display copy out of persisted work. Delivery uses the currently admitted save. */
internal data class UpcomingEpisodeAlert(
    val seriesId: String,
    val airEpochMillis: Long,
    val season: Int,
    val episode: Int,
) {
    val validEpisode get() = season in 0..VortXDeepLinks.MAX_SEASON && episode in 1..VortXDeepLinks.MAX_EPISODE
}

/** Calendar dates can be useful without a clock. Scheduling requires an explicit UTC offset. */
internal fun episodeRelease(raw: String?): Instant? {
    val value = raw?.trim()?.takeIf { it.length in 1..48 } ?: return null
    return runCatching { OffsetDateTime.parse(value).toInstant() }.getOrNull()
}

private const val QUEUE_VERSION = "v4/"

/** Older work has no evidence that its metadata and episode identity were checked. */
internal fun matchesEpisodeQueue(current: String, queued: String?) = queued == current && current.startsWith(QUEUE_VERSION)

internal fun episodeTitleAllowed(profiles: List<UserProfile>) =
    profiles.singleOrNull()?.let { it.isOwner && !it.hasPin && !it.isKids } == true

/** The Library screen can include recent history. Call only with the current profile's live saves. */
internal fun List<MetaItem>.episodeReminderSeries(): List<MetaItem> = filter {
    it.type == MediaType.SERIES && supportedSeries(it.id)
}.distinctBy { it.id }

private val seriesId = Regex("(?:tt|tmdb:)[a-zA-Z0-9_-]+")
private fun supportedSeries(id: String) = id.length <= 256 && seriesId.matches(id)

private fun digest(value: String) =
    MessageDigest.getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8)).toHexString()

private val hash = Regex("[a-f0-9]{64}")

/** Quiet times are whole local hours, inclusive at the start and exclusive at the end. */
internal data class EpisodeReminderSettings(
    val limit: Int = 0,
    val quiet: Boolean = false,
    val start: Int = 22,
    val end: Int = 8,
    val muted: Set<String> = emptySet(),
    val changedAt: Long = 0,
) {
    val valid: Boolean get() = changedAt >= 0 && limit in limits && start in 0..23 && end in 0..23 && start != end &&
        muted.all { hash.matches(it) }

    fun enabled(id: String) = supportedSeries(id) && (muted.isEmpty() || digest(id) !in muted)
    fun forSweep(saved: List<MetaItem>) = saved.asSequence().filter { enabled(it.id) }
        .take(NewEpisodeNotifications.MAX_SERIES).toList()
    fun withSeries(id: String, enabled: Boolean) =
        copy(muted = if (enabled) muted - digest(id) else muted + digest(id))

    fun silent(hour: Int) = quiet && if (start < end) hour in start until end else hour >= start || hour < end

    fun encode() = "1|$limit|$quiet|$start|$end|$changedAt|${muted.sorted().joinToString(",")}"

    companion object {
        val limits = listOf(0, 1, 3, 5)

        fun decode(raw: String?): EpisodeReminderSettings? {
            if (raw == null) return EpisodeReminderSettings()
            val parts = raw.split('|', limit = 7)
            if (parts.size != 7 || parts[0] != "1") return null
            return EpisodeReminderSettings(
                parts[1].toIntOrNull() ?: return null,
                parts[2].toBooleanStrictOrNull() ?: return null,
                parts[3].toIntOrNull() ?: return null,
                parts[4].toIntOrNull() ?: return null,
                if (parts[6].isEmpty()) emptySet() else parts[6].split(',').toSet(),
                parts[5].toLongOrNull() ?: return null,
            ).takeIf { it.valid }
        }
    }
}

/** Small device-only records. Only opaque keys and timestamps survive the app session. */
internal class EpisodeReminderStore(
    private val read: (String) -> String?,
    private val clock: () -> Long = System::currentTimeMillis,
    private val persist: (Map<String, String>) -> Boolean,
) {
    private fun write(key: String, value: String) = persist(mapOf(key to value))
    private val EpisodeNotificationOwner.key get() = digest("$scopeDigest/$profileId")
    private fun history(owner: EpisodeNotificationOwner): List<Pair<Long, String>>? {
        val raw = read("delivered/${owner.key}") ?: return emptyList()
        if (raw == "empty") return emptyList()
        return raw.split(',').map { record ->
            val timestamp = record.substringBefore('/').toLongOrNull() ?: return null
            val tag = record.substringAfter('/', "")
            if (timestamp <= 0 || !hash.matches(tag)) return null
            timestamp to tag
        }
    }

    fun settings(owner: EpisodeNotificationOwner) =
        EpisodeReminderSettings.decode(read("preferences/${owner.key}"))?.takeIf { history(owner) != null }

    fun save(
        owner: EpisodeNotificationOwner, expected: EpisodeReminderSettings?, next: EpisodeReminderSettings,
        changedAt: Long = clock(),
    ): Boolean = synchronized(lock) {
        if (!next.valid || changedAt < 0 || settings(owner) != expected) return false
        if (expected == next) return true
        if (!write("preferences/${owner.key}", next.copy(changedAt = changedAt).encode())) return false
        // An explicit repair must preserve any valid daily allowance already consumed.
        history(owner) != null || write("delivered/${owner.key}", "empty")
    }

    /** Keep retries across process death. Never admit old work after switching away and back. */
    fun activate(owner: EpisodeNotificationOwner): String? = synchronized(lock) {
        val old = read(QUEUE)
        val prefix = "$QUEUE_VERSION${owner.key}/"
        if (old != null && old.startsWith(prefix) && old.length > prefix.length) return old
        val token = prefix + UUID.randomUUID().toString()
        token.takeIf { write(QUEUE, it) }
    }

    fun currentQueue(): String? = read(QUEUE)
    fun retire() = synchronized(lock) { read(QUEUE) == RETIRED || write(QUEUE, RETIRED) }

    /** Reserve immediately before posting, after runtime permission and current-owner admission.
     * A missed alert is skipped. Moving out of quiet hours or raising a cap never drains a backlog. */
    fun reserve(
        owner: EpisodeNotificationOwner, queue: String, alert: UpcomingEpisodeAlert, now: Long, zone: ZoneId,
    ): Boolean = synchronized(lock) {
        if (!alert.validEpisode) return false
        val id = alert.seriesId
        val air = alert.airEpochMillis
        if (queue != read(QUEUE) || !queue.startsWith("$QUEUE_VERSION${owner.key}/")) return false
        val prefs = EpisodeReminderSettings.decode(read("preferences/${owner.key}")) ?: return false
        if (!prefs.enabled(id) || air <= prefs.changedAt || air > now || now - air >= EPISODE_DAY_MILLIS) return false
        val local = Instant.ofEpochMilli(now).atZone(zone)
        val release = Instant.ofEpochMilli(air).atZone(zone)
        if (release.toLocalDate() != local.toLocalDate()) return false

        // A corrected air time changes the WorkManager event, but it is still the same episode.
        val episodeKey = "episode/" + digest("${owner.key}/$id/${alert.season}/${alert.episode}")
        if (read(episodeKey) != null) return false

        // Re-evaluate delivery instants in the current zone, including both sides of a DST change.
        val event = digest(owner.eventKey(id, air))
        val key = "delivered/${owner.key}"
        val recent = mutableListOf<String>()
        var count = 0
        for ((timestamp, tag) in history(owner) ?: return false) {
            if (event == tag) return false
            if (timestamp < now - 2 * EPISODE_DAY_MILLIS) continue
            if (Instant.ofEpochMilli(timestamp).atZone(zone).toLocalDate() == local.toLocalDate()) count++
            recent += "$timestamp/$tag"
        }
        if (prefs.silent(release.hour) || prefs.silent(local.hour) || (prefs.limit != 0 && count >= prefs.limit)) {
            // A schedule correction must not revive a skipped episode or debit the delivery allowance.
            write(episodeKey, "1")
            return false
        }
        recent += "$now/$event"
        persist(mapOf(key to recent.joinToString(","), episodeKey to "1"))
    }

    companion object {
        const val PREFERENCES_FILE = "vortx_episode_reminders"
        private const val QUEUE = "queue"
        private const val RETIRED = "retired"
        private val lock = Any()
    }
}
