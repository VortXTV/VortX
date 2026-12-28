package com.vortx.android.iptv

import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.home.releaseAllowed
import com.vortx.android.model.Catalog
import java.net.URLEncoder
import java.security.MessageDigest
import java.time.OffsetDateTime
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import org.json.JSONArray
import org.json.JSONObject

/**
 * The TV guide (Apple `LiveGuide.swift`): channels down the side, a few hours of programmes across, built from
 * the schedule each live channel's add-on publishes in its meta (`videos`, one per programme, `released` = start;
 * the VortX IPTV converter fills it from the playlist's XMLTV). Schedules load lazily for the rows on screen.
 */
data class LiveGuideChannel(
    val id: String, val type: String, val name: String, val logo: String?, val addonBase: String,
    internal val legacyAllowed: Boolean = true,
    val providerNumbers: Set<Int> = emptySet(),
    // False vetoes a broad station match, but direct programme matches remain searchable.
    internal val eventChannel: Boolean? = null,
    internal val scheduleDisabled: Boolean = false,
    // A local label never changes the provider's event classification or station identity.
    internal val providerName: String? = null,
    // The same station may appear in several groups, but repeats inside a single group cannot be linked.
    internal val guideIdentityDisputed: Boolean = false,
) {
    override fun toString(): String = "LiveGuideChannel"

    // The manifest can include an account credential. Never put it, or an add-on's video ID, in a reminder.
    val stationKey: String by lazy { guideDigest("${addonBase.length}:$addonBase${type.length}:$type$id") }
}

internal fun guideDigest(value: String): String =
    MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).toHexString()

data class LiveGuideOccurrence internal constructor(val station: String, val event: String)

data class LiveGuideProgramme(
    val id: String, val title: String, val startMs: Long, val endMs: Long, val overview: String?,
    val occurrence: LiveGuideOccurrence? = null,
    val stationKey: String? = occurrence?.station,
    val displayOnly: Boolean = false,
    // Null means no provider signal. False vetoes a station-wide match, e.g. for a news slot.
    internal val eventCategory: Boolean? = null,
    // The last hour is a layout fallback. Never advertise its end as a provider-supplied time.
    internal val knownEnd: Boolean = true,
    internal val ambiguousSlot: Boolean = false,
    internal val guideTeams: List<String>? = null,
    internal val guideLeague: String? = null,
    internal val recordingSeries: String? = null,
    internal val recordingEpisode: String? = null,
    internal val recordingRerun: Boolean = false,
    internal val recordingDenied: Boolean = false,
    // Proof covers the complete provider record, including fields the display does not render.
    internal val repeatProof: String? = null,
    internal val releaseKey: String? = null,
) {
    fun isOn(nowMs: Long): Boolean = nowMs in startMs until endMs
}

