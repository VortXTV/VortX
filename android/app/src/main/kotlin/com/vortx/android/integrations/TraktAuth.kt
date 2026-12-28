package com.vortx.android.integrations

import com.vortx.android.diagnostics.DeviceServiceHealth
import com.vortx.android.diagnostics.HealthService
import com.vortx.android.diagnostics.healthCredential
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.engine.NativeLibraryMirrorOrigin
import android.content.Context
import android.util.Log
import com.vortx.android.BuildConfig
import com.vortx.android.security.PersistentCredentialAvailability
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicLong

/// Trakt.tv device-code flow and encrypted token storage on Android.
///
///   1. [requestDeviceCode] -> `POST /oauth/device/code` with `{ client_id }` returns the user code,
///      verification URL, and polling schedule. Show the user code + URL, then step 2.
///   2. [requestLogin] binds the code to the original account and loops `POST /oauth/device/token` with `{ code, client_id, client_secret }` at the
///      server `interval` for the whole `expires_in` window: 200 = authorized (tokens returned + stored),
///      400 = authorization_pending (keep polling), 429 = slow_down (back off +1s), 410 = expired (stop),
///      418 = denied (stop). Headers on every call: `trakt-api-version: 2`, `trakt-api-key: <client_id>`.
///   3. Tokens are stored in an [SecureTokenStore] (the Android analogue of the Apple Keychain), never in
///      plain prefs, never in a backup.
///   4. [validToken] returns a live access token, refreshing transparently when near expiry.
///
/// The `refresh_token` grant MUST send `redirect_uri = urn:ietf:wg:oauth:2.0:oob` (a PUBLIC constant),
/// byte-for-byte equal to the app's registered value, or Trakt 401s the refresh and silently drops the
/// session. The DEVICE token exchange, by contrast, sends NO redirect_uri (see the Apple doc comment).
///
/// Credentials come from [BuildConfig.TRAKT_CLIENT_ID] / [BuildConfig.TRAKT_CLIENT_SECRET], injected by
/// gradle from a gitignored property / CI secret (see app/build.gradle.kts). Both empty ships the feature
/// DORMANT: [isConfigured] stays false and nothing here makes a network call.
object TraktAuth {

    // MARK: - Configuration (empty credentials disable connection requests)

    private val clientId: String get() = BuildConfig.TRAKT_CLIENT_ID.trim()
    private val clientSecret: String get() = BuildConfig.TRAKT_CLIENT_SECRET.trim()

    /// API base. Trakt serves OAuth off the same host as the data API.
    const val API_BASE = "https://api.trakt.tv"

    /// The OAuth redirect URI registered for this app. Trakt REQUIRES it on the `refresh_token` grant and
    /// it must byte-for-byte equal the registered value. Public constant, not a secret. The device token
    /// exchange does NOT send it.
    private const val REGISTERED_REDIRECT_URI = "urn:ietf:wg:oauth:2.0:oob"

    /// True once a non-empty client id/secret pair is present. Everything no-ops until then.
    val isConfigured: Boolean get() = clientId.isNotEmpty() && clientSecret.isNotEmpty()

    // MARK: - Token storage keys (match the Apple keychain-account tails 1:1)

    private const val PREFS_FILE = "vortx_trakt_tokens"
    private const val ACCESS_KEY = "vortx.trakt.accessToken"
    private const val REFRESH_KEY = "vortx.trakt.refreshToken"
    private const val EXPIRY_KEY = "vortx.trakt.expiresAt"     // unix epoch seconds, as a string
    private const val CREATED_KEY = "vortx.trakt.createdAt"    // unix epoch seconds, as a string

    private const val TAG = "TraktAuth"

    @Volatile private var tokenStore: TokenPersistence? = null
    private var removeLegacyRatings: (() -> Unit)? = null
    private val tokenMutations = CredentialMutationCoordinator(NativeProviderCredentials.GROUPS[0])
    private val sessionEpoch = AtomicLong(0L)
    private val _sessionBoundary = MutableStateFlow(0L)

    /** Changes after a confirmed sign-in replacement or disconnect so mounted Home rails reconcile now. */
    internal val sessionBoundary: StateFlow<Long> get() = NativeProviderAccess.revision

    /// A single in-flight refresh serializer. Trakt rotates the refresh token on every refresh, so two
    /// concurrent refreshes would race and the loser 401s on an already-spent token, dropping the session.
    /// The mutex collapses concurrent callers into one rotation (the Apple `inFlightRefresh` single-flight).
    private val refreshMutex = Mutex()
    private val siblingRotationDelaysMs = longArrayOf(3_000, 6_000, 12_000)

    /// Idempotent init: build the encrypted token store from the app context. Safe to call from every
    /// entry point (the Integrations screen, the player scrobble hook); only the first call does work.
    fun init(context: Context) {
        if (tokenStore == null) {
            synchronized(this) {
                if (tokenStore == null) {
                    val app = context.applicationContext
                    removeLegacyRatings = {
                        app.getSharedPreferences("vortx_trakt_ratings", Context.MODE_PRIVATE)
                            .edit().remove("ratings").apply()
                    }
                    tokenStore = TokenPersistence(NativeProviderAccess.oauthStore("trakt"), ::nowSeconds)
                }
            }
        }
    }

