package com.vortx.android.stats

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDimens
import java.time.Instant
import java.time.LocalDate
import java.time.YearMonth
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.time.format.TextStyle
import java.time.temporal.WeekFields
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal class WatchStatsViewer(
    val session: VortxNativeSession, val profile: String, val current: () -> Boolean,
)

/** An active, admitted adult can review their own history without enabling any new collection. */
@Composable
internal fun rememberWatchStatsViewer(): WatchStatsViewer? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val manager = app.syncManager ?: return null
    val ui by manager.sessionUiState.collectAsStateWithLifecycle()
    val paused by manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle()
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, ui) ?: return null
    val session = roster.mount as? VortxNativeSession ?: return null
    val selection by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val policy by session.addonViewer.collectAsStateWithLifecycle()
    val viewer = remember(roster, selection, policy, paused) {
        val access = selection
        val original = policy
        WatchStatsViewer(session, roster.activeID) {
            !manager.pickerFileRecoveryPaused.value && app.isPickerRosterCurrent(manager, roster) &&
                profiles.preparedPlaybackAccess === access && session.addonViewer.value === original &&
                profiles.isUnrestrictedAdult(roster)
        }
    }
    return viewer.takeIf { !paused && it.current() }
}

@Composable
internal fun WatchStatsScreen(
    onBack: () -> Unit, modifier: Modifier = Modifier, tv: Boolean = false, entryCurrent: () -> Boolean = { true },
) {
    val app = LocalContext.current.applicationContext as? VortXApplication
    val viewer = rememberWatchStatsViewer()
    // Never adopt the next viewer if an account transition leaves Settings mounted.
    val original = remember { viewer }
    BackHandler(onBack = onBack)
    Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas)
        .padding(horizontal = if (tv) TvDimens.edge else 12.dp, vertical = if (tv) 24.dp else 8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (original == null || viewer !== original || !entryCurrent() || !original.current()) {
            StatsHeader(onBack)
            Note(stringResource(R.string.stats_unavailable))
            return@Column
        }
        val session = original.session
        val revision by session.updates.collectAsStateWithLifecycle()
        var retry by remember { mutableStateOf(0) }
        key(revision, retry) {
            val update = revision
            val model = remember {
                WatchStatsModel(app?.catalogRepository) { mounted, id ->
                    mounted === session && id == original.profile && session.updates.value == update && entryCurrent() && original.current()
                }
            }
            val state by model.state.collectAsStateWithLifecycle()
            LaunchedEffect(model) { model.load() }
            val calendar = state.calendar
            val stats = state.stats
            if (state.error != null || update != session.updates.value || !original.current()) {
                var liveOnly by remember { mutableStateOf(false) }
                fun admitted() = entryCurrent() && original.current() && session.updates.value == update
                if (liveOnly && admitted()) {
                    BackHandler { liveOnly = false }
                    StatsHeader { liveOnly = false }
                    LiveViewingScreen(original, tv, ::admitted)
                } else {
                    StatsHeader(onBack)
                    Note(stringResource(R.string.stats_unavailable))
                    Control(stringResource(R.string.stats_retry), onClick = { retry++ })
                    if (admitted()) Control(stringResource(R.string.stats_live), onClick = { liveOnly = true })
                }
            } else if (calendar == null || stats == null) {
                StatsHeader(onBack)
                Loading()
            } else {
                var year by remember { mutableStateOf<Int?>(null) }
                LaunchedEffect(year) { if (year != state.selectedYear) model.selectYear(year) }
                WatchStatsContent(calendar, stats, state.selectedYear, tv, { year = it }, onBack) {
                    LiveViewingScreen(original, tv) { entryCurrent() && original.current() && session.updates.value == update }
                }
            }
        }
    }
}

private enum class StatsPage(val label: Int) {
    OVERVIEW(R.string.stats_overview), CALENDAR(R.string.stats_calendar), TITLES(R.string.stats_titles), LIVE(R.string.stats_live),
}

private data class Selection(val type: String, val id: String, val name: String)

