package com.vortx.android.trickplay

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.VortXApplication
import com.vortx.android.sources.TrackViewer
import java.security.MessageDigest

/** Sharing is a device-local grant for one confirmed adult profile. Read settings never mint it. */
internal class PreviewSharing(
    context: Context,
    private val viewer: TrackViewer,
    private val currentViewer: (VortXApplication?) -> TrackViewer? = { TrackViewer.current(it) },
) {
    private val app = context.applicationContext
    private val prefs = app.getSharedPreferences("vortx_preview_consent", Context.MODE_PRIVATE)
    private val key = MessageDigest.getInstance("SHA-256")
        .digest("preview-v1|${viewer.scope}".toByteArray())
        .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    // The picker, PIN or Kids setting can replace access without retiring playback.
    fun enabled(): Boolean = viewer.epoch.isActive && prefs.getBoolean(key, false) &&
        viewer.retainedBy(currentViewer(app as? VortXApplication))

    fun setEnabled(enabled: Boolean) {
        if (!viewer.retainedBy(currentViewer(app as? VortXApplication))) return
        prefs.edit().putBoolean(key, enabled).apply()
    }

    fun observeWithdrawal(onRevoked: () -> Unit): AutoCloseable {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if ((changed == key || changed == null) && !enabled()) onRevoked()
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        return AutoCloseable { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }
}
