package com.vortx.android.player

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.NativeSettingsFence

/** A selection captured by an old menu cannot follow a returning profile into a new visit. */
internal class CaptionSettings(
    val style: SubtitleStyle,
    val looks: CaptionLooks,
    val viewer: CaptionViewer?,
    private val readViewer: () -> CaptionViewer?,
    private val readLooks: () -> CaptionLooks,
    private val readStyle: () -> SubtitleStyle,
    private val writeLooks: (CaptionLooks) -> Unit,
    private val admit: (() -> Boolean) -> Boolean,
) {
    val available get() = viewer != null
    val personal get() = viewer?.personal == true

    // Apply the original playback and engine checks to every panel command, including save and clear.
    fun forPlayer(whenMounted: (() -> Boolean) -> Boolean) =
        CaptionSettings(style, looks, viewer, readViewer, readLooks, readStyle, writeLooks) { action ->
            whenMounted { admit(action) }
        }

    private fun change(record: CaptionLooks, write: () -> Boolean = { true }): Boolean = admit {
        if (viewer == null || viewer != readViewer() || looks != readLooks() || style != readStyle()) {
            false
        } else if (write()) {
            if (record != looks) writeLooks(record)
            true
        } else false
    }

    fun apply(next: SubtitleStyle, writeLegacy: () -> Unit): Boolean =
        (!next.adjustments.localFont || personal && looks.hasFont) && change(looks.copy(adjustments = next.adjustments)) {
            if (style.copy(adjustments = next.adjustments) != next) writeLegacy()
            true
        }

    fun setRewindCaptions(enabled: Boolean): Boolean =
        personal && change(looks.copy(captionsOnRewind = enabled))

    fun rewindCaptionsEnabled() = personal && looks.captionsOnRewind && viewer == readViewer() &&
        readLooks().captionsOnRewind

    fun saveNamed(input: String): Boolean {
        if (!personal || looks.named.size >= CAPTION_PRESET_LIMIT) return false
        val name = looks.named.availableName(input) ?: return false
        return change(looks.copy(named = looks.named + CaptionPreset(name, style)))
    }

    fun rename(index: Int, input: String): Boolean {
        if (!personal || index !in looks.named.indices) return false
        val name = looks.named.availableName(input, index) ?: return false
        val rows = looks.named.toMutableList()
        rows[index] = rows[index].copy(name = name)
        return change(looks.copy(named = rows))
    }

    fun move(index: Int, by: Int): Boolean {
        val rows = looks.named.toMutableList()
        if (!personal || index !in rows.indices || (by != -1 && by != 1) || index + by !in rows.indices) return false
        rows.add(index + by, rows.removeAt(index))
        return change(looks.copy(named = rows))
    }

    fun delete(index: Int): Boolean {
        val rows = looks.named.toMutableList()
        if (!personal || index !in rows.indices) return false
        rows.removeAt(index)
        return change(looks.copy(named = rows))
    }

    fun locks(position: Boolean, size: Boolean): Boolean =
        change(looks.copy(lockPosition = position, lockSize = size))

    // Only a prepared file rename or removal runs inside the existing viewer and mutation gate.
    fun changeFont(install: Boolean, publish: () -> Boolean): Boolean {
        if (!personal || looks.hasFont == install) return false
        val next = if (install) looks.copy(hasFont = true, adjustments = looks.adjustments.copy(localFont = true))
            else looks.withoutFont()
        return change(next, publish)
    }

    fun save(slot: Int, value: SubtitleStyle?): Boolean = when (slot) {
        0 -> change(looks.copy(first = value))
        1 -> change(looks.copy(second = value))
        else -> false
    }
}

@Composable
internal fun rememberCaptionSettings(): CaptionSettings {
    val context = LocalContext.current.applicationContext
    val store = ProfileStore.sharedOrNull()
    val manager = (context as? VortXApplication)?.syncManager
    val session = manager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()?.value
    val roster = store?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val profile = store?.activeProfile?.collectAsStateWithLifecycle()?.value
    val visit = store?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val viewer = remember(context, manager, session, roster, profile, visit) { CaptionViewer.current(context) }
    val file = remember(context) { captionFile(context) }
    val legacy = remember(context) { context.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE) }
    var revision by remember(viewer) { mutableIntStateOf(0) }
    DisposableEffect(viewer, file, legacy) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == viewer?.key || key.startsWith("stremiox.sub.")) revision++
        }
        file.registerOnSharedPreferenceChangeListener(listener)
        legacy.registerOnSharedPreferenceChangeListener(listener)
        onDispose {
            file.unregisterOnSharedPreferenceChangeListener(listener)
            legacy.unregisterOnSharedPreferenceChangeListener(listener)
        }
    }
    return remember(context, manager, viewer, revision) {
        val looks = file.captionLooks(viewer)
        CaptionSettings(
            SubtitleStyle.current(context), looks, viewer,
            readViewer = { CaptionViewer.current(context) },
            readLooks = { file.captionLooks(viewer) },
            readStyle = { SubtitleStyle.current(context) },
            writeLooks = { record ->
                val owner = (session as? com.vortx.android.sync.SessionOwnerSnapshot.Account)?.id ?: "signed-out"
                file.saveCaptionLooks(checkNotNull(viewer), owner, record)
            },
            admit = { action ->
                val admission = manager?.captureLocalLibraryMutationAdmission()
                val saved = ContinueWatchingOwnerGate.serialized {
                    admission?.invoke {
                        context.syncManager === manager &&
                            manager.sessionOwnerSnapshot() == session &&
                            NativeSettingsFence.tryFlatSettingsMutation(action) == true
                    } == true
                }
                revision++
                saved
            },
        )
    }
}
