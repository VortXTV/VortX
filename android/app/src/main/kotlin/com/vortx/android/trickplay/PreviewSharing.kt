package com.vortx.android.trickplay

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.VortXApplication
import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.SeekPreviewSettings
import com.vortx.android.sources.TrackViewer
import com.vortx.android.model.trackViewerKey

/** Sharing is a device-local grant for one confirmed adult profile. Read settings never mint it. */
internal class PreviewSharing(
    context: Context,
    private val viewer: TrackViewer,
    private val currentViewer: (VortXApplication?) -> TrackViewer? = { TrackViewer.current(it) },
) {
    private val app = context.applicationContext
    companion object {
        const val FILE = "vortx_preview_consent"
        private val bindingLock = Any()
    }
    private val prefs = app.getSharedPreferences(FILE, Context.MODE_PRIVATE)
    // A pre-v2 opt-in had no roster index. It must never authorize a recreated profile.
    private val prefix = "preview.v2." + trackViewerKey(viewer.account, viewer.profileId, viewer.scope).bound
    private val key = "$prefix.share"
    private val settingsKey = "$prefix.settings"

    // Roster removal prunes this non-backed-up preference. Recreating the same ID gets a new cache.
    fun replayBinding(): String? = synchronized(bindingLock) {
        if (!retained()) return@synchronized null
        val key = "$prefix.replay"
        val binding = prefs.getString(key, null) ?: java.util.UUID.randomUUID().toString().also {
            prefs.edit().putString(key, it).apply()
        }
        "$prefix.$binding".takeIf { retained() }
    }

    // The picker, PIN or Kids setting can replace access without retiring playback.
    fun enabled(): Boolean = viewer.epoch.isActive && prefs.getBoolean(key, false) &&
        viewer.retainedBy(currentViewer(app as? VortXApplication))

    fun setEnabled(enabled: Boolean) {
        if (!viewer.retainedBy(currentViewer(app as? VortXApplication))) return
        prefs.edit().putBoolean(key, enabled).apply()
    }

    // Same non-backup, per-viewer scope, separate from the sharing grant.
    fun retained() = viewer.retainedBy(currentViewer(app as? VortXApplication))

    fun previews(): SeekPreviewSettings = if (!retained()) SeekPreviewSettings(PreviewDensity.OFF) else
        runCatching { SeekPreviewSettings.decode(prefs.getString(settingsKey, null)) }
            .getOrDefault(SeekPreviewSettings(PreviewDensity.OFF))

    fun setPreviews(settings: SeekPreviewSettings): Boolean {
        if (!retained()) return false
        prefs.edit().putString(settingsKey, settings.encode()).apply()
        return previews() == settings
    }

    fun observePreviews(onChanged: (SeekPreviewSettings) -> Unit): AutoCloseable {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (changed == settingsKey || changed == null) onChanged(previews())
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        return AutoCloseable { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }

    fun observeWithdrawal(onRevoked: () -> Unit): AutoCloseable {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if ((changed == key || changed == null) && !enabled()) onRevoked()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        return AutoCloseable { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
}
