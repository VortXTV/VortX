package com.vortx.android.ui.components

import com.vortx.android.home.HomeLayout
import com.vortx.android.ui.displayLabel
import android.content.ActivityNotFoundException
import android.content.Intent
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.catalog.DiscoverRegion
import com.vortx.android.data.SavedDiscoverDraw
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.publicDiscoverCatalogue
import com.vortx.android.model.DiscoverDraw
import com.vortx.android.model.DiscoverQuery
import com.vortx.android.model.DiscoverReason
import com.vortx.android.model.reason
import com.vortx.android.model.sharePreview
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.screens.XperienceAction
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.time.Clock

@Composable
internal fun HomeDiscoverShelfEditor(tv: Boolean, access: HomeLayoutAccess) {
    val context = LocalContext.current.applicationContext as? VortXApplication ?: return
    val manager = context.syncManager ?: return
    if (manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle().value) return
    val edits = rememberRecommendations() ?: return
    val owner = edits.snapshot.owner
    fun current() = edits.current() && access.isSnapshotCurrent() && context.syncManager === manager &&
        !manager.pickerFileRecoveryPaused.value && access.owner.admitsNative(owner.native.principal, owner.native.profileId)
    if (!current()) return
    val store = remember(context) { HomeRailPreferences.shared(context).discoverDraws }
    val revision = store.revision.collectAsStateWithLifecycle().value
    val entries = remember(owner, revision) { store.read(owner) }
    key(owner) {
        DiscoverShelfActions(entries, tv,
            onMove = { draw, delta -> current() && store.move(owner, entries, draw, delta) },
            onToggle = { draw -> current() && store.setHome(owner, entries, draw, !draw.home) })
    }
}

