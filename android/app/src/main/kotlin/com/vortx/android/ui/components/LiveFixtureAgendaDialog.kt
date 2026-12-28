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
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.FixtureAgenda
import com.vortx.android.iptv.FixtureEvent
import com.vortx.android.iptv.FixtureSettings
import com.vortx.android.iptv.FixtureTopic
import com.vortx.android.iptv.GuideBrowse
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveGuideProgramme
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.safeGuideText
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import java.time.LocalDate
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal data class FixtureViewer(val publisher: ContinueWatchingOwner, val active: () -> Boolean)
internal val LocalFixtureViewer = compositionLocalOf<FixtureViewer?> { null }

@Composable
internal fun FixtureAgendaButton(tools: GuideTools, tv: Boolean, dialog: Boolean = false) {
    val viewer = LocalFixtureViewer.current ?: return
    if (!viewer.active()) return
    val label = stringResource(R.string.live_fixture_agenda)
    val open = { if (viewer.active()) tools.agenda = true }
    if (tv) TvFilterChip(label, false, open, dialog = dialog)
    else Chip(label, false, open, dialog = dialog)
}

@Composable
internal fun guideListingText(text: String, event: Boolean = GuideBrowse.eventTitle(text)) =
    safeGuideText(text, event) ?: stringResource(R.string.live_fixture_hidden)

@Composable
internal fun guideStationText(channel: LiveGuideChannel) =
    guideListingText(channel.name, GuideBrowse.eventStation(channel) || GuideBrowse.eventTitle(channel.name))

@Composable
internal fun guideProgrammeText(channel: LiveGuideChannel, show: LiveGuideProgramme) =
    guideListingText(show.title, GuideBrowse.eventProgramme(GuideBrowse.eventStation(channel), show))

@Composable
internal fun FixtureListing(show: LiveGuideProgramme, now: Long, tv: Boolean, event: Boolean = true) {
    var reveal by remember(show) { mutableStateOf(false) }
    val blocked = safeGuideText(show.title, event) == null || show.overview?.let { safeGuideText(it, event) == null } == true
    Text(if (reveal) show.title else guideListingText(show.title, event), style = VortXTheme.type.sectionTitle)
    Text(programmeCaption(show, now), style = VortXTheme.type.label)
    if (reveal || !blocked) show.overview?.let { Text(it, style = VortXTheme.type.body) }
    if (blocked && !show.title.contains("://") && show.overview?.contains("://") != true) {
        Control(tv, stringResource(if (reveal) R.string.live_fixture_hide else R.string.live_fixture_reveal)) { reveal = !reveal }
    }
}

@Composable
private fun Control(
    tv: Boolean, text: String, selected: Boolean = false, modifier: Modifier = Modifier, action: () -> Unit,
) {
    var focused by remember { mutableStateOf(false) }
    val sized = modifier.heightIn(min = 48.dp)
    if (tv) TvFilterChip(text, selected, action, sized, dialog = true)
    else Chip(text, selected, action, sized.onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.pill) else Modifier), dialog = true)
}

@Composable
private fun Heading(tv: Boolean, title: String, back: () -> Unit) {
    val focus = remember { FocusRequester() }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        Control(tv, stringResource(R.string.live_fixture_back), modifier = Modifier.focusRequester(focus), action = back)
        Text(title, modifier = Modifier.weight(1f).semantics { heading() }, style = VortXTheme.type.sectionTitle)
    }
    var entered by rememberSaveable { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        if (tv && !entered) {
            entered = true
            focus.requestFocus()
        }
    }
}

@Composable
private fun Choice(title: String, detail: String?, tag: String, click: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    Column(Modifier.fillMaxWidth().heightIn(min = 48.dp).testTag(tag).onFocusChanged { focused = it.isFocused }
        .background(colors.control, VortXShapes.control)
        .then(if (focused) Modifier.border(3.dp, colors.accentBright, VortXShapes.control) else Modifier)
        .clickable(role = Role.Button, onClick = click).padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(title, style = VortXTheme.type.cardTitle.copy(color = colors.textPrimary))
        detail?.let { Text(it, style = VortXTheme.type.label.copy(color = colors.textSecondary)) }
    }
}

