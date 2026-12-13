package com.vortx.android.iptv

import android.content.Context
import android.view.KeyEvent
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

// The Live TV memory each profile keeps on this device: favourite channels, the last ten channels opened (and so
// the previous channel), and reminders for programmes in the guide. The same rules, limits and storage keys as
// Apple (LiveTVPreferences.swift) and the web (liveGuide.ts). Nothing here syncs: it lives in its own
// preferences file, which the settings backup does not list and Android backup and device transfer leave out.
// The owner profile has the same id in every account, so the memory also names the device owner it belongs to.

/** A channel's identity across the list, the guide and the memory: its type and id. */
object LiveChannelKey {
    fun make(type: String, id: String): String = "$type|$id"
}

val LiveGuideChannel.key: String get() = LiveChannelKey.make(type, id)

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
        return keys.mapNotNull { byKey[it] }
    }
}

/** Channel numbers: each channel's place in the list, from 1, until a service sends real numbers. */
object LiveChannelNumbers {
    fun numbers(channels: List<LiveGuideChannel>): Map<String, Int> {
        val result = LinkedHashMap<String, Int>()
        channels.forEachIndexed { index, channel -> result.putIfAbsent(channel.key, index + 1) }
        return result
    }

    fun channel(number: Int, channels: List<LiveGuideChannel>): LiveGuideChannel? = channels.getOrNull(number - 1)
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

    fun type(digit: Int, nowMs: Long, channelCount: Int): Pair<LiveChannelNumberEntry, Step> {
        if (digit !in 0..9) return this to Step.Waiting
        val next = LiveChannelNumberEntry((if (digits.length >= MAX_DIGITS) "" else digits) + digit, nowMs)
        val number = next.number ?: return next to Step.Waiting
        val ready = next.digits.length >= MAX_DIGITS || number.toLong() * 10 > channelCount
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
) {
    val id: String get() = LiveReminderPolicy.id(channelKey, startMs)
}

/**
 * Reminders show as a banner in the app from [LEAD_TIME_MS] before the programme starts until it ends. There is
 * no system notification, so no permission prompt. At most [LIMIT] are kept, the soonest first.
 */
object LiveReminderPolicy {
    const val LEAD_TIME_MS = 120_000L
    const val LIMIT = 50

    fun id(channelKey: String, startMs: Long): String = "$channelKey@${Math.floorDiv(startMs + 500, 1_000L)}"

    /** Only a programme that has not started yet can have a reminder. */
    fun canRemind(programme: LiveGuideProgramme, nowMs: Long): Boolean = programme.startMs > nowMs

    fun toggled(reminder: LiveReminder, list: List<LiveReminder>, nowMs: Long): List<LiveReminder> {
        val current = pruned(list, nowMs)
        if (current.any { it.id == reminder.id }) return current.filter { it.id != reminder.id }
        return (current + reminder).sortedBy { it.startMs }.take(LIMIT)
    }

    fun pruned(list: List<LiveReminder>, nowMs: Long): List<LiveReminder> = list.filter { it.endMs > nowMs }

    fun due(list: List<LiveReminder>, nowMs: Long): List<LiveReminder> =
        list.filter { it.startMs - LEAD_TIME_MS <= nowMs && nowMs < it.endMs }.sortedBy { it.startMs }

    /** When the next reminder falls due, so a screen can wake for it rather than poll. */
    fun nextWake(list: List<LiveReminder>, nowMs: Long): Long? =
        list.map { it.startMs - LEAD_TIME_MS }.filter { it > nowMs }.minOrNull()

    fun encode(list: List<LiveReminder>): String = JSONArray().also { array ->
        list.forEach {
            array.put(JSONObject().put("channel", it.channelKey).put("channelName", it.channelName).put("title", it.title)
                .put("start", Math.floorDiv(it.startMs + 500, 1_000L)).put("end", Math.floorDiv(it.endMs + 500, 1_000L)))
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
                LiveReminder(key, item.optString("channelName"), item.optString("title"),
                    Math.round(start * 1_000), Math.round(end * 1_000))
            }
        } catch (_: JSONException) {
            emptyList()
        }
    }
}

/** Where the memory is kept, so tests can use a map. */
interface LiveTVStorage {
    fun read(key: String): String?
    fun write(key: String, value: String?)

    /** Forgets everything kept here, for every profile. */
    fun clear()
}

/**
 * This device's own preferences file for Live TV. It is not in the settings backup, so it never syncs, and backup
 * and device transfer leave it out (`backup_rules.xml`, `data_extraction_rules.xml`).
 */
class SharedPreferencesLiveTVStorage(context: Context) : LiveTVStorage {
    private val prefs = context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    override fun read(key: String): String? = prefs.getString(key, null)

