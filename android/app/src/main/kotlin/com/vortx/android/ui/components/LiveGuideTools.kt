package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.iptv.GuideBrowse
import com.vortx.android.iptv.key
import com.vortx.android.iptv.GuideFilter
import com.vortx.android.iptv.GuideMatch
import com.vortx.android.iptv.GuideSize
import com.vortx.android.iptv.GuideSlot
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveGuidePolicy
import com.vortx.android.iptv.LiveGuideProgramme
import com.vortx.android.iptv.LiveGuideSegment
import com.vortx.android.iptv.guideTime
import com.vortx.android.iptv.LiveGuideWindow
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveTVStorage
import com.vortx.android.iptv.slot
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

/** The size is device-local. The query, selected listing and programme metadata never enter storage. */
internal class GuideTools(private val storage: LiveTVStorage) {
    var size by mutableStateOf(GuideSize.stored(storage.read(GuideSize.KEY)))
        private set
    var sizing by mutableStateOf(false)
    var editor by mutableStateOf<GuideEditSession?>(null)
    var agenda by mutableStateOf(false)
    var findEvents by mutableStateOf<Boolean?>(null)
    var selected by mutableStateOf<GuideMatch?>(null)
    val isOpen get() = editor != null || agenda || sizing || findEvents != null || selected != null

    fun resize(value: GuideSize) {
        size = value
        storage.write(GuideSize.KEY, value.name)
        sizing = false
    }
}

internal data class GuideMetrics(val height: Dp, val title: TextStyle, val detail: TextStyle)

@Composable
internal fun guideMetrics(size: GuideSize, tv: Boolean): GuideMetrics {
    val label = VortXTheme.type.label
    val title = when (size) {
        GuideSize.COMPACT -> if (tv) label else label.copy(fontSize = 13.sp, lineHeight = 16.sp)
        GuideSize.STANDARD -> label
        GuideSize.LARGE -> if (tv) VortXTheme.type.sectionTitle else VortXTheme.type.cardTitle
    }
    val detail = if (size == GuideSize.LARGE) VortXTheme.type.cardTitle else label
    val minimum = with(LocalDensity.current) { title.lineHeight.toDp() + detail.lineHeight.toDp() } + 16.dp
    return GuideMetrics(maxOf(minimum, size.rowHeight(tv).dp), title, detail.copy(color = VortXTheme.colors.textSecondary))
}

/** Keep the ruler on the same time axis even when a larger font needs fewer labels. */
@Composable
internal fun GuideRuler(window: LiveGuideWindow, time: DateFormat, channelWidth: Dp, track: Dp, metrics: GuideMetrics) {
    val measure = rememberTextMeasurer()
    val density = LocalDensity.current
    val labels = remember(window, time) {
        val marks = LiveGuidePolicy.marks(window)
        val clocks = marks.map { time.format(Date(it)) }
        if (clocks.distinct().size == clocks.size) clocks else marks.mapIndexed { i, instant ->
            val offset = java.time.Instant.ofEpochMilli(instant).atZone(time.timeZone.toZoneId()).offset
            "${clocks[i]} $offset"
        }
    }
    val stride = remember(labels, metrics.detail, track, density) {
        val widest = labels.maxOf { measure.measure(it, metrics.detail).size.width }
        GuideBrowse.rulerStride(track.value, labels.size, with(density) { widest.toDp() }.value + 4)
    }
    val date = remember(window.startMs, time) { DateFormat.getDateInstance(DateFormat.SHORT).format(Date(window.startMs)) }
    Row(Modifier.padding(vertical = VortXTheme.spacing.xs)) {
        Text(date, modifier = Modifier.width(channelWidth), style = metrics.detail, maxLines = 1, overflow = TextOverflow.Ellipsis)
        for (i in labels.indices step stride) {
            Text(labels[i], modifier = Modifier.width(track * stride / labels.size), style = metrics.detail, maxLines = 1)
        }
    }
}

