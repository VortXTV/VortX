package com.vortx.android.downloads

import android.content.Context
import android.os.StatFs
import android.os.UserManager
import android.util.Log
import androidx.work.ExistingWorkPolicy
import androidx.work.WorkManager
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.RecoveryFiles
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.UUID
import java.util.concurrent.Executor

/**
 * The coordinator for offline downloads. Android port of Apple `app/SourcesShared/DownloadManager.swift`.
 *
 * ONE download = GET an http(s) URL to a local file. Apple splits this across TWO transports (a `.background`
 * URLSession for debrid/direct/HTTP, and a `.default` foreground session wrapped in a UIKit background-task
 * assertion for loopback torrent URLs, because the in-app streaming server must stay alive). Android needs only
 * ONE: a [DownloadWorker] running under WorkManager as a foreground service. That single transport covers both
 * Apple modes because:
 *
 *  * **Process-death survival** (Apple's reason for `.background`): WorkManager persists the work in its own
 *    database and re-runs the worker in a fresh process. That is strictly stronger than URLSession resume data,
 *    which Apple holds only in memory and loses on relaunch.
 *  * **Keeping the streaming server alive** (Apple's reason for the foreground session + `beginBackgroundTask`):
 *    a WorkManager worker runs IN the app process, and `setForeground` holds a foreground-service notification
 *    that keeps that process alive. So a torrent-to-disk transfer keeps the loopback server up for free.
 *    Only an explicitly confirmed peer download receives a one-shot, isolated server. An interrupted
 *    peer transfer requires a fresh selection. Torrent provenance by itself confers no authority.
 *
 * WHAT IS DELIBERATELY NOT PORTED (each fails honestly rather than silently doing nothing):
 *  * **HLS offline** (`.m3u8`). Apple downloads these on iOS ONLY, via `AVAssetDownloadTask` into a system-managed
 *    `.movpkg`, and fails honestly on tvOS/macOS where that API does not exist. Android has no `.movpkg` analogue;
 *    the equivalent would be a Media3 `DownloadService` writing an opaque cache, which is a different architecture
 *    from this subsystem's `<id>.<ext>` flat file + `index.json` record schema. So Android takes the SAME honest
 *    failure Apple's tvOS/macOS branch takes. See [isHLSPlaylistURL].
 *  * **Auto-delete watched downloads** is opt-in and only accepts a history-owned,
 *    [WatchedDownloadReclaimRequest] after that exact watched write committed and the local decoder released its
 *    file. It deliberately does not read `WatchedIndex`: that series-level Home badge becomes true after any
 *    episode and would over-delete the rest of a show.
 *  * **The batch coordinator** (`iOSBatchDownloadCoordinator.swift`, "download season 2"). It sits on top of THIS
 *    core plus the ranking settle loop and the contributor merges; it is its own unit.
 *
 * All state writes go through [DownloadStore] (the local index). Nothing here writes a `libraryItem` document or
 * syncs the list. Apple's manager is `@MainActor`-isolated; this one uses [lock] instead because [DownloadWorker]
 * calls back from a WorkManager thread. The lock covers bookkeeping, store writes, and each small partial-file
 * mutation needed to make generation ownership atomic. It is never held across network I/O.
 */
object DownloadManager {

    private const val TAG = "downloads"
    private const val OWNER_CHANGED_ERROR =
        "The VortX account that created this debrid download is no longer active."

    private const val PREFS = "vortx.downloads"
    const val MAX_CONCURRENT_KEY = "vortx.downloads.maxConcurrent"
    /**
     * Gates the Settings > Downloads row. The download subsystem (manager, worker, store, notifications,
     * screen) is fully built AND now has a live CREATE entry point: the detail-screen source-row long-press
     * "Download" action resolves the chosen source through the same [com.vortx.android.data.CatalogRepository.resolve]
     * the player uses and calls [download] (see [com.vortx.android.ui.viewmodel.DetailViewModel.download]). So
     * the row is shown. An indexed peer download requires its own confirmation and process-only transfer.
     */
    const val CREATE_PATH_WIRED = true
    private const val QUEUE_ORDER_KEY = "vortx.downloads.queueOrder"
    private const val AWAITING_UNLOCK_KEY = "vortx.downloads.awaitingUnlock"

    /**
     * Auto-delete watched downloads (SET-11, Apple `DownloadManager.autoDeleteWatchedDefaultsKey`). A SYNCED
     * policy, not a device-local knob, so it lives in the shared [SHARED_SETTINGS_FILE] alongside the other
     * cross-device settings rather than the device-local [PREFS] file (max-concurrent / queue order live
     * there). Default OFF, on Apple's EXACT key so the choice round-trips across devices.
     *
     * The manager exposes a strict reclaim API, but the history/player owners must wire its trigger: this package
     * cannot prove a watch write in a different persistence layer and must never infer it from elapsed time, EOF,
     * or the broad [com.vortx.android.library.WatchedIndex] series badge. See
     * [reclaimWatchedDownloadAfterDurableWatchAndDecoderRelease].
     */
    const val AUTO_DELETE_WATCHED_KEY = "vortx.downloads.autoDeleteWatched"
    private const val SHARED_SETTINGS_FILE = "vortx_settings"

    /** Apple's `concurrencyRange` / `defaultMaxConcurrent`, unchanged. */
    val CONCURRENCY_RANGE = 1..5
    private const val DEFAULT_MAX_CONCURRENT = 2

    /** Unique WorkManager work name for a record. Replaces Apple's whole `taskIdentifier` reconnection dance. */
    fun workName(id: String): String = "vortx-download-$id"

    private val lock = Any()

    @Volatile
    private var appContext: Context? = null

    /**
     * Most downloads we run at once. Beyond this, new downloads are created [DownloadState.QUEUED] and start
     * automatically as running ones finish / fail / are cancelled / are paused (start-next-on-finish).
     *
     * Kept small BY DEFAULT: each transfer is a multi-GB media file, and torrent transfers also pin the loopback
     * streaming server, so a low cap avoids thrashing bandwidth + disk + (for torrents) the server. USER-CONFIGURABLE
     * and persisted. RAISING the cap fills the freed slots immediately; LOWERING it NEVER stops an in-flight transfer
     * (that could corrupt a partial file), it only applies to future starts.
     */
    private val _maxConcurrentDownloads = MutableStateFlow(DEFAULT_MAX_CONCURRENT)
    val maxConcurrentDownloads: StateFlow<Int> = _maxConcurrentDownloads.asStateFlow()

    /**
     * Explicit drain order for queued downloads (queue-manager reorder). The queue otherwise drains oldest-first by
     * `addedAt`; this list lets the user move a pending item up or down. Persisted so a reorder survives relaunch.
     * May hold ids that are momentarily not queued (harmless: the ordering read filters to live queued rows) and is
     * pruned of removed ids on the next terminal transition.
     */
    private val _queueOrder = MutableStateFlow<List<String>>(emptyList())
    val queueOrder: StateFlow<List<String>> = _queueOrder.asStateFlow()

    /**
     * Record id to opaque generation for every live transfer. The token makes ownership ABA-safe across pause/resume:
     * a delayed callback from generation A cannot remove or complete the active generation B slot. After process death
     * this starts empty and is refilled by revived workers through [claimTransfer] or by [reconcileInFlight].
     */
    private val activeGenerations = mutableMapOf<String, String>()
    private val recoveryBytes = mutableMapOf<String, Long>()
    private val serverPermits = mutableMapOf<String, ServerDownloadPermit>()
    private val peerTransfers = mutableMapOf<String, PeerDownload>()
    private val peerPartials = PeerPartials()

    /**
     * A generation published to the local index but whose WorkManager enqueue operation has not completed yet.
     * Reconciliation must treat it as live: WorkManager can legitimately return no rows until its asynchronous
     * database transaction commits. The operation callback clears this marker on success and generation-safely
     * fails the record on error.
     */
    private val pendingEnqueueGenerations = mutableMapOf<String, String>()

    /** A ListenableFuture invokes this only after completion, so running its tiny bookkeeping callback inline is safe. */
    private val directExecutor = Executor { command -> command.run() }

    /** Legacy DOWNLOADING rows without a generation still reserve capacity until reconciliation parks them. */
    private val legacyStartupReservations = mutableSetOf<String>()

    /**
     * Records parked after a transfer could not write its file while the user was LOCKED. Restarting immediately
     * would just re-download and fail again while still locked, so these are held [DownloadState.PAUSED] and
     * auto-resumed on user unlock. See [parkForUnlock] / [retryDownloadsAwaitingUnlock].
     *
     * PERSISTED, unlike Apple's in-memory `awaitingUnlockRetry`. Apple can keep it in memory because
     * `protectedDataDidBecomeAvailable` is delivered to a live app, and it accepts that a cold relaunch leaves the
     * record merely `.paused` (resumable by hand). On Android the unlock signal arrives at a manifest
     * [DownloadUnlockReceiver] that can run in a FRESH process, so an in-memory set would be empty exactly when the
     * recovery needs it. Persisting is what makes the #132 auto-recovery actually fire here.
     */
    private val awaitingUnlock = mutableSetOf<String>()

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun sharedSettings(context: Context) =
        context.applicationContext.getSharedPreferences(SHARED_SETTINGS_FILE, Context.MODE_PRIVATE)

    /** The shared switch remains a veto. It cannot grant another adult or device local consent. */
    private fun consentingViewer(context: Context): DownloadViewer? {
        val viewer = DownloadViewer.current() ?: return null
        val shared = sharedSettings(context).all[AUTO_DELETE_WATCHED_KEY] == true
        val local = com.vortx.android.player.captionFile(context).all[viewer.consentKey] as? String
        return viewer.takeIf { it.consented(shared, local) }
    }

    fun isAutoDeleteWatchedEnabled(context: Context): Boolean = synchronized(lock) {
        consentingViewer(context) != null
    }

    internal fun setAutoDeleteWatchedEnabled(context: Context, enabled: Boolean, viewer: DownloadViewer) {
        DownloadAutoDeleteWatchedAdmission.setEnabled(lock, enabled) {
            if (DownloadViewer.current() != viewer) return@setEnabled
            val local = com.vortx.android.player.captionFile(context).edit()
            if (it) local.putString(viewer.consentKey, viewer.stamp) else local.remove(viewer.consentKey)
            local.apply()
            sharedSettings(context).edit().putBoolean(AUTO_DELETE_WATCHED_KEY, it).apply()
        }
    }

    @Volatile
    private var restored = false