@Composable
internal fun WatchStatsContent(
    calendar: WatchCalendar, stats: WatchStats, year: Int?, tv: Boolean,
    selectYear: (Int?) -> Unit, onBack: () -> Unit, live: (@Composable () -> Unit)? = null,
) {
    var page by remember { mutableStateOf(StatsPage.OVERVIEW) }
    var selected by remember { mutableStateOf<Selection?>(null) }
    var day by remember { mutableStateOf(calendar.latest) }
    var search by remember { mutableStateOf("") }
    val titlesPosition = remember(search) { LazyListState() }
    val active = if (selected != null) StatsPage.TITLES else page
    val focus = remember { FocusRequester() }
    fun back() {
        if (selected != null) selected = null else onBack()
    }
    BackHandler { back() }
    StatsHeader(::back)
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        for (tab in StatsPage.entries) {
            if (tab == StatsPage.LIVE && live == null) continue
            val current = active == tab
            Control(stringResource(tab.label),
                Modifier.weight(1f).testTag("stats-${tab.name}")
                    .then(if (current) Modifier.focusRequester(focus) else Modifier),
                selected = current, onClick = { page = tab; selected = null })
        }
    }
    LaunchedEffect(active, selected) {
        if (tv) {
            withFrameNanos { }
            focus.requestFocus()
        }
    }
    if (active != StatsPage.LIVE && calendar.records.isEmpty()) {
        Note(stringResource(R.string.stats_empty))
        return
    }
    when (active) {
        StatsPage.LIVE -> live?.invoke()
        StatsPage.OVERVIEW -> Overview(calendar, stats, year, tv, selectYear) { selected = it }
        StatsPage.CALENDAR -> {
            val date = day
            if (date == null) Note(stringResource(R.string.stats_no_dates))
            else CalendarContent(calendar, date, { day = it }, { selected = it })
        }
        StatsPage.TITLES -> {
            val title = selected
            key(title) {
                var filter by remember { mutableStateOf("") }
                val position = if (title == null) titlesPosition else remember(filter) { LazyListState() }
                Titles(calendar, title, if (title == null) search else filter, position,
                    { if (title == null) search = it else filter = it },
                    { selected = it; if (it == null) page = StatsPage.TITLES },
                    { day = it; selected = null; page = StatsPage.CALENDAR })
            }
        }
    }
}

@Composable
private fun StatsHeader(onBack: () -> Unit) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Arrow(VortXIcons.back, stringResource(R.string.stats_back), true, onBack)
        Text(stringResource(R.string.settings_order_stats), style = VortXTheme.type.screenTitle,
            modifier = Modifier.semantics { heading() })
    }
}

@Composable
private fun Overview(
    calendar: WatchCalendar, stats: WatchStats, year: Int?, tv: Boolean, selectYear: (Int?) -> Unit, open: (Selection) -> Unit,
) {
    val allTime = stringResource(R.string.stats_all_time)
    LazyColumn(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            Picker(year?.toString() ?: allTime, stringResource(R.string.stats_year),
                listOf(allTime) + calendar.years.map { it.toString() }, Modifier.fillMaxWidth()) {
                selectYear(calendar.years.getOrNull(it - 1))
            }
        }
        item { ReadingBlock(tv) { Note(stringResource(R.string.stats_coverage)) } }
        item { ReadingBlock(tv) {
            MetricPair(R.string.stats_titles, stats.titlesCount, R.string.stats_active_days, calendar.activeDays(year))
        } }
        item { ReadingBlock(tv) {
            MetricPair(R.string.stats_movies, stats.moviesCount, R.string.stats_series, stats.seriesCount)
        } }
        item { ReadingBlock(tv) {
            MetricPair(R.string.stats_marks, stats.markCount, R.string.stats_progress, stats.recordCount - stats.markCount)
        } }
        item {
            ReadingBlock(tv) {
                Note(stringResource(R.string.stats_episodes) + " · " + stats.episodesCount)
                if (year == null && calendar.undated > 0) Note(stringResource(R.string.stats_undated, calendar.undated))
            }
        }
        if (stats.topTitles.isNotEmpty()) {
            item { Heading(stringResource(R.string.stats_recent)) }
            items(stats.topTitles.size) { index ->
                val title = stats.topTitles[index]
                HistoryLine(title.name, kind(title.type), title.lastWatched, R.string.stats_open_title) {
                    open(Selection(title.type, title.id, title.name))
                }
            }
        }
        if (stats.topGenres.isNotEmpty()) {
            item { Heading(stringResource(R.string.stats_genres)) }
            items(stats.topGenres.size) { index ->
                val genre = stats.topGenres[index]
                ReadingBlock(tv) { Note("${genre.name} · ${genre.titles}") }
            }
            item { ReadingBlock(tv) {
                Note(stringResource(R.string.stats_genre_coverage, stats.genreCoverage, stats.titlesCount))
            } }
        }
    }
}

