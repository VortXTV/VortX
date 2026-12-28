package com.vortx.android.player

import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

// Share the local-only file and adult profile boundary used by saved sound presets.
private fun toolbarKey(viewerKey: String) = "toolbar.v1.$viewerKey"

internal fun forgetPlayerControls(file: SharedPreferences, profile: String, owner: String?) {
    val key = CaptionViewer.key(owner, profile) ?: return
    file.edit().remove(toolbarKey(key)).apply()
}

internal class PlayerControlStore(
    private val file: SharedPreferences,
    private val viewer: CaptionViewer?,
    private val currentViewer: () -> CaptionViewer?,
) {
    private var retired = false
    private val key = viewer?.takeIf { it == currentViewer() }?.let { toolbarKey(it.key) }
    val editable get() = key != null && !retired

    private fun read(): PlayerControlLayout {
        if (key == null) return PlayerControlLayout.Default
        val value = try { file.getString(key, null) } catch (_: ClassCastException) { null }
        return PlayerControlLayout.decode(value)
    }

    private val value = MutableStateFlow(read())
    val layout = value.asStateFlow()

    fun retire() { retired = true }

    fun save(next: PlayerControlLayout): Boolean = ContinueWatchingOwnerGate.serialized {
        if (retired || key == null || viewer != currentViewer() || read() != value.value) return@serialized false
        val edit = file.edit()
        if (next == PlayerControlLayout.Default) edit.remove(key) else edit.putString(key, next.encode())
        edit.apply()
        value.value = next
        true
    }
}

@Composable
internal fun rememberPlayerControlStore(viewer: CaptionViewer?): PlayerControlStore {
    val context = LocalContext.current.applicationContext
    val profiles = ProfileStore.sharedOrNull()
    val visit = profiles?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val store = remember(context, viewer, visit) {
        PlayerControlStore(captionFile(context), viewer) {
            if (profiles?.preparedPlaybackChanges?.value !== visit) null else CaptionViewer.current(context)
        }
    }
    DisposableEffect(store) { onDispose { store.retire() } }
    return store
}