    /**
     * Restore the queue-manager settings (fail-soft): a missing / out-of-range cap falls back to the default, missing
     * / garbage order data falls back to an empty order (plain `addedAt` draining).
     *
     * The prefs restore runs ONCE per process, not once per call. Several entry points init defensively (the
     * Application, [DownloadUnlockReceiver] in a fresh process, every [DownloadWorker] run), and re-reading prefs on
     * a LIVE process would overwrite in-memory state with a disk snapshot -- harmless only for as long as every
     * mutation happens to persist before the next init, which is not a property worth betting the parked-download set
     * on. Setting the context stays unconditional, since it is idempotent and always the same instance.
     */
    fun init(context: Context) {
        appContext = context.applicationContext
        if (restored) return
        synchronized(lock) {
            if (restored) return
            val p = prefs(context)
            _maxConcurrentDownloads.value = clampConcurrency(p.getInt(MAX_CONCURRENT_KEY, DEFAULT_MAX_CONCURRENT))
            _queueOrder.value = p.getString(QUEUE_ORDER_KEY, null)
                ?.split('\n')?.filter { it.isNotBlank() } ?: emptyList()
            awaitingUnlock.clear()
            awaitingUnlock.addAll(p.getStringSet(AWAITING_UNLOCK_KEY, emptySet()).orEmpty())
            PeerDownloadServer.sweepInterruptedHomes(context.applicationContext.cacheDir)
            // Only a live process holds the one-use consent. Never reserve or revive its old slot.
            // Only a row already stopped on disk may offer a prefix after a restart.
            DownloadStore.records.value.forEach(peerPartials::rememberStoppedAtLaunch)
            DownloadStore.records.value.filter { PeerDownload.requiresReselection(it) }.forEach { row ->
                DownloadStore.updateIf(row.id, predicate = { it == row }) { PeerDownload.interrupted(it) }
            }
            val persistedRecords = DownloadStore.records.value
            val startupReservedIds = DownloadQueuePolicy.startupReservedIds(persistedRecords)
            persistedRecords
                // A bound worker must prove its owner before reserving a slot after a process restart.
                .filter { it.id in startupReservedIds && !hasDebridOwner(it) }
                .forEach { record ->
                    val generation = record.transferGeneration
                    if (generation == null) {
                        legacyStartupReservations.add(record.id)
                    } else {
                        activeGenerations[record.id] = generation
                    }
                }
            restored = true
        }
    }

    // MARK: Public API

    /**
     * Begin downloading [stream] for the given title, fetching the already-resolved [resolvedUrl] (the SAME URL the
     * player would have used -- debrid/direct https, or the loopback torrent URL). Returns the record. No-ops to the
     * existing record if this exact video is already downloaded / downloading; a PAUSED record resumes instead of
     * being returned unchanged (which would read as a silent no-op), matching Apple.
     *
     * [requestHeaders] is an explicit parameter rather than being read off [stream], mirroring how the caller
     * already holds the RESOLVED [com.vortx.android.model.Playable] whose `headers` carry the stream's declared
     * `behaviorHints.proxyHeaders.request` (decoded by EngineState.parseStream into [StreamSource.requestHeaders]
     * and attached at resolve time by NativeCatalogRepository.resolve). DetailViewModel.download forwards
     * `playable.headers` here, so a header-gated CDN (Referer / User-Agent requirement) serves the download the
     * same way it serves playback.
     */
    fun download(
        stream: StreamSource,
        contentId: String,
        videoId: String,
        type: String,
        name: String,
        poster: String?,
        season: Int?,
        episode: Int?,
        resolvedUrl: String,
        sourceName: String?,
        qualityText: String?,
        isDolbyVision: Boolean = false,
        isAtmos: Boolean = false,
        requestHeaders: Map<String, String>? = null,
        debridOwnerIdentity: String? = null,
        debridOwnerGeneration: Long? = null,
        episodeReleaseAtMs: Long? = null,
        tripViewer: String? = null,
        tripRelease: String? = null,
    ): DownloadRecord = synchronized(lock) {
        if (resolvedUrl == PeerDownload.MARKER || ServerDownloads.requiresConsent(stream) ||
            ServerDownloads.reserved(resolvedUrl, requestHeaders)) {
            // Reject before checking for duplicates. A playback selection cannot resume an older transfer.
            return@synchronized DownloadRecord(contentId = contentId, videoId = videoId, type = type, name = name,
                remoteURL = ServerDownloads.MARKER, localFilename = "", state = DownloadState.FAILED,
                errorText = ServerDownloads.UNAVAILABLE)
        }
        DownloadStore.records.value.firstOrNull {
            !ServerDownloads.scoped(it) && it.videoId == videoId && it.state != DownloadState.FAILED &&
                !(it.remoteURL == PeerDownload.MARKER && it.state == DownloadState.PAUSED)
        }
            ?.let { existing ->
                // A video can have multiple files. A new selection must never resume an unrelated
                // representation, including the same URL with different request or owner credentials.
                if (existing.contentId != contentId || existing.type != type || existing.season != season ||
                    existing.episode != episode || existing.remoteURL != resolvedUrl ||
                    existing.isTorrent != stream.isTorrent || existing.headers.orEmpty() != requestHeaders.orEmpty() ||
                    existing.debridOwnerIdentity != debridOwnerIdentity ||
                    existing.debridOwnerGeneration != debridOwnerGeneration
                ) {
                    return@synchronized DownloadRecord(
                        contentId = contentId, videoId = videoId, type = type, name = name,
                        remoteURL = "", localFilename = "", state = DownloadState.FAILED,
                        errorText = "A download already exists for this video. Check Downloads to manage it.",
                    )
                }
                if (existing.state == DownloadState.COMPLETED) return@synchronized existing
                val owner = debridOwnerStatus(existing)
                when (owner) {
                    DownloadDebridOwnerPolicy.Status.CHANGED -> {
                        if (!failChangedOwnerLocked(existing)) return@synchronized existing
                        cancelWork(existing.id)
                        afterSlotFreed()
                    }
                    DownloadDebridOwnerPolicy.Status.CURRENT,
                    DownloadDebridOwnerPolicy.Status.UNAVAILABLE,
                    -> {
                        if (existing.state == DownloadState.PAUSED) {
                            // Save a stricter release date before queueing or deferring the exact transfer.
                            val dated = existing.retainingRelease(episodeReleaseAtMs)
                            val paused = if (dated === existing) existing else DownloadStore.updateIf(
                                id = existing.id, predicate = { it === existing }, requireDurable = true,
                            ) { dated }
                            if (paused == null) return@synchronized DownloadRecord(
                                contentId = contentId, videoId = videoId, type = type, name = name,
                                remoteURL = "", localFilename = "", state = DownloadState.FAILED,
                                errorText = "Could not save the download details. Try again.",
                            )
                            resumeLocked(paused, owner)
                        }
                        return@synchronized DownloadStore.record(existing.id) ?: existing
                    }
                }
            }

        val id = UUID.randomUUID().toString()
        val ext = fileExtension(resolvedUrl)
        val headers = requestHeaders?.takeIf { it.isNotEmpty() }
        val owner = DownloadDebridOwnerPolicy.status(
            expectedIdentity = debridOwnerIdentity,
            expectedGeneration = debridOwnerGeneration,
            readCurrent = ::currentDebridOwner,
        )
        if (owner == DownloadDebridOwnerPolicy.Status.CHANGED) {
            val failed = DownloadRecord(
                id = id, contentId = contentId, videoId = videoId, type = type, name = name, poster = poster,
                season = season, episode = episode, sourceName = sourceName, qualityText = qualityText,
                episodeReleaseAtMs = episodeReleaseAtMs,
                isDolbyVision = isDolbyVision, isAtmos = isAtmos,
                isTorrent = stream.isTorrent, headers = headers, remoteURL = resolvedUrl,
                debridOwnerIdentity = debridOwnerIdentity,
                debridOwnerGeneration = debridOwnerGeneration,
                localFilename = "$id.$ext", state = DownloadState.FAILED,
                errorText = OWNER_CHANGED_ERROR,
            )
            DownloadStore.upsert(failed)
            return@synchronized failed
        }

        // HLS sources (adaptive .m3u8) cannot be saved by a single-file transfer -- it fetches only the playlist,
        // not the media segments. Apple downloads them properly on iOS via AVAssetDownloadTask and fails honestly
        // everywhere else; Android has no equivalent, so it takes that same honest failure. (An embed page that does
        // not end in .m3u8 is caught post-download by the content sniff in DownloadWorker.)
        if (!stream.isTorrent && isHLSPlaylistURL(resolvedUrl)) {
            val failed = DownloadRecord(
                id = id, contentId = contentId, videoId = videoId, type = type, name = name, poster = poster,
                season = season, episode = episode, sourceName = sourceName, qualityText = qualityText,
                episodeReleaseAtMs = episodeReleaseAtMs,
                isDolbyVision = isDolbyVision, isAtmos = isAtmos,
                isTorrent = false, headers = headers, remoteURL = resolvedUrl,
                debridOwnerIdentity = debridOwnerIdentity,
                debridOwnerGeneration = debridOwnerGeneration,
                localFilename = "$id.$ext", state = DownloadState.FAILED,
                errorText = "This source streams in segments (HLS), which can't be saved for offline on Android yet. " +
                    "Try a direct or debrid file source.",
            )
            DownloadStore.upsert(failed)
            return@synchronized failed
        }

        // Honor the concurrency cap: start now only if a slot is free, else create the record QUEUED and let it
        // start when a running download finishes / fails / is cancelled / paused (start-next-on-finish).
        val canStartNow = owner == DownloadDebridOwnerPolicy.Status.CURRENT && hasFreeSlot()
        val generation = if (canStartNow) newTransferGeneration() else null
        val record = DownloadRecord(
            id = id, contentId = contentId, videoId = videoId, type = type, name = name, poster = poster,
            season = season, episode = episode, sourceName = sourceName, qualityText = qualityText,
            episodeReleaseAtMs = episodeReleaseAtMs,
            isDolbyVision = isDolbyVision, isAtmos = isAtmos,
            isTorrent = stream.isTorrent, headers = headers, remoteURL = resolvedUrl,
            debridOwnerIdentity = debridOwnerIdentity,
            debridOwnerGeneration = debridOwnerGeneration,
            localFilename = "$id.$ext",
            tripViewer = tripViewer, tripRelease = tripRelease,
            state = if (canStartNow) DownloadState.DOWNLOADING else DownloadState.QUEUED,
            transferGeneration = generation,
        )
        DownloadStore.upsert(record)
        runCatching { DownloadStore.ensureDownloadsDirectoryExists() }
            .onFailure { Log.w(TAG, "could not create Downloads dir up front", it) }

        if (canStartNow) {
            if (startTransfer(record).freesSlot) afterSlotFreed()
        } else {
            appendToQueueOrder(id)
        }
        DownloadStore.record(id) ?: record
    }

