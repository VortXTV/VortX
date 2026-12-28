package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.model.Catalog
import com.vortx.android.iptv.key
import com.vortx.android.iptv.legacyKey
import com.vortx.android.iptv.LiveChannelVisit
import com.vortx.android.iptv.LiveHudRoute
import com.vortx.android.iptv.LiveBackupMenu
import com.vortx.android.iptv.LivePlayerChannel
import com.vortx.android.iptv.LivePlayerChannels
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.isGuideChannel
import com.vortx.android.iptv.liveNeighbours
import com.vortx.android.model.Playable
import com.vortx.android.profile.ProfileStore
import com.vortx.android.iptv.LiveChannelKeys
import com.vortx.android.iptv.LiveChannelNumberEntry
import com.vortx.android.iptv.LiveChannelNumbers
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveGuideProgramme
import com.vortx.android.iptv.LiveReminder
import com.vortx.android.iptv.LiveReminderPolicy
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.theme.VortXTheme
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

// Live TV controls shared by the phone and Android TV list and guide screens: the profile's Live TV memory as
// Compose state, the typed channel number, the reminder banner's body, and the channel menu with the same choices
// as TalkBack actions. The rules live in iptv/LiveTVPreferences.kt.

/** A control captured before the Live board was replaced must not act on its replacement. */
internal val LocalLiveBoardCurrent = compositionLocalOf<() -> Boolean> { { false } }

internal val LocalLiveStationBoard = compositionLocalOf<LiveStationBoard?> { null }

internal val unreadableLiveBoard = LiveStationBoard(emptyList())

/** Do not flash the unfiltered lineup or carry a previous viewer's projection through a refresh. */
@Composable
internal fun rememberLiveBoard(
    catalogs: List<Catalog>, live: LiveTVPreferences, expected: LiveTVPreferences.State,
    publisher: ContinueWatchingOwner, current: () -> Boolean, searchProjection: Boolean = false,
): LiveStationBoard? {
    val protection = live.liveLocks?.changes?.collectAsStateWithLifecycle()?.value
    val result = remember(catalogs, live, publisher, expected.binding, expected.layoutRevision, searchProjection, protection) {
        mutableStateOf<LiveStationBoard?>(null)
    }
    LaunchedEffect(result) {
        val board = withContext(Dispatchers.Default) {
            live.stationBoard(catalogs, expected, publisher, searchProjection) { isActive && current() }
        }
        if (current() && live.layoutCurrent(expected, publisher)) result.value = board ?: unreadableLiveBoard
    }
    return result.value.takeIf { live.liveLocks?.changes?.value === protection && current() }
}

/** The app's Live TV memory, which follows the active profile. */
@Composable
fun rememberLiveTVPreferences(publisher: ContinueWatchingOwner? = null): LiveTVPreferences {
    val context = LocalContext.current.applicationContext
    // Read again on every Live screen: the device owner may have changed (another account, or a sign-out) since
    // the memory was read, and another owner's lists must not show.
    val live = remember { LiveTVPreferences.shared(context).also { it.refresh() } }
    // Either the catalogue or the confirmed account can change first, even with an identical profile ID.
    val session = (context as? VortXApplication)?.syncManager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()?.value
    LaunchedEffect(live, publisher, session) { live.refresh() }
    return live
}

