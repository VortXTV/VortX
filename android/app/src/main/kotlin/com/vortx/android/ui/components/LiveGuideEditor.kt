package com.vortx.android.ui.components

import android.content.res.Configuration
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
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.lifecycle.ViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner
import androidx.lifecycle.viewmodel.compose.viewModel
import com.vortx.android.R
import com.vortx.android.data.AddonViewer
import com.vortx.android.iptv.GuideAdjustment
import com.vortx.android.iptv.GuideEdits
import com.vortx.android.iptv.GuideProjection
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuideLoader
import com.vortx.android.iptv.LiveLockRules
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LocalXmlGuide
import com.vortx.android.iptv.guideDigest
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.ui.UiState
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatterBuilder
import java.time.format.FormatStyle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal fun LiveLockRules.permitsGuideEdit(throughSettings: Boolean) =
    !unavailable && (!settings || throughSettings)

/** This instance owns the dialog, file picker result and unsaved changes. A new board gets a new instance. */
internal class GuideEditSession(
    val board: LiveStationBoard, private val viewer: FixtureViewer, private val live: LiveTVPreferences,
    private val state: LiveTVPreferences.State, private val current: () -> Boolean,
    private val throughSettings: Boolean = false,
) {
    var edits by mutableStateOf<GuideEdits?>(null)
        private set
    var failed by mutableStateOf(false)
        private set
    var showEmpty by mutableStateOf(false)
    @Volatile var retired = false

    fun valid() = !retired && viewer.active() && current() && live.layoutCurrent(state, viewer.publisher)

    // Read-only projection remains available. Only the settings route supplies an authenticated
    // viewer whose current() closure rechecks the original device approval and lock revision.
    fun canEdit() = valid() && board.locks.permitsGuideEdit(throughSettings) &&
        live.liveLocks?.read(viewer.publisher.accountSlot)?.rules?.permitsGuideEdit(throughSettings) == true

    suspend fun load() {
        val saved = withContext(Dispatchers.IO) { live.guideEdits(state, viewer.publisher) { isActive && valid() } }
        if (valid()) {
            failed = saved == null
            edits = saved
        }
    }

    suspend fun save(before: GuideEdits, changes: GuideEdits): Boolean {
        val saved = withContext(Dispatchers.IO) {
            live.saveGuideEdits(state, viewer.publisher, before, changes) { isActive && canEdit() }
        }
        if (!saved || !canEdit()) return false
        showEmpty = false
        edits = changes
        return true
    }
}

@Composable
private fun rememberGuideSession(
    board: LiveStationBoard, viewer: FixtureViewer, live: LiveTVPreferences, state: LiveTVPreferences.State,
    current: () -> Boolean, throughSettings: Boolean = false,
): GuideEditSession {
    val session = remember(board, viewer, live, state.binding, state.layoutRevision, throughSettings) {
        GuideEditSession(board, viewer, live, state, current, throughSettings)
    }
    DisposableEffect(session) { onDispose { session.retired = true } }
    LaunchedEffect(session) { session.load() }
    return session
}

internal class GuidePanel(
    val session: GuideEditSession?, val projection: GuideProjection?, val schedules: Map<String, LiveGuideLoader.Schedule>,
    val limited: Boolean,
) {
    fun shown(candidates: List<LiveGuideChannel>): List<LiveGuideChannel> {
        val saved = session?.edits ?: return candidates
        val filter = if (session.showEmpty) saved.copy(populated = false) else saved
        return filter.shown(candidates, session.board.rows, schedules)
    }
}

@Composable
internal fun rememberGuidePanel(
    live: LiveTVPreferences, state: LiveTVPreferences.State, loader: LiveGuideLoader, tools: GuideTools,
    raw: Map<String, LiveGuideLoader.Schedule>, tv: Boolean,
): GuidePanel {
    val current = LocalLiveBoardCurrent.current
    val board = LocalLiveStationBoard.current
    val viewer = LocalFixtureViewer.current
    val session = if (board != null && viewer != null && viewer.active() && current())
        rememberGuideSession(board, viewer, live, state, current) else null
    val exclusions = remember(loader, raw) { loader.fixtureExclusions() }
    val edits = session?.edits
    val projection = remember(session, edits, exclusions) {
        if (session == null || edits == null || edits.stations.isEmpty() && edits.sources.isEmpty()) null
        else GuideProjection(session.board.channels, edits, exclusions)
    }
    val (schedules, limited) = remember(projection, raw, loader) {
        val display = loader.forDisplay(raw)
        var clipped = false
        val projected = projection?.schedules(display) { clipped = true } ?: display
        projected to clipped
    }
    if (tools.editor != null) {
        if (tools.editor === session && session != null && session.canEdit()) {
            GuideEditDialog(session, tv, raw, exclusions) { tools.editor = null }
        } else LaunchedEffect(session) { tools.editor = null }
    }
    return remember(session, edits, projection, schedules, limited, session?.showEmpty) {
        GuidePanel(session, projection, schedules, limited)
    }
}