    /** A player save consumes a slot only while this exact mount owns the one-shot transfer.
     * Never enqueue a locator. An unfinished foreground save is discarded when the player stops. */
    internal fun saveFromPlayer(
        transfer: OfflineTransfer, owner: OfflineOwner, current: () -> Boolean, progress: (Long, Long) -> Unit,
    ): OfflineSaveResult {
        val id = UUID.randomUUID().toString()
        val generation = newTransferGeneration()
        val source = transfer.source
        fun allowed() = !transfer.cancelled && current() && owner.current()
        val candidate = source.plan(id, owner.key, source.expectedBytes ?: 0)
        fun duplicate() = DownloadStore.allIndexedRows().any { it.remoteURL == OfflineSource.MARKER &&
            it.serverOriginal?.owner == owner.key && it.type == candidate.type &&
            it.contentId == candidate.contentId && it.videoId == candidate.videoId }
        synchronized(lock) {
            if (!restored || appContext == null || !allowed()) return OfflineSaveResult.FAILED
            if (duplicate()) return OfflineSaveResult.EXISTS
            if (!hasFreeSlot()) return OfflineSaveResult.BUSY
            if (storageShortfall(candidate.copy(bytesDone = 0), requireFreeBytes = true)) return OfflineSaveResult.SPACE
            activeGenerations[id] = generation
        }
        var failure = OfflineSaveResult.FAILED
        return try {
            val saved = transfer.receive(::allowed) { bytes, input ->
                val row = source.plan(id, owner.key, bytes)
                val stage = synchronized(lock) {
                    if (!allowed() || activeGenerations[id] != generation || duplicate()) return@receive false
                    if (storageShortfall(row.copy(bytesDone = 0), requireFreeBytes = true)) {
                        failure = OfflineSaveResult.SPACE
                        return@receive false
                    }
                    recoveryBytes[generation] = bytes
                    DownloadStore.offlineStage(row, ::allowed) ?: return@receive false
                }
                var written = 0L
                var nextUpdate = 0L
                OfflineStaging.write(stage, bytes, ::allowed, { write ->
                    source.copy(input, bytes, ::allowed) { data, offset, count ->
                        write(data, offset, count)
                        written += count
                        if (written >= nextUpdate || written == bytes) {
                            synchronized(lock) {
                                if (activeGenerations[id] != generation || !allowed()) throw java.io.IOException()
                                recoveryBytes[generation] = bytes - written
                                if (storageShortfall(row.copy(bytesDone = written), requireFreeBytes = true)) {
                                    failure = OfflineSaveResult.SPACE
                                    throw java.io.IOException()
                                }
                            }
                            progress(written, bytes)
                            nextUpdate = written + 4L * 1024 * 1024
                        }
                    }
                }) { owns ->
                    val verified = source.saved(id, owner.key, bytes, stage) ?: return@write false
                    synchronized(lock) {
                        activeGenerations[id] == generation && !duplicate() && owns() &&
                            DownloadStore.commitRecovery(verified, owns)
                    }
                }
            }
            if (saved) OfflineSaveResult.SAVED else if (!allowed()) OfflineSaveResult.CANCELLED else failure
        } catch (failure: Exception) {
            if (isOutOfSpace(failure)) OfflineSaveResult.SPACE else OfflineSaveResult.FAILED
        } finally {
            synchronized(lock) { if (releaseActive(id, generation)) afterSlotFreed() }
        }
    }

    /** One foreground recovery occupies a real transfer slot. No WorkManager replay or retry. */
    internal suspend fun recoverCopy(
        offer: RecoveryOffer, digest: String, original: () -> RecoveryFiles.Handle,
        parity: List<() -> RecoveryFiles.Handle>, readInput: com.vortx.android.usenet.RecoveryDocuments,
    ): Boolean {
        val id = UUID.randomUUID().toString()
        val generation = newTransferGeneration()
        synchronized(lock) {
            if (!restored || appContext == null || !hasFreeSlot() || !offer.current() ||
                !offer.selection.admit { true }) return false
            activeGenerations[id] = generation
        }
        return try {
            fun active() = synchronized(lock) { activeGenerations[id] == generation } && offer.current()
            val files = RecoveryFiles(digest, android.os.Process.myUid(), original, parity,
                allocate = { length, current ->
                    // Check headroom before opening the output. Other jobs need only reserve
                    // the one actual file, or a growing scratch would charge its bytes twice.
                    val row = offer.row(id, "mp4", length, digest)
                    synchronized(lock) {
                        val demand = RecoveryFiles.budget(length) ?: return@synchronized null
                        if (!current() || !offer.selection.admit { ServerDownloads.visible(row) } ||
                            storageShortfall(row.copy(bytesDone = 0, bytesTotal = demand.admission), requireFreeBytes = true))
                            return@synchronized null
                        recoveryBytes[generation] = demand.outstanding
                        DownloadStore.beginRecovery(row, current)
                    }
                },
                save = { extension, length, current ->
                    val row = offer.row(id, extension, length, digest)
                    synchronized(lock) {
                        offer.selection.admit {
                            recoveryBytes[generation] == length && current() && ServerDownloads.visible(row) &&
                                DownloadStore.commitRecovery(row, current)
                        }
                    }
                },
            )
            com.vortx.android.usenet.DownloadRecoveryRuntime.local.repair(
                offer.authority, offer.url, offer.file, readInput, ::active, files,
            ) { bytes, extension, hash, live ->
                val row = offer.row(id, extension, bytes.size.toLong(), hash)
                publishRecovery(row, bytes, offer.selection.admit, live)
            }
        } finally {
            synchronized(lock) {
                if (releaseActive(id, generation)) afterSlotFreed()
            }
        }
    }

    /** Only the verified, owner-bound result can be indexed. Never hold the manager while writing media. */
    private fun publishRecovery(
        row: DownloadRecord, bytes: ByteArray, admit: (() -> Boolean) -> Boolean,
        current: () -> Boolean,
    ): Boolean {
        if (!ServerDownloads.recovered(row) || !current() || !ServerDownloads.visible(row) ||
            bytes.size.toLong() != row.bytesTotal) return false
        synchronized(lock) {
            val generation = activeGenerations[row.id] ?: return false
            if (storageShortfall(row.copy(bytesDone = 0))) return false
            recoveryBytes[generation] = row.bytesTotal
        }
        return DownloadStore.stageRecovery(row, bytes, current) { publish ->
            synchronized(lock) { admit { current() && ServerDownloads.visible(row) && publish() } }
        }
    }

    /** No queued or automatic retry can inherit permission. The user's confirmation owns one open. */
    internal fun startOriginal(
        offer: ServerDownloadOffer, observedBytes: Long, resume: Boolean, current: () -> Boolean,
    ): String = synchronized(lock) {
        val row = offer.row
        val grant = offer.grant
        val changed = "The selected file changed. Open Sources and check again."
        if (!restored || appContext == null || row.serverOriginal != grant.ref || row.id in activeGenerations ||
            !current() || grant.config() == null || row.bytesTotal != grant.file.bytes) return@synchronized changed
        if (!hasFreeSlot()) return@synchronized "All download slots are busy. Try again when one is free."
        val partial = DownloadStore.serverPartialSize(row) ?: return@synchronized changed
        if (partial != observedBytes || offer.previous?.let { !DownloadTransferStatePolicy.mayResume(it.state) } == true ||
            (resume && (partial !in 1 until row.bytesTotal || row.representationETag == null || offer.previous == null)) ||
            (partial != 0L && offer.previous == null)) return@synchronized changed
        val offset = if (resume) partial else 0L
        val generation = newTransferGeneration()
        val active = row.copy(state = DownloadState.DOWNLOADING, transferGeneration = generation,
            bytesDone = offset, transferRetryCount = 0, errorText = null)
        if (!current() || !DownloadStore.admitOriginal(active, offer.previous, grant::live)) return@synchronized changed
        serverPermits[generation] = ServerDownloadPermit(grant, offset, observedBytes)
        val started = startTransfer(active)
        if (started != DownloadTransferStartResult.STARTED) {
            serverPermits.remove(generation)
            return@synchronized DownloadStore.record(row.id)?.errorText ?: changed
        }
        "Checking server permission for this original…"
    }

    internal fun takeServerPermit(row: DownloadRecord, generation: String): ServerDownloadPermit? = synchronized(lock) {
        if (!ownsTransferLocked(DownloadStore.record(row.id), generation)) return@synchronized null
        serverPermits.remove(generation)?.takeIf { it.grant.ref == row.serverOriginal && it.grant.live() }
    }

    internal fun completeOriginal(
        id: String, generation: String, bytes: Long, live: () -> Boolean,
    ) = synchronized(lock) {
        val row = checkNotNull(DownloadStore.record(id))
        check(ownsTransferLocked(row, generation) && row.serverOriginal != null && row.bytesTotal == bytes &&
            DownloadStore.serverPartialSize(row) == bytes && live())
        val completed = row.copy(state = DownloadState.COMPLETED, transferGeneration = null, bytesDone = bytes,
            errorText = null, representationETag = null)
        val destination = DownloadStore.fileFor(row)
        val part = DownloadStore.partFileFor(row)
        check(!destination.exists() && live() && part.renameTo(destination))
        if (!DownloadStore.admitOriginal(completed, row, live)) {
            if (!part.exists()) destination.renameTo(part)
            error("Could not verify the saved original")
        }
        releaseActive(id, generation)
        afterSlotFreed()
    }

    /** Preserve transfer identity. Positive evidence must persist; a known revocation takes effect live. */
    internal fun rememberSeasonBoundary(
        expected: DownloadRecord,
        boundary: DownloadedSeasonBoundary?,
        isCurrent: () -> Boolean,
    ) {
        if (boundary == expected.seasonBoundary || boundary?.matchesOrigin(expected) == false) return
        val file = DownloadedSeasonFile(expected)
        synchronized(lock) {
            val visible = ServerDownloads.visibleRows(DownloadStore.records.value)
            if (visible.none(file::matches)) return
            DownloadStore.updateIf(expected.id, predicate = { live ->
                // A paused peer can only be replaced by a fresh transfer. Even a lookup from
                // before the pause must leave that exact chooser row in place.
                file.matches(live) && live.state != DownloadState.FAILED &&
                    !(live.state == DownloadState.PAUSED && live.remoteURL == PeerDownload.MARKER) &&
                    live.type == expected.type && live.contentId == expected.contentId &&
                    live.videoId == expected.videoId && live.season == expected.season && live.episode == expected.episode &&
                    live.seasonBoundary == expected.seasonBoundary &&
                    (boundary == null || visible.none(boundary::isDisprovedByLaterEpisode)) &&
                    isCurrent()
            }, requireDurable = boundary != null) { it.copy(seasonBoundary = boundary) }
        }
    }

    /**
     * Pause a download. A queued item has no live transfer yet: just mark it paused so it stops being eligible to
     * start. A running one has its worker cancelled; the partial file stays on disk and [resume] continues it only
     * when a strong ETag proves the Range belongs to the same representation, otherwise it restarts from zero.
     */
    fun pause(id: String) {
        synchronized(lock) {
            val record = DownloadStore.record(id) ?: return
            if (!ServerDownloads.visible(record)) return
            val pausedState = DownloadTransferStatePolicy.pause(record.state) ?: return
            if (awaitingUnlock.remove(id)) persistAwaitingUnlock()
            if (record.state == DownloadState.QUEUED) {
                DownloadStore.update(id) { it.copy(state = pausedState, transferGeneration = null) }
                return
            }
            cancelWork(id)
            val generation = record.transferGeneration
            if (record.remoteURL == PeerDownload.MARKER && generation != null && ownsTransferLocked(record, generation)) {
                stopPeerLocked(record, generation, state = pausedState)
                return
            }
            releaseSlotReservation(id, generation)
            DownloadStore.update(id) { it.copy(state = pausedState, transferGeneration = null,
                errorText = when {
                    it.serverOriginal != null -> ServerDownloads.RESELECT
                    it.remoteURL == PeerDownload.MARKER -> PeerDownload.RESELECT
                    else -> it.errorText
                }) }
            afterSlotFreed()
        }
    }

    /**
     * Resume a paused / failed download. Respects the concurrency cap: if every slot is busy, re-queue instead of
     * starting now, so resuming several paused items can't blow past the cap.
     */
    fun resume(id: String) {
        synchronized(lock) {
            val record = DownloadStore.record(id) ?: return
            if (!DownloadTransferStatePolicy.mayResume(record.state)) return
            resumeLocked(record, debridOwnerStatus(record))
        }
    }

    internal fun hasPeerProgress(id: String): Boolean = synchronized(lock) {
        DownloadStore.record(id)?.let(peerPartials::has) == true
    }

