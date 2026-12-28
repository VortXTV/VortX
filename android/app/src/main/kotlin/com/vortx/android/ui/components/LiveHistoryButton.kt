package com.vortx.android.ui.components

import android.widget.Toast
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.player.playerSheetBackKeys
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.VortXTheme

/** A non-kids profile can still have a maturity limit or a pending selection. */
@Composable
internal fun rememberLiveHudAccess(
    owner: ContinueWatchingOwner, profiles: ProfileStore? = ProfileStore.sharedOrNull(),
): (() -> Boolean)? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val manager = app.syncManager ?: return null
    profiles ?: return null
    val ui by manager.sessionUiState.collectAsStateWithLifecycle()
    val paused by manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle()
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, ui) ?: return null
    val token by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    if (paused || !profiles.isUnrestrictedAdult(roster)) return null
    return remember(owner, profiles, manager, roster, token) {
        val viewer = liveBackupAccess(owner, profiles, token)
        val access = { viewer() && !manager.pickerFileRecoveryPaused.value &&
            profiles.isUnrestrictedAdult(roster) && app.isPickerRosterCurrent(manager, roster) }
        access
    }.takeIf { it() }
}

/** A profile can acquire restrictions without changing its ID. Retire already displayed actions too. */
@Composable
internal fun rememberLiveHistoryAccess(live: LiveTVPreferences, state: LiveTVPreferences.State): (() -> Boolean)? {
    val viewer = LocalFixtureViewer.current ?: return null
    val access = rememberLiveHudAccess(viewer.publisher) ?: return null
    val board = LocalLiveBoardCurrent.current
    return { access() && viewer.active() && board() && live.historyCurrent(state) }
}

/** The same setting is reachable before starting a channel, including on a TV without touch. */
@Composable
internal fun LiveHistoryButton(
    live: LiveTVPreferences, state: LiveTVPreferences.State, access: (() -> Boolean)?, tv: Boolean, beforeOpen: () -> Unit = {},
) {
    val viewer = LocalFixtureViewer.current ?: return
    if (access == null || !access()) return
    key(viewer, state.binding, state.historyRevision) {
        ChannelHistoryAction(tv, state.historyEnabled, access, beforeOpen) { enabled ->
            live.setChannelHistory(state, viewer.publisher, enabled, access)
        }
    }
}

@Composable
internal fun ChannelHistoryAction(
    tv: Boolean, enabled: Boolean, current: () -> Boolean, beforeOpen: () -> Unit = {}, change: (Boolean) -> Boolean,
) {
    var open by remember { mutableStateOf(false) }
    val label = stringResource(if (enabled) R.string.live_history_on else R.string.live_history_off)
    RecordAction(tv, label) {
        if (current()) {
            beforeOpen()
            open = true
        }
    }
    if (!open) return
    val context = LocalContext.current
    val close = { open = false }
    GuideDialog(close) {
        var failed by remember { mutableStateOf(false) }
        fun apply(next: Boolean) {
            if (!open) return
            if (current() && change(next)) {
                close()
                Toast.makeText(context, when {
                    !next -> R.string.live_history_disabled
                    !enabled -> R.string.live_history_enabled
                    else -> R.string.live_history_cleared
                }, Toast.LENGTH_SHORT).show()
            } else failed = true
        }
        Column(Modifier.playerSheetBackKeys(label, close).verticalScroll(rememberScrollState()).padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            RecordHeading(tv, label, close)
            Text(stringResource(if (enabled) R.string.live_history_explain else R.string.live_history_paused),
                style = VortXTheme.type.body)
            RecordAction(tv, stringResource(if (enabled) R.string.live_history_disable else R.string.live_history_enable)) {
                apply(!enabled)
            }
            if (enabled) RecordAction(tv, stringResource(R.string.live_history_clear)) { apply(true) }
            if (failed) RecordNotice(stringResource(R.string.live_hud_error))
        }
    }
}