/** One direct channel source and its approved schedule. Never persisted or included in diagnostics. */
class LiveProgrammeAccess internal constructor(
    internal val channel: String,
    private val url: String,
    private val headers: Map<String, String>,
    private val schedule: List<LiveGuideProgramme>,
    private val policy: ArchiveReplayPolicy,
    private val recordable: Boolean = false,
) {
    internal fun current(id: String?, location: String, requestHeaders: Map<String, String>) =
        id == channel && location == url && requestHeaders == headers && policy.current()

    internal fun recordingSchedule(station: LiveGuideChannel, location: String, now: Long): List<LiveGuideProgramme>? {
        if (!recordable || station.scheduleDisabled || !current(station.id, location, emptyMap())) return null
        val show = showing(now) ?: return null
        return schedule.takeIf { show.mayRecord(station.stationKey) }
    }

    private val scheduleStation = schedule.firstOrNull()?.stationKey?.takeIf { key -> schedule.all { it.stationKey == key } }

    internal fun hudBound(station: LiveGuideChannel, playable: com.vortx.android.model.Playable) =
        current(station.id, playable.url, playable.headers) && (schedule.isEmpty() || scheduleStation == station.stationKey)

    /** Inspect only the already attributed schedule of this mounted input. An estimated final
     * hour establishes a following title, never that it is still airing. */
    internal fun hudPreview(station: LiveGuideChannel, playable: com.vortx.android.model.Playable, now: Long):
        Pair<LiveGuideProgramme?, LiveGuideProgramme?>? {
        if (station.scheduleDisabled || schedule.isEmpty() || !hudBound(station, playable)) return null
        val (on, next) = LiveGuidePolicy.preview(station, schedule, now)
        fun known(show: LiveGuideProgramme?) = show?.takeUnless {
            it.ambiguousSlot || it.displayOnly || it.title.isBlank() || it.title == "Programme" || it.startMs <= 0L
        }
        return known(on)?.takeIf { it.knownEnd } to known(next)
    }

    private fun showing(now: Long) = LiveGuidePolicy.restartProgramme(schedule, now)

    internal inner class Window(
        val mount: ArchiveReplayPolicy.Mount,
        val first: Long,
        val edge: Long,
        val now: Long,
        val livePosition: Long,
        val show: LiveGuideProgramme?,
    ) {
        private val access = this@LiveProgrammeAccess

        fun approve(): Boolean = show != null && access.approve(show, mount, first, edge, now)

        /** A rolling window changes the media offset even when the programme is unchanged. */
        fun target(offered: Window, returnLive: Boolean): Long? {
            if (offered.mount !== mount || offered.access !== access || !policy.current() ||
                now - offered.now !in 0L..30_000L || edge < offered.edge || first < offered.first) return null
            if (returnLive) return livePosition
            return show?.takeIf { it === offered.show }?.let { it.startMs - first }
        }
    }

    internal fun window(mount: ArchiveReplayPolicy.Mount, first: Long, edge: Long, now: Long,
                        duration: Long, livePosition: Long): Window? {
        // The playlist timestamps and duration independently truncate microseconds to milliseconds.
        if (first <= 0L || edge <= first || now < edge || now - edge > 30_000L ||
            duration !in (edge - first - 1)..(edge - first) || livePosition !in 0L until duration ||
            duration - livePosition > 30_000L) return null
        val show = showing(now)?.takeIf { it.startMs >= first && it.startMs < edge / 1000L * 1000L }
        return Window(mount, first, edge, now, livePosition, show)
    }

    private fun approve(show: LiveGuideProgramme, mount: ArchiveReplayPolicy.Mount, first: Long, edge: Long, now: Long): Boolean =
        showing(now) === show && policy.Selection(show.startMs, show.endMs)
            .approveStartOver(mount, first, edge, now, clearOriginal = true)
}

data class LiveGuideWindow(val startMs: Long, val endMs: Long) {
    operator fun contains(timeMs: Long): Boolean = timeMs in startMs until endMs
}

/** One programme on the time axis: offset and width (dp) from the window's start. */
data class LiveGuideCell(val programme: LiveGuideProgramme, val x: Float, val width: Float)

sealed interface LiveGuideSegment {
    data class Gap(val width: Float) : LiveGuideSegment
    data class Cell(val cell: LiveGuideCell, val alternatives: Int = 0) : LiveGuideSegment
}

object LiveGuidePolicy {
    const val DEFAULT_LENGTH_MS = 3_600_000L
    const val MIN_CELL_WIDTH = 24f
    private const val HALF_HOUR_MS = 1_800_000L

    /** Legacy providers can publish a schedule without a hint. Only an explicit opt-out is conclusive. */
    internal fun scheduleDisabled(meta: JSONObject) = meta.opt("hasScheduledVideos") == false ||
        meta.optJSONObject("behaviorHints")?.opt("hasScheduledVideos") == false