    // MARK: - Public state

    internal val connectionState: CredentialConnectionState
        get() = tokenMutations.snapshot {
            tokenStore?.connectionState ?: CredentialConnectionState.DISCONNECTED
        }.value

    /// True when a token set is confirmed in persistent storage. Does not check expiry.
    val isSignedIn: Boolean get() = connectionState == CredentialConnectionState.CONNECTED

    /// Drop all stored Trakt tokens (the user disconnected). Does not revoke server-side.
    fun signOut() {
        tokenMutations.invalidate {
            tokenStore?.clear()
        }
        publishSessionBoundary()
    }

    /** Stable only for the currently connected credential generation. Contains no credential material. */
    internal val currentSessionEpoch: Long?
        get() = tokenMutations.snapshot {
            currentSessionEpoch() to (tokenStore?.connectionState == CredentialConnectionState.CONNECTED)
        }.value.let { (epoch, connected) -> epoch.takeIf { isConfigured && connected } }

    /** Projection already owns native Session/account/mount admission. It must not enter
     * tokenMutations in that order; use its exact Trakt vault guard for this read-only check. */
    internal fun profileProjectionEpoch(guard: NativeProviderAccess.Guard): Long? =
        withProfileProjectionEpoch(guard) { it }

    internal fun profileProjectionEpochIsCurrent(guard: NativeProviderAccess.Guard, expected: Long?): Boolean =
        withProfileProjectionEpoch(guard) { it == expected } == true

    private fun <T> withProfileProjectionEpoch(guard: NativeProviderAccess.Guard, read: (Long?) -> T): T? {
        if (guard.keys != NativeProviderCredentials.GROUPS[0]) return null
        return runCatching {
            NativeProviderAccess.guarded(guard) {
                val epoch = currentSessionEpoch()
                val connection = tokenStore?.connectionState ?: CredentialConnectionState.DISCONNECTED
                if (epoch <= 0 || connection == CredentialConnectionState.STORAGE_UNAVAILABLE) null
                else read(epoch.takeIf { isConfigured && connection == CredentialConnectionState.CONNECTED })
            }
        }.getOrNull()
    }

    internal fun watchlistEpoch(expected: SessionOwnerSnapshot.Account): Long? {
        if (!isConfigured) return null
        return tokenMutations.snapshotForOwner(expected) {
            currentSessionEpoch().takeIf { it > 0 && tokenStore?.connectionState == CredentialConnectionState.CONNECTED }
        }?.value
    }

    /** A previously displayed pause cannot be used after its admitted token expires. */
    internal fun resumePermission(expected: SessionOwnerSnapshot.Account, epoch: Long): Boolean =
        isConfigured && runCatching {
            tokenMutations.snapshotForOwner(expected) {
                currentSessionEpoch() == epoch && currentStoredToken()?.token?.isExpired == false
            }?.value == true
        }.getOrDefault(false)

    internal fun captureDurableWatchlistCredential(
        expected: SessionOwnerSnapshot.Account,
        persistedOwnerEpoch: Long,
        dataKey: ByteArray,
    ): DurableProviderMirrorCredential? = tokenMutations.snapshotRetryForOwner(
        expected, persistedOwnerEpoch, dataKey, ProviderRetryCredentialProof.Provider.TRAKT,
    ) { captured ->
        val now = nowSeconds()
        val expires = captured.expiresAtSeconds
        val created = captured.createdAtSeconds?.takeIf { it < expires } ?: now
        isConfigured && !traktTokenExpired(expires, expires - created, now)
    }

    internal sealed interface MirrorPreparation {
        data object Refused : MirrorPreparation
        data object RefreshFailed : MirrorPreparation
        data object RefreshSucceeded : MirrorPreparation
        data class Ready(val credential: ProviderMirrorCredential) : MirrorPreparation
    }

