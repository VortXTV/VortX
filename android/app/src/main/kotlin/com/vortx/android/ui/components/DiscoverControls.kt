package com.vortx.android.ui.components

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.maxLengthReject
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.catalog.DiscoverRegion
import com.vortx.android.data.DiscoverDraws
import com.vortx.android.data.SavedDiscoverDraw
import com.vortx.android.foryou.ForYouEra
import com.vortx.android.foryou.ForYouGenre
import com.vortx.android.foryou.ForYouStore
import com.vortx.android.foryou.ForYouText
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.RecommendationSnapshot
import com.vortx.android.model.DiscoverDraw
import com.vortx.android.model.DiscoverMood
import com.vortx.android.model.DiscoverQuery
import com.vortx.android.model.DiscoverShortcut
import com.vortx.android.model.DiscoverTaste
import com.vortx.android.model.GenreFilterState
import com.vortx.android.model.MediaType
import com.vortx.android.model.DiscoverRefinement
import com.vortx.android.model.DiscoverResult
import com.vortx.android.model.DiscoverStage
import com.vortx.android.model.DiscoverStatus
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.screens.DiscoverFilterSheet
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDiscoverFilterPanel
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DiscoverViewModel
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.isActive

internal class DiscoverTools(
    val query: DiscoverQuery,
    val shown: List<MetaItem>,
    val dialogOpen: Boolean,
    val localOnly: Boolean,
    val edit: () -> Unit,
    val clear: () -> Unit,
    val pick: (() -> Unit)?,
) {
    val isActive get() = query.activeCount > 0
}

internal class DiscoverDrawAccess(
    val saved: DiscoverDraws,
    val recommendations: RecommendationSnapshot,
    val result: DiscoverResult,
    val current: () -> Boolean,
)

/** Draw only from a visible, admitted catalogue. A lost adult/profile permission removes the whole drawer. */
@Composable
private fun rememberDrawAccess(viewModel: DiscoverViewModel, result: DiscoverResult): DiscoverDrawAccess? {
    val row = result.catalogRow ?: return null
    val native = result.owner ?: return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val manager = app.syncManager ?: return null
    val paused by manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle()
    if (paused) return null
    val layout = rememberHomeLayout() ?: return null
    val edits = rememberRecommendations() ?: return null
    val preferences = HomeRailPreferences.shared(app)
    val rails by preferences.state.collectAsStateWithLifecycle()
    if (HomeRail.ADDON_CATALOGS in rails.hidden || !layout.visible(row)) return null
    return remember(viewModel, result, layout, edits, preferences, manager) {
        DiscoverDrawAccess(preferences.discoverDraws, edits.snapshot, result) {
            app.syncManager === manager && !manager.pickerFileRecoveryPaused.value &&
                viewModel.isCurrentDiscover(result) && edits.snapshot.owner.native == native &&
                layout.owner.admitsNative(native.principal, native.profileId) && edits.current() &&
                layout.isSnapshotCurrent() && HomeRail.ADDON_CATALOGS !in preferences.state.value.hidden
        }
    }.takeIf { it.current() }
}

/** Reproject at an exact release boundary, on calendar changes and when returning from the background. */
@Composable
private fun rememberReleaseChange(result: DiscoverResult): Long {
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    return produceState(0L, lifecycle, result) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            val changes = MutableStateFlow(0L)
            val listener = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) { changes.value++ }
            }
            ContextCompat.registerReceiver(context, listener, IntentFilter(Intent.ACTION_DATE_CHANGED).apply {
                addAction(Intent.ACTION_TIME_CHANGED)
                addAction(Intent.ACTION_TIMEZONE_CHANGED)
            }, ContextCompat.RECEIVER_NOT_EXPORTED)
            try {
                changes.collectLatest {
                    while (isActive) {
                        val time = Clock.fixed(Instant.now(), java.time.ZoneId.systemDefault())
                        val nextYear = java.time.Year.now(time).plusYears(1).atDay(1).atStartOfDay(time.zone).toInstant()
                        val next = result.items.mapNotNull { it.discoverFacts?.nextBoundary(time) }.minOrNull()
                            ?.let { minOf(it, nextYear) } ?: nextYear
                        value++
                        delay(Duration.between(Instant.now(), next).toMillis().coerceAtLeast(1))
                    }
                }
            } finally { context.unregisterReceiver(listener) }
        }
    }.value
}

