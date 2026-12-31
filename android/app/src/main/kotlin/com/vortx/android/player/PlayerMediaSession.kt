package com.vortx.android.player

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.Looper
import android.view.KeyEvent
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackParameters
import androidx.media3.common.Player
import androidx.media3.common.SimpleBasePlayer
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.MediaSession
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import coil3.request.allowHardware
import coil3.toBitmap
import com.vortx.android.R
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/// The system MediaSession for the player (issue #77): headset/Bluetooth transport buttons, the
/// Android TV now-playing surface, and assistant "pause"/"resume" all drive the session, which
/// drives the LIVE engine through the engine-agnostic [PlayerEngine] seam.
///
/// media3-session is already a declared dependency (see build.gradle.kts's media3 block), so this
/// uses the modern androidx.media3.session.MediaSession, NOT the legacy MediaSessionCompat. A media3
/// session wants a media3 [Player], and the libmpv engine is no such thing, so [EngineSessionPlayer]
/// adapts the seam via [SimpleBasePlayer], the artifact's own base class for exactly this "custom
/// player behind a session" shape: we declare a State snapshot + command set, it handles the Player
/// surface, threading checks, and listener diffing.
///
/// The session and its notification live as long as the mounted player composition. Playback
/// in the background follows the player's lifecycle and existing background playback setting.
///
/// D-PAD SAFETY (the TV contract): a MediaSession routes MEDIA transport keys (play/pause/ffwd/rew,
/// headset hook) only. D-pad arrows/center arrive through the ordinary window input pipeline into
/// the chrome's Compose focus system and [PlayerScreen]'s onKeyEvent, untouched by the session, so
/// TV navigation cannot be stolen by this file. Media keys the WINDOW consumes first (see
/// PlayerScreen's explicit media-key handling) never even reach the session; the session catches
/// the rest (screen-off remotes, headsets, assistant).
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
internal class EngineSessionPlayer(
    private val engine: PlayerEngine,
    private val playable: Playable,
    private val setUserPlaying: (Boolean) -> Unit,
    private val onUserSeek: () -> Unit,
    private val onSeekIssued: (PlayerState, PlayerState) -> Unit,
    looper: Looper,
    private val rewindInput: RewindInput,
    private val readNext: () -> SystemNextOffer<Episode>?,
    private val playNext: (Episode) -> Unit,
    private val episodeResume: ManualEpisodeResume? = null,
) : SimpleBasePlayer(looper) {

    private val next = SystemEpisodeNext<Episode>()
    val nextToken: Any? get() = next.token

    /// The playback speed the chrome last applied (the engine does not republish it). Feeds the
    /// session's PlaybackParameters so controller position extrapolation stays honest at 1.25x.
    private var speed: Float = 1.0f

    /// One stable supplier instance: SimpleBasePlayer diffs State by equality, and a fresh lambda
    /// per snapshot would read as a position change on every invalidate, spamming controllers.
    private val positionSupplier = PositionSupplier { engine.state.value.positionMs.coerceAtLeast(0L) }

    /// The Now-Playing identity + display metadata derived once from [Playable] (episode title as the
    /// title line, "Show · SxxEyy" as the artist line, "Season N" as the album, live flag, poster URL),
    /// exactly the mapping [NowPlayingPolicy] defines. Mirrors Apple `NowPlayingItem`.
    private val nowPlaying = NowPlayingItem.from(playable)
    private val isLive = nowPlaying.isLive

    /// The single session MediaItem, rebuilt when the off-thread poster decode lands. Artwork is fetched
    /// off the main thread by [PlayerMediaSessionEffect] and attached via [setArtwork], so a missing or
    /// slow poster never delays the card (it publishes immediately, the art attaches when it arrives),
    /// matching Apple's `beginArtwork`.
    @Volatile
    private var artworkData: ByteArray? = null
    private var mediaItemData: MediaItemData = buildItemData()
    private var lastDurationMs: Long = Long.MIN_VALUE
    private var cachedItemData: MediaItemData = mediaItemData

    /// Build the metadata + item from the current Now-Playing values (and any decoded artwork). The
    /// title/artist/album come straight from [NowPlayingPolicy], so the card reads the same as Apple's.
    private fun buildItemData(): MediaItemData {
        val builder = MediaMetadata.Builder()
            .setTitle(NowPlayingPolicy.primaryTitle(nowPlaying))
            .setArtist(NowPlayingPolicy.secondaryLine(nowPlaying))
            .setSubtitle(NowPlayingPolicy.secondaryLine(nowPlaying))
            .setAlbumTitle(NowPlayingPolicy.seasonLine(nowPlaying))
        nowPlaying.artworkUrl?.takeIf { it.isNotBlank() }
            ?.let { runCatching { builder.setArtworkUri(android.net.Uri.parse(it)) } }
        artworkData?.let { builder.setArtworkData(it, MediaMetadata.PICTURE_TYPE_FRONT_COVER) }
        return MediaItemData.Builder(SESSION_ITEM_UID)
            .setMediaItem(
                MediaItem.Builder().setMediaId(playable.url).setMediaMetadata(builder.build()).build(),
            )
            .build()
    }

    /// Attach the off-thread-decoded poster and re-publish so the card shows real art. Called on the
    /// session looper (main). Mirrors Apple `artworkArrived`.
    fun setArtwork(bytes: ByteArray) {
        artworkData = bytes
        mediaItemData = buildItemData()
        lastDurationMs = Long.MIN_VALUE // force the duration cache to rebuild off the new metadata
        invalidateState()
    }

    override fun getState(): State {
        val s = engine.state.value
        val playbackState = when {
            s.hasError -> Player.STATE_IDLE
            s.hasEnded -> Player.STATE_ENDED
            // No permanent BUFFERING for a live / durationless stream: once it is actually rolling it reads
            // READY even with no known duration. Only the engine's real buffering flag buffers it now. The
            // old `durationMs <= 0L` clause pinned every durationless stream (a live feed, a debrid MKV that
            // never reports a duration) to a permanent spinner on the system card. Mirrors the intent of
            // Apple `NowPlayingPolicy.publishableDuration`.
            s.isBuffering -> Player.STATE_BUFFERING
            else -> Player.STATE_READY
        }
        // Gate the scrub / skip commands on a real, non-live duration so the system card never draws a
        // progress bar the engine will ignore. Mirrors Apple `NowPlayingPolicy.allowsScrubbing`.
        val canScrub = NowPlayingPolicy.allowsScrubbing(s.durationMs, isLive)
        return State.Builder()
            .setAvailableCommands(when {
                !canScrub -> PLAYBACK_ONLY_COMMANDS
                nextToken != null -> SEEKABLE_WITH_NEXT_COMMANDS
                else -> SEEKABLE_COMMANDS
            })
            .setPlaybackState(playbackState)
            .setPlayWhenReady(!s.isPaused, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
            .setPlaylist(listOf(itemDataFor(s.durationMs)))
            .setCurrentMediaItemIndex(0)
            .setContentPositionMs(positionSupplier)
            .setPlaybackParameters(PlaybackParameters(speed))
            .setSeekBackIncrementMs(SESSION_SEEK_INCREMENT_MS)
            .setSeekForwardIncrementMs(SESSION_SEEK_INCREMENT_MS)
            .build()
    }

    override fun handleSetPlayWhenReady(playWhenReady: Boolean): ListenableFuture<*> {
        setUserPlaying(playWhenReady)
        return Futures.immediateVoidFuture()
    }

    override fun handleSeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int): ListenableFuture<*> {
        if (seekCommand == Player.COMMAND_SEEK_TO_NEXT) {
            if (isSystemNextSeek(mediaItemIndex, positionMs, seekCommand)) next.dispatch(readNext(), playNext)
            return Futures.immediateVoidFuture()
        }
        onUserSeek()
        // A system skip arrives with a position calculated from the displayed clock. During
        // startup that can still be zero, so preserve the command's direction and increment.
        val before = engine.state.value
        val delta = when {
            positionMs == C.TIME_UNSET || !before.seekPending && episodeResume?.protecting != true -> null
            seekCommand == Player.COMMAND_SEEK_BACK -> -SESSION_SEEK_INCREMENT_MS
            seekCommand == Player.COMMAND_SEEK_FORWARD -> SESSION_SEEK_INCREMENT_MS
            else -> null
        }
        val deferred = delta?.let { episodeResume?.deferredSeekBy(before, it) }
        val target = deferred ?: positionMs.coerceAtLeast(0L)
        fun seek() {
            if (delta != null && deferred == null) engine.seekBy(delta) else engine.seekTo(target)
        }
        if (positionMs != C.TIME_UNSET && positionMs >= 0L &&
            (seekCommand == Player.COMMAND_SEEK_BACK || seekCommand == Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)) {
            rewindInput.manual { seek() }
        } else seek()
        val after = engine.state.value
        onSeekIssued(before, after)
        episodeResume?.viewerSeek(before, after, target)
        return Futures.immediateVoidFuture()
    }

    override fun handleRelease(): ListenableFuture<*> {
        next.retire()
        return Futures.immediateVoidFuture()
    }

    /** Used by the focused window and older notification cards, through the same Media3 command. */
    fun seekToPublishedNext(expected: Any? = nextToken): Boolean {
        if (expected == null || expected !== nextToken || !isCommandAvailable(Player.COMMAND_SEEK_TO_NEXT)) return false
        seekToNext()
        return nextToken !== expected
    }

    /// Republish the current engine snapshot to session controllers. Called on the session looper
    /// (main) for every engine state emission; SimpleBasePlayer diffs, so a no-change emission
    /// (the common once-a-second position tick, served via [positionSupplier]) fires no events.
    fun publishFromEngine(refreshNext: Boolean = true) {
        if (refreshNext) next.publish(readNext())
        invalidateState()
    }

    /// The chrome applied a new playback speed on the engine; mirror it to controllers.
    fun setSpeedHint(newSpeed: Float) {
        if (speed == newSpeed) return
        speed = newSpeed
        invalidateState()
    }

    /// Rebuild the single-item playlist only when the reported duration changes (demux lands, or a
    /// junk file swap): MediaItemData carries the duration, and a cached instance keeps State diffs
    /// clean otherwise.
    private fun itemDataFor(durationMs: Long): MediaItemData {
        if (durationMs == lastDurationMs) return cachedItemData
        lastDurationMs = durationMs
        // A live / durationless stream publishes NO duration (a bogus scrubbable bar otherwise), matching
        // Apple `NowPlayingPolicy.publishableDuration`.
        val publishable = NowPlayingPolicy.publishableDurationMs(durationMs, isLive)
        cachedItemData = mediaItemData
            .buildUpon()
            .setDurationUs(if (publishable != null) publishable * 1000L else C.TIME_UNSET)
            .build()
        return cachedItemData
    }

    private companion object {
        /// Stable uid for the session's single media item (SimpleBasePlayer keys items by uid).
        private const val SESSION_ITEM_UID = "vortx-player-item"

        /// 10s, matching the chrome's Replay10/Forward10 buttons and the double-tap gesture step.
        private const val SESSION_SEEK_INCREMENT_MS = 10_000L

        /// What controllers may drive with a real, seekable VOD duration: transport + seek + metadata
        /// reads for the current item only. Queue access and stop stay outside the media controller.
        private val SEEKABLE_COMMANDS = Player.Commands.Builder()
            .addAll(
                Player.COMMAND_PLAY_PAUSE,
                Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM,
                Player.COMMAND_SEEK_BACK,
                Player.COMMAND_SEEK_FORWARD,
                Player.COMMAND_SEEK_TO_DEFAULT_POSITION,
                Player.COMMAND_GET_CURRENT_MEDIA_ITEM,
                Player.COMMAND_GET_METADATA,
                Player.COMMAND_RELEASE,
            )
            .build()

        private val SEEKABLE_WITH_NEXT_COMMANDS = SEEKABLE_COMMANDS.buildUpon()
            .add(Player.COMMAND_SEEK_TO_NEXT)
            .build()

        /// A LIVE / durationless stream: play/pause + metadata only. Withholding the seek commands is what
        /// stops the system card drawing a scrub bar the engine cannot honour (Apple keeps
        /// changePlaybackPosition / skip disabled for exactly these streams).
        private val PLAYBACK_ONLY_COMMANDS = Player.Commands.Builder()
            .addAll(
                Player.COMMAND_PLAY_PAUSE,
                Player.COMMAND_GET_CURRENT_MEDIA_ITEM,
                Player.COMMAND_GET_METADATA,
                Player.COMMAND_RELEASE,
            )
            .build()
    }
}

