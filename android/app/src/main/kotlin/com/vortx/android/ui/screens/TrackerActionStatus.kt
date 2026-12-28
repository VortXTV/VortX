package com.vortx.android.ui.screens

import android.os.Build
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.vortx.android.R
import com.vortx.android.integrations.TrackerActionLedger
import com.vortx.android.integrations.TraktPersonal
import com.vortx.android.sync.AccountLibrarySync
import com.vortx.android.sync.ProviderRetryCoordinator
import com.vortx.android.sync.ProviderRetryOutbox.Provider
import com.vortx.android.ui.components.PersonalViewer
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Status reads never dispatch a provider request. Only the reviewed, unstarted head gets a button. */
@Composable
internal fun TrackerActionStatus(viewer: PersonalViewer, name: String, sharing: Boolean) {
    val app = LocalContext.current.applicationContext
    var foreground by remember { mutableStateOf(true) }
    var lifetime by remember { mutableIntStateOf(0) }
    LifecycleEventEffect(Lifecycle.Event.ON_START) { foreground = true }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { foreground = false; lifetime++ }
    if (!foreground || !viewer.current()) return
    key(viewer, lifetime) {
        val gate = remember { TraktPersonal.Gate(viewer.current) }
        DisposableEffect(gate) { onDispose { gate.retire() } }
        LifecycleEventEffect(Lifecycle.Event.ON_STOP) { gate.retire() }
        val scope = rememberCoroutineScope()
        var status by remember { mutableStateOf<ProviderRetryCoordinator.Status?>(null) }
        var manual by remember { mutableStateOf<Int?>(null) }
        var refresh by remember { mutableIntStateOf(0) }
        var loading by remember { mutableStateOf(true) }
        var review by remember { mutableStateOf<ProviderRetryCoordinator.Retry?>(null) }
        var sending by remember { mutableStateOf(false) }
        var outcome by remember { mutableStateOf<Boolean?>(null) }
        val service = viewer.service
        LaunchedEffect(refresh) {
            loading = true
            val counts = AccountLibrarySync.review(app, viewer.account, service, gate::current)
            val actions = withContext(Dispatchers.IO) {
                viewer.ledger.apply(TrackerActionLedger.Inspect(), gate::current)
            }
            if (gate.current() && viewer.admitted()) {
                status = counts
                manual = actions?.uncertain
            } else {
                status = null
                manual = null
            }
            loading = false
        }
        Text(stringResource(R.string.tracker_status, name), Modifier.semantics { heading() }, style = VortXTheme.type.cardTitle)
        Text(stringResource(if (service == Provider.TRAKT) R.string.tracker_trakt_features
            else R.string.tracker_simkl_features), style = VortXTheme.type.body)
        Text(if (!sharing) stringResource(R.string.tracker_scrobble_off, name)
            else stringResource(if (service == Provider.TRAKT) R.string.tracker_trakt_on else R.string.tracker_simkl_on),
            style = VortXTheme.type.body)
        val counts = status
        Column(Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite }) {
            when {
                sending -> Text(stringResource(R.string.tracker_send, name))
                loading -> Text(stringResource(R.string.tracker_status_loading))
                else -> {
                    Text(when {
                        Build.VERSION.SDK_INT < 34 -> stringResource(R.string.tracker_counts_older)
                        counts == null -> stringResource(R.string.tracker_counts_unavailable)
                        else -> stringResource(R.string.tracker_counts, counts.pending, counts.uncertain)
                    })
                    Text(manual?.let { stringResource(R.string.tracker_manual_counts, it) }
                        ?: stringResource(R.string.tracker_manual_missing))
                    if ((counts?.uncertain ?: 0) > 0 || (manual ?: 0) > 0)
                        Text(stringResource(R.string.tracker_status_held, name))
                    if (counts != null && counts.pending > 0 && counts.retry == null)
                        Text(stringResource(R.string.tracker_status_waiting))
                    outcome?.let { Text(if (it) stringResource(R.string.tracker_retry_success, name)
                        else stringResource(R.string.tracker_retry_failed)) }
                }
            }
        }
        TextButton(enabled = !sending && !loading, onClick = {
            if (!sending && !loading && gate.current()) {
                review = null
                outcome = null
                loading = true
                refresh++
            }
        }) { Text(stringResource(R.string.tracker_refresh)) }
        val next = counts?.retry
        if (next != null && !sending && !loading) {
            TextButton(onClick = { if (gate.current() && viewer.admitted()) review = next }) {
                Text(stringResource(R.string.tracker_retry, name))
            }
        }
        val item = review
        if (item != null && item === next && !sending && !loading) {
            val target = stringResource(if (item.isSeries) R.string.tracker_retry_show else R.string.tracker_retry_movie,
                item.reference)
            AlertDialog(
                properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
                onDismissRequest = { review = null },
                title = { Text(stringResource(R.string.tracker_review, name)) },
                text = { Text(if (item.add) stringResource(R.string.tracker_retry_add, target, name)
                    else stringResource(R.string.tracker_retry_remove, target), Modifier.verticalScroll(rememberScrollState())) },
                confirmButton = {
                    TextButton(onClick = {
                        if (item === review && !sending && gate.current() && viewer.admitted()) {
                            sending = true
                            review = null
                            status = null
                            scope.launch {
                                val accepted = AccountLibrarySync.retry(app, viewer.account, service, item, gate::current)
                                if (gate.current()) {
                                    outcome = accepted
                                    sending = false
                                    loading = true
                                    refresh++
                                }
                            }
                        }
                    }) { Text(stringResource(R.string.tracker_retry_confirm, name)) }
                },
                dismissButton = { TextButton(onClick = { review = null }) { Text(stringResource(R.string.tracker_cancel)) } },
            )
        }
    }
}
