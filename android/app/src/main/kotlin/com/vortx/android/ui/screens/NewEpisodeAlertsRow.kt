package com.vortx.android.ui.screens

import android.Manifest
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.notifications.NewEpisodeNotifications
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.GlassButton

/** Both launchers share the live master switch. Only its explicit on action can request permission. */
@Composable
internal fun NewEpisodeAlertsRow(
    tv: Boolean = false,
    toggle: @Composable (label: String, detail: String, checked: Boolean, change: (Boolean) -> Unit) -> Unit =
        { label, detail, checked, change -> ToggleRow(label, detail, checked, change) },
    entry: @Composable (open: () -> Unit) -> Unit =
        { open -> GlassButton(onClick = open) { Text(stringResource(R.string.reminders_title)) } },
) {
    val appContext = LocalContext.current.applicationContext
    val active = ProfileStore.sharedOrNull()?.activeProfile?.collectAsStateWithLifecycle()?.value
    if (active?.isKids == true) return
    val enabled by remember(appContext) { NewEpisodeNotifications.enabledChanges(appContext) }
        .collectAsStateWithLifecycle(initialValue = NewEpisodeNotifications.isEnabled(appContext))
    var allowed by remember { mutableStateOf(NewEpisodeNotifications.canPost(appContext)) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { allowed = NewEpisodeNotifications.canPost(appContext) }
    val permissionLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        allowed = NewEpisodeNotifications.canPost(appContext)
        if (allowed) NewEpisodeNotifications.scheduleSweepIfEnabled(appContext)
    }
    val detail = if (enabled && !allowed) R.string.reminders_blocked else R.string.reminders_master_detail
    toggle(stringResource(R.string.reminders_master), stringResource(detail), enabled) { next ->
        if (ProfileStore.sharedOrNull()?.active?.isKids != true) {
            NewEpisodeNotifications.setEnabled(appContext, next)
            if (next && !allowed && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
                permissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }
    if (enabled) EpisodeReminderEntry(tv, entry)
}
