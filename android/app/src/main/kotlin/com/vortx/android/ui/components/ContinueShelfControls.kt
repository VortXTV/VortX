package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.home.ContinueAction
import com.vortx.android.home.ContinueArt
import com.vortx.android.home.ContinuePlan
import com.vortx.android.home.ContinueShelfOptions
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.isHomeContinue
import com.vortx.android.model.Catalog
import com.vortx.android.model.FinishTime
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.library.FinishWithin
import com.vortx.android.ui.library.finishLabel
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDimens
import com.vortx.android.ui.tv.TvFilterChip
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

internal class ContinueShelfDisplay(
    val owner: ContinueWatchingOwner,
    val rows: List<Catalog>,
    val options: ContinueShelfOptions,
    val now: Long,
    val plans: Map<String, ContinuePlan>,
    val separated: Set<String>,
    val showing: (String, Boolean) -> Unit,
    val change: (ContinueShelfOptions) -> Unit,
    val current: () -> Boolean,
)

internal val LocalContinueShelf = compositionLocalOf<ContinueShelfDisplay?> { null }

/** Every primary action first passes through its original Home or Library admission. */
internal fun ContinueShelfDisplay?.activate(
    item: MetaItem, tv: Boolean, play: (MetaItem) -> Unit, details: (MetaItem) -> Unit,
) {
    if (this == null) play(item)
    else if (current()) options.activate(item, tv, play, details)
}

/** The original list remains the only source of playback and removal authority, including split Home rows. */
@Composable
internal fun ContinueShelfSurface(
    owner: ContinueWatchingOwner?, rows: List<Catalog>, current: () -> Boolean,
    access: HomeLayoutAccess? = rememberHomeLayout(), content: @Composable (List<Catalog>) -> Unit,
) {
    val shelf = if (owner != null && access != null && access.owner.admitsNative(owner.principal, owner.profileId) &&
        access.isSnapshotCurrent() && current() && rows.any { isHomeContinue(it.id) && !it.readOnly && it.items.isNotEmpty() })
        rememberContinueShelf(owner, rows, current, access) else null
    CompositionLocalProvider(LocalContinueShelf provides shelf) { content(shelf?.rows ?: rows) }
}

@Composable
private fun rememberContinueShelf(
    owner: ContinueWatchingOwner, rows: List<Catalog>, current: () -> Boolean, access: HomeLayoutAccess,
): ContinueShelfDisplay {
    val context = LocalContext.current
    val store = remember(context) { HomeRailPreferences.shared(context).continueShelf }
    val revision by store.revision.collectAsStateWithLifecycle()
    val captured = revision
    val options = remember(store, access.owner, captured) { store.read(access.owner) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val now by produceState(System.currentTimeMillis(), owner, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (isActive) {
                val at = System.currentTimeMillis()
                value = at
                delay(60_000L - Math.floorMod(at, 60_000L))
            }
        }
    }
    var separated by remember(owner, options.finish, options.idle) { mutableStateOf(emptySet<String>()) }
    val plans = remember(rows, options.finish, options.idle, options.lastAir, now) {
        rows.filter { isHomeContinue(it.id) && !it.readOnly }.associate { it.id to options.plan(it.items, now) }
    }
    val displayed = remember(rows, plans, separated) {
        rows.map { catalog ->
            val plan = plans[catalog.id] ?: return@map catalog
            val items = if (catalog.id in separated && plan.unknown.isNotEmpty()) plan.unknown else plan.items
            if (items === catalog.items) catalog else catalog.copy(items = items)
        }
    }
    val visit = remember(owner, access, captured, plans, separated) { java.util.concurrent.atomic.AtomicBoolean(true) }
    DisposableEffect(visit) { onDispose { visit.set(false) } }
    val selected = separated
    fun live() = visit.get() && selected == separated && captured == store.revision.value &&
        access.isSnapshotCurrent() && current()
    return ContinueShelfDisplay(owner, displayed, options, now, plans, separated,
        showing = { id, other -> if (live()) separated = if (other) separated + id else separated - id },
        change = { if (live()) store.save(access.owner, options, it) }, current = ::live)
}

@Composable
internal fun ContinueShelfHeader(
    id: String, tv: Boolean, modifier: Modifier = Modifier, initialFocus: FocusRequester? = null,
) {
    val display = LocalContinueShelf.current ?: return
    val plan = display.plans[id] ?: return
    val separated = id in display.separated && plan.unknown.isNotEmpty()
    key(display.owner, id) {
        ContinueShelfControls(display.options, tv, plan.items.size, plan.unknown.size, separated,
            { display.showing(id, it) }, display.change, modifier, initialFocus)
    }
}