@Composable
internal fun rememberDiscoverTools(
    viewModel: DiscoverViewModel, result: DiscoverResult?, tv: Boolean, onItem: (MetaItem) -> Unit,
): DiscoverTools {
    val context = LocalContext.current.applicationContext
    val filters by viewModel.advancedFilters.collectAsStateWithLifecycle()
    val extra by viewModel.refinement.collectAsStateWithLifecycle()
    val localOnly = viewModel.localOnly.collectAsStateWithLifecycle().value
    val query = remember(filters, extra) { DiscoverQuery(filters, extra) }
    val timed = extra.stage != null || extra.taste.eras.isNotEmpty() || localOnly && filters.upcomingOnly
    val change = if (result != null && timed) rememberReleaseChange(result) else 0L
    val access = result?.let { rememberDrawAccess(viewModel, it) }
    val tasting = extra.taste.activeCount > 0
    val region = if (tasting) rememberShelfRegion() else null
    val shown = remember(result, query, change, localOnly, if (tasting) access else null, region) {
        when {
            result == null -> emptyList()
            !tasting -> viewModel.filteredItems(result)
            access == null -> emptyList()
            else -> DiscoverDraw(result.items, query, access.recommendations, Clock::systemDefaultZone, region,
                access.current).tasteResults()
        }
    }
    fun currentQuery() = viewModel.localOnly.value == localOnly && viewModel.advancedFilters.value == query.filters &&
        viewModel.refinement.value == query.refinement
    var editing by remember(viewModel, result?.owner, access?.recommendations?.owner) { mutableStateOf(false) }
    var drawing by remember(access, query, change, localOnly) { mutableStateOf<DiscoverDraw?>(null) }
    if (result != null && editing) {
        val draft = remember(query, result.owner, localOnly) { DiscoverFilterDraft(query, localOnly) }
        val genres = remember(result, draft.filters.includedGenres, draft.filters.excludedGenres) {
            (viewModel.advancedGenreOptions(result) + draft.filters.includedGenres + draft.filters.excludedGenres).distinct()
        }
        val seasons = viewModel.showsAdvancedSeasonFilters(result)
        val dismiss = { editing = false }
        val apply = {
            if (draft.valid && currentQuery() && access?.current?.invoke() != false) {
                viewModel.applyDiscoverQuery(result, draft.query, draft.restored)
            }
            editing = false
        }
        if (tv) TvDiscoverFilterPanel(draft, genres, seasons, access, apply, dismiss)
        else DiscoverFilterSheet(draft, genres, seasons, access, apply, dismiss)
    }
    drawing?.let { draw ->
        DiscoverPickDialog(tv, draw, onDismiss = { drawing = null }) {
            drawing = null
            if (tv) viewModel.rememberGridReturn(it)
            onItem(it)
        }
    }
    val pick: (() -> Unit)? = access?.let {
        {
            if (access.current() && currentQuery()) {
                val region = DiscoverRegion.effective(context)
                drawing = DiscoverDraw(shown, query, access.recommendations, Clock::systemDefaultZone, region) {
                    access.current() && currentQuery() && DiscoverRegion.effective(context) == region
                }
            }
        }
    }
    return DiscoverTools(query, shown, editing || drawing != null, localOnly, { editing = true },
        { if (result != null) viewModel.applyDiscoverQuery(result, DiscoverQuery()) }, pick)
}

/** Deliberately unsaved drafts. Dismiss, Back and a viewer change discard all edits without side effects. */
internal class DiscoverFilterDraft(initial: DiscoverQuery, localOnly: Boolean = false) {
    var filters by mutableStateOf(initial.filters)
    var all by mutableStateOf(TextFieldState(initial.refinement.all))
    var any by mutableStateOf(TextFieldState(initial.refinement.any))
    var exclude by mutableStateOf(TextFieldState(initial.refinement.exclude))
    var votes by mutableStateOf(TextFieldState(initial.refinement.minVotes?.toString().orEmpty()))
    var status by mutableStateOf(initial.refinement.status)
    var stage by mutableStateOf(initial.refinement.stage)
    var taste by mutableStateOf(initial.refinement.taste)
    var restored by mutableStateOf(localOnly)
        private set