    /** Programmes from a channel's `videos`, in start order; each ends where the next begins, the last runs an hour. */
    fun programmes(
        videos: JSONArray?, station: LiveGuideChannel? = null, attributed: Boolean = true,
    ): List<LiveGuideProgramme> {
        if (videos == null) return emptyList()
        fun providerId(video: JSONObject) = (video.opt("id") as? String)?.takeIf {
            it.isNotBlank() && it == it.trim() && it != station?.id && !it.equals("null", ignoreCase = true)
        }
        // Count before discarding malformed times. Even an undated repeat makes the ID ambiguous.
        val ids = HashSet<String>()
        val repeated = HashSet<String>()
        val dated = (0 until videos.length()).mapNotNull { index ->
            val video = videos.optJSONObject(index) ?: return@mapNotNull null
            providerId(video)?.let { if (!ids.add(it)) repeated.add(it) }
            val start = parseTime(video.optString("released")) ?: return@mapNotNull null
            video to start
        }.sortedBy { it.second }
        // The grid uses exact times but saved reminders use rounded seconds, even without event IDs.
        val slots = dated.groupingBy { LiveReminderPolicy.seconds(it.second) }.eachCount()
        val ends = dated.map { it.second }.distinct().zipWithNext().toMap()
        // A sub-millisecond clock must not acquire an exact Calendar boundary through truncation.
        val exact = if (attributed && station != null) dated.filter { (row, _) ->
            exactProgrammeTime(row.opt("released") as? String)
        }.mapTo(hashSetOf()) { it.second } else emptySet()
        return dated.mapIndexed { index, (video, start) ->
            val title = (video.opt("title") as? String).orEmpty().ifBlank { (video.opt("name") as? String).orEmpty() }.trim()
            val event = providerId(video)
            val ambiguous = slots[LiveReminderPolicy.seconds(start)] != 1
            val occurrence = if (attributed && station != null && event != null && event !in repeated && !ambiguous)
                LiveGuideOccurrence(station.stationKey, guideDigest("${station.stationKey}:$event")) else null
            LiveGuideProgramme(
                id = video.optString("id").ifEmpty { "p$index" },
                title = title.ifEmpty { "Programme" },
                startMs = start,
                endMs = ends[start] ?: (start + DEFAULT_LENGTH_MS),
                overview = (video.opt("overview") as? String)?.trim()?.takeIf { it.isNotEmpty() },
                knownEnd = start in ends, ambiguousSlot = ambiguous,
                repeatProof = if (ambiguous && event != null && event in repeated && attributed && station != null)
                    guideDigest(video.toString()) else null,
                guideTeams = guideTeamLabels(video), guideLeague = guideLeagueLabel(video),
                releaseKey = if (occurrence != null && start in exact && ends[start] in exact)
                    video.releaseProgrammeKey() else null,
                recordingSeries = LiveRecordRights.identity(video, "seriesId"),
                recordingEpisode = LiveRecordRights.identity(video, "episodeId"),
                recordingRerun = LiveRecordRights.rerun(video), recordingDenied = !LiveRecordRights.permits(video),
                eventCategory = if (title.isEmpty()) false else GuideBrowse.programmeCategory(video),
                occurrence = occurrence, stationKey = station?.stationKey, displayOnly = !attributed,
            )
        }
    }

    private val exactBoundary = Regex("""\d{4}-\d\d-\d\dT(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.0+)?(?:Z|[+-]\d\d:\d\d)""")
    // Do not let Instant.toEpochMilli truncate an unsupported fractional clock into an exact boundary.
    fun exactProgrammeTime(raw: String?) = raw != null && exactBoundary.matches(raw) && parseTime(raw) != null

    /** Neither an estimated final hour nor a second provider's boundary identifies an airing. */
    fun restartProgramme(rows: List<LiveGuideProgramme>, now: Long): LiveGuideProgramme? {
        val show = rows.singleOrNull { it.isOn(now) } ?: return null
        val station = show.occurrence?.station ?: return null
        if (show.displayOnly || show.ambiguousSlot || show.startMs <= 0L || show.startMs % 1000L != 0L || show.endMs % 1000L != 0L ||
            rows.singleOrNull { it.startMs == show.endMs }?.takeUnless { it.displayOnly || it.ambiguousSlot }?.stationKey != station) return null
        return show
    }

