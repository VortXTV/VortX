package com.vortx.android.engine

import android.content.Context
import android.util.Log
import com.vortx.android.BuildConfig
import com.vortx.android.config.RemoteConfig
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.usenet.NativeNzbInputs
import com.vortx.android.usenet.ProtectedNzbRuntime
import com.vortx.android.usenet.ProtectedLaunchChoice
import com.vortx.android.usenet.RepairOptIn
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.usenet.UsenetDiskAllowance
import com.vortx.android.usenet.UsenetProviderRead
import com.vortx.android.usenet.UsenetProviderStore
import com.vortx.android.sources.SourcePreferencesStore
import org.json.JSONObject
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/// The raw JNI surface to the OWN vortx-core IN-PROCESS STREAMING SERVER (the rqbit torrent
/// server inside `libvortx_ffi.so`, built from the engine branch's `vortx-core/crates/ffi` cdylib
/// with `--no-default-features --features jni,server`; see `android/app/src/main/jniLibs/README.md`
/// for the build step). The Android twin of the Apple embed lifecycle (`vortx_server_start` /
/// `port` / `base_url` / `stop` in `crates/ffi/src/server.rs`): iOS/tvOS cannot spawn the server
/// bin as a subprocess, and neither can Android, so both run it in-process and hand the player a
/// loopback URL. This is what makes a RAW torrent (no debrid key) actually play on Android.
///
/// The package + class are `com.vortx.android.engine.VortxServer` and the Rust exports in
/// `vortx-core/crates/ffi/src/jni_server.rs` are derived from that exact package + class
/// (`Java_com_vortx_android_engine_VortxServer_*`), so renaming either side breaks the dynamic
/// link. Do not rename without updating both sides together (the same rule as [VortxCore]).
///
/// Server HTTP contract (the same one the desktop node server speaks, so the URL shape is the
/// one the apps already know): base `http://127.0.0.1:PORT`, playback at
/// `GET /{infoHash}/{fileIdx}` (Range-capable; auto-creates the torrent on a bare GET),
/// `POST /{infoHash}/create`, `GET /{infoHash}/stats.json`, `GET /{infoHash}/remove`.
///
/// Threading: [nativeStart] and [nativeStop] block briefly (bind / graceful shutdown), so call
/// [startIfNeeded]/[stop] from a worker thread (the resolve path wraps them in Dispatchers.IO),
/// never the main thread. One call at a time per handle, serialized by the process worker.
object VortxServer {

    private const val TAG = "VortxServer"

    /// The kill-switch flag key, in the app's flat `vortx.*` settings namespace (the same
    /// `vortx_settings` file every other streaming preference lives in). DEFAULT ON: with the
    /// server absent a raw torrent could only ever throw, so serving it is a strict improvement;
    /// the flag exists so the lane can be killed remotely-by-settings without a build if the
    /// in-process server misbehaves.
    const val FLAG_KEY = "vortx.engine.torrentStreaming"

    /// The server data root, a subdir of the app CACHE dir: settings.json, the piece cache, and
    /// the port file live under here. Cache (not files) on purpose: the OS may reclaim it under
    /// storage pressure, and everything inside is re-creatable.
    private const val SERVER_HOME_DIR = "vortx-server"

    /// Sandbox self-bounds, the engine's own "Android-shaped config" (see the
    /// `jni_server.rs` round-trip test): a 128 MiB piece-cache cap + 35 peer connections keep
    /// disk and battery bounded on phones/TV sticks. Without an explicit cap the server's
    /// settings default is 2 GiB, sized for desktops.
    private const val CACHE_SIZE_BYTES = 134_217_728L
    private const val BT_MAX_CONNECTIONS = 35L

    /// Tri-state library load: null = not tried, true/false = loaded / unavailable. Lazy and
    /// failure-safe exactly like [VortxCore.isAvailable] (same .so, so a success there is a
    /// success here; System.loadLibrary is idempotent per process): an APK built without the
    /// Rust toolchain simply reports unavailable and torrents fall back to the clear error.
    @Volatile
    private var loadState: Boolean? = null