@Composable
private fun ShelfChoice(
    title: String, checked: Boolean, tv: Boolean, tag: String, modifier: Modifier = Modifier,
    group: String? = null, dialog: Boolean = false, onClick: () -> Unit,
) {
    val chip = modifier.testTag(tag).heightIn(min = 48.dp).semantics {
        if (group != null) contentDescription = "$group, $title"
    }
    if (tv) TvFilterChip(title, checked, onClick, chip, dialog = dialog)
    else Chip(title, checked, onClick, chip, dialog = dialog)
}

@Composable
private fun ShelfChoices(content: @Composable () -> Unit) {
    Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) { content() }
}

@Composable
internal fun ContinueShelfControls(
    options: ContinueShelfOptions, tv: Boolean, matched: Int, unknown: Int, separated: Boolean,
    onSeparate: (Boolean) -> Unit, change: (ContinueShelfOptions) -> Unit,
    modifier: Modifier = Modifier, initialFocus: FocusRequester? = null,
) {
    val edge = if (tv) TvDimens.edge else VortXTheme.spacing.edge
    var editing by remember { mutableStateOf(false) }
    var returning by remember { mutableStateOf(false) }
    val opener = remember { FocusRequester() }
    val filter = stringResource(R.string.finish_within)
    val openOptions: @Composable () -> Unit = {
        val target = if (initialFocus != null) Modifier.focusRequester(initialFocus) else Modifier
        ShelfChoice(stringResource(R.string.cw_options), editing, tv, "cw-options", target.focusRequester(opener)) {
            editing = true
        }
    }
    Column(modifier.fillMaxWidth().padding(horizontal = edge, vertical = 4.dp)) {
        if (!tv) Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween) {
            Text(filter, style = VortXTheme.type.label)
            openOptions()
        }
        ShelfChoices {
            if (tv) {
                openOptions()
                Text(filter, style = VortXTheme.type.label)
            }
            FinishWithin.entries.forEach { choice ->
                val label = if (choice == FinishWithin.OFF) stringResource(R.string.finish_off)
                    else stringResource(R.string.finish_minutes, choice.minutes)
                ShelfChoice(label, options.finish == choice, tv, "cw-finish-${choice.minutes}", group = filter) {
                    change(options.copy(finish = choice))
                }
            }
            ShelfChoice(stringResource(R.string.cw_idle), options.idle, tv, "cw-idle") {
                change(options.copy(idle = !options.idle))
            }
            ShelfChoice(stringResource(R.string.cw_sort), options.lastAir, tv, "cw-air") {
                change(options.copy(lastAir = !options.lastAir))
            }
        }
        if (options.filtering) {
            Column(Modifier.semantics { liveRegion = LiveRegionMode.Polite }) {
                ShelfChoices {
                    ShelfChoice(stringResource(R.string.cw_matches, matched), !separated, tv, "cw-matches") { onSeparate(false) }
                    if (unknown > 0) ShelfChoice(stringResource(R.string.cw_unknown, unknown),
                        separated, tv, "cw-unknown") { onSeparate(true) }
                }
                if (matched == 0 || separated) Text(
                    stringResource(if (separated) R.string.cw_unknown_reason else R.string.cw_no_matches),
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
            }
        }
    }
    if (editing) ContinueShelfDialog(options, tv, change) { editing = false; returning = true }
    LaunchedEffect(returning) {
        if (returning && tv) {
            withFrameNanos { }
            try { opener.requestFocus() } catch (_: IllegalStateException) { /* The row left Home. */ }
        }
        returning = false
    }
}

@Composable
internal fun continueActionLabel(action: ContinueAction) = stringResource(when (action) {
    ContinueAction.PLAY -> R.string.cw_play
    ContinueAction.DETAILS -> R.string.continue_watching_details
    ContinueAction.SOURCES -> R.string.cw_choose_source
})