    /** Look only at the visible station's loaded schedule, even when browsing another time window. */
    fun preview(channel: LiveGuideChannel, programmes: List<LiveGuideProgramme>, now: Long):
        Pair<LiveGuideProgramme?, LiveGuideProgramme?> {
        val slots = programmes.filter { it.stationKey == channel.stationKey && it.startMs < it.endMs }
        val nextStart = slots.filter { it.startMs > now }.minOfOrNull { it.startMs }
        return slots.singleOrNull { it.isOn(now) } to slots.singleOrNull { it.startMs == nextStart }
    }

    /** The window the guide opens on: from the current half hour, [hours] long. */
    fun window(nowMs: Long, hours: Int): LiveGuideWindow {
        val start = nowMs / HALF_HOUR_MS * HALF_HOUR_MS
        return LiveGuideWindow(start, start + hours.toLong() * 2 * HALF_HOUR_MS)
    }

    fun shifted(window: LiveGuideWindow, halfHours: Int): LiveGuideWindow =
        LiveGuideWindow(window.startMs + halfHours * HALF_HOUR_MS, window.endMs + halfHours * HALF_HOUR_MS)

    /** The programmes overlapping [window], clipped to it and laid out at [dpPerMinute]. */
    fun cells(programmes: List<LiveGuideProgramme>, window: LiveGuideWindow, dpPerMinute: Float): List<LiveGuideCell> =
        displayListings(programmes).mapNotNull { programme ->
            val start = maxOf(programme.startMs, window.startMs)
            val end = minOf(programme.endMs, window.endMs)
            if (end <= start) return@mapNotNull null
            val x = (start - window.startMs) / 60_000f * dpPerMinute
            val width = (end - start) / 60_000f * dpPerMinute
            if (width < MIN_CELL_WIDTH) null else LiveGuideCell(programme, x, width)
        }

    // Never deduplicate the loader, identity checks, reminders or replay schedule.
    internal fun displayListings(rows: List<LiveGuideProgramme>): List<LiveGuideProgramme> {
        if (rows.none { it.repeatProof != null }) return rows
        val seen = hashSetOf<LiveGuideProgramme>()
        return rows.filter { it.repeatProof == null || seen.add(it) }
    }

    /** Overlapping airings share screen space, but remain separately inspectable in details. */
    internal fun otherListings(rows: List<LiveGuideProgramme>, selected: LiveGuideProgramme): List<LiveGuideProgramme> {
        val visible = displayListings(rows)
        val current = visible.indexOfFirst { it === selected }.takeIf { it >= 0 } ?: visible.indexOf(selected)
        return visible.filterIndexed { i, other ->
            i != current && other.stationKey == selected.stationKey &&
                other.startMs < selected.endMs && other.endMs > selected.startMs
        }
    }

    /** A row left to right: empty time as spacers, programmes as cells, so focus sees real layout positions. */
    fun segments(cells: List<LiveGuideCell>): List<LiveGuideSegment> {
        val result = mutableListOf<LiveGuideSegment>()
        var cursor = 0f
        for (cell in cells.sortedBy { it.x }) {
            if (cell.x + cell.width <= cursor) {
                val shared = result.lastOrNull() as? LiveGuideSegment.Cell
                if (shared != null) result[result.lastIndex] = shared.copy(alternatives = shared.alternatives + 1)
                continue
            }
            val start = maxOf(cell.x, cursor)
            if (start - cursor > 0.5f) result += LiveGuideSegment.Gap(start - cursor)
            result += LiveGuideSegment.Cell(cell.copy(x = start, width = cell.x + cell.width - start))
            cursor = cell.x + cell.width
        }
        return result
    }

