package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import com.vortx.android.ui.components.LiveNumberOverlay
import com.vortx.android.ui.components.rememberLiveNumberInput
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import com.vortx.android.R
import com.vortx.android.iptv.GuideBrowse
import com.vortx.android.iptv.GuideTimeline
import com.vortx.android.iptv.GuideMatch
import com.vortx.android.iptv.LiveTVStorage
import com.vortx.android.iptv.SharedPreferencesLiveTVStorage
import com.vortx.android.ui.components.FixtureAgendaButton
import com.vortx.android.ui.components.guideCellTime
import com.vortx.android.ui.components.guideProgrammeText
import com.vortx.android.ui.components.guideStationText
import com.vortx.android.ui.components.GuideMetrics
import com.vortx.android.ui.components.GuideOverlays
import com.vortx.android.ui.components.GuideRuler
import com.vortx.android.ui.components.guideStation
import com.vortx.android.ui.components.GuideSizeButton
import com.vortx.android.ui.components.GuideTools
import com.vortx.android.ui.components.GuideEditButton
import com.vortx.android.ui.components.rememberGuidePanel
import com.vortx.android.ui.components.guideMetrics
import com.vortx.android.ui.components.rememberLiveNumbers
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveGuidePolicy
import com.vortx.android.iptv.LiveGuideProgramme
import com.vortx.android.iptv.LiveGuideSegment
import com.vortx.android.iptv.LiveGuideWindow
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.key
import com.vortx.android.iptv.legacyKey
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.LiveChannelMenu
import com.vortx.android.ui.components.LocalLiveBoardCurrent
import com.vortx.android.ui.components.rememberLiveHistoryAccess
import com.vortx.android.ui.components.LiveReminderBanner
import com.vortx.android.ui.components.liveChannelActions
import com.vortx.android.ui.components.rememberDueReminder
import com.vortx.android.ui.components.rememberLiveGuideLoader
import com.vortx.android.ui.components.rememberLiveTVPreferences
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import java.text.DateFormat
import kotlinx.coroutines.delay

private val CHANNEL_WIDTH = 128.dp
private const val HOURS = 2
private const val PAGE_HALF_HOURS = 2

/**
 * Live > TV guide on phone and tablet (Apple `iOSLiveGuideView`): every live channel down the side, a paged
 * two-hour window of programmes across, a line at the current time. Rows load their channel's schedule when
 * they scroll into view. Tapping a programme shows details; touching and holding one sets a reminder or
 * adds the channel to favourites. Channels carry their stable number, the Favourites chip
 * narrows the guide to them, and the previous channel is one tap away.
 */
