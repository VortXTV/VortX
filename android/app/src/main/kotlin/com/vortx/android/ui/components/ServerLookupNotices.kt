package com.vortx.android.ui.components

import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.mediaserver.MediaServerLookup
import com.vortx.android.mediaserver.MediaServerLookup.Stage
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel

internal fun MediaServerLookup.Notice.message(): String? = when (stage) {
    Stage.WAITING -> "Checking for files…"
    Stage.INCOMPLETE -> "Couldn’t check all matches."
    Stage.AMBIGUOUS -> "Several titles match. Check the year or title ID."
    Stage.EMPTY -> "No matching file."
    Stage.RECONNECT -> "Reconnect in Media Servers."
    Stage.DENIED -> "Access denied by this server."
    Stage.UNSUPPORTED -> "No compatible copy available."
    Stage.MALFORMED -> "Couldn’t read the server’s reply."
    Stage.UNAVAILABLE -> "Couldn’t reach this server."
    Stage.CANCELLED -> "Lookup stopped."
    Stage.READY -> null
}

@Composable
internal fun ServerLookupNotices(viewModel: DetailViewModel, tv: Boolean, onManualAction: () -> Boolean) {
    SourceRetryNotices(viewModel, tv, onManualAction)
    val state by viewModel.serverProgress.collectAsStateWithLifecycle()
    val result = state ?: return
    if (result.notices.isEmpty()) return
    val spacing = VortXTheme.spacing
    @Composable fun entry(notice: MediaServerLookup.Notice) {
        val message = notice.message() ?: return
        val canRetry = notice.canRetry && result.canRetry
        Row(Modifier.focusable(tv && !canRetry), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(spacing.sm)) {
            Text("${notice.name} · $message", style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary,
                modifier = if (tv) Modifier else Modifier.weight(1f))
            if (canRetry) {
                val retry: () -> Unit = { if (onManualAction()) viewModel.retryServer(notice) }
                if (tv) TvFilterChip("Retry ${notice.name}", false, retry)
                else Chip("Retry ${notice.name}", false, retry)
            }
        }
    }
    if (tv) {
        LazyRow(Modifier.fillMaxWidth().padding(bottom = spacing.sm), horizontalArrangement = Arrangement.spacedBy(spacing.md)) {
            items(result.notices, key = { it.name }) { entry(it) }
        }
    } else Column(Modifier.fillMaxWidth().padding(spacing.md), verticalArrangement = Arrangement.spacedBy(spacing.sm)) {
        result.notices.forEach { entry(it) }
    }
}