    /** Half-hour marks inside [window], for the time ruler. */
    fun marks(window: LiveGuideWindow): List<Long> =
        generateSequence(window.startMs) { it + HALF_HOUR_MS }.takeWhile { it < window.endMs }.toList()

    /** `<add-on>/meta/<type>/<id>.json` beside the manifest, or null when the add-on address is not a manifest URL. */
    fun metaUrl(channel: LiveGuideChannel): String? {
        if (channel.scheduleDisabled || !channel.addonBase.endsWith("/manifest.json") || '?' in channel.addonBase || '#' in channel.addonBase) return null
        val base = channel.addonBase.removeSuffix("manifest.json")
        return "${base}meta/${pathSegment(channel.type)}/${pathSegment(channel.id)}.json"
    }

    /** Neither provider nor catalogue IDs may be guessed when a configured value contains a separator. */
    internal fun listingBase(catalog: Catalog): String? {
        val parts = catalog.id.split('|', limit = 4)
        if (parts.size != 3 || parts.any { it.isBlank() } || parts[0] == "/manifest.json" ||
            catalog.type?.let { it != parts[1] } == true) return null
        return parts[0]
    }

    // A configured manifest can identify a station without authorizing a derived guide URL.
    internal fun manifest(catalog: Catalog): String? =
        listingBase(catalog)?.takeIf { it.endsWith("/manifest.json") && '?' !in it && '#' !in it }

    /** Unique channels from the live catalog rows (id `<add-on manifest URL>|<type>|<catalog>`), in row order. */
    fun channels(catalogs: List<Catalog>): List<LiveGuideChannel> = channels(catalogs) { _, _ -> true }

    /** Hidden memberships cannot classify visible stations. Always retain full provider and schedule evidence. */
    internal fun channels(
        catalogs: List<Catalog>, visibleGroup: (String, String) -> Boolean,
    ): List<LiveGuideChannel> {
        val listed = linkedMapOf<Triple<String, String, String>, LiveGuideChannel>()
        val catalogueCounts = catalogs.groupingBy { it.id }.eachCount()
        for (catalog in catalogs) {
            val members = hashSetOf<Pair<String, String>>()
            val base = listingBase(catalog).orEmpty()
            val visible = visibleGroup(base, catalog.id)
            val events = visible && (GuideBrowse.category(catalog.type.orEmpty()) || GuideBrowse.category(catalog.title))
            val news = visible && GuideBrowse.bulletin.containsMatchIn(catalog.title)
            for (item in catalog.items) {
                val key = Triple(base, item.type.id, item.id)
                val prior = listed[key]
                val disputed = prior?.guideIdentityDisputed == true || catalogueCounts[catalog.id] != 1 ||
                    !members.add(item.type.id to item.id) || item.serverTitleOnly || item.inferredEditorialType
                val eventChannel = when {
                    !visible -> prior?.eventChannel
                    prior?.eventChannel == false || news || item.genres.any(GuideBrowse.bulletin::containsMatchIn) -> false
                    prior?.eventChannel == true || events || item.genres.any(GuideBrowse::category) -> true
                    else -> null
                }
                val disabled = prior?.scheduleDisabled == true || item.liveScheduleDisabled
                if (prior == null) {
                    listed[key] = LiveGuideChannel(item.id, item.type.id, item.name, item.logo ?: item.poster, base,
                        providerNumbers = item.providerNumbers, eventChannel = eventChannel, scheduleDisabled = disabled,
                        guideIdentityDisputed = disputed)
                } else if (item.providerNumbers.isNotEmpty() || eventChannel != prior.eventChannel ||
                    disabled != prior.scheduleDisabled || disputed != prior.guideIdentityDisputed) {
                    listed[key] = prior.copy(providerNumbers = prior.providerNumbers + item.providerNumbers,
                        eventChannel = eventChannel, scheduleDisabled = disabled, guideIdentityDisputed = disputed)
                }
            }
        }
        val distinct = listed.values
        val counts = distinct.groupingBy { it.type to it.id }.eachCount()
        return distinct.map { if (counts[it.type to it.id] == 1) it else it.copy(legacyAllowed = false) }
    }