    internal suspend fun prepareWatchlistCredential(origin: NativeLibraryMirrorOrigin, epoch: Long): MirrorPreparation {
        val snapshot = tokenMutations.snapshotForOwner(origin.expectedAccount) {
            if (currentSessionEpoch() == epoch) currentStoredToken() else null
        } ?: return MirrorPreparation.Refused
        val stored = snapshot.value ?: return MirrorPreparation.Refused
        if (stored.token.isExpired) {
            val mirror = MirrorRefresh(origin, stored.lineage)
            val settled = try {
                refresh(snapshot.operation, mirror)
                true
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (_: Exception) { false }
            // A refresh is not a title request. Neither its success nor its failure
            // authorizes an old-epoch title retry or adoption of a successor token.
            val status = mirror.startedStatus ?: return MirrorPreparation.Refused
            return if (settled && status in 200..299) MirrorPreparation.RefreshSucceeded
            else MirrorPreparation.RefreshFailed
        }
        return MirrorPreparation.Ready(ProviderMirrorCredential(stored.token.accessToken, snapshot.operation) {
            currentSessionEpoch() == epoch && currentStoredToken()?.lineage == stored.lineage && !stored.token.isExpired
        })
    }

    internal fun playbackPost(
        account: SessionOwnerSnapshot.Account, checkInEpoch: Long? = null,
        onConflict: ((TraktCheckIn.Conflict) -> Unit)? = null,
    ): PlaybackPost? {
        if (!isConfigured) return null
        val persistence = tokenStore ?: return null
        val snapshot = tokenMutations.snapshotForOwner(account) {
            val epoch = currentSessionEpoch()
            if (epoch <= 0 || (checkInEpoch != null && epoch != checkInEpoch)) null
            else persistence.loadStored()?.let { epoch to it }
        } ?: return null
        val (epoch, original) = snapshot.value ?: return null
        return post@ { action, body, current ->
            val manual = action == TrackerCall.CHECK_IN || action == TrackerCall.DELETE
            if (action == TrackerCall.HISTORY || manual != (checkInEpoch != null) || !current()) return@post null
            if (original.token.isExpired) {
                // A rotation can help the next playback, but never authorises a pending title or delete.
                refreshAfterSerialization(snapshot.operation, persistence) { spent ->
                    if (!current() || spent.lineage != original.lineage) throw TraktAuthException.SessionChanged
                    performRefresh(snapshot.operation, spent, mirror = null, playback = current)
                }
                return@post null
            }
            val response = ProviderMirrorTransport.postPlayback(snapshot.operation, {
                current() && currentSessionEpoch() == epoch &&
                    !original.token.isExpired && currentStoredToken()?.lineage == original.lineage
            }, API_BASE + action.path, TraktSyncSupport.headers(original.token.accessToken),
                if (action == TrackerCall.DELETE) null else body,
                ready = if (manual) null else ({ !original.token.isExpired && current.approve() }),
            ) ?: return@post null
            if (response.status == 401) {
                currentCoroutineContext().ensureActive()
                reconcileRejectedAccess(response.status, snapshot.operation, epoch, original.lineage, current)
            }
            if (action == TrackerCall.CHECK_IN && response.status == 409) {
                onConflict?.invoke(TraktCheckIn.Conflict.from(response.body))
            }
            response.status
        }
    }

    /** A one-shot user action cannot inherit another account or even a refreshed credential.
     *  A successful rotation requires another explicit press under the new owner. */
    internal suspend fun personalAction(
        account: SessionOwnerSnapshot.Account,
        epoch: Long,
        request: TraktPersonal.Request,
        current: () -> Boolean,
    ): TraktPersonal.Result = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        if (!current() || !isConfigured) return@withContext TraktPersonal.Unavailable
        val snapshot = tokenMutations.snapshotForOwner(account) {
            if (currentSessionEpoch() == epoch) currentStoredToken() else null
        } ?: return@withContext TraktPersonal.Unavailable
        val stored = snapshot.value ?: return@withContext TraktPersonal.Unavailable
        if (!current()) return@withContext TraktPersonal.Unavailable
        if (stored.token.isExpired) {
            validToken(snapshot)
            return@withContext TraktPersonal.Unavailable
        }
        val credential = ProviderMirrorCredential(stored.token.accessToken, snapshot.operation) {
            currentSessionEpoch() == epoch && currentStoredToken()?.lineage == stored.lineage && !stored.token.isExpired
        }
        com.vortx.android.security.AccountFileProviderWriters.withEffectfulWriter<TraktPersonal.Result>(TraktPersonal.Unavailable) {
            val result = ProviderMirrorTransport.personalTrakt(request, credential, current)
            currentCoroutineContext().ensureActive()
            if (result === TraktPersonal.Rejected) {
                reconcileRejectedAccess(401, snapshot.operation, epoch, stored.lineage, current)
                // Drop this viewer's presentation even if secure storage could not confirm a clear.
                result
            } else if (current() && snapshot.operation.isCurrent() && credential.matches()) result
            else TraktPersonal.Unavailable
        }
    }

    // MARK: - Step 1: request a device code

    /// Begin the device flow. Returns the codes and polling schedule to drive the UI and step 2. Throws
    /// [TraktAuthException] on a provisioning error (401 = the shipped client_id is not a valid app key).
    suspend fun requestDeviceCode(): TraktDeviceCode {
        ensureConfigured()
        val body = JSONObject().put("client_id", clientId).toString()
        val response = IntegrationsHttp.request(
            method = "POST",
            urlString = "$API_BASE/oauth/device/code",
            headers = baseHeaders(),
            body = body,
            followRedirects = false,
        )
        Log.d(TAG, "device/code -> HTTP ${response.status}")
        if (response.status != 200) {
            if (response.status == 401) throw TraktAuthException.InvalidClient
            throw TraktAuthException.Server(response.status)
        }
        return parseDeviceCode(response.body)
    }

    internal fun parseDeviceCode(body: String): TraktDeviceCode {
        val json = runCatching { JSONObject(body) }.getOrNull() ?: throw TraktAuthException.Decoding
        fun text(key: String) = (json.opt(key) as? String)?.takeIf { it.isNotBlank() }
            ?: throw TraktAuthException.Decoding
        val url = if (json.has("verification_url")) text("verification_url") else "https://trakt.tv/activate"
        val page = runCatching { java.net.URI(url) }.getOrNull() ?: throw TraktAuthException.Decoding
        if (!page.scheme.equals("https", ignoreCase = true) ||
            page.host?.lowercase() !in setOf("trakt.tv", "www.trakt.tv") ||
            page.userInfo != null || page.port != -1 || page.query != null || page.fragment != null ||
            page.path.isNullOrBlank()
        ) throw TraktAuthException.Decoding
        val expiry = json.optInt("expires_in", 0)
        val interval = if (json.has("interval")) json.optInt("interval", 0) else 5
        if (interval <= 0 || interval >= expiry) throw TraktAuthException.Decoding
        return TraktDeviceCode(text("device_code"), text("user_code"), url, expiry, interval)
    }

