package com.vortx.android.ui.screens

import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.ui.prefs.NetworkUse
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun NetworkUseSettings(tv: Boolean, editable: () -> Boolean) {
    val device = (LocalContext.current.applicationContext as? VortXApplication)?.networkUse ?: return
    val use by device.state.collectAsStateWithLifecycle()
    var failed by remember(device) { mutableStateOf(false) }
    val connection = stringResource(when (use.cost) {
        NetworkUse.Cost.UNKNOWN -> R.string.network_cost_unknown
        NetworkUse.Cost.OFFLINE -> R.string.network_cost_offline
        NetworkUse.Cost.LIMITED -> R.string.network_cost_limited
        NetworkUse.Cost.METERED -> R.string.network_cost_metered
        NetworkUse.Cost.UNMETERED -> R.string.network_cost_unmetered
    })
    SettingsSection(title = stringResource(R.string.network_use), footer = stringResource(R.string.network_detail)) {
        BrowseChoice(tv, stringResource(R.string.network_save), use.mode, listOf(
            NetworkUse.Mode.USUAL to stringResource(R.string.network_usual),
            NetworkUse.Mode.METERED to stringResource(R.string.network_metered),
            NetworkUse.Mode.ALWAYS to stringResource(R.string.network_always),
        )) { if (editable()) failed = !device.choose(it) }
        val message = when {
            failed -> stringResource(R.string.network_save_failed)
            !use.online -> connection
            use.saving -> stringResource(R.string.network_paused, connection)
            else -> stringResource(R.string.network_normal, connection)
        }
        Text(message, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
    }
}
