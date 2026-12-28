package com.vortx.android.ui.settings

import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.player.CaptionViewer
import com.vortx.android.player.captionFile
import com.vortx.android.profile.ProfileStore

// Use the same backup-excluded, profile-local file and admission as the player control editor.
// Only stable section IDs are stored. The TV and touch surfaces have different sections.
private fun settingsOrderKey(viewerKey: String, tv: Boolean) =
    "settings.order.v1.${if (tv) "tv" else "touch"}.$viewerKey"

internal fun forgetSettingsOrder(file: SharedPreferences, profile: String, owner: String?) {
    val viewer = CaptionViewer.key(owner, profile) ?: return
    file.edit().remove(settingsOrderKey(viewer, false)).remove(settingsOrderKey(viewer, true))
        .remove(viewerLayoutKey(viewer)).apply()
}

internal class SettingsOrderState(val tv: Boolean, private val session: SettingsOrderSession?) {
    val temporary get() = session == null
    var layout by mutableStateOf(session?.initial ?: SettingsOrder.Default)
        private set
    var showAll by mutableStateOf(false)

    fun save(next: SettingsOrder): Boolean {
        if (session?.save(layout, next) == false) return false
        layout = next
        showAll = false
        return true
    }
}

@Composable
internal fun rememberSettingsOrder(tv: Boolean): SettingsOrderState {
    val context = LocalContext.current.applicationContext
    val profiles = ProfileStore.sharedOrNull()
    val manager = (context as? VortXApplication)?.syncManager
    val account = manager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()?.value
    val roster = profiles?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val profile = profiles?.activeProfile?.collectAsStateWithLifecycle()?.value
    val visit = profiles?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val session = remember(context, tv, account, roster, profile, visit) {
        // A child or a pending profile selection may arrange this view, but never reads or writes an adult layout.
        CaptionViewer.current(context)?.let { viewer ->
            val key = settingsOrderKey(viewer.key, tv)
            val file = captionFile(context)
            SettingsOrderSession(
                current = { profiles?.preparedPlaybackChanges?.value === visit && CaptionViewer.current(context) == viewer },
                read = { try { file.getString(key, null) } catch (_: ClassCastException) { null } },
                write = { value ->
                    val edit = file.edit()
                    if (value == null) edit.remove(key) else edit.putString(key, value)
                    edit.apply()
                },
            )
        }
    }
    DisposableEffect(session) { onDispose { session?.retire() } }
    return remember(tv, session, account, profile, visit) { SettingsOrderState(tv, session) }
}