@Composable
internal fun GuideEditButton(panel: GuidePanel, tools: GuideTools, tv: Boolean) {
    val session = panel.session ?: return
    if (session.canEdit()) {
        val edit = { if (session.canEdit()) tools.editor = session }
        val label = stringResource(R.string.guide_edit)
        val button = Modifier.testTag("guide-edit-open")
        if (tv) TvFilterChip(label, false, edit, button) else Chip(label, false, edit, button)
    }
    if (session.edits?.populated == true) {
        val toggle = { if (session.valid()) session.showEmpty = !session.showEmpty }
        val filter = stringResource(R.string.guide_edit_populated)
        if (tv) TvFilterChip(filter, !session.showEmpty, toggle) else Chip(filter, !session.showEmpty, toggle)
    }
}

/** A pointer to an existing Live tab in this activity. Never mount Live just to populate Settings. */
internal class GuideSource : ViewModel() {
    var live: LiveViewModel? = null
    var releaseGuide: UpcomingGuide? = null
}

@Composable
internal fun guideSource(): GuideSource? {
    val owner = LocalViewModelStoreOwner.current ?: return null
    return viewModel(viewModelStoreOwner = owner) { GuideSource() }
}

@Composable
internal fun GuideSettingsSource(viewModel: LiveViewModel) {
    val source = guideSource()
    SideEffect { source?.live = viewModel }
}

/** Settings uses only this viewer's existing Live rows. Opening it never widens the catalogue or loads a schedule. */
@Composable
internal fun GuideSettingsEntry(viewer: AddonViewer) {
    val tv = (LocalConfiguration.current.uiMode and Configuration.UI_MODE_TYPE_MASK) == Configuration.UI_MODE_TYPE_TELEVISION
    val publisher = remember(viewer) { viewer.repo.continueWatchingOwner() }
    val access = rememberLiveBackupAccess(publisher) ?: return
    val live = rememberLiveTVPreferences(publisher)
    val state by live.state.collectAsStateWithLifecycle()
    var open by remember(viewer, access, state.binding, state.layoutRevision) { mutableStateOf(false) }
    fun active() = access() && viewer.canEdit && viewer.mainOwnerDigest != null && viewer.isCurrent() &&
        viewer.repo.continueWatchingOwner() == publisher && live.layoutCurrent(state, publisher)
    if (!active()) return
    GuideEditorControl(tv, stringResource(R.string.guide_edit)) { if (active()) open = true }
    if (!open) return
    val close = { open = false }
    val vm = guideSource()?.live?.takeIf { it.ownsGuide(viewer.repo) }
    val snapshot = vm?.state?.collectAsStateWithLifecycle()?.value as? UiState.Success
    val owner = vm?.boardOwner?.collectAsStateWithLifecycle()?.value
    fun ownsRows() = vm != null && snapshot != null && owner == publisher && vm.ownsGuide(viewer.repo) &&
        vm.isCurrentBoard(snapshot, publisher, publisher.profileId)
    val eligible = ownsRows()
    val current = { open && active() && (!eligible || ownsRows()) }
    val board = if (snapshot != null && eligible) {
        rememberLiveBoard(snapshot.data, live, state, publisher, current)
    } else remember { LiveStationBoard(emptyList()) }
    if (board == null) {
        GuideDialog(close) {
            Column(Modifier.padding(18.dp)) {
                Notice(R.string.live_guide_searching)
                GuideEditorControl(tv, stringResource(R.string.live_layout_cancel), click = close)
            }
        }
    } else {
        val session = rememberGuideSession(board, FixtureViewer(publisher, access), live, state, current, throughSettings = true)
        key(session) { GuideEditDialog(session, tv, emptyMap(), emptySet(), close) }
    }
}

