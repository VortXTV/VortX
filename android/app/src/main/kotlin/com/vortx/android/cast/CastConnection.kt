package com.vortx.android.cast

/// Passive discovery may be empty until the viewer opens the active device chooser.
enum class CastAvailability {
    /// Cast is not usable at all: no Google Play services, or the framework failed to initialize. The
    /// button never shows.
    UNAVAILABLE,

    /// The framework is ready but has not found a receiver yet.
    NO_DEVICES,

    /// Receivers are reachable but none is connected: the button shows the idle Cast glyph.
    AVAILABLE,

    /// A session is being established (device picked, handshake in flight).
    CONNECTING,

    /// A receiver is connected and playing our media: the button shows the connected glyph and the casting
    /// overlay takes over the player surface.
    CONNECTED;

    val offersVideoChooser: Boolean get() = this != UNAVAILABLE
}

/// The immutable snapshot the cast UI renders. The [CastManager] copies-on-write and republishes this
/// through its `StateFlow`; the composables never read the manager (or the RemoteMediaClient) directly.
/// This is the cast-side analogue of `PlayerState` -- position / duration / paused for the remote receiver
/// instead of the local engine.
data class CastPlaybackState(
    val availability: CastAvailability = CastAvailability.UNAVAILABLE,
    /// The connected receiver's friendly name (e.g. "Living Room TV"), or null when not connected.
    val deviceName: String? = null,
    val isConnected: Boolean = false,
    val isPlaying: Boolean = false,
    val isPaused: Boolean = false,
    val isBuffering: Boolean = false,
    /// Receiver playhead + media duration in milliseconds (0 until the receiver reports them).
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    /** Opaque mounted playback selection; absent until this load is confirmed by the receiver. */
    val owner: String? = null,
    /** A matching receiver status included a non-zero video size. */
    val videoReported: Boolean = false,
    /** Only a fresh, owned media status can supply receiver controls. */
    val receiver: CastReceiverPanel? = null,
    val canTogglePlayback: Boolean = false,
    val canSeek: Boolean = false,
)