/// Own the MediaSession for the composed player: created when the engine lands, released when the
/// player (or that engine instance, on a mid-session ExoPlayer fallback) leaves. All construction
/// happens INSIDE the DisposableEffect, never in composition, so on an engine swap the old
/// session's release is ordered strictly before the new session's create (two live sessions in one
/// process must not overlap; the unique id is belt-and-suspenders for the same rule).
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
@Composable
internal fun PlayerMediaSessionEffect(
    engine: PlayerEngine,
    source: PlayerPlaybackSessionKey,
    playable: Playable,
    speed: Float,
    setUserPlaying: (Boolean) -> Unit,
    onUserSeek: () -> Unit,
    onSeekIssued: (PlayerState, PlayerState) -> Unit,
    episodeResume: ManualEpisodeResume?,
    rewindInput: RewindInput,
    readNext: () -> SystemNextOffer<Episode>?,
    playNext: (Episode) -> Unit,
    observeNext: List<StateFlow<*>>,
): (() -> Boolean)? {
    if (playable.privateSession != null) return null
    val context = LocalContext.current
    val currentSpeed by rememberUpdatedState(speed)
    // Refresh callbacks within one load. An older session can never see a successor's callbacks.
    val currentReadNext by key(engine, source) { rememberUpdatedState(readNext) }
    val currentPlayNext by key(engine, source) { rememberUpdatedState(playNext) }
    val currentObservers by rememberUpdatedState(observeNext)
    val windowPlayer = remember(engine, source) { AtomicReference<EngineSessionPlayer?>(null) }
    DisposableEffect(engine, source, rewindInput) {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        val player = EngineSessionPlayer(engine, playable, setUserPlaying, onUserSeek, onSeekIssued,
            Looper.getMainLooper(), rewindInput,
            readNext = { currentReadNext() }, playNext = { currentPlayNext(it) }, episodeResume = episodeResume)
        player.publishFromEngine()
        // Fail-soft: a session build failure (an OEM MediaSessionManager quirk) must never take
        // playback down with it; the player simply runs session-less, as it did before this file.
        val session = runCatching {
            MediaSession.Builder(context, player)
                .setCallback(NextMediaKeyCallback)
                .setId("vortx-player-${SESSION_SEQUENCE.incrementAndGet()}")
                .apply { sessionActivityIntent(context)?.let { setSessionActivity(it) } }
                .build()
        }.getOrNull()
        if (session != null) windowPlayer.set(player)
        val nowPlaying = NowPlayingItem.from(playable)
        val legacyNext = session?.let { legacyNextButton(context, player) }
        var lastPaused: Boolean? = null
        var lastNext: Any? = null
        fun refreshNotification(force: Boolean = false) {
            if (session == null) return
            val paused = engine.state.value.isPaused
            val nextToken = player.nextToken
            if (!force && paused == lastPaused && nextToken === lastNext) return
            lastPaused = paused
            lastNext = nextToken
            val legacyAction = runCatching { legacyNext?.update(nextToken) }.getOrNull()
            postPlaybackNotification(context, session, nowPlaying, paused, legacyAction)
        }
        fun refresh() {
            player.publishFromEngine()
            refreshNotification()
        }
        scope.launch {
            var previous: NextEngineState? = null
            engine.state.collect { state ->
                val now = NextEngineState(state.seekLoad, state.seekRevision, state.durationMs, state.isPaused,
                    state.hasPlaybackReceipt(), state.startupEvidence)
                // Position updates do not need to re-read the selected episode.
                player.publishFromEngine(refreshNext = previous != now)
                previous = now
                refreshNotification()
            }
        }
        scope.launch { snapshotFlow { currentReadNext() }.collect { refresh() } }
        scope.launch {
            snapshotFlow { currentObservers }.collectLatest { observers ->
                combine(observers) { Unit }.collect { refresh() }
            }
        }
        scope.launch { snapshotFlow { currentSpeed }.collect { player.setSpeedHint(it) } }
        // Decode the poster OFF the main thread and attach it once (Apple `beginArtwork`): a missing / slow
        // poster never delays the card. This runs once per mounted source.
        scope.launch {
            val bytes = loadNowPlayingArtwork(context, playable.posterUrl) ?: return@launch
            player.setArtwork(bytes)
            refreshNotification(force = true)
        }
        onDispose {
            windowPlayer.set(null)
            scope.cancel()
            runCatching { legacyNext?.close() }
            cancelPlaybackNotification(context)
            runCatching { session?.release() }
            runCatching { player.release() }
        }
    }
    return { windowPlayer.get()?.seekToPublishedNext() == true }
}