@Composable
fun LiveGuideScreen(channels: List<LiveGuideChannel>, onOpen: (LiveGuideChannel) -> Unit, onBack: () -> Unit) {
    val live = rememberLiveTVPreferences()
    val state by live.state.collectAsStateWithLifecycle()
    val loader = rememberLiveGuideLoader(channels, live, state)
    val context = LocalContext.current
    val storage = remember(context) { SharedPreferencesLiveTVStorage(context) }
    LiveGuideContent(channels, onOpen, onBack, live, loader, storage)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun LiveGuideContent(
    channels: List<LiveGuideChannel>, onOpen: (LiveGuideChannel) -> Unit, onBack: () -> Unit,
    live: LiveTVPreferences, loader: LiveGuideLoader, storage: LiveTVStorage,
) {
    val current = LocalLiveBoardCurrent.current
    val state by live.state.collectAsStateWithLifecycle()
    val tools = remember(storage, state.binding) { GuideTools(storage) }
    val metrics = guideMetrics(tools.size, tv = false)
    var timeline by remember { mutableStateOf(GuideTimeline(HOURS)) }
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(Unit) { while (true) { delay(60_000); now = System.currentTimeMillis() } }
    val window = timeline.window(now)
    val timeFormat = remember(java.time.ZoneId.systemDefault()) { DateFormat.getTimeInstance(DateFormat.SHORT) }
    val raw = androidx.compose.runtime.key(loader) { loader.schedules.collectAsStateWithLifecycle().value }
    val panel = rememberGuidePanel(live, state, loader, tools, raw, tv = false)
    val schedules = panel.schedules
    val due = rememberDueReminder(live)
    var favouritesOnly by remember { mutableStateOf(false) }
    val numbers = rememberLiveNumbers(channels, live, state, current)
    val numberInput = rememberLiveNumberInput(numbers) { if (!tools.isOpen && current() && live.isCurrent(state)) onOpen(it) }
    LaunchedEffect(tools.isOpen) { if (tools.isOpen) numberInput.cancel() }
    BackHandler { if (numberInput.isShowing) numberInput.cancel() else onBack() }
    val stationBoard = com.vortx.android.ui.components.LocalLiveStationBoard.current
    val filtered = remember(channels, favouritesOnly, state.favourites, stationBoard) {
        if (favouritesOnly) stationBoard?.favouriteChannels(channels, state.favourites)
            ?: channels.filter { state.favouriteKey(it) in state.favourites } else channels
    }
    val shown = remember(filtered, panel) { panel.shown(filtered) }
    GuideOverlays(tools, false, shown, favouritesOnly, now, schedules, loader, live, state, numbers.byKey, onOpen, raw)
    val history = rememberLiveHistoryAccess(live, state)
    val previous = state.previousKey?.takeIf { history?.invoke() == true }?.let { key -> channels.singleOrNull { it.key == key || it.legacyKey == key } }

    Box(Modifier.fillMaxSize().onPreviewKeyEvent {
        !tools.isOpen && it.type == KeyEventType.KeyDown && numberInput.onKey(it.nativeKeyEvent.keyCode)
    }) {
    Column(modifier = Modifier.fillMaxSize()) {
        TopAppBar(
            title = { Text(stringResource(R.string.live_guide_title), style = VortXTheme.type.screenTitle, maxLines = 1) },
            actions = {
                IconButton(onClick = { tools.findEvents = false }) {
                    Icon(VortXIcons.search, contentDescription = stringResource(R.string.live_guide_search))
                }
                GuideSizeButton(tools, tv = false)
            },
            navigationIcon = { IconButton(onClick = onBack) { NavigationBackIcon("Back") } },
        )
        if (panel.limited) Text(stringResource(R.string.guide_edit_limited), style = VortXTheme.type.label,
            modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge))
        if (numbers.conflict) {
            Text(stringResource(R.string.live_number_conflict), style = VortXTheme.type.label,
                modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge))
        }
        Row(
            modifier = Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = VortXTheme.spacing.edge),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            Chip("Now", selected = now in window, onClick = {
                now = System.currentTimeMillis()
                timeline = timeline.reset()
            })
            Chip(stringResource(R.string.live_guide_sport), false, { tools.findEvents = true })
            FixtureAgendaButton(tools, tv = false)
            GuideEditButton(panel, tools, tv = false)
            Chip("Earlier", selected = false, onClick = { timeline = timeline.shift(now, -PAGE_HALF_HOURS) })
            Chip("Later", selected = false, onClick = { timeline = timeline.shift(now, PAGE_HALF_HOURS) })
            if (state.favourites.isNotEmpty() || favouritesOnly) {
                Chip(stringResource(R.string.live_favourites), selected = favouritesOnly, leadingIcon = VortXIcons.starFill,
                    onClick = { favouritesOnly = !favouritesOnly })
            }
            if (previous != null) {
                val name = guideStationText(previous)
                val description = stringResource(R.string.live_previous_description, name)
                Chip(stringResource(R.string.live_previous, name), selected = false, leadingIcon = VortXIcons.back,
                    onClick = { if (history?.invoke() == true) onOpen(previous) }, modifier = Modifier.semantics { contentDescription = description })
            }
        }
        due?.let { (reminder, at) ->
            val available = channels.any { reminder.matches(it) }
            LiveReminderBanner(reminder, at, Modifier.padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.xs).fillMaxWidth(),
                available = available) {
                if (available) {
                    Chip(stringResource(R.string.live_watch), selected = true, leadingIcon = VortXIcons.playFill, onClick = {
                        live.watchReminder(reminder) { channels.singleOrNull { reminder.matches(it) }?.takeIf { current() } }?.let(onOpen)
                    })
                }
                Chip(stringResource(R.string.live_dismiss), selected = !available, onClick = { live.dismissReminder(reminder) })
            }
        }
        if (channels.isNotEmpty() && shown.isEmpty()) {
            Text(stringResource(if (filtered.isEmpty()) R.string.live_no_favourites else R.string.guide_edit_empty),
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                modifier = Modifier.padding(VortXTheme.spacing.edge))
            return@Column
        }
        if (channels.isEmpty()) {
            Text("No live channels yet. Add an IPTV playlist or a live TV add-on and its channels appear here.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                modifier = Modifier.padding(VortXTheme.spacing.edge))
            return@Column
        }
        BoxWithConstraints(modifier = Modifier.fillMaxSize().padding(horizontal = VortXTheme.spacing.sm)) {
            val channelWidth = GuideBrowse.stationWidth(maxWidth.value, CHANNEL_WIDTH.value).dp
            val trackWidth = (maxWidth - channelWidth).coerceAtLeast(1.dp)
            val dpPerMinute = trackWidth.value / (HOURS * 60)
            Column {
                GuideRuler(window, timeFormat, channelWidth, trackWidth, metrics)
                Box {
                    LazyColumn(contentPadding = PaddingValues(bottom = VortXTheme.spacing.xl), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        items(shown, key = { it.key }) { channel ->
                            LaunchedEffect(loader, channel.stationKey, now) {
                                if (!tools.agenda) loader.request(channel, stillListed = current)
                            }
                            val source = panel.projection?.source(channel)?.takeIf { it.stationKey != channel.stationKey }
                            LaunchedEffect(loader, source?.stationKey, now) {
                                if (!tools.agenda && source != null && panel.session?.valid() == true) {
                                    loader.request(source) { current() && panel.session.valid() }
                                }
                            }
                            GuideRow(channel, loader, numbers.byKey[channel.key], state, live, schedules[channel.stationKey], window, dpPerMinute, trackWidth,
                                channelWidth, now, timeFormat, metrics, panel.projection?.logo(channel) ?: channel.logo, onSelect = { tools.selected = GuideMatch(channel, it) }) { onOpen(channel) }
                        }
                    }
                    if (now in window) {
                        val x = channelWidth + ((now - window.startMs) / 60_000f * dpPerMinute).dp
                        Box(Modifier.offset(x = x).width(2.dp).fillMaxHeight().background(VortXTheme.colors.accent))
                    }
                }
            }
        }
    }
    LiveNumberOverlay(numberInput, Modifier.align(Alignment.TopEnd).padding(VortXTheme.spacing.edge))
    }
}