    /** Percent-encodes one path segment like Apple's `.urlPathAllowed` minus "/": keeps ":" and "@". */
    private fun pathSegment(raw: String): String =
        URLEncoder.encode(raw, "UTF-8").replace("+", "%20").replace("%3A", ":").replace("%40", "@")
            .replace("%28", "(").replace("%29", ")").replace("%21", "!").replace("%27", "'").replace("%2A", "*")

    private fun parseTime(raw: String?): Long? {
        if (raw == null || raw.length !in 17..40) return null
        // Instant.parse normalises 24:00 and leap seconds. A listing needs an actual local clock time.
        return runCatching { OffsetDateTime.parse(raw) }.getOrNull()
            ?.takeIf { it.year in 1..9999 }?.toInstant()?.toEpochMilli()
    }
}

/** Loads channel schedules on demand, a few at a time, and keeps them for a while (Apple `LiveGuideModel`). */
class LiveGuideLoader(
    private val scope: CoroutineScope,
    private val onLoaded: (LiveGuideChannel, List<LiveGuideProgramme>) -> Unit = { _, _ -> },
    private val current: () -> Boolean = { true },
    private val clock: () -> Long = System::currentTimeMillis,
    private val fetch: (suspend (String) -> String?)? = null,
) {
    sealed interface Schedule {
        data object Loading : Schedule
        data class Loaded(val programmes: List<LiveGuideProgramme>) : Schedule
        data object Unavailable : Schedule
    }

    private val _schedules = MutableStateFlow<Map<String, Schedule>>(emptyMap())
    val schedules: StateFlow<Map<String, Schedule>> = _schedules.asStateFlow()
    private data class Attempt(val at: Long, val failed: Boolean, val past: Schedule.Loaded? = null)
    private val attempts = HashMap<String, Attempt>()
    private val pending = HashSet<String>()
    private val optedOut = HashSet<String>()
    private val permits = Semaphore(MAX_CONCURRENT)
    private var retired = false
    internal var releaseSink: ((LiveGuideChannel, List<LiveGuideProgramme>?) -> Unit)? = null

    @Synchronized
    fun request(channel: LiveGuideChannel, nowMs: Long = clock(), stillListed: () -> Boolean = { true }) {
        if (!admitted() || !stillListed()) return
        val key = channel.stationKey
        if (key in optedOut) return
        if (channel.scheduleDisabled) {
            releaseSink?.invoke(channel, null)
            return disable(key)
        }
        val previous = attempts[key]
        if (previous != null) {
            val interval = if (previous.failed) RETRY_AFTER_MS else FRESH_FOR_MS
            if (nowMs - previous.at in 0L until interval) {
                if (previous.failed) {
                    val retained = unexpired(key, nowMs) ?: Schedule.Unavailable
                    if (_schedules.value[key] != retained) _schedules.update { it + (key to retained) }
                    return
                }
                val rows = (_schedules.value[key] as? Schedule.Loaded)?.programmes
                if (rows?.lastOrNull()?.endMs?.let { it > nowMs } == true) return
            }
        }
        if (!pending.add(key)) return
        releaseSink?.invoke(channel, null)
        val retained = if (previous != null && nowMs >= previous.at) unexpired(key, nowMs) else null
        _schedules.update { it + (key to (retained ?: Schedule.Loading)) }
        scope.launch {
            val schedule = permits.withPermit {
                if (!admitted(key, stillListed)) return@launch
                load(channel)
            }
            currentCoroutineContext().ensureActive()
            publish(channel, schedule, stillListed)
        }.invokeOnCompletion {
            synchronized(this@LiveGuideLoader) { pending.remove(key) }
        }
    }

    // Unavailable may also mean a transient outage. Explicit withdrawals veto even a saved correction.
    @Synchronized
    internal fun fixtureExclusions(): Set<String> = optedOut.toSet()

    /** Corrections belong only to a current or future listing on the same fresh, ordered schedule. */
    @Synchronized
    internal fun admitsCorrection(channel: LiveGuideChannel, programme: LiveGuideProgramme): Boolean {
        val now = clock()
        if (programme.slot(now) !in listOf(GuideSlot.NOW, GuideSlot.UPCOMING)) return false
        val rows = freshRows(channel, programme, now) ?: return false
        val index = rows.binarySearchBy(programme.startMs) { it.startMs }
        return index >= 0 && rows[index] == programme
    }

    // A menu or TalkBack action can outlive the board that offered it.
    @Synchronized
    fun admitsReminder(channel: LiveGuideChannel, programme: LiveGuideProgramme): Boolean {
        val second = LiveReminderPolicy.seconds(programme.startMs)
        return freshRows(channel, programme, clock())?.singleOrNull { LiveReminderPolicy.seconds(it.startMs) == second } == programme
    }

    /** Details can outlive a schedule refresh or cross the next programme boundary before the click. */
    @Synchronized
    internal fun admitsWatch(channel: LiveGuideChannel, programme: LiveGuideProgramme): Boolean {
        val now = clock()
        return programme.slot(now) == GuideSlot.NOW &&
            freshRows(channel, programme, now)?.singleOrNull { it.isOn(now) } == programme
    }

    private fun freshRows(channel: LiveGuideChannel, programme: LiveGuideProgramme, now: Long): List<LiveGuideProgramme>? {
        val key = channel.stationKey
        if (!admitted() || key in pending || channel.scheduleDisabled || programme.displayOnly ||
            programme.ambiguousSlot || programme.stationKey != key) return null
        val attempt = attempts[key] ?: return null
        if (attempt.failed || now - attempt.at !in 0L until FRESH_FOR_MS) return null
        return (_schedules.value[key] as? Schedule.Loaded)?.programmes
    }

    @Synchronized
    private fun admitted(): Boolean {
        if (!retired && scope.isActive && current()) return true
        retired = true
        attempts.clear()
        optedOut.clear()
        _schedules.value = emptyMap()
        return false
    }

    // Each request captures its originating board. A replacement with equal channel
    // values can continue using the loader, but cannot adopt the previous response.
    @Synchronized
    private fun admitted(key: String, stillListed: () -> Boolean): Boolean {
        if (!admitted() || key in optedOut) return false
        if (stillListed()) return true
        attempts.remove(key)
        _schedules.update { it - key }
        return false
    }

    // An explicit opt-out withdraws even previously usable rows for the lifetime of this guide.
    private fun disable(key: String) {
        optedOut.add(key)
        attempts.remove(key)
        _schedules.update { it + (key to Schedule.Unavailable) }
    }

    private fun unexpired(key: String, now: Long) =
        (_schedules.value[key] as? Schedule.Loaded)?.programmes?.filter { it.endMs > now }
            ?.map { it.copy(occurrence = null, displayOnly = true) }
            ?.takeIf { it.isNotEmpty() }?.let { Schedule.Loaded(it) }

    /** A failed current schedule stays unavailable to every action. Only the guide may browse dated history. */
    @Synchronized
    internal fun forDisplay(rows: Map<String, Schedule>): Map<String, Schedule> {
        if (!admitted() || rows !== _schedules.value) return emptyMap()
        val previous = attempts.mapNotNull { (station, attempt) ->
            attempt.past?.takeIf { rows[station] == Schedule.Unavailable }?.let { station to it }
        }
        return if (previous.isEmpty()) rows else rows + previous
    }

    // A past-only reply can still populate Earlier. Do not move reminders, invent the final end, or
    // let an old response replace a more useful unexpired schedule during a refresh.
    private fun history(schedule: Schedule?, now: Long) =
        (schedule as? Schedule.Loaded)?.programmes?.filter { it.knownEnd && it.endMs <= now }?.takeLast(512)
            ?.map { it.copy(occurrence = null, displayOnly = true) }
            ?.takeIf { it.isNotEmpty() }?.let { Schedule.Loaded(it) }

    @Synchronized
    private fun publish(channel: LiveGuideChannel, schedule: Schedule?, stillListed: () -> Boolean) {
        val key = channel.stationKey
        if (!admitted(key, stillListed)) return
        if (schedule == null) return disable(key)
        val finished = clock()
        val fresh = (schedule as? Schedule.Loaded)?.takeIf { it.programmes.any { row -> row.endMs > finished } }
        // Only a fresh schedule can move a reminder. Retained rows are for display.
        if (fresh != null && fresh.programmes.none { it.displayOnly }) onLoaded(channel, fresh.programmes)
        if (!admitted(key, stillListed)) return
        releaseSink?.invoke(channel, fresh?.programmes)
        val visible = fresh ?: unexpired(key, finished) ?: Schedule.Unavailable
        attempts[key] = Attempt(finished, failed = fresh == null,
            past = if (visible == Schedule.Unavailable) history(schedule, finished) else null)
        _schedules.update { it + (key to visible) }
    }

    private suspend fun load(channel: LiveGuideChannel): Schedule? {
        val url = LiveGuidePolicy.metaUrl(channel) ?: return Schedule.Unavailable
        val response = try {
            if (fetch != null) fetch(url)?.let { IPTVHttp.Response(200, it) }
            else IPTVHttp.request("GET", url, timeoutMs = 15_000)
        } catch (cancel: kotlinx.coroutines.CancellationException) {
            throw cancel
        } catch (_: Exception) {
            null
        } ?: return Schedule.Unavailable
        return schedule(channel, response)
    }

    /** Null is a provider opt-out. An outage is Unavailable and can use the usual retry policy. */
    internal fun schedule(channel: LiveGuideChannel, response: IPTVHttp.Response): Schedule? {
        if (channel.scheduleDisabled) return null
        if (!response.isSuccess) return Schedule.Unavailable
        val envelope = runCatching { JSONObject(response.body) }.getOrNull() ?: return Schedule.Unavailable
        val meta = envelope.optJSONObject("meta") ?: return Schedule.Unavailable
        // Keep older guides and redirects visible without granting reminder or restart actions.
        if ((meta.has("id") && meta.opt("id") != channel.id) ||
            (meta.has("type") && meta.opt("type") != channel.type)) return Schedule.Unavailable
        val attributed = !response.redirected && channel.id.isNotBlank() && channel.type.isNotBlank() &&
            meta.opt("id") == channel.id && meta.opt("type") == channel.type
        // Only the station itself can withdraw its schedule. Retry an unverified veto as a failed refresh.
        if (LiveGuidePolicy.scheduleDisabled(meta)) return if (attributed) null else Schedule.Unavailable
        val programmes = LiveGuidePolicy.programmes(meta.optJSONArray("videos"), channel, attributed)
        if (programmes.isEmpty()) return Schedule.Unavailable
        val mayRecord = attributed && !response.recordingDenied && LiveRecordRights.permitsEnvelope(response.body) &&
            LiveRecordRights.permits(meta)
        val mayLink = attributed && envelope.releaseAllowed(onDemand = false) && meta.releaseAllowed(onDemand = false)
        return Schedule.Loaded(if (mayRecord && mayLink) programmes else programmes.map {
            it.copy(recordingDenied = it.recordingDenied || !mayRecord, releaseKey = it.releaseKey.takeIf { mayLink })
        })
    }

    private companion object {
        const val MAX_CONCURRENT = 4
        const val FRESH_FOR_MS = 15 * 60_000L
        const val RETRY_AFTER_MS = 30_000L
    }
}
