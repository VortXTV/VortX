package com.vortx.android.ui.components

import com.vortx.android.home.HomeLayout
import com.vortx.android.ui.displayLabel
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.itemsIndexed
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.home.RELEASE_DAYS
import com.vortx.android.home.ReleaseEvent
import com.vortx.android.home.ReleaseFilters
import com.vortx.android.home.ReleaseKind
import com.vortx.android.home.ReleasePeriod
import com.vortx.android.home.ReleaseQuality
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.tv.TvPosterLayoutPolicy
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.time.temporal.WeekFields
import java.util.Locale

private val ReleaseKind.label get() = when (this) {
    ReleaseKind.MOVIE -> R.string.upcoming_movies
    ReleaseKind.EPISODE -> R.string.upcoming_episodes
    ReleaseKind.PREMIERE -> R.string.upcoming_premiere
    ReleaseKind.THEATRICAL -> R.string.upcoming_theatrical
    ReleaseKind.DIGITAL -> R.string.upcoming_digital
    ReleaseKind.PHYSICAL -> R.string.upcoming_physical
    ReleaseKind.BROADCAST -> R.string.upcoming_broadcast
}

@Composable
internal fun CalendarNotice(message: String) {
    Text(message, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.body)
}

@Composable
private fun CalendarHeading(label: String) {
    Text(label, Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
}

/** One chronological, date-grouped grid. Device width and text size determine how many cards fit. */
@Composable
internal fun UpcomingCalendarPanel(
    tv: Boolean, events: List<ReleaseEvent>, now: Instant, zone: ZoneId, onBack: () -> Unit,
    onOpen: (ReleaseEvent) -> Unit, current: () -> Boolean,
    late: Boolean = false, noProvider: Boolean = false, quality: (ReleaseEvent) -> ReleaseQuality? = { null },
    preferences: @Composable () -> Unit = {}, actions: @Composable (ReleaseEvent) -> Unit = {},
) {
    val configuration = LocalConfiguration.current
    val locale = configuration.locales[0] ?: Locale.getDefault()
    val today = now.atZone(zone).toLocalDate()
    val first = WeekFields.of(locale).firstDayOfWeek
    var period by remember(today, first, zone) { mutableStateOf(ReleasePeriod(today, false, first)) }
    var choice by remember { mutableStateOf(ReleaseFilters()) }
    val filters = remember(events, choice) { choice.available(events) }
    val kinds = remember(events) { events.map { it.kind }.distinct().sorted() }
    val providers = remember(events) { events.mapNotNull { it.provider }.distinctBy { it.key } }
    val regions = remember(events) { events.mapNotNull { it.region }.distinct().sorted() }
    val grouped = remember(events, filters, period, zone) {
        events.filter { filters.accepts(it) && it.date.day(zone) in period }
            .sortedBy { it.date.order(zone) }.groupBy { it.date.day(zone) }
    }
    val medium = DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withLocale(locale)
    val heading = DateTimeFormatter.ofLocalizedDate(FormatStyle.FULL).withLocale(locale)
    val range = if (period.monthly) DateTimeFormatter.ofPattern("LLLL yyyy", locale).format(period.start)
        else "${medium.format(period.start)} – ${medium.format(period.end.minusDays(1))}"
    val focus = remember { FocusRequester() }
    var focusedOnEntry by remember { mutableStateOf(false) }
    val spacing = VortXTheme.spacing
    val gap = Arrangement.spacedBy(8.dp)
    val edge = if (tv) 28.dp else spacing.edge
    val width = if (tv) {
        val posterStyle by PosterStylePreferences.state.collectAsStateWithLifecycle()
        val layout = TvPosterLayoutPolicy.layout(posterStyle, configuration.screenWidthDp.toFloat())
        // A calendar tile needs space alongside the poster for dates and actions.
        (layout.width + 190.dp).coerceAtLeast(310.dp)
    } else 310.dp
    val cells = width * configuration.fontScale.coerceAtLeast(1f)
    LazyVerticalGrid(columns = GridCells.Adaptive(cells), modifier = Modifier.fillMaxSize().testTag("calendar-list"),
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp),
        contentPadding = PaddingValues(edge)) {
        item(key = "heading", span = { GridItemSpan(maxLineSpan) }) {
            Column(verticalArrangement = gap) {
                FlowRow(horizontalArrangement = gap) {
                    GuideEditorControl(tv, stringResource(R.string.live_guide_close), Modifier.focusRequester(focus), click = onBack)
                    Text(stringResource(R.string.upcoming_calendar), Modifier.semantics { heading() },
                        style = VortXTheme.type.screenTitle)
                }
                Text(stringResource(R.string.upcoming_scope), style = VortXTheme.type.body)
                if (late) CalendarNotice(stringResource(R.string.upcoming_partial))
                FlowRow(horizontalArrangement = gap) {
                    GuideEditorControl(tv, stringResource(R.string.upcoming_week), Modifier.testTag("calendar-week"),
                        selected = !period.monthly) { period = period.copy(monthly = false, anchor = maxOf(today, period.anchor)) }
                    GuideEditorControl(tv, stringResource(R.string.upcoming_month), Modifier.testTag("calendar-month"),
                        selected = period.monthly) { period = period.copy(monthly = true, anchor = maxOf(today, period.anchor)) }
                    GuideEditorControl(tv, stringResource(R.string.upcoming_today), Modifier.testTag("calendar-today")) {
                        period = period.copy(anchor = today)
                    }
                }
                CalendarNotice("$range · ${zone.id}")
                FlowRow(horizontalArrangement = gap) {
                    GuideEditorControl(tv, stringResource(if (period.monthly) R.string.upcoming_previous_month
                        else R.string.upcoming_previous_week), Modifier.testTag("calendar-previous"), enabled = period.start > today) {
                        period = period.step(-1)
                    }
                    GuideEditorControl(tv, stringResource(if (period.monthly) R.string.upcoming_next_month
                        else R.string.upcoming_next_week), Modifier.testTag("calendar-next"),
                        enabled = period.end < today.plusDays(RELEASE_DAYS)) { period = period.step(1) }
                }
            }
            LaunchedEffect(Unit) { if (tv && !focusedOnEntry) focusedOnEntry = focus.requestFocus() }
        }
        if (kinds.isNotEmpty()) item(key = "types", span = { GridItemSpan(maxLineSpan) }) {
            CalendarHeading(stringResource(R.string.upcoming_kind))
        }
        if (kinds.isNotEmpty()) item(key = "kind-choices", span = { GridItemSpan(maxLineSpan) }) {
            FlowRow(horizontalArrangement = gap) {
                for (kind in kinds) GuideEditorControl(tv, stringResource(kind.label), Modifier.testTag("calendar-kind-${kind.name}"),
                    selected = filters.kind == kind) { choice = filters.copy(kind = kind.takeUnless { it == filters.kind }) }
            }
        }
        if (providers.isNotEmpty()) item(key = "providers", span = { GridItemSpan(maxLineSpan) }) {
            Column(verticalArrangement = gap) {
                CalendarHeading(stringResource(R.string.upcoming_provider))
                FlowRow(horizontalArrangement = gap) {
                    for ((index, provider) in providers.withIndex()) GuideEditorControl(tv,
                        provider.name.displayLabel(allowed = HomeLayout::validLabel)
                            .ifBlank { stringResource(R.string.addon_unnamed) },
                        Modifier.testTag("calendar-provider-$index"), selected = filters.provider == provider.key) {
                        choice = filters.copy(provider = provider.key.takeUnless { it == filters.provider })
                    }
                }
            }
        }
        if (regions.isNotEmpty()) item(key = "regions", span = { GridItemSpan(maxLineSpan) }) {
            Column(verticalArrangement = gap) {
                CalendarHeading(stringResource(R.string.upcoming_region))
                FlowRow(horizontalArrangement = gap) {
                    for (code in regions) {
                        val name = Locale.Builder().setRegion(code).build().getDisplayCountry(locale)
                        GuideEditorControl(tv, name.ifBlank { code }, Modifier.testTag("calendar-region-$code"),
                            selected = filters.region == code) {
                            choice = filters.copy(region = code.takeUnless { it == filters.region })
                        }
                    }
                }
            }
        }
        if (filters != ReleaseFilters()) item(key = "reset", span = { GridItemSpan(maxLineSpan) }) {
            FlowRow { GuideEditorControl(tv, stringResource(R.string.upcoming_reset)) { choice = ReleaseFilters() } }
        }
        item(key = "preferences", span = { GridItemSpan(maxLineSpan) }) {
            Column(verticalArrangement = gap) { preferences() }
        }
        if (grouped.isEmpty()) item(key = "empty", span = { GridItemSpan(maxLineSpan) }) {
            CalendarNotice(stringResource(when {
                noProvider -> R.string.upcoming_addons
                events.isEmpty() -> R.string.upcoming_no_dates
                else -> R.string.upcoming_empty
            }))
        }
        var offset = 0
        for ((date, releases) in grouped) {
            val start = offset
            item(key = "date-$date", span = { GridItemSpan(maxLineSpan) }) { CalendarHeading(heading.format(date)) }
            itemsIndexed(releases, key = { index, event -> "event-${event.reminderKey}-$index" }) { index, event ->
                val colors = VortXTheme.colors
                var focused by remember { mutableStateOf(false) }
                val measured = quality(event)
                Column(Modifier.fillMaxWidth().background(colors.control, VortXShapes.card).padding(8.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Column(Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag("calendar-title-${start + index}")
                        .onFocusChanged { focused = it.isFocused }
                        .then(if (focused) Modifier.border(3.dp, colors.accentBright, VortXShapes.control) else Modifier)
                        .clickable(role = Role.Button, onClickLabel = stringResource(R.string.upcoming_details)) {
                            if (current()) onOpen(event)
                        }.padding(10.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        val exact = event.date.instant?.atZone(zone)
                        val time = if (exact == null) stringResource(R.string.upcoming_all_day) else {
                            val folded = zone.rules.getValidOffsets(exact.toLocalDateTime()).size > 1
                            DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT).withLocale(locale).format(exact) +
                                if (folded) " ${exact.offset}" else ""
                        }
                        Text(listOfNotNull(time, stringResource(event.kind.label), event.region).joinToString(" · "),
                            style = VortXTheme.type.label, color = colors.textSecondary)
                        Text(event.item.name.displayLabel(), style = VortXTheme.type.sectionTitle, color = colors.textPrimary)
                        val episode = if (event.season != null && event.episode != null)
                            stringResource(R.string.upcoming_episode, event.season, event.episode) else null
                        val detail = listOfNotNull(episode, event.episodeName?.displayLabel(),
                            event.provider?.name?.displayLabel(allowed = HomeLayout::validLabel)?.takeIf { it.isNotBlank() },
                        ).joinToString(" · ")
                        if (detail.isNotBlank()) Text(detail, style = VortXTheme.type.cardTitle, color = colors.textSecondary)
                        event.item.description?.let {
                            Text(it.displayLabel(multiline = true), style = VortXTheme.type.body, color = colors.textPrimary, maxLines = 4,
                                overflow = TextOverflow.Ellipsis)
                        }
                        if (measured != null) Text(stringResource(if (measured == ReleaseQuality.UHD)
                            R.string.upcoming_4k else R.string.upcoming_hd), style = VortXTheme.type.cardTitle,
                            color = colors.textPrimary)
                    }
                    actions(event)
                }
            }
            offset += releases.size
        }
    }
}