/** Keep the mounted player's original owner and line-up. Never fetch a channel to populate the menu. */
@Composable
internal fun playerChannelSteps(
    visit: LiveChannelVisit?,
    detail: MetaItem?,
    playable: Playable,
    owner: ContinueWatchingOwner?,
    profiles: ProfileStore?,
    onRoute: (Long) -> Boolean,
    ownsMount: () -> Boolean,
    liveBackups: LiveBackupMenu? = null,
    openRecent: (LiveChannelVisit) -> Unit,
    open: (LiveViewModel, MetaItem) -> Unit,
): LivePlayerChannels? {
    if (visit == null || detail == null || profiles == null || !playable.isGuideChannel(detail, visit.owner) ||
        visit.owner != owner || visit.item.id != detail.id || visit.item.type != detail.type) return null
    val board by visit.vm.state.collectAsStateWithLifecycle()
    if (board !== visit.board) return null
    val live = rememberLiveTVPreferences()
    val memory by live.state.collectAsStateWithLifecycle()
    val original = remember(visit) { memory }
    if (memory.binding !== original.binding || memory.layoutRevision != original.layoutRevision) return null
    val profile = profiles.active ?: return null
    val access = profiles.preparedPlaybackAccess ?: return null
    fun eligible() = profiles.preparedPlaybackAccess === access && !profile.isKids && profiles.active == profile &&
        profile.id == visit.owner.profileId && original.profileId == profile.id && live.layoutCurrent(original, visit.owner) &&
        onRoute(visit.generation)
    if (!eligible()) return null
    val stations = rememberLiveBoard(visit.board.data, live, original, visit.owner, visit.current, visit.vm.searchProjection) ?: return null
    if (visit.station.channel.key !in stations.byKey) return null
    var neighbours by remember(visit, stations) { mutableStateOf(emptyList<Pair<Boolean, MetaItem>>()) }
    LaunchedEffect(visit, stations) {
        val steps = withContext(Dispatchers.Default) { liveNeighbours(visit.board.data, visit.item, stations) }
        if (eligible() && visit.current()) neighbours = steps
    }
    val steps = neighbours.map { (forward, item) ->
        val station = stations.byKey[com.vortx.android.iptv.LiveChannelKey.make(item.type.id, item.id)]
        LivePlayerChannel(forward, station?.let { guideStationText(it.channel) } ?: item.name, visit.item) { exit ->
            if (eligible() && ownsMount() && visit.vm.admitsChannel(visit, item) && eligible() && ownsMount()) {
                exit()
                if (eligible() && visit.current() && eligible()) open(visit.vm, item)
            }
        }
    }
    val latestOpen by rememberUpdatedState(openRecent)
    val onPlayer by rememberUpdatedState { eligible() && ownsMount() }
    val hudAccess = rememberLiveHudAccess(visit.owner, profiles)
    val hud = remember(visit, stations, hudAccess, memory.historyRevision) {
        if (hudAccess == null) null else LiveHudRoute(visit, stations, live, memory, hudAccess,
            { onPlayer() }, original.historyRevision) { next -> if (eligible() && next.current()) latestOpen(next) }
    }
    return LivePlayerChannels(visit, steps, live, original, liveBackups, hud) { eligible() && ownsMount() }
}

/** Retire outstanding schedule reads with the station list or viewer that issued them. */
@Composable
internal fun rememberLiveGuideLoader(
    channels: List<LiveGuideChannel>, live: LiveTVPreferences, state: LiveTVPreferences.State,
): LiveGuideLoader = androidx.compose.runtime.key(channels, live, state.binding) {
    val scope = rememberCoroutineScope()
    val boardCurrent = LocalLiveBoardCurrent.current
    val board = LocalLiveStationBoard.current
    val retained = guideSource()
    val model = LocalLiveRecordViewModel.current
    val viewer = LocalFixtureViewer.current
    remember(board) {
        val upcoming = if (retained != null && model != null && viewer != null && board != null)
            UpcomingGuide.capture(model, viewer, live, state, boardCurrent) else null
        LiveGuideLoader(scope, current = { live.isCurrent(state) && (board == null || boardCurrent()) }, onLoaded = { channel, programmes ->
            live.reconcile(state, channel, programmes)
        }).also { loader ->
            if (upcoming != null && retained != null) loader.releaseSink = { channel, rows ->
                if (retained.live === model && upcoming.current() && boardCurrent()) {
                    retained.releaseGuide = upcoming
                    upcoming.programmes.update(upcoming, channel, rows, System.currentTimeMillis())
                }
            }
        }
    }
}

/** Digits typed on a remote's number keys, and the channel they open after a pause (or at once when unambiguous). */
@Stable
class LiveNumberInput internal constructor(private val numbers: LiveChannelNumbers.Lineup) {
    var entry by mutableStateOf(LiveChannelNumberEntry())
        private set
    var missing by mutableStateOf<Int?>(null)
        private set
    internal var open: (LiveGuideChannel) -> Unit = {}

    val isShowing: Boolean get() = entry.isActive || missing != null

    /** The channel the digits so far would open, for the on-screen preview. */
    val preview: LiveGuideChannel? get() = entry.number?.let { numbers.byNumber[it] }

    /** Handles a key; true when it was a number key. */
    fun onKey(keyCode: Int): Boolean {
        val digit = LiveChannelKeys.digit(keyCode) ?: return false
        missing = null
        val (next, step) = entry.type(digit, System.currentTimeMillis(), numbers.byKey.size, numbers.prefixes)
        entry = next
        if (step is LiveChannelNumberEntry.Step.Ready) commit()
        return true
    }

    fun commit() {
        val number = entry.number
        entry = LiveChannelNumberEntry()
        if (number == null) return
        val channel = numbers.byNumber[number]
        if (channel != null) open(channel) else missing = number
    }

    fun cancel() {
        entry = LiveChannelNumberEntry()
        missing = null
    }

    internal fun clearMissing() {
        missing = null
    }
}