    /// Load `libvortx_ffi.so` once; true when the native surface is callable. Never throws.
    fun isAvailable(): Boolean {
        loadState?.let { return it }
        synchronized(this) {
            loadState?.let { return it }
            val ok = runCatching { System.loadLibrary("vortx_ffi") }
                .onFailure { Log.w(TAG, "libvortx_ffi.so unavailable; in-process streaming server disabled", it) }
                .isSuccess
            loadState = ok
            return ok
        }
    }

    /// The kill switch (see [FLAG_KEY]). Read per torrent resolve, a user-initiated action, so
    /// a Settings flip takes effect on the next play without any restart.
    fun streamingEnabled(context: Context): Boolean = context.applicationContext
        .getSharedPreferences(SourcePreferencesStore.PREFS_FILE, Context.MODE_PRIVATE)
        .getBoolean(FLAG_KEY, true)

    // ---- The JNI surface (call only after isAvailable() returned true) ----

    /// Start the streaming server in-process over `{"serverHome":"...","port":0,...}` (the same
    /// camelCase config document as the C `vortx_server_start`). BLOCKS until bound and serving.
    /// Returns the server handle, 0 on bad input / any start failure. Free exactly once with
    /// [nativeStop].
    external fun nativeStart(configJson: String): Long

    /// The ACTUAL bound port (the ephemeral port `port: 0` bound). 0 on the 0 handle.
    external fun nativePort(handle: Long): Int

    /// The advertised base URL, `http://127.0.0.1:PORT`. Null on the 0 handle.
    external fun nativeBaseUrl(handle: Long): String?

    /// Graceful stop + free; the handle is CONSUMED (zero your copy). Safe with 0. Blocks up to
    /// ~4 s if streams are open, milliseconds when idle.
    external fun nativeStop(handle: Long)

    /** Optional protected command ABI. Older builds do not export this symbol. */
    external fun nativeProtectedV1(control: ByteArray, body: ByteArray): String?

    /** Optional, protected, in-process repair of two bounded user-selected buffers. */
    external fun nativeRecoverV1(control: ByteArray, original: ByteArray, parity: ByteArray): ByteArray?

    /** Optional file repair on the same isolated runtime. Descriptors are borrowed until return. */
    external fun nativeDescriptorRecoveryAvailableV2(): Boolean
    external fun nativeRecoverDescriptorsV2(control: ByteArray, original: Int, parity: Int, output: Int): Boolean

    /** Optional on descriptor-capable engines. The list is borrowed for this call only. */
    external fun nativeRecoveryVolumeLimitV2(): Int
    external fun nativeRecoverVolumesV2(control: ByteArray, original: Int, parity: IntArray, output: Int): Boolean

    // ---- Process-scoped lifecycle manager ----

    // This probe never starts a server. The runtime must confirm the exact versions again.
    external fun nativeProtectedCapabilitiesV1(): Int
    internal val protectedFeatures: Int by lazy {
        runCatching { if (isAvailable()) nativeProtectedCapabilitiesV1() else 0 }.getOrDefault(0)
            .takeIf { it in 0..7 } ?: 0
    }

    private val manualTrial = BuildConfig.DEBUG && java.lang.Boolean.getBoolean("vortx.test.protectedUsenetControl")
    @Volatile private var limits: ProtectedLaunchChoice.Grant? = null
    @Volatile internal var nextLaunch: ProtectedLaunchChoice? = null
        private set
    internal val protectedTrial get() = manualTrial || limits != null
    @Volatile internal var protectedRuntime: ProtectedNzbRuntime? = null
        private set

    internal fun permitsLimits(viewer: String?, policy: NativeNzbInputs.RestrictedSaved) =
        viewer != null && (manualTrial || limits?.matches(viewer, policy) == true)

