package com.vortx.android.notifications

import com.vortx.android.deeplink.VortXDeepLinks
import com.vortx.android.home.ReleaseEvent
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

    /** Consent and station choices use opaque, device-only keys. A fresh opt-in never
     * re-admits measurements from before a previous opt-out. */
    fun indicatorConsent(owner: EpisodeNotificationOwner) = read("quality/${owner.key}")?.takeIf(hash::matches)

    fun indicators(owner: EpisodeNotificationOwner, before: String?, enable: Boolean) = synchronized(lock) {
        indicatorConsent(owner) == before &&
            write("quality/${owner.key}", if (enable) digest(UUID.randomUUID().toString()) else "off")
    }

    fun station(owner: EpisodeNotificationOwner, event: ReleaseEvent) =
        read("station/${owner.key}/${event.titleKey}")?.takeIf(hash::matches)

    fun rememberStation(owner: EpisodeNotificationOwner, event: ReleaseEvent, before: String?, station: String?) =
        synchronized(lock) {
            event.programmeKey != null && (station == null || hash.matches(station)) && station(owner, event) == before &&
                write("station/${owner.key}/${event.titleKey}", station ?: "off")
        }

    fun calendarQueue(owner: EpisodeNotificationOwner) =
        currentQueue()?.takeIf { it.startsWith("$QUEUE_VERSION${owner.key}/") && settings(owner) != null }

    private fun calendarKey(owner: EpisodeNotificationOwner, event: ReleaseEvent) =
        "calendar/${owner.key}/${event.titleKey}"

    fun calendarReminder(owner: EpisodeNotificationOwner, queue: String, event: ReleaseEvent) =
        event.programmeKey != null && queue == calendarQueue(owner) &&
            read(calendarKey(owner, event)) == digest("$queue/${event.reminderKey}")

    fun setCalendarReminder(owner: EpisodeNotificationOwner, queue: String, event: ReleaseEvent, enable: Boolean): Boolean =
        synchronized(lock) {
            if (queue != calendarQueue(owner) || event.programmeKey == null ||
                (event.item.type == MediaType.SERIES && settings(owner)?.enabled(event.item.id) != true)) return false
            val key = calendarKey(owner, event)
            if (!enable && !calendarReminder(owner, queue, event)) return false
            write(key, if (enable) digest("$queue/${event.reminderKey}") else "off")
        }

    /** Foreground only. An all-day entry has no invented midnight air time. Share the
     * local-day allowance with episode delivery and never post or schedule work here. */
    fun reserveCalendar(
        owner: EpisodeNotificationOwner, queue: String, release: ReleaseEvent, now: Long, zone: ZoneId,
    ): Boolean = synchronized(lock) {
        if (!calendarReminder(owner, queue, release)) return false
        val prefs = settings(owner) ?: return false
        val local = Instant.ofEpochMilli(now).atZone(zone)
        val air = release.date.instant
        if (release.date.day(zone) != local.toLocalDate() || (air != null &&
                (air > local.toInstant() || air.toEpochMilli() <= prefs.changedAt))) return false
        val series = release.item.type == MediaType.SERIES
        if (series && !prefs.enabled(release.item.id)) return false
        // An all-day announcement waits for the first permitted local hour. A timed
        // episode, including a quiet one, consumes exactly the same decision as its worker.
        if (air == null && prefs.silent(local.hour)) return false
        val event = if (series && air != null) digest(owner.eventKey(release.item.id, air.toEpochMilli()))
            else digest("date/${owner.key}/${release.reminderKey}")
        val settled = if (series) episodeKey(owner, release.item.id, release.season ?: return false,
            release.episode ?: return false) else "release/$event"
        debit(owner, prefs, settled, event, air?.atZone(zone)?.hour, now, zone, calendarKey(owner, release))
    }

    private fun episodeKey(owner: EpisodeNotificationOwner, id: String, season: Int, number: Int) =
        "episode/" + digest("${owner.key}/$id/$season/$number")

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
        debit(owner, prefs, episodeKey(owner, id, alert.season, alert.episode), digest(owner.eventKey(id, air)),
            release.hour, now, zone)
    }

    private fun debit(
        owner: EpisodeNotificationOwner, prefs: EpisodeReminderSettings, settled: String, event: String,
        hour: Int?, now: Long, zone: ZoneId, calendar: String? = null,
    ): Boolean {
        if (read(settled) != null) return false
        // Re-evaluate delivery instants in the current zone, including both sides of a DST change.
        val local = Instant.ofEpochMilli(now).atZone(zone)
        val key = "delivered/${owner.key}"
        val recent = mutableListOf<String>()
        var count = 0
        for ((timestamp, tag) in history(owner) ?: return false) {
            if (event == tag) return false
            if (timestamp < now - 2 * EPISODE_DAY_MILLIS) continue
            if (Instant.ofEpochMilli(timestamp).atZone(zone).toLocalDate() == local.toLocalDate()) count++
            recent += "$timestamp/$tag"
        }
        if (hour != null && prefs.silent(hour) || prefs.silent(local.hour) || (prefs.limit != 0 && count >= prefs.limit)) {
            // A schedule correction must not revive a skipped episode or debit the delivery allowance.
            write(settled, "1")
            return false
        }
        recent += "$now/$event"
        return persist(buildMap {
            put(key, recent.joinToString(","))
            put(settled, "1")
            if (calendar != null) put(calendar, "off")
        })
    }

    companion object {
        const val PREFERENCES_FILE = "vortx_episode_reminders"
        private const val QUEUE = "queue"
        private const val RETIRED = "retired"
        private val lock = Any()
    }
}