@Composable
private fun Notice(message: Int) {
    Text(stringResource(message), style = VortXTheme.type.body,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

private suspend fun <T> readChoices(work: () -> T): T? = try {
    withContext(Dispatchers.Default) { work() }
} catch (cancel: CancellationException) {
    throw cancel
} catch (_: Exception) {
    null
}

@Composable
internal fun LiveFixtureAgendaDialog(
    viewer: FixtureViewer, tv: Boolean, shown: List<LiveGuideChannel>, favouritesOnly: Boolean,
    now: Long, schedules: Map<String, LiveGuideLoader.Schedule>, loader: LiveGuideLoader,
    live: LiveTVPreferences, state: LiveTVPreferences.State, numbers: Map<String, Int>,
    onOpen: (LiveGuideChannel) -> Unit, close: () -> Unit,
) {
    val current = LocalLiveBoardCurrent.current
    val scope = rememberCoroutineScope()
    var closed by remember { mutableStateOf(false) }
    fun valid() = !closed && scope.isActive && viewer.active() && current() && live.layoutCurrent(state, viewer.publisher)
    fun dismiss() {
        closed = true
        close()
    }
    var saved by remember { mutableStateOf<FixtureSettings?>(null) }
    var unavailable by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        val value = readChoices { live.fixtures(state, viewer.publisher, ::valid) }
        if (valid()) {
            unavailable = value == null
            saved = value ?: FixtureSettings()
        }
    }
    fun save(next: FixtureSettings, correction: FixtureEvent? = null) {
        val previous = saved ?: return
        if (saving || unavailable || !valid() || loader.schedules.value !== schedules) {
            failed = true
            return
        }
        saving = true
        failed = false
        scope.launch {
            val ok = readChoices {
                if (correction != null && (!correction.canCorrect(loader) ||
                        next.corrections[correction.key] in loader.fixtureExclusions())) return@readChoices false
                live.saveFixtures(state, viewer.publisher, previous, next) {
                    valid() && (correction == null || loader.schedules.value === schedules)
                }
            } == true
            if (valid()) {
                if (ok) saved = next else failed = true
                saving = false
            }
        }
    }

    var selectedDay by remember { mutableStateOf<LocalDate?>(null) }
    val zone = ZoneId.systemDefault()
    val day = FixtureAgenda.day(now, zone, selectedDay)
    val date = day.format(DateTimeFormatter.ofLocalizedDate(FormatStyle.FULL))
    // A Compose group key must not hash every programme in a large schedule on the UI thread.
    val agenda = key(day, zone, remember(schedules) { Any() }) {
        produceState<FixtureAgenda?>(null) {
            value = withContext(Dispatchers.Default) {
                FixtureAgenda.build(shown, schedules, day, zone, loader.fixtureExclusions()) { ensureActive() }
            }.takeIf { valid() }
        }.value
    }
    var team by remember { mutableStateOf<FixtureTopic?>(null) }
    var league by remember { mutableStateOf<FixtureTopic?>(null) }
    var following by remember { mutableStateOf(false) }
    var filterLeague by remember { mutableStateOf<Boolean?>(null) }
    var confirmClear by remember { mutableStateOf(false) }
    var picked by remember(day, zone) { mutableStateOf<String?>(null) }
    val prefs = saved
    val events = remember(agenda, prefs, team, league, following) {
        if (agenda == null || prefs == null) null else agenda.filtered(prefs, team?.key, league?.key, following)
    }
    if (!valid()) return
    GuideDialog(::dismiss) {
        LazyColumn(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item {
                Heading(tv, stringResource(R.string.live_fixture_agenda), ::dismiss)
                Text(date, style = VortXTheme.type.cardTitle,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
            item {
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Control(tv, stringResource(R.string.live_fixture_previous)) { selectedDay = day.minusDays(1) }
                    Control(tv, stringResource(R.string.live_fixture_today), selectedDay == null) { selectedDay = null }
                    Control(tv, stringResource(R.string.live_fixture_next)) { selectedDay = day.plusDays(1) }
                }
            }
            item {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Control(tv, team?.name ?: stringResource(R.string.live_fixture_teams), team != null) { filterLeague = false }
                    Control(tv, league?.name ?: stringResource(R.string.live_fixture_leagues), league != null) { filterLeague = true }
                    Control(tv, stringResource(R.string.live_fixture_followed), following) { following = !following }
                    if (team != null || league != null || following) Control(tv, stringResource(R.string.live_fixture_reset)) {
                        team = null
                        league = null
                        following = false
                    }
                    if (following && prefs?.following?.isNotEmpty() == true) {
                        Control(tv, stringResource(R.string.live_fixture_clear_follows)) { confirmClear = true }
                    }
                }
            }
            item {
                Column {
                    Text(stringResource(R.string.live_fixture_note), style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
                    if (favouritesOnly) Notice(R.string.live_guide_favourites_only)
                    if (agenda?.limited == true) Notice(R.string.live_fixture_limited)
                    if (unavailable) Notice(R.string.live_fixture_read_error)
                    if (failed) Notice(R.string.live_fixture_error)
                }
            }
            if (agenda == null || events == null || prefs == null) item { Notice(R.string.live_guide_searching) }
            else if (events.isEmpty()) item {
                Notice(if (agenda.events.isEmpty()) R.string.live_fixture_empty else R.string.live_fixture_filtered)
            } else items(events, key = { it.key }) { event ->
                val active = event.representative(now)
                val correction = prefs.corrections[event.key]?.let(agenda.channels::get)
                val detail = listOfNotNull(
                    stringResource(R.string.live_fixture_pinned).takeIf { event.pinned(prefs) },
                    programmeCaption(active.programme, now),
                    guideStationText(active.channel),
                    correction?.let { stringResource(R.string.live_fixture_override) + " · " + guideStationText(it) },
                    if (event.broadcasts.size > 1) stringResource(R.string.live_fixture_alternatives, event.broadcasts.size) else null,
                ).joinToString(" · ")
                Choice(guideListingText(active.programme.title, event = true), detail, "fixture-card") { picked = event.key }
            }
        }
    }
    if (agenda == null || prefs == null) return
    filterLeague?.let { leagues ->
        val options = if (leagues) agenda.leagues else agenda.teams
        val all = stringResource(if (leagues) R.string.live_fixture_leagues else R.string.live_fixture_teams)
        Picker(tv, all, options, { it.key }, { it.name }, { filterLeague = null }, reset = {
            if (leagues) league = null else team = null
            filterLeague = null
        }) {
            if (leagues) league = it else team = it
            filterLeague = null
        }
    }
    if (confirmClear) GuideDialog({ confirmClear = false }) {
        Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Heading(tv, stringResource(R.string.live_fixture_clear_confirm)) { confirmClear = false }
            Control(tv, stringResource(R.string.live_fixture_clear_follows)) {
                save(prefs.copy(following = emptySet()))
                confirmClear = false
            }
        }
    }
    val event = picked?.let { id -> agenda.events.firstOrNull { it.key == id } } ?: return
    key(event.key) {
        FixtureDetails(tv, event, agenda, prefs, numbers, loader, now, unavailable, failed, save = { next ->
            if (picked == event.key && saved === prefs) {
                val correction = event.takeIf { next.corrections != prefs.corrections && event.key in next.corrections }
                save(next, correction)
            }
        }, back = { picked = null }) { channel ->
            val target = if (valid() && !saving && saved === prefs && loader.schedules.value === schedules && picked == event.key)
                event.watch(channel, agenda.channels, prefs, loader::admitsWatch) else null
            if (target != null && target.stationKey !in loader.fixtureExclusions() && valid()) {
                dismiss()
                onOpen(target)
                true
            } else false
        }
    }
}

@Composable
private fun FixtureDetails(
    tv: Boolean, event: FixtureEvent, agenda: FixtureAgenda, prefs: FixtureSettings, byKey: Map<String, Int>,
    loader: LiveGuideLoader, now: Long, unavailable: Boolean, failed: Boolean, save: (FixtureSettings) -> Unit, back: () -> Unit,
    watch: (LiveGuideChannel) -> Boolean,
) {
    var picking by remember { mutableStateOf(false) }
    var changed by remember { mutableStateOf(false) }
    val stations = remember(agenda) { agenda.channels.values.toList() }
    val numbers = remember(agenda, byKey) { stations.associate { it.stationKey to agenda.number(it, byKey) } }
    val correction = prefs.corrections[event.key]
    val choices = event.choices(agenda.channels, prefs)
    val listed = remember(event) { event.broadcasts.associateBy { it.channel.stationKey } }
    val canCorrect = remember(event, loader, now) { event.canCorrect(loader) }
    val playing = key(event, loader) {
        produceState<Set<String>>(emptySet(), now) {
            value = withContext(Dispatchers.Default) {
                buildSet {
                    for (source in event.broadcasts) {
                        ensureActive()
                        if (loader.admitsWatch(source.channel, source.programme)) add(source.channel.stationKey)
                    }
                }
            }
        }.value
    }
    val showing = playing.isNotEmpty()
    GuideDialog(back) {
        LazyColumn(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item { Heading(tv, stringResource(R.string.live_fixture_agenda), back) }
            item { Column { FixtureListing(event.representative(now).programme, now, tv) } }
            if (!unavailable) item {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (topic in event.topics) {
                        val followed = topic.key in prefs.following
                        Control(tv, stringResource(if (followed) R.string.live_fixture_unfollow else R.string.live_fixture_follow,
                            topic.name), followed) { save(prefs.toggle(topic)) }
                    }
                    if (canCorrect) Control(tv, stringResource(R.string.live_fixture_correct)) { picking = true }
                    if (correction != null) Control(tv, stringResource(R.string.live_fixture_clear)) { save(prefs.choose(event, null)) }
                }
            }
            if (correction != null && correction !in agenda.channels) item { Notice(R.string.live_fixture_missing) }
            if (failed) item { Notice(R.string.live_fixture_error) }
            if (changed) item { Notice(R.string.live_guide_changed) }
            item { Notice(if (showing) R.string.live_fixture_selection else R.string.live_fixture_not_live) }
            items(choices, key = { it.stationKey }) { channel ->
                val source = listed[channel.stationKey]
                val label = guideStationText(channel)
                val name = numbers[channel.stationKey]?.let { stringResource(R.string.live_fixture_channel, it, label) } ?: label
                val caption = listOfNotNull(
                    stringResource(R.string.live_fixture_override).takeIf { channel.stationKey == correction },
                    source?.let { programmeCaption(it.programme, now) },
                ).joinToString(" · ")
                if (showing && (source == null || channel.stationKey in playing)) {
                    Choice(name, stringResource(R.string.live_guide_watch) + " · " + caption, "fixture-watch") {
                        changed = !watch(channel)
                    }
                } else Text("$name · $caption", style = VortXTheme.type.body)
            }
        }
    }
    if (picking && canCorrect) Picker(tv, stringResource(R.string.live_fixture_correct), stations, { it.stationKey },
        { it.name }, { picking = false }, channelNumbers = numbers) {
        save(prefs.choose(event, it))
        picking = false
    }
}