    // Select once at application start, before a playback request can attach to either listener.
    @Synchronized internal fun installProtectedTrial(context: Context) {
        if (nextLaunch != null || protectedRuntime != null) return
        val app = context.applicationContext
        if (!manualTrial) {
            val file = runCatching { File(app.noBackupFilesDir, "usenet-next-launch") }.getOrNull() ?: return
            val choice = ProtectedLaunchChoice(file, { bits ->
                RemoteConfig.isFeatureOn("protectedUsenetControl", true) && (protectedFeatures and bits) == bits
            })
            limits = choice.consume()
            nextLaunch = choice
        }
        if (!protectedTrial) return
        val keys by lazy { DebridKeys(app) }
        val providers by lazy { UsenetProviderStore(app, keys::readDownloadOwner, keys::mutateCurrentUsenetOwner) }
        protectedRuntime = ProtectedNzbRuntime(
            home = { File(app.cacheDir, SERVER_HOME_DIR).apply { check(isDirectory || mkdirs()) }.absolutePath },
            enabled = { RemoteConfig.isFeatureOn("protectedUsenetControl", true) },
            capture = { captureNzbAuthority(app, keys) { providers } },
            permitsLimits = { proof, policy ->
                val viewer = ServerDownloads.viewer()
                permitsLimits(viewer, policy) && RepairOptIn.viewerCurrent(proof.account, proof.epoch, viewer)
            })
    }

    /** Only read ownership and revisions. A separate confirmation must precede reading saved logins. */
    internal fun captureNzbAuthority(
        app: Context, keys: DebridKeys,
        providers: () -> UsenetProviderStore = {
            UsenetProviderStore(app, keys::readDownloadOwner, keys::mutateCurrentUsenetOwner)
        },
    ): ProtectedNzbRuntime.Authority? {
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        val account = keys.readDownloadOwner() ?: return null
        val revision = UsenetProviderStore.currentRevision(account)
        val setting = UsenetDiskAllowance.stored(app)
        return ProtectedNzbRuntime.Authority(epoch, account, revision,
            valid = { UsenetProviderStore.currentRevision(account) == revision && UsenetDiskAllowance.stored(app) == setting },
            saved = {
                val read = providers().snapshot(account) as? UsenetProviderRead.Available
                if (read?.owner == account && read.revision == revision)
                    NativeNzbInputs.lookupServers(read.servers.servers) else emptyList()
            },
            disk = { UsenetDiskAllowance.grant(app) },
            confirmed = { keys.isCurrent(account) })
    }

    /// Only the serial worker consumes a handle. Publication and invalidation never hold a JNI call.
    private val worker = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val legacy = Mutex()
    private var handle: Long = 0L

    @Volatile
    private var baseUrl: String? = null

    @Volatile private var lifecycleGeneration = 0L
    private val startup = VortxServerStartup()

    /** Cancel only this waiter, never the process-owned JNI startup or another caller's service. */
    internal suspend fun awaitStartIfNeeded(context: Context): String? {
        protectedRuntime?.let { return it.await()?.origin }
        if (protectedTrial) return null
        val generation = lifecycleGeneration
        val application = context.applicationContext
        return startup.await(generation, { lifecycleGeneration }) {
            legacy.withLock {
                drainLegacy()
                if (lifecycleGeneration != generation) null else startIfNeeded(application, generation)
            }
        }
    }

    /// One-shot warn guard so a persistently failing start logs once per process, not per play.
    @Volatile
    private var warnedStartFailed = false

    /// Start-on-demand, idempotent: returns the running server's base URL, starting it first if
    /// needed, or null when the native library is absent or the server cannot start (the caller
    /// then falls back to the pre-server behavior, a clear error). Blocks briefly on the FIRST
    /// call (bind); call from a worker thread. Process-scoped: once up, the server stays up for
    /// the app process lifetime (matching the Apple in-process server and the engine handles'
    /// "the OS reclaims it with the process" discipline); [stop] exists for an explicit teardown.
    private fun startIfNeeded(context: Context, generation: Long): String? {
        baseUrl?.let { return it }
        if (!isAvailable()) return null
        val home = File(context.applicationContext.cacheDir, SERVER_HOME_DIR)
        if (!home.isDirectory && !home.mkdirs()) {
            warnStartOnce("server home not creatable: ${home.absolutePath}")
            return null
        }
        val config = JSONObject()
            .put("serverHome", home.absolutePath)
            .put("port", 0) // ephemeral: never collide with anything else on the device
            .put("cacheSize", CACHE_SIZE_BYTES)
            .put("btMaxConnections", BT_MAX_CONNECTIONS)
        val started = nativeStart(config.toString())
        if (started == 0L) {
            warnStartOnce("in-process streaming server failed to start (nativeStart returned 0)")
            return null
        }
        val url = nativeBaseUrl(started)
        if (url.isNullOrBlank()) {
            // Defensive: a live handle always has a base URL; treat the impossible as a failed
            // start and free the handle rather than leaking a server we cannot address.
            nativeStop(started)
            warnStartOnce("in-process streaming server bound but returned no base URL")
            return null
        }
        handle = started
        synchronized(this) { if (generation == lifecycleGeneration) baseUrl = url }
        if (generation != lifecycleGeneration) {
            drainLegacy()
            return null
        }
        Log.i(TAG, "in-process streaming server up at $url (home=${home.absolutePath})")
        return url
    }

