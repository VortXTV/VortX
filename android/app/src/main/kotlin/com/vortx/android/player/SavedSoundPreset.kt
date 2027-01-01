package com.vortx.android.player

import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner

// A separate slot in the same device-only file as caption looks. Only the preset name is saved.
private fun soundKey(viewerKey: String) = "sound.v1.$viewerKey"

private const val SOUND_SCOPE = "sound.scope.v1."

// Register membership when a complete roster is accepted. A viewer may save a
// ceiling without ever opening captions, then disappear while the app is closed.
internal fun retainSoundPreferences(file: SharedPreferences, owner: String, slots: Map<String, String>) {
    if (owner.isBlank()) return
    val scope = captionScopeDigest(owner) + "."
    val live = slots.mapNotNull { (id, binding) ->
        CaptionViewer.key(owner, id)?.let { it to scope + captionScopeDigest(binding) }
    }.toMap()
    val saved = file.all
    val edit = file.edit()
    saved.forEach { (name, marker) ->
        if (name.startsWith(SOUND_SCOPE) && marker is String && marker.startsWith(scope)) {
            val key = name.removePrefix(SOUND_SCOPE)
            if (live[key] != marker && CaptionFont.validKey(key)) {
                edit.remove(soundKey(key)).remove(SoundRulesFile(file, key).key).remove(name)
                saved.keys.filter { it.startsWith(delayPrefix(key)) }.forEach(edit::remove)
            }
        }
    }
    live.forEach { (key, marker) ->
        if (saved[SOUND_SCOPE + key] != marker) edit.putString(SOUND_SCOPE + key, marker)
    }
    edit.apply()
}

internal fun forgetSavedSoundPreset(file: SharedPreferences, profile: String, owner: String?) {
    val key = CaptionViewer.key(owner, profile) ?: return
    val edit = file.edit().remove(soundKey(key)).remove(SoundRulesFile(file, key).key).remove(SOUND_SCOPE + key)
    file.all.keys.filter { it.startsWith(delayPrefix(key)) }.forEach(edit::remove)
    edit.apply()
}

internal fun SessionAudioPresetState.saveablePreset() = selected?.takeIf {
    availability == SessionAudioPresetAvailability.READY && canSelect(it)
}

/** An explicit bookmark for a checked selection. Opening a new session never applies it. */
internal class SavedSoundPreset(
    private val file: SharedPreferences,
    private val viewer: CaptionViewer,
    val selected: SessionAudioPreset,
    private val currentViewer: () -> CaptionViewer?,
    private val currentState: () -> SessionAudioPresetState,
    private val admit: (() -> Boolean) -> Boolean,
    private val refresh: () -> Unit,
) {
    private val key = soundKey(viewer.key)
    private var retired = false
    private fun read(): SessionAudioPreset? {
        val name = runCatching { file.getString(key, null) }.getOrNull()
        return SessionAudioPreset.entries.firstOrNull { it.name == name }
    }
    val saved = read()

    fun retire() { retired = true }

    private fun current(action: (SessionAudioPresetState) -> Boolean) = !retired && admit {
        val state = currentState()
        !retired && viewer == currentViewer() && state.saveablePreset() == selected && saved == read() && action(state)
    }

    fun save() = change(selected)
    fun clear() = change(null)

    private fun change(next: SessionAudioPreset?): Boolean {
        if (next == saved) return false
        val changed = current {
            if (next == null) file.edit().remove(key).apply() else file.edit().putString(key, next.name).apply()
            true
        }
        if (changed) refresh()
        return changed
    }

    fun recall(select: (SessionAudioPreset) -> Unit): Boolean {
        val preset = saved ?: return false
        if (preset == selected || !current { it.canSelect(preset) }) return false
        // Route through the ordinary checked control outside the account and profile monitors.
        select(preset)
        return true
    }
}

@Composable
internal fun rememberSavedSoundPreset(
    viewer: CaptionViewer?, engine: PlayerEngine, session: PlayerPlaybackSessionKey, route: Long,
    state: PlayerState, active: Boolean, admit: (() -> Boolean) -> Boolean,
): SavedSoundPreset? {
    val mountedViewer = remember { viewer }
    if (!active || viewer == null || viewer != mountedViewer) return null
    val selected = state.sessionAudioPreset.saveablePreset() ?: return null
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val latestAdmission by rememberUpdatedState(admit)
    var revision by remember { mutableIntStateOf(0) }
    val slot = remember(context, lifecycle, engine, session, route, state.audioTracks, state.sessionAudioPreset, revision) {
        SavedSoundPreset(captionFile(context), viewer, selected, { CaptionViewer.current(context) },
            { engine.state.value.sessionAudioPreset },
            { action -> lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && latestAdmission(action) },
            { revision++ })
    }
    DisposableEffect(slot) { onDispose { slot.retire() } }
    return slot
}