@Composable
private fun GuideRow(
    channel: LiveGuideChannel,
    loader: LiveGuideLoader,
    number: Int?,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    schedule: LiveGuideLoader.Schedule?,
    window: LiveGuideWindow,
    dpPerMinute: Float,
    trackWidth: Dp,
    channelWidth: Dp,
    now: Long,
    timeFormat: DateFormat,
    metrics: GuideMetrics,
    logo: String?,
    onSelect: (LiveGuideProgramme) -> Unit,
    onOpen: () -> Unit,
) {
    Row(Modifier.testTag("guide-row"), verticalAlignment = Alignment.CenterVertically) {
        val favourite = state.favouriteKey(channel) in state.favourites
        val favouriteLabel = stringResource(R.string.live_favourite)
        val name = guideStationText(channel)
        val numberLabel = number?.let { stringResource(R.string.live_channel_number_description, it) }
        Row(
            modifier = guideStation(channelWidth, metrics, onOpen)
                .padding(end = 4.dp)
                .semantics(mergeDescendants = true) {
                    contentDescription = listOfNotNull(numberLabel, name, favouriteLabel.takeIf { favourite }).joinToString(", ")
                },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            if (number != null) {
                Text(number.toString(), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary), maxLines = 1)
            }
            if (channelWidth >= 120.dp && name == channel.name && logo != null) {
                AsyncImage(model = logo, contentDescription = null, modifier = Modifier.size(28.dp))
            }
            Text(name, style = metrics.title, maxLines = 2, modifier = Modifier.weight(1f, fill = false))
            if (favourite) Icon(VortXIcons.starFill, contentDescription = null, tint = VortXTheme.colors.accentBright, modifier = Modifier.size(14.dp))
        }
        val cell: @Composable (String, String?, Dp, Boolean, LiveGuideProgramme?) -> Unit = { title, detail, width, onAir, programme ->
            GuideCell(channel, loader, title, detail, width, onAir, programme, state, live, now,
                (schedule as? LiveGuideLoader.Schedule.Loaded)?.programmes, metrics, onSelect, onOpen)
        }
        Box(modifier = Modifier.width(trackWidth).height(metrics.height), contentAlignment = Alignment.CenterStart) {
            when (schedule) {
                is LiveGuideLoader.Schedule.Loaded -> {
                    val segments = LiveGuidePolicy.segments(LiveGuidePolicy.cells(schedule.programmes, window, dpPerMinute))
                    if (segments.isEmpty()) cell("Nothing scheduled · Watch live", null, trackWidth, false, null)
                    else Row {
                        segments.forEach { segment ->
                            when (segment) {
                                is LiveGuideSegment.Gap -> Spacer(Modifier.width(segment.width.dp))
                                is LiveGuideSegment.Cell -> cell(guideProgrammeText(channel, segment.cell.programme), guideCellTime(segment, timeFormat),
                                    segment.cell.width.dp, segment.cell.programme.isOn(now), segment.cell.programme)
                            }
                        }
                    }
                }
                LiveGuideLoader.Schedule.Unavailable -> cell("No guide · Watch live", null, trackWidth, false, null)
                LiveGuideLoader.Schedule.Loading, null ->
                    Text("Loading…", style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.xs))
            }
        }
    }
}