    val query by derivedStateOf {
        DiscoverQuery(filters, DiscoverRefinement(all.text.toString(), any.text.toString(), exclude.text.toString(),
            votes.text.toString().toIntOrNull(), status, stage, taste))
    }
    val valid get() = (votes.text.isEmpty() || votes.text.all { it in '0'..'9' } && votes.text.toString().toIntOrNull() != null) &&
        query.refinement.valid
    val active get() = query.activeCount > 0 || !valid

    fun replace(next: DiscoverQuery = DiscoverQuery()) {
        filters = next.filters
        all = TextFieldState(next.refinement.all)
        any = TextFieldState(next.refinement.any)
        exclude = TextFieldState(next.refinement.exclude)
        votes = TextFieldState(next.refinement.minVotes?.toString().orEmpty())
        status = next.refinement.status
        stage = next.refinement.stage
        taste = next.refinement.taste
        restored = next.activeCount > 0
    }
}

@Composable
private fun Choice(
    label: String, tv: Boolean, selected: Boolean = false, enabled: Boolean = true,
    modifier: Modifier = Modifier, onClick: () -> Unit,
) {
    if (tv) TvFilterChip(label, selected, onClick, modifier, enabled = enabled, dialog = true)
    else Chip(label, selected, onClick, modifier, enabled = enabled, dialog = true)
}

@Composable
private fun Choices(content: @Composable () -> Unit) {
    FlowRow(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) { content() }
}

@Composable
private fun Heading(label: Int) {
    Text(stringResource(label), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
}

@Composable
internal fun DiscoverRefinementFields(
    draft: DiscoverFilterDraft, access: DiscoverDrawAccess?, tv: Boolean, modifier: Modifier = Modifier,
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        if (access != null) {
            SavedDraws(draft, access, tv)
            DiscoverTasteFields(draft, tv, access)
        }
        Heading(R.string.discover_words)
        Text(stringResource(R.string.discover_words_hint), style = VortXTheme.type.label,
            color = VortXTheme.colors.textSecondary)
        val input = InputTransformation.maxLengthReject(DiscoverRefinement.MAX_TEXT)
        SingleLineFormField(draft.all, stringResource(R.string.discover_words_all), tv, Modifier.testTag("discover-all"), input = input)
        SingleLineFormField(draft.any, stringResource(R.string.discover_words_any), tv, Modifier.testTag("discover-any"), input = input)
        SingleLineFormField(draft.exclude, stringResource(R.string.discover_words_exclude), tv, Modifier.testTag("discover-exclude"), input = input)
        SingleLineFormField(draft.votes, stringResource(R.string.discover_votes_min), tv, Modifier.testTag("discover-votes"),
            input = InputTransformation.maxLengthReject(10))
        if (!draft.valid) Text(stringResource(R.string.discover_votes_invalid),
            color = VortXTheme.colors.danger, style = VortXTheme.type.label)
        Text(stringResource(R.string.discover_facts_hint), style = VortXTheme.type.label,
            color = VortXTheme.colors.textSecondary)
        Heading(R.string.discover_status)
        Choices {
            DiscoverStatus.entries.forEach { status ->
                val label = when (status) {
                    DiscoverStatus.RETURNING -> R.string.discover_status_returning
                    DiscoverStatus.RUNNING -> R.string.discover_status_running
                    DiscoverStatus.ENDED -> R.string.discover_status_ended
                    DiscoverStatus.CANCELED -> R.string.discover_status_canceled
                    DiscoverStatus.PLANNED -> R.string.discover_status_planned
                    DiscoverStatus.PRODUCTION -> R.string.discover_status_production
                    DiscoverStatus.PILOT -> R.string.discover_status_pilot
                }
                Choice(stringResource(label), tv, draft.status == status, modifier = Modifier.testTag("discover-${status.name}")) {
                    draft.status = status.takeUnless { it == draft.status }
                    if (draft.status != null && draft.taste.kind == MediaType.MOVIE)
                        draft.taste = draft.taste.copy(kind = MediaType.SERIES)
                    draft.stage = null
                }
            }
        }
        Heading(R.string.discover_stage)
        Choices {
            DiscoverStage.entries.forEach { stage ->
                val label = when (stage) {
                    DiscoverStage.ANNOUNCED -> R.string.discover_stage_announced
                    DiscoverStage.THEATRICAL -> R.string.discover_stage_theatrical
                    DiscoverStage.HOME -> R.string.discover_stage_home
                }
                Choice(stringResource(label), tv, draft.stage == stage, modifier = Modifier.testTag("discover-${stage.name}")) {
                    draft.stage = stage.takeUnless { it == draft.stage }
                    if (draft.stage != null && draft.taste.kind == MediaType.SERIES)
                        draft.taste = draft.taste.copy(kind = MediaType.MOVIE)
                    draft.status = null
                }
            }
        }
    }
}

