package com.vortx.android.ui.search

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.data.SearchSavedTitles
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.person.CastMember
import com.vortx.android.search.normalizeForSuggestion
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.rememberRecommendations
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.forSpeech
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDimens
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.SearchViewModel

@Composable
internal fun SearchEditionConflict(tv: Boolean, dismiss: () -> Unit) {
    val close = remember { FocusRequester() }
    androidx.compose.material3.AlertDialog(
        onDismissRequest = dismiss,
        title = { Text(stringResource(R.string.search_intent_conflict_title)) },
        text = { Text(stringResource(R.string.search_intent_conflict_hint)) },
        confirmButton = {
            IntentChip(stringResource(R.string.search_intent_back), false, tv, Modifier.focusRequester(close), dismiss)
            if (tv) LaunchedEffect(close) { close.requestFocus() }
        },
    )
}

@Composable
internal fun searchEditionLine(item: MetaItem): String? =
    if (item.searchFacts == null) null else searchEditionLine(item, stringResource(R.string.search_intent_saved))

/** The editor and its sources belong to one viewer. Ordinary results never wait on these local reads. */
internal class SearchTitleAccess(
    val state: SearchTitleRefinement,
    val eligible: List<MetaItem>,
    val saved: SearchSavedTitles?,
    val current: () -> Boolean,
)

@Composable
internal fun rememberSearchTitleRefinement(
    query: String, controls: SearchViewModel.Controls, items: List<MetaItem>,
): SearchTitleAccess {
    val state = remember(query, controls.viewerGeneration) { SearchTitleRefinement() }
    val editing = state.applied.active || state.draft != null
    val edits = if (editing) rememberRecommendations() else null
    fun current() = edits != null && edits.current() && controls.acceptsRecommendations(edits.snapshot.owner.native)
    val snapshot = edits?.snapshot?.takeIf { current() }
    val eligible = remember(snapshot, items) { eligibleSearchTitles(items, snapshot) }
    val requested = state.applied.includeSaved || state.draft?.includeSaved == true
    val saved = if (requested && snapshot != null) key(state, snapshot) {
        val flow = remember { controls.savedTitles() }
        val result = flow.collectAsStateWithLifecycle(initialValue = null).value
        remember(result) {
            result?.let { matches ->
                SearchSavedTitles(eligibleSearchTitles(matches.items, snapshot)) { current() && matches.current() }
            }
        }
    } else null
    return SearchTitleAccess(state, eligible, saved, ::current)
}

internal fun SearchSavedTitles?.visibleTitles() = this?.takeIf { it.current() }?.items.orEmpty()

@Composable
internal fun SearchRefinementBar(
    state: SearchTitleRefinement, items: List<MetaItem>, saved: SearchSavedTitles?, query: String,
    people: List<CastMember>, onPerson: (CastMember) -> Unit, tv: Boolean, available: Boolean = true,
) {
    val edge = if (tv) TvDimens.edge else VortXTheme.spacing.edge
    val opener = remember { FocusRequester() }
    val actions = rememberLazyListState()
    var restore by remember { mutableStateOf(false) }
    val person = remember(query, people) { nearbySearchPerson(query, people) }
    val savedItems = saved.visibleTitles()
    val count = if (state.applied.active) state.display(items, savedItems).size else items.size
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        LazyRow(Modifier.focusGroup(), state = actions, contentPadding = PaddingValues(horizontal = edge, vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
            item("refine") {
                val label = if (state.applied.active) stringResource(R.string.search_intent_count, count)
                    else stringResource(R.string.search_intent_refine)
                IntentChip(label, state.applied.active, tv, Modifier.focusRequester(opener).testTag("refine-titles")) {
                    restore = true
                    state.edit()
                }
            }
            if (state.applied.active) item("reset") {
                IntentChip(stringResource(R.string.search_intent_reset), false, tv, Modifier.testTag("reset-titles")) {
                    state.reset()
                    restore = true
                }
            }
            if (person != null) item("person") {
                IntentChip(stringResource(R.string.search_intent_person, person.name.displayLabel()), false, tv,
                    Modifier.testTag("nearby-person")) { onPerson(person) }
            }
        }
        if (state.applied.active && !available) {
            Text(stringResource(R.string.search_intent_limited), style = VortXTheme.type.body, modifier = Modifier.padding(horizontal = edge))
        } else if (state.applied.includeSaved) LibraryStatus(saved, Modifier.padding(horizontal = edge))
        if (available && state.applied.active && count == 0 && !(state.applied.includeSaved && saved == null)) {
            Text(stringResource(R.string.search_intent_empty), style = VortXTheme.type.body,
                modifier = Modifier.padding(horizontal = edge).semantics { liveRegion = LiveRegionMode.Polite })
        }
    }
    val draft = state.draft
    if (draft != null) {
        TitleFilterDialog(state, draft, query, items, saved, tv, available)
    } else if (restore) {
        LaunchedEffect(opener) {
            if (tv) {
                actions.scrollToItem(0)
                withFrameNanos { }
                opener.requestFocus()
            }
            restore = false
        }
    }
}

