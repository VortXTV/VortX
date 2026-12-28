package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.debrid.DebridService
import com.vortx.android.diagnostics.DeviceServiceHealth
import com.vortx.android.diagnostics.HealthReading
import com.vortx.android.diagnostics.HealthService
import com.vortx.android.diagnostics.HealthStatus
import com.vortx.android.diagnostics.HealthViewer
import com.vortx.android.integrations.NativeProviderAccess
import com.vortx.android.integrations.SIMKLAuth
import com.vortx.android.integrations.TraktAuth
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.offlineFlow
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDimens
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn

@Composable
internal fun rememberHealthViewer(): HealthViewer? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val manager = app.syncManager ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val session = manager.sessionUiState.collectAsStateWithLifecycle().value
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, session)
    val selection = profiles.preparedPlaybackChanges.collectAsStateWithLifecycle().value
    val active = profiles.activeProfile.collectAsStateWithLifecycle().value
    val paused = manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle().value
    if (paused || active?.isKids != false || roster == null) return null
    return DeviceServiceHealth.viewer()?.takeIf { it.selection === selection && profiles.pickerRoster.value === roster }
}

@Composable
internal fun ServiceHealthScreen(viewer: HealthViewer, tv: Boolean, onBack: () -> Unit, modifier: Modifier = Modifier) {
    BackHandler(onBack = onBack)
    val context = LocalContext.current.applicationContext
    val history = DeviceServiceHealth.history
    val offline by remember(context) { offlineFlow(context).flowOn(Dispatchers.IO) }
        .collectAsStateWithLifecycle(initialValue = false)
    // Age only the in-memory results while this screen is visible. No service, vault or log reads.
    val rows by remember(viewer) {
        val ticks = flow { while (true) { emit(Unit); delay(1_000L) } }
        combine(history.changes, NativeProviderAccess.revision, ticks) { _, _, _ ->
            history.rows(viewer).mapValues { (service, row) ->
                when (service) {
                    HealthService.TRAKT -> row.ifSupported(TraktAuth.isConfigured)
                    HealthService.SIMKL -> row.ifSupported(SIMKLAuth.isConfigured)
                    else -> row
                }
            }
        }.flowOn(Dispatchers.Default)
    }.collectAsStateWithLifecycle(initialValue = emptyMap())
    if (DeviceServiceHealth.viewer() != viewer) {
        LaunchedEffect(viewer) { onBack() }
        return
    }
    ServiceHealthContent(rows, offline, tv, onBack, { history.clear(viewer) }, modifier)
}

@Composable
internal fun ServiceHealthContent(
    rows: Map<HealthService, HealthReading>, offline: Boolean, tv: Boolean,
    onBack: () -> Unit, onClear: () -> Unit, modifier: Modifier = Modifier,
) {
    val colors = VortXTheme.colors
    val spacing = VortXTheme.spacing
    val back = remember { FocusRequester() }
    var cleared by remember { mutableStateOf(false) }
    val empty = rows.values.none { it.status != HealthStatus.UNKNOWN && it.status != HealthStatus.UNSUPPORTED }
    LaunchedEffect(empty) { if (!empty) cleared = false }
    BoxWithConstraints(modifier.fillMaxSize().background(colors.canvas), contentAlignment = Alignment.TopCenter) {
        val wide = maxWidth >= 600.dp
        Column(
            Modifier.widthIn(max = if (tv) 960.dp else 760.dp).fillMaxWidth().verticalScroll(rememberScrollState())
                .padding(if (tv) TvDimens.edge else spacing.edge),
            verticalArrangement = Arrangement.spacedBy(spacing.sm),
        ) {
            GlassButton(onClick = onBack, modifier = Modifier.focusRequester(back)) {
                Icon(VortXIcons.back, contentDescription = null)
                Text(stringResource(R.string.health_back))
            }
            Text(stringResource(R.string.health_title), style = VortXTheme.type.sectionTitle,
                modifier = Modifier.semantics { heading() })
            Text(stringResource(R.string.health_about), style = VortXTheme.type.body, color = colors.textSecondary)
            if (offline) {
                Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }
                    .background(colors.control, VortXShapes.control).padding(spacing.sm),
                    horizontalArrangement = Arrangement.spacedBy(spacing.sm)) {
                    Icon(VortXIcons.wifiOff, contentDescription = null, tint = colors.textPrimary)
                    Text(stringResource(R.string.health_offline), style = VortXTheme.type.body)
                }
            }
            if (rows.isEmpty()) return@Column
            for ((service, row) in rows) {
                val group = when (service) {
                    HealthService.TRAKT -> R.string.health_trackers
                    HealthService.REAL_DEBRID -> R.string.health_debrid
                    else -> null
                }
                if (group != null) Text(stringResource(group), style = VortXTheme.type.cardTitle,
                    modifier = Modifier.padding(top = spacing.sm).semantics { heading() })
                ServiceHealthRow(service, row, tv, wide)
            }
            Text(stringResource(R.string.health_private), style = VortXTheme.type.body, color = colors.textSecondary)
            GlassButton(onClick = { onClear(); cleared = true },
                modifier = Modifier.fillMaxWidth().testTag("service-health-clear")) {
                Text(stringResource(R.string.health_clear))
            }
            if (cleared && empty) Text(stringResource(R.string.health_cleared), style = VortXTheme.type.body,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
        }
    }
    LaunchedEffect(tv) { if (tv) back.requestFocus() }
}