    // MARK: - Step 2: poll for the token

    /// One poll of `POST /oauth/device/token`. [PollResult.Pending] / [PollResult.SlowDown] are the
    /// keep-polling signals; [PollResult.Authorized] returns + stores the token; terminal states throw.
    suspend fun poll(deviceCode: String): PollResult {
        val operation = tokenMutations.operation()
        return poll(deviceCode, operation)
    }

    private suspend fun poll(
        deviceCode: String,
        operation: CredentialMutationCoordinator.Operation,
    ): PollResult {
        if (!operation.isCurrent()) throw TraktAuthException.NotSignedIn
        ensureConfigured()
        val body = JSONObject()
            .put("code", deviceCode)
            .put("client_id", clientId)
            .put("client_secret", clientSecret)
            .toString()
        val publication = operation.publishAfter(
            awaitValue = {
                IntegrationsHttp.request(
                    method = "POST",
                    urlString = "$API_BASE/oauth/device/token",
                    headers = baseHeaders(),
                    body = body,
                    followRedirects = false,
                )
            },
            publish = { response ->
                when (response.status) {
                    200 -> {
                        val token = parseToken(response.body) ?: throw TraktAuthException.Decoding
                        store(token)
                        Log.d(TAG, "device/token -> 200 authorized")
                        PollResult.Authorized(token)
                    }
                    // Pending: the user has not finished authorizing yet. Keep polling. (Not logged: it
                    // repeats every `interval` seconds.)
                    400 -> PollResult.Pending
                    // Device code needs only the id, but this exchange also needs the secret.
                    401 -> {
                        Log.w(
                            TAG,
                            "device/token -> 401 invalid_client " +
                                "(verify TRAKT_CLIENT_SECRET matches the app)",
                        )
                        throw TraktAuthException.InvalidClient
                    }
                    // Slow down: polled faster than `interval`. Back off, then keep polling.
                    429 -> PollResult.SlowDown
                    404 -> throw TraktAuthException.InvalidDeviceCode
                    409 -> throw TraktAuthException.CodeAlreadyUsed
                    410 -> throw TraktAuthException.Expired
                    418 -> throw TraktAuthException.Denied
                    else -> throw TraktAuthException.Server(response.status)
                }
            },
        )
        return when (publication) {
            is CredentialMutationResult.Applied -> publication.value
            CredentialMutationResult.Stale -> throw TraktAuthException.NotSignedIn
        }
    }

    internal class DeviceLogin(val code: TraktDeviceCode, val awaitAuthorized: suspend () -> TraktToken)

    /** Capture the owner before the first request so a replacement account cannot inherit a code. */
    internal suspend fun requestLogin(): DeviceLogin {
        val operation = tokenMutations.operation()
        if (!operation.isCurrent()) throw TraktAuthException.SecureStorage
        val code = requestDeviceCode()
        if (!operation.isCurrent()) throw TraktAuthException.SessionChanged
        val deviceCode = code.deviceCode
        return DeviceLogin(code) {
            pollUntilAuthorized(code.interval, code.expiresIn,
                now = { android.os.SystemClock.elapsedRealtime() / 1000L },
                wait = { delay(it * 1000L) },
            ) { poll(deviceCode, operation) }
        }
    }

    /** Retry only transport and temporary service failures while the original code is live. */
    internal suspend fun pollUntilAuthorized(
        interval: Int,
        expiresIn: Int,
        now: () -> Long,
        wait: suspend (Long) -> Unit,
        request: suspend () -> PollResult,
    ): TraktToken {
        val deadline = now() + expiresIn
        val base = interval.coerceAtLeast(1).toLong()
        var seconds = base
        var lastFailure: TraktAuthException.Server? = null
        while (now() + seconds < deadline) {
            wait(seconds)
            currentCoroutineContext().ensureActive()
            if (now() >= deadline) break
            val result = try {
                request()
            } catch (failure: TraktAuthException.Server) {
                if (failure.status != 0 && failure.status !in 500..599) throw failure
                lastFailure = failure
                seconds = minOf(seconds + 1, base + 10)
                continue
            }
            lastFailure = null
            when (result) {
                is PollResult.Authorized -> return result.token
                PollResult.Pending -> seconds = base
                PollResult.SlowDown -> seconds = minOf(seconds + 1, base + 10)
            }
        }
        throw lastFailure ?: TraktAuthException.Expired
    }

    // MARK: - Token access + refresh

    /// A live access token, refreshing first if the stored one is near expiry. Throws
    /// [TraktAuthException.NotSignedIn] when no token is stored.
    suspend fun validToken(): String = validToken(tokenMutations.snapshot(::currentStoredToken))

