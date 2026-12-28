package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.home.HOME_RECENT_ID
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.integrations.TraktAuth
import com.vortx.android.integrations.TraktHistoryImport
import com.vortx.android.integrations.TraktPersonal
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.HomeViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

private val LocalTraktHistory = compositionLocalOf<TraktHistoryImport.Snapshot?> { null }

@Composable
internal fun TraktHomeBadges(viewModel: HomeViewModel, rows: List<Catalog>, content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalTraktHistory provides historyForViewer(viewModel, rows), content = content)
}

internal fun hasHomeBadgeTargets(rows: List<Catalog>) = rows.any { it.id != HOME_RECENT_ID }

@Composable
private fun historyForViewer(viewModel: HomeViewModel, rows: List<Catalog>): TraktHistoryImport.Snapshot? {
    if (!hasHomeBadgeTargets(LocalHomeWatch.current?.board?.rows ?: rows)) return null
    val revision = ScrobbleService.toggleChanges.collectAsState().value
    val key = ScrobbleService.KEY_TRAKT_IMPORT_WATCHED
    if (!ScrobbleService.isToggleOn(key, false)) return null
    val viewer = personalViewer(ratings = false) ?: return null
    if (!viewModel.ownsAmbientRows(rows, viewer.profileId)) return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var snapshot by remember(viewer, revision, lifecycle) { mutableStateOf<TraktHistoryImport.Snapshot?>(null) }
    // First I/O already owns the provider lock. Check only live publications inside it.
    fun current() = viewer.current() && ScrobbleService.toggleChanges.value == revision &&
        ScrobbleService.isToggleOn(key, false)
    LaunchedEffect(viewer, revision, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            while (isActive && current()) {
                var rejected = false
                val replacement = withContext(Dispatchers.Default) {
                    TraktHistoryImport.load({ current() && viewer.admitted() }) { request ->
                        TraktAuth.personalAction(viewer.account, viewer.epoch, request, ::current).also {
                            if (it === TraktPersonal.Rejected) rejected = true
                        }
                    }
                }
                ensureActive()
                if (rejected || !current() || !viewer.admitted()) {
                    snapshot = null
                    return@repeatOnLifecycle
                }
                if (replacement != null) snapshot = replacement
                delay(5 * 60 * 1000L)
            }
        }
    }
    return snapshot?.takeIf { current() }
}

/** Overlay the art only. Menus, filtering and resume always use the unchanged local item. */
@Composable
internal fun BoxScope.TraktWatchedBadge(item: MetaItem) {
    val label = when (LocalTraktHistory.current?.mark(item)) {
        TraktHistoryImport.Mark.WATCHED -> "Watched on Trakt"
        TraktHistoryImport.Mark.EPISODES -> "Episodes watched on Trakt"
        null -> return
    }
    Text(
        label,
        style = VortXTheme.type.label.copy(color = Color.White),
        modifier = Modifier.align(Alignment.BottomStart).padding(6.dp)
            .background(Color.Black.copy(alpha = 0.82f), RoundedCornerShape(6.dp))
            .padding(horizontal = 6.dp, vertical = 3.dp),
    )
}
