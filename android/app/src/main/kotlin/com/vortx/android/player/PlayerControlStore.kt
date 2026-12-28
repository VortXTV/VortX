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

private fun shortcutsKey(viewerKey: String) = "shortcuts.v1.$viewerKey"

internal fun forgetPlayerControls(file: SharedPreferences, profile: String, owner: String?) {
    val key = CaptionViewer.key(owner, profile) ?: return
    file.edit().remove(toolbarKey(key)).remove(shortcutsKey(key)).apply()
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

    private val shortcutKey = viewer?.takeIf { key != null }?.let { shortcutsKey(it.key) }

    private fun readKeys(): PlaybackKeys {
        if (shortcutKey == null) return PlaybackKeys.Default
        val raw = try { file.getString(shortcutKey, null) } catch (_: ClassCastException) { null }
        return PlaybackKeys.decode(raw)
    }

    private val bindings = MutableStateFlow(readKeys())
    val keys = bindings.asStateFlow()

    fun currentKeys(expected: PlaybackKeys) = ContinueWatchingOwnerGate.serialized {
        editable && viewer == currentViewer() && bindings.value == expected && readKeys() == expected
    }

    fun reloadKeys(): PlaybackKeys? = ContinueWatchingOwnerGate.serialized {
        if (!editable || viewer != currentViewer()) null else readKeys().also { bindings.value = it }
    }

    fun saveKeys(next: PlaybackKeys, expected: PlaybackKeys = bindings.value): Boolean = ContinueWatchingOwnerGate.serialized {
        if (shortcutKey == null || next.conflicts.isNotEmpty() || !currentKeys(expected)) return@serialized false
        val edit = file.edit()
        if (next == PlaybackKeys.Default) edit.remove(shortcutKey) else edit.putString(shortcutKey, next.encode())
        edit.apply()
        bindings.value = next
        true
    }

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