    override fun write(key: String, value: String?) {
        prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
    }

    override fun clear() {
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
    ) {
        val previousKey: String? get() = LiveTVLibraryPolicy.previous(recents)
        val reminderIds: Set<String> get() = reminders.mapTo(HashSet()) { it.id }
    }

    // The last owner's digest, so a check for a changed owner costs a string compare.
    private var taggedOwner: String? = null
    private var taggedDigest: String? = null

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
    fun refresh(nowMs: Long = System.currentTimeMillis()) = bind(mutableState.value.profileId, nowMs)

    fun isFavourite(key: String): Boolean = key in mutableState.value.favourites

    @Synchronized
    fun toggleFavourite(key: String) {
        val state = owned() ?: return
        val favourites = LiveTVLibraryPolicy.toggled(key, state.favourites)
        writeList(FAVOURITES_KEY, state.profileId, favourites)
        mutableState.value = state.copy(favourites = favourites)
    }

    /** Files a channel the viewer just opened in the recents. */
    @Synchronized
    fun recordOpened(key: String) {
        val state = owned() ?: return
        val recents = LiveTVLibraryPolicy.opened(key, state.recents)
        if (recents == state.recents) return
        writeList(RECENTS_KEY, state.profileId, recents)
        mutableState.value = state.copy(recents = recents)
    }

    fun hasReminder(channelKey: String, startMs: Long): Boolean =
        LiveReminderPolicy.id(channelKey, startMs) in mutableState.value.reminderIds

    @Synchronized
    fun toggleReminder(reminder: LiveReminder, nowMs: Long = System.currentTimeMillis()) {
        val state = owned(nowMs) ?: return
        saveReminders(state, LiveReminderPolicy.toggled(reminder, state.reminders, nowMs))
    }

    @Synchronized
    fun dismissReminder(reminder: LiveReminder) {
        val state = owned() ?: return
        saveReminders(state, state.reminders.filter { it.id != reminder.id })
    }

    fun dueReminders(nowMs: Long = System.currentTimeMillis()): List<LiveReminder> =
        LiveReminderPolicy.due(mutableState.value.reminders, nowMs)

    /**
     * Watch on a reminder's banner: the reminder's channel, found by [resolve] among the channels listed right now.
     * Only a channel that is found uses the reminder up; one that is not (its catalog is still loading, or its
     * add-on was removed) opens nothing and keeps the reminder.
     */
    fun <T : Any> watchReminder(reminder: LiveReminder, resolve: (String) -> T?): T? {
        val channel = resolve(reminder.channelKey) ?: return null
        dismissReminder(reminder)
        return channel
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
    private fun currentOwnerTag(): String? {
        val current = owner()?.takeIf { it.isNotBlank() } ?: return null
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
        return State(profileId, readList(FAVOURITES_KEY, profileId), readList(RECENTS_KEY, profileId), reminders, tag)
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
        /** The digest of the device owner the memory belongs to. */
        const val OWNER_KEY = "vortx.live.owner"
        const val DEFAULT_PROFILE = "default"
        private const val OWNER_TAG_CHARS = 16

        private fun key(base: String, profileId: String) = "$base.$profileId"

        /** The owner the memory names: a digest of the owner, so no account id is ever stored. */
        internal fun ownerTag(owner: String): String =
            MessageDigest.getInstance("SHA-256").digest("live-tv-owner|$owner".toByteArray())
                .joinToString("") { "%02x".format(it) }.take(OWNER_TAG_CHARS)

        /** Removes one profile's favourites, recent channels and reminders from [storage]. */
        fun forget(storage: LiveTVStorage, profileId: String) {
            listOf(FAVOURITES_KEY, RECENTS_KEY, REMINDERS_KEY).forEach { storage.write(key(it, profileId), null) }
        }

        /** A removed profile's Live TV memory goes with it, through the app's store when one is running. */
        fun forgetProfile(context: Context, profileId: String) {
            instance?.forgetProfile(profileId) ?: forget(SharedPreferencesLiveTVStorage(context), profileId)
        }

        @Volatile private var instance: LiveTVPreferences? = null

        /** The app's shared memory, following the active profile. */
        fun shared(context: Context): LiveTVPreferences = instance ?: synchronized(this) {
            instance ?: run {
                val store = ProfileStore.sharedOrNull()
                LiveTVPreferences(SharedPreferencesLiveTVStorage(context), store?.activeProfileId ?: DEFAULT_PROFILE).also { prefs ->
                    store?.addSwitchListener { prefs.bind(store.activeProfileId) }
                    instance = prefs
                }
            }
        }
    }
}