@Composable
private fun ServiceHealthRow(service: HealthService, row: HealthReading, tv: Boolean, wide: Boolean) {
    val colors = VortXTheme.colors
    val label = when (service) {
        HealthService.ADDONS -> stringResource(R.string.health_addons)
        HealthService.TRAKT -> "Trakt"
        HealthService.SIMKL -> "SIMKL"
        HealthService.MDBLIST -> "MDBList"
        HealthService.REAL_DEBRID -> DebridService.REAL_DEBRID.displayName
        HealthService.ALL_DEBRID -> DebridService.ALL_DEBRID.displayName
        HealthService.PREMIUMIZE -> DebridService.PREMIUMIZE.displayName
        HealthService.TOR_BOX -> DebridService.TOR_BOX.displayName
    }
    val count = if ((row.total ?: 0) > 0) stringResource(R.string.health_batch,
        row.responding ?: 0, row.total ?: 0, row.slow ?: 0) else null
    val timing = row.durationMillis?.let {
        stringResource(if (service == HealthService.ADDONS) R.string.health_slowest else R.string.health_latency, it)
    }
    val age = row.ageMinutes?.let {
        if (it == 0) stringResource(R.string.health_recent) else stringResource(R.string.health_minutes, it)
    }
    var focused by remember { mutableStateOf(false) }
    Column(
        Modifier.fillMaxWidth().testTag("service-health-${service.name}").semantics(mergeDescendants = true) {}
            .onFocusChanged { focused = it.isFocused }.focusable()
            .background(colors.control, VortXShapes.control)
            .border(if (focused) 3.dp else 1.dp, if (focused) colors.textPrimary else colors.hairline, VortXShapes.control)
            .padding(horizontal = VortXTheme.spacing.md, vertical = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        val detail = listOfNotNull(count, timing, age).joinToString(" · ")
        if (wide) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
                Text(label, style = VortXTheme.type.cardTitle, color = colors.textPrimary, modifier = Modifier.weight(1f))
                Column(Modifier.weight(2f)) {
                    Text(stringResource(row.status.label()), style = VortXTheme.type.body, color = colors.textPrimary)
                    if (detail.isNotEmpty()) Text(detail, style = if (tv) VortXTheme.type.body else VortXTheme.type.label,
                        color = colors.textSecondary)
                }
            }
        } else {
            Text(label, style = VortXTheme.type.cardTitle, color = colors.textPrimary)
            Text(stringResource(row.status.label()), style = VortXTheme.type.body, color = colors.textPrimary)
            if (detail.isNotEmpty()) Text(detail, style = VortXTheme.type.label, color = colors.textSecondary)
        }
    }
}

private fun HealthStatus.label() = when (this) {
    HealthStatus.UNKNOWN -> R.string.health_unknown
    HealthStatus.STALE -> R.string.health_stale
    HealthStatus.UNSUPPORTED -> R.string.health_unsupported
    HealthStatus.REACHABLE -> R.string.health_reachable
    HealthStatus.REDIRECT -> R.string.health_redirect
    HealthStatus.AUTH_REQUIRED -> R.string.health_auth
    HealthStatus.BLOCKED -> R.string.health_blocked
    HealthStatus.SIGNED_OUT -> R.string.health_signed_out
    HealthStatus.ACCESS_EXPIRED -> R.string.health_expired
    HealthStatus.RATE_LIMITED -> R.string.health_limited
    HealthStatus.QUOTA -> R.string.health_quota
    HealthStatus.TIMED_OUT -> R.string.health_timeout
    HealthStatus.SERVER_ERROR -> R.string.health_server
    HealthStatus.UNAVAILABLE -> R.string.health_unavailable
    HealthStatus.NO_RESPONSE -> R.string.health_no_response
    HealthStatus.REQUEST_FAILED -> R.string.health_failed
    HealthStatus.NO_ADDONS -> R.string.health_no_addons
    HealthStatus.CHECK_FAILED -> R.string.health_checks_failed
    HealthStatus.PARTIAL -> R.string.health_partial
    HealthStatus.SLOW -> R.string.health_slow
}
