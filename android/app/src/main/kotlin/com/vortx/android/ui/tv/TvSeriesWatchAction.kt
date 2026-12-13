package com.vortx.android.ui.tv

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import com.vortx.android.R
import com.vortx.android.engine.TvSeriesPlan
import com.vortx.android.model.MetaDetail
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.launch

/** Keep confirmation and Undo above the lazy hero row, which can recycle its buttons. */
@Composable
internal fun TvSeriesWatchAction(viewModel: DetailViewModel, detail: MetaDetail, manual: () -> Boolean): () -> Unit {
    val scope = rememberCoroutineScope()
    var plan by remember(viewModel, detail.id) { mutableStateOf<TvSeriesPlan?>(null) }
    var busy by remember(viewModel, detail.id) { mutableStateOf(false) }
    var failed by remember(viewModel, detail.id) { mutableStateOf(false) }
    val pending = plan
    fun dismiss() { if (!busy) { plan = null; failed = false } }
    if (pending != null || busy || failed) {
        Dialog(onDismissRequest = ::dismiss) {
            Column(Modifier.background(VortXTheme.colors.surface1).verticalScroll(rememberScrollState()).padding(24.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                val message = when {
                    busy -> stringResource(R.string.tv_series_busy)
                    failed || pending == null -> stringResource(R.string.tv_series_failed)
                    pending.ids.isEmpty() -> stringResource(R.string.tv_series_empty)
                    pending.mark -> stringResource(R.string.tv_series_review, pending.ids.size)
                    else -> stringResource(R.string.tv_series_changed, pending.ids.size)
                }
                Text(message, style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary)
                if (!busy) {
                    val cancel = remember { FocusRequester() }
                    TvProfileButton(stringResource(if (pending?.mark == true && pending.ids.isNotEmpty())
                        android.R.string.cancel else android.R.string.ok), modifier = Modifier.focusRequester(cancel), onClick = ::dismiss)
                    LaunchedEffect(pending) { withFrameNanos { }; cancel.requestFocus() }
                    if (pending != null && pending.ids.isNotEmpty() && !failed) {
                        TvProfileButton(stringResource(if (pending.mark) R.string.tv_series_confirm else R.string.tv_series_undo)) {
                            if (!busy && plan === pending && manual()) {
                                busy = true
                                scope.launch {
                                    try {
                                        val inverse = viewModel.applyTvSeries(detail, pending)
                                        failed = inverse == null
                                        plan = inverse?.takeUnless { it.mark }
                                    } finally { busy = false }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    return {
        if (!busy && plan == null && manual()) {
            busy = true
            scope.launch {
                try {
                    plan = viewModel.inspectTvSeries(detail)
                    failed = plan == null
                } finally { busy = false }
            }
        }
    }
}