/** Remote viewers need a scroll stop for long sections without actions. */
@Composable
internal fun ReadingBlock(tv: Boolean, content: @Composable () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val ring = if (focused) Modifier.border(3.dp, VortXTheme.colors.textPrimary, VortXShapes.control) else Modifier
    Column(Modifier.fillMaxWidth().then(ring).onFocusChanged { focused = it.isFocused }
        .focusable(tv).padding(if (tv) 6.dp else 0.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        content()
    }
}

@Composable
private fun MetricPair(left: Int, first: Int, right: Int, second: Int) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        for ((label, value) in listOf(left to first, right to second)) {
            Column(Modifier.weight(1f).background(VortXTheme.colors.control, VortXShapes.card).padding(12.dp)
                .semantics(mergeDescendants = true) {}) {
                Text(value.toString(), style = VortXTheme.type.sectionTitle)
                Note(stringResource(label))
            }
        }
    }
}

@Composable
private fun CalendarContent(
    calendar: WatchCalendar, day: LocalDate, select: (LocalDate) -> Unit, open: (Selection) -> Unit,
) {
    val rows = calendar.onDay(day)
    val marks = calendar.dayMarks(day)
    val locale = LocalConfiguration.current.locales[0]
    val format = remember(locale) { DateTimeFormatter.ofLocalizedDate(FormatStyle.FULL).withLocale(locale) }
    fun LazyListScope.breakdown() {
        item {
            Heading(stringResource(R.string.stats_utc, day.format(format)))
            Note(if (rows.isEmpty()) stringResource(R.string.stats_no_day)
                else stringResource(R.string.stats_daily, marks, rows.size - marks))
        }
        items(rows.size) { index ->
            val row = rows[index]
            Record(row) { open(Selection(row.type, row.id, row.name)) }
        }
    }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        if (maxWidth >= 720.dp) {
            Row(Modifier.fillMaxSize(), horizontalArrangement = Arrangement.spacedBy(20.dp)) {
                Column(Modifier.weight(1f).verticalScroll(rememberScrollState())) { MonthGrid(calendar, day, select) }
                key(day) {
                    LazyColumn(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(8.dp)) { breakdown() }
                }
            }
        } else {
            LazyColumn(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                item { MonthGrid(calendar, day, select) }
                breakdown()
            }
        }
    }
}

