package com.vortx.android.ui.components

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.home.HiddenRecommendation
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.RecommendationMemory
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.home.RecommendationSnapshot
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.screens.XperienceAction
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal val LocalHomeRecommendations = compositionLocalOf<RecommendationEdits?> { null }

/** A sibling action leaves poster taps, long presses, and quick-view gestures alone. */
@Composable
internal fun RecommendationPoster(
    item: MetaItem, edits: RecommendationEdits?, modifier: Modifier = Modifier, content: @Composable () -> Unit,
) {
    if (edits == null) content() else Column(modifier) {
        content()
        RecommendationAction(item, { edits.hide(item) })
    }
}

internal class RecommendationEdits(
    private val memory: RecommendationMemory,
    val snapshot: RecommendationSnapshot,
    private val pending: MutableState<RecommendationMemory.Change?>,
) {
    val change get() = pending.value
    fun hide(item: MetaItem) { memory.hide(snapshot, item)?.let { pending.value = it } }
    fun restore(item: HiddenRecommendation) = memory.restore(snapshot, item)
    fun close(undo: Boolean) {
        val edit = pending.value ?: return
        pending.value = null
        if (undo) edit.undo()
    }
    fun current() = snapshot.owner.current() && memory.revision.value == snapshot.revision
}

@Composable
internal fun rememberRecommendationEdits(
    memory: RecommendationMemory, owner: RecommendationOwner, revision: Long,
): RecommendationEdits? {
    val pending = remember(memory, owner) { mutableStateOf<RecommendationMemory.Change?>(null) }
    val snapshot = remember(memory, owner, maxOf(revision, memory.revision.value)) { memory.snapshot(owner) } ?: return null
    if (!owner.current() || snapshot.revision != memory.revision.value) return null
    return remember(snapshot) { RecommendationEdits(memory, snapshot, pending) }
}

/** Use the original picker mount. Only a small identity and a revocation check escape the IO read. */
@Composable
internal fun rememberRecommendations(): RecommendationEdits? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val manager = app.syncManager ?: return null
    val ui by manager.sessionUiState.collectAsStateWithLifecycle()
    manager.pickerAccountRevision.collectAsStateWithLifecycle().value
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, ui) ?: return null
    val session = roster.mount as? VortxNativeSession ?: return null
    val access by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val update by session.updates.collectAsStateWithLifecycle()
    val prefs = remember(app) { HomeRailPreferences.shared(app) }
    val viewer = prefs.homeLayout.owner()?.takeIf {
        it.access === access && it.profile == roster.activeID && it.account == roster.account.id &&
            profiles.isUnrestrictedAdult(roster)
    } ?: return null
    var authority by remember(roster, viewer) { mutableStateOf<RecommendationOwner?>(null) }
    LaunchedEffect(roster, viewer, update) {
        if (authority?.current?.invoke() == true) return@LaunchedEffect
        authority = try {
            withContext(Dispatchers.IO) {
                session.withCurrentRead { read ->
                    val original = read.owner
                    val native = ContinueWatchingOwner(original.profileID, original.scope.digest, original.scope.accountID,
                        usesEngineHistory = true, revision = original.revision)
                    RecommendationOwner.capture(viewer.account, roster.account.generation, viewer.profile, native, read.state) {
                        session.sourceGenerationMatches(original) && app.isPickerRosterCurrent(manager, roster) &&
                            profiles.preparedPlaybackAccess === viewer.access && profiles.isUnrestrictedAdult(roster) &&
                            prefs.homeLayout.isCurrent(viewer)
                    }
                }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
    }
    val owner = authority ?: return null
    val revision by prefs.recommendations.revision.collectAsStateWithLifecycle()
    return rememberRecommendationEdits(prefs.recommendations, owner, revision)
}

/** A detail can remain composed during an account transition. Its provider results belong to the original visit. */
@Composable
internal fun rememberDetailRecommendations(viewModel: com.vortx.android.ui.viewmodel.DetailViewModel): RecommendationEdits? {
    val original = remember(viewModel) { PlaybackOwnerEpoch.capture() }
    return rememberRecommendations()?.takeIf {
        original != null && PlaybackOwnerEpoch.isCurrent(original) && viewModel.isRouteAdmissionCurrent()
    }
}

@Composable
private fun RecommendationButton(
    label: String, action: () -> Unit, modifier: Modifier = Modifier, description: String = label,
    lightText: Boolean = false, selected: Boolean = false,
) {
    var focused by remember { mutableStateOf(false) }
    val color = if (lightText) Color.White else VortXTheme.colors.textPrimary
    TextButton(
        onClick = action,
        modifier = modifier.heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }
            .then(if (focused || selected) Modifier.border(2.dp, color, VortXShapes.control) else Modifier)
            .semantics { contentDescription = description },
        contentPadding = PaddingValues(horizontal = 6.dp, vertical = 4.dp),
    ) {
        Text(label, color = color, style = VortXTheme.type.label, textAlign = TextAlign.Center)
    }
}