@Composable
internal fun rememberLiveNumbers(
    channels: List<LiveGuideChannel>, live: LiveTVPreferences, state: LiveTVPreferences.State, current: () -> Boolean,
    board: LiveStationBoard? = LocalLiveStationBoard.current,
): LiveChannelNumbers.Lineup {
    val result = remember(live, state.binding, channels, board) { mutableStateOf(LiveChannelNumbers.Lineup()) }
    LaunchedEffect(result) {
        if (current() && live.isCurrent(state)) {
            val numbers = withContext(Dispatchers.Default) {
                if (board != null) live.boardNumbers(state, board) { isActive && current() }
                else live.numbering(state, channels) { isActive && current() }
            }
            if (current() && live.isCurrent(state)) result.value = numbers
        }
    }
    return result.value
}

@Composable
fun rememberLiveNumberInput(numbers: LiveChannelNumbers.Lineup, open: (LiveGuideChannel) -> Unit): LiveNumberInput {
    val input = remember(numbers) { LiveNumberInput(numbers) }
    SideEffect { input.open = open }
    LaunchedEffect(input, input.entry) {
        if (input.entry.isActive) {
            delay(LiveChannelNumberEntry.TIMEOUT_MS)
            input.commit()
        }
    }
    LaunchedEffect(input, input.missing) {
        if (input.missing != null) {
            delay(MISSING_NUMBER_MS)
            input.clearMissing()
        }
    }
    return input
}