@Composable
private fun TitleFilterDialog(
    state: SearchTitleRefinement, draft: SearchTitleFilter, query: String, items: List<MetaItem>,
    saved: SearchSavedTitles?, tv: Boolean, available: Boolean,
) {
    val first = remember { FocusRequester() }
    val edge = if (tv) TvDimens.edge else VortXTheme.spacing.md
    val library = if (draft.includeSaved) saved.visibleTitles() else emptyList()
    val candidates = remember(items, library) { items + library }
    val count = state.display(items, library, draft).size
    Dialog(onDismissRequest = state::cancel, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.widthIn(max = if (tv) 960.dp else 640.dp).fillMaxWidth()
            .background(VortXTheme.colors.surface1).padding(vertical = VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
            Text(stringResource(R.string.search_intent_refine), style = VortXTheme.type.sectionTitle,
                modifier = Modifier.padding(horizontal = edge).semantics { heading() })
            LazyRow(Modifier.focusGroup(), contentPadding = PaddingValues(horizontal = edge, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                item {
                    IntentChip(if (available) stringResource(R.string.search_intent_apply, count) else stringResource(R.string.search_intent_back), true, tv,
                        Modifier.focusRequester(first).testTag("apply-titles")) { if (available) state.apply() else state.cancel() }
                }
                item {
                    IntentChip(stringResource(R.string.search_intent_cancel), false, tv,
                        Modifier.testTag("cancel-titles")) { state.cancel() }
                }
                item {
                    IntentChip(stringResource(R.string.search_intent_reset), false, tv) { state.change(SearchTitleFilter()) }
                }
            }
            Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
                val inset = Modifier.padding(horizontal = edge)
                if (!available) {
                    Text(stringResource(R.string.search_intent_limited), style = VortXTheme.type.body, modifier = inset)
                    return@Column
                }
                Text(stringResource(R.string.search_intent_hint), style = VortXTheme.type.body, modifier = inset)
                IntentChip(stringResource(R.string.search_intent_library), draft.includeSaved, tv,
                    inset.testTag("include-saved")) { state.change(draft.copy(includeSaved = !draft.includeSaved)) }
                if (draft.includeSaved) LibraryStatus(saved, inset)
                OutlinedTextField(draft.title, { if (it.length <= 160) state.change(draft.copy(title = it)) },
                    singleLine = true, label = { Text(stringResource(R.string.search_intent_title)) },
                    modifier = inset.fillMaxWidth().testTag("alternate-name"))
                val aliases = remember(candidates, query) {
                    val needle = normalizeForSuggestion(query)
                    candidates.flatMap { it.searchFacts?.aliases.orEmpty() }.distinct()
                        .sortedByDescending { needle in normalizeForSuggestion(it) }
                }
                Choices(R.string.search_intent_aliases, aliases, draft.title, tv) {
                    state.change(draft.copy(title = it.orEmpty()))
                }
                val types = listOf(MediaType.MOVIE, MediaType.SERIES)
                val movie = stringResource(R.string.discover_draw_movie)
                val series = stringResource(R.string.discover_draw_series)
                Choices(R.string.search_intent_type, types, draft.type, tv, { if (it == MediaType.MOVIE) movie else series }) { type ->
                    state.change(draft.copy(type = type, season = draft.season.takeIf { type == MediaType.SERIES }))
                }
                val facts = remember(candidates) { candidates.mapNotNull { it.searchFacts } }
                Choices(R.string.search_intent_year, facts.mapNotNull { it.year }.distinct().sortedDescending(), draft.year, tv) {
                    state.change(draft.copy(year = it))
                }
                val seasons = (facts.flatMap { it.seasons } + candidates.mapNotNull { it.preferredEpisode?.season })
                    .distinct().sorted()
                val specials = stringResource(R.string.search_intent_specials)
                Choices(R.string.search_intent_season, seasons, draft.season, tv, { if (it == 0) specials else it.toString() }) {
                    state.change(draft.copy(season = it, type = if (it != null) MediaType.SERIES else draft.type))
                }
                Choices(R.string.search_intent_region, facts.flatMap { it.regions }.distinct().sorted(), draft.region, tv) {
                    state.change(draft.copy(region = it))
                }
                Choices(R.string.search_intent_edition, facts.mapNotNull { it.edition }.distinct(), draft.edition, tv) {
                    state.change(draft.copy(edition = it))
                }
            }
        }
        if (tv) LaunchedEffect(first) { withFrameNanos { }; first.requestFocus() }
    }
}