private data class NextEngineState(
    val load: Long,
    val seekRevision: Long,
    val durationMs: Long,
    val paused: Boolean,
    val ready: Boolean,
    val evidence: PlaybackStartupEvidence,
)

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
private object NextMediaKeyCallback : MediaSession.Callback {
    override fun onMediaButtonEvent(session: MediaSession, controllerInfo: MediaSession.ControllerInfo, intent: Intent): Boolean {
        val key = IntentCompat.getParcelableExtra(intent, Intent.EXTRA_KEY_EVENT, KeyEvent::class.java) ?: return false
        // Let Media3 validate and dispatch one real press. A held key cannot advance a second load.
        return key.keyCode == KeyEvent.KEYCODE_MEDIA_NEXT && (key.action != KeyEvent.ACTION_DOWN || key.repeatCount > 0)
    }
}

/** Older media cards render notification actions. The intent identifies only its current offer. */
private class LegacyNextNotification(
    private val context: Context,
    private val player: EngineSessionPlayer,
) : BroadcastReceiver() {
    // A notification from before a process restart cannot address the new player's receiver.
    private val action = "${context.packageName}.playback.${UUID.randomUUID()}.NEXT"
    private var serial = 0
    private var token: Any? = null
    private var pending: PendingIntent? = null

    init {
        ContextCompat.registerReceiver(context, this, IntentFilter(action), ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == action && intent.getIntExtra("offer", 0) == serial) player.seekToPublishedNext(token)
    }

    fun update(next: Any?): PendingIntent? {
        if (next === token) return pending
        pending?.cancel()
        token = next
        serial++
        pending = next?.let {
            PendingIntent.getBroadcast(context, serial, Intent(action).setPackage(context.packageName)
                .putExtra("offer", serial), PendingIntent.FLAG_IMMUTABLE)
        }
        return pending
    }

    fun close() {
        update(null)
        runCatching { context.unregisterReceiver(this) }
    }
}

