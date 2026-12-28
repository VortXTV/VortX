package com.vortx.android.iptv

import android.content.Context
import android.view.KeyEvent
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

// The Live TV memory each profile keeps on this device: favourite channels, the last ten channels played (and so
// the previous channel), and reminders for programmes in the guide. The same rules, limits and storage keys as
// Apple (LiveTVPreferences.swift) and the web (liveGuide.ts). Nothing here syncs: it lives in its own
// preferences file, which the settings backup does not list and Android backup and device transfer leave out.
// The owner profile has the same id in every account, so the memory also names the device owner it belongs to.

/** Older local entries had only the channel type and ID. Resolve those only for a unique station. */
object LiveChannelKey {
    fun make(type: String, id: String): String = "$type|$id"
}

val LiveGuideChannel.key: String get() = "station.$stationKey"
val LiveGuideChannel.legacyKey: String? get() = if (legacyAllowed) LiveChannelKey.make(type, id) else null

/** Keep the original metadata object for playback, even when two providers list the same channel ID. */
class LiveStationBoard internal constructor(
    catalogs: List<Catalog>, internal val layouts: Map<String, LiveChannelLayout>, omittedVisibility: Boolean,
    internal val locks: LiveLockRules = LiveLockRules(),
    internal val choices: LiveStationChoices = LiveStationChoices(), private val absentNumbers: Set<Int> = emptySet(),
    internal val searchProjection: Boolean = false, internal val viewerScope: String? = null,
    published: LiveLockRules? = null,
) {
    constructor(catalogs: List<Catalog>) : this(catalogs, emptyMap(), false)
    internal constructor(catalogs: List<Catalog>, layouts: Map<String, LiveChannelLayout>) : this(catalogs, layouts, false)

    data class Listing(val channel: LiveGuideChannel, val item: MetaItem)
    data class Rail(
        val id: String, val title: String, val items: List<Listing>, val source: String? = null,
        internal val incomplete: Boolean = false,
        internal val lockAliases: Set<String> = emptySet(),
    )

    // Resolve provider collisions, schedule vetoes and number claims before applying display choices.
    internal val allChannels: List<LiveGuideChannel>
    internal val playlists: Map<String, List<Rail>>
    internal val lockSources: List<String>
    internal val incompleteLocks: Boolean
    val channels: List<LiveGuideChannel>
    val rows: List<Rail>
    val byKey: Map<String, Listing>
    private val filtering = locks.protected || omittedVisibility || layouts.values.any { it.filtersVisibility }

    init {
        val declared = LiveGuidePolicy.channels(catalogs) { base, id ->
            layouts.isEmpty() || base.isEmpty() || layouts[guideDigest(base)]?.groupHidden(guideDigest(id)) != true
        }.let { rows -> if (searchProjection) rows.map { it.copy(legacyAllowed = false) } else rows }
        val byStation = declared.associateBy { Triple(it.addonBase, it.type, it.id) }
        val onAir = mutableSetOf<String>()
        val raw = catalogs.groupBy { it.id to LiveGuidePolicy.listingBase(it) }.map { (key, matches) ->
            val (id, base) = key
            val items = matches.asSequence().flatMap { it.items }.map { item ->
                val station = byStation.getValue(Triple(base.orEmpty(), item.type.id, item.id))
                if (item.liveEvidence) onAir.add(station.stationKey)
                // A shared station can have a different name or logo in a hidden group.
                val logo = item.logo ?: item.poster
                val channel = if (station.name == item.name && station.logo == logo && !locks.protected) station
                    else station.copy(name = item.name, logo = logo, legacyAllowed = station.legacyAllowed && !locks.protected)
                Listing(channel, item)
            }.distinctBy { it.channel.key }.toList()
            val groupKey = if (base == null) "unassigned." + guideDigest(id) else guideDigest(id)
            Rail(groupKey, matches.first().title, items, base?.let(::guideDigest),
                matches.any { it.pageLoading || it.hasNextPage || it.pagePrompt != null })
        }
        allChannels = declared.filter { it.stationKey in onAir }
        lockSources = (raw.mapNotNull { it.source } + locks.playlists.keys).distinct()
        // The Live tab can omit films that connect two station aliases. Its own projection
        // can narrow the full Home publication but must never widen it.
        val projection = locks.onBoard(catalogs).visible(raw)
        val admitted = published?.visible(projection.rows)
        // Keep every identity for lock membership, including a malformed VOD alias. Only
        // declared live listings belong in the tuner, backups, guide and station editor.
        val groups = (admitted?.rows ?: projection.rows).map { it.liveListings() }
        incompleteLocks = projection.incomplete || admitted?.incomplete == true
        playlists = groups.filter { it.source != null }.groupBy { checkNotNull(it.source) }
        rows = arrangedLiveRows(groups, playlists, layouts)
        val index = mutableMapOf<String, Listing>()
        channels = buildList {
            for (group in rows) for (listing in group.items) {
                val channel = listing.channel
                if (index.putIfAbsent(channel.key, listing) != null) continue
                if (!locks.protected) channel.legacyKey?.let { index.putIfAbsent(it, listing) }
                add(channel)
            }
        }
        byKey = index
    }

    fun saved(keys: List<String>): List<Listing> = keys.mapNotNull(byKey::get).distinctBy { it.channel.key }

    internal fun favourites(keys: List<String>): List<Listing> {
        val saved = saved(keys)
        if (choices.favouriteOrder.isEmpty()) return saved
        val remaining = saved.associateByTo(linkedMapOf()) { it.channel.stationKey }
        return choices.favouriteOrder.mapNotNull(remaining::remove) + remaining.values
    }

    internal fun favouriteChannels(visible: List<LiveGuideChannel>, favourites: List<String>): List<LiveGuideChannel> {
        val allowed = visible.associateBy { it.stationKey }
        return favourites(favourites).mapNotNull { allowed[it.channel.stationKey] }
    }

    internal val homeRow: Rail?
        get() {
            val home = choices.home ?: return null
            val source = rows.singleOrNull { it.source == home.source && it.id == home.group } ?: return null
            val stations = source.items.filter { it.item.isStation() }
            return source.copy(items = stations).takeIf { stations.isNotEmpty() }
        }

    internal fun canNumber(source: String, draft: LiveChannelLayout, station: String, number: Int): Boolean =
        number in 1..9999 && number !in absentNumbers &&
            playlists[source]?.any { row -> row.items.any { it.channel.stationKey == station } } == true &&
            draft.stationNumbers.none { it.key != station && it.value == number } &&
            layouts.none { (key, layout) -> key != source && number in layout.stationNumbers.values } &&
            allChannels.none { channel ->
                number in channel.providerNumbers && (channel.stationKey != station ||
                    channel.providerNumbers.count { it in 1..9999 } > 1)
            }

    fun reminderTarget(reminder: LiveReminder): Listing? {
        val key = reminder.stationKey?.let { "station.$it" } ?: reminder.channelKey
        return byKey[key]?.takeIf { reminder.matches(it.channel) }
    }

    // An incomplete board cannot tell an unavailable channel from one in a still-loading hidden group.
    // Resolve only a display string. Watch and Dismiss require the original saved reminder instance.
    internal fun reminderChannelName(reminder: LiveReminder): String? =
        reminderTarget(reminder)?.channel?.name ?: reminder.channelName.takeUnless { filtering }

    internal fun showsReminder(reminder: LiveReminder) = reminderChannelName(reminder) != null

    /** Maintain all provider reservations. Only visible stations can preview, tune or delay a prefix. */
    internal fun visibleNumbers(
        defaults: LiveChannelNumbers.Lineup, confirmed: Map<String, Int>? = null,
    ): LiveChannelNumbers.Lineup {
        if (!filtering && !searchProjection && layouts.isEmpty() && absentNumbers.isEmpty()) return defaults
        // Keep the unmodified default reservations on disk. Removing an override restores them.
        val manual = layouts.values.flatMap { layout ->
            layout.stationNumbers.map { (station, number) -> "station.$station" to number }
        }
        val numbers = if (absentNumbers.isEmpty() && manual.isEmpty()) defaults
            else LiveChannelNumbers.lineup(allChannels, defaults.reserved, overrides = manual, absent = absentNumbers)
        // Search can see only part of the catalogue. Never infer numbers from that subset's
        // positions or provider claims. Until Live confirms them only explicit edits are known.
        val allowed = if (searchProjection) confirmed ?: manual.toMap() else null
        val visible = buildMap {
            for ((number, station) in numbers.byNumber) {
                if (allowed != null && allowed[station.key] != number) continue
                byKey[station.key]?.let { put(number, it.channel) }
            }
        }
        val prefixes = buildSet {
            for (number in visible.keys) {
                var prefix = number / 10
                while (prefix > 0) {
                    add(prefix)
                    prefix /= 10
                }
            }
        }
        return LiveChannelNumbers.Lineup(visible.entries.associate { (n, station) -> station.key to n }, visible, prefixes,
            numbers.conflict, numbers.reserved)
    }
}