/// Select a programme for details, or an unscheduled row to open the channel; touch and hold, or a
/// TalkBack action, sets a reminder for a programme that has not started or changes the favourite. A bell marks
/// a reminded programme.
@Composable
private fun GuideCell(
    channel: LiveGuideChannel,
    loader: LiveGuideLoader,
    title: String,
    detail: String?,
    width: Dp,
    onAir: Boolean,
    programme: LiveGuideProgramme?,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    now: Long,
    schedule: List<LiveGuideProgramme>?,
    metrics: GuideMetrics,
    onSelect: (LiveGuideProgramme) -> Unit,
    onOpen: () -> Unit,
) {
    val colors = VortXTheme.colors
    val onClick = { if (programme == null) onOpen() else onSelect(programme) }
    val watch: (() -> Unit)? = when {
        programme == null -> onOpen
        !programme.isOn(now) || !programme.knownEnd || programme.displayOnly || programme.ambiguousSlot -> null
        else -> ({ if (loader.admitsWatch(channel, programme)) onOpen() })
    }
    var menuOpen by remember(state.binding, channel.stationKey, programme) { mutableStateOf(false) }
    val reminded = programme != null && state.reminded(state.reminderKey(channel, programme), programme)
    val actions = liveChannelActions(channel, state, live, programme, now, loader)
    val reminderSet = stringResource(R.string.live_reminder_set)
    Column(
        modifier = Modifier
            .width(width)
            .height(metrics.height)
            .padding(horizontal = 1.dp, vertical = 2.dp)
            .clip(RoundedCornerShape(8.dp))
            .background(colors.control)
            .then(if (onAir) Modifier.border(1.dp, colors.accent, RoundedCornerShape(8.dp)) else Modifier)
            .combinedClickable(onClick = onClick, onLongClick = { menuOpen = true })
            .semantics(mergeDescendants = true) {
                customActions = actions
                if (reminded) contentDescription = listOfNotNull(title, detail, reminderSet).joinToString(", ")
            }
            .padding(horizontal = 6.dp, vertical = 4.dp),
        verticalArrangement = Arrangement.Center,
    ) {
        LiveChannelMenu(menuOpen, { menuOpen = false }, channel, state, live, programme, now,
            preview = if (menuOpen && schedule != null) LiveGuidePolicy.preview(channel, schedule, now) else null,
            onWatch = watch, loader = loader)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
            if (reminded) Icon(Icons.Filled.Notifications, contentDescription = null, tint = colors.accentBright, modifier = Modifier.size(12.dp))
            Text(title, style = metrics.title, maxLines = 1)
        }
        detail?.let { Text(it, style = metrics.detail, maxLines = 1) }
    }
}
