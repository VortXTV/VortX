package com.vortx.android.party

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.BuildConfig
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent

/** One device, including all of its activities. Room creation and revocation run on Main. */
internal class WatchPartyVisibility(initiallyShown: Boolean, private val persist: (Boolean) -> Unit) {
    // A rapid off/on can skip a frame. Old rooms must still fail their ownership checks.
    var access by mutableStateOf<Any?>(if (initiallyShown) Any() else null)
        private set
    private val rooms = mutableSetOf<() -> Unit>()

    fun setShown(shown: Boolean) {
        if (shown == (access != null)) return
        access = if (shown) Any() else null
        if (!shown) {
            val closing = rooms.toList()
            rooms.clear()
            closing.forEach { it() }
        }
        persist(shown)
    }

    /** Close synchronously on hide, or when the shell disposes first. Never send End for everyone. */
    fun bind(expected: Any, close: () -> Unit): () -> Unit {
        if (access !== expected) {
            close()
            return {}
        }
        rooms.add(close)
        return { if (rooms.remove(close)) close() }
    }
}

@Composable
internal fun WatchPartySetting(row: @Composable (String, String, Boolean, (Boolean) -> Unit) -> Unit) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val manager = app.syncManager ?: return
    val store = ProfileStore.sharedOrNull() ?: return
    val roster = store.pickerRoster.collectAsStateWithLifecycle().value ?: return
    val lifetime = partyProfileLifetime(roster.account.id, roster.activeID) ?: return
    fun current() = WatchPartyBeta.allowed(BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE, RemoteConfig::isFeatureOn) &&
        app.isPickerRosterCurrent(manager, roster) && partyProfileLifetime(roster.account.id, roster.activeID) === lifetime
    if (!current()) return
    val visibility = app.watchPartyVisibility
    val expected = visibility.access
    row("Show Watch Party", "Turning this off hides Watch Party and disconnects this device. Others can keep watching.",
        expected != null) { shown ->
        if (visibility.access === expected && current()) visibility.setShown(shown)
    }
}
