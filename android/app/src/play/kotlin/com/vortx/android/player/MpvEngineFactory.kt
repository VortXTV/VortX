package com.vortx.android.player

import android.content.Context

/// `play` flavor factory: libmpv is NEVER packaged in the Play-Store build (the GPLv3 mpv/ffmpeg native
/// libs are scoped to `fullImplementation`), so this always returns null and [PlayerEngineRouter.engine]
/// always resolves to the ExoPlayer engine. This is the flavor-specific half of the seam declared
/// (contract-only) in [PlayerEngine]; keeping it here means the `play` variant has no reference to any
/// libmpv class and compiles clean without the AAR.
object MpvEngineFactory {
    const val isBundled: Boolean = false

    /// No prepared final URL on this flavor: the binge final transport is a libmpv lane (it reopens the add-on
    /// link inside the engine when the final URL fails before the first frame), and Media3 opens the add-on link
    /// with its own request identity, which a probe cannot stand in for. Null means the next episode is never
    /// probed here; the shared `bingeFinalTransport` switch still exists and simply has nothing to turn on.
    val transportUserAgent: String? = null

    fun create(context: Context): PlayerEngine? = null
}
