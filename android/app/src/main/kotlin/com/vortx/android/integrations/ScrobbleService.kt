package com.vortx.android.integrations

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.engine.SourcePolicy
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sync.VortXSyncManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicReference

/** Account-scoped tracker permissions. Each admitted play captures its own provider operations.
 * The process scope can finish the final stop after the player has left composition. */
object ScrobbleService {
    private const val TAG = "ScrobbleService"
    private val lifecycle = TraktPlaybackQueue()

    // Per-provider scrobble toggles (plain prefs; these are preferences, not secrets). Default ON, matching
    // the Apple @AppStorage defaults for the scrobble switches.
    private const val TOGGLE_PREFS_FILE = "vortx_external_sync"
    const val KEY_TRAKT_SCROBBLE = "vortx.trakt.scrobble"
    const val KEY_SIMKL_SCROBBLE = "vortx.simkl.scrobble"

    // Granular per-provider sync toggles (SET-4), on Apple's EXACT keys and defaults
    // (ExternalScrobbleProvider.swift:100-143, ExternalSyncToggle.isOn). Persisted here so the choices ride
    // the same cross-device carriage the Apple apps use. Check-in only offers a manual detail action.
    const val KEY_TRAKT_IMPORT_WATCHED = "vortx.trakt.importWatched"   // default OFF
    const val KEY_TRAKT_RATINGS = "vortx.trakt.ratings"               // default ON
    const val KEY_TRAKT_WATCHLIST = "vortx.trakt.watchlist"          // default ON
    const val KEY_TRAKT_CONTINUE_WATCHING = "vortx.trakt.continueWatching" // default OFF
    const val KEY_TRAKT_CHECKIN = "vortx.trakt.checkin"             // default OFF
    const val KEY_SIMKL_IMPORT_WATCHED = "vortx.simkl.importWatched"   // default OFF
    const val KEY_SIMKL_RATINGS = "vortx.simkl.ratings"              // default ON
    const val KEY_SIMKL_WATCHLIST = "vortx.simkl.watchlist"         // default ON

    private val permissions = listOf(KEY_TRAKT_SCROBBLE, KEY_SIMKL_SCROBBLE, KEY_TRAKT_CHECKIN)
        .associateWith { AtomicReference(Any()) }

    /// Internal scope: a SupervisorJob so one provider's failure never cancels the others, on IO. Owned by
    /// the object (process-lifetime), which is exactly why a stop launched from a torn-down composable
    /// still runs to completion.
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Volatile private var togglePrefs: SharedPreferences? = null
    @Volatile private var traktSessionWatcherStarted = false
    private val _toggleChanges = MutableStateFlow(0L)
    /** Mounted Home surfaces use this to react immediately to a settings change. */
    internal val toggleChanges: StateFlow<Long> = _toggleChanges.asStateFlow()

    /// Idempotent init: wire the toggle prefs and both auth token stores. Safe to call from every entry
    /// point (the player scrobble hook, the Integrations screen).
    fun init(context: Context) {
        val app = context.applicationContext
        watchlistPreferences(app)
        TraktAuth.init(app)
        SIMKLAuth.init(app)
        TraktRatingsSync.init(app)
        startTraktSessionWatcher()
    }

    /** The library mirror only needs its existing toggle store. */
    internal fun watchlistEnabled(context: Context, key: String): Boolean =
        watchlistPreferences(context.applicationContext).getBoolean(key, true)

    private fun watchlistPreferences(app: Context): SharedPreferences =
        togglePrefs ?: synchronized(this) {
            togglePrefs ?: app.getSharedPreferences(TOGGLE_PREFS_FILE, Context.MODE_PRIVATE).also { togglePrefs = it }
        }

    private fun startTraktSessionWatcher() {
        if (traktSessionWatcherStarted) return
        synchronized(this) {
            if (traktSessionWatcherStarted) return
            traktSessionWatcherStarted = true
            scope.launch {
                TraktAuth.sessionBoundary.collect {
                    if (TraktAuth.isSignedIn) refreshTraktAccountData()
                }
            }
        }
    }