    private suspend fun validToken(snapshot: CredentialOperationSnapshot<TokenPersistence.StoredToken?>): String {
        ensureConfigured()
        val storedToken = snapshot.value ?: throw TraktAuthException.NotSignedIn
        val token = storedToken.token
        if (token.isExpired) return refresh(snapshot.operation).accessToken
        if (!snapshot.operation.isCurrent()) throw TraktAuthException.NotSignedIn
        return token.accessToken
    }

    /// Exchange the refresh token for a fresh set via `POST /oauth/token`, SINGLE-FLIGHT via [refreshMutex]:
    /// a second concurrent caller re-checks the store under the lock and reuses the winner's fresh token
    /// instead of spending the already-rotated refresh token (which would 401 and drop the session).
    private class MirrorRefresh(
        val origin: NativeLibraryMirrorOrigin,
        val lineage: TokenPersistence.PersistedLineage,
    ) {
        var startedStatus: Int? = null
    }

    private suspend fun refresh(
        operation: CredentialMutationCoordinator.Operation,
        mirror: MirrorRefresh? = null,
    ): TraktToken = refreshAfterSerialization(operation, tokenStore ?: throw TraktAuthException.SecureStorage) { current ->
        if (mirror != null && current.lineage != mirror.lineage) throw TraktAuthException.NotSignedIn
        performRefresh(operation, current, mirror)
    }

    internal suspend fun refreshAfterSerialization(
        operation: CredentialMutationCoordinator.Operation,
        persistence: TokenPersistence,
        refreshCurrent: suspend (TokenPersistence.StoredToken) -> TraktToken,
    ): TraktToken = refreshMutex.withLock {
        // A refresh may have completed while we waited on the lock; reuse its result rather than spending
        // the now-rotated token again.
        val current = when (val result = operation.mutate(persistence::loadStored)) {
            is CredentialMutationResult.Applied ->
                result.value ?: throw TraktAuthException.NotSignedIn
            CredentialMutationResult.Stale -> {
                val peer = operation.readCurrentOwner(persistence::loadStored)
                // A synced replacement drops local issuance metadata. Its Trakt identity is
                // unknown, so an older request can only reuse a locally issued winner.
                val token = (peer as? CredentialMutationResult.Applied)?.value
                    ?.takeIf { it.lineage.createdAt != null }?.token
                if (token != null && !token.isExpired) return@withLock token
                throw TraktAuthException.NotSignedIn
            }
        }
        if (!current.token.isExpired) return@withLock current.token
        refreshCurrent(current)
    }

    private suspend fun performRefresh(
        operation: CredentialMutationCoordinator.Operation,
        spentToken: TokenPersistence.StoredToken,
        mirror: MirrorRefresh?,
        playback: (() -> Boolean)? = null,
    ): TraktToken {
        if (!operation.isCurrent()) throw TraktAuthException.NotSignedIn
        ensureConfigured()
        val body = JSONObject()
            .put("refresh_token", spentToken.token.refreshToken)
            .put("client_id", clientId)
            .put("client_secret", clientSecret)
            // REQUIRED on the refresh grant and must equal the registered value exactly (the device token
            // exchange sends none).
            .put("redirect_uri", REGISTERED_REDIRECT_URI)
            .put("grant_type", "refresh_token")
            .toString()
        val persistence = tokenStore ?: throw TraktAuthException.SecureStorage
        return performRefresh(
            operation = operation,
            spentToken = spentToken,
            persistence = persistence,
            clearCurrent = ::signOut,
            awaitSiblingRotation = if (mirror == null) ::delay else null,
            request = {
                if (playback != null) {
                    ProviderMirrorTransport.postPlayback(operation,
                        { playback() && currentStoredToken()?.lineage == spentToken.lineage },
                        "$API_BASE/oauth/token", baseHeaders(), body) ?: throw TraktAuthException.SessionChanged
                } else if (mirror == null) {
                    IntegrationsHttp.request(
                        method = "POST",
                        urlString = "$API_BASE/oauth/token",
                        headers = baseHeaders(),
                        body = body,
                        followRedirects = false,
                    )
                } else {
                    when (val sent = ProviderMirrorTransport.post(mirror.origin, operation,
                        { currentStoredToken()?.lineage == spentToken.lineage },
                        "$API_BASE/oauth/token", baseHeaders(), body)) {
                        ProviderMirrorResponse.Refused -> throw TraktAuthException.NotSignedIn
                        is ProviderMirrorResponse.Started -> {
                            mirror.startedStatus = sent.response.status
                            sent.response
                        }
                    }
                }
            },
        )
    }