@Composable
private fun MonthGrid(calendar: WatchCalendar, day: LocalDate, select: (LocalDate) -> Unit) {
    val month = YearMonth.from(day)
    val locale = LocalConfiguration.current.locales[0]
    val weekdays = WeekFields.of(locale).firstDayOfWeek
    val offset = firstDayOffset(month, locale)
    val months = remember(locale) { java.time.Month.values().map { it.getDisplayName(TextStyle.FULL_STANDALONE, locale) } }
    val format = remember(locale) { DateTimeFormatter.ofLocalizedDate(FormatStyle.FULL).withLocale(locale) }
    val latest = checkNotNull(calendar.latest)
    val oldest = YearMonth.of(calendar.years.last(), 1)
    fun move(to: YearMonth) { select(calendar.initialDay(to)) }
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            Arrow(VortXIcons.chevronLeft, stringResource(R.string.stats_previous), month > oldest) { move(month.minusMonths(1)) }
            Picker(months[month.monthValue - 1], stringResource(R.string.stats_month), months, Modifier.weight(1.5f)) {
                move(month.withMonth(it + 1))
            }
            Picker(month.year.toString(), stringResource(R.string.stats_year), calendar.years.map { it.toString() },
                Modifier.weight(1f)) { move(month.withYear(calendar.years[it])) }
            Arrow(VortXIcons.chevronRight, stringResource(R.string.stats_next), month < YearMonth.of(latest.year, 12)) {
                move(month.plusMonths(1))
            }
        }
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val width = maxOf(48.dp, maxWidth / 7)
            Column(Modifier.horizontalScroll(rememberScrollState())) {
                Row {
                    repeat(7) { index ->
                        Text(weekdays.plus(index.toLong()).getDisplayName(TextStyle.SHORT_STANDALONE, locale),
                            style = VortXTheme.type.label, modifier = Modifier.width(width), textAlign = TextAlign.Center)
                    }
                }
                repeat((offset + month.lengthOfMonth() + 6) / 7) { week ->
                    Row {
                        repeat(7) { column ->
                            val number = 1 + week * 7 + column - offset
                            if (number !in 1..month.lengthOfMonth()) Spacer(Modifier.width(width))
                            else {
                                val date = month.atDay(number)
                                val count = calendar.dayCount(date)
                                val description = stringResource(R.string.stats_day_records, date.format(format), count)
                                Target(Modifier.width(width).testTag("stats-day-$number"), date == day, description,
                                    action = { select(date) }) {
                                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                                        Text(number.toString(), style = VortXTheme.type.cardTitle)
                                        if (count > 0) Box(Modifier.size(6.dp).background(VortXTheme.colors.textPrimary, CircleShape))
                                        else Spacer(Modifier.size(6.dp))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        Control(stringResource(R.string.stats_latest), Modifier.fillMaxWidth(), onClick = { select(latest) })
    }
}

@Composable
private fun Titles(
    calendar: WatchCalendar, selected: Selection?, query: String, list: LazyListState, change: (String) -> Unit,
    open: (Selection?) -> Unit, onDate: (LocalDate) -> Unit,
) {
    val focus = LocalFocusManager.current
    var results by remember(query) { mutableStateOf<List<WatchRecord>?>(null) }
    LaunchedEffect(query) {
        results = withContext(Dispatchers.Default) {
            calendar.search(query, selected?.let { it.type to it.id }) { ensureActive() }
        }
    }
    if (selected != null) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Control(stringResource(R.string.stats_all_titles), onClick = { open(null) })
            Text(selected.name.ifEmpty { stringResource(R.string.stats_unknown_title) },
                style = VortXTheme.type.sectionTitle, maxLines = 2, modifier = Modifier.weight(1f))
        }
    }
    OutlinedTextField(value = query, onValueChange = { change(it.take(128)) }, singleLine = true,
        label = { Text(stringResource(R.string.stats_search)) },
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search, autoCorrectEnabled = false),
        keyboardActions = KeyboardActions(onSearch = { focus.clearFocus() }),
        modifier = Modifier.fillMaxWidth().testTag("stats-search"))
    val rows = results
    if (rows == null) {
        Loading()
        return
    }
    LazyColumn(Modifier.fillMaxSize(), state = list, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item { Note(stringResource(R.string.stats_hint)) }
        if (rows.isEmpty()) item { Note(stringResource(R.string.stats_no_match)) }
        else {
            item { Note(stringResource(R.string.stats_matches, rows.size)) }
            items(rows.size) { index ->
                val row = rows[index]
                if (selected == null) Record(row) { open(Selection(row.type, row.id, row.name)) }
                else {
                    val day = row.lastWatched?.atZone(ZoneOffset.UTC)?.toLocalDate()
                    Record(row, R.string.stats_open_date, if (day == null) null else ({ onDate(day) }))
                }
            }
        }
    }
}

@Composable
private fun Record(row: WatchRecord, action: Int = R.string.stats_open_title, click: (() -> Unit)?) {
    val position = row.episode
    val item = when {
        position?.season != null -> stringResource(R.string.stats_episode, position.season, position.number)
        position != null -> stringResource(R.string.stats_absolute_episode, position.number)
        row.isSeries && row.unitId != row.id -> stringResource(R.string.stats_unknown_episode)
        else -> kind(row.type)
    }
    val state = stringResource(if (row.marked == true) R.string.stats_mark else R.string.stats_progress)
    HistoryLine(row.name, "$item · $state", row.lastWatched, action, click)
}

@Composable
private fun kind(type: String) = stringResource(if (type == "movie") R.string.stats_movie else R.string.stats_show)

@Composable
private fun HistoryLine(name: String, info: String, date: Instant?, action: Int, click: (() -> Unit)?) {
    val locale = LocalConfiguration.current.locales[0]
    val format = remember(locale) { DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale).withZone(ZoneOffset.UTC) }
    val stamp = if (date == null) stringResource(R.string.stats_unknown_date)
        else stringResource(R.string.stats_utc, format.format(date))
    Target(Modifier.fillMaxWidth(), action = click, actionLabel = stringResource(action)) {
        Row(Modifier.fillMaxWidth().padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(name.ifEmpty { stringResource(R.string.stats_unknown_title) }, style = VortXTheme.type.cardTitle)
                Note(info)
                Text(stamp, style = VortXTheme.type.label)
            }
            if (click != null) Icon(VortXIcons.chevronRight, null, tint = VortXTheme.colors.textPrimary)
        }
    }
}

