package com.vortx.android.ui.components

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.vortx.android.R
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.integrations.TrackerLibraryChoice
import com.vortx.android.integrations.TraktPersonal
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.sync.ProviderRetryOutbox.Provider
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.tv.TvFilterChip

internal class TrackerLibraryTargets(
    private val type: MediaType, private val id: String, private val add: Boolean,
    private val viewers: List<PersonalViewer>,
) {
    val names = viewers.joinToString(" + ") { if (it.service == Provider.TRAKT) "Trakt" else "SIMKL" }
    fun current() = viewers.all { it.current() }
    fun confirm(action: (TrackerLibraryChoice?) -> Unit) {
        val first = viewers.firstOrNull()
        if (first == null) action(null)
        else if (viewers.all { it.account == first.account && it.profileId == first.profileId && it.admitted() }) {
            action(TrackerLibraryChoice(first.account, type, id, add, viewers.associate { it.service to it.epoch }, ::current))
        }
    }
}

@Composable
private fun trackerLibraryTargets(type: MediaType, id: String, add: Boolean, eligible: Boolean): TrackerLibraryTargets {
    val app = LocalContext.current.applicationContext
    val changes = ScrobbleService.toggleChanges.collectAsState().value
    val supported = eligible && remember(type, id) { TraktPersonal.title(type, id) != null }
    val trakt = if (supported && ScrobbleService.watchlistEnabled(app, ScrobbleService.KEY_TRAKT_WATCHLIST))
        personalViewer(false, Provider.TRAKT, tracking = true) else null
    val simkl = if (supported && add && ScrobbleService.watchlistEnabled(app, ScrobbleService.KEY_SIMKL_WATCHLIST))
        personalViewer(false, Provider.SIMKL, tracking = true) else null
    return remember(type, id, add, trakt, simkl, changes) {
        TrackerLibraryTargets(type, id, add, listOfNotNull(trakt, simkl))
    }
}

@Composable
internal fun trackerCardTargets(item: MetaItem, add: Boolean) = trackerLibraryTargets(
    item.type, item.id, add, !item.liveEvidence && !item.inferredEditorialType && !item.serverTitleOnly,
)

/** Library add mirrors to the displayed watchlists. Only Trakt also accepts removals. */
@Composable
internal fun TrackerLibraryAction(
    detail: MetaDetail, saved: Boolean, tv: Boolean, onToggle: (MetaDetail, TrackerLibraryChoice?) -> Unit,
    current: () -> Boolean, modifier: Modifier = Modifier,
) {
    val targets = trackerLibraryTargets(detail.type, detail.id, !saved, !detail.liveEvidence && current())
    val label = when {
        targets.names.isEmpty() -> stringResource(if (saved) R.string.tracker_saved else R.string.tracker_save)
        saved -> stringResource(R.string.tracker_watchlist_saved, targets.names)
        else -> stringResource(R.string.tracker_watchlist_save, targets.names)
    }
    var confirm by remember(targets, detail) { mutableStateOf(false) }
    val click = {
        if (targets.current() && (targets.names.isEmpty() || current())) {
            if (saved) confirm = true else targets.confirm { onToggle(detail, it) }
        }
    }
    if (tv) TvFilterChip(label, saved, click, modifier)
    else Chip(label, saved, click, modifier, leadingIcon = if (saved) VortXIcons.bookmarkFill else VortXIcons.bookmark)
    if (confirm && saved) RemovalDialog(detail.name, targets, { confirm = false }) {
        if (targets.names.isEmpty() || current()) onToggle(detail, it)
    }
}

@Composable
internal fun TrackerLibraryRemoval(item: MetaItem, dismiss: () -> Unit, remove: (TrackerLibraryChoice?) -> Unit) {
    val available = trackerCardTargets(item, add = false)
    // A relink while reading a confirmation must never replace its destination.
    val shown = remember(item) { available }
    RemovalDialog(item.name, shown, dismiss, remove)
}

@Composable
private fun RemovalDialog(
    name: String, targets: TrackerLibraryTargets, dismiss: () -> Unit, remove: (TrackerLibraryChoice?) -> Unit,
) {
    val local = targets.names.isEmpty()
    var open by remember(targets) { mutableStateOf(true) }
    val close = { open = false; dismiss() }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { close() }
    if (open) AlertDialog(
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        onDismissRequest = close,
        title = { Text(name, maxLines = 2) },
        text = { Text(stringResource(if (local) R.string.tracker_library_remove else R.string.tracker_watchlist_remove)) },
        confirmButton = {
            TextButton(onClick = {
                if (open) {
                    close()
                    targets.confirm(remove)
                }
            }, enabled = targets.current()) {
                Text(stringResource(if (local) R.string.library_action_remove else R.string.tracker_watchlist_confirm))
            }
        },
        dismissButton = { TextButton(onClick = close) { Text(stringResource(R.string.tracker_cancel)) } },
    )
}