    /**
     * Executes the refresh publication path with injectable transport and storage edges. Production and
     * tests share this exact response wiring so lineage preservation and rejected-refresh clearing stay
     * executable without a live provider account.
     */
    internal suspend fun performRefresh(
        operation: CredentialMutationCoordinator.Operation,
        spentToken: TokenPersistence.StoredToken,
        persistence: TokenPersistence,
        clearCurrent: () -> Unit,
        awaitSiblingRotation: (suspend (Long) -> Unit)? = null,
        request: suspend () -> IntegrationsHttp.Response,
    ): TraktToken {
        if (!operation.isCurrent()) throw TraktAuthException.NotSignedIn
        val publication = operation.publishAfter(
            awaitValue = request,
            publish = { response ->
                when (response.status) {
                    200 -> {
                        val token = parseToken(response.body) ?: throw TraktAuthException.Decoding
                        persistence.saveRefreshIfCurrent(spentToken.lineage, token)
                    }
                    401 -> null
                    else -> throw TraktAuthException.Server(response.status)
                }
            },
        )
        return when (publication) {
            is CredentialMutationResult.Applied -> publication.value
                ?: recoverRejectedRefresh(operation, spentToken.lineage, persistence, clearCurrent, awaitSiblingRotation)
            CredentialMutationResult.Stale -> throw TraktAuthException.SessionChanged
        }
    }

    private suspend fun recoverRejectedRefresh(
        operation: CredentialMutationCoordinator.Operation,
        spentLineage: TokenPersistence.PersistedLineage,
        persistence: TokenPersistence,
        clearCurrent: () -> Unit,
        awaitSiblingRotation: (suspend (Long) -> Unit)?,
    ): TraktToken {
        if (awaitSiblingRotation != null) {
            // The authenticated account receiver already checks for newer backups while active.
            // Give it time to confirm the winning device's tuple before ending this session.
            for (wait in siblingRotationDelaysMs) {
                currentCoroutineContext().ensureActive()
                val current = operation.mutate(persistence::loadStored)
                if ((current as? CredentialMutationResult.Applied)?.value?.lineage != spentLineage) {
                    // A replacement may be a different Trakt account. The pending request gets no
                    // successor bearer, and the new tuple remains available to fresh requests.
                    throw TraktAuthException.SessionChanged
                }
                awaitSiblingRotation(wait)
            }
        }
        currentCoroutineContext().ensureActive()
        return when (val outcome = operation.mutate {
            val stored = persistence.loadStored()
            if (awaitSiblingRotation != null && stored?.lineage != spentLineage) throw TraktAuthException.SessionChanged
            handleUnauthorizedRefresh(spentLineage, { stored }, clearCurrent)
        }) {
            is CredentialMutationResult.Applied -> outcome.value ?: throw TraktAuthException.Server(401)
            CredentialMutationResult.Stale -> throw TraktAuthException.SessionChanged
        }
    }

    /**
     * Apply one rejected refresh response to the current durable session. [clearCurrent] is the production
     * sign-out path, so clearing also invalidates every operation from the rejected session's generation.
     */
    internal fun handleUnauthorizedRefresh(
        spentLineage: TokenPersistence.PersistedLineage,
        loadStored: () -> TokenPersistence.StoredToken?,
        clearCurrent: () -> Unit,
    ): TraktToken? {
        val stored = loadStored()
        if (stored != null && stored.lineage != spentLineage) return stored.token
        clearCurrent()
        return null
    }

    /** A late rejection belongs only to the original owner, generation, session and full token tuple.
     * Keep the checks and disconnect inside the same credential and native owner locks. */
    internal fun reconcileRejectedAccess(
        status: Int,
        operation: CredentialMutationCoordinator.Operation,
        expectedEpoch: Long,
        rejected: TokenPersistence.PersistedLineage,
        current: () -> Boolean,
        persistence: TokenPersistence? = tokenStore,
        epoch: () -> Long = ::currentSessionEpoch,
        onExpired: () -> Unit = NativeProviderAccess::accountChanged,
        clearCurrent: () -> Unit = ::signOut,
    ): Boolean {
        if (status != 401 || expectedEpoch <= 0 || persistence == null) return false
        return try {
            val result = operation.mutate {
                if (!current() || epoch() != expectedEpoch || persistence.loadStored()?.lineage != rejected) {
                    return@mutate false
                }
                if (persistence.hasExpired(rejected)) {
                    // Drop old Home data. The next admitted read can refresh without a new sign-in.
                    onExpired()
                    return@mutate false
                }
                clearCurrent()
                true
            }
            (result as? CredentialMutationResult.Applied)?.value == true
        } catch (_: TraktAuthException.SecureStorage) {
            false
        }
    }

    // MARK: - Persistence

    /// The stored token set, reconstructed from the store, or null if not signed in. Rebuilds with the
    /// ORIGINAL issue time when present so the early-refresh leeway fires correctly (see [TraktToken]).
    private fun currentStoredToken(): TokenPersistence.StoredToken? = tokenStore?.loadStored()

    private fun store(token: TraktToken) {
        val store = tokenStore ?: throw TraktAuthException.SecureStorage
        store.save(token)
        publishSessionBoundary()
    }

    /**
     * One authenticated read fenced to the exact account generation captured before network I/O.
     * A disconnect or a second account completing auth while the request is in flight discards the body.
     */
    internal suspend fun sessionBoundGet(path: String, expectedEpoch: Long): IntegrationsHttp.Response? =
        sessionBoundRequest("GET", path, expectedEpoch)