@Composable
internal fun guideStation(width: Dp, metrics: GuideMetrics, open: () -> Unit): Modifier {
    var focused by remember { mutableStateOf(false) }
    return Modifier.width(width).heightIn(min = metrics.height)
        .onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.control) else Modifier)
        .clickable(onClickLabel = stringResource(R.string.live_guide_watch), onClick = open)
}

private val GuideSize.label get() = when (this) {
    GuideSize.COMPACT -> R.string.live_guide_compact
    GuideSize.STANDARD -> R.string.live_guide_standard
    GuideSize.LARGE -> R.string.live_guide_large
}

@Composable
internal fun GuideSizeButton(tools: GuideTools, tv: Boolean) {
    val label = stringResource(tools.size.label)
    val size = stringResource(R.string.live_guide_size)
    if (tv) TvFilterChip(label, false, { tools.sizing = true }, stateDescription = size)
    else Chip(label, false, { tools.sizing = true }, stateDescription = size)
}

@Composable
private fun Action(tv: Boolean, label: String, modifier: Modifier = Modifier, selected: Boolean = false, click: () -> Unit) {
    if (tv) TvFilterChip(label, selected, click, modifier, dialog = true)
    else Chip(label, selected, click, modifier, dialog = true)
}

@Composable
internal fun GuideDialog(close: () -> Unit, body: @Composable () -> Unit) {
    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Surface(modifier = Modifier.imePadding().widthIn(max = 680.dp).fillMaxWidth().padding(12.dp),
            shape = VortXShapes.card, color = VortXTheme.colors.canvas) {
            body()
        }
    }
}