    /**
     * Sign-in and manual-refresh hook. WHY audit row 11 and provider-rating read-back: pull both account
     * datasets off playback's path. The lead should also call this from the Integrations refresh action.
     */
    fun refreshTraktAccountData() {
        if (!TraktAuth.isSignedIn) return
        scope.launch {
            runCatching { TraktHistoryImport.run() }
                .onFailure { Log.d(TAG, "trakt history import skipped: ${it.message}") }
            runCatching { TraktRatingsSync.sync() }
                .onFailure { Log.d(TAG, "trakt ratings sync skipped: ${it.message}") }
        }
    }

    /** Future local user-rating mutation hook. Android currently has no writable user-rating store/UI. */
    fun traktRatingChanged(ref: MediaRef, rating: Int, ratedAt: String) {
        scope.launch {
            runCatching { TraktRatingsSync.ratingChanged(TraktRatingsSync.Rating(ref, rating, ratedAt)) }
                .onFailure { Log.d(TAG, "trakt rating push skipped: ${it.message}") }
        }
    }

    // MARK: - Toggles

    /// Whether a provider's live/finish scrobble is enabled (configured AND the toggle on). Default ON.
    fun isTraktScrobbleEnabled(): Boolean =
        TraktAuth.isConfigured && (togglePrefs?.getBoolean(KEY_TRAKT_SCROBBLE, true) ?: true)

    fun isSimklScrobbleEnabled(): Boolean =
        SIMKLAuth.isConfigured && (togglePrefs?.getBoolean(KEY_SIMKL_SCROBBLE, true) ?: true)

    fun setTraktScrobbleEnabled(enabled: Boolean) {
        setToggle(KEY_TRAKT_SCROBBLE, enabled)
    }

    fun setSimklScrobbleEnabled(enabled: Boolean) {
        setToggle(KEY_SIMKL_SCROBBLE, enabled)
    }

    /// A granular sync toggle's value, returning [default] when the user has never set it. [default] MUST
    /// match the key's Apple @AppStorage default so a never-touched switch and its runtime read agree.
    /// Mirrors Apple `ExternalSyncToggle.isOn`.
    fun isToggleOn(key: String, default: Boolean): Boolean =
        togglePrefs?.getBoolean(key, default) ?: default

    fun setToggle(key: String, enabled: Boolean) {
        if (!enabled) permissions[key]?.set(Any())
        togglePrefs?.edit()?.putBoolean(key, enabled)?.apply()
        _toggleChanges.value += 1
    }

    internal fun manualCheckInPermission(): (() -> Boolean)? {
        val lifetime = permissions.getValue(KEY_TRAKT_CHECKIN)
        val original = lifetime.get()
        if (!isToggleOn(KEY_TRAKT_CHECKIN, false)) return null
        return { lifetime.get() === original && isToggleOn(KEY_TRAKT_CHECKIN, false) }
    }

