package com.vortx.android.ui.tv

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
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
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowLeft
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import androidx.tv.material3.Text
import coil3.compose.AsyncImage
import com.vortx.android.R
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
import com.vortx.android.ui.components.LiveChannelMenu
import com.vortx.android.ui.components.LocalLiveBoardCurrent
import com.vortx.android.ui.components.LiveNumberOverlay
import com.vortx.android.ui.components.LiveReminderBanner
import com.vortx.android.ui.components.liveChannelActions
import com.vortx.android.ui.components.rememberDueReminder
import com.vortx.android.ui.components.rememberLiveGuideLoader
import com.vortx.android.ui.components.rememberLiveNumberInput
import com.vortx.android.ui.components.rememberLiveTVPreferences
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.delay

private val CHANNEL_WIDTH = 300.dp
private val ROW_HEIGHT = 96.dp
private const val HOURS = 3
private const val PAGE_HALF_HOURS = 3

/**
 * Live > TV guide on Android TV (Apple `TVLiveGuideView`): every live channel down the side, a paged three-hour
 * window of programmes across, a line at the current time. Rows load their channel's schedule when they scroll
 * into view. Choosing any programme opens the channel; holding Select on one sets a reminder or changes the
 * favourite. Channels carry their stable number and the remote's number keys jump straight to
 * one; Back clears a number being typed. The Favourites chip narrows the guide, and the previous channel is one
 * press away.
 */
