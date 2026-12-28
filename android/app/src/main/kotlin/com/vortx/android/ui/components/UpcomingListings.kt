package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.home.ReleaseEvent
import com.vortx.android.iptv.GuideEdits
import com.vortx.android.iptv.LiveBackupChoice
import com.vortx.android.iptv.LiveBackupIndex
import com.vortx.android.iptv.LiveChannelVisit
import com.vortx.android.iptv.LiveGuideProgramme
import com.vortx.android.iptv.LiveReminder
import com.vortx.android.iptv.LiveReminderPolicy
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.ReleaseProgrammes
import com.vortx.android.iptv.guideTime
import com.vortx.android.iptv.key
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXTheme
import java.text.DateFormat
import java.time.Instant
import java.time.ZoneId
import java.util.TimeZone
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

/** Keep the exact original Live publication. This does not retain a loader or a Compose scope. */
internal class UpcomingGuide private constructor(
    val model: LiveViewModel, val viewer: FixtureViewer, val live: LiveTVPreferences,
    val memory: LiveTVPreferences.State, val rows: UiState.Success<List<Catalog>>, private val protection: Any?,
) {
    val programmes = ReleaseProgrammes()
    private val revision = live.guideChanges.value
    fun current() = viewer.active() && live.guideChanges.value == revision && live.liveLocks?.changes?.value === protection &&
        live.layoutCurrent(memory, viewer.publisher) && model.isCurrentBoard(rows, viewer.publisher, memory.profileId)

    companion object {
        fun capture(model: LiveViewModel, viewer: FixtureViewer, live: LiveTVPreferences, memory: LiveTVPreferences.State,
                    current: () -> Boolean): UpcomingGuide? {
            val publication = model.state.value as? UiState.Success ?: return null
            return UpcomingGuide(model, viewer, live, memory, publication, live.liveLocks?.changes?.value)
                .takeIf { current() && it.current() }
        }
    }
}

/** Force an exclusive station visit even when only one installed playlist currently carries this ID. */
internal fun calendarVisit(
    model: LiveViewModel, item: MetaItem, key: String, generation: Long, live: LiveTVPreferences, profiles: ProfileStore?,
): LiveChannelVisit? {
    val visit = model.channelVisit(item, generation, key) ?: return null
    val memory = live.state.value
    val access = liveBackupAccess(visit.owner, profiles)
    val locks = live.liveLocks?.changes?.value
    val selected = visit.linkedRoute(generation, visit.station.channel.stationKey) {
        access() && live.layoutCurrent(memory, visit.owner) && live.liveLocks?.changes?.value === locks
    }
    return selected.takeIf { it.current() && it.station.exclusive && it.selectionFor(generation, item) != null }
}

internal class UpcomingListings(
    private val guide: UpcomingGuide, private val snapshot: AddonManagementSnapshot,
    private val index: LiveBackupIndex, private val state: LiveTVPreferences.State, private val edits: GuideEdits,
    private val access: UpcomingAccess, private val editable: Boolean,
    private val open: (LiveViewModel, MetaItem, String) -> Unit, private val current: () -> Boolean,
) {
    fun choices(event: ReleaseEvent, zone: ZoneId, now: Long, preferred: String?) =
        if (!active() || !access.admits(event)) emptyList() else index.choices.flatMap { choice ->
            guide.programmes.matches(guide, choice.listing.channel, event, zone, now, edits).map { choice to it }
        }.sortedWith(compareBy({ it.first.key != preferred }, { it.second.startMs }))

    private fun active() = current() && guide.current() && guide.live.state.value === state && snapshot.publishIfCurrent {}

    fun canRemember() = editable && active() &&
        guide.live.liveLocks?.read(guide.viewer.publisher.accountSlot)?.rules?.permitsGuideEdit(throughSettings = false) == true

    fun allowed(event: ReleaseEvent, choice: LiveBackupChoice, show: LiveGuideProgramme, zone: ZoneId): Boolean =
        active() && access.admits(event) && index.get(choice.key) === choice && ZoneId.systemDefault() == zone &&
            guide.programmes.matches(guide, choice.listing.channel, event, zone, System.currentTimeMillis(), edits).any { it === show }

    fun watch(event: ReleaseEvent, choice: LiveBackupChoice, show: LiveGuideProgramme, zone: ZoneId) {
        if (allowed(event, choice, show, zone) && show.isOn(System.currentTimeMillis()))
            open(guide.model, choice.listing.item, choice.listing.channel.key)
    }

    fun reminder(choice: LiveBackupChoice, show: LiveGuideProgramme): Boolean? {
        val key = state.reminderKey(choice.listing.channel, show)
        return state.reminded(key, show).takeIf { state.canToggle(key, show) }
    }

    fun toggle(event: ReleaseEvent, choice: LiveBackupChoice, show: LiveGuideProgramme, zone: ZoneId): Boolean {
        if (!allowed(event, choice, show, zone) || reminder(choice, show) == null) return false
        val now = System.currentTimeMillis()
        val channel = choice.listing.channel
        val key = state.reminderKey(channel, show)
        if (!LiveReminderPolicy.canRemind(show, now)) return false
        return guide.live.toggleReminder(LiveReminder(key, channel.name, show.title, show.startMs, show.endMs,
            show.occurrence, channel.stationKey), now, state)
    }
}