/** The typed number in the corner: the digits, and the channel they open or that no channel has that number. */
@Composable
fun LiveNumberOverlay(input: LiveNumberInput, modifier: Modifier = Modifier) {
    if (!input.isShowing) return
    val colors = VortXTheme.colors
    val missing = input.missing
    val caption = when {
        missing != null -> stringResource(R.string.live_no_channel, missing)
        input.preview != null -> input.preview?.let { guideStationText(it) }.orEmpty()
        else -> stringResource(R.string.live_channel_number)
    }
    Column(
        modifier = modifier
            .clip(RoundedCornerShape(16.dp))
            .background(colors.control)
            .padding(horizontal = 20.dp, vertical = 12.dp)
            .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Assertive },
        horizontalAlignment = Alignment.End,
    ) {
        Text(input.entry.digits.ifEmpty { missing?.toString().orEmpty() },
            style = VortXTheme.type.screenTitle.copy(fontSize = 40.sp, fontWeight = FontWeight.Bold, color = colors.textPrimary))
        Text(caption, style = VortXTheme.type.label.copy(color = colors.textSecondary), maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** The first reminder that is due now, rechecked every 15 seconds while the screen is up. */
@Composable
fun rememberDueReminder(live: LiveTVPreferences): Pair<LiveReminder, Long>? {
    val state by live.state.collectAsStateWithLifecycle()
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(Unit) {
        while (true) {
            now = System.currentTimeMillis()
            live.refresh(now)
            delay(BANNER_TICK_MS)
        }
    }
    if (!live.isCurrent(state)) return null
    val board = LocalLiveStationBoard.current
    val reminder = LiveReminderPolicy.due(state.reminders, now).firstOrNull { board?.showsReminder(it) != false } ?: return null
    return reminder to now
}

/**
 * The banner for a reminded programme, from two minutes before it starts until it ends. In-app only, so no
 * notification permission. TalkBack reads it once as it appears; [actions] holds the Watch and Dismiss buttons.
 * [available] says whether the channel is listed right now (its catalog may still be loading, or its add-on was
 * removed): when it is not, the banner says so and the screen offers only Dismiss.
 */
@Composable
fun LiveReminderBanner(
    reminder: LiveReminder,
    nowMs: Long,
    modifier: Modifier = Modifier,
    available: Boolean = true,
    actions: @Composable RowScope.() -> Unit,
) {
    val board = LocalLiveStationBoard.current
    val channelName = if (board == null) reminder.channelName else board.reminderChannelName(reminder) ?: return
    val colors = VortXTheme.colors
    val time = remember(reminder.startMs) { DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(reminder.startMs)) }
    Row(
        modifier = modifier
            .clip(RoundedCornerShape(16.dp))
            .background(colors.control)
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(Icons.Filled.Notifications, contentDescription = null, tint = colors.accentBright, modifier = Modifier.size(24.dp))
        Column(modifier = Modifier.weight(1f).semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }) {
            Text(stringResource(if (reminder.startMs <= nowMs) R.string.live_on_now else R.string.live_starting_soon),
                style = VortXTheme.type.label.copy(color = colors.accentBright, fontWeight = FontWeight.SemiBold))
            Text(guideListingText(reminder.title), style = VortXTheme.type.cardTitle.copy(color = colors.textPrimary), maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(stringResource(R.string.live_reminder_channel_time, guideListingText(channelName), time),
                style = VortXTheme.type.label.copy(color = colors.textSecondary), maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!available) {
                Text(stringResource(R.string.live_channel_unavailable),
                    style = VortXTheme.type.label.copy(color = colors.textTertiary), maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        actions()
    }
}

/**
 * The channel's menu: watch it, set or cancel a reminder for a programme that has not started, and add or remove
 * the favourite. Opened by a long press (holding Select on a remote).
 */
@Composable
fun LiveChannelMenu(
    expanded: Boolean,
    onDismiss: () -> Unit,
    channel: LiveGuideChannel,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    programme: LiveGuideProgramme? = null,
    nowMs: Long = System.currentTimeMillis(),
    preview: Pair<LiveGuideProgramme?, LiveGuideProgramme?>? = null,
    onWatch: (() -> Unit)? = null,
    loader: LiveGuideLoader? = null,
) {
    val current = LocalLiveBoardCurrent.current
    val favouriteKey = state.favouriteKey(channel)
    val key = programme?.let { state.reminderKey(channel, it) } ?: channel.key
    val remindable = programme?.takeIf { LiveReminderPolicy.canRemind(it, nowMs) && state.canToggle(key, it) }
    val reminded = remindable != null && state.reminded(key, remindable)
    val favourite = favouriteKey in state.favourites
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        if (preview != null && live.isCurrent(state)) {
            val time = remember { DateFormat.getTimeInstance(DateFormat.SHORT) }
            preview.first?.let { current ->
                Text(stringResource(R.string.live_guide_now, guideProgrammeText(channel, current)), modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                    style = VortXTheme.type.label, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            preview.second?.let { next ->
                Text(stringResource(R.string.live_guide_next, time.format(Date(next.startMs)), guideProgrammeText(channel, next)),
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                    style = VortXTheme.type.label, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
        }
        onWatch?.let { watch ->
            DropdownMenuItem(text = { Text(stringResource(R.string.live_watch_now)) }, onClick = { onDismiss(); if (current() && live.isCurrent(state)) watch() })
        }
        if (remindable != null) {
            DropdownMenuItem(
                text = { Text(stringResource(if (reminded) R.string.live_cancel_reminder else R.string.live_remind_me)) },
                onClick = {
                    onDismiss()
                    if (current()) toggleReminder(live, state, key, channel, remindable, loader)
                },
            )
        }
        DropdownMenuItem(
            text = { Text(stringResource(if (favourite) R.string.live_remove_favourite else R.string.live_add_favourite)) },
            onClick = { onDismiss(); if (current()) live.toggleFavourite(channel.key, channel.legacyKey, state) },
        )
    }
}

/** The same choices as [LiveChannelMenu], as TalkBack actions on the channel or programme. */
@Composable
fun liveChannelActions(
    channel: LiveGuideChannel,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    programme: LiveGuideProgramme? = null,
    nowMs: Long = System.currentTimeMillis(),
    loader: LiveGuideLoader? = null,
): List<CustomAccessibilityAction> {
    val current = LocalLiveBoardCurrent.current
    val favouriteKey = state.favouriteKey(channel)
    val key = programme?.let { state.reminderKey(channel, it) } ?: channel.key
    val remindable = programme?.takeIf { LiveReminderPolicy.canRemind(it, nowMs) && state.canToggle(key, it) }
    val reminded = remindable != null && state.reminded(key, remindable)
    val reminderLabel = stringResource(if (reminded) R.string.live_cancel_reminder else R.string.live_remind_me)
    val favouriteLabel = stringResource(if (favouriteKey in state.favourites) R.string.live_remove_favourite else R.string.live_add_favourite)
    return buildList {
        if (remindable != null) add(CustomAccessibilityAction(reminderLabel) {
            current() && toggleReminder(live, state, key, channel, remindable, loader)
        })
        add(CustomAccessibilityAction(favouriteLabel) { if (current()) live.toggleFavourite(channel.key, channel.legacyKey, state); true })
    }
}

private fun toggleReminder(
    live: LiveTVPreferences, state: LiveTVPreferences.State, key: String, channel: LiveGuideChannel,
    programme: LiveGuideProgramme, loader: LiveGuideLoader?,
): Boolean {
    val now = System.currentTimeMillis()
    if (!LiveReminderPolicy.canRemind(programme, now) || !state.canToggle(key, programme) ||
        loader?.admitsReminder(channel, programme) != true) return false
    return live.toggleReminder(LiveReminder(key, channel.name, programme.title, programme.startMs, programme.endMs,
        programme.occurrence, programme.stationKey), now, state)
}

private const val MISSING_NUMBER_MS = 2_000L
private const val BANNER_TICK_MS = 15_000L