@Composable
internal fun TvLiveGuideScreen(channels: List<LiveGuideChannel>, onOpen: (LiveGuideChannel) -> Unit, onBack: () -> Unit) {
    var window by remember { mutableStateOf(LiveGuidePolicy.window(System.currentTimeMillis(), HOURS)) }
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(Unit) { while (true) { delay(60_000); now = System.currentTimeMillis() } }
    val timeFormat = remember { DateFormat.getTimeInstance(DateFormat.SHORT) }
    val current = LocalLiveBoardCurrent.current
    val live = rememberLiveTVPreferences()
    val state by live.state.collectAsStateWithLifecycle()
    val loader = rememberLiveGuideLoader(channels, live, state)
    val schedules = androidx.compose.runtime.key(loader) { loader.schedules.collectAsStateWithLifecycle().value }
    val due = rememberDueReminder(live)
    var favouritesOnly by remember { mutableStateOf(false) }
    val numbers = rememberLiveNumbers(channels, live, state, current)
    val numberInput = rememberLiveNumberInput(numbers) { if (current() && live.isCurrent(state)) onOpen(it) }
    BackHandler { if (numberInput.isShowing) numberInput.cancel() else onBack() }
    val shown = if (favouritesOnly) channels.filter { state.favouriteKey(it) in state.favourites } else channels
    val previous = state.previousKey?.let { key -> channels.singleOrNull { it.key == key || it.legacyKey == key } }

    Box(modifier = Modifier.fillMaxSize()) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(VortXTheme.colors.canvas)
            .onPreviewKeyEvent { event -> event.type == KeyEventType.KeyDown && numberInput.onKey(event.nativeKeyEvent.keyCode) },
    ) {
        TvLibraryRouteHeader("TV guide", onBack = onBack)
        if (numbers.conflict) {
            Text(stringResource(R.string.live_number_conflict), style = VortXTheme.type.label,
                modifier = Modifier.padding(horizontal = TvDimens.edge))
        }
        Row(
            modifier = Modifier.padding(horizontal = TvDimens.edge),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            TvFilterChip("Earlier", selected = false, onClick = { window = LiveGuidePolicy.shifted(window, -PAGE_HALF_HOURS) },
                leadingIcon = Icons.AutoMirrored.Filled.KeyboardArrowLeft)
            TvFilterChip("Now", selected = now in window, onClick = { window = LiveGuidePolicy.window(System.currentTimeMillis(), HOURS) })
            TvFilterChip("Later", selected = false, onClick = { window = LiveGuidePolicy.shifted(window, PAGE_HALF_HOURS) },
                leadingIcon = Icons.AutoMirrored.Filled.KeyboardArrowRight)
            if (state.favourites.isNotEmpty() || favouritesOnly) {
                TvFilterChip(stringResource(R.string.live_favourites), selected = favouritesOnly, leadingIcon = VortXIcons.starFill,
                    onClick = { favouritesOnly = !favouritesOnly })
            }
            if (previous != null) {
                val description = stringResource(R.string.live_previous_description, previous.name)
                TvFilterChip(stringResource(R.string.live_previous, previous.name), selected = false, leadingIcon = VortXIcons.back,
                    onClick = { onOpen(previous) }, modifier = Modifier.semantics { contentDescription = description })
            }
            Text(stringResource(R.string.live_number_hint), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                maxLines = 1)
        }
        due?.let { (reminder, at) ->
            val available = channels.any { reminder.matches(it) }
            LiveReminderBanner(reminder, at, Modifier.padding(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.xs).fillMaxWidth(),
                available = available) {
                if (available) {
                    TvFilterChip(stringResource(R.string.live_watch), selected = true, leadingIcon = VortXIcons.playFill, onClick = {
                        live.watchReminder(reminder) { channels.singleOrNull { reminder.matches(it) }?.takeIf { current() } }?.let(onOpen)
                    })
                }
                TvFilterChip(stringResource(R.string.live_dismiss), selected = !available, onClick = { live.dismissReminder(reminder) })
            }
        }
        if (channels.isNotEmpty() && shown.isEmpty()) {
            Text(stringResource(R.string.live_no_favourites),
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                modifier = Modifier.padding(TvDimens.edge))
            return@Column
        }
        if (channels.isEmpty()) {
            Text("No live channels yet. Add an IPTV playlist or a live TV add-on and its channels appear here.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                modifier = Modifier.padding(TvDimens.edge))
            return@Column
        }
        BoxWithConstraints(modifier = Modifier.fillMaxSize().padding(horizontal = TvDimens.edge)) {
            val trackWidth = (maxWidth - CHANNEL_WIDTH).coerceAtLeast(1.dp)
            val dpPerMinute = trackWidth.value / (HOURS * 60)
            Column {
                Row(modifier = Modifier.padding(vertical = VortXTheme.spacing.xs)) {
                    Spacer(Modifier.width(CHANNEL_WIDTH))
                    LiveGuidePolicy.marks(window).forEach { mark ->
                        Text(timeFormat.format(Date(mark)), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                            modifier = Modifier.width((30 * dpPerMinute).dp))
                    }
                }
                Box {
                    LazyColumn(
                        contentPadding = PaddingValues(bottom = TvDimens.edge),
                        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                    ) {
                        items(shown, key = { it.key }) { channel ->
                            LaunchedEffect(loader, channel.stationKey, now) { loader.request(channel, stillListed = current) }
                            TvGuideRow(channel, loader, numbers.byKey[channel.key], state, live, schedules[channel.stationKey], window, dpPerMinute, trackWidth,
                                now, timeFormat) { onOpen(channel) }
                        }
                    }
                    if (now in window) {
                        val x = CHANNEL_WIDTH + ((now - window.startMs) / 60_000f * dpPerMinute).dp
                        Box(Modifier.offset(x = x).width(2.dp).fillMaxHeight().background(VortXTheme.colors.accent))
                    }
                }
            }
        }
    }
    LiveNumberOverlay(numberInput, Modifier.align(Alignment.TopEnd).padding(TvDimens.edge))
    }
}

