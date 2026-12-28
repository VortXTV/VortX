package com.vortx.android.ui.details

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.advisories.AdvisoryViewer
import com.vortx.android.catalog.FinancialsClient
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.person.CastMember
import com.vortx.android.person.PersonSeed
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ratings.MdbListRatings
import com.vortx.android.ratings.RatingsFormat
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.EpisodeNavigation
import com.vortx.android.ui.components.chartFocus
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.readingBlocks
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel

internal class DetailPage(
    initial: DetailPreferences, admitted: () -> Boolean,
    private val write: ((DetailPreferences, DetailPreferences) -> Boolean)? = null,
) {
    private var retired = false
    val current: () -> Boolean = { !retired && admitted() }
    fun retire() { retired = true }

    var options by mutableStateOf(initial)
        private set
    val editable get() = write != null && current()

    fun save(next: DetailPreferences): Boolean {
        if (!current() || write?.invoke(options, next) != true) return false
        options = next
        return true
    }
}

/** Never flash a synopsis or headshot while a returning viewer's local settings are being read. */
@Composable
internal fun rememberDetailPage(
    vm: DetailViewModel, detail: MetaDetail?, viewer: AdvisoryViewer?, tv: Boolean = false,
): DetailPage {
    val profiles = ProfileStore.sharedOrNull()
    val access = profiles?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val roster = profiles?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val waiting = profiles != null && viewer == null && (roster == null || profiles.isUnrestrictedAdult(roster))
    val latest by rememberUpdatedState(detail)
    val page = remember(vm, detail?.type, detail?.id, viewer, access, waiting, tv) {
        val stored = viewer?.detailOptions(tv)
        fun current() = profiles?.preparedPlaybackAccess === access && vm.isRouteAdmissionCurrent() &&
            (vm.meta.value as? UiState.Success)?.data === latest && viewer?.current?.invoke() != false
        if (viewer != null && stored != null && access != null) {
            DetailPage(stored, ::current) { before, after -> viewer.saveDetailOptions(before, after, tv, ::current) }
        } else {
            val masked = waiting || viewer != null || profiles != null && access == null
            DetailPage(if (masked) DetailPreferences.masked else DetailPreferences.read(null, tv), ::current)
        }
    }
    DisposableEffect(page) { onDispose { page.retire() } }
    return page
}

@Composable
internal fun detailMoney(detail: MetaDetail?, fetched: FinancialsClient.Financials?, enabled: Boolean): String? {
    if (!enabled || detail?.type != MediaType.MOVIE || detail.liveEvidence) return null
    val budget = stringResource(R.string.detail_read_budget)
    val revenue = stringResource(R.string.detail_read_revenue)
    val record = mergedMoney(detail.information?.money, fetched) ?: return null
    return FinancialsClient.financialsText(record, budget, revenue)
}

/** Page only the already filtered inventory. Each changed list owns a fresh cursor and rail. */
@Composable
internal fun RelatedPages(
    titles: List<MetaItem>, tv: Boolean, modifier: Modifier, rail: @Composable (List<MetaItem>) -> Unit,
) {
    var index by remember(titles) { mutableIntStateOf(0) }
    val page = relatedPage(titles, index)
    if (page.total > 1) {
        FlowRow(modifier, horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)) {
            ReadButton(tv, stringResource(R.string.detail_read_previous), enabled = page.index > 0) { index-- }
            Text(stringResource(R.string.detail_read_page, page.index + 1, page.total),
                Modifier.align(Alignment.CenterVertically).semantics { liveRegion = LiveRegionMode.Polite },
                style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
            ReadButton(tv, stringResource(R.string.detail_read_next), enabled = page.index + 1 < page.total) { index++ }
        }
    }
    key(page.index) { rail(page.rows) }
}