@Composable
internal fun GuideEditorControl(
    tv: Boolean, label: String, modifier: Modifier = Modifier, selected: Boolean = false, enabled: Boolean = true,
    description: String? = null, click: () -> Unit,
) {
    var focus by remember { mutableStateOf(false) }
    val control = modifier.heightIn(min = 48.dp).semantics { if (description != null) contentDescription = description }
    if (tv) TvFilterChip(label, selected, click, control, enabled = enabled, dialog = true)
    else Chip(label, selected, click, control.onFocusChanged { focus = it.isFocused }
        .then(if (focus) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.pill) else Modifier),
        enabled = enabled, dialog = true)
}

@Composable
private fun Notice(message: Int) {
    Text(stringResource(message), style = VortXTheme.type.body,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

private enum class GuideEditorPage { MAIN, GROUP, STATION, ADJUST, LISTING, LOGO }

@Composable
private fun GuideEditDialog(
    session: GuideEditSession, tv: Boolean, raw: Map<String, LiveGuideLoader.Schedule>, excluded: Set<String>,
    close: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val original = session.edits
    var draft by remember(original) { mutableStateOf(original ?: GuideEdits()) }
    var page by remember { mutableStateOf(GuideEditorPage.MAIN) }
    var station by remember { mutableStateOf<LiveGuideChannel?>(null) }
    var busy by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var closed by remember { mutableStateOf(false) }
    fun active() = !closed && scope.isActive && session.canEdit()
    fun back() {
        if (busy) return
        when (page) {
            GuideEditorPage.MAIN -> { closed = true; close() }
            GuideEditorPage.LISTING, GuideEditorPage.LOGO -> page = GuideEditorPage.ADJUST
            GuideEditorPage.ADJUST -> page = GuideEditorPage.STATION
            else -> page = GuideEditorPage.MAIN
        }
    }
    val validLanguage = LocalXmlGuide.validLanguage(draft.language)
    val board = session.board
    val eligible = remember(board, excluded) { GuideProjection(board.channels, GuideEdits(), excluded) }
    val view = remember(eligible, draft) { eligible.withEdits(draft) }
    val focus = remember { FocusRequester() }
    if (!active()) return
    GuideDialog(::back) {
        Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                GuideEditorControl(tv, stringResource(if (page == GuideEditorPage.MAIN) R.string.live_layout_cancel else R.string.live_guide_back),
                    Modifier.testTag("guide-edit-cancel").focusRequester(focus), enabled = !busy, click = ::back)
                if (original != null) {
                    GuideEditorControl(tv, stringResource(R.string.guide_edit_save), selected = draft != original,
                        enabled = !busy && validLanguage) {
                        if (!active() || busy) return@GuideEditorControl
                        val changes = draft
                        busy = true
                        failed = false
                        scope.launch {
                            val ok = session.save(original, changes)
                            busy = false
                            if (ok) close() else failed = true
                        }
                    }
                }
            }
            LaunchedEffect(page) { if (tv) focus.requestFocus() }
            if (failed || session.failed) Notice(R.string.guide_edit_error)
            if (original == null || busy) {
                if (!session.failed) Notice(R.string.live_guide_searching)
                return@Column
            }
            val channel = station
            key(page) {
                when {
                    page == GuideEditorPage.MAIN -> Column(Modifier.verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text(stringResource(R.string.guide_edit), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
                        Notice(R.string.guide_edit_scope)
                        val group = board.rows.singleOrNull { guideDigest(it.id) == draft.openingGroup }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            GuideEditorControl(tv, stringResource(R.string.guide_edit_station), enabled = board.channels.isNotEmpty()) { page = GuideEditorPage.STATION }
                            GuideEditorControl(tv, stringResource(R.string.guide_edit_group), enabled = board.rows.isNotEmpty()) { page = GuideEditorPage.GROUP }
                        }
                        if (board.channels.isEmpty()) Notice(R.string.guide_edit_open_live)
                        else Text(group?.let { guideListingText(it.title) } ?: stringResource(R.string.guide_edit_all),
                            style = VortXTheme.type.label)
                        GuideEditorControl(tv, stringResource(R.string.guide_edit_populated), selected = draft.populated) {
                            draft = draft.copy(populated = !draft.populated)
                        }
                        Notice(R.string.guide_edit_filter_note)
                        OutlinedTextField(draft.language, { draft = draft.copy(language = it.trim().take(32)) },
                            label = { Text(stringResource(R.string.guide_edit_language)) },
                            singleLine = true, isError = !validLanguage, modifier = Modifier.fillMaxWidth(),
                            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Done))
                        Notice(R.string.guide_edit_language_note)
                        GuideXmlPicker(tv, ::active) { draft = draft.replaceLocal(it) }
                        draft.local?.let { file ->
                            Text(stringResource(R.string.guide_edit_imported, file.channels.size, file.channels.sumOf { it.listings.size }),
                                style = VortXTheme.type.label, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                            GuideEditorControl(tv, stringResource(R.string.guide_edit_remove)) { draft = draft.replaceLocal(null) }
                        }
                        Notice(R.string.guide_edit_file_note)
                        GuideEditorControl(tv, stringResource(R.string.guide_edit_reset)) { draft = GuideEdits() }
                    }
                    page == GuideEditorPage.ADJUST && channel != null -> AdjustStation(channel, view, draft, raw, tv,
                        choose = { page = it }, update = { draft = it })
                    else -> GuideSelector(page, board, view, draft, channel) { value ->
                        when (page) {
                            GuideEditorPage.GROUP -> { draft = draft.copy(openingGroup = value); page = GuideEditorPage.MAIN }
                            GuideEditorPage.STATION -> { station = view.stations[value]; page = GuideEditorPage.ADJUST }
                            GuideEditorPage.LISTING, GuideEditorPage.LOGO -> if (channel != null) {
                                val prior = draft.stations[channel.stationKey] ?: GuideAdjustment()
                                draft = draft.adjust(channel, if (page == GuideEditorPage.LOGO) prior.copy(artwork = value)
                                    else prior.copy(listing = value))
                                page = GuideEditorPage.ADJUST
                            }
                            else -> Unit
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun GuideSelector(
    page: GuideEditorPage, board: LiveStationBoard, view: GuideProjection, draft: GuideEdits, selected: LiveGuideChannel?,
    choose: (String?) -> Unit,
) {
    var query by remember { mutableStateOf("") }
    val groupNames = remember(board) {
        buildMap {
            for (group in board.rows) for (listing in group.items) putIfAbsent(listing.channel.stationKey, group.title)
        }
    }
    val entries = remember(page, board, view, selected) {
        buildList {
            if (page == GuideEditorPage.GROUP) {
                board.rows.forEach { add(guideDigest(it.id) to it.title) }
            } else {
                if (page == GuideEditorPage.LISTING) draft.local?.channels?.filter { it.listings.isNotEmpty() }?.forEach {
                    add(it.key to it.label(draft.language))
                }
                for ((id, channel) in view.stations) {
                    if (channel == selected && page != GuideEditorPage.STATION) continue
                    if (page == GuideEditorPage.LOGO && !view.offersLogo(channel)) continue
                    if (page == GuideEditorPage.LISTING && !view.allowed(channel)) continue
                    add(id to channel.name)
                }
            }
        }
    }
    val filtered = remember(entries, query) {
        entries.withIndex().filter { it.value.second.contains(query.trim(), ignoreCase = true) }
    }
    LazyColumn(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item {
            OutlinedTextField(query, { query = it.take(100) }, modifier = Modifier.fillMaxWidth(), singleLine = true,
                label = { Text(stringResource(R.string.guide_edit_find)) },
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done))
        }
        if (page != GuideEditorPage.STATION) item {
            SelectRow(stringResource(if (page == GuideEditorPage.GROUP) R.string.guide_edit_all else R.string.guide_edit_original),
                null) { choose(null) }
        }
        if (filtered.isEmpty()) item { Notice(R.string.live_guide_no_matches) }
        itemsIndexed(filtered, key = { _, entry -> entry.value.first }) { _, entry ->
            val (id, label) = entry.value
            val local = page == GuideEditorPage.LISTING && view.stations[id] == null
            val detail = stringResource(if (local) R.string.guide_edit_file_item else R.string.guide_edit_item, entry.index + 1)
            val group = groupNames[id]?.let { guideListingText(it) }
            val title = view.stations[id]?.let { guideStationText(it) } ?: guideListingText(label)
            SelectRow(title, listOfNotNull(group, detail).joinToString(" · ")) { choose(id) }
        }
    }
}

@Composable
private fun SelectRow(name: String, detail: String?, action: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }
        .background(VortXTheme.colors.control, VortXShapes.control)
        .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.control) else Modifier)
        .clickable(role = Role.Button, onClick = action).padding(12.dp)) {
        Text(name, style = VortXTheme.type.cardTitle)
        if (detail != null) Text(detail, style = VortXTheme.type.label)
    }
}

@Composable
private fun AdjustStation(
    channel: LiveGuideChannel, view: GuideProjection, draft: GuideEdits, raw: Map<String, LiveGuideLoader.Schedule>,
    tv: Boolean, choose: (GuideEditorPage) -> Unit, update: (GuideEdits) -> Unit,
) {
    val edit = draft.stations[channel.stationKey] ?: GuideAdjustment()
    val source = view.source(channel)
    val file = view.imported(channel)
    val sourceKey = view.sourceKey(channel)
    val sourceMinutes = draft.sources[sourceKey] ?: 0
    val now = remember { System.currentTimeMillis() }
    val rows = (raw[source?.stationKey] as? LiveGuideLoader.Schedule.Loaded)?.programmes
    val sample = file?.listings?.firstOrNull { it.end > now }?.start ?: file?.listings?.firstOrNull()?.start
        ?: rows?.firstOrNull { it.endMs > now }?.startMs ?: rows?.firstOrNull()?.startMs
    val stamp = sample ?: now
    val format = DateTimeFormatterBuilder().appendLocalized(FormatStyle.SHORT, FormatStyle.SHORT).appendLiteral(' ')
        .appendOffsetId().toFormatter().withZone(ZoneId.systemDefault())
    val reset = stringResource(R.string.guide_edit_original)
    Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Text(guideStationText(channel), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
        val listing = when {
            file != null -> guideListingText(file.label(draft.language))
            source != null -> guideStationText(source)
            else -> stringResource(R.string.guide_edit_unavailable)
        }
        GuideEditorControl(tv, stringResource(R.string.guide_edit_listing), enabled = view.allowed(channel)) { choose(GuideEditorPage.LISTING) }
        Text(listing, style = VortXTheme.type.body)
        GuideEditorControl(tv, stringResource(R.string.guide_edit_logo)) { choose(GuideEditorPage.LOGO) }
        Text(view.stations[edit.artwork]?.takeIf(view::offersLogo)?.let { guideStationText(it) } ?: reset, style = VortXTheme.type.body)
        if (sourceKey != null) {
            ShiftControl(tv, stringResource(R.string.guide_edit_source), sourceMinutes) {
                update(draft.sourceShift(sourceKey, it))
            }
            ShiftControl(tv, stringResource(R.string.guide_edit_channel), edit.minutes) {
                update(draft.adjust(channel, edit.copy(minutes = it)))
            }
            val adjusted = stamp + (sourceMinutes + edit.minutes) * 60_000L
            Text(stringResource(if (sample == null) R.string.guide_edit_example else R.string.guide_edit_preview,
                format.format(Instant.ofEpochMilli(stamp)), format.format(Instant.ofEpochMilli(adjusted))),
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.body)
        }
        Notice(R.string.guide_edit_clock_note)
        GuideEditorControl(tv, stringResource(R.string.guide_edit_station_reset)) { update(draft.adjust(channel, GuideAdjustment())) }
    }
}

@Composable
private fun ShiftControl(tv: Boolean, title: String, minutes: Int, change: (Int) -> Unit) {
    fun signed(value: Int) = if (value > 0) "+$value" else value.toString()
    Text(stringResource(R.string.guide_edit_minutes, title, signed(minutes)), style = VortXTheme.type.cardTitle)
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        for (step in listOf(-60, -15, -1, 0, 1, 15, 60)) {
            val label = if (step == 0) stringResource(R.string.guide_edit_zero) else signed(step)
            val next = if (step == 0) 0 else minutes + step
            GuideEditorControl(tv, label, enabled = next in -720..720,
                description = stringResource(R.string.guide_edit_minutes, title, label)) { change(next) }
        }
    }
}