    /** Always require a fresh confirmation. Only the original stopped selection may reuse any bytes. */
    internal fun startPeer(row: DownloadRecord, file: com.vortx.android.engine.PeerDownloadFile,
                          selected: () -> Boolean, stoppedId: String? = null,
                          witness: PeerCheckpoint? = null): String = synchronized(lock) {
        if (!restored || appContext == null || !selected() || !file.live()) return@synchronized PeerDownload.RESELECT
        if (!hasFreeSlot()) return@synchronized "All download slots are busy. Try again when one is free."
        if (DownloadStore.record(row.id) != null || DownloadStore.records.value.any {
                !ServerDownloads.scoped(it) && it.videoId == row.videoId && it.state != DownloadState.FAILED &&
                    !(it.remoteURL == PeerDownload.MARKER && it.state == DownloadState.PAUSED)
            }) return@synchronized "This video is already in Downloads."
        val generation = newTransferGeneration()
        val stopped = stoppedId?.let(DownloadStore::record)
        val proof = stopped?.let { peerPartials.match(it, row, file, witness) }
        if (stoppedId != null && proof == null) {
            return@synchronized appContext?.getString(com.vortx.android.R.string.download_peer_no_match) ?: PeerDownload.RESELECT
        }
        val fresh = row.copy(state = DownloadState.DOWNLOADING, transferGeneration = generation, peerCheckpoint = null)
        val active = if (stopped != null && proof != null) {
            if (stopped.id in activeGenerations) return@synchronized PeerDownload.RESELECT
            fresh.retainingRelease(stopped.episodeReleaseAtMs).copy(id = stopped.id, localFilename = stopped.localFilename,
                bytesDone = proof.done, bytesTotal = proof.total)
        } else fresh
        if (storageShortfall(active)) return@synchronized "Not enough storage to save this download. Free up space and try again."
        val transfer = PeerDownload.bind(active, file, proof, witness) ?: return@synchronized PeerDownload.RESELECT
        if (!selected() || !transfer.live()) return@synchronized PeerDownload.RESELECT
        if (stopped != null && proof != null) {
            if (DownloadStore.updateIf(stopped.id, predicate = { it === stopped }, requireDurable = true) {
                    active
                } == null) return@synchronized PeerDownload.RESELECT
            peerPartials.remember(stopped, null)
        } else DownloadStore.upsert(active)
        peerTransfers[generation] = transfer
        if (startTransfer(active) != DownloadTransferStartResult.STARTED || peerTransfers[generation] !== transfer) {
            peerTransfers.remove(generation)?.retire()
            return@synchronized DownloadStore.record(active.id)?.errorText ?: PeerDownload.RESELECT
        }
        if (proof == null) "Starting peer download…" else "Checking saved progress…"
    }

    internal fun claimPeer(row: DownloadRecord, generation: String,
                           viewer: com.vortx.android.player.PlaybackOwnerToken?): PeerDownload? = synchronized(lock) {
        val current = DownloadStore.record(row.id) ?: return@synchronized null
        if (current.remoteURL != PeerDownload.MARKER || !ownsTransferLocked(current, generation)) return@synchronized null
        PeerDownload.takeForWorker(peerTransfers[generation], current, row, viewer) {
            stopPeerLocked(current, generation)
        }
    }

    private fun stopPeerLocked(row: DownloadRecord, generation: String, notice: String? = null,
                               state: DownloadState = DownloadState.FAILED) {
        if (!ownsTransferLocked(row, generation)) return
        retirePeerLocked(row.id, generation, state, notice ?: PeerDownload.RESELECT)
        afterSlotFreed()
    }

    // A scheduling failure can precede the first worker claim, or even the slot reservation.
    // Retire only this generation. With no writes, checkpoint() returns the original prefix.
    private fun retirePeerLocked(id: String, generation: String, state: DownloadState, notice: String) {
        val transfer = peerTransfers[generation]
        releaseActive(id, generation)
        val current = DownloadStore.record(id) ?: return
        if (current.remoteURL != PeerDownload.MARKER || current.state != DownloadState.DOWNLOADING ||
            current.transferGeneration != generation) return
        val proof = transfer?.checkpoint()
        val stopped = PeerDownload.interrupted(current).copy(state = state, errorText = notice,
            bytesDone = proof?.done ?: current.bytesDone, bytesTotal = proof?.total ?: current.bytesTotal)
        val tag = proof?.checkpoint
        val saved = if (tag != null) try {
            DownloadStore.updateIf(id, predicate = { it === current }, write = DownloadIndexWrite.VERIFIED) {
                stopped.copy(peerCheckpoint = tag)
            }
        } catch (_: DownloadWriteException) {
            // A full device or index can still keep the smaller row and a process-only proof.
            null
        } else null
        val published = saved ?: DownloadStore.updateIf(id, predicate = { it === current }) { stopped }
        if (published != null) peerPartials.remember(published, proof)
    }

    /** A failed unsupported playlist must never be restarted as a single media file. */
    internal fun supportsRowRetry(record: DownloadRecord): Boolean =
        record.remoteURL != PeerDownload.MARKER && !ServerDownloads.scoped(record) && DownloadTransferStatePolicy.mayResume(record.state) &&
            (record.isTorrent || !isHLSPlaylistURL(record.remoteURL))

    internal fun canReplaceFailed(row: DownloadRecord): Boolean = synchronized(lock) {
        restored && DownloadReplacement.supports(row) && DownloadStore.record(row.id) === row &&
            row.id !in activeGenerations && debridOwnerStatus(row) == DownloadDebridOwnerPolicy.Status.CURRENT &&
            DownloadReplacement.onlyTarget(DownloadStore.records.value, row)
    }

    /** Keep the existing manager -> native session -> account -> index lock order. */
    internal fun replaceFailed(
        old: DownloadRecord,
        next: DownloadRecord,
        admit: (() -> Boolean) -> Boolean,
        current: () -> Boolean,
    ): Boolean = synchronized(lock) {
        if (!canReplaceFailed(old) || !admit { DownloadStore.replaceFailed(old, next, current) }) return@synchronized false
        _queueOrder.value = DownloadReplacement.order(_queueOrder.value, old, next)
        persistQueueOrder()
        if (awaitingUnlock.remove(old.id)) persistAwaitingUnlock()
        releaseSlotReservation(old.id, old.transferGeneration)
        fillAvailableSlots()
        true
    }

    /** A stale UI action must never fail, park or restart a different owner's transfer. */
    internal fun retryFromRow(
        record: DownloadRecord,
        observed: DownloadRetryAction?,
        tapped: DownloadRetryAction?,
    ): DownloadRetryAction? = synchronized(lock) {
        if (DownloadStore.record(record.id) != record || !supportsRowRetry(record)) {
            return@synchronized null
        }
        val owner = debridOwnerStatus(record)
        DownloadRetryAction.review(observed = observed, tapped = tapped, owner = owner) {
            resumeLocked(record, owner)
        }
    }

    private fun resumeLocked(record: DownloadRecord, owner: DownloadDebridOwnerPolicy.Status) {
        if (ServerDownloads.scoped(record) || record.remoteURL == PeerDownload.MARKER) return
        val id = record.id
        when (owner) {
            DownloadDebridOwnerPolicy.Status.UNAVAILABLE -> {
                if (awaitingUnlock.add(id)) persistAwaitingUnlock()
                return
            }
            DownloadDebridOwnerPolicy.Status.CHANGED -> {
                failChangedOwnerLocked(record)
                return
            }
            DownloadDebridOwnerPolicy.Status.CURRENT -> Unit
        }

        val canStart = hasFreeSlot()
        val updated = DownloadStore.updateIf(
            id = id,
            predicate = { it == record },
            requireDurable = id in awaitingUnlock,
        ) {
            it.copy(
                state = if (canStart) DownloadState.DOWNLOADING else DownloadState.QUEUED,
                transferGeneration = if (canStart) newTransferGeneration() else null,
                transferRetryCount = 0,
                errorText = null,
            )
        } ?: return
        if (canStart) {
            // Keep the parked ID until the replacement worker actually claims it or scheduling fails durably.
            if (startTransfer(updated).freesSlot) afterSlotFreed()
        } else {
            appendToQueueOrder(id)
            if (awaitingUnlock.remove(id)) persistAwaitingUnlock()
        }
    }

    /** Revalidate owner and worker bookkeeping under the same lock as resume and cancellation. */
    internal fun storageBindingCurrent(row: DownloadRecord) =
        debridOwnerStatus(row) == DownloadDebridOwnerPolicy.Status.CURRENT &&
            (row.remoteURL != OfflineSource.MARKER || OfflineSource.visible(row, OfflineOwner.currentKey()))

    internal fun storageOwnerCurrent(row: DownloadRecord) =
        storageBindingCurrent(row) && ServerDownloads.visible(row)

    internal fun changeStorage(
        entry: DownloadFootprint, action: DiskAction, admit: (() -> Boolean) -> Boolean, current: () -> Boolean,
    ): Boolean = synchronized(lock) {
        val row = entry.row
        if (!restored || row.id in activeGenerations || row.id in legacyStartupReservations ||
            row.id in pendingEnqueueGenerations || row.id in awaitingUnlock || !current() ||
            !storageOwnerCurrent(row)) return@synchronized false
        admit {
            DownloadStore.changeStorage(entry, action) {
                current() && storageBindingCurrent(row)
            }
        }
    }

    /** Cancel and remove a pending transfer. A stale queue action must never erase a completed file. */
    fun cancel(id: String) {
        synchronized(lock) {
            val record = DownloadStore.record(id) ?: return
            if (record.state == DownloadState.COMPLETED || DownloadReaders.busy(id) || !ServerDownloads.visible(record)) return
            cancelWork(id)
            val generation = record.transferGeneration
            releaseSlotReservation(id, generation)
            awaitingUnlock.remove(id)
            persistAwaitingUnlock()
            DownloadStore.remove(id)
            pruneQueueOrder()
            fillAvailableSlots()
        }
    }

    /** Enter before the native repository's session/account fences. Download enqueue already checks
     * account ownership under [lock], so acquiring this lock from inside those fences would invert
     * their order. The actual reclaim re-enters [lock] while the authenticated admission is held. */
    internal fun withWatchedReclaimAdmission(context: Context, action: () -> Boolean): Boolean =
        DownloadAutoDeleteWatchedAdmission.admit(
            lock = lock,
            isEnabled = { consentingViewer(context) != null },
            disabled = { false },
            reclaim = action,
        )

    /**
     * Reclaim one local download after TWO external facts are already true:
     *
     *  1. the immutable [WatchedDownloadReclaimRequest] was written as watched by its own profile/history store;
     *  2. that player's decoder released [WatchedDownloadReclaimRequest.localFileUri].
     *
     * The caller must invoke this from the durable-write completion path followed by the real player-release
     * callback; calling on EOF, progress thresholds, timers, or while a decoder is still open violates this
     * contract. A changed profile may veto this operation but cannot reinterpret the captured playback owner.
     * The store validates exact content/video/type/title/season/episode and the exact
     * canonical managed file before its tombstone/index transaction runs.
     */
    fun reclaimWatchedDownloadAfterDurableWatchAndDecoderRelease(
        context: Context,
        request: WatchedDownloadReclaimRequest,
    ): WatchedDownloadReclaimResult = DownloadAutoDeleteWatchedAdmission.admit(
        lock = lock,
        isEnabled = { consentingViewer(context) != null },
        disabled = { WatchedDownloadReclaimResult.DISABLED },
    ) {
        if (request.owner.profileId.isBlank() || !request.localFileUri.startsWith("file:")) {
            return@admit WatchedDownloadReclaimResult.INVALID_REQUEST
        }
        val record = DownloadWatchedReclaimPolicy.matchingCompletedRecord(
            enabled = true,
            request = request,
            records = DownloadStore.records.value,
            hasMatchingManagedFile = { candidate ->
                ServerDownloads.visible(candidate) && DownloadStore.matchesManagedFileUri(candidate, request.localFileUri)
            },
        ) ?: return@admit WatchedDownloadReclaimResult.NO_MATCHING_COMPLETED_DOWNLOAD

        val viewer = consentingViewer(context) ?: return@admit WatchedDownloadReclaimResult.DISABLED
        if (!viewer.canReclaim(record, request.owner, debridOwnerStatus(record) == DownloadDebridOwnerPolicy.Status.CURRENT))
            return@admit WatchedDownloadReclaimResult.NO_MATCHING_COMPLETED_DOWNLOAD
        val result = DownloadStore.removeCompletedForWatchedReclaim(record)
        if (result == WatchedDownloadReclaimResult.RECLAIMED) pruneQueueOrder()
        result
    }