@Composable
internal fun DetailReadingControl(
    page: DetailPage, detail: MetaDetail, tv: Boolean, synopsis: String?, ratings: MdbListRatings?,
    money: String?, members: List<CastMember>, navigation: EpisodeNavigation,
    visibleEpisodes: () -> List<Episode>, manual: () -> Boolean,
    onPerson: (PersonSeed) -> Unit, onJump: (Episode) -> Unit,
) {
    if (detail.type != MediaType.MOVIE && detail.type != MediaType.SERIES || detail.liveEvidence) return
    ReaderTrigger(page, tv, null, manual, page.current) { close, leave ->
        val options = page.options
        val cast = options.titleCredits(detail, members, page.editable)
        val author = if (options.hideCast || !page.editable) emptyList() else detail.directors
        val writers = if (options.hideCast || !page.editable) emptyList() else detail.writers
        val shown = if (options.hideCast || !page.editable || detail.information == null) emptyList() else visibleEpisodes()
        ReaderDialog(page, tv, detail.name.displayLabel(), options.synopsis(synopsis), ratings, money,
            cast, author, writers, false, detail.information?.originalBackdrop != null,
            appearances = { detail.appearances(it, navigation, shown, options.hideCast) },
            onPerson = { if (page.editable && page.options.showCredits()) { leave(); onPerson(it) } },
            onJump = { target ->
                if (page.editable && page.options.showCredits() && navigation.visible(target) && visibleEpisodes().any { it === target }) {
                    leave()
                    onJump(target)
                }
            }, close = close)
    }
}

@Composable
internal fun EpisodeReadingControl(
    page: DetailPage, detail: MetaDetail, episode: Episode, tv: Boolean, navigation: EpisodeNavigation,
    members: List<CastMember>, manual: () -> Boolean, current: () -> Boolean, onPerson: (PersonSeed) -> Unit,
) {
    if (!navigation.visible(episode) || detail.liveEvidence) return
    val text = navigation.synopsis(episode)?.takeIf { it.isNotBlank() && !page.options.hideText }
    val scores = detail.readingScores(episode, navigation)
    val hasGuests = page.options.showCredits() && !detail.information?.episode(episode)?.guests.isNullOrEmpty() && page.editable
    if (text == null && scores == null && !hasGuests) return
    val code = stringResource(R.string.detail_read_episode_code, episode.season, episode.episode)
    ReaderTrigger(page, tv, code, manual, current) { close, leave ->
        val cast = page.options.episodeCredits(detail, episode, members, page.editable, veiled = !navigation.visible(episode))
        ReaderDialog(page, tv, "$code · ${episode.title.displayLabel()}", text, scores, null, cast, emptyList(), emptyList(),
            true, false, appearances = { emptyList() },
            onPerson = { if (page.editable && current() && page.options.showCredits()) { leave(); onPerson(it) } }, onJump = {}, close = close)
    }
}

@Composable
private fun ReaderTrigger(
    page: DetailPage, tv: Boolean, episode: String?, manual: () -> Boolean, current: () -> Boolean,
    body: @Composable (close: () -> Unit, leave: () -> Unit) -> Unit,
) {
    var open by remember(page, episode) { mutableStateOf(false) }
    var restore by remember(page, episode) { mutableStateOf(false) }
    val trigger = remember { FocusRequester() }
    val mode = LocalInputModeManager.current
    val label = stringResource(if (episode == null) R.string.detail_read_open else R.string.detail_read_episode)
    ReadButton(tv, label, Modifier.focusRequester(trigger), description = episode) {
        if (page.current() && current() && manual() && current() && page.current()) open = true
    }
    if (open && current() && page.current()) {
        LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { open = false }
        body({ open = false; restore = tv || mode.inputMode == InputMode.Keyboard }, { open = false })
    }
    LaunchedEffect(restore) {
        if (restore) {
            withFrameNanos { }
            restore = false
            if (current() && page.current()) {
                try { trigger.requestFocus() } catch (_: IllegalStateException) { /* The row left the page. */ }
            }
        }
    }
}