private fun legacyNextButton(context: Context, player: EngineSessionPlayer): LegacyNextNotification? =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) null else
        runCatching { LegacyNextNotification(context.applicationContext, player) }.getOrNull()

/// Post (or refresh) the system media notification for [session] -- the lockscreen / quick-settings media
/// card. A media3 [androidx.media3.session.MediaStyleNotificationHelper.MediaStyle] binds the notification
/// to the session token. Android 13 and later draw transport from the session's commands and current
/// state. Older media cards can use the notification's explicit Next action.
///
/// The card belongs to the player composition and is cancelled on disposal.
///
/// Fail-soft at every step: no channel, POST_NOTIFICATIONS denied (API 33+), or an OEM quirk simply leaves
/// the card unshown; the session still drives headset / Bluetooth / assistant / Android Auto.
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
private fun postPlaybackNotification(
    context: Context,
    session: MediaSession,
    item: NowPlayingItem,
    isPaused: Boolean,
    legacyNext: PendingIntent?,
) {
    runCatching {
        if (!canPostNotifications(context)) return
        ensurePlaybackChannel(context)
        val style = androidx.media3.session.MediaStyleNotificationHelper.MediaStyle(session)
        val builder = androidx.core.app.NotificationCompat.Builder(context, PLAYBACK_CHANNEL_ID)
            .setSmallIcon(if (isPaused) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play)
            .setContentTitle(NowPlayingPolicy.primaryTitle(item))
            .setStyle(style)
            .setOngoing(!isPaused)
            .setSilent(true)
            .setVisibility(androidx.core.app.NotificationCompat.VISIBILITY_PUBLIC)
        if (legacyNext != null) {
            builder.addAction(android.R.drawable.ic_media_next, context.getText(R.string.pad_episode_next), legacyNext)
            style.setShowActionsInCompactView(0)
        }
        NowPlayingPolicy.secondaryLine(item)?.let { builder.setContentText(it) }
        sessionActivityIntent(context)?.let { builder.setContentIntent(it) }
        androidx.core.app.NotificationManagerCompat.from(context)
            .notify(PLAYBACK_NOTIFICATION_ID, builder.build())
    }
}

