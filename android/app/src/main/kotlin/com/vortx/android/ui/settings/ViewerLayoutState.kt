package com.vortx.android.ui.settings

import android.content.SharedPreferences
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.player.CaptionViewer
import com.vortx.android.player.captionFile
import com.vortx.android.profile.ProfileStore

internal fun viewerLayoutKey(viewer: String) = "settings.layout.v1.$viewer"
internal val LocalViewerLayout = compositionLocalOf<ViewerLayoutState?> { null }

internal class ViewerLayoutState(private val session: ViewerLayoutSession, val permitsSetup: Boolean = false) {
    fun current(expected: ViewerLayout) = permitsSetup && session.read() == expected

    fun saveSetup(before: ViewerLayout, next: ViewerLayout): Boolean = try {
        current(before) && save(before, next) && current(next)
    } catch (_: RuntimeException) {
        false
    }

    var value by mutableStateOf(session.read() ?: ViewerLayout())
        private set

    // Remain expanded on return from a nested screen. Never persist the temporary All settings view.
    var expanded by mutableStateOf(false)

    fun refresh() {
        val next = session.read() ?: ViewerLayout()
        if (next.simple != value.simple) expanded = false
        value = next
    }

    fun save(before: ViewerLayout, next: ViewerLayout): Boolean {
        val saved = session.save(before, next)
        refresh()
        return saved
    }
}

@Composable
internal fun rememberViewerLayout(): ViewerLayoutState? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val manager = app.syncManager ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val account by manager.sessionOwnerPresentation.collectAsStateWithLifecycle()
    val roster by profiles.pickerRoster.collectAsStateWithLifecycle()
    val profile by profiles.activeProfile.collectAsStateWithLifecycle()
    val visit = profiles.preparedPlaybackChanges.collectAsStateWithLifecycle().value
    val viewer = remember(app, account, roster, profile, visit) { CaptionViewer.current(app) } ?: return null
    val key = viewerLayoutKey(viewer.key)
    val file = remember(app) { captionFile(app) }
    val session = remember(file, viewer, visit) {
        ViewerLayoutSession(
            current = { profiles.preparedPlaybackChanges.value === visit && CaptionViewer.current(app) == viewer },
            load = { try { file.getString(key, null) } catch (_: ClassCastException) { null } },
            write = { raw ->
                if (raw == null) file.edit().remove(key).apply()
                else file.edit().putString(key, raw).apply()
            },
        )
    }
    val state = remember(session) { ViewerLayoutState(session, viewer.personal) }
    DisposableEffect(session) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (changed == null || changed == key) state.refresh()
        }
        file.registerOnSharedPreferenceChangeListener(listener)
        state.refresh()
        onDispose {
            file.unregisterOnSharedPreferenceChangeListener(listener)
            session.retire()
        }
    }
    return state
}

/** Nested editors may temporarily replace the shell. Only an actual tab departure ends All settings. */
@Composable
internal fun ViewerSettingsVisit(active: Boolean) {
    val viewer = LocalViewerLayout.current
    LaunchedEffect(viewer, active) {
        if (!active) viewer?.expanded = false
    }
}