@Composable
internal fun rememberUpcomingListings(
    access: UpcomingAccess, open: ((LiveViewModel, MetaItem, String) -> Unit)?,
): UpcomingListings? {
    open ?: return null
    val retained = guideSource() ?: return null
    val guide = retained.releaseGuide ?: return null
    val model = guide.model
    val owner = model.boardOwner.collectAsStateWithLifecycle().value ?: return null
    val rows by model.state.collectAsStateWithLifecycle()
    val live = guide.live
    val state = live.state.collectAsStateWithLifecycle().value
    val revision = live.guideChanges.collectAsStateWithLifecycle().value
    val locks = live.liveLocks?.changes?.collectAsStateWithLifecycle()?.value
    if (guide.viewer.publisher != access.feed.owner || owner != access.feed.owner || rows !== guide.rows ||
        !model.ownsGuide(access.repo) || !guide.current()) return null
    fun current() = retained.live === model && retained.releaseGuide === guide && guide.current() && access.current() &&
        live.liveLocks?.changes?.value === locks && live.guideChanges.value == revision && live.state.value === state
    val board = rememberLiveBoard(guide.rows.data, live, state, owner, ::current) ?: return null
    if (board === unreadableLiveBoard || board.locks.unavailable || board.incompleteLocks || !current()) return null
    val sources = key(board, access, guide, state, revision) {
        produceState<Triple<AddonManagementSnapshot, LiveBackupIndex, GuideEdits>?>(null) {
            value = try {
                withContext(Dispatchers.IO) {
                    val edits = live.guideEdits(state, owner) { isActive && current() } ?: return@withContext null
                    val index = model.localIndex(board, guide.rows, owner) { isActive && current() } ?: return@withContext null
                    Triple(index.first, index.second, edits)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) { null }
        }.value
    } ?: return null
    return UpcomingListings(guide, sources.first, sources.second, state, sources.third, access,
        board.locks.permitsGuideEdit(throughSettings = false), open, ::current)
}

@Composable
internal fun UpcomingProgrammeControls(
    event: ReleaseEvent, tv: Boolean, zone: ZoneId, now: Instant, listings: UpcomingListings,
    preferred: String?, remember: (String?, () -> Boolean) -> Unit, failed: () -> Unit,
) {
    val clock = DateFormat.getTimeInstance(DateFormat.SHORT).apply { timeZone = TimeZone.getTimeZone(zone) }
    for ((choice, show) in listings.choices(event, zone, now.toEpochMilli(), preferred)) {
        val channel = choice.listing.channel
        val selected = choice.key == preferred
        val canChange = { listings.canRemember() && listings.allowed(event, choice, show, zone) }
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.upcoming_guide, guideStationText(channel), choice.playlist,
                show.guideTime(clock)), style = VortXTheme.type.cardTitle)
            Text(guideProgrammeText(channel, show), style = VortXTheme.type.body)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                if (show.isOn(now.toEpochMilli())) {
                    GuideEditorControl(tv, stringResource(R.string.live_guide_watch)) { listings.watch(event, choice, show, zone) }
                } else if (LiveReminderPolicy.canRemind(show, now.toEpochMilli())) {
                    listings.reminder(choice, show)?.let { set ->
                        GuideEditorControl(tv, stringResource(if (set) R.string.upcoming_programme_cancel
                            else R.string.upcoming_programme_reminder), selected = set) {
                            if (!listings.toggle(event, choice, show, zone)) failed()
                        }
                    }
                }
                if (listings.canRemember()) {
                    GuideEditorControl(tv, stringResource(if (selected) R.string.upcoming_forget else R.string.upcoming_station),
                        selected = selected) { if (canChange()) remember(if (selected) null else choice.key, canChange) }
                }
            }
        }
    }
}