    /** Authenticated request through the refreshing session owner, with account-generation fencing. */
    internal suspend fun sessionBoundRequest(
        method: String,
        path: String,
        expectedEpoch: Long,
        body: String? = null,
    ): IntegrationsHttp.Response? {
        if (!isConfigured || expectedEpoch <= 0) return null
        val snapshot = tokenMutations.snapshot {
            if (currentSessionEpoch() == expectedEpoch) currentStoredToken() else null
        }
        val original = snapshot.value ?: return null
        val token = try {
            validToken(snapshot)
        } catch (_: TraktAuthException) {
            return null
        }
        if (token != original.token.accessToken || !snapshot.operation.isCurrent() || !isSessionCurrent(expectedEpoch)) return null
        val response = IntegrationsHttp.request(
            method = method,
            urlString = "$API_BASE$path",
            headers = baseHeaders() + mapOf("Authorization" to "Bearer $token"),
            body = body,
            followRedirects = false,
        )
        currentCoroutineContext().ensureActive()
        if (response.status == 401) {
            reconcileRejectedAccess(response.status, snapshot.operation, expectedEpoch, original.lineage, { true })
            return null
        }
        return response.takeIf { snapshot.operation.isCurrent() && isSessionCurrent(expectedEpoch) }
    }

    private fun isSessionCurrent(expectedEpoch: Long): Boolean = tokenMutations.snapshot {
        currentSessionEpoch() == expectedEpoch &&
            tokenStore?.connectionState == CredentialConnectionState.CONNECTED
    }.value

    private fun publishSessionBoundary() {
        // No background ratings store remains. Retire just its unowned cache after a confirmed
        // local connection or disconnect, never on startup or an unrelated provider revision.
        runCatching { removeLegacyRatings?.invoke() }
        val next = sessionEpoch.incrementAndGet()
        _sessionBoundary.value = next
    }

    private fun currentSessionEpoch(): Long =
        NativeProviderAccess.read(NativeProviderCredentials.GROUPS[0])?.revision ?: -1

    internal class TokenPersistence(
        private val store: CredentialStoreAccess,
        private val nowSeconds: () -> Long = { System.currentTimeMillis() / 1000L },
    ) {
        val connectionState: CredentialConnectionState
            get() {
                val check = DeviceServiceHealth.history.begin(HealthService.TRAKT)
                val snapshot = store.confirmedSnapshot(ACCESS_KEY, REFRESH_KEY, EXPIRY_KEY, CREATED_KEY)
                if (snapshot.availability == PersistentCredentialAvailability.UNAVAILABLE) {
                    return CredentialConnectionState.STORAGE_UNAVAILABLE
                }
                check?.finish(healthCredential(!snapshot.values[ACCESS_KEY].isNullOrBlank(),
                    snapshot.values[EXPIRY_KEY]?.toLongOrNull(), nowSeconds()), timed = false)
                return if (parseStoredTuple(snapshot.values) != null) {
                    CredentialConnectionState.CONNECTED
                } else {
                    CredentialConnectionState.DISCONNECTED
                }
            }

        val isSignedIn: Boolean get() = connectionState == CredentialConnectionState.CONNECTED

        data class PersistedLineage(
            val accessToken: String,
            val refreshToken: String,
            val expiresAtSeconds: Long,
            val createdAt: Long?,
        )

        data class StoredToken(
            val token: TraktToken,
            val lineage: PersistedLineage,
        )

        private data class StoredTuple(
            val accessToken: String,
            val refreshToken: String,
            val expiresAtSeconds: Long,
            val createdAt: Long?,
        )

        fun load(): TraktToken? = loadStored()?.token

        /** A rejected request may have crossed hard expiry, independently of refresh leeway. */
        fun hasExpired(lineage: PersistedLineage): Boolean = lineage.expiresAtSeconds <= nowSeconds()

        fun loadStored(): StoredToken? {
            val snapshot = store.confirmedSnapshot(ACCESS_KEY, REFRESH_KEY, EXPIRY_KEY, CREATED_KEY)
            if (snapshot.availability == PersistentCredentialAvailability.UNAVAILABLE) {
                throw TraktAuthException.SecureStorage
            }
            val tuple = parseStoredTuple(snapshot.values) ?: return null
            // Preserve the original issue time so early refresh remains meaningful. A token from before
            // CREATED_KEY existed falls back to hard-expiry behavior, matching the migration path.
            val created = if (tuple.createdAt != null && tuple.createdAt < tuple.expiresAtSeconds) {
                tuple.createdAt
            } else {
                nowSeconds()
            }
            return StoredToken(
                token = TraktToken(
                    tuple.accessToken,
                    tuple.refreshToken,
                    expiresIn = tuple.expiresAtSeconds - created,
                    createdAt = created,
                ),
                lineage = PersistedLineage(
                    tuple.accessToken,
                    tuple.refreshToken,
                    tuple.expiresAtSeconds,
                    tuple.createdAt,
                ),
            )
        }

        fun save(token: TraktToken) {
            if (
                token.accessToken.isBlank() ||
                token.refreshToken.isBlank() ||
                token.expiresIn <= 0L ||
                token.expiresAtSeconds <= 0L
            ) {
                throw TraktAuthException.Decoding
            }
            val stored = store.set(
                mapOf(
                    ACCESS_KEY to token.accessToken,
                    REFRESH_KEY to token.refreshToken,
                    EXPIRY_KEY to token.expiresAtSeconds.toString(),
                    CREATED_KEY to token.createdAt.toString(),
                ),
            )
            if (!stored) throw TraktAuthException.SecureStorage
        }

        private fun parseStoredTuple(values: Map<String, String?>): StoredTuple? {
            val access = values[ACCESS_KEY]?.takeUnless(String::isBlank) ?: return null
            val refresh = values[REFRESH_KEY]?.takeUnless(String::isBlank) ?: return null
            val expiry = values[EXPIRY_KEY]?.toLongOrNull()?.takeIf { it > 0L } ?: return null
            return StoredTuple(
                accessToken = access,
                refreshToken = refresh,
                expiresAtSeconds = expiry,
                createdAt = values[CREATED_KEY]?.toLongOrNull(),
            )
        }

        /**
         * Publish one refresh response only if encrypted storage still holds the token lineage that request
         * spent. The caller holds [CredentialMutationCoordinator]'s mutation lock across this load and save.
         */
        fun saveRefreshIfCurrent(spentLineage: PersistedLineage, candidate: TraktToken): TraktToken {
            val current = loadStored() ?: throw TraktAuthException.NotSignedIn
            if (current.lineage != spentLineage) return current.token
            save(candidate)
            return candidate
        }

        fun clear() {
            val cleared = store.clear(ACCESS_KEY, REFRESH_KEY, EXPIRY_KEY, CREATED_KEY)
            if (!cleared) throw TraktAuthException.SecureStorage
        }
    }