    // MARK: Queue manager (concurrency cap + reorder)

    private fun clampConcurrency(value: Int): Int = DownloadQueuePolicy.clampConcurrency(value, CONCURRENCY_RANGE)

    /**
     * The concurrency-cap gate, funnelled through [DownloadQueuePolicy] so EVERY start path (create, resume, queue
     * drain, cap raise) enforces the cap identically. Reads the live [activeGenerations] count, so it must be called under
     * [lock] like the state it gates. Kept as a thin instance wrapper (rather than inlining the policy call at each
     * site) so the four call sites stay a single readable predicate.
     */
    private fun hasFreeSlot(): Boolean =
        DownloadQueuePolicy.canStartNow(
            activeCount = (activeGenerations.keys + legacyStartupReservations).size,
            cap = _maxConcurrentDownloads.value,
        )

    /**
     * Set the max-concurrent-downloads cap. Clamped to [CONCURRENCY_RANGE] and persisted. RAISING the cap pulls
     * queued items into the newly-freed slots right away; LOWERING it leaves every running transfer alone (stopping
     * one could corrupt a partial file) and simply gates future starts.
     */
    fun setMaxConcurrentDownloads(value: Int) {
        synchronized(lock) {
            val clamped = clampConcurrency(value)
            if (clamped == _maxConcurrentDownloads.value) return
            _maxConcurrentDownloads.value = clamped
            appContext?.let { prefs(it).edit().putInt(MAX_CONCURRENT_KEY, clamped).apply() }
            fillAvailableSlots() // no-op when the cap dropped (active generations already >= cap)
        }
    }

    /**
     * Queued records in the exact order they will start: explicit [queueOrder] first, then `addedAt` for any id not
     * yet in the order list. The queue view and the drainer both read THIS, so what the user sees is what starts next.
     */
    fun orderedQueuedRecords(): List<DownloadRecord> =
        DownloadQueuePolicy.orderedQueued(DownloadStore.records.value, _queueOrder.value)

    /** Move a pending download one place earlier / later in the drain order. */
    fun moveQueuedEarlier(id: String) = reorderQueued(id, -1)
    fun moveQueuedLater(id: String) = reorderQueued(id, +1)

    private fun reorderQueued(id: String, delta: Int) {
        synchronized(lock) {
            val ids = orderedQueuedRecords().map { it.id }
            // null == nothing to do: the id is not queued, or it is already at the end it is being moved toward.
            val reordered = DownloadQueuePolicy.reorder(ids, id, delta) ?: return
            _queueOrder.value = reordered
            persistQueueOrder()
        }
    }

    /** Append a freshly-queued download to the tail of the drain order. Idempotent, so a re-queue never duplicates. */
    private fun appendToQueueOrder(id: String) {
        if (_queueOrder.value.contains(id)) return
        _queueOrder.value = _queueOrder.value + id
        persistQueueOrder()
    }

    /**
     * Drop ids whose record is gone (cancelled). State flips (queued <-> downloading <-> paused) are left in place so
     * a paused item keeps its position when it re-queues. Persists only on a real change.
     */
    private fun pruneQueueOrder() {
        val filtered = _queueOrder.value.filter { DownloadStore.record(it) != null }
        if (filtered == _queueOrder.value) return
        _queueOrder.value = filtered
        persistQueueOrder()
    }

    private fun persistQueueOrder() {
        appContext?.let { prefs(it).edit().putString(QUEUE_ORDER_KEY, _queueOrder.value.joinToString("\n")).apply() }
    }

    private fun persistAwaitingUnlock() {
        appContext?.let { prefs(it).edit().putStringSet(AWAITING_UNLOCK_KEY, awaitingUnlock.toSet()).apply() }
    }

    /**
     * Fill every available slot in queue order, skipping rows whose account owner cannot be read yet.
     */
    private fun fillAvailableSlots() {
        // Leave unavailable rows in their original order and examine each only once in this drain.
        for (next in orderedQueuedRecords()) {
            if (!hasFreeSlot()) return
            when (debridOwnerStatus(next)) {
                DownloadDebridOwnerPolicy.Status.UNAVAILABLE -> continue
                DownloadDebridOwnerPolicy.Status.CHANGED -> {
                    failChangedOwnerLocked(next)
                    continue
                }
                DownloadDebridOwnerPolicy.Status.CURRENT -> Unit
            }
            if (next.remoteURL.toHttpUrlOrNull() == null) {
                DownloadStore.updateIf(next.id, predicate = { it == next }) {
                    it.copy(state = DownloadState.FAILED, transferGeneration = null, errorText = "Invalid source URL")
                }
                continue
            }
            val started = DownloadStore.updateIf(next.id, predicate = { it == next }) {
                it.copy(
                    state = DownloadState.DOWNLOADING,
                    transferGeneration = newTransferGeneration(),
                    transferRetryCount = 0,
                )
            } ?: continue
            startTransfer(started)
        }
    }

    /** Common tail for every terminal/slot-freeing transition: prune the order, then fill the freed slot(s). */
    private fun afterSlotFreed() {
        pruneQueueOrder()
        fillAvailableSlots()
    }

    // MARK: Transfer lifecycle

    /** Caller holds the manager lock. An unknown source may start its request, then it must have
     * room for at least one progress interval before reading the body and at each subsequent check. */
    private fun storageShortfall(
        record: DownloadRecord, checkingBody: Boolean = false, releasing: Long = 0,
        requireFreeBytes: Boolean = false,
    ): Boolean {
        if (record.bytesTotal <= 0 && !checkingBody) return false
        if (record.bytesTotal > 0 && record.bytesDone >= record.bytesTotal) return false
        val free = runCatching {
            StatFs(DownloadStore.downloadsDirectory().absolutePath).availableBytes.coerceAtLeast(0L)
        }.getOrNull() ?: return requireFreeBytes
        return DownloadQueuePolicy.hasStorageShortfall(
            candidate = record, records = DownloadStore.records.value,
            generations = activeGenerations, restoring = legacyStartupReservations, recoveryBytes = recoveryBytes,
            freeBytes = free + releasing.coerceIn(0, Long.MAX_VALUE - free), marginBytes = STORAGE_MARGIN_BYTES,
        )
    }

    private const val STORAGE_MARGIN_BYTES = 200L * 1024L * 1024L

    private fun newTransferGeneration(): String = UUID.randomUUID().toString()

    private fun releaseActive(id: String, generation: String?): Boolean {
        if (generation == null) return false
        serverPermits.remove(generation)
        peerTransfers.remove(generation)?.retire()
        if (pendingEnqueueGenerations[id] == generation) pendingEnqueueGenerations.remove(id)
        if (activeGenerations[id] != generation) return false
        activeGenerations.remove(id)
        recoveryBytes.remove(generation)
        return true
    }

    private fun releaseSlotReservation(id: String, generation: String?): Boolean =
        if (generation == null) legacyStartupReservations.remove(id) else releaseActive(id, generation)

    private fun ownsTransferLocked(record: DownloadRecord?, generation: String): Boolean =
        record != null &&
            record.state == DownloadState.DOWNLOADING &&
            DownloadTransferStatePolicy.owns(
                recordGeneration = record.transferGeneration,
                activeGeneration = activeGenerations[record.id],
                requestedGeneration = generation,
            )

    private fun startTransfer(record: DownloadRecord): DownloadTransferStartResult {
        val context = appContext
        if (context == null) {
            Log.w(TAG, "startTransfer before init(); record ${record.id} left queued")
            return DownloadTransferStartResult.NOT_STARTED
        }
        val generation = record.transferGeneration ?: run {
            Log.w(TAG, "startTransfer without generation; record ${record.id} not scheduled")
            return DownloadTransferStartResult.NOT_STARTED
        }
        // The caller admitted the exact row under this same lock. The worker makes a fresh owner read at claim.
        if (DownloadStore.record(record.id) != record || record.state != DownloadState.DOWNLOADING) {
            return DownloadTransferStartResult.NOT_STARTED
        }
        if (storageShortfall(record)) {
            if (generation in peerTransfers) {
                retirePeerLocked(record.id, generation, DownloadState.FAILED,
                    "Not enough storage to save this download. Free up space and try again.")
                return DownloadTransferStartResult.PREFLIGHT_FAILED
            }
            val failed = DownloadStore.updateIf(
                id = record.id,
                predicate = { it == record },
                requireDurable = record.id in awaitingUnlock,
            ) {
                it.copy(
                    state = DownloadState.FAILED,
                    transferGeneration = null,
                    errorText = "Not enough storage to save this download. Free up space and try again.",
                )
            }
            return if (failed != null) {
                if (awaitingUnlock.remove(record.id)) persistAwaitingUnlock()
                DownloadTransferStartResult.PREFLIGHT_FAILED
            } else {
                DownloadTransferStartResult.NOT_STARTED
            }
        }
        runCatching { DownloadStore.ensureDownloadsDirectoryExists() }
            .onFailure { Log.w(TAG, "could not create Downloads dir before transfer", it) }
        activeGenerations[record.id] = generation
        pendingEnqueueGenerations[record.id] = generation
        // REPLACE any older generation still winding down after pause/cancel. KEEP can discard an immediate resume
        // while the cancelled worker still owns the unique name, stranding the new generation with no worker.
        // A revived current-generation worker never comes through startTransfer, so it is not replaced here.
        val operation = try {
            WorkManager.getInstance(context).enqueueUniqueWork(
                workName(record.id),
                ExistingWorkPolicy.REPLACE,
                DownloadWorker.request(record.id, generation),
            )
        } catch (cause: Throwable) {
            return failEnqueue(record, generation, cause)
        }
        val result = operation.result
        try {
            result.addListener(
                {
                    val failure = runCatching { result.get() }.exceptionOrNull()
                    synchronized(lock) {
                        if (pendingEnqueueGenerations[record.id] != generation) return@synchronized
                        if (failure == null) {
                            pendingEnqueueGenerations.remove(record.id)
                        } else if (failEnqueue(record, generation, failure).freesSlot) {
                            afterSlotFreed()
                        }
                    }
                },
                directExecutor,
            )
        } catch (cause: Throwable) {
            return failEnqueue(record, generation, cause)
        }
        return DownloadTransferStartResult.STARTED
    }