/** Favourites and recent channels. Favourites keep the order they were added; recents put the newest first. */
object LiveTVLibraryPolicy {
    const val RECENT_LIMIT = 10
    const val FAVOURITE_LIMIT = 500

    /** Adds the channel to the end of the favourites, or takes it out if it is already there. */
    fun toggled(key: String, favourites: List<String>): List<String> =
        if (key in favourites) favourites.filter { it != key } else (favourites + key).takeLast(FAVOURITE_LIMIT)

    /** The channel moves to the front of the recents, which keep the last ten. */
    fun opened(key: String, recents: List<String>): List<String> =
        (listOf(key) + recents.filter { it != key }).take(RECENT_LIMIT)

    /** The channel before the one opened last, so opening it flips between the two. */
    fun previous(recents: List<String>): String? = recents.getOrNull(1)

    /** The channels for these keys that are listed right now, in the keys' order. */
    fun channels(keys: List<String>, channels: List<LiveGuideChannel>): List<LiveGuideChannel> {
        val byKey = LinkedHashMap<String, LiveGuideChannel>()
        channels.forEach { byKey.putIfAbsent(it.key, it) }
        byKey.values.groupBy { it.legacyKey }.forEach { (key, stations) ->
            if (key != null && stations.size == 1) byKey[key] = stations.single()
        }
        return keys.mapNotNull { byKey[it] }.distinctBy { it.key }
    }
}

/** Only the current lineup can tune a station. Keep missing stations' reservations separate. */
object LiveChannelNumbers {
    class Lineup(
        val byKey: Map<String, Int> = emptyMap(),
        val byNumber: Map<Int, LiveGuideChannel> = emptyMap(),
        val prefixes: Set<Int> = emptySet(),
        val conflict: Boolean = false,
        internal val reserved: Map<String, Int> = emptyMap(),
    )

    internal fun lineup(
        channels: List<LiveGuideChannel>, previous: Map<String, Int> = emptyMap(), favourites: List<String> = emptyList(),
        overrides: List<Pair<String, Int>> = emptyList(), absent: Set<Int> = emptySet(),
    ): Lineup {
        val rows = linkedMapOf<String, LiveGuideChannel>()
        val claims = mutableMapOf<Int, String>()
        val disputed = mutableSetOf<Int>()
        val offered = mutableMapOf<String, Int>()
        for (channel in channels) {
            val key = channel.key
            rows.putIfAbsent(key, channel)
            if (channel.addonBase.isEmpty()) continue
            for (n in channel.providerNumbers) {
                if (n !in 1..9999) continue
                val earlier = offered.put(key, n)
                if (earlier != null && earlier != n) {
                    disputed.add(earlier)
                    disputed.add(n)
                }
                val prior = claims.put(n, key)
                if (prior != null && prior != key) disputed.add(n)
            }
        }
        val used = claims.keys.toMutableSet()
        val reserved = mutableMapOf<String, Int>()
        for ((n, key) in claims) if (n !in disputed) reserved[key] = n
        // Never redirect a saved number to a different station after a provider refresh.
        // An unavailable or hidden installation keeps its claim until the dispute clears.
        val custom = overrides.groupBy { it.second }
        var overrideConflict = false
        fun withhold(number: Int) {
            overrideConflict = true
            claims[number]?.let { if (reserved[it] == number) reserved.remove(it) }
        }
        for (n in absent) if (!used.add(n)) withhold(n)
        for ((n, entries) in custom) {
            if (n !in 1..9999) continue
            used.add(n)
            val key = entries.singleOrNull()?.first
            if (key == null || n in absent || n in disputed || n in claims && claims[n] != key) {
                withhold(n)
                continue
            }
            if (key in rows) reserved[key] = n
        }
        fun keep(key: String) {
            val n = previous[key] ?: return
            if (key !in reserved && used.add(n)) reserved[key] = n
        }
        for (key in rows.keys) keep(key)
        val spare = 9999 - used.size - (rows.size - reserved.size)
        val capacity = reserved.size + spare.coerceAtLeast(0)
        for (key in favourites + previous.keys) {
            if (reserved.size >= capacity) break
            if (key !in rows) keep(key)
        }
        val byKey = mutableMapOf<String, Int>()
        val byNumber = mutableMapOf<Int, LiveGuideChannel>()
        val prefixes = mutableSetOf<Int>()
        var cursor = 1
        var position = 0
        for ((key, row) in rows) {
            position++
            var n = reserved[key]
            if (n == null) {
                while (cursor <= 9999 && cursor in used) cursor++
                if (cursor > 9999) continue
                n = if (position <= 9999 && position !in used) position else cursor
                used.add(n)
                if (row.addonBase.isNotEmpty()) reserved[key] = n
            }
            byKey[key] = n
            byNumber[n] = row
            var prefix = n / 10
            while (prefix > 0) {
                prefixes.add(prefix)
                prefix /= 10
            }
        }
        return Lineup(byKey, byNumber, prefixes, disputed.isNotEmpty() || overrideConflict, reserved)
    }

    fun numbers(channels: List<LiveGuideChannel>): Map<String, Int> = lineup(channels).byKey
    fun channel(number: Int, channels: List<LiveGuideChannel>): LiveGuideChannel? = lineup(channels).byNumber[number]
}

/**
 * The digits typed so far for a channel number. A number is ready as soon as no longer number could exist (or
 * at four digits); otherwise it waits for a pause of [TIMEOUT_MS]. A fifth digit starts a new number.
 */
data class LiveChannelNumberEntry(val digits: String = "", val lastTypedMs: Long? = null) {
    sealed interface Step {
        data object Waiting : Step
        data class Ready(val number: Int) : Step
    }

    val isActive: Boolean get() = digits.isNotEmpty()
    val number: Int? get() = digits.toIntOrNull()

    fun type(digit: Int, nowMs: Long, channelCount: Int, prefixes: Set<Int>? = null): Pair<LiveChannelNumberEntry, Step> {
        if (digit !in 0..9) return this to Step.Waiting
        val next = LiveChannelNumberEntry((if (digits.length >= MAX_DIGITS) "" else digits) + digit, nowMs)
        val number = next.number ?: return next to Step.Waiting
        val finished = if (prefixes == null) number.toLong() * 10 > channelCount else number != 0 && number !in prefixes
        val ready = next.digits.length >= MAX_DIGITS || finished
        return next to (if (ready) Step.Ready(number) else Step.Waiting)
    }

    fun deleteLast(): LiveChannelNumberEntry {
        if (digits.isEmpty()) return this
        val left = digits.dropLast(1)
        return LiveChannelNumberEntry(left, if (left.isEmpty()) null else lastTypedMs)
    }

    fun isDue(nowMs: Long): Boolean {
        val typed = lastTypedMs ?: return false
        return isActive && nowMs - typed >= TIMEOUT_MS
    }

    companion object {
        const val TIMEOUT_MS = 1_500L
        const val MAX_DIGITS = 4
    }
}

/** Remote and keyboard number keys, as digits. */
object LiveChannelKeys {
    fun digit(keyCode: Int): Int? = when (keyCode) {
        in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9 -> keyCode - KeyEvent.KEYCODE_0
        in KeyEvent.KEYCODE_NUMPAD_0..KeyEvent.KEYCODE_NUMPAD_9 -> keyCode - KeyEvent.KEYCODE_NUMPAD_0
        else -> null
    }
}