    /** Capture only the original adult account profile. The global account provider vault
     * must never supply an overlay, a child or a different profile's streaming account. */
    internal fun playback(
        app: VortXApplication, viewer: TrackViewer, ref: MediaRef, context: PlaybackContext?,
    ): PlaybackScrobbler? {
        if (!TraktAuth.isConfigured && !SIMKLAuth.isConfigured) return null
        if (context != null && (context.owner.profileId != viewer.profileId || !context.owner.usesEngineHistory)) return null
        val manager = app.syncManager ?: return null
        val store = ProfileStore.sharedOrNull() ?: return null
        val native = app.nativeStreamingAccounts()
        val account = store.pickerRoster.value?.account ?: return null
        fun current(): Boolean {
            val roster = store.pickerRoster.value ?: return false
            return PlaybackOwnerEpoch.isCurrent(viewer.epoch) && app.syncManager === manager &&
                manager.sessionUiState.value is VortXSyncManager.SessionUiState.SignedIn &&
                manager.sessionOwnerPresentation.value == account && roster.account == account &&
                roster.activeID == viewer.profileId && store.preparedPlaybackAccess === viewer.access &&
                native.isPickerMountCurrent(roster.mount, account) &&
                TraktPersonal.viewerProof(roster, store.profiles, store.active, store.needsPicker) != null
        }
        if (!current()) return null
        init(app)
        // Take permission before opening the provider. Turning it off, even briefly, retires old work.
        fun permission(key: String, default: Boolean): (() -> Boolean)? {
            val lifetime = permissions.getValue(key)
            val original = lifetime.get()
            if (!isToggleOn(key, default)) return null
            return { lifetime.get() === original && isToggleOn(key, default) && current() }
        }
        val live = permission(KEY_TRAKT_SCROBBLE, true)
        val history = permission(KEY_SIMKL_SCROBBLE, true)
        val trakt = if (live != null) runCatching { TraktAuth.playbackPost(account) }.getOrNull() else null
        val simkl = if (history != null) runCatching { SIMKLAuth.playbackPost(account) }.getOrNull() else null
        if (!current()) return null
        if (trakt == null && simkl == null) return null
        return PlaybackScrobbler(scope, ref,
            if (live != null && trakt != null) TrackerRoute(live, trakt) else null,
            if (history != null && simkl != null) TrackerRoute(history, simkl) else null,
            queue = lifecycle,
            trial = { input ->
                if (!RemoteConfig.isFeatureOn("trackerReceipts", true)) null
                else SourcePolicy.resolve(action = "scrobble", input = input)?.obj("result")
                    ?.takeIf { RemoteConfig.isFeatureOn("trackerReceipts", true) }
            },
            receipt = { action, status ->
                if (status == null || status !in 200..299) Log.d(TAG, "tracker $action unconfirmed ($status)")
                if (status != null && RemoteConfig.isFeatureOn("trackerReceipts", true)) {
                    DiagnosticsLog.probe("tracker") {
                        val service = if (action == TrackerCall.HISTORY) "simkl" else "trakt"
                        "service=$service action=$action http=$status"
                    }
                }
            },
        )
    }
}

/// Build the provider-agnostic [MediaRef] for a play, resolving the engine `libraryId`-style identity ONCE
/// (the Apple `ScrobbleCoordinator` does the same): the IMDb `tt…` id where the Stremio id carries one,
/// else a numeric TMDB id. Returns null when neither is present (a magnet / kitsu-only id), so the player
/// simply does not scrobble.
///
///   - [metaId] is the engine meta id: `tt1234567` (movie or show) or `tmdb:12345`.
///   - [episode] is the chosen series episode ([Episode.season] / [Episode.episode]); null for a movie.
fun buildMediaRef(
    type: MediaType,
    metaId: String,
    episode: Episode?,
    title: String?,
    year: Int?,
): MediaRef? {
    val imdb = parseImdbId(metaId)
    val tmdb = parseTmdbId(metaId)
    if (imdb == null && tmdb == null) return null
    val isSeries = type == MediaType.SERIES
    return MediaRef(
        isSeries = isSeries,
        imdb = imdb,
        tmdb = tmdb,
        season = episode?.season?.takeIf { isSeries && it > 0 },
        episode = episode?.episode?.takeIf { isSeries && it > 0 },
        title = title,
        year = year,
    )
}

/// The IMDb `tt…` id from a Stremio meta/video id (`tt1234567`, or `tt1234567:1:2` for an episode: the
/// portion before the first colon is the show id). Null when the id is not IMDb-shaped.
private fun parseImdbId(metaId: String): String? {
    val head = metaId.substringBefore(':')
    return head.takeIf { it.startsWith("tt") && it.length > 2 && it.drop(2).all(Char::isDigit) }
}

/// The numeric TMDB id from a `tmdb:12345` (or `tmdb:12345:1:2`) Stremio id. Null when not TMDB-shaped.
private fun parseTmdbId(metaId: String): Int? {
    if (!metaId.startsWith("tmdb:")) return null
    return metaId.removePrefix("tmdb:").substringBefore(':').toIntOrNull()
}