@Composable
private fun <T : Any> Choices(
    title: Int, values: List<T>, selection: T?, tv: Boolean, label: (T) -> String = { it.toString() }, change: (T?) -> Unit,
) {
    val heading = stringResource(title)
    val edge = if (tv) TvDimens.edge else VortXTheme.spacing.md
    Column {
        Text(heading, style = VortXTheme.type.label, modifier = Modifier.padding(horizontal = edge).semantics { heading() })
        if (values.isEmpty()) {
            Text(stringResource(R.string.search_intent_unknown), style = VortXTheme.type.body,
                color = VortXTheme.colors.textSecondary, modifier = Modifier.padding(horizontal = edge))
        } else {
            LazyRow(Modifier.focusGroup(), contentPadding = PaddingValues(horizontal = edge, vertical = 4.dp),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                items(values) { value ->
                    val text = label(value).searchDisplayLabel() ?: return@items
                    IntentChip(text, selection == value, tv, Modifier.semantics { contentDescription = "$heading, ${text.forSpeech()}" }) {
                        change(value.takeUnless { it == selection })
                    }
                }
            }
        }
    }
}

@Composable
private fun LibraryStatus(saved: SearchSavedTitles?, modifier: Modifier) {
    val status = when {
        saved == null -> R.string.search_intent_library_pending
        !saved.current() -> R.string.search_intent_library_missing
        else -> return
    }
    Text(stringResource(status), style = VortXTheme.type.body, modifier = modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

@Composable
private fun IntentChip(
    label: String, selected: Boolean, tv: Boolean, modifier: Modifier = Modifier, onClick: () -> Unit,
) {
    val target = modifier.widthIn(max = if (tv) 520.dp else 290.dp).heightIn(min = 48.dp)
    if (tv) TvFilterChip(label, selected, onClick, modifier = target)
    else Chip(label, selected, onClick, modifier = target)
}

/** Read-only local choices. No metadata resolution, artwork requests or mutation menus on saved matches. */
@Composable
internal fun RefinedTitleRail(
    section: SearchResultSection, query: String, filter: SearchTitleFilter, tv: Boolean, onItem: (MetaItem) -> Unit,
) {
    val edge = if (tv) TvDimens.edge else VortXTheme.spacing.edge
    val needle = remember(query, filter.title) { normalizeForSuggestion(filter.title.ifBlank { query }) }
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        Text(stringResource(requireNotNull(section.kind).titleResourceId), style = VortXTheme.type.sectionTitle,
            modifier = Modifier.padding(horizontal = edge).semantics { heading() })
        LazyRow(Modifier.focusGroup(), contentPadding = PaddingValues(horizontal = edge, vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
            itemsIndexed(section.items, key = ::indexedSearchResultKey) { _, item ->
                var focused by remember { mutableStateOf(false) }
                val colors = VortXTheme.colors
                val shape = VortXShapes.control
                val alias = item.searchFacts?.aliases?.firstOrNull { needle in normalizeForSuggestion(it) }?.searchDisplayLabel()
                Column(Modifier.width(if (tv) 304.dp else 232.dp).clip(shape).background(colors.control)
                    .border(if (focused) 3.dp else 1.dp, if (focused) colors.accentBright else colors.hairline, shape)
                    .onFocusChanged { focused = it.isFocused }
                    .clickable(role = Role.Button) { onItem(item) }
                    .padding(VortXTheme.spacing.md), verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                    Text(item.name.displayLabel(), style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    if (alias != null) Text(stringResource(R.string.search_intent_also, alias), style = VortXTheme.type.body,
                        color = colors.textSecondary, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    searchEditionLine(item)?.let {
                        Text(it, style = VortXTheme.type.label, color = colors.textSecondary,
                            maxLines = 3, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        }
    }
}