/** A reminder for one programme on one channel. Stored with whole seconds, like Apple and the web. */
data class LiveReminder(
    val channelKey: String,
    val channelName: String,
    val title: String,
    val startMs: Long,
    val endMs: Long,
    val occurrence: LiveGuideOccurrence? = null,
    /** Even a title without a usable event ID belongs to the station that supplied it. */
    val stationKey: String? = occurrence?.station,
) {
    val id: String get() = LiveReminderPolicy.id(channelKey, startMs, occurrence, stationKey)
    fun matches(channel: LiveGuideChannel): Boolean =
        (channel.key == channelKey || channel.legacyKey == channelKey ||
            (stationKey == channel.stationKey && channelKey == LiveChannelKey.make(channel.type, channel.id))) &&
            (stationKey == null || stationKey == channel.stationKey) &&
            (occurrence == null || occurrence.station == channel.stationKey)
}

/**
 * Reminders show as a banner in the app from [LEAD_TIME_MS] before the programme starts until it ends. There is
 * no system notification, so no permission prompt. At most [LIMIT] are kept, the soonest first.
 */
object LiveReminderPolicy {
    const val LEAD_TIME_MS = 120_000L
    const val LIMIT = 50

    private val digest = Regex("[0-9a-f]{64}")

    internal fun seconds(atMs: Long) = Math.floorDiv(atMs, 1_000L) + if (Math.floorMod(atMs, 1_000L) >= 500) 1 else 0

    fun id(
        channelKey: String, startMs: Long, occurrence: LiveGuideOccurrence? = null, stationKey: String? = occurrence?.station,
    ): String = when {
        occurrence != null -> "$channelKey@${occurrence.station}:${occurrence.event}"
        stationKey != null -> "$channelKey@$stationKey:${seconds(startMs)}"
        else -> "$channelKey@${seconds(startMs)}"
    }

    /** Only a programme that has not started yet can have a reminder. */
    fun canRemind(programme: LiveGuideProgramme, nowMs: Long): Boolean =
        !programme.displayOnly && !programme.ambiguousSlot && programme.startMs > nowMs && programme.endMs > programme.startMs

    internal enum class Slot { FREE, SET, AMBIGUOUS }

    /** A manual cancellation can still find a legacy time slot after IDs appear or disappear.
     * This match never grants permission to move an event, or to infer a missing station. */
    private fun LiveReminder.inSlot(key: String, start: Long, station: String?): Boolean =
        channelKey == key && seconds(startMs) == seconds(start) &&
            (stationKey == null || station == null || stationKey == station)

    internal fun slot(
        list: List<LiveReminder>, key: String, start: Long, station: String?, event: LiveGuideOccurrence?,
    ): Slot {
        var found = false
        for (saved in list) {
            if (!saved.inSlot(key, start, station)) {
                if (event != null && saved.occurrence == event) return Slot.AMBIGUOUS
                continue
            }
            if (found || (event != null && saved.occurrence != null && saved.occurrence != event)) return Slot.AMBIGUOUS
            found = true
        }
        return if (found) Slot.SET else Slot.FREE
    }

    fun toggled(reminder: LiveReminder, list: List<LiveReminder>, nowMs: Long): List<LiveReminder> {
        val current = pruned(list, nowMs)
        val key = reminder.channelKey
        val station = reminder.stationKey
        return when (slot(current, key, reminder.startMs, station, reminder.occurrence)) {
            Slot.SET -> current.filterNot { it.inSlot(key, reminder.startMs, station) }
            Slot.AMBIGUOUS -> current
            Slot.FREE -> (current + reminder).sortedBy { it.startMs }.take(LIMIT)
        }
    }

    /** An absent event in a rolling guide is not a cancellation. Never move a legacy time-only
     * reminder, guess between repeated IDs, or merge an occupied slot into another occurrence. */
    internal fun reconciled(
        list: List<LiveReminder>, channel: LiveGuideChannel, programmes: List<LiveGuideProgramme>, nowMs: Long,
    ): List<LiveReminder> {
        if (list.none { it.occurrence != null && it.matches(channel) }) return list
        val candidates = programmes.groupBy { it.occurrence }
        val slots = programmes.groupingBy { id(channel.key, it.startMs) }.eachCount()
        return list.mapNotNull { saved ->
            val event = saved.occurrence ?: return@mapNotNull saved
            if (!saved.matches(channel) || list.count { it.occurrence == event } != 1) return@mapNotNull saved
            val current = candidates[event]?.singleOrNull() ?: return@mapNotNull saved
            // Some providers recycle a single slot ID for unrelated programmes.
            if (current.stationKey != channel.stationKey || current.title.isBlank() ||
                current.title.equals("Programme", true) || current.title.equals("null", true) ||
                current.title != saved.title) return@mapNotNull saved
            val slot = id(channel.key, current.startMs)
            if (current.endMs <= current.startMs || slots[slot] != 1 || list.any { other ->
                    other !== saved && other.matches(channel) && id(channel.key, other.startMs) == slot
                }) return@mapNotNull saved
            if (current.endMs <= nowMs) return@mapNotNull null
            if (current.startMs == saved.startMs && current.endMs == saved.endMs) saved
            else saved.copy(startMs = current.startMs, endMs = current.endMs)
        }.sortedBy { it.startMs }
    }

    fun pruned(list: List<LiveReminder>, nowMs: Long): List<LiveReminder> = list.filter { it.endMs > nowMs }

    fun due(list: List<LiveReminder>, nowMs: Long): List<LiveReminder> =
        list.filter { it.startMs - LEAD_TIME_MS <= nowMs && nowMs < it.endMs }.sortedBy { it.startMs }

    /** When the next reminder falls due, so a screen can wake for it rather than poll. */
    fun nextWake(list: List<LiveReminder>, nowMs: Long): Long? =
        list.map { it.startMs - LEAD_TIME_MS }.filter { it > nowMs }.minOrNull()

    fun encode(list: List<LiveReminder>): String = JSONArray().also { array ->
        list.forEach {
            val item = JSONObject().put("channel", it.channelKey).put("channelName", it.channelName).put("title", it.title)
                .put("start", seconds(it.startMs)).put("end", seconds(it.endMs))
            it.stationKey?.let { station -> item.put("station", station) }
            it.occurrence?.let { occurrence -> item.put("event", occurrence.event) }
            array.put(item)
        }
    }.toString()

    fun decode(text: String?): List<LiveReminder> {
        if (text.isNullOrBlank()) return emptyList()
        return try {
            val array = JSONArray(text)
            (0 until array.length()).mapNotNull { index ->
                val item = array.optJSONObject(index) ?: return@mapNotNull null
                val start = item.optDouble("start", Double.NaN)
                val end = item.optDouble("end", Double.NaN)
                val key = item.optString("channel")
                if (key.isEmpty() || start.isNaN() || end.isNaN()) return@mapNotNull null
                val station = if (item.has("station")) {
                    (item.opt("station") as? String)?.takeIf(digest::matches) ?: return@mapNotNull null
                } else null
                val occurrence = if (item.has("event")) {
                    val event = (item.opt("event") as? String)?.takeIf(digest::matches) ?: return@mapNotNull null
                    LiveGuideOccurrence(station ?: return@mapNotNull null, event)
                } else null
                LiveReminder(key, item.optString("channelName"), item.optString("title"),
                    Math.round(start * 1_000), Math.round(end * 1_000), occurrence, station)
            }
        } catch (_: JSONException) {
            emptyList()
        }
    }
}

/** Where the memory is kept, so tests can use a map. */
interface LiveTVStorage {
    fun read(key: String): String?
    fun keys(prefix: String): Set<String> = emptySet()
    fun write(key: String, value: String?)

    fun writeStationChanges(changes: Map<String, String?>): Boolean {
        val previous = changes.keys.associateWith(::read)
        return try {
            changes.forEach { (key, value) -> write(key, value) }
            true
        } catch (cancel: kotlinx.coroutines.CancellationException) {
            throw cancel
        } catch (_: Exception) {
            previous.forEach { (key, value) -> if (read(key) != value) write(key, value) }
            false
        }
    }

    fun writeGuide(key: String, value: String?): Boolean {
        write(key, value)
        return read(key) == value
    }

    /** Forgets everything kept here, for every profile. */
    fun clear()
}

/**
 * This device's own preferences file for Live TV. It is not in the settings backup, so it never syncs, and backup
 * and device transfer leave it out (`backup_rules.xml`, `data_extraction_rules.xml`).
 */