    private fun failEnqueue(
        record: DownloadRecord,
        generation: String,
        cause: Throwable,
    ): DownloadTransferStartResult {
        if (pendingEnqueueGenerations[record.id] != generation) {
            return DownloadTransferStartResult.NOT_STARTED
        }
        Log.w(TAG, "could not enqueue download ${record.id}", cause)
        if (generation in peerTransfers) {
            retirePeerLocked(record.id, generation, DownloadState.FAILED, "Could not schedule this download. Try again.")
            return DownloadTransferStartResult.ENQUEUE_FAILED
        }
        val released = releaseActive(record.id, generation)
        val failed = DownloadStore.updateIf(
            id = record.id,
            predicate = {
                it.state == DownloadState.DOWNLOADING &&
                    it.transferGeneration == generation
            },
            requireDurable = record.id in awaitingUnlock,
        ) {
            it.copy(
                state = DownloadState.FAILED,
                transferGeneration = null,
                errorText = "Could not schedule this download. Try again.",
            )
        }
        if (failed != null && awaitingUnlock.remove(record.id)) persistAwaitingUnlock()
        return if (failed != null || released) {
            DownloadTransferStartResult.ENQUEUE_FAILED
        } else {
            DownloadTransferStartResult.NOT_STARTED
        }
    }

    private fun cancelWork(id: String) {
        appContext?.let { WorkManager.getInstance(it).cancelUniqueWork(workName(id)) }
    }

    // MARK: Worker callbacks

    /**
     * Atomically claim a record before any transfer or local finalization. WorkManager may deliver stale work after
     * pause, failure, or completion; only QUEUED and DOWNLOADING remain authorized to run.
     */
    internal fun claimTransfer(id: String, generation: String): DownloadTransferAdmission {
        synchronized(lock) {
            val record = DownloadStore.record(id) ?: return DownloadTransferAdmission.REJECTED
            val claim = DownloadTransferClaimPolicy.decide(
                record = record,
                requestedGeneration = generation,
                readOwnerStatus = ::debridOwnerStatus,
            )
            when (claim) {
                DownloadTransferClaimDecision.OwnerChanged -> return rejectChangedOwnerLocked(record)
                DownloadTransferClaimDecision.OwnerUnavailable -> return deferOwnerReadLocked(record)
                DownloadTransferClaimDecision.Rejected -> return DownloadTransferAdmission.REJECTED
                is DownloadTransferClaimDecision.Claimed -> {
                    if (activeGenerations[id] != generation && !hasFreeSlot()) {
                        return DownloadTransferAdmission.RETRY
                    }
                    if (claim.state != record.state) {
                        DownloadStore.updateIf(
                            id = id,
                            predicate = { it == record },
                            requireDurable = id in awaitingUnlock,
                        ) {
                            it.copy(state = claim.state)
                        } ?: return if (DownloadStore.record(id) == record) {
                            DownloadTransferAdmission.RETRY
                        } else {
                            DownloadTransferAdmission.REJECTED
                        }
                    }
                }
            }
            activeGenerations[id] = generation
            legacyStartupReservations.remove(id)
            if (awaitingUnlock.remove(id)) persistAwaitingUnlock()
            return DownloadTransferAdmission.AUTHORIZED
        }
    }

    /** A caller may only reach this transition after observing a confirmed changed owner under [lock]. */
    private fun failChangedOwnerLocked(record: DownloadRecord): Boolean {
        DownloadStore.updateIf(
            id = record.id,
            predicate = { it == record },
            requireDurable = record.id in awaitingUnlock,
        ) {
            it.copy(state = DownloadState.FAILED, transferGeneration = null, errorText = OWNER_CHANGED_ERROR)
        } ?: return false
        releaseSlotReservation(record.id, record.transferGeneration)
        if (awaitingUnlock.remove(record.id)) persistAwaitingUnlock()
        return true
    }

    private fun rejectChangedOwnerLocked(record: DownloadRecord): DownloadTransferAdmission {
        if (!failChangedOwnerLocked(record)) return DownloadTransferAdmission.RETRY
        afterSlotFreed()
        return DownloadTransferAdmission.REJECTED
    }

    private fun deferOwnerReadLocked(record: DownloadRecord): DownloadTransferAdmission {
        // WorkManager retries the same generation. If it loses this work, reconciliation can replay the parked ID.
        if (awaitingUnlock.add(record.id)) persistAwaitingUnlock()
        if (releaseSlotReservation(record.id, record.transferGeneration)) afterSlotFreed()
        return DownloadTransferAdmission.RETRY
    }

    private fun hasDebridOwner(record: DownloadRecord): Boolean =
        record.debridOwnerIdentity != null || record.debridOwnerGeneration != null

    private fun debridOwnerStatus(record: DownloadRecord): DownloadDebridOwnerPolicy.Status =
        DownloadDebridOwnerPolicy.status(
            expectedIdentity = record.debridOwnerIdentity,
            expectedGeneration = record.debridOwnerGeneration,
            readCurrent = ::currentDebridOwner,
        )

    private fun currentDebridOwner(): DownloadDebridOwnerPolicy.Owner? {
        if (appContext == null) return null
        val token = DebridKeys.currentDownloadOwner() ?: return null
        return DownloadDebridOwnerPolicy.Owner(token.identity, token.generation)
    }

    private fun checkTransferAccessLocked(record: DownloadRecord, generation: String): DownloadTransferAdmission {
        if (!ownsTransferLocked(record, generation)) return DownloadTransferAdmission.REJECTED
        if ((record.remoteURL == PeerDownload.MARKER || generation in peerTransfers) &&
            peerTransfers[generation]?.matches(record) != true) {
            stopPeerLocked(record, generation)
            return DownloadTransferAdmission.REJECTED
        }
        return when (debridOwnerStatus(record)) {
            DownloadDebridOwnerPolicy.Status.CURRENT -> DownloadTransferAdmission.AUTHORIZED
            DownloadDebridOwnerPolicy.Status.CHANGED -> rejectChangedOwnerLocked(record)
            DownloadDebridOwnerPolicy.Status.UNAVAILABLE -> deferOwnerReadLocked(record)
        }
    }

    internal fun ownsTransfer(id: String, generation: String): Boolean =
        synchronized(lock) { ownsTransferLocked(DownloadStore.record(id), generation) }

    internal fun checkTransferAccess(id: String, generation: String): DownloadTransferAdmission =
        synchronized(lock) {
            val record = DownloadStore.record(id) ?: return@synchronized DownloadTransferAdmission.REJECTED
            checkTransferAccessLocked(record, generation)
        }

    /** Authorize a partial-file write against the exact live generation and owner in the same locked decision. */
    internal fun performTransferFileMutation(
        id: String,
        generation: String,
        mutate: () -> Unit,
    ): DownloadTransferAdmission = synchronized(lock) {
        val record = DownloadStore.record(id) ?: return@synchronized DownloadTransferAdmission.REJECTED
        val admission = checkTransferAccessLocked(record, generation)
        if (admission == DownloadTransferAdmission.AUTHORIZED) mutate()
        admission
    }

    internal fun detachProgressivePrefix(
        id: String, generation: String, existing: Long, replacementTotal: Long, truncate: () -> Unit,
    ): DownloadTransferAdmission = performTransferFileMutation(id, generation) {
        val row = checkNotNull(DownloadStore.record(id))
        val replacement = row.copy(bytesDone = 0L, bytesTotal = replacementTotal)
        if (storageShortfall(replacement, checkingBody = true, releasing = existing)) {
            throw DownloadOutOfSpaceException("Not enough storage to save this download. Free up space and try again.")
        }
        // Neither the new validator nor the new total may describe the old bytes, even across
        // process death. Commit a neutral row before truncating, then admit the response normally.
        DownloadStore.updateIf(id, predicate = { it === row }, write = DownloadIndexWrite.VERIFIED) {
            it.copy(bytesDone = 0L, bytesTotal = 0L, representationETag = null)
        } ?: throw DownloadWriteException("Could not prepare the partial download", null)
        truncate()
    }

    /**
     * Publish transfer progress only while both the record and active slot still belong to this generation. The
     * mutation cannot change lifecycle ownership fields.
     */
    internal fun handleTransferProgress(
        id: String,
        generation: String,
        write: DownloadIndexWrite = DownloadIndexWrite.CHECKPOINT,
        checkStorage: Boolean = false,
        mutate: (DownloadRecord) -> DownloadRecord,
    ): DownloadRecord? {
        synchronized(lock) {
            val record = DownloadStore.record(id) ?: return null
            if (!ownsTransferLocked(record, generation)) return null
            if ((record.remoteURL == PeerDownload.MARKER || generation in peerTransfers) &&
                checkTransferAccessLocked(record, generation) != DownloadTransferAdmission.AUTHORIZED) return null
            return DownloadStore.updateIf(
                id = id,
                write = write,
                predicate = {
                    it.state == DownloadState.DOWNLOADING &&
                        it.transferGeneration == generation
                },
            ) { live ->
                val next = mutate(live).copy(
                    state = live.state,
                    transferGeneration = live.transferGeneration,
                    transferRetryCount = live.transferRetryCount,
                )
                // Admit a new length before publishing it. Two simultaneous responses cannot
                // both claim the same space, or reject each other after publishing oversized totals.
                if ((checkStorage || next.bytesTotal > live.bytesTotal) &&
                    storageShortfall(next, checkingBody = true)
                ) {
                    throw DownloadOutOfSpaceException("Not enough storage to save this download. Free up space and try again.")
                }
                next
            }
        }
    }

    /**
     * Finalize and publish completion as one locked state transition. If pause/cancel/failure won first, the callback
     * is not run and that resting state is preserved.
     */
    internal fun handleTransferComplete(
        id: String,
        generation: String,
        completedBytes: Long,
        finalize: () -> Unit,
    ): DownloadTransferAdmission {
        synchronized(lock) {
            val current = DownloadStore.record(id) ?: return DownloadTransferAdmission.REJECTED
            val admission = checkTransferAccessLocked(current, generation)
            if (admission != DownloadTransferAdmission.AUTHORIZED) return admission

            val completedState = DownloadTransferStatePolicy.complete(
                state = current.state,
                recordGeneration = current.transferGeneration,
                activeGeneration = activeGenerations[id],
                requestedGeneration = generation,
                onAuthorized = finalize,
            ) ?: return DownloadTransferAdmission.REJECTED

            try {
                DownloadStore.updateIf(
                    id = id,
                    predicate = { it.transferGeneration == generation },
                    write = DownloadIndexWrite.VERIFIED,
                ) {
                    it.copy(
                        state = completedState,
                        transferGeneration = null,
                        bytesDone = completedBytes,
                        bytesTotal = completedBytes,
                        errorText = null,
                    )
                } ?: return DownloadTransferAdmission.REJECTED
            } catch (failure: DownloadWriteException) {
                // Keep the generation live for the worker's normal retry or parking decision.
                val restored = DownloadStore.restoreUncommittedPartial(current, completedBytes)
                // A chunked response acquired its final length only at EOF. Preserve that proof for
                // retry or parking only when we restored the very file the worker validated.
                if (restored && current.bytesTotal <= 0 && completedBytes > 0 && current.bytesDone == completedBytes &&
                    current.remoteURL != PeerDownload.MARKER && !ServerDownloads.scoped(current)
                ) {
                    DownloadStore.updateIf(id, write = DownloadIndexWrite.MEMORY, predicate = { it === current }) {
                        it.copy(bytesTotal = completedBytes)
                    }
                }
                throw failure
            }
            releaseActive(id, generation)
            afterSlotFreed()
            return DownloadTransferAdmission.AUTHORIZED
        }
    }

    internal fun interruptionNotice(error: Throwable, peer: Boolean): String {
        val next = if (peer) PeerDownload.RESELECT else ServerDownloads.RESELECT
        return when {
            isOutOfSpace(error) -> "Free up space on this device. $next"
            peer -> next
            else -> "Couldn’t verify access or finish the file. $next"
        }
    }