/// Remove the media card when the player closes (the card is what a viewer sees on the lockscreen; a stale
/// one after playback ends would be a bug). Best-effort, never throws.
private fun cancelPlaybackNotification(context: Context) {
    runCatching {
        androidx.core.app.NotificationManagerCompat.from(context).cancel(PLAYBACK_NOTIFICATION_ID)
    }
}

/// Create the low-importance, badge-free playback channel once (API 26+). No-op on older releases.
private fun ensurePlaybackChannel(context: Context) {
    if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.O) return
    val manager = context.getSystemService(android.app.NotificationManager::class.java) ?: return
    if (manager.getNotificationChannel(PLAYBACK_CHANNEL_ID) != null) return
    val channel = android.app.NotificationChannel(
        PLAYBACK_CHANNEL_ID,
        "Playback",
        android.app.NotificationManager.IMPORTANCE_LOW,
    ).apply {
        setShowBadge(false)
        lockscreenVisibility = android.app.Notification.VISIBILITY_PUBLIC
    }
    manager.createNotificationChannel(channel)
}

/// POST_NOTIFICATIONS is a runtime permission from API 33; below that it is granted at install. A denied
/// permission means the card simply is not shown (playback is never gated on it).
private fun canPostNotifications(context: Context): Boolean {
    if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.TIRAMISU) return true
    return androidx.core.content.ContextCompat.checkSelfPermission(
        context,
        android.Manifest.permission.POST_NOTIFICATIONS,
    ) == android.content.pm.PackageManager.PERMISSION_GRANTED
}