class SharedPreferencesLiveTVStorage(context: Context) : LiveTVStorage {
    private val prefs = context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)
    private val app = context.applicationContext

    override fun read(key: String): String? = prefs.getString(key, null)
    override fun keys(prefix: String) = prefs.all.keys.filterTo(mutableSetOf()) { it.startsWith(prefix) }

    override fun write(key: String, value: String?) {
        prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
    }

    // Save the playlist and the viewer-wide choices in one transaction on the editor worker.
    override fun writeStationChanges(changes: Map<String, String?>): Boolean {
        val previous = changes.keys.associateWith(::read)
        fun commit(fields: Map<String, String?>): Boolean {
            val edit = prefs.edit()
            fields.forEach { (key, value) -> if (value == null) edit.remove(key) else edit.putString(key, value) }
            return edit.commit()
        }
        if (commit(changes)) return true
        // SharedPreferences updates its in-memory map even after a failed disk commit.
        commit(previous)
        return false
    }

    // The editor runs on IO and must report a failed save before dismissing.
    override fun writeGuide(key: String, value: String?): Boolean {
        val old = read(key)
        if (prefs.edit().putString(key, value).commit()) return true
        prefs.edit().putString(key, old).apply()
        return false
    }

    override fun clear() {
        LiveRecordStore.retire(app.noBackupFilesDir)
        prefs.edit().clear().apply()
    }

    companion object {
        const val FILE = "vortx_live"
    }
}

/**
 * The active profile's Live TV memory, kept under keys that end with the profile's id.
 *
 * The owner profile id is the same fixed value in every account, so the profile key alone does not keep two
 * accounts on one device apart. The memory names the device owner it belongs to (the account, or the signed-out
 * device, as a digest so no account id is stored), under the same fence as the last played source
 * ([LastStreamStore.activateAccount]). Another owner's memory is never shown or extended: it is cleared before this
 * owner's first use. Until the session manager confirms who owns the device, and while it cannot tell, nothing is
 * read or written. Apple forgets the same memory at every account boundary (`DevicePlaybackMemory`).
 */
