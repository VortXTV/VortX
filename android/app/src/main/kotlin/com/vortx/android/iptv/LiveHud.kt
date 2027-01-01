package com.vortx.android.iptv

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.Playable
import com.vortx.android.player.LiveStationTuning
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.VideoScaleMode
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** Keep a digest of the displayed station too. Providers can recycle a station ID in place. */
internal fun LiveGuideChannel.hudIdentity(): String {
    val art = logo.orEmpty()
    return guideDigest("$stationKey:${name.length}:$name${art.length}:$art:${providerNumbers.sorted()}")
}

/** Small local, viewer-bound store. The existing Live list still owns order and eligibility. */
internal data class LiveHudMemory(
    val recent: List<String> = emptyList(), val settings: Map<String, LiveStationTuning> = emptyMap(),
) {
    init {
        require(recent.size <= LiveTVLibraryPolicy.RECENT_LIMIT && recent.distinct().size == recent.size &&
            settings.size <= LIMIT && recent.all(digest::matches) && settings.keys.all(digest::matches))
    }

    fun opened(identity: String) = copy(recent = LiveTVLibraryPolicy.opened(identity, recent))

    fun updated(identity: String, value: LiveStationTuning): LiveHudMemory {
        val next = (settings - identity).toMutableMap()
        if (value != LiveStationTuning()) next[identity] = value
        if (next.size > LIMIT) next.remove(next.keys.first())
        return copy(settings = next)
    }

    fun choices(board: LiveStationBoard, index: LiveBackupIndex, keys: List<String>, current: LiveGuideChannel) =
        board.saved(keys.take(LiveTVLibraryPolicy.RECENT_LIMIT).filter { it.startsWith("station.") })
            .mapNotNull { row -> index.get(row.channel.stationKey) }
            .filter { it.key != current.stationKey && it.listing.channel.hudIdentity() in recent }
            .take(LiveTVLibraryPolicy.RECENT_LIMIT - 1)

    fun encode(): String? {
        if (settings.isEmpty() && recent.isEmpty()) return null
        val entries = JSONArray()
        for ((id, choice) in settings) {
            entries.put(JSONObject().put("id", id).put("audio", choice.audio?.language)
                .put("role", choice.audio?.role?.name).put("delay", choice.delayMs).put("fit", choice.fit?.name))
        }
        return JSONObject().put("version", 1).put("recent", JSONArray(recent)).put("choices", entries).toString()
    }

    companion object {
        private const val LIMIT = 128
        private val digest = Regex("[a-f0-9]{64}")

        fun decode(text: String?): LiveHudMemory? {
            if (text == null) return LiveHudMemory()
            if (text.length > 48_000) return null
            return try {
                val obj = JSONObject(text)
                if (obj.opt("version") != 1) return null
                val recent = obj.getJSONArray("recent")
                val choices = obj.getJSONArray("choices")
                if (choices.length() > LIMIT || recent.length() > LiveTVLibraryPolicy.RECENT_LIMIT) return null
                val settings = linkedMapOf<String, LiveStationTuning>()
                for (i in 0 until choices.length()) {
                    val row = choices.getJSONObject(i)
                    val id = row.opt("id") as? String ?: return null
                    if (id in settings || row.has("audio") != row.has("role")) return null
                    val audio = if (row.has("audio")) PlaybackAudioIntent(row.getString("audio"),
                        PlaybackAudioIntent.Role.valueOf(row.getString("role"))) else null
                    val delay = if (row.has("delay")) row.opt("delay") as? Int ?: return null else null
                    val fit = if (row.has("fit")) VideoScaleMode.valueOf(row.getString("fit")) else null
                    settings[id] = LiveStationTuning(audio, delay, fit)
                }
                LiveHudMemory(List(recent.length()) { recent.getString(it) }, settings)
            } catch (_: JSONException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
        }
    }
}

internal class LiveHudView(
    val route: LiveHudRoute, val playable: Playable, val station: LiveGuideChannel,
    val recents: List<LiveBackupChoice>, val saved: LiveStationTuning, private val installed: AddonManagementSnapshot,
) {
    fun current() = route.current(playable) && installed.publishIfCurrent {} && route.current(playable)
    fun retained() = route.retained() && installed.publishIfCurrent {} && route.retained()
    fun programme(now: Long) = playable.liveProgramme?.hudPreview(station, playable, now)
    fun save(choice: LiveStationTuning) = current() && route.save(this, choice)
}

/** A view is a short-lived projection of one actual Live selection. It grants no playback authority. */
internal class LiveHudRoute(
    private val visit: LiveChannelVisit, private val board: LiveStationBoard,
    private val live: LiveTVPreferences, private val original: LiveTVPreferences.State,
    private val access: () -> Boolean, private val mounted: () -> Boolean,
    private val entryRevision: Long = original.historyRevision,
    private val open: (LiveChannelVisit) -> Unit,
) {
    private val selected = visit.station.channel
    val owner = visit.owner
    private val visible = board.byKey[selected.key]?.channel

    val historyEnabled get() = original.historyEnabled
    val canRemember get() = historyEnabled && entryRevision == original.historyRevision

    // On exit the player may already be gone. The viewer, locks and installation must still
    // authorize the completed intervals before the last local checkpoint can be retained.
    fun retained() = canRemember && access() && visit.current() && live.historyCurrent(original) &&
        live.layoutCurrent(original, owner) && live.liveLocks?.read(owner.accountSlot)?.rules === board.locks

    fun setHistory(view: LiveHudView, enabled: Boolean) =
        view.route === this && view.current() && live.setChannelHistory(original, owner, enabled) { current(view.playable) }

    fun current(playable: Playable) = visible != null && access() && mounted() && visit.current() &&
        live.historyCurrent(original) &&
        live.layoutCurrent(original, owner) && playable.privateSession == null && playable.playbackContext != null &&
        playable.isGuideChannel(visit.item, owner) && playable.providerIsCurrent() &&
        playable.liveProgramme?.hudBound(visible, playable) != false

    fun rememberRecent(view: LiveHudView) {
        if (!canRemember || view.route !== this || !view.current()) return
        val station = visible ?: return
        live.changeHud(original, owner, { current(view.playable) }) { it.opened(station.hudIdentity()) }
    }

    // Do not build the full channel and backup index ahead of first audio. Most
    // stations have no override, in which case there is no installation lookup either.
    suspend fun initialDelay(playable: Playable): LiveHudView? = withContext(Dispatchers.Default) {
        val station = visible ?: return@withContext null
        if (!canRemember || !current(playable) || station.guideIdentityDisputed) return@withContext null
        val choice = live.hud(original, owner) { current(playable) }?.settings?.get(station.hudIdentity())
            ?.takeIf { it.delayMs != null } ?: return@withContext null
        val snapshot = visit.vm.tuningInstallation(visit) ?: return@withContext null
        currentCoroutineContext().ensureActive()
        LiveHudView(this@LiveHudRoute, playable, station, emptyList(), choice, snapshot).takeIf { it.current() }
    }

    suspend fun read(playable: Playable): LiveHudView? = withContext(Dispatchers.Default) {
        val station = visible ?: return@withContext null
        if (!current(playable)) return@withContext null
        val (snapshot, index) = visit.vm.localIndex(board, visit.board, owner) { current(playable) }
            ?: return@withContext null
        val allowed = snapshot.addons.filter(LiveRecordRights::viewingInstallation).mapTo(mutableSetOf()) { it.transportUrl }
        if (station.addonBase !in allowed || index.get(station.stationKey)?.listing?.channel != station ||
            !visit.vm.admitsChannel(visit, visit.item)) return@withContext null
        val memory = if (canRemember) live.hud(original, owner) { current(playable) } ?: return@withContext null
            else LiveHudMemory()
        val options = memory.choices(board, index, live.state.value.recents, station)
            .filter { it.listing.channel.addonBase in allowed }
        val saved = memory.settings[station.hudIdentity()] ?: LiveStationTuning()
        currentCoroutineContext().ensureActive()
        LiveHudView(this@LiveHudRoute, playable, station, options, saved, snapshot).takeIf { it.current() }
    }

    fun save(view: LiveHudView, choice: LiveStationTuning) =
        canRemember && view.route === this && view.current() && visit.vm.admitsChannel(visit, visit.item) &&
            live.changeHud(original, owner, { current(view.playable) }) { it.updated(view.station.hudIdentity(), choice) }

    /** Only a deliberate press reaches this method. Resolve again after every suspension, then close
     * the old player before navigating to the selected list's normal source picker. */
    suspend fun switch(
        offered: LiveHudView, choice: LiveBackupChoice, current: () -> Boolean, exit: () -> Unit,
    ): Boolean {
        fun valid() = current() && offered.current()
        if (offered.route !== this || choice !in offered.recents || !valid()) return false
        val fresh = read(offered.playable) ?: return false
        val row = fresh.recents.singleOrNull { it.key == choice.key }?.listing ?: return false
        if (row.item !== choice.listing.item || !valid() || !fresh.current()) return false
        val next = visit.vm.channelVisit(row.item, visit.generation, row.channel.key) ?: return false
        if (next.board !== visit.board || next.owner != owner || !visit.vm.admitsChannel(next, row.item)) return false
        val permission = access
        val prefs = live
        val binding = original
        val target = next.linkedRoute(visit.generation, row.channel.stationKey) {
            permission() && prefs.backupRouteCurrent(binding)
        }
        currentCoroutineContext().ensureActive()
        if (!target.current() || !valid() || !fresh.current()) return false
        exit()
        if (!target.current() || !visit.current() || !prefs.historyCurrent(binding)) return false
        open(target)
        return true
    }
}