@Composable
internal fun RecommendationAction(
    item: MetaItem, hide: () -> Unit, player: Boolean = false, remote: Boolean = false, focused: Boolean = false,
    onFocused: (() -> Unit)? = null,
) {
    val title = remember(item) { HiddenRecommendation.from(item) } ?: return
    RecommendationButton(stringResource(R.string.recommendation_not_interested), hide,
        Modifier.fillMaxWidth().onFocusChanged { if (it.isFocused) onFocused?.invoke() }
            .focusProperties { canFocus = !remote },
        stringResource(R.string.recommendation_hide_title, title.name ?: title.fallbackLabel()),
        lightText = player, selected = focused)
}

@Composable
private fun HiddenRecommendation.fallbackLabel() = stringResource(R.string.recommendation_untitled, key.take(6))

/** Keep the undo prompt outside the row, including when the last visible title disappears. */
@Composable
internal fun RecommendationUndo(edits: RecommendationEdits?) {
    val change = edits?.change ?: return
    val focus = remember(change) { FocusRequester() }
    AlertDialog(
        onDismissRequest = { edits.close(false) },
        containerColor = VortXTheme.colors.canvas,
        title = { Text(stringResource(R.string.recommendation_hidden), style = VortXTheme.type.sectionTitle) },
        text = { Text(stringResource(R.string.recommendation_scope), style = VortXTheme.type.body) },
        confirmButton = {
            RecommendationButton(stringResource(R.string.recommendation_undo), { edits.close(true) }, Modifier.focusRequester(focus))
            LaunchedEffect(change) { withFrameNanos { }; runCatching { focus.requestFocus() } }
        },
        dismissButton = { RecommendationButton(stringResource(R.string.recommendation_done), { edits.close(false) }) },
    )
}

@Composable
internal fun RecommendationSettings(edits: RecommendationEdits?, tv: Boolean) {
    if (edits == null) return
    val entries = edits.snapshot.entries
    var open by remember(edits.snapshot.owner) { mutableStateOf(false) }
    val title = stringResource(R.string.recommendation_manage, entries.size)
    val origin = remember { FocusRequester() }
    var returning by remember { mutableStateOf(false) }
    XperienceAction(label = title, tv = tv, modifier = Modifier.focusRequester(origin)) {
        if (edits.current()) open = true
    }
    LaunchedEffect(returning) {
        if (returning) { runCatching { origin.requestFocus() }; returning = false }
    }
    if (!open) return
    fun close() { open = false; returning = true }
    val focus = remember { FocusRequester() }
    var target by remember { mutableStateOf(0) }
    AlertDialog(
        onDismissRequest = ::close,
        containerColor = VortXTheme.colors.canvas,
        title = { Text(title, style = VortXTheme.type.sectionTitle) },
        text = {
            if (entries.isEmpty()) Text(stringResource(R.string.recommendation_empty), style = VortXTheme.type.body)
            else LazyColumn(Modifier.heightIn(max = 380.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                itemsIndexed(entries, key = { _, entry -> entry.key }) { index, entry ->
                    val name = entry.name ?: entry.fallbackLabel()
                    val type = stringResource(if (entry.type == com.vortx.android.model.MediaType.MOVIE)
                        R.string.recommendation_movie else R.string.recommendation_series)
                    val subtitle = listOfNotNull(type, entry.year).joinToString(" · ")
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Column(Modifier.weight(1f)) {
                            Text(name, style = VortXTheme.type.cardTitle)
                            Text(subtitle, style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
                        }
                        RecommendationButton(stringResource(R.string.recommendation_restore), {
                            if (edits.restore(entry)) target = index.coerceAtMost(entries.size - 2)
                        }, if (index == target) Modifier.focusRequester(focus) else Modifier,
                            stringResource(R.string.recommendation_restore_title, "$name · $subtitle"))
                    }
                }
            }
        },
        confirmButton = {
            RecommendationButton(stringResource(R.string.recommendation_done), ::close,
                if (entries.isEmpty()) Modifier.focusRequester(focus) else Modifier)
            LaunchedEffect(entries) { withFrameNanos { }; runCatching { focus.requestFocus() } }
        },
    )
}