    /// The running server's base URL without starting it (null when not running). The cheap
    /// read for code that only wants to KNOW, never to boot the server.
    fun baseUrlOrNull(): String? = if (protectedTrial) protectedRuntime?.current()?.origin else baseUrl

    internal fun movieServer(origin: String): LocalMovieServer {
        val generation = lifecycleGeneration
        return LocalMovieServer(origin, legacy, retained = {
            !protectedTrial && protectedRuntime == null && generation == lifecycleGeneration && baseUrlOrNull() == origin
        })
    }

    internal fun transferObservation(
        origin: String, hash: String, file: Int, owner: com.vortx.android.player.PlaybackOwnerToken?, sourceIndex: Int?,
    ): LocalTorrentObservation? {
        if (protectedTrial || protectedRuntime != null) return null
        val generation = lifecycleGeneration
        return LocalTorrentObservation.bind(origin, hash, file, owner, legacy, sourceIndex) {
            !protectedTrial && protectedRuntime == null && generation == lifecycleGeneration && baseUrlOrNull() == origin
        }
    }

    /// Unpublish synchronously. A successor must drain the previous handle before it can start.
    fun stop() {
        com.vortx.android.usenet.RepairOptIn.local.revoke()
        protectedRuntime?.let { it.stop(); return }
        synchronized(this) {
            lifecycleGeneration++
            baseUrl = null
        }
        worker.launch { legacy.withLock { drainLegacy() } }
    }

    private fun drainLegacy() {
        if (baseUrl != null || handle == 0L) return
        val current = handle
        handle = 0L
        nativeStop(current)
    }

    private fun warnStartOnce(message: String) {
        if (warnedStartFailed) return
        warnedStartFailed = true
        Log.w(TAG, message)
    }
}

/** Shared non-cooperative startup, independently cancellable waiters, and bounded failure retry. */
internal class VortxServerStartup(
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val nanoTime: () -> Long = System::nanoTime,
) {
    private class Flight(val generation: Long, val result: Deferred<String?>) {
        var failed = false
        var retryAt = 0L
    }
    private val gate = Any()
    private var flight: Flight? = null

    suspend fun await(generation: Long, currentGeneration: () -> Long, start: suspend () -> String?): String? {
        currentCoroutineContext().ensureActive()
        if (currentGeneration() != generation) return null
        val selected = synchronized(gate) {
            val previous = flight
            when {
                previous != null && !previous.result.isCompleted -> previous
                previous != null && previous.generation == generation &&
                    (!previous.failed || nanoTime() < previous.retryAt) -> previous
                else -> {
                    lateinit var next: Flight
                    val result = scope.async(start = CoroutineStart.LAZY) {
                        val value = runCatching { if (currentGeneration() == generation) start() else null }.getOrNull()
                        synchronized(gate) {
                            next.failed = value == null
                            next.retryAt = nanoTime() + 1_000_000_000L
                        }
                        value
                    }
                    next = Flight(generation, result)
                    flight = next
                    result.start()
                    next
                }
            }
        }
        val result = selected.result.await()
        currentCoroutineContext().ensureActive()
        return if (selected.generation == generation && currentGeneration() == generation) result else null
    }
}