@Composable
private fun ReaderDialog(
    page: DetailPage, tv: Boolean, heading: String, synopsis: String?, ratings: MdbListRatings?, money: String?,
    cast: List<ReadingCredit>, directors: List<String>, writers: List<String>, episode: Boolean, artChoice: Boolean,
    appearances: (CastMember) -> List<Episode>, onPerson: (PersonSeed) -> Unit, onJump: (Episode) -> Unit, close: () -> Unit,
) {
    val colors = VortXTheme.colors
    var editing by remember { mutableStateOf(false) }
    val dismiss = { if (editing) editing = false else close() }
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false,
        securePolicy = SecureFlagPolicy.SecureOn)) {
        Column(Modifier.windowInsetsPadding(WindowInsets.safeDrawing).padding(12.dp).widthIn(max = 720.dp)
            .fillMaxWidth().heightIn(max = 720.dp).background(colors.surface1, VortXShapes.card).padding(18.dp)
            .onPreviewKeyEvent {
                if (it.type != KeyEventType.KeyDown || it.key != Key.Escape) false
                else { if (it.nativeKeyEvent.repeatCount == 0) dismiss(); true }
            }, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            val entry = remember { FocusRequester() }
            LaunchedEffect(editing) { withFrameNanos { }; entry.requestFocus() }
            if (editing) {
                DetailOptions(page, tv, artChoice, entry, cancel = { editing = false }, close = close)
            } else {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    ReadButton(tv, stringResource(R.string.detail_read_close), Modifier.focusRequester(entry), dialog = true, click = close)
                    if (page.editable && !episode)
                        ReadButton(tv, stringResource(R.string.detail_read_options), dialog = true) { editing = true }
                }
                val blocks = remember(synopsis) { synopsis?.readingBlocks().orEmpty() }
                LazyColumn(Modifier.weight(1f, fill = false), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    item { ReadingText(heading, title = true) }
                    items(blocks) { ReadingText(it.displayLabel(multiline = true, fullReader = true)) }
                    ratings?.let { scores -> item {
                        ReadingText(RatingsFormat.tokens(scores).joinToString("  ·  ") { "${it.label} ${it.value}" })
                    } }
                    if (money != null) item { ReadingText(money) }
                    if (cast.isNotEmpty()) {
                        item { ReadingText(stringResource(if (episode) R.string.detail_read_guests else R.string.detail_read_cast), true) }
                        items(cast) { credit ->
                            val person = credit.member
                            val text = listOfNotNull(credit.name, credit.role).joinToString(" · ") { it.displayLabel() }
                            if (person == null) ReadingText(text)
                            else {
                                Text(text, style = VortXTheme.type.body, color = colors.accentBright,
                                    modifier = Modifier.fillMaxWidth().chartFocus()
                                        .clickable(role = Role.Button, onClickLabel = stringResource(R.string.detail_read_person)) {
                                            onPerson(PersonSeed(person.id, person.name, person.profileUrl))
                                        }.heightIn(min = 48.dp).padding(10.dp))
                                val rows = appearances(person)
                                if (rows.isNotEmpty()) {
                                    androidx.compose.foundation.lazy.LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        items(rows) { row ->
                                            val code = stringResource(R.string.detail_read_episode_code, row.season, row.episode)
                                            ReadButton(tv, code, dialog = true,
                                                description = stringResource(R.string.detail_read_appearance, code)) { onJump(row) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (directors.isNotEmpty()) item {
                        ReadingText(stringResource(R.string.detail_read_directors, directors.joinToString(", ") { it.displayLabel() }))
                    }
                    if (writers.isNotEmpty()) item {
                        ReadingText(stringResource(R.string.detail_read_writers, writers.joinToString(", ") { it.displayLabel() }))
                    }
                    if (synopsis == null && ratings == null && money == null && cast.isEmpty() && directors.isEmpty() &&
                        writers.isEmpty()) item { ReadingText(stringResource(R.string.detail_read_empty)) }
                }
            }
        }
    }
}

/** The focused text scrolls a line at a time until its edge, then hands the D-pad back to the list. */
@Composable
private fun ReadingText(value: String, title: Boolean = false) {
    val scroll = rememberScrollState()
    Text(value, style = if (title) VortXTheme.type.cardTitle else VortXTheme.type.body, color = VortXTheme.colors.textPrimary,
        modifier = Modifier.fillMaxWidth().heightIn(max = 208.dp).chartFocus()
            .onPreviewKeyEvent { event ->
                if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                val step = when (event.key) {
                    Key.DirectionDown -> 1
                    Key.DirectionUp -> -1
                    else -> return@onPreviewKeyEvent false
                }
                scroll.dispatchRawDelta(step * (scroll.viewportSize / 4f).coerceAtLeast(1f)) != 0f
            }.semantics { if (title) heading() }.focusable().verticalScroll(scroll).padding(8.dp))
}

@Composable
private fun ColumnScope.DetailOptions(
    page: DetailPage, tv: Boolean, artChoice: Boolean, entry: FocusRequester, cancel: () -> Unit, close: () -> Unit,
) {
    var draft by remember { mutableStateOf(page.options) }
    var failed by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    FlowRow(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        ReadButton(tv, stringResource(R.string.detail_read_cancel), Modifier.focusRequester(entry), dialog = true, click = cancel)
        ReadButton(tv, stringResource(R.string.detail_read_save), enabled = draft != page.options, dialog = true) {
            if (page.save(draft)) close() else failed = true
        }
    }
    if (failed) Text(stringResource(R.string.detail_read_failed), color = colors.danger,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
    LazyColumn(Modifier.weight(1f, fill = false), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item { ReadingText(stringResource(R.string.detail_read_scope)) }
        item { DetailSwitch(R.string.detail_read_hide_text, draft.hideText) { draft = draft.copy(hideText = it) } }
        item { DetailSwitch(R.string.detail_read_hide_cast, draft.hideCast) { draft = draft.copy(hideCast = it) } }
        if (artChoice || draft.originalArt) item {
            DetailSwitch(R.string.detail_read_original, draft.originalArt) { draft = draft.copy(originalArt = it) }
        }
        item { ReadingText(stringResource(R.string.detail_read_order), true) }
        items(draft.sections, key = { it.name }) { section ->
            val index = draft.sections.indexOf(section)
            val name = stringResource(when (section) {
                DetailSection.STORY -> R.string.detail_read_story
                DetailSection.PROVIDERS -> R.string.detail_read_providers
                DetailSection.CAST -> R.string.detail_read_cast
                DetailSection.EPISODES -> R.string.detail_read_episodes
                DetailSection.RELATED -> R.string.detail_read_related
            })
            val label = stringResource(R.string.detail_read_position, index + 1, name)
            Text(label, style = VortXTheme.type.body, color = colors.textPrimary,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                ReadButton(tv, stringResource(R.string.detail_read_up), enabled = index > 0, description = label, dialog = true) {
                    draft = draft.move(section, -1)
                }
                ReadButton(tv, stringResource(R.string.detail_read_down), enabled = index < draft.sections.lastIndex,
                    description = label, dialog = true) { draft = draft.move(section, 1) }
            }
        }
    }
}

@Composable
private fun DetailSwitch(label: Int, checked: Boolean, change: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().chartFocus().toggleable(checked, role = Role.Switch, onValueChange = change).padding(8.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(stringResource(label), Modifier.weight(1f), style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary)
        Switch(checked, onCheckedChange = null)
    }
}

@Composable
private fun ReadButton(
    tv: Boolean, label: String, modifier: Modifier = Modifier, enabled: Boolean = true,
    description: String? = null, dialog: Boolean = false, click: () -> Unit,
) {
    val target = modifier.heightIn(min = 48.dp)
    if (tv) TvFilterChip(label, false, click, target, enabled = enabled, stateDescription = description, dialog = dialog)
    else Chip(label, false, click, target.chartFocus(), enabled = enabled, stateDescription = description, dialog = dialog)
}