@Composable
private fun SavedDraws(draft: DiscoverFilterDraft, access: DiscoverDrawAccess, tv: Boolean) {
    val viewer = access.recommendations.owner
    val revision = access.saved.revision.collectAsStateWithLifecycle().value
    val entries = remember(viewer, revision) { access.saved.read(viewer) }
    var showHome by remember(viewer) { mutableStateOf(false) }
    var preview by remember(access, draft.query) { mutableStateOf(false) }
    var naming by remember(viewer) { mutableStateOf(false) }
    var removing by remember(viewer) { mutableStateOf<SavedDiscoverDraw?>(null) }
    var failed by remember(viewer) { mutableStateOf(false) }
    fun changed(ok: Boolean) {
        failed = !ok
        removing = null
        if (ok) naming = false
    }
    if (entries.isNotEmpty()) Heading(R.string.discover_draws)
    if (naming || entries.isNotEmpty()) Text(stringResource(R.string.discover_draws_hint),
        style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
    if (entries.isNotEmpty()) Choices {
        for (entry in entries) {
            Choice(entry.name, tv, selected = draft.query == entry.query) {
                if (access.current() && entry in access.saved.read(viewer) && access.current()) {
                    draft.replace(entry.query)
                    removing = null
                    naming = false
                }
            }
        }
    }
    val chosen = entries.firstOrNull { it.query == draft.query }
    Choices {
        if (chosen != null) {
            Choice(stringResource(if (chosen.home) R.string.discover_home_remove else R.string.discover_home_add), tv,
                modifier = Modifier.testTag("discover-home-toggle")) {
                changed(access.current() && access.saved.setHome(viewer, entries, chosen, !chosen.home))
            }
            Choice(stringResource(R.string.discover_draw_remove, chosen.name), tv) { removing = chosen }
        } else {
            Choice(stringResource(R.string.discover_draw_save), tv,
                enabled = draft.active && draft.valid && entries.size < DiscoverDraws.LIMIT) { showHome = false; naming = true }
            Choice(stringResource(R.string.discover_home_add), tv, modifier = Modifier.testTag("discover-home-new"),
                enabled = draft.active && draft.valid && entries.size < DiscoverDraws.LIMIT) { showHome = true; naming = true }
        }
    }
    if (draft.active && draft.valid) {
        Choices {
            Choice(stringResource(R.string.discover_why), tv, modifier = Modifier.testTag("discover-why")) {
                if (access.current()) preview = true
            }
        }
        if (preview) DiscoverPreviewHost(access, draft.query, tv) { preview = false }
    }
    if (entries.size >= DiscoverDraws.LIMIT) Text(stringResource(R.string.discover_draw_limit), style = VortXTheme.type.label)
    if (naming && chosen == null) {
        val name = remember(viewer) { TextFieldState() }
        val entry = SavedDiscoverDraw(name.text.toString().trim(), draft.query, home = showHome)
        val valid = entry.valid() && draft.valid && entries.none { it.name.equals(entry.name, ignoreCase = true) }
        SingleLineFormField(name, stringResource(R.string.discover_draw_name), tv, input = InputTransformation.maxLengthReject(DiscoverDraws.NAME_LIMIT))
        if (!valid && name.text.isNotEmpty()) Text(stringResource(R.string.discover_draw_invalid), style = VortXTheme.type.label)
        Text(stringResource(R.string.discover_home_hint), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
        Choices {
            Choice(stringResource(R.string.discover_show_home), tv, selected = showHome) { showHome = !showHome }
            Choice(stringResource(R.string.discover_draw_confirm), tv, enabled = valid) {
                changed(access.current() && access.saved.save(viewer, entries, entry))
            }
            Choice(stringResource(R.string.discover_draw_cancel), tv) { naming = false }
        }
    }
    removing?.takeIf { it == chosen }?.let { entry ->
        Choices {
            Choice(stringResource(R.string.discover_draw_delete), tv) {
                changed(access.current() && access.saved.remove(viewer, entries, entry))
            }
            Choice(stringResource(R.string.discover_draw_cancel), tv) { removing = null }
        }
    }
    if (failed) Text(stringResource(R.string.discover_draw_failed),
        Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.label)
}

@Composable
private fun DiscoverPickDialog(tv: Boolean, draw: DiscoverDraw, onDismiss: () -> Unit, onOpen: (MetaItem) -> Unit) {
    var pick by remember(draw) { mutableStateOf(draw.pick(null)) }
    val item = pick
    val canReroll = remember(draw, item) { item != null && draw.canReroll(item) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Heading(R.string.discover_draw_pick) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()).padding(vertical = 6.dp)
                .semantics { liveRegion = LiveRegionMode.Polite }, verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(item?.name?.displayLabel(allowed = HomeLayout::validLabel) ?: stringResource(R.string.discover_draw_empty), style = VortXTheme.type.body)
                if (item != null) {
                    val kind = stringResource(if (item.type == com.vortx.android.model.MediaType.SERIES)
                        R.string.discover_draw_series else R.string.discover_draw_movie)
                    Text(listOfNotNull(kind, item.year?.takeIf(HomeLayout::validLabel)).joinToString(" · "), style = VortXTheme.type.label)
                }
            }
        },
        confirmButton = {
            Choices {
                if (item != null) {
                    Choice(stringResource(R.string.random_pick_open), tv) {
                        if (draw.accepts(item)) onOpen(item) else onDismiss()
                    }
                    if (canReroll) Choice(stringResource(R.string.random_pick_pick_again), tv) { pick = draw.pick(item) }
                }
                Choice(stringResource(R.string.discover_draw_cancel), tv, onClick = onDismiss)
            }
        },
    )
}

