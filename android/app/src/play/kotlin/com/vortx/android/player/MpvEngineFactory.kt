package com.vortx.android.player

import android.content.Context

/// `play` flavor factory: libmpv is NEVER packaged in the Play-Store build (the GPLv3 mpv/ffmpeg native
/// libs are scoped to `fullImplementation`), so this always returns null and [PlayerEngineRouter.engine]
/// always resolves to the ExoPlayer engine. This is the flavor-specific half of the seam declared
/// (contract-only) in [PlayerEngine]; keeping it here means the `play` variant has no reference to any
/// libmpv class and compiles clean without the AAR.
object MpvEngineFactory {
    const val isBundled: Boolean = false

    /// The identity a prepared final URL is captured with on this flavor: the agent Media3's HTTP stack sends
    /// when no agent is set (the platform `http.agent`). [ExoPlayerEngine] sets exactly this agent when it opens a
    /// captured final URL, so the probe and the open carry the same identity, and it reopens the add-on link once
    /// when that URL fails before anything played. Null (no agent on this runtime) never probes.
    val transportUserAgent: String? get() = System.getProperty("http.agent")?.takeIf { it.isNotBlank() }

    fun create(context: Context): PlayerEngine? = null
}