@Composable
internal fun GuideOverlays(
    tools: GuideTools, tv: Boolean, shown: List<LiveGuideChannel>, favouritesOnly: Boolean, now: Long,
    schedules: Map<String, LiveGuideLoader.Schedule>, loader: LiveGuideLoader, live: LiveTVPreferences,
    state: LiveTVPreferences.State, numbers: Map<String, Int>, onOpen: (LiveGuideChannel) -> Unit,
    providerSchedules: Map<String, LiveGuideLoader.Schedule> = schedules,
) {
    if (!tools.isOpen) return
    val current = LocalLiveBoardCurrent.current
    if (!current() || !live.isCurrent(state)) return
    if (tools.sizing) GuideDialog({ tools.sizing = false }) {
        val focus = remember { FocusRequester() }
        Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(stringResource(R.string.live_guide_size), style = VortXTheme.type.sectionTitle)
            for (size in GuideSize.entries) {
                val chosen = size == tools.size
                Action(tv, stringResource(size.label), if (chosen) Modifier.focusRequester(focus) else Modifier, chosen) {
                    tools.resize(size)
                }
            }
            Action(tv, stringResource(R.string.live_guide_reset)) { tools.resize(GuideSize.STANDARD) }
            Action(tv, stringResource(R.string.live_guide_close)) { tools.sizing = false }
        }
        LaunchedEffect(Unit) { if (tv) focus.requestFocus() }
    }
    tools.findEvents?.let { events ->
        val close = { tools.findEvents = null }
        GuideDialog(close) {
            GuideFinder(tools, tv, shown, schedules, favouritesOnly, now, events, numbers, close) { result ->
                if (current() && live.isCurrent(state) && result.channel in shown) {
                    if (result.programme == null) onOpen(result.channel) else tools.selected = result
                }
            }
        }
    }
    if (tools.agenda) {
        val viewer = LocalFixtureViewer.current
        if (viewer?.active?.invoke() == true) {
            key(viewer, remember(shown) { Any() }, state.binding, loader) {
                LiveFixtureAgendaDialog(viewer, tv, shown, favouritesOnly, now, providerSchedules, loader, live, state, numbers, onOpen) {
                    tools.agenda = false
                }
            }
        } else LaunchedEffect(Unit) { tools.agenda = false }
    }
    val match = tools.selected ?: return
    val programme = match.programme ?: return
    val channel = match.channel
    val schedule = (schedules[channel.stationKey] as? LiveGuideLoader.Schedule.Loaded)?.programmes
    if (channel !in shown || schedule == null || programme !in schedule || programme.stationKey != channel.stationKey) {
        LaunchedEffect(match) { tools.selected = null }
        return
    }
    val close = { tools.selected = null }
    GuideDialog(close) {
        val focus = remember { FocusRequester() }
        var failed by remember(match) { mutableStateOf(false) }
        val slot = programme.slot(now)
        val watch = slot == GuideSlot.NOW && loader.admitsWatch(channel, programme)
        val actions = liveChannelActions(channel, state, live, programme, now, loader)
        Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(guideStationText(channel), style = VortXTheme.type.label, modifier = Modifier.weight(1f))
                Action(tv, stringResource(R.string.live_guide_close), Modifier.focusRequester(focus), click = close)
            }
            FixtureListing(programme, now, tv, GuideBrowse.eventProgramme(GuideBrowse.eventStation(channel), programme))
            val others = remember(programme, schedule) { LiveGuidePolicy.otherListings(schedule, programme) }
            if (others.isNotEmpty()) {
                Text(stringResource(R.string.guide_edit_overlapping, others.size), style = VortXTheme.type.label)
                var page by remember(match) { mutableStateOf(0) }
                val options = others.drop(page * 10).take(10)
                for (other in options) Action(tv, guideProgrammeText(channel, other) + " · " + other.guideTime(
                    remember { DateFormat.getTimeInstance(DateFormat.SHORT) })) {
                    if (current() && live.isCurrent(state)) tools.selected = GuideMatch(channel, other)
                }
                if (others.size > 10) Action(tv, stringResource(R.string.guide_edit_more)) {
                    page = if ((page + 1) * 10 < others.size) page + 1 else 0
                }
            }
            val note = when {
                programme.displayOnly -> R.string.guide_edit_passive
                failed || slot == GuideSlot.NOW && !watch -> R.string.live_guide_changed
                slot == GuideSlot.ENDED -> R.string.live_guide_no_recording
                !programme.knownEnd -> R.string.live_guide_no_end
                watch && LiveGuidePolicy.restartProgramme(schedule, now) == programme -> R.string.live_guide_restart
                else -> null
            }
            if (note != null) Text(stringResource(note), style = VortXTheme.type.body)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (watch && !failed) Action(tv, stringResource(R.string.live_guide_watch), selected = true) {
                    if (current() && live.isCurrent(state) && loader.admitsWatch(channel, programme)) {
                        close()
                        onOpen(channel)
                    } else failed = true
                }
                LiveRecordGuideButton(tv, channel, programme, loader)
                for (action in actions) Action(tv, action.label) { if (!action.action()) failed = true }
            }
        }
        LaunchedEffect(Unit) { if (tv) focus.requestFocus() }
    }
}

@Composable
internal fun programmeCaption(programme: LiveGuideProgramme, now: Long): String {
    val status = stringResource(when (programme.slot(now)) {
        GuideSlot.NOW -> R.string.live_on_now
        GuideSlot.UPCOMING -> R.string.live_guide_later
        GuideSlot.STARTED -> R.string.live_guide_started
        GuideSlot.ENDED -> R.string.live_guide_ended
    })
    val format = remember(java.time.ZoneId.systemDefault()) { DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT) }
    return "$status · ${programme.guideTime(format)}"
}

@Composable
internal fun guideCellTime(cell: LiveGuideSegment.Cell, format: DateFormat): String {
    val range = cell.cell.programme.guideTime(format)
    return if (cell.alternatives == 0) range else stringResource(R.string.guide_edit_also, cell.alternatives, range)
}