    /**
     * The worker was STOPPED rather than failing: WorkManager reclaimed it (constraint lost, system pressure, the
     * user swiped the app away) or [pause]/[cancel] cancelled it. Park the record resumable -- never delete it, the
     * partial bytes are intact on disk and a Range resume continues from them. This is the analogue of Apple's
     * `reconcileStuckDownloading` demotion, but delivered as an event instead of discovered on the next launch.
     *
     * A record the caller already moved out of DOWNLOADING (pause/cancel got there first) is left alone.
     */
    fun handleTransferStopped(id: String, generation: String, notice: String? = null) {
        synchronized(lock) {
            val current = DownloadStore.record(id) ?: return
            // Revocation must not probe the expired viewer again. stopPeerLocked checks generation ownership.
            if (current.remoteURL == PeerDownload.MARKER) return stopPeerLocked(current, generation, notice)
            if (checkTransferAccessLocked(current, generation) != DownloadTransferAdmission.AUTHORIZED) return
            releaseActive(id, generation)
            DownloadStore.updateIf(
                id = id,
                predicate = {
                    it.state == DownloadState.DOWNLOADING &&
                        it.transferGeneration == generation
                },
            ) { it.copy(state = DownloadState.PAUSED, transferGeneration = null,
                errorText = if (it.serverOriginal != null) notice ?: ServerDownloads.RESELECT else it.errorText) }
            afterSlotFreed()
        }
    }

    /**
     * The transfer failed. This is the Android face of Apple's `-3000` (`NSURLErrorCannotCreateFile`) branch -- the
     * #132 root cause -- and it keeps that branch's three cases and their ORDER, because the ordering is what makes
     * the lesson hold:
     *
     *  1. **Could not write while the user is LOCKED** -> PARK, do not consume a WorkManager attempt. Restarting now
     *     would just re-download gigabytes and fail again while still locked (Apple's "retry cap exhausted before the
     *     device unlocks" trap). The record parks [DownloadState.PAUSED] and auto-resumes on unlock via
     *     [DownloadUnlockReceiver], so a completed-while-locked download recovers itself instead of dead-ending.
     *  2. **Genuine out-of-space** -> HARD FAIL, always, and BEFORE any parking. Parking an ENOSPC would re-download
     *     gigabytes on every unlock and never succeed. The user has to free space, so say so.
     *  3. **Any other write failure, user unlocked** -> self-heal restart ONCE, then park (not dead-fail) if it
     *     recurs. A write failure is transient far more often than terminal, and dead-failing a 100%-downloaded title
     *     is exactly the #132 complaint.
     *
     * Transient network failures get a bounded WorkManager retry and resume from the partial file. Permanent HTTP
     * errors, dead links after the retry ceiling, and non-media bodies fail honestly with their own message.
     *
     * ANDROID EXPOSURE, HONESTLY: case 1's window is NARROWER here than on iOS. iOS's default file-protection class
     * makes app files unwritable whenever the SCREEN is locked, so an overnight transfer trips it routinely. Android
     * app-private storage is credential-encrypted, which stays writable once the user has unlocked ONCE since boot --
     * so the locked-write window is only (a) before the first unlock after a reboot, and (b) a work/secondary profile
     * that locked independently while the device stayed on. Case 1 will therefore fire far less often on Android than
     * the iOS report volume suggests. It is still implemented, because when it does fire the alternative is the
     * dead-end #132 is about, and because [UserManager.isUserUnlocked] is the exact signal for it.
     *
     * Returns the VERDICT for the caller to execute rather than restarting the transfer itself. That is not a style
     * choice, it is required for correctness: this runs while the failing worker is STILL RUNNING, and the restart is
     * an `enqueueUniqueWork` under the SAME unique name. With [ExistingWorkPolicy.KEEP] that enqueue would be
     * silently DROPPED (live work already holds the name) and the record would sit DOWNLOADING forever with nothing
     * behind it; with REPLACE it would cancel the very worker asking the question and race its own state write. So
     * the manager decides and [DownloadWorker] executes the decision through WorkManager's own retry, which reuses
     * the same work rather than fighting it.
     */
    fun handleTransferFailure(
        id: String,
        generation: String,
        cause: Throwable,
    ): FailureVerdict {
        synchronized(lock) {
            val detail = failureDetail(cause)
            val current = DownloadStore.record(id) ?: return FailureVerdict.IGNORED
            when (checkTransferAccessLocked(current, generation)) {
                DownloadTransferAdmission.RETRY -> return FailureVerdict.RETRY
                DownloadTransferAdmission.REJECTED -> return FailureVerdict.IGNORED
                DownloadTransferAdmission.AUTHORIZED -> Unit
            }
            if (!DownloadTransferPolicy.mayRetryRecord(current.state)) {
                // pause/cancel can win while a socket failure is being delivered. Never turn that resting state back
                // into DOWNLOADING or ask WorkManager to retry work the user explicitly stopped.
                return FailureVerdict.TERMINAL
            }

            // (2) FIRST: genuine out-of-space is terminal wherever it appears. Checked ahead of the locked branch so
            // that a full volume before first unlock still fails honestly instead of park-looping forever.
            if (isOutOfSpace(cause)) {
                Log.w(TAG, "out of space id=$id detail=$detail")
                releaseActive(id, generation)
                DownloadStore.updateIf(
                    id = id,
                    predicate = { it.transferGeneration == generation },
                ) {
                    it.copy(
                        state = DownloadState.FAILED,
                        transferGeneration = null,
                        errorText = "Not enough storage to save this download. Free up space and try again.",
                    )
                }
                afterSlotFreed()
                return FailureVerdict.TERMINAL
            }

            if (isWriteFailure(cause)) {
                // (1) Could not write while locked: park for unlock, do NOT consume another WorkManager attempt.
                if (!isUserUnlocked()) {
                    Log.w(TAG, "write failed while locked, parked for unlock retry id=$id detail=$detail")
                    releaseActive(id, generation)
                    parkForUnlock(
                        id,
                        generation,
                        "Waiting to finish saving. It will retry automatically when you unlock your device.",
                    )
                    afterSlotFreed()
                    return FailureVerdict.TERMINAL
                }
                // (3) Unlocked, so this is a transient write failure. Retry ONCE.
                //
                // DIVERGENCE, deliberate: Apple drops its stashed resume data and restarts "from scratch" here,
                // because its resume state is an OPAQUE blob produced by a background daemon whose staging just
                // misbehaved, so re-staging fresh is the only lever it has. Our resume state is the .part file we
                // wrote ourselves; it is not suspect just because one write failed. So the retry RESUMES from it
                // rather than re-downloading gigabytes. The persistent transfer-generation counter grants it once.
                if (
                    DownloadTransferPolicy.canRetryWrite(current.transferRetryCount) &&
                    recordAcceptedRetryLocked(current)
                ) {
                    Log.w(TAG, "write failure retry id=$id attempt=1 detail=$detail")
                    return FailureVerdict.RETRY
                }
                // (3b) The retry failed, or the retry budget could not be durably recorded. Do NOT dead-fail (the #132 behaviour that stranded a
                // 100%-downloaded title at "couldn't save"). Park it: it auto-retries on the next unlock / app
                // foreground. A later user resume creates a fresh generation and WorkRequest, so that explicit cycle
                // gets one new retry without process death regranting retries to this generation.
                Log.w(TAG, "write failure persisted after retry, parked id=$id detail=$detail")
                releaseActive(id, generation)
                parkForUnlock(
                    id,
                    generation,
                    "Waiting to finish saving. It will retry automatically when you unlock your device or reopen the app.",
                )
                afterSlotFreed()
                return FailureVerdict.TERMINAL
            }

            if (DownloadTransferPolicy.shouldRetry(cause, current.transferRetryCount)) {
                if (recordAcceptedRetryLocked(current)) {
                    Log.w(
                        TAG,
                        "transient transfer retry id=$id attempt=${current.transferRetryCount + 1} detail=$detail",
                    )
                    return FailureVerdict.RETRY
                }
                // Keep partial bytes and avoid an unbounded retry loop if the counter cannot be written.
                releaseActive(id, generation)
                parkForUnlock(id, generation, "Waiting to save download progress. Reopen the app to retry.")
                afterSlotFreed()
                return FailureVerdict.TERMINAL
            }

            Log.w(TAG, "transfer FAILED id=$id detail=$detail")
            releaseActive(id, generation)
            DownloadStore.updateIf(
                id = id,
                predicate = { it.transferGeneration == generation },
            ) {
                it.copy(
                    state = DownloadState.FAILED,
                    transferGeneration = null,
                    errorText = "Couldn't save this download: $detail",
                )
            }
            afterSlotFreed()
            return FailureVerdict.TERMINAL
        }
    }

    /** Only a genuine admitted I/O failure can spend this generation's durable retry budget. */
    private fun recordAcceptedRetryLocked(record: DownloadRecord): Boolean =
        DownloadStore.updateIf(
            id = record.id,
            predicate = { it == record },
            requireDurable = true,
        ) {
            it.copy(transferRetryCount = it.transferRetryCount + 1, errorText = null)
        } != null

    /** What [DownloadWorker] should do with a failure, decided by [handleTransferFailure]. */
    enum class FailureVerdict {
        /** Re-run the same WorkManager generation on its backoff. Owner waits can release the active slot. */
        RETRY,

        /** The record has reached a resting state (failed or parked); do not re-run. */
        TERMINAL,

        /** A superseded generation reported late; finish its WorkManager row without touching current state. */
        IGNORED,
    }

    /** Park a record for unlock-triggered auto-resume; resume creates a fresh generation and attempt budget. */
    private fun parkForUnlock(id: String, generation: String, message: String) {
        if (
            DownloadStore.updateIf(
                id = id,
                predicate = { it.transferGeneration == generation },
            ) {
                it.copy(
                    state = DownloadState.PAUSED,
                    transferGeneration = null,
                    errorText = message,
                )
            } == null
        ) {
            return
        }
        awaitingUnlock.add(id)
        persistAwaitingUnlock()
    }

    /**
     * Revisit parked downloads after unlock or confirmed account-owner readiness. An unavailable owner or failed
     * index commit leaves its parked ID intact. Queue draining can still start independently eligible rows.
     */
    fun retryDownloadsAwaitingUnlock() {
        synchronized(lock) {
            if (!isUserUnlocked()) return
            for (id in awaitingUnlock.toList()) {
                val record = DownloadStore.record(id)
                if (record?.state == DownloadState.DOWNLOADING) continue
                if (record == null || !DownloadTransferStatePolicy.mayResume(record.state)) {
                    if (awaitingUnlock.remove(id)) persistAwaitingUnlock()
                    continue
                }
                resumeLocked(record, debridOwnerStatus(record))
            }
            fillAvailableSlots()
        }
    }

    /** Call from IO after account readiness, once the persistence snapshot has released its own locks. */
    internal fun retryDownloadsAfterOwnerReady() {
        try {
            reconcileInFlight()
        } finally {
            retryDownloadsAwaitingUnlock()
        }
    }