@Composable
internal fun DiscoverShelfActions(
    entries: List<SavedDiscoverDraw>, tv: Boolean, onMove: (SavedDiscoverDraw, Int) -> Boolean,
    onToggle: (SavedDiscoverDraw) -> Boolean,
) {
    var failed by remember { mutableStateOf(false) }
    var restore by remember { mutableStateOf<String?>(null) }
    val enabled = entries.filter { it.home }
    val target = remember { FocusRequester() }
    fun changed(ok: Boolean, entry: SavedDiscoverDraw) {
        failed = !ok
        if (ok && tv) restore = entry.name
    }
    LaunchedEffect(restore, entries) {
        val name = restore ?: return@LaunchedEffect
        if (entries.any { it.name == name }) {
            withFrameNanos { }
            try { target.requestFocus() } catch (_: IllegalStateException) { /* The layout closed during the move. */ }
        }
        restore = null
    }
    Text(stringResource(R.string.discover_home_title), Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle)
    Text(stringResource(if (entries.isEmpty()) R.string.discover_home_empty else R.string.discover_home_hint),
        style = VortXTheme.type.body, color = VortXTheme.colors.textSecondary)
    if (failed) Text(stringResource(R.string.discover_draw_failed),
        Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.label)
    entries.forEachIndexed { index, entry ->
        key(entry.name) {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                XperienceAction(entry.name, tv, detail = stringResource(if (entry.home)
                    R.string.discover_home_remove else R.string.discover_home_add),
                    modifier = Modifier.fillMaxWidth().testTag("discover-toggle-$index")
                        .then(if (entry.name == restore) Modifier.focusRequester(target) else Modifier)) {
                    changed(onToggle(entry), entry)
                }
                if (entry.home && enabled.size > 1) FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (delta in listOf(-1, 1)) {
                        val up = delta < 0
                        val label = stringResource(if (up) R.string.catalog_layout_move_up else R.string.catalog_layout_move_down)
                        val tag = if (up) "discover-up-$index" else "discover-down-$index"
                        XperienceAction(label, tv, enabled = enabled.indexOf(entry) + delta in enabled.indices,
                            modifier = Modifier.testTag(tag).semantics { contentDescription = "$label · ${entry.name}" }) {
                            changed(onMove(entry, delta), entry)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun reasonText(reason: DiscoverReason): String = stringResource(when (reason) {
    DiscoverReason.ACCLAIM -> R.string.discover_acclaimed_hint
    DiscoverReason.FINISHED -> R.string.discover_shortcut_finished
    DiscoverReason.ANIME -> R.string.for_you_extra_anime
    DiscoverReason.ANTHOLOGY -> R.string.discover_anthology
    DiscoverReason.MOOD -> R.string.discover_why_mood
    DiscoverReason.GENRE -> R.string.discover_why_genre
    DiscoverReason.YEAR -> R.string.discover_why_year
    DiscoverReason.WORDS -> R.string.discover_why_words
    DiscoverReason.VOTES -> R.string.discover_why_votes
    DiscoverReason.STATUS -> R.string.discover_why_status
    DiscoverReason.STAGE -> R.string.discover_why_stage
    DiscoverReason.RUNTIME -> R.string.discover_why_runtime
    DiscoverReason.SEASONS -> R.string.discover_why_seasons
    DiscoverReason.CERTIFICATE -> R.string.discover_why_rating
    DiscoverReason.UPCOMING -> R.string.discover_upcoming_only
    DiscoverReason.MOVIE -> R.string.discover_draw_movie
    DiscoverReason.SERIES -> R.string.discover_draw_series
})

@Composable
internal fun rememberShelfRegion(): String {
    val context = LocalContext.current.applicationContext
    var region by remember(context) { mutableStateOf(DiscoverRegion.effective(context)) }
    DisposableEffect(context) {
        val stop = HomeDiscoverPreferences(context).observeChanges { region = DiscoverRegion.effective(context) }
        region = DiscoverRegion.effective(context)
        onDispose(stop)
    }
    return region
}

/** Check the current, locally installed source only after the viewer requests a preview. */
@Composable
internal fun DiscoverPreviewHost(access: DiscoverDrawAccess, query: DiscoverQuery, tv: Boolean, close: () -> Unit) {
    val context = LocalContext.current.applicationContext
    val editor = rememberCatalogLayoutEditorState()
    val source = editor?.inventory
    val entry = source?.entries?.singleOrNull { it.localId == access.result.catalogRow }
    val genres = access.result.filters.genres.filter { it.selected }
    if (editor == null || entry == null || genres.size > 1 ||
        !publicDiscoverCatalogue(entry.key, entry.name, entry.type, genres.singleOrNull()?.label)) {
        val loading = editor != null && source == null && editor.loadProblem == null
        AlertDialog(onDismissRequest = close, title = { Text(stringResource(R.string.discover_why)) },
            text = { Text(stringResource(if (loading) R.string.catalog_layout_loading else R.string.discover_share_private)) },
            confirmButton = { XperienceAction(stringResource(R.string.xperience_back), tv, onClick = close) })
        return
    }
    val region = rememberShelfRegion()
    val draw = remember(access, query, source, region) {
        DiscoverDraw(access.result.items, query, access.recommendations, Clock::systemDefaultZone, region) {
            access.current() && editor.inventory === source && region == DiscoverRegion.effective(context)
        }
    }
    DiscoverPreviewDialog(draw, query, tv, close)
}

@Composable
internal fun DiscoverReviewList(values: List<Pair<String, DiscoverReason?>>, tv: Boolean) {
    val initial = remember { FocusRequester() }
    LaunchedEffect(values, tv) {
        if (tv && values.isNotEmpty()) {
            withFrameNanos { }
            try { initial.requestFocus() } catch (_: IllegalStateException) { /* A new preview replaced this one. */ }
        }
    }
    LazyColumn(Modifier.fillMaxWidth().heightIn(max = 420.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        itemsIndexed(values) { index, (label, reason) ->
            var focused by remember { mutableStateOf(false) }
            val outline = if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.control) else Modifier
            Column(Modifier.fillMaxWidth().testTag("discover-review-$index")
                .then(if (index == 0) Modifier.focusRequester(initial) else Modifier)
                .onFocusChanged { focused = it.hasFocus }.focusable().then(outline)
                .semantics(mergeDescendants = true) {}.padding(10.dp)) {
                Text(label, style = VortXTheme.type.body)
                reason?.let { Text(reasonText(it), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary) }
            }
        }
    }
}

/** The only outgoing payload is the exact list of public ids reviewed on the preceding screen. */
@Composable
internal fun DiscoverPreviewDialog(draw: DiscoverDraw, query: DiscoverQuery, tv: Boolean, close: () -> Unit) {
    val context = LocalContext.current
    var sharing by remember(draw) { mutableStateOf<String?>(null) }
    var failed by remember(draw) { mutableStateOf(false) }
    val reviewed = remember(draw) { draw.publicMatches() }
    val shown = remember(reviewed, query) {
        val clock = Clock.systemDefaultZone()
        reviewed.mapNotNull { item ->
            val name = item.name.displayLabel(allowed = HomeLayout::validName)
            if (name.isBlank()) null else query.reason(item, clock)?.let { name to it }
        }
    }
    fun back() {
        if (sharing == null) close() else { sharing = null; failed = false }
    }
    val preview = sharing
    AlertDialog(onDismissRequest = ::back, title = {
        Text(stringResource(if (preview != null) R.string.discover_share_title else R.string.discover_why))
    }, text = {
        Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            if (failed) Text(stringResource(R.string.discover_share_failed),
                Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            if (preview != null) {
                if (preview.isEmpty()) Text(stringResource(R.string.discover_share_empty))
                else {
                    Text(stringResource(R.string.discover_share_hint))
                    DiscoverReviewList(preview.lines().map { it to null }, tv)
                }
            } else if (shown.isEmpty()) Text(stringResource(R.string.discover_draw_empty))
            else DiscoverReviewList(shown, tv)
        }
    }, confirmButton = {
        if (preview == null) XperienceAction(stringResource(R.string.discover_share_title), tv,
            enabled = shown.isNotEmpty(), modifier = Modifier.testTag("discover-share-preview")) {
            if (shown.size != reviewed.size || reviewed != draw.publicMatches()) close()
            else sharing = draw.sharePreview()
        } else if (preview.isNotEmpty()) {
            XperienceAction(stringResource(R.string.discover_share_open), tv, modifier = Modifier.testTag("discover-share")) {
                if (preview != draw.sharePreview()) { close(); return@XperienceAction }
                val intent = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, preview)
                try {
                    context.startActivity(Intent.createChooser(intent, null))
                    close()
                } catch (_: ActivityNotFoundException) { failed = true }
                catch (_: SecurityException) { failed = true }
            }
        }
    }, dismissButton = {
        XperienceAction(stringResource(R.string.xperience_back), tv, onClick = ::back)
    })
}