@Composable
private fun ContinueShelfDialog(
    options: ContinueShelfOptions, tv: Boolean, change: (ContinueShelfOptions) -> Unit, close: () -> Unit,
) {
    Dialog(onDismissRequest = close) {
        val focus = remember { FocusRequester() }
        val actionGroup = stringResource(if (tv) R.string.cw_on_ok else R.string.cw_on_tap)
        val artGroup = stringResource(R.string.cw_artwork)
        Column(Modifier.fillMaxWidth().background(VortXTheme.colors.canvas, VortXShapes.card)
            .verticalScroll(rememberScrollState()).padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
            Text(stringResource(R.string.cw_options_title), style = VortXTheme.type.sectionTitle)
            Text(stringResource(R.string.cw_this_device), style = VortXTheme.type.label)
            Text(actionGroup, style = VortXTheme.type.cardTitle)
            ShelfChoices {
                ContinueAction.entries.forEach { action ->
                    val selected = options.action(tv) == action
                    ShelfChoice(continueActionLabel(action), selected, tv, "cw-action-$action",
                        if (selected) Modifier.focusRequester(focus) else Modifier, actionGroup, dialog = true) {
                        change(if (tv) options.copy(tv = action) else options.copy(touch = action))
                    }
                }
            }
            Text(artGroup, style = VortXTheme.type.cardTitle)
            ShelfChoices {
                ContinueArt.entries.forEach { art ->
                    val label = stringResource(when (art) {
                        ContinueArt.WIDE -> R.string.cw_art_wide
                        ContinueArt.POSTER -> R.string.cw_art_poster
                        ContinueArt.TITLE -> R.string.cw_art_title
                    })
                    ShelfChoice(label, options.art == art, tv, "cw-art-$art", group = artGroup, dialog = true) {
                        change(options.copy(art = art))
                    }
                }
            }
            ShelfChoices {
                ShelfChoice(stringResource(R.string.cw_badge), options.badge, tv, "cw-badge", dialog = true) {
                    change(options.copy(badge = !options.badge))
                }
                ShelfChoice(stringResource(R.string.cw_labels), options.labels, tv, "cw-labels", dialog = true) {
                    change(options.copy(labels = !options.labels))
                }
            }
            ShelfChoice(stringResource(R.string.cw_done), false, tv, "cw-done", dialog = true, onClick = close)
        }
        LaunchedEffect(Unit) {
            if (tv) {
                withFrameNanos { }
                try { focus.requestFocus() } catch (_: IllegalStateException) { /* The viewer changed. */ }
            }
        }
    }
}

internal data class ContinueCard(
    val options: ContinueShelfOptions, val status: String?, val notes: String?, val accessibleName: String,
)

@Composable
internal fun continueCard(item: MetaItem, tv: Boolean): ContinueCard? {
    val display = LocalContinueShelf.current ?: return null
    val options = display.options
    val timing = item.continueTiming
    val air = timing?.air(item, display.now)
    val remaining = timing?.remaining(item, display.now)
    val date = remember { DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM).withZone(ZoneOffset.UTC) }
    val notes = mutableListOf<String>()
    if (item.continueWatchingUnavailableMessage == null) {
        if (remaining != null || options.finish != FinishWithin.OFF) {
            notes += finishLabel(remaining?.let { FinishTime(it) })
        }
        if (item.type == MediaType.SERIES) {
            if (air?.left != null) notes += stringResource(R.string.cw_aired_left, air.left)
            else if (options.lastAir || air != null) notes += stringResource(R.string.cw_aired_unknown)
            if (options.lastAir) notes += if (air?.lastAt != null)
                stringResource(R.string.cw_last_air, date.format(Instant.ofEpochMilli(air.lastAt)))
            else stringResource(R.string.cw_last_unknown)
            if (air?.next != null && air.nextAt != null && air.daysUntilNext != null) {
                val days: Long = air.daysUntilNext
                val countdown = if (days == 0L) stringResource(R.string.cw_today)
                    else pluralStringResource(R.plurals.cw_countdown, days.toInt(), days)
                notes += stringResource(R.string.cw_next, air.next.season, air.next.episode, countdown,
                    date.format(Instant.ofEpochMilli(air.nextAt)))
            }
        }
    }
    val status = if (item.preferredEpisode?.upNext == true) stringResource(R.string.cw_up_next) else item.resumeLabel
    val progress = item.progress?.takeIf { it in 0f..1f }?.let { stringResource(R.string.cw_progress, (it * 100).toInt()) }
    val message = notes.joinToString(" · ").ifBlank { null }
    val label = listOfNotNull(item.name.displayLabel(), item.continueWatchingUnavailableMessage ?: cinemaCardFacts(item)?.displayLabel(),
        status, progress, message, continueActionLabel(options.action(tv))).joinToString(". ")
    return ContinueCard(options, status.takeIf { options.badge }, message, label)
}

@Composable
internal fun BoxScope.ContinueShelfArt(item: MetaItem, card: ContinueCard, wide: @Composable BoxScope.() -> Unit) {
    when {
        item.serverTitleOnly || card.options.art == ContinueArt.TITLE -> DefaultPosterArt(item.name)
        card.options.art == ContinueArt.POSTER -> CachedPosterArt(item, ContentScale.Fit)
        else -> wide()
    }
    card.status?.let {
        Badge(it, Modifier.align(Alignment.BottomEnd).padding(8.dp), style = BadgeStyle.Status)
    }
}