    /**
     * Reconcile records that CLAIM to be downloading but have no live WorkManager work -- e.g. WorkManager exhausted
     * its retries, or the work was cancelled while the app was dead. Demote them to PAUSED (resumable); never delete,
     * the partial bytes are on disk.
     *
     * This is Apple's `reconnectInFlightDownloads`, and it is dramatically smaller: Apple must re-create its
     * background sessions, `getAllTasks`, and map opaque task identifiers back to records via a persisted
     * `taskIdentifier` plus a `taskDescription` filename fallback. WorkManager keys work by OUR OWN record id, so a
     * membership check is the whole job. Blocking on WorkManager's future, so call it OFF the main thread.
     */
    fun reconcileInFlight() {
        val context = appContext ?: return
        val inFlight = synchronized(lock) {
            DownloadStore.records.value.filter {
                it.state == DownloadState.DOWNLOADING &&
                    (
                        it.transferGeneration == null ||
                            pendingEnqueueGenerations[it.id] != it.transferGeneration
                    )
            }
        }
        if (inFlight.isEmpty()) return
        val wm = WorkManager.getInstance(context)
        for (record in inFlight) {
            val generation = record.transferGeneration
            val work = runCatching {
                wm.getWorkInfosForUniqueWork(workName(record.id)).get()
                    .map {
                        DownloadWorkSnapshot(
                            id = it.id.toString(),
                            generation = DownloadWorker.generationFromTags(it.tags),
                            isFinished = it.state.isFinished,
                        )
                    }
            }.getOrNull() ?: continue // a query failure must not demote or release a reserved slot
            if (
                generation != null &&
                DownloadReconciliationPolicy.hasLiveGeneration(generation, work)
            ) {
                // The worker claims its own slot. Reconciliation must not restore an owner-deferred reservation.
                continue
            }
            val exactWorkIds = DownloadReconciliationPolicy.cancellableWorkIds(generation, work)
            val demoted = synchronized(lock) {
                val current = DownloadStore.record(record.id)
                if (generation != null && pendingEnqueueGenerations[record.id] == generation) {
                    return@synchronized false
                }
                if (
                    current?.state != DownloadState.DOWNLOADING ||
                    current.transferGeneration != generation
                ) {
                    return@synchronized false
                }
                when (debridOwnerStatus(current)) {
                    DownloadDebridOwnerPolicy.Status.UNAVAILABLE -> {
                        if (awaitingUnlock.add(record.id)) persistAwaitingUnlock()
                        releaseSlotReservation(record.id, generation)
                        return@synchronized false
                    }
                    DownloadDebridOwnerPolicy.Status.CHANGED -> return@synchronized failChangedOwnerLocked(current)
                    DownloadDebridOwnerPolicy.Status.CURRENT -> Unit
                }
                releaseSlotReservation(record.id, generation)
                DownloadStore.updateIf(
                    id = record.id,
                    predicate = {
                        it.state == DownloadState.DOWNLOADING &&
                            it.transferGeneration == generation
                    },
                    requireDurable = record.id in awaitingUnlock,
                ) {
                    it.copy(state = DownloadState.PAUSED, transferGeneration = null)
                } != null
            }
            if (demoted) {
                exactWorkIds.forEach { workId ->
                    wm.cancelWorkById(UUID.fromString(workId))
                }
            }
        }
        synchronized(lock) { afterSlotFreed() }
    }

    // MARK: Helpers

    /**
     * True when app-private (credential-encrypted) storage is writable right now, i.e. the user has unlocked since
     * boot. The Android analogue of Apple's `isProtectedDataAvailable`.
     *
     * `isUserUnlocked` arrived in API 24 and minSdk is 26, so no version guard is needed. Both fallbacks return TRUE
     * (assume writable) rather than false: a false would park a perfectly healthy download for an unlock that already
     * happened, which is a worse failure than letting the write attempt proceed and report what actually goes wrong.
     */
    fun isUserUnlocked(): Boolean {
        val context = appContext ?: return true
        val userManager = context.getSystemService(Context.USER_SERVICE) as? UserManager ?: return true
        return userManager.isUserUnlocked
    }

    /**
     * True when a resolved playback URL is an adaptive HLS playlist (.m3u8): a single-file transfer only fetches the
     * tiny playlist, not the media segments. Cheap string check, no network.
     */
    fun isHLSPlaylistURL(url: String): Boolean = url.lowercase().substringBefore('?').endsWith(".m3u8") ||
        url.lowercase().contains(".m3u8")

    /**
     * A reasonable media extension from the URL path, defaulting to mp4 (the loopback torrent URL and many debrid
     * links carry no extension). Only used to name the local file.
     */
    private fun fileExtension(url: String): String {
        val known = setOf("mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "flv", "wmv")
        val ext = url.substringBefore('?').substringBefore('#').substringAfterLast('.', "").lowercase()
        return if (ext in known) ext else "mp4"
    }

    /** Minimal URL sanity check, standing in for Apple's `URL(string:)` guard. */
    private fun String.toHttpUrlOrNull(): String? =
        runCatching { java.net.URL(this).takeIf { it.host != null }?.let { this } }.getOrNull()

    /**
     * True when a failure is ultimately a FILE-WRITE problem (as opposed to a network/HTTP one). Apple gets this for
     * free from a single error code (`NSURLErrorCannotCreateFile`, -3000); Android has no such code, so the write
     * sites type their own failures instead.
     *
     * Deliberately does NOT treat a bare [java.io.FileNotFoundException] as a write failure, even though a failed
     * `RandomAccessFile` open throws one: `HttpURLConnection.getInputStream()` ALSO throws it for a 404, so matching
     * on it would classify a dead link as a write problem and park it for unlock FOREVER instead of failing honestly.
     * [DownloadWorker] wraps its genuine write sites in [DownloadWriteException] precisely so the distinction is made
     * where the code knows what it was doing, rather than guessed from an exception type that means both things.
     */
    private fun isWriteFailure(error: Throwable): Boolean {
        var cursor: Throwable? = error
        while (cursor != null) {
            if (cursor is DownloadWriteException) return true
            if (cursor is android.system.ErrnoException) return true
            cursor = cursor.cause
        }
        return false
    }

    /**
     * True when a failure is ultimately an out-of-space condition (POSIX ENOSPC), at the top level or as an
     * underlying cause. A write failure backed by ENOSPC really is a full volume, so it must stay a hard failure (the
     * user has to free space) instead of being parked for retry: parking would re-download gigabytes and fail again
     * at write on every unlock, never succeeding. Keeps Apple's "genuine out-of-space keeps failing" invariant.
     */
    fun isOutOfSpace(error: Throwable): Boolean {
        var cursor: Throwable? = error
        while (cursor != null) {
            // Our own preflight verdict. Structural, not message-matched: this exception carries a HUMAN message
            // ("Not enough storage...") with no errno text in it, so a text-only check would miss it, drop it into
            // the write-failure ladder, and PARK a genuinely full volume for retry forever. That is precisely the
            // failure the "genuine out-of-space must still fail honestly" invariant exists to prevent.
            if (cursor is DownloadOutOfSpaceException) return true
            if (cursor is android.system.ErrnoException && cursor.errno == android.system.OsConstants.ENOSPC) return true
            val message = cursor.message.orEmpty()
            // Java's FileOutputStream does not throw ErrnoException; it wraps the errno into an IOException message
            // ("write failed: ENOSPC (No space left on device)"), so the text is the only signal available there.
            if (message.contains("ENOSPC") || message.contains("No space left on device", ignoreCase = true)) return true
            cursor = cursor.cause
        }
        return false
    }

    /**
     * A compact, self-diagnosing cause for a failed download, mirroring Apple's `downloadFailureDetail`: it digs PAST
     * the top-level exception into its underlying cause so a write failure is legible from a screenshot alone instead
     * of an opaque class name.
     */
    fun failureDetail(error: Throwable): String {
        val parts = mutableListOf<String>()
        var cursor: Throwable? = error
        var depth = 0
        while (cursor != null && depth < 4) {
            val label = cursor.javaClass.simpleName
            val message = cursor.message?.takeIf { it.isNotBlank() }
            parts.add(if (message != null) "$label: $message" else label)
            if (cursor is android.system.ErrnoException) {
                parts.add("errno=${android.system.OsConstants.errnoName(cursor.errno) ?: cursor.errno}")
            }
            cursor = cursor.cause
            depth++
        }
        return parts.joinToString(" | ")
    }
}

internal enum class DownloadTransferAdmission { AUTHORIZED, RETRY, REJECTED }

internal object DownloadDebridOwnerPolicy {
    data class Owner(val identity: String, val generation: Long)
    enum class Status { CURRENT, CHANGED, UNAVAILABLE }

    /**
     * Ownerless rows are compatible pre-owner-schema or direct records and need no credential read.
     * A bound or partially bound row can be rejected only after a confirmed owner observation.
     */
    fun status(
        expectedIdentity: String?,
        expectedGeneration: Long?,
        readCurrent: () -> Owner?,
    ): Status {
        if (expectedIdentity == null && expectedGeneration == null) return Status.CURRENT
        val current = readCurrent() ?: return Status.UNAVAILABLE
        return if (current.identity == expectedIdentity && current.generation == expectedGeneration) {
            Status.CURRENT
        } else {
            Status.CHANGED
        }
    }

    fun isCurrent(expectedIdentity: String?, expectedGeneration: Long?, current: Owner?): Boolean =
        status(expectedIdentity, expectedGeneration) { current } == Status.CURRENT
}

internal sealed interface DownloadTransferClaimDecision {
    data class Claimed(val state: DownloadState) : DownloadTransferClaimDecision
    data object OwnerChanged : DownloadTransferClaimDecision
    data object OwnerUnavailable : DownloadTransferClaimDecision
    data object Rejected : DownloadTransferClaimDecision
}

/** Evaluate one fresh owner observation only after validating the exact transfer generation and state. */
internal object DownloadTransferClaimPolicy {
    fun decide(
        record: DownloadRecord,
        requestedGeneration: String,
        readOwnerStatus: (DownloadRecord) -> DownloadDebridOwnerPolicy.Status,
    ): DownloadTransferClaimDecision {
        val state = DownloadTransferStatePolicy.claim(
            state = record.state,
            recordGeneration = record.transferGeneration,
            requestedGeneration = requestedGeneration,
        ) ?: return DownloadTransferClaimDecision.Rejected
        return when (readOwnerStatus(record)) {
            DownloadDebridOwnerPolicy.Status.CURRENT -> DownloadTransferClaimDecision.Claimed(state)
            DownloadDebridOwnerPolicy.Status.CHANGED -> DownloadTransferClaimDecision.OwnerChanged
            DownloadDebridOwnerPolicy.Status.UNAVAILABLE -> DownloadTransferClaimDecision.OwnerUnavailable
        }
    }
}

/**
 * A file-write failure raised by [DownloadWorker], so [DownloadManager.handleTransferFailure] can tell a write
 * problem (park / self-heal territory, the #132 path) from a network problem (fail honestly) WITHOUT string-matching
 * a generic [java.io.IOException]. Apple distinguishes these by error code; Kotlin has no such code, so the worker
 * types the failure at the point it knows what it was doing.
 */
class DownloadWriteException(message: String, cause: Throwable?) : java.io.IOException(message, cause)

/**
 * A genuine out-of-space verdict raised by the worker's own preflight (a declared Content-Length the volume cannot
 * hold), as opposed to one the kernel reported via ENOSPC.
 *
 * It is a distinct TYPE rather than a [DownloadWriteException] with a telling message because
 * [DownloadManager.isOutOfSpace] must recognise it BEFORE the write ladder does, and it must do so structurally: this
 * failure's message is human copy for the user ("Not enough storage..."), so an errno text match would not catch it,
 * and it would be parked for unlock retry forever instead of failing honestly. Out-of-space is the one condition the
 * park ladder must never swallow: retrying re-downloads gigabytes and fails at exactly the same byte every time.
 */
class DownloadOutOfSpaceException(message: String) : java.io.IOException(message)