    // MARK: - HTTP plumbing

    /// The API-key headers required on EVERY Trakt call, even the unauthenticated OAuth ones.
    private fun baseHeaders(): Map<String, String> = mapOf(
        "Content-Type" to "application/json",
        "trakt-api-version" to "2",
        "trakt-api-key" to clientId,
    )

    private fun ensureConfigured() {
        if (!isConfigured) throw TraktAuthException.NotConfigured
    }

    internal fun parseToken(body: String): TraktToken? {
        val json = runCatching { JSONObject(body) }.getOrNull() ?: return null
        val access = json.optString("access_token")
        val refresh = json.optString("refresh_token")
        if (access.isBlank() || refresh.isBlank()) return null
        val expiresIn = json.optLong("expires_in", 0L).takeIf { it > 0 } ?: (90L * 24 * 3600)
        val createdAt = json.optLong("created_at", nowSeconds())
        return TraktToken(access, refresh, expiresIn = expiresIn, createdAt = createdAt)
    }

    private fun nowSeconds(): Long = System.currentTimeMillis() / 1000L

    // MARK: - Poll result

    sealed interface PollResult {
        data class Authorized(val token: TraktToken) : PollResult
        data object Pending : PollResult
        data object SlowDown : PollResult
    }
}

/// The codes + polling schedule from `POST /oauth/device/code`.
data class TraktDeviceCode(
    val deviceCode: String,
    val userCode: String,
    val verificationUrl: String,
    val expiresIn: Int,
    val interval: Int,
)

/// A Trakt token set. [isExpired] applies the same early-refresh leeway as the Apple `TraktToken`: refresh
/// when within `min(30 min, lifetime/2)` of hard expiry, so a data call never carries a token that expires
/// in flight.
data class TraktToken(
    val accessToken: String,
    val refreshToken: String,
    val expiresIn: Long,
    val createdAt: Long,
) {
    val expiresAtSeconds: Long get() = createdAt + expiresIn

    val isExpired: Boolean
        get() = traktTokenExpired(expiresAtSeconds, expiresIn, System.currentTimeMillis() / 1000L)
}

internal fun traktTokenExpired(expiresAt: Long, lifetime: Long, now: Long): Boolean {
    val leeway = minOf(1800L, lifetime / 2) // 30 minutes, matching the Apple defaultLeeway.
    return expiresAt - now <= leeway
}

/// Typed errors for the Trakt auth flow, mapping to the documented device/token status codes plus
/// transport/decode faults. Mirrors the Apple `TraktAuthError`.
sealed class TraktAuthException(message: String) : Exception(message) {
    data object NotConfigured : TraktAuthException("Trakt is not configured in this build.")
    data object NotSignedIn : TraktAuthException("You are not connected to Trakt.")
    data object SessionChanged : TraktAuthException("Your Trakt connection changed. Please try again.")
    data object InvalidDeviceCode : TraktAuthException("This Trakt sign-in code is not valid.")
    data object CodeAlreadyUsed : TraktAuthException("This Trakt sign-in code was already used.")
    data object Expired : TraktAuthException("The Trakt sign-in code expired. Please try again.")
    data object Denied : TraktAuthException("Trakt access was denied.")
    data object InvalidClient : TraktAuthException("Trakt did not accept this app's credentials.")
    data object Decoding : TraktAuthException("Could not read the response from Trakt.")
    data object SecureStorage : TraktAuthException(
        "Secure storage is unavailable. Your Trakt connection was not changed. Please try again.",
    )
    data class Server(val status: Int) : TraktAuthException(
        when (status) {
            0 -> "Could not reach Trakt. Check your connection and try again."
            403 -> "Trakt refused this connection (HTTP 403). Check for a VortX update or contact support."
            429 -> "Trakt is receiving too many requests. Please wait and try again."
            else -> "Trakt returned an error (HTTP $status)."
        },
    )
}