private fun GenreFilterState.next() = when (this) {
    GenreFilterState.OFF -> GenreFilterState.INCLUDE
    GenreFilterState.INCLUDE -> GenreFilterState.EXCLUDE
    GenreFilterState.EXCLUDE -> GenreFilterState.OFF
}

@Composable
private fun TasteChoice(label: String, state: GenreFilterState, tv: Boolean, onClick: () -> Unit) {
    val value = when (state) {
        GenreFilterState.OFF -> label
        GenreFilterState.INCLUDE -> stringResource(R.string.discover_taste_like, label)
        GenreFilterState.EXCLUDE -> stringResource(R.string.discover_taste_avoid, label)
    }
    Choice(value, tv, selected = state != GenreFilterState.OFF, onClick = onClick)
}

@Composable
internal fun DiscoverTasteFields(draft: DiscoverFilterDraft, tv: Boolean, access: DiscoverDrawAccess? = null) {
    val taste = draft.taste
    val context = LocalContext.current
    val labels = remember(context) { ForYouText(context) }
    Heading(R.string.discover_shortcuts)
    Text(stringResource(R.string.discover_shortcuts_hint), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
    Choices {
        for (shortcut in DiscoverShortcut.entries) {
            val label = when (shortcut) {
                DiscoverShortcut.LIGHT_MOVIE -> R.string.discover_shortcut_light
                DiscoverShortcut.FINISHED -> R.string.discover_shortcut_finished
                DiscoverShortcut.HIGHLY_RATED_ANIME -> R.string.discover_shortcut_anime
                DiscoverShortcut.TENSE_ANTHOLOGY -> R.string.discover_shortcut_anthology
            }
            Choice(stringResource(label), tv, draft.query == shortcut.query,
                modifier = Modifier.testTag("discover-shortcut-${shortcut.name}")) { draft.replace(shortcut.query) }
        }
    }
    Heading(R.string.discover_kind)
    Choices {
        for (kind in listOf(MediaType.MOVIE, MediaType.SERIES)) {
            val title = if (kind == MediaType.MOVIE) R.string.discover_draw_movie else R.string.discover_draw_series
            Choice(stringResource(title), tv, taste.kind == kind, modifier = Modifier.testTag("discover-kind-${kind.name}")) {
                draft.taste = taste.copy(kind = kind.takeUnless { taste.kind == it })
                if (kind == MediaType.MOVIE) draft.status = null else draft.stage = null
            }
        }
        Choice(stringResource(R.string.discover_acclaimed), tv, taste.acclaimed) {
            draft.taste = taste.copy(acclaimed = !taste.acclaimed)
        }
    }
    Text(stringResource(R.string.discover_acclaimed_hint), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
    Heading(R.string.discover_mood)
    Choices {
        for (mood in DiscoverMood.entries) {
            val title = when (mood) {
                DiscoverMood.UPBEAT -> R.string.discover_mood_upbeat
                DiscoverMood.TENSE -> R.string.discover_mood_tense
                DiscoverMood.IMAGINATIVE -> R.string.discover_mood_imaginative
                DiscoverMood.HEARTFELT -> R.string.discover_mood_heartfelt
            }
            Choice(stringResource(title), tv, taste.mood == mood) {
                draft.taste = taste.copy(mood = mood.takeUnless { it == taste.mood })
            }
        }
    }
    taste.mood?.let { mood ->
        Text(mood.genres.joinToString(stringResource(R.string.smart_collections_summary_or)) { labels.genre(it) },
            style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
    }
    Heading(R.string.discover_taste)
    Text(stringResource(R.string.discover_taste_hint), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
    var expanded by remember(draft) { mutableStateOf(false) }
    Choices {
        TasteChoice(stringResource(R.string.for_you_extra_anime), taste.anime, tv) {
            draft.taste = taste.copy(anime = taste.anime.next())
        }
        TasteChoice(stringResource(R.string.discover_anthology), taste.anthology, tv) {
            draft.taste = taste.copy(anthology = taste.anthology.next())
        }
        if (access != null) {
            val source = remember(context) { ForYouStore.shared(context) }
            val state = source.state.collectAsStateWithLifecycle().value
            val interests = state.interests?.takeIf {
                state.ready && state.profileId == access.recommendations.owner.native.profileId &&
                    state.origin?.owner?.profileId == state.profileId && state.origin.store === source
            }
            val local = remember(interests) { interests?.let(DiscoverTaste::from) }
            if (local != null && local.activeCount > 0) Choice(stringResource(R.string.discover_use_interests), tv) {
                if (access.current() && state === source.state.value) {
                    draft.taste = taste.copy(likes = local.likes, dislikes = taste.dislikes - local.likes, eras = local.eras)
                    expanded = true
                }
            }
        }
        Choice(stringResource(R.string.discover_taste_edit), tv, expanded) { expanded = !expanded }
    }
    if (expanded || taste.likes.isNotEmpty() || taste.dislikes.isNotEmpty()) Choices {
        for (genre in ForYouGenre.entries) {
            val state = when (genre) {
                in taste.likes -> GenreFilterState.INCLUDE
                in taste.dislikes -> GenreFilterState.EXCLUDE
                else -> GenreFilterState.OFF
            }
            if (expanded || state != GenreFilterState.OFF)
                TasteChoice(labels.genre(genre), state, tv) { draft.taste = taste.cycle(genre) }
        }
    }
    if (expanded || taste.eras.isNotEmpty()) Choices {
        for (era in ForYouEra.entries) if (expanded || era in taste.eras) {
            Choice(labels.era(era), tv, era in taste.eras) {
                draft.taste = taste.copy(eras = if (era in taste.eras) taste.eras - era else taste.eras + era)
            }
        }
    }
}