@Composable
private fun TvGuideRow(
    channel: LiveGuideChannel,
    loader: LiveGuideLoader,
    number: Int?,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    schedule: LiveGuideLoader.Schedule?,
    window: LiveGuideWindow,
    dpPerMinute: Float,
    trackWidth: Dp,
    now: Long,
    timeFormat: DateFormat,
    onOpen: () -> Unit,
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        val favourite = state.favouriteKey(channel) in state.favourites
        val favouriteLabel = stringResource(R.string.live_favourite)
        val numberLabel = number?.let { stringResource(R.string.live_channel_number_description, it) }
        Row(
            modifier = Modifier
                .width(CHANNEL_WIDTH)
                .padding(end = VortXTheme.spacing.xs)
                .semantics(mergeDescendants = true) {
                    contentDescription = listOfNotNull(numberLabel, channel.name, favouriteLabel.takeIf { favourite }).joinToString(", ")
                },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            if (number != null) {
                Text(number.toString(), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary), maxLines = 1,
                    modifier = Modifier.width(56.dp))
            }
            AsyncImage(model = channel.logo, contentDescription = null, modifier = Modifier.size(48.dp))
            Text(channel.name, style = VortXTheme.type.label, maxLines = 2, modifier = Modifier.weight(1f, fill = false))
            if (favourite) Icon(VortXIcons.starFill, contentDescription = null, tint = VortXTheme.colors.accentBright, modifier = Modifier.size(20.dp))
        }
        val cell: @Composable (String, String?, Dp, Boolean, LiveGuideProgramme?) -> Unit = { title, detail, width, onAir, programme ->
            TvGuideCell(channel, loader, title, detail, width, onAir, programme, state, live, now,
                (schedule as? LiveGuideLoader.Schedule.Loaded)?.programmes, onOpen)
        }
        Box(modifier = Modifier.width(trackWidth).height(ROW_HEIGHT), contentAlignment = Alignment.CenterStart) {
            when (schedule) {
                is LiveGuideLoader.Schedule.Loaded -> {
                    val segments = LiveGuidePolicy.segments(LiveGuidePolicy.cells(schedule.programmes, window, dpPerMinute))
                    if (segments.isEmpty()) {
                        cell("Nothing scheduled in this window · Watch live", null, trackWidth, false, null)
                    } else Row {
                        segments.forEach { segment ->
                            when (segment) {
                                is LiveGuideSegment.Gap -> Spacer(Modifier.width(segment.width.dp))
                                is LiveGuideSegment.Cell -> cell(
                                    segment.cell.programme.title, range(segment.cell.programme, timeFormat),
                                    segment.cell.width.dp, segment.cell.programme.isOn(now), segment.cell.programme,
                                )
                            }
                        }
                    }
                }
                LiveGuideLoader.Schedule.Unavailable ->
                    cell("No guide for this channel · Watch live", null, trackWidth, false, null)
                LiveGuideLoader.Schedule.Loading, null ->
                    Text("Loading guide…", style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm))
            }
        }
    }
}

/// One programme (or the whole row when there is no schedule). Select opens the channel; holding Select, or a
/// TalkBack action, sets a reminder for a programme that has not started or changes the favourite. A bell marks
/// a reminded programme.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvGuideCell(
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
    onClick: () -> Unit,
) {
    val colors = VortXTheme.colors
    var menuOpen by remember(state.binding, channel.stationKey, programme) { mutableStateOf(false) }
    val reminded = programme != null && state.reminded(state.reminderKey(channel, programme), programme)
    val actions = liveChannelActions(channel, state, live, programme, now, loader)
    val reminderSet = stringResource(R.string.live_reminder_set)
    LiveChannelMenu(menuOpen, { menuOpen = false }, channel, state, live, programme, now,
            preview = if (menuOpen && schedule != null) LiveGuidePolicy.preview(channel, schedule, now) else null,
            onWatch = onClick, loader = loader)
    Surface(
        onClick = onClick,
        onLongClick = { menuOpen = true },
        modifier = Modifier
            .width(width)
            .height(ROW_HEIGHT)
            .padding(horizontal = 2.dp, vertical = 3.dp)
            .semantics {
                customActions = actions
                if (reminded) contentDescription = listOfNotNull(title, detail, reminderSet).joinToString(", ")
            },
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = colors.control,
            contentColor = colors.textPrimary,
            focusedContainerColor = colors.control,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, if (onAir) colors.accent else Color.Transparent), shape = VortXShapes.control),
            focusedBorder = Border(BorderStroke(TvDimens.focusBorder, colors.accentBright), shape = VortXShapes.control),
        ),
    ) {
        Column(modifier = Modifier.padding(horizontal = VortXTheme.spacing.xs, vertical = 4.dp), verticalArrangement = Arrangement.Center) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                if (reminded) Icon(Icons.Filled.Notifications, contentDescription = null, tint = colors.accentBright, modifier = Modifier.size(16.dp))
                Text(title, style = VortXTheme.type.label, maxLines = 1)
            }
            detail?.let { Text(it, style = VortXTheme.type.label.copy(color = colors.textSecondary), maxLines = 1) }
        }
    }
}

private fun range(programme: LiveGuideProgramme, format: DateFormat): String =
    "${format.format(Date(programme.startMs))} – ${format.format(Date(programme.endMs))}"