@Composable
private fun <T> Picker(
    tv: Boolean, title: String, options: List<T>, id: (T) -> String, name: (T) -> String, back: () -> Unit,
    reset: (() -> Unit)? = null, channelNumbers: Map<String, Int?>? = null, select: (T) -> Unit,
) {
    GuideDialog(back) {
        var query by remember { mutableStateOf("") }
        val manager = LocalFocusManager.current
        val matches = key(query, remember(options) { Any() }) {
            produceState<List<T>?>(null) {
                value = withContext(Dispatchers.Default) {
                    val term = query.trim()
                    options.filterIndexed { i, option ->
                        if (i % 64 == 0) ensureActive()
                        term.isEmpty() || safeGuideText(name(option))?.contains(term, ignoreCase = true) == true
                    }
                }
            }.value
        }
        LazyColumn(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            item { Heading(tv, title, back) }
            if (channelNumbers != null) item { Notice(R.string.live_fixture_correct_note) }
            item {
                OutlinedTextField(query, { query = it.take(96) }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                    label = { Text(stringResource(R.string.live_fixture_find)) },
                    keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = { manager.clearFocus() }))
            }
            if (reset != null) item { Control(tv, title, action = reset) }
            if (matches.isNullOrEmpty()) item {
                Notice(if (matches == null) R.string.live_guide_searching else R.string.live_fixture_filtered)
            } else items(matches, key = id) { option ->
                val label = if (option is LiveGuideChannel) guideStationText(option) else guideListingText(name(option))
                val number = channelNumbers?.get(id(option))
                Choice(if (number == null) label else stringResource(R.string.live_fixture_channel, number, label),
                    null, "fixture-choice") { select(option) }
            }
        }
    }
}