class LiveTVPreferences(
    private val storage: LiveTVStorage,
    profileId: String = DEFAULT_PROFILE,
    nowMs: Long = System.currentTimeMillis(),
    /** Who reads and writes: the device owner the session manager confirmed, null while there is none. */
    private val owner: () -> String? = { LastStreamStore.confirmedOwner() },
) {
    data class State(
        val profileId: String,
        val favourites: List<String> = emptyList(),
        val recents: List<String> = emptyList(),
        val reminders: List<LiveReminder> = emptyList(),
        /** The digest of the owner this memory was read for; null while no owner is confirmed and nothing is read. */
        val ownerTag: String? = null,
        /** Stays with state copies, changes even when switching away from and back to the same profile. */
        internal val binding: Any = Any(),
        internal val layoutRevision: Long = 0,
        internal val backupRevision: Long = 0,
        internal val historyEnabled: Boolean = true,
        internal val historyRevision: Long = 0,
    ) {
        val previousKey: String? get() = LiveTVLibraryPolicy.previous(recents)
        fun favouriteKey(channel: LiveGuideChannel): String =
            channel.legacyKey?.takeIf { it in favourites } ?: channel.key
        fun reminderKey(channel: LiveGuideChannel, programme: LiveGuideProgramme): String {
            val legacy = LiveChannelKey.make(channel.type, channel.id)
            val slot = LiveReminderPolicy.id(legacy, programme.startMs)
            return if (reminders.any { it.channelKey == legacy && it.matches(channel) &&
                    LiveReminderPolicy.id(legacy, it.startMs) == slot }) legacy else channel.key
        }
        private fun slot(key: String, programme: LiveGuideProgramme) =
            if (programme.displayOnly || programme.ambiguousSlot || (programme.stationKey != null && key.startsWith("station.") &&
                    key != "station.${programme.stationKey}")) LiveReminderPolicy.Slot.AMBIGUOUS
            else LiveReminderPolicy.slot(reminders, key, programme.startMs, programme.stationKey, programme.occurrence)
        fun reminded(key: String, programme: LiveGuideProgramme): Boolean =
            slot(key, programme) == LiveReminderPolicy.Slot.SET
        fun canToggle(key: String, programme: LiveGuideProgramme): Boolean =
            slot(key, programme) != LiveReminderPolicy.Slot.AMBIGUOUS
    }

    // The last owner's digest, so a check for a changed owner costs a string compare.
    private var taggedOwner: String? = null
    private var taggedDigest: String? = null

    // Session-only witness for Search. Never persist, share between viewers, or retain provider data.
    private class ConfirmedNumbers(val scope: String, val revision: Long, val byKey: Map<String, Int>)
    @Volatile private var confirmedNumbers: ConfirmedNumbers? = null

    private var publishedLocks: ((ContinueWatchingOwner) -> LiveLockRules)? = null
    internal var liveLocks: LiveLockStore? = null
        private set
    private var assignments: Map<String, Int>? = null
    private val mutableState = MutableStateFlow(load(profileId, nowMs))
    val state: StateFlow<State> = mutableState.asStateFlow()

    /** Switches to another profile's memory; called when the active profile changes. */
    @Synchronized
    fun bind(profileId: String, nowMs: Long = System.currentTimeMillis()) {
        val state = mutableState.value
        if (profileId == state.profileId && state.ownerTag == currentOwnerTag()) return
        mutableState.value = load(profileId, nowMs)
    }

    /** Reads the memory again when the device owner changed since it was read: another account, or a sign-out. */
    @Synchronized
    fun refresh(nowMs: Long = System.currentTimeMillis()) = bind(mutableState.value.profileId, nowMs)

    internal fun layoutCurrent(expected: State, publisher: ContinueWatchingOwner?) =
        isCurrent(expected, publisher) && expected.layoutRevision == state.value.layoutRevision

    private fun viewerLayoutPrefix(expected: State, publisher: ContinueWatchingOwner): String {
        val slot = publisher.accountSlot
        val viewer = guideDigest("${expected.ownerTag}:${slot.length}:$slot${publisher.principal}")
        return layoutPrefix(expected.profileId) + viewer + "."
    }

    private fun layoutSlot(expected: State, publisher: ContinueWatchingOwner, source: String) =
        viewerLayoutPrefix(expected, publisher) + guideDigest(source)

    // Check both the board publication and the device's confirmed account around each storage access.
    private fun admitsLayout(expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean) =
        current() && layoutCurrent(expected, publisher) && storage.read(OWNER_KEY) == expected.ownerTag &&
            current() && layoutCurrent(expected, publisher)

    private val guideRevision = MutableStateFlow(0L)
    internal val guideChanges = guideRevision.asStateFlow()
    // Statistics have their own consent. Absence means off, while malformed data never enables
    // collection and can still be erased. Parse the bounded ledger outside the preferences lock.
    internal fun readViewing(
        expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean,
    ): LiveViewing? {
        if (!publisher.usesEngineHistory) return null
        fun permitted() = historyCurrent(expected) && admitsLayout(expected, publisher, current)
        val slot = viewerLayoutPrefix(expected, publisher) + "viewing"
        val raw = synchronized(this) {
            if (!permitted()) return null
            storage.read(slot)
        }
        return LiveViewing.decode(raw)?.takeIf {
            synchronized(this) { permitted() && storage.read(slot) == raw }
        }
    }

    internal fun resetViewing(
        expected: State, publisher: ContinueWatchingOwner, previous: LiveViewing?, enabled: Boolean,
        current: () -> Boolean,
    ): Boolean {
        if (!publisher.usesEngineHistory || previous == null && enabled) return false
        fun permitted() = (!enabled || expected.historyEnabled) && historyCurrent(expected) && admitsLayout(expected, publisher, current)
        val slot = viewerLayoutPrefix(expected, publisher) + "viewing"
        val raw = synchronized(this) {
            if (!permitted()) return false
            storage.read(slot)
        }
        val stored = LiveViewing.decode(raw)
        if ((stored == null) != (previous == null) || stored?.token != previous?.token) return false
        val replacement = if (enabled) LiveViewing.fresh().encode() else null
        return synchronized(this) {
            if (!permitted() || storage.read(slot) != raw) return false
            val changes = mutableMapOf(slot to replacement)
            if (!enabled || previous?.token != null) {
                val prefix = layoutPrefix(expected.profileId)
                for (key in storage.keys(prefix)) {
                    if (key != slot && key.startsWith(prefix) && key.endsWith(".viewing")) changes[key] = null
                }
            }
            permitted() && storage.writeStationChanges(changes) &&
                permitted()
        }
    }

    internal fun appendViewing(
        expected: State, publisher: ContinueWatchingOwner, token: String, station: String, elapsed: Map<Long, Long>,
        current: () -> Boolean,
    ): Boolean {
        if (!publisher.usesEngineHistory) return false
        fun permitted() = expected.historyEnabled && historyCurrent(expected) && admitsLayout(expected, publisher, current)
        val slot = viewerLayoutPrefix(expected, publisher) + "viewing"
        val raw = synchronized(this) {
            if (!permitted()) return false
            storage.read(slot) ?: return false
        }
        val stored = LiveViewing.decode(raw)?.takeIf { it.token == token } ?: return false
        val encoded = stored.adding(station, elapsed)?.encode() ?: return false
        return synchronized(this) {
            permitted() && storage.read(slot) == raw &&
                storage.writeStationChanges(mapOf(slot to encoded)) && permitted()
        }
    }

    /** The file is excluded from transfer and backup, and profile retirement clears every publisher's slot.
     * Parse the bounded local listings outside the preference lock. Compare the saved value again at commit. */
    internal fun guideEdits(
        expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean,
    ): GuideEdits? = try {
        val raw = synchronized(this) {
            if (!admitsLayout(expected, publisher, current)) return null
            storage.read(viewerLayoutPrefix(expected, publisher) + "guide")
        }
        GuideEdits.decode(raw)?.takeIf { synchronized(this) { admitsLayout(expected, publisher, current) } }
    } catch (_: RuntimeException) { null }

    internal fun saveGuideEdits(
        expected: State, publisher: ContinueWatchingOwner, previous: GuideEdits, next: GuideEdits, current: () -> Boolean,
    ): Boolean = try {
        val slot = viewerLayoutPrefix(expected, publisher) + "guide"
        val encoded = next.encode()
        val raw = synchronized(this) {
            if (!admitsLayout(expected, publisher, current)) return false
            storage.read(slot)
        }
        if (GuideEdits.decode(raw) != previous) return false
        synchronized(this) {
            admitsLayout(expected, publisher, current) && storage.read(slot) == raw &&
                admitsLayout(expected, publisher, current) &&
                storage.writeGuide(slot, encoded).also { saved -> if (saved) guideRevision.value++ } &&
                admitsLayout(expected, publisher, current)
        }
    } catch (_: Exception) { false }

    @Synchronized
    internal fun vodSplits(
        expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean,
    ): Set<String>? = try {
        if (!admitsLayout(expected, publisher, current)) return null
        val raw = storage.read(viewerLayoutPrefix(expected, publisher) + "vod-splits")
        if (raw == null) emptySet() else {
            require(raw.length <= 36_000)
            stationIds(JSONArray(raw)).toSet().takeIf { it.size <= 500 && admitsLayout(expected, publisher, current) }
        }
    } catch (_: Exception) { null }

    @Synchronized
    internal fun saveVodSplits(
        expected: State, publisher: ContinueWatchingOwner, previous: Set<String>, next: Set<String>, current: () -> Boolean,
    ): Boolean = try {
        val slot = viewerLayoutPrefix(expected, publisher) + "vod-splits"
        next.size <= 500 && vodSplits(expected, publisher, current) == previous &&
            admitsLayout(expected, publisher, current) &&
            storage.writeStationChanges(mapOf(slot to next.takeIf { it.isNotEmpty() }?.let { stationIds(it).toString() })) &&
            admitsLayout(expected, publisher, current)
    } catch (cancel: kotlinx.coroutines.CancellationException) {
        throw cancel
    } catch (_: Exception) { false }

    /** Favourites and all affected lists are one local transaction. Do not overwrite a newer edit,
     * a damaged layout or a list acquired under a different account while the preview was visible. */
    internal fun mergeLiveTransfer(
        expected: State, publisher: ContinueWatchingOwner, preview: LiveTransferPreview, current: () -> Boolean,
    ): Boolean = try {
        fun valid() = state.value === expected && admitsLayout(expected, publisher, current)
        if (!preview.canMerge || expected.favourites != preview.original || !valid()) return false
        val changes = mutableMapOf<String, String?>()
        val original = mutableMapOf<String, String?>()
        for ((source, layout) in preview.changes) {
            val slot = layoutSlot(expected, publisher, source)
            val raw = synchronized(this) { if (!valid()) return false else storage.read(slot) }
            if (LiveChannelLayout.decode(raw) != preview.before[source]) return false
            original[slot] = raw
            changes[slot] = layout.encode()
        }
        if (preview.addedFavourites > 0) {
            val slot = key(FAVOURITES_KEY, expected.profileId)
            val raw = synchronized(this) { if (!valid()) return false else storage.read(slot) }
            val saved = raw?.let { JSONArray(it) }
            if (List(saved?.length() ?: 0) { checkNotNull(saved).getString(it) } != expected.favourites) return false
            original[slot] = raw
            changes[slot] = JSONArray(preview.favourites).toString()
        }
        synchronized(this) {
            if (!valid() || original.any { (slot, raw) -> storage.read(slot) != raw } || !valid() ||
                !storage.writeStationChanges(changes) || !layoutCurrent(expected, publisher)) return false
            mutableState.value = expected.copy(favourites = preview.favourites, layoutRevision = expected.layoutRevision + 1)
            true
        }
    } catch (cancel: kotlinx.coroutines.CancellationException) {
        throw cancel
    } catch (_: Exception) { false }

    internal fun historyCurrent(expected: State) = state.value.let {
        it.binding === expected.binding && it.historyRevision == expected.historyRevision
    }

    /** The existing recent list belongs to the profile. Clear tuning in every account slot
     * of that same profile and invalidate delayed writes, even on an off-on round trip. */
    @Synchronized
    internal fun setChannelHistory(
        expected: State, publisher: ContinueWatchingOwner, enabled: Boolean, current: () -> Boolean,
    ): Boolean {
        fun permitted() = historyCurrent(expected) && admitsLayout(expected, publisher, current)
        if (!permitted()) return false
        val prefix = layoutPrefix(expected.profileId)
        val slots = storage.keys(prefix).filter { it.startsWith(prefix) && (it.endsWith(".hud") || it.endsWith(".viewing")) }
        if (!permitted()) return false
        storage.write(prefix + "history-off", if (enabled) null else "1")
        storage.write(key(RECENTS_KEY, expected.profileId), null)
        slots.forEach { storage.write(it, null) }
        mutableState.value = state.value.copy(recents = emptyList(), historyEnabled = enabled,
            historyRevision = expected.historyRevision + 1)
        return true
    }

    // Only the player and this viewer's Live memory can read these station digests.
    @Synchronized
    internal fun hud(expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean): LiveHudMemory? {
        if (!historyCurrent(expected) || !admitsLayout(expected, publisher, current)) return null
        if (!expected.historyEnabled) return LiveHudMemory()
        val raw = try { storage.read(viewerLayoutPrefix(expected, publisher) + "hud") }
            catch (_: ClassCastException) { return null }
        return LiveHudMemory.decode(raw)?.takeIf { admitsLayout(expected, publisher, current) }
    }

    @Synchronized
    internal fun changeHud(
        expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean, edit: (LiveHudMemory) -> LiveHudMemory,
    ): Boolean {
        if (!expected.historyEnabled) return false
        val previous = hud(expected, publisher, current) ?: return false
        val next = edit(previous)
        if (next == previous) return true
        val encoded = next.encode()
        if (!historyCurrent(expected) || !admitsLayout(expected, publisher, current)) return false
        storage.write(viewerLayoutPrefix(expected, publisher) + "hud", encoded)
        return admitsLayout(expected, publisher, current)
    }

    // The profile cleanup prefix includes fixture choices. A stale dialog cannot edit a newer selection.
    @Synchronized
    internal fun fixtures(
        expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean,
    ): FixtureSettings? {
        if (!admitsLayout(expected, publisher, current)) return null
        val raw = try { storage.read(viewerLayoutPrefix(expected, publisher) + "fixtures") }
            catch (_: ClassCastException) { return null }
        return FixtureSettings.decode(raw)?.takeIf { admitsLayout(expected, publisher, current) }
    }

    @Synchronized
    internal fun saveFixtures(
        expected: State, publisher: ContinueWatchingOwner, previous: FixtureSettings, next: FixtureSettings,
        current: () -> Boolean,
    ): Boolean {
        val encoded = try { next.encode() } catch (_: IllegalArgumentException) { return false }
        if (fixtures(expected, publisher, current) != previous || !admitsLayout(expected, publisher, current)) return false
        storage.write(viewerLayoutPrefix(expected, publisher) + "fixtures", encoded)
        return admitsLayout(expected, publisher, current)
    }

    // Each slot belongs to one viewer and one exact primary station. A station digest already
    // includes the full installation, media type and station ID. Profile removal clears this prefix.
    private fun backupSlot(expected: State, publisher: ContinueWatchingOwner, primary: String) =
        viewerLayoutPrefix(expected, publisher) + "backups." + guideDigest(primary)

    internal fun backupsCurrent(expected: State, publisher: ContinueWatchingOwner) =
        layoutCurrent(expected, publisher) && state.value.backupRevision == expected.backupRevision

    /** Provider callbacks can already hold the session lock. A preferences write can consult
     * that same session, so use the published revisions and confirmed owner without taking this lock. */
    internal fun backupRouteCurrent(expected: State): Boolean {
        val confirmed = owner()?.takeIf { it.isNotBlank() } ?: return false
        val current = state.value
        return current.binding === expected.binding && current.layoutRevision == expected.layoutRevision &&
            current.backupRevision == expected.backupRevision && expected.ownerTag == ownerTag(confirmed) && owner() == confirmed
    }

    /** Check presence without parsing the list on Main. Null means this tap cannot establish
     * whether a link exists. Only a confirmed empty slot permits ordinary provider selection. */
    @Synchronized
    internal fun hasBackups(
        expected: State, publisher: ContinueWatchingOwner, primary: String, current: () -> Boolean,
    ): Boolean? {
        fun admitted() = admitsLayout(expected, publisher, current) && backupsCurrent(expected, publisher)
        return try {
            if (!admitted()) return null
            val present = storage.read(backupSlot(expected, publisher, primary)) != null
            present.takeIf { admitted() }
        } catch (_: ClassCastException) {
            null
        } catch (_: IllegalStateException) {
            null
        }
    }

    @Synchronized
    internal fun backups(
        expected: State, publisher: ContinueWatchingOwner, primary: String, current: () -> Boolean,
    ): LiveBackupLinks? {
        if (!admitsLayout(expected, publisher, current) || !backupsCurrent(expected, publisher)) return null
        val slot = backupSlot(expected, publisher, primary)
        val raw = try { storage.read(slot) } catch (_: ClassCastException) { return null }
        return LiveBackupLinks.decode(primary, raw)?.takeIf {
            admitsLayout(expected, publisher, current) && backupsCurrent(expected, publisher)
        }
    }

    internal fun saveBackups(
        expected: State, publisher: ContinueWatchingOwner, links: LiveBackupLinks, current: () -> Boolean,
    ): Boolean {
        val encoded = links.encode()
        val slot = backupSlot(expected, publisher, links.primary)
        return synchronized(this) {
            if (!admitsLayout(expected, publisher, current) || !backupsCurrent(expected, publisher)) return false
            storage.write(slot, encoded)
            if (!backupsCurrent(expected, publisher)) return false
            mutableState.value = state.value.copy(backupRevision = expected.backupRevision + 1)
            true
        }
    }

    private inline fun <T> stationRead(block: () -> T): T? = try {
        block()
    } catch (cancel: kotlinx.coroutines.CancellationException) {
        throw cancel
    } catch (_: IllegalStateException) {
        null
    } catch (_: ClassCastException) {
        null
    } catch (_: SecurityException) {
        null
    }

    internal fun stationBoard(
        catalogs: List<Catalog>, expected: State, publisher: ContinueWatchingOwner,
        searchProjection: Boolean = false, current: () -> Boolean,
    ): LiveStationBoard? = stationRead {
        val revision = liveLocks?.changes?.value
        val locks = liveLocks?.read(publisher.accountSlot)
        val prefix = viewerLayoutPrefix(expected, publisher)
        val layouts = mutableMapOf<String, LiveChannelLayout>()
        val present = mutableSetOf<String>()
        for (base in catalogs.mapNotNull(LiveGuidePolicy::listingBase).distinct()) {
            val source = guideDigest(base)
            present.add(prefix + guideDigest(source))
            val layout = channelLayout(expected, publisher, source, current) ?: return@stationRead null
            if (layout != LiveChannelLayout()) layouts[source] = layout
        }
        // A partial publication must retain the missing lists’ number and visibility reservations.
        // Neither the unavailable groups nor their labels are included on the current board.
        var omittedVisibility = false
        val absentNumbers = mutableSetOf<Int>()
        val slots = synchronized(this) {
            if (!admitsLayout(expected, publisher, current)) return@stationRead null
            storage.keys(prefix)
        }
        for (slot in slots) {
            if (slot in present || !slot.startsWith(prefix) || slot.length != prefix.length + 64) continue
            val layout = readLayout(expected, publisher, slot, current) ?: return@stationRead null
            if (layout.filtersVisibility) omittedVisibility = true
            absentNumbers.addAll(layout.stationNumbers.values)
        }
        val choices = stationChoices(expected, publisher, current) ?: return@stationRead null
        if (!current() || !layoutCurrent(expected, publisher)) return@stationRead null
        val board = LiveStationBoard(catalogs, layouts, omittedVisibility,
            locks?.rules ?: LiveLockRules(), choices, absentNumbers, searchProjection, prefix,
            if (locks?.rules?.protected == true) publishedLocks?.invoke(publisher) else null)
        board.takeIf { current() && layoutCurrent(expected, publisher) &&
            liveLocks?.read(publisher.accountSlot) === locks && liveLocks?.changes?.value === revision }
    }

    internal fun channelLayout(
        expected: State, publisher: ContinueWatchingOwner, source: String, current: () -> Boolean,
    ) = readLayout(expected, publisher, layoutSlot(expected, publisher, source), current)

    private fun readLayout(
        expected: State, publisher: ContinueWatchingOwner, slot: String, current: () -> Boolean,
    ): LiveChannelLayout? {
        val raw = synchronized(this) {
            if (!admitsLayout(expected, publisher, current)) return null
            try { storage.read(slot) } catch (_: ClassCastException) { "" }
        }
        // Corruption must not reveal a previously hidden row. The editor still permits Reset.
        val result = LiveChannelLayout.decode(raw) ?: LiveChannelLayout(knownGroups = emptySet())
        return result.takeIf { synchronized(this) { admitsLayout(expected, publisher, current) } }
    }

    internal fun stationChoices(
        expected: State, publisher: ContinueWatchingOwner, current: () -> Boolean,
    ): LiveStationChoices? {
        val raw = synchronized(this) {
            if (!admitsLayout(expected, publisher, current)) return null
            try { storage.read(viewerLayoutPrefix(expected, publisher) + "stations") } catch (_: ClassCastException) { null }
        }
        val result = LiveStationChoices.decode(raw) ?: LiveStationChoices()
        return result.takeIf { synchronized(this) { admitsLayout(expected, publisher, current) } }
    }

    internal fun saveStationEdits(
        expected: State, publisher: ContinueWatchingOwner, source: String, draft: LiveStationDraft, current: () -> Boolean,
    ): Boolean {
        if (!current() || !layoutCurrent(expected, publisher)) return false
        return try {
            val changes = mapOf(layoutSlot(expected, publisher, source) to draft.layout.encode(),
                viewerLayoutPrefix(expected, publisher) + "stations" to draft.choices.encode())
            synchronized(this) {
                if (!admitsLayout(expected, publisher, current) || !storage.writeStationChanges(changes)) return false
                if (!layoutCurrent(expected, publisher)) return false
                mutableState.value = state.value.copy(layoutRevision = expected.layoutRevision + 1)
                true
            }
        } catch (cancel: kotlinx.coroutines.CancellationException) {
            throw cancel
        } catch (_: Exception) {
            false
        }
    }

    internal fun saveChannelLayout(
        expected: State, publisher: ContinueWatchingOwner, source: String, layout: LiveChannelLayout, current: () -> Boolean,
    ): Boolean {
        if (!current() || !layoutCurrent(expected, publisher)) return false
        val slot = layoutSlot(expected, publisher, source)
        val encoded = layout.encode()
        return synchronized(this) {
            if (!admitsLayout(expected, publisher, current)) return false
            storage.write(slot, encoded)
            if (!layoutCurrent(expected, publisher)) return false
            mutableState.value = state.value.copy(layoutRevision = expected.layoutRevision + 1)
            true
        }
    }

    internal fun boardNumbers(
        expected: State, board: LiveStationBoard, current: () -> Boolean,
    ): LiveChannelNumbers.Lineup {
        val defaults = numbering(expected, board.allChannels, persist = !board.searchProjection, current = current)
        if (defaults.byKey.isEmpty() || !current()) return LiveChannelNumbers.Lineup()
        val scope = board.viewerScope
        val confirmed = confirmedNumbers?.takeIf { it.scope == scope && it.revision == expected.layoutRevision }
        val numbers = board.visibleNumbers(defaults, confirmed?.byKey)
        synchronized(this) {
            if (!current() || !isCurrent(expected) || expected.layoutRevision != state.value.layoutRevision)
                return LiveChannelNumbers.Lineup()
            if (!board.searchProjection && scope != null)
                confirmedNumbers = ConfirmedNumbers(scope, expected.layoutRevision, numbers.byKey)
        }
        return numbers
    }

    @Synchronized
    internal fun numbering(
        expected: State, channels: List<LiveGuideChannel>, persist: Boolean = true, current: () -> Boolean = { true },
    ): LiveChannelNumbers.Lineup = stationRead {
        fun admitted() = current() && isCurrent(expected) && expected.layoutRevision == state.value.layoutRevision &&
            storage.read(OWNER_KEY) == expected.ownerTag && current() && isCurrent(expected)
        if (!admitted()) return@stationRead null
        val slot = key(NUMBERS_KEY, expected.profileId)
        val previous = assignments ?: readNumbers(slot)
        val result = LiveChannelNumbers.lineup(channels, previous, mutableState.value.favourites)
        if (!admitted()) return@stationRead null
        if (persist) {
            if (previous != result.reserved) storage.write(slot, JSONObject(result.reserved).toString())
            assignments = result.reserved
        }
        result
    } ?: LiveChannelNumbers.Lineup()

    private fun readNumbers(slot: String): Map<String, Int> {
        val raw = storage.read(slot)?.takeIf { it.length <= 900_000 } ?: return emptyMap()
        val saved = try { JSONObject(raw) } catch (_: JSONException) { return emptyMap() }
        if (saved.length() > 9999) return emptyMap()
        val station = Regex("station[.][a-f0-9]{64}")
        return buildMap {
            for (id in saved.keys()) {
                val number = saved.opt(id) as? Int ?: continue
                if (number in 1..9999 && station.matches(id)) put(id, number)
            }
        }
    }

    fun isFavourite(key: String): Boolean = key in mutableState.value.favourites

    @Synchronized
    fun toggleFavourite(key: String, legacy: String? = null, expected: State? = null) {
        // A menu belongs to the viewer who opened it. Never rebind a delayed tap to the next account.
        val state = if (expected == null) {
            owned() ?: return
        } else {
            if (!isCurrent(expected)) return
            mutableState.value
        }
        val favourites = if (legacy != null && legacy in state.favourites) {
            state.favourites.filterNot { it == key || it == legacy }
        } else LiveTVLibraryPolicy.toggled(key, state.favourites)
        writeList(FAVOURITES_KEY, state.profileId, favourites)
        mutableState.value = state.copy(favourites = favourites)
    }

    /** Remembers a confirmed station on this device. */
    @Synchronized
    fun recordOpened(key: String, legacy: String? = null) {
        val state = owned() ?: return
        recordOpenedFor(state, key, legacy)
    }

    private fun recordOpenedFor(state: State, key: String, legacy: String?) {
        if (!state.historyEnabled) return
        val recents = LiveTVLibraryPolicy.opened(key, state.recents.filterNot { it == legacy })
        if (recents == state.recents) return
        writeList(RECENTS_KEY, state.profileId, recents)
        mutableState.value = state.copy(recents = recents)
    }

    @Synchronized
    internal fun recordOpened(expected: State, key: String, legacy: String? = null): Boolean {
        if (!isCurrent(expected) || !historyCurrent(expected) || !expected.historyEnabled) return false
        recordOpenedFor(mutableState.value, key, legacy)
        return isCurrent(expected)
    }

    fun hasReminder(channelKey: String, startMs: Long): Boolean =
        mutableState.value.reminders.any { LiveReminderPolicy.id(it.channelKey, it.startMs) == LiveReminderPolicy.id(channelKey, startMs) }

    @Synchronized
    internal fun isCurrent(expected: State): Boolean = expected.binding === mutableState.value.binding &&
        expected.ownerTag != null && expected.ownerTag == currentOwnerTag()

    /** Native scopes identify the account independently of the profile ID shared by all owners.
     * A local guest or overlay has no native account principal, but still needs confirmed device memory. */
    @Synchronized
    internal fun isCurrent(expected: State, publisher: ContinueWatchingOwner?): Boolean {
        if (publisher == null || publisher.profileId != expected.profileId ||
            expected.binding !== mutableState.value.binding) return false
        val confirmed = owner()?.takeIf { it.isNotBlank() } ?: return false
        if (publisher.usesEngineHistory || publisher.principal.startsWith("account.", ignoreCase = true)) {
            if (confirmed == "signed-out" || !publisher.principal.equals("account.$confirmed", ignoreCase = true)) return false
        }
        return expected.ownerTag == currentOwnerTag(confirmed) && confirmed == owner()
    }

    @Synchronized
    internal fun reconcile(
        expected: State, channel: LiveGuideChannel, programmes: List<LiveGuideProgramme>,
        nowMs: Long = System.currentTimeMillis(),
    ) {
        if (!isCurrent(expected)) return
        val state = mutableState.value
        val updated = LiveReminderPolicy.reconciled(state.reminders, channel, programmes, nowMs)
        if (updated != state.reminders && isCurrent(expected)) saveReminders(state, updated)
    }

    @Synchronized
    fun toggleReminder(reminder: LiveReminder, nowMs: Long = System.currentTimeMillis(), expected: State = mutableState.value): Boolean {
        if (!isCurrent(expected) || mutableState.value !== expected) return false
        val updated = LiveReminderPolicy.toggled(reminder, expected.reminders, nowMs)
        if (updated == LiveReminderPolicy.pruned(expected.reminders, nowMs)) return false
        saveReminders(expected, updated)
        return true
    }

    @Synchronized
    fun dismissReminder(reminder: LiveReminder) {
        val state = mutableState.value
        if (!isCurrent(state) || state.reminders.none { it === reminder }) return
        saveReminders(state, state.reminders.filter { it !== reminder })
    }

    fun dueReminders(nowMs: Long = System.currentTimeMillis()): List<LiveReminder> =
        LiveReminderPolicy.due(mutableState.value.reminders, nowMs)

    /**
     * Watch on a reminder's banner: the reminder's channel, found by [resolve] among the channels listed right now.
     * Only a channel that is found uses the reminder up; one that is not (its catalog is still loading, or its
     * add-on was removed) opens nothing and keeps the reminder.
     */
    @Synchronized
    fun <T : Any> watchReminder(reminder: LiveReminder, resolve: (String) -> T?): T? {
        val state = mutableState.value
        if (!isCurrent(state) || state.reminders.none { it === reminder }) return null
        val channel = resolve(reminder.channelKey) ?: return null
        if (!isCurrent(state) || mutableState.value !== state) return null
        dismissReminder(reminder)
        return channel
    }

    /** Revoke open fixture dialogs as well as all remembered publisher slots for this profile. */
    @Synchronized
    internal fun retireFixtures(account: String, profileId: String) {
        if (!retireFixtures(storage, account, profileId)) return
        val previous = mutableState.value
        if (previous.profileId == profileId && previous.ownerTag == ownerTag(account)) {
            mutableState.value = previous.copy(binding = Any(), recents = emptyList())
        }
    }

    /** A removed profile's favourites, recent channels and reminders go with it, saved and on screen. */
    @Synchronized
    fun forgetProfile(profileId: String, nowMs: Long = System.currentTimeMillis()) {
        forget(storage, profileId)
        if (mutableState.value.profileId == profileId) mutableState.value = load(profileId, nowMs)
    }

    private fun saveReminders(state: State, reminders: List<LiveReminder>) {
        storage.write(key(REMINDERS_KEY, state.profileId), reminders.takeIf { it.isNotEmpty() }?.let(LiveReminderPolicy::encode))
        mutableState.value = state.copy(reminders = reminders)
    }

    /** The confirmed owner's digest, or null while no owner is confirmed. */
    private fun currentOwnerTag(confirmed: String? = owner()): String? {
        val current = confirmed?.takeIf { it.isNotBlank() } ?: return null
        if (current != taggedOwner) {
            taggedDigest = ownerTag(current)
            taggedOwner = current
        }
        return taggedDigest
    }

    /**
     * The state to change, read again first when the owner changed since it was read, so a store that still holds
     * another owner's lists never writes them back. Null while no owner is confirmed: nothing is written then.
     */
    private fun owned(nowMs: Long = System.currentTimeMillis()): State? {
        val state = mutableState.value
        val tag = currentOwnerTag() ?: return null
        if (state.ownerTag == tag) return state
        return load(state.profileId, nowMs).also { mutableState.value = it }
    }

    private fun load(profileId: String, nowMs: Long): State {
        assignments = null
        confirmedNumbers = null
        val tag = currentOwnerTag() ?: return State(profileId)
        if (storage.read(OWNER_KEY) != tag) {
            // Another owner's memory (another account, or the signed-out device), or memory that names nobody: none
            // of it is this owner's to see or extend, so it goes before this owner's first use.
            storage.clear()
            storage.write(OWNER_KEY, tag)
        }
        val stored = LiveReminderPolicy.decode(storage.read(key(REMINDERS_KEY, profileId)))
        val reminders = LiveReminderPolicy.pruned(stored, nowMs)
        if (reminders.size != stored.size) {
            storage.write(key(REMINDERS_KEY, profileId), reminders.takeIf { it.isNotEmpty() }?.let(LiveReminderPolicy::encode))
        }
        val history = try { storage.read(layoutPrefix(profileId) + "history-off") == null }
            catch (_: ClassCastException) { false }
        return State(profileId, readList(FAVOURITES_KEY, profileId),
            if (history) readList(RECENTS_KEY, profileId) else emptyList(), reminders, tag, historyEnabled = history)
    }

    private fun readList(base: String, profileId: String): List<String> {
        val text = storage.read(key(base, profileId)) ?: return emptyList()
        return try {
            val array = JSONArray(text)
            (0 until array.length()).mapNotNull { array.optString(it).takeIf(String::isNotEmpty) }
        } catch (_: JSONException) {
            emptyList()
        }
    }

    private fun writeList(base: String, profileId: String, list: List<String>) {
        storage.write(key(base, profileId), list.takeIf { it.isNotEmpty() }?.let { JSONArray(it).toString() })
    }

    companion object {
        const val FAVOURITES_KEY = "vortx.live.favorites"
        const val RECENTS_KEY = "vortx.live.recents"
        const val REMINDERS_KEY = "vortx.live.reminders"
        const val NUMBERS_KEY = "vortx.live.numbers"
        /** The digest of the device owner the memory belongs to. */
        const val OWNER_KEY = "vortx.live.owner"
        const val DEFAULT_PROFILE = "default"
        private const val OWNER_TAG_CHARS = 16

        private fun key(base: String, profileId: String) = "$base.$profileId"
        private fun layoutPrefix(profileId: String) = "vortx.live.layout.${guideDigest(profileId)}."

        /** The owner the memory names: a digest of the owner, so no account id is ever stored. */
        internal fun ownerTag(owner: String): String =
            MessageDigest.getInstance("SHA-256").digest("live-tv-owner|$owner".toByteArray())
                .joinToString("") { "%02x".format(it) }.take(OWNER_TAG_CHARS)

        internal fun retainStationHistory(storage: LiveTVStorage, account: String, roster: Set<String>) {
            if (account.isBlank() || storage.read(OWNER_KEY) != ownerTag(account)) return
            val layouts = roster.mapTo(hashSetOf(), ::guideDigest)
            val prefix = "vortx.live.layout."
            storage.keys(prefix).filter {
                (it.endsWith(".hud") || it.endsWith(".viewing")) && it.removePrefix(prefix).substringBefore('.') !in layouts
            }
                .forEach { storage.write(it, null) }
            val recents = "$RECENTS_KEY."
            storage.keys(recents).filter { it.removePrefix(recents) !in roster }.forEach { storage.write(it, null) }
        }

        @Synchronized
        internal fun retainStationHistory(context: Context, account: String, roster: Set<String>) {
            val live = instance
            if (live == null) {
                retainStationHistory(SharedPreferencesLiveTVStorage(context), account, roster)
                return
            }
            synchronized(live) {
                retainStationHistory(live.storage, account, roster)
                val current = live.mutableState.value
                if (current.profileId !in roster && current.ownerTag == ownerTag(account)) {
                    live.mutableState.value = current.copy(binding = Any(), recents = emptyList())
                }
            }
        }

        private fun retireFixtures(storage: LiveTVStorage, account: String, profileId: String): Boolean {
            if (account.isBlank() || profileId.isBlank() || storage.read(OWNER_KEY) != ownerTag(account)) return false
            storage.write(key(RECENTS_KEY, profileId), null)
            storage.keys(layoutPrefix(profileId)).filter { it.endsWith(".fixtures") || it.endsWith(".guide") || it.endsWith(".hud") || it.endsWith(".viewing") }
                .forEach { storage.write(it, null) }
            return true
        }

        @Synchronized
        internal fun retireFixtures(context: Context, account: String, profileId: String) {
            if (account.isNotBlank() && SharedPreferencesLiveTVStorage(context).read(OWNER_KEY) == ownerTag(account))
                LiveRecordStore.retire(context.noBackupFilesDir, profileId)
            instance?.retireFixtures(account, profileId)
                ?: retireFixtures(SharedPreferencesLiveTVStorage(context), account, profileId)
        }

        /** Removes one profile's favourites, recent channels and reminders from [storage]. */
        fun forget(storage: LiveTVStorage, profileId: String) {
            val prefix = layoutPrefix(profileId)
            storage.keys(prefix).forEach { storage.write(it, null) }
            listOf(FAVOURITES_KEY, RECENTS_KEY, REMINDERS_KEY, NUMBERS_KEY).forEach { storage.write(key(it, profileId), null) }
        }

        /** A removed profile's Live TV memory goes with it, through the app's store when one is running. */
        fun forgetProfile(context: Context, profileId: String) {
            LiveRecordStore.retire(context.noBackupFilesDir, profileId)
            instance?.forgetProfile(profileId) ?: forget(SharedPreferencesLiveTVStorage(context), profileId)
        }

        @Volatile private var instance: LiveTVPreferences? = null

        /** The app's shared memory, following the active profile. */
        fun shared(context: Context): LiveTVPreferences = instance ?: synchronized(this) {
            instance ?: run {
                val store = ProfileStore.sharedOrNull()
                LiveTVPreferences(SharedPreferencesLiveTVStorage(context), store?.activeProfileId ?: DEFAULT_PROFILE).also { prefs ->
                    (context.applicationContext as? com.vortx.android.VortXApplication)?.let { app ->
                        prefs.liveLocks = app.liveLocks
                        prefs.publishedLocks = { viewer ->
                            (app.catalogRepository as? com.vortx.android.engine.NativeCatalogRepository)
                                ?.livePolicy(viewer) ?: LiveLockRules.denied
                        }
                    }
                    store?.addSwitchListener { prefs.bind(store.activeProfileId) }
                    instance = prefs
                }
            }
        }
    }
}