@Composable
internal fun Picker(label: String, description: String, choices: List<String>, modifier: Modifier, choose: (Int) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Box(modifier) {
        Target(Modifier.fillMaxWidth(), description = "$description · $label", action = { expanded = true }) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(label, style = VortXTheme.type.label, modifier = Modifier.weight(1f, fill = false),
                    textAlign = TextAlign.Center)
                Icon(VortXIcons.chevronDown, null, tint = VortXTheme.colors.textPrimary)
            }
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            choices.forEachIndexed { index, name ->
                DropdownMenuItem(text = { Text(name) }, onClick = { expanded = false; choose(index) })
            }
        }
    }
}

@Composable
private fun Arrow(icon: ImageVector, label: String, enabled: Boolean, click: () -> Unit) {
    Target(Modifier.width(48.dp), description = label, action = click.takeIf { enabled }) {
        Icon(icon, null, tint = if (enabled) VortXTheme.colors.textPrimary else VortXTheme.colors.textTertiary)
    }
}

@Composable
internal fun Control(label: String, modifier: Modifier = Modifier, selected: Boolean? = null, onClick: () -> Unit) {
    Target(modifier, selected, action = onClick) {
        Text(label, style = VortXTheme.type.label, textAlign = TextAlign.Center, modifier = Modifier.padding(5.dp))
    }
}

@Composable
private fun Target(
    modifier: Modifier, chosen: Boolean? = null, description: String? = null,
    action: (() -> Unit)?, actionLabel: String? = null, content: @Composable () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    val ring = when {
        focused -> Modifier.border(3.dp, colors.textPrimary, VortXShapes.control)
        chosen == true -> Modifier.border(2.dp, colors.accentBright, VortXShapes.control)
        else -> Modifier
    }
    Box(modifier.heightIn(min = 48.dp).padding(1.dp).clip(VortXShapes.control)
        .background(if (chosen == true) colors.surface2 else colors.control)
        .then(ring).onFocusChanged { focused = it.isFocused }
        .then(if (action == null) Modifier.focusable(actionLabel != null)
            else Modifier.clickable(role = Role.Button, onClickLabel = actionLabel, onClick = action))
        .semantics(mergeDescendants = true) {
            if (description != null) contentDescription = description
            if (chosen != null) selected = chosen
            if (action == null && actionLabel == null) disabled()
        }, contentAlignment = Alignment.Center) { content() }
}

@Composable
internal fun Loading() {
    val description = stringResource(R.string.stats_loading)
    Box(Modifier.fillMaxWidth().heightIn(min = 96.dp), contentAlignment = Alignment.Center) {
        CircularProgressIndicator(Modifier.semantics { contentDescription = description }, color = VortXTheme.colors.accent)
    }
}

@Composable
internal fun Heading(label: String) {
    Text(label, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
}

@Composable
internal fun Note(label: String) {
    Text(label, style = VortXTheme.type.body, color = VortXTheme.colors.textSecondary)
}
