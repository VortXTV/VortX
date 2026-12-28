package com.vortx.android.player

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.screens.SettingsSection
import com.vortx.android.ui.screens.ToggleRow

// Keep these local display choices with the other per-viewer playback controls, outside account sync.
internal fun episodeEndKey(viewerKey: String) = "episodeEnd.v1.$viewerKey"

private fun SharedPreferences.options(viewer: CaptionViewer?): EpisodeEndOptions {
    val key = episodeEndKey(viewer?.key ?: return EpisodeEndOptions.decode(0))
    return EpisodeEndOptions.decode(if (!contains(key)) null else runCatching { getInt(key, 0) }.getOrDefault(0))
}

@Composable
internal fun episodeEndOptions(viewer: CaptionViewer?): Pair<EpisodeEndOptions, Boolean> {
    val context = LocalContext.current.applicationContext
    val local = remember(context) { captionFile(context) }
    val global = remember(context) { context.getSharedPreferences(HomeDiscoverPreferences.PREFS_FILE, Context.MODE_PRIVATE) }
    var revision by remember(viewer) { mutableIntStateOf(0) }
    DisposableEffect(local, global, viewer) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == viewer?.key?.let(::episodeEndKey) ||
                key == HomeDiscoverPreferences.KEY_SPOILER_SAFE || key == HomeDiscoverPreferences.KEY_SPOILER_BLUR) revision++
        }
        local.registerOnSharedPreferenceChangeListener(listener)
        global.registerOnSharedPreferenceChangeListener(listener)
        onDispose {
            local.unregisterOnSharedPreferenceChangeListener(listener)
            global.unregisterOnSharedPreferenceChangeListener(listener)
        }
    }
    return remember(viewer, revision) {
        local.options(viewer) to (viewer == null || HomeDiscoverPreferences(context).spoilerSafe)
    }
}

@Composable
internal fun EpisodeEndSettings(viewer: CaptionViewer?) {
    viewer ?: return
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val manager = app.syncManager ?: return
    val file = captionFile(app)
    val (options, _) = episodeEndOptions(viewer)
    fun update(next: EpisodeEndOptions) {
        val admit = manager.captureLocalLibraryMutationAdmission()
        ContinueWatchingOwnerGate.serialized {
            admit?.invoke {
                NativeSettingsFence.tryFlatSettingsMutation {
                    if (app.syncManager !== manager || viewer != CaptionViewer.current(app) || file.options(viewer) != options)
                        return@tryFlatSettingsMutation false
                    file.edit().putInt(episodeEndKey(viewer.key), next.encode()).apply()
                    true
                } == true
            }
        }
    }
    SettingsSection(stringResource(R.string.episode_end_heading), stringResource(R.string.episode_end_settings_hint)) {
        ToggleRow(stringResource(R.string.episode_end_autoplay), null, options.autoplay) { update(options.copy(autoplay = it)) }
        ToggleRow(stringResource(R.string.episode_end_title), null, options.title) { update(options.copy(title = it)) }
        ToggleRow(stringResource(R.string.episode_end_description), null, options.description) { update(options.copy(description = it)) }
        ToggleRow(stringResource(R.string.episode_end_artwork), null, options.artwork) { update(options.copy(artwork = it)) }
        ToggleRow(stringResource(R.string.episode_end_countdown), null, options.countdown) { update(options.copy(countdown = it)) }
        ToggleRow(stringResource(R.string.episode_end_compact), null, options.compact) { update(options.copy(compact = it)) }
    }
}