private val GuideFilter.label get() = when (this) {
    GuideFilter.ALL -> R.string.live_guide_all
    GuideFilter.NOW -> R.string.live_on_now
    GuideFilter.UPCOMING -> R.string.live_guide_later
    GuideFilter.STATIONS -> R.string.live_guide_stations
    GuideFilter.PAST -> R.string.guide_edit_past
}

@Composable
private fun GuideFinder(
    tools: GuideTools, tv: Boolean, shown: List<LiveGuideChannel>, schedules: Map<String, LiveGuideLoader.Schedule>, favouritesOnly: Boolean,
    now: Long, events: Boolean, numbers: Map<String, Int>, close: () -> Unit, select: (GuideMatch) -> Unit,
) {
    var query by remember { mutableStateOf("") }
    var sport by remember { mutableStateOf(events) }
    var filter by remember { mutableStateOf(GuideFilter.ALL) }
    val focus = remember { FocusRequester() }
    val manager = LocalFocusManager.current
    var focusedOnce by remember { mutableStateOf(false) }
    // Keep the list mounted during a clock tick. A new search or line-up must never show the previous results.
    val results = key(shown, query, sport, filter, numbers) {
        produceState<List<GuideMatch>?>(null, schedules, now) {
            value = withContext(Dispatchers.Default) {
                GuideBrowse.search(shown, schedules, now, query, sport, filter, numbers = numbers) { ensureActive() }
            }
        }.value
    }
    LazyColumn(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        item {
            LaunchedEffect(Unit) {
                if (tv && !focusedOnce) {
                    focusedOnce = true
                    focus.requestFocus()
                }
            }
            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Action(tv, stringResource(R.string.live_guide_close), click = close)
                Action(tv, stringResource(R.string.live_guide_sport), Modifier.focusRequester(focus), sport) { sport = !sport }
                if (sport) FixtureAgendaButton(tools, tv, dialog = true)
            }
        }
        item {
            OutlinedTextField(query, { query = it.take(128) }, singleLine = true,
                modifier = Modifier.fillMaxWidth().testTag("guide-search"),
                label = { Text(stringResource(R.string.live_guide_hint)) },
                keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Search),
                keyboardActions = KeyboardActions(onSearch = { manager.clearFocus() }),
                trailingIcon = {
                    if (query.isNotEmpty()) IconButton({ query = "" }) {
                        Icon(VortXIcons.close, contentDescription = stringResource(R.string.live_guide_clear))
                    }
                })
        }
        item {
            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                for (option in GuideFilter.entries) Action(tv, stringResource(option.label), selected = option == filter) { filter = option }
            }
        }
        item {
            Column {
                if (favouritesOnly) Text(stringResource(R.string.live_guide_favourites_only), style = VortXTheme.type.label)
                Text(stringResource(R.string.live_guide_loaded), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
            }
        }
        if (results.isNullOrEmpty()) item {
            Text(stringResource(if (results == null) R.string.live_guide_searching else R.string.live_guide_no_matches),
                style = VortXTheme.type.body)
        } else items(results, key = { it.key }) { hit ->
            var focused by remember { mutableStateOf(false) }
            val colors = VortXTheme.colors
            Column(Modifier.fillMaxWidth().testTag("guide-result").onFocusChanged { focused = it.isFocused }
                .background(colors.control, VortXShapes.control)
                .then(if (focused) Modifier.border(2.dp, colors.accentBright, VortXShapes.control) else Modifier)
                .clickable { select(hit) }.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                val name = guideStationText(hit.channel)
                val station = numbers[hit.channel.key]?.let { "$it · $name" } ?: name
                Text(hit.programme?.let { guideProgrammeText(hit.channel, it) } ?: station,
                    style = VortXTheme.type.cardTitle)
                Text(hit.programme?.let { "$station · ${programmeCaption(it, now)}" }
                    ?: stringResource(R.string.live_guide_station), style = VortXTheme.type.label)
            }
        }
    }
}
