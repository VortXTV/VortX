package com.vortx.android.ui.components

import android.net.ConnectivityManager
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.debrid.TorBoxWaitPhase
import com.vortx.android.engine.SourceFailure
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.nzb.NzbOrder
import com.vortx.android.ui.offlineFlow
import com.vortx.android.ui.theme.GlassDropdownMenu
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel

internal enum class SourceRetryStage { FAILED, RUNNING, RETRY_FAILED, RECOVERED, EMPTY }

@Composable
internal fun SourceRetryNotices(viewModel: DetailViewModel, tv: Boolean, onManualAction: () -> Boolean) {
    val retries = viewModel.sourceRetries.collectAsStateWithLifecycle().value
    if (retries.isEmpty()) return
    val app = LocalContext.current.applicationContext
    val network = app.getSystemService(ConnectivityManager::class.java)
    val offline by remember(app) { offlineFlow(app) }.collectAsStateWithLifecycle(initialValue = false)
    val owner = LocalLifecycleOwner.current
    DisposableEffect(viewModel, owner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) viewModel.cancelSourceRetry()
        }
        owner.lifecycle.addObserver(observer)
        onDispose {
            owner.lifecycle.removeObserver(observer)
            viewModel.cancelSourceRetry()
        }
    }
    LaunchedEffect(offline) { if (offline) viewModel.cancelSourceRetry() }
    LazyRow(Modifier.fillMaxWidth().padding(vertical = VortXTheme.spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        items(retries.keys.toList(), key = { "${it.indexer}-${it.number}" }) { notice ->
            val stage = retries.getValue(notice)
            SourceRetryControl(notice, tv, offline, stage) {
                val retry = stage == SourceRetryStage.FAILED || stage == SourceRetryStage.RETRY_FAILED
                if (retry && (SourceRetryStage.RUNNING in retries.values ||
                        !owner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) || !onManualAction())) return@SourceRetryControl
                val active = network?.validatedNetwork()
                viewModel.retrySource(notice) { active != null && network.validatedNetwork() == active }
            }
        }
    }
}

@Composable
internal fun SourceRetryControl(notice: SourceFailure, tv: Boolean, offline: Boolean, stage: SourceRetryStage, onClick: () -> Unit) {
    val type = if (notice.indexer) R.string.retry_indexer else R.string.retry_addon
    val name = listOfNotNull(notice.name, stringResource(type, notice.number)).joinToString(" · ")
    val done = stage == SourceRetryStage.RECOVERED || stage == SourceRetryStage.EMPTY
    val blocked = offline && !done && stage != SourceRetryStage.RUNNING
    val text = when {
        blocked -> R.string.retry_offline
        stage == SourceRetryStage.RUNNING -> R.string.retry_cancel
        stage == SourceRetryStage.RECOVERED -> R.string.retry_restored
        stage == SourceRetryStage.EMPTY -> R.string.retry_empty
        stage == SourceRetryStage.RETRY_FAILED -> R.string.retry_failed_again
        else -> R.string.retry_provider
    }
    val label = stringResource(text, name)
    val action = { if (!blocked) onClick() }
    val modifier = Modifier.testTag("retry-${if (notice.indexer) "indexer" else "addon"}-${notice.number}")
        .semantics { liveRegion = LiveRegionMode.Polite }
    val hint = if (done) stringResource(R.string.retry_dismiss) else null
    if (tv) TvFilterChip(label, false, action, modifier, stateDescription = hint)
    else Chip(label, false, action, modifier, enabled = !blocked, stateDescription = hint)
}

internal fun TorBoxWaitRows.readyForPlayback(source: StreamSource) =
    forSource(source)?.second?.phase == TorBoxWaitPhase.READY

internal fun List<StreamGroup>.hasDirectNzb() = any { group ->
    group.streams.firstOrNull()?.measurement is SourceMeasurement.Nzb
}

@Composable
internal fun NzbSortChip(tv: Boolean, order: NzbOrder, select: (NzbOrder) -> Unit) {
    val choices = mapOf(
        NzbOrder.ORIGINAL to R.string.nzb_order_original,
        NzbOrder.LARGEST to R.string.nzb_order_largest,
        NzbOrder.SMALLEST to R.string.nzb_order_smallest,
        NzbOrder.AVAILABILITY to R.string.nzb_order_availability,
        NzbOrder.STATUS to R.string.nzb_order_status,
    )
    var expanded by remember { mutableStateOf(false) }
    val label = stringResource(R.string.nzb_order_title, stringResource(choices.getValue(order)))
    val modifier = Modifier.testTag("nzb-sort")
    val selected = order != NzbOrder.ORIGINAL
    Box {
        if (tv) TvFilterChip(label, selected, { expanded = true }, modifier)
        else Chip(label, selected, { expanded = true }, modifier)
        GlassDropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            choices.forEach { (choice, resource) ->
                DropdownMenuItem(text = { Text(stringResource(resource)) },
                    modifier = Modifier.testTag("nzb-sort-$choice"),
                    onClick = { expanded = false; select(choice) })
            }
        }
    }
}