private const val PLAYBACK_CHANNEL_ID = "vortx_playback"
private const val PLAYBACK_NOTIFICATION_ID = 0x5701

/// Tapping the system media controls should land back on whichever shell hosts the player
/// (MainActivity on touch, TvActivity on TV), resolved from the live context chain rather than
/// hardcoding one activity class.
private fun sessionActivityIntent(context: Context): PendingIntent? {
    val activity = context.findActivity() ?: return null
    return PendingIntent.getActivity(
        context,
        0,
        Intent(context, activity.javaClass),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )
}

/// Process-unique session id counter: media3 throws on two live sessions with the same id, and the
/// engine-swap path can legitimately build a successor while the predecessor's release is in flight.
private val SESSION_SEQUENCE = AtomicInteger(0)

/// Decode the Now-Playing poster to JPEG bytes off the main thread, so the system media card / lockscreen
/// shows real art. Uses the app's shared Coil [coil3.ImageLoader] (its disk + memory caches, so a poster
/// already on screen is free) and forces a software bitmap so it can be re-encoded. Fail-soft at every
/// step: a null URL, a fetch failure, or a decode failure simply leaves the card art-less. Mirrors Apple's
/// `PosterImageLoader.load(url, maxPixel: 600)` feeding `MPMediaItemArtwork`.
private suspend fun loadNowPlayingArtwork(context: Context, url: String?): ByteArray? {
    val clean = url?.takeIf { it.isNotBlank() } ?: return null
    return withContext(Dispatchers.IO) {
        runCatching {
            val request = coil3.request.ImageRequest.Builder(context)
                .data(clean)
                .size(NOW_PLAYING_ART_MAX_PIXEL, NOW_PLAYING_ART_MAX_PIXEL)
                .allowHardware(false) // a hardware bitmap cannot be re-encoded below
                .build()
            val result = coil3.SingletonImageLoader.get(context).execute(request)
            val image = (result as? coil3.request.SuccessResult)?.image ?: return@runCatching null
            val bitmap = image.toBitmap()
            val out = java.io.ByteArrayOutputStream()
            val ok = bitmap.compress(android.graphics.Bitmap.CompressFormat.JPEG, 90, out)
            if (ok) out.toByteArray() else null
        }.getOrNull()
    }
}

/// Poster art is downscaled to at most this pixel edge (Apple passes `maxPixel: 600`): the system card
/// renders it small, so a full 4K poster would waste memory + XPC.
private const val NOW_PLAYING_ART_MAX_PIXEL = 600
