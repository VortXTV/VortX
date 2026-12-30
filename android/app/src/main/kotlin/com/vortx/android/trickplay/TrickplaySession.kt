package com.vortx.android.trickplay

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.SystemClock
import android.util.Log
import com.vortx.android.VortXApplication
import com.vortx.android.moat.MoatConsent
import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import java.io.File
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.PreviewDensity
import com.vortx.android.player.PreviewShield
import com.vortx.android.sources.TrackViewer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap

/**
 * Only this load's captures enter a contribution. Exact local replays and approximate timed
 * community hints are read-only inputs to a scrub, with separate identities and permissions.
 */
class TrickplaySession internal constructor(
    context: Context,
    owner: PlaybackOwnerToken?,
    viewer: TrackViewer?,
) {

    private val context: Context = context.applicationContext

    /**
     * Internal scope, NOT one borrowed from composition, and that is load-bearing. The teardown flush is
     * fired from the player's `onDispose`, i.e. exactly when the player is leaving composition: launching
     * it into a `rememberCoroutineScope()` would cancel the upload the instant it started, silently
     * destroying the final (fullest) set of every session. A SupervisorJob on IO keeps a push alive past
     * teardown, the same reason [com.vortx.android.integrations.ScrobbleService] owns its own scope so its
     * `stop` still completes after the player is gone. Apple solves the identical problem with
     * `Task.detached`.
     */
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val publication = TrickplayPublication<CommunityTrickplay.Sheet>()
    private var savedFrames: Lazy<SavedScrubFrames?>? = null
    private var readControl: CommunityTrickplayRequestControl? = null
    private var sourceOwner: TrickplayPublication.SourceClaim? = null

    /** Orders frame admission and the final snapshot by call time, and closes admission at teardown. */
    private val admissionQueue = TrickplayAdmissionQueue(scope)

    private val localCache = LocalTrickplayFrameCache()
    private val decoder = Mutex()
    // A long scrub through a sparse interval can select the same JPEG on every gesture tick.
    private var decodedFrame: Pair<ByteArray, Bitmap>? = null
    @Volatile private var stopped = false
    @Volatile private var intervalSeconds = CAPTURE_INTERVAL_S

    internal fun setDensity(density: PreviewDensity) {
        if (density != PreviewDensity.OFF) intervalSeconds = density.everyMs / 1_000.0
    }

    /** A deliberate opt-out cancels even a pending final contribution. */
    internal fun stop() {
        if (stopped) return
        stopped = true
        revokeContributionConsent()
        readObserver.close()
        sharingObserver?.close()
    }

    /** Refreshes a stationary scrub after a local frame becomes available. */
    private val previewRevisionState = MutableStateFlow(0L)
    val previewRevision: StateFlow<Long> = previewRevisionState.asStateFlow()
    private fun previewChanged() { previewRevisionState.update { it + 1L } }

    /** Identity of the title currently keyed. Guarded by [publication]'s monitor. */
    private var contentKey: String? = null
    private var imdbId: String? = null
    private var season: Int? = null
    private var episode: Int? = null
    private var durationBucket: Int = 0
    private var srcHeight: Int = 0

    // Without an equivalent-release read, only the server can decide which contribution is fuller.
    private val existingFrameCount = 0

    /** Raw JPEG frames captured THIS session, the time-ordered build input for the sprite sheet. */
    private val frames = mutableListOf<CommunityTrickplay.CapturedFrame>()

    /** Monotonic revision of the retained frame content, including same-count replacement after the cap. */
    private var retainedRevision: Long = 0L

    /** Owns one active upload and one exact deferred teardown snapshot. */
    private val uploadCoordinator = TrickplayUploadCoordinator()
    private var deferredUpload: PendingUpload? = null

    /**
     * [SystemClock.elapsedRealtime] ms of the last progressive push; 0 = none yet. MONOTONIC (not wall
     * clock) so a clock change can neither wedge nor fast-forward the gate, exactly as Apple uses
     * `DispatchTime.now().uptimeNanoseconds` rather than a `Date`.
     */
    private var lastUploadUptimeMs: Long = 0L

    /** One original-source lookup shared by later duration buckets, never a per-clock-tick request. */
    private val resolution = TrickplayResolution(publication)

    /** Invalidates every contribution admitted before an opt-out, even if the viewer opts back in later. */
    private val consentGate = TrickplayConsentGate()
    private val mountGeneration = consentGate.admit()
    private val profileId = viewer?.profileId
    private val sharing = viewer?.takeIf { it.epoch === owner }?.let { PreviewSharing(context, it) }
    private val permissions = TrickplayPermissions(
        local = { !stopped && owner?.isActive == true && sharing?.retained() == true },
        read = { CommunityTrickplay.isEnabled(context) },
        upload = { sharing?.enabled() == true && CommunityTrickplay.available() && MoatConsent.contributeAndConsume(context) },
    )
    private val activeRequests = ConcurrentHashMap.newKeySet<CommunityTrickplayRequestControl>()
    private val reads = ConcurrentHashMap.newKeySet<CommunityTrickplayRequestControl>()
    private val sharingObserver = sharing?.observeWithdrawal {
        permissions.revokeUpload()
        revokeContributionConsent()
    }

    private val readObserver = CommunityTrickplay.observeEnabled(context) { enabled ->
        if (!enabled) {
            permissions.revokeRead()
            revokeContributionConsent()
        }
    }

    private val observerDrain = TrickplayObserverDrain {
        readObserver.close()
        sharingObserver?.close()
    }

    private fun contributionIsCurrent(generation: Long): Boolean =
        consentGate.permits(generation) && permissions.canUpload()

    /** Withdraw only the affected work. Local seeking and the other permission stay independent. */
    private fun revokeContributionConsent() {
        val revokedRequests = publication.withState {
            if (!permissions.canUpload()) {
                consentGate.revoke()
                frames.clear()
                deferredUpload = null
                uploadCoordinator.revokeAdmissions()
            }
            if (!permissions.canRead()) publication.discardSheet()
            if (!permissions.local()) {
                publication.invalidate()
                resetRetainedState()
                sourceOwner = null
                resolution.reset()
            }
            previewChanged()
            // Concurrent job-finally removals may shrink this CHM view after a size probe.
            // Iterate its weakly consistent iterator directly; Collection.toList's singleton
            // shortcut can otherwise call next() on an already-empty view.
            val requestsToRevoke = buildList {
                val requests = activeRequests.iterator()
                while (requests.hasNext()) add(requests.next())
            }.filterNot { it.isActive() }
            // Snapshot before a cancelled job can deregister itself. The remaining local work
            // belongs to this player until its original owner retires.
            if (!permissions.local()) scope.coroutineContext.cancelChildren()
            requestsToRevoke
        }
        // Disconnect only the captured old set, never a request registered after re-enabling.
        revokedRequests.forEach(CommunityTrickplayRequestControl::cancel)
    }

    /** Called under the publication monitor; retainedRevision stays monotonic across resets. */
    private fun resetRetainedState() {
        savedFrames = null
        readControl = null
        contentKey = null
        imdbId = null
        season = null
        episode = null
        durationBucket = 0
        srcHeight = 0
        localCache.clear()
        decodedFrame = null
        frames.clear()
        lastUploadUptimeMs = 0L
    }

    private fun resolutionControl(source: TrickplayPublication.SourceClaim): CommunityTrickplayRequestControl? =
        publication.withState {
            if (publication.captureSource() !== source || !permissions.canUpload()) {
                null
            } else {
                CommunityTrickplayRequestControl(permissions::canUpload).also { activeRequests += it; reads += it }
            }
        }

    /** Bind before the first capture, including renderers whose current HDR surface cannot be sampled. */
    internal fun attach(playable: Playable, durationMs: Long) {
        if (!permissions.local() || playable.privateSession != null || playable.isLive || playable.isTrailer ||
            playable.communityJsTransport || !playable.providerIsCurrent()) return
        val ref = playable.mediaRef
        val seconds = durationMs / 1_000.0
        val video = verifiedPreviewVideo(playable, profileId)
        // On disagreement only session memory is available. Never publish a title first and
        // attempt to withdraw it after recording can already admit a contribution.
        configure(ref.takeIf { video != null }, seconds)
        if (video == null || ref == null || sharing == null) return
        val metadata = playable.subtitleMetadata
        val local = if (metadata.videoHash == null) null else sharing.replayBinding()?.let { viewer ->
            lazy { SavedScrubFrames.forReplay(File(context.cacheDir, "vortx-scrub-v1"), viewer, video, durationMs, metadata) }
        }
        val hintKey = if (playable.downloadedPlaybackAdmission == null && ref.imdb != null)
            CommunityTrickplay.contentKey(ref.imdb, ref.season, ref.episode, seconds) else null
        publication.withState {
            val request = publication.snapshot()?.request ?: return@withState
            if (!permissions.local() || !publication.isCurrent(request)) return@withState
            savedFrames = local
            if (hintKey != null) publication.bind(request, hintKey)
        }
        // Warm the bounded disk index once off the UI thread, before the first scrub or capture.
        if (local != null) scope.launch {
            if (permissions.local() && publication.withState { savedFrames === local }) local.value
        }
    }

    /** Bind an opaque local publication. Readiness never resolves a title or requests a sheet. */
    private fun configure(mediaRef: MediaRef?, durationSeconds: Double) {
        if (!permissions.local()) return
        if (!durationSeconds.isFinite() || durationSeconds <= 0.0) return
        val ref = mediaRef ?: MediaRef(isSeries = false)
        publication.withState {
            if (!permissions.local()) return@withState
            val request = publication.configure(
                identity = TrickplayPublication.SourceIdentity(
                    isSeries = ref.isSeries,
                    imdb = ref.imdb?.takeIf { it.startsWith("tt") },
                    tmdb = ref.tmdb,
                    season = ref.season,
                    episode = ref.episode,
                ),
                generation = mountGeneration,
                bucket = CommunityTrickplay.durationBucket(durationSeconds),
            ) ?: return@withState
            resetRetainedState()
            sourceOwner = request.source
            publication.bind(request, "local")
            previewChanged()
        }
    }

    /** Resolve only after the opted-in capture set reaches the minimum upload coverage. */
    private suspend fun prepareContribution(request: TrickplayPublication.Request) {
        if (!contributionIsCurrent(request.source.consentGeneration)) return
        val ref = request.source.identity
        if (ref.isSeries && ((ref.season ?: -1) < 0 || (ref.episode ?: 0) <= 0) ||
            !ref.isSeries && (ref.season != null || ref.episode != null)) return
        val count = publication.withState {
            if (contentKey == null && publication.isCurrent(request)) frames.size + 1 else 0
        }
        if (count < 2 || request.durationBucket <= 0 ||
            !CommunityTrickplay.uploadCanStore(count, intervalSeconds, request.durationBucket)) return
        val tt = ref.imdb ?: resolveTt(ref, request) ?: return
        val key = CommunityTrickplay.contentKey(tt, ref.season, ref.episode, request.durationBucket.toDouble()) ?: return
        publication.withState {
            if (!publication.isCurrent(request) || !contributionIsCurrent(request.source.consentGeneration))
                return@withState
            contentKey = key
            imdbId = tt
            season = ref.season
            episode = ref.episode
            durationBucket = request.durationBucket
        }
    }

    /**
     * The tt id for a tmdb-keyed ref, or null. Checks the process-wide cache first (no network), then
     * mints at most ONE lookup per source/consent admission. A newer duration request awaits that same
     * result rather than being stranded when the old request loses its final publication claim. Misses
     * remain settled for that source, like Apple's `communityResolveTriedFor`.
     */
    private suspend fun resolveTt(ref: TrickplayPublication.SourceIdentity, request: TrickplayPublication.Request): String? {
        val tmdb = ref.tmdb ?: return null
        val rawId = "tmdb:$tmdb"
        CommunityTrickplay.cachedImdbId(rawId)?.let { return it }
        val admission = resolution.admit(request) ?: return null
        if (!admission.startsLookup) return admission.lookup.result.await()
        var resolved: String? = null
        val requestControl = resolutionControl(admission.lookup.source)
        try {
            if (requestControl != null) {
                resolved = CommunityTrickplay.resolveImdbId(context, rawId, ref.isSeries, requestControl)
                    ?.takeIf { requestControl.isActive() }
            }
            if (resolved == null) Log.d(TAG, "tmdb->imdb resolve FAILED for $rawId (session contributes nothing)")
            return resolved
        } finally {
            requestControl?.let { activeRequests -= it; reads -= it }
            // Completes even if the winning lookup was cancelled. Waiters retain their own original
            // request/source claim and must pass it after this suspension before binding any key.
            admission.lookup.result.complete(resolved)
        }
    }

    private fun readAllowed(): Boolean {
        if (!permissions.canRead()) return false
        val network = (context as? VortXApplication)?.networkUse?.state?.value ?: return false
        return network.online
    }

    /** Bounded prefetch after presentation. Dragging never starts a request or resolves an ID. */
    internal fun beginCommunityPreview(
        shield: PreviewShield, budget: CommunityPreviewBudget, mounted: () -> Boolean,
    ): AutoCloseable? {
        if (!shield.permitsCommunity || !readAllowed()) return null
        val expected = publication.snapshot() ?: return null
        if (expected.key == "local" || expected.sheet != null) return null
        val start = SystemClock.elapsedRealtime()
        val control = CommunityTrickplayRequestControl {
            SystemClock.elapsedRealtime() - start < 10_000 && mounted() &&
                publication.isCurrent(expected) && readAllowed()
        }
        val admitted = publication.withState {
            if (!control.isActive() || readControl != null || !budget.admit(expected.key)) return@withState false
            readControl = control
            activeRequests += control
            true
        }
        if (!admitted) return null
        scope.launch {
            try {
                val sheet = CommunityTrickplay.fetch(expected.key, control)
                publication.withState {
                    if (readControl !== control || !control.isActive()) return@withState
                    budget.settle(expected.key)
                    if (sheet != null && publication.publish(expected.request, expected.key, sheet)) previewChanged()
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // An optional preview must not interrupt playback.
            } finally {
                publication.withState { if (readControl === control) readControl = null }
                activeRequests -= control
            }
        }
        return AutoCloseable {
            publication.withState { if (readControl === control) readControl = null }
            control.cancel()
        }
    }

    private fun validFrameSize(jpeg: ByteArray): Boolean {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size, bounds)
        return bounds.outWidth in 1..480 && bounds.outHeight in 1..480 && bounds.outMimeType == "image/jpeg"
    }

    /** Skip another surface copy when this precise file and instant were already saved. */
    internal suspend fun hasSavedCapture(positionMs: Long, shield: PreviewShield, density: PreviewDensity): Boolean {
        val expected = publication.snapshot() ?: return false
        if (!permissions.local()) return false
        val existing = localCache.previewAt(positionMs, shield, shield.duration, density)
        if (existing != null && kotlin.math.abs(positionMs - existing.timeMs) <= 1_000L) return publication.isCurrent(expected)
        val saved = publication.withState { savedFrames } ?: return false
        return withContext(Dispatchers.IO) {
            if (!permissions.local() || !publication.isCurrent(expected)) return@withContext false
            val bytes = saved.value?.read(positionMs, shield, shield.duration, density, sameInstant = true)
            bytes != null && validFrameSize(bytes) && permissions.local() && publication.isCurrent(expected)
        }
    }

    internal class PreviewBitmap(val bitmap: Bitmap, val localTimeMs: Long?)

    internal suspend fun loadPreviewAt(
        targetMs: Long, shield: PreviewShield, playedMs: Long, density: PreviewDensity,
    ): PreviewBitmap? = withContext(Dispatchers.Default) {
        val expected = publication.snapshot() ?: return@withContext null
        fun current() = permissions.local() && publication.isCurrent(expected)
        decoder.withLock {
            currentCoroutineContext().ensureActive()
            if (!current()) return@withLock null
            val saved = publication.withState { savedFrames?.takeIf { publication.isCurrent(expected) } }
            val memory = localCache.previewAt(targetMs, shield, playedMs, density)
            val closer = if (saved == null || memory?.timeMs == targetMs) null else withContext(Dispatchers.IO) {
                saved.value?.readFrame(targetMs, shield, playedMs, density, closerThan = memory?.timeMs)
            }
            if (!current()) return@withLock null
            fun decode(jpeg: ByteArray?): Bitmap? {
                jpeg ?: return null
                publication.withState { decodedFrame }?.let { (previous, bitmap) ->
                    if (previous.contentEquals(jpeg)) return bitmap
                }
                if (!validFrameSize(jpeg)) return null
                val bitmap = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size) ?: return null
                publication.withState { if (publication.isCurrent(expected)) decodedFrame = jpeg to bitmap }
                return bitmap
            }
            fun localFrame(frame: LocalTrickplayFrameCache.Frame?) = frame?.let {
                decode(it.jpeg)?.let { bitmap -> PreviewBitmap(bitmap, frame.timeMs) }
            }
            val local = localFrame(closer) ?: localFrame(memory)
            if (local != null) return@withLock local.takeIf { current() }
            val sheet = expected.sheet ?: return@withLock null
            if (!permissions.canRead()) return@withLock null
            val bitmap = sheet.crop(targetMs, shield)
            currentCoroutineContext().ensureActive()
            bitmap?.takeIf { current() && permissions.canRead() }?.let { PreviewBitmap(it, null) }
        }
    }

    /**
     * Record one captured frame and, if the gates allow, push the set. [jpeg] is the raw encoded frame
     * from `PlayerEngine.captureFrameJpeg`; [timeSeconds] is the playhead it was grabbed at.
     *
     * The near-black guard runs FIRST and is the safety valve for the one thing that cannot be verified
     * without a device (see `MpvPlayer.captureFrameJpeg`): if surface-direct `hwdec=mediacodec` yields
     * unrendered frames, they are dropped HERE and never reach the shared pool. Failing closed matters
     * more than usual because this pool is READ BY APPLE AND WEB CLIENTS TOO: uploading black tiles would
     * not just waste a POST, it would poison other platforms' previews for that title.
     */
    fun recordFrame(jpeg: ByteArray, timeSeconds: Double, videoHeight: Int) {
        if (!permissions.local()) return
        if (jpeg.size !in 1..LocalTrickplayFrameCache.MAX_FRAME_BYTES ||
            !timeSeconds.isFinite() || timeSeconds < 0.0) return
        val timeMs = kotlin.math.round(timeSeconds * 1_000.0).toLong()
        val request = publication.withState { publication.snapshot()?.request } ?: return
        val source = request.source
        admissionQueue.enqueue {
            if (!permissions.local()) return@enqueue
            if (!keepFrame(jpeg, timeSeconds)) return@enqueue
            val saved = publication.withState {
                if (!publication.isCurrent(request) || !permissions.local() || !localCache.store(timeMs, jpeg))
                    return@withState null
                previewChanged()
                savedFrames
            }
            saved?.value?.save(timeMs, jpeg) { permissions.local() && publication.isCurrent(request) }
            if (source.identity.imdb == null && source.identity.tmdb == null) return@enqueue
            if (!contributionIsCurrent(source.consentGeneration)) return@enqueue
            prepareContribution(request)
            val push = publication.withState {
                if (!publication.isCurrent(source) || sourceOwner !== source ||
                    !contributionIsCurrent(source.consentGeneration)
                ) return@withState null
                // Remember the source height HERE rather than reading it off the engine at teardown: the
                // engine is being released around then, and a property read against a destroyed native mpv
                // handle is a segfault, which no runCatching can save. A frame we hold is proof the engine
                // was alive and rendering when this height was read.
                if (videoHeight > 0) srcHeight = videoHeight
                // Keep a bounded sample across the whole observed timeline. Once full, every later
                // capture is admitted and the most temporally redundant interior frame is evicted, so
                // long titles retain both their opening and current endpoint instead of freezing at the
                // first 100 minutes.
                val candidates = frames + CommunityTrickplay.CapturedFrame(time = timeSeconds, jpeg = jpeg)
                val retained = TrickplayTimeline.retainedIndices(candidates.map { it.time }, MAX_SESSION_FRAMES)
                val nextFrames = retained.map { candidates[it] }
                if (sameRetainedContent(frames, nextFrames)) null else {
                    frames.clear()
                    frames += nextFrames
                    retainedRevision += 1L
                    uploadDecision(progressive = true, source = source)
                }
            }
            push?.let(::launchUpload)
        }
    }

    /**
     * Whether a captured frame is real video rather than an unrendered black grab. Ports Apple's
     * `decodeCapturedFrame` verdict, including its SIZE-BASED OVERRIDE: a real detailed frame
     * JPEG-compresses to tens of KB while a truly black one compresses to ~2-4 KB, so a frame at or above
     * [NON_BLACK_BYTE_FLOOR] is definitely real no matter what the pixel sampler reads, and we only drop
     * when BOTH the sampler says black AND the encoded size is small. Apple learned that the hard way:
     * an over-eager sampler silently discarded every frame on a tester's device.
     *
     * Runs the decode off the main thread. Logs every frame's fate so a silent pool stays traceable from
     * `adb logcat -s trickplay` alone, matching the Apple probe.
     */
    private suspend fun keepFrame(jpeg: ByteArray, timeSeconds: Double): Boolean = withContext(Dispatchers.Default) {
        if (!validFrameSize(jpeg)) return@withContext false
        val bigEnoughToBeReal = jpeg.size >= NON_BLACK_BYTE_FLOOR
        val samplerBlack = if (bigEnoughToBeReal) false else isBlackJpeg(jpeg)
        val kept = bigEnoughToBeReal || !samplerBlack
        Log.d(TAG, "frame at ${timeSeconds.toInt()}s bytes=${jpeg.size} samplerBlack=$samplerBlack kept=$kept")
        kept
    }

    /**
     * Samples five points and calls the frame black when four or more are near-black, the same shape and
     * thresholds as Apple's `isBlackImage`. Android needs no format guard: [Bitmap.getPixel] normalises
     * whatever the decoder produced to sRGB ARGB_8888, so the raw-buffer striding hazard that made Apple's
     * sampler misfire on 10-bit/HDR frames does not exist here. Any decode failure returns false (NOT
     * black), so a frame is never discarded on a format we could not read.
     */
    private fun isBlackJpeg(jpeg: ByteArray): Boolean {
        val bmp = runCatching { BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size) }.getOrNull() ?: return false
        try {
            val w = bmp.width
            val h = bmp.height
            if (w <= 0 || h <= 0) return false
            val points = listOf(
                w / 4 to h / 4, 3 * w / 4 to h / 4, w / 2 to h / 2,
                w / 4 to 3 * h / 4, 3 * w / 4 to 3 * h / 4,
            )
            val blackCount = points.count { (x, y) ->
                val p = bmp.getPixel(x.coerceIn(0, w - 1), y.coerceIn(0, h - 1))
                ((p shr 16) and 0xFF) < BLACK_THRESHOLD &&
                    ((p shr 8) and 0xFF) < BLACK_THRESHOLD &&
                    (p and 0xFF) < BLACK_THRESHOLD
            }
            return blackCount >= 4
        } finally {
            bmp.recycle()
        }
    }

    private fun sameRetainedContent(
        first: List<CommunityTrickplay.CapturedFrame>,
        second: List<CommunityTrickplay.CapturedFrame>,
    ): Boolean = first.size == second.size && first.indices.all { index ->
        first[index].time == second[index].time && first[index].jpeg.contentEquals(second[index].jpeg)
    }

    internal fun cancelReads() {
        reads.forEach(CommunityTrickplayRequestControl::cancel)
    }

    /**
     * Teardown flush: send the FULL session set if it grew since the last progressive push. Called when the
     * player leaves composition. Apple pushes progressively DURING playback precisely because a teardown
     * may never fire (movie ends, sleep, auto-advance, or the process is killed), so this is the backstop,
     * not the primary path.
     *
     * Takes NO engine argument on purpose: it is called while the player is being torn down, so it must not
     * touch the engine at all (the source height is already banked by [recordFrame]). Never throttled --
     * this is the last chance to store the fullest set.
     */
    fun finishAndFlush() {
        val teardown = publication.withState {
            val source = publication.close()
            localCache.clear()
            decodedFrame = null
            previewChanged()
            admissionQueue.closeAndEnqueue {
                val push = publication.withState {
                    source?.let { uploadDecision(progressive = false, source = it) }
                }
                push?.let(::launchUpload)
            }
        } ?: return
        observerDrain.seal(teardown)
        publication.withState { readControl }?.cancel()
        cancelReads()
    }

    /**
     * Evaluate every upload gate and return the push to make, or null. MUST hold the publication monitor.
     * Each clause is named so the probe below reports exactly WHY a tick did or did not upload, which is
     * how an empty pool gets diagnosed from a log instead of a guess. Mirrors Apple's
     * `maybeUploadProgressively` / `finishAndUploadIfNeeded`, which share these gates.
     */
    private fun uploadDecision(progressive: Boolean, source: TrickplayPublication.SourceClaim): PendingUpload? {
        val generation = source.consentGeneration
        if (!publication.isCurrent(source) || sourceOwner !== source || !contributionIsCurrent(generation)) return null
        val key = contentKey
        val imdb = imdbId
        val now = SystemClock.elapsedRealtime()
        val hasKey = key != null && imdb != null
        // Keep-fuller: never spend a POST that could not improve on the stored set.
        val beatsStored = frames.size > existingFrameCount
        val deliveredRevision = key?.let(uploadCoordinator::deliveredRevision) ?: 0L
        val hasNewCoverage = retainedRevision > deliveredRevision
        // The sheet builder floors at 2 tiles (buildAndUpload's `while budget >= 2`), so a lone frame is
        // structurally unbuildable and admitting it only reproduces a noisy sorted=1 failure.
        val enoughToBuild = frames.size >= 2
        // Progressive pushes are throttled; a teardown flush is the last chance and is never throttled.
        val throttleElapsed = !progressive || lastUploadUptimeMs == 0L ||
            now - lastUploadUptimeMs >= MIN_UPLOAD_INTERVAL_MS
        // Predict the Worker's coverage verdict so a doomed POST is skipped rather than sent and rejected.
        // Fails OPEN on an unknown bucket, so this only skips uploads we can positively call dead.
        val coverageReady = CommunityTrickplay.uploadCanStore(frames.size, intervalSeconds, durationBucket)
        val admission = if (key != null && imdb != null) {
            uploadCoordinator.request(
                key = key,
                kind = if (progressive) {
                    TrickplayUploadCoordinator.Kind.PROGRESSIVE
                } else {
                    TrickplayUploadCoordinator.Kind.FINAL
                },
                retainedRevision = retainedRevision,
                frameCount = frames.size,
                existingFrameCount = existingFrameCount,
                coverageReady = coverageReady,
                throttleReady = throttleElapsed,
            )
        } else null
        val willUpload = admission != null
        Log.d(
            TAG,
            "upload-gate(${if (progressive) "progressive" else "teardown"}) frames=${frames.size} " +
                "existing=$existingFrameCount revision=$retainedRevision delivered=$deliveredRevision hasKey=$hasKey " +
                "imdb=${imdb ?: "nil"} beatsStored=$beatsStored hasNewCoverage=$hasNewCoverage " +
                "enoughToBuild=$enoughToBuild throttleElapsed=$throttleElapsed coverageReady=$coverageReady " +
                "inFlight=${uploadCoordinator.inFlight != null} finalRejected=${key?.let(uploadCoordinator::isFinalRejected) == true} " +
                "-> ${if (willUpload) "UPLOAD" else "skip"}",
        )
        if (admission == null || key == null || imdb == null) return null
        val pending = PendingUpload(
            claim = admission.claim,
            revision = retainedRevision,
            key = key,
            imdb = imdb,
            season = season,
            episode = episode,
            durationBucket = durationBucket,
            srcHeight = srcHeight,
            interval = intervalSeconds,
            frames = frames.toList(),
            consentGeneration = generation,
        )
        return when (admission) {
            is TrickplayUploadCoordinator.Admission.Start -> {
                lastUploadUptimeMs = now
                pending
            }
            is TrickplayUploadCoordinator.Admission.Deferred -> {
                deferredUpload = pending
                Log.d(TAG, "upload deferred key=$key revision=$retainedRevision frames=${frames.size}")
                null
            }
        }
    }

    private fun launchUpload(push: PendingUpload) {
        observerDrain.trackUpload(scope.launch { pushUpload(push) })
    }

    /** Build + POST off the main thread. The coordinator latch is cleared from finally for every exit. */
    private suspend fun pushUpload(push: PendingUpload) {
        Log.d(
            TAG,
            "pushUpload FIRING key=${push.key} imdb=${push.imdb} revision=${push.revision} frames=${push.frames.size}",
        )
        var outcome: CommunityTrickplay.UploadOutcome = CommunityTrickplay.UploadOutcome.Failed
        val requestControl = publication.withState {
            if (!contributionIsCurrent(push.consentGeneration) || uploadCoordinator.inFlight != push.claim) {
                null
            } else {
                CommunityTrickplayRequestControl { contributionIsCurrent(push.consentGeneration) }
                    .also { activeRequests += it }
            }
        }
        try {
            if (requestControl == null || !contributionIsCurrent(push.consentGeneration)) return
            outcome = CommunityTrickplay.buildAndUpload(
                key = push.key,
                imdbId = push.imdb,
                season = push.season,
                episode = push.episode,
                durationBucket = push.durationBucket,
                srcHeight = push.srcHeight,
                intervalS = push.interval,
                frames = push.frames,
                canContribute = { contributionIsCurrent(push.consentGeneration) },
                requestControl = requestControl,
            )
            if (!requestControl.isActive()) return
            // Honest result labels: a 200 the Worker consciously declined is "rejected(reason)", NOT "failed".
            val label = when (outcome) {
                is CommunityTrickplay.UploadOutcome.Stored -> "stored"
                is CommunityTrickplay.UploadOutcome.Rejected -> "rejected(${outcome.reason})"
                is CommunityTrickplay.UploadOutcome.Failed -> "failed"
            }
            Log.d(TAG, "upload key=${push.key} revision=${push.revision} frames=${push.frames.size} -> $label")
        } catch (failure: CancellationException) {
            throw failure
        } catch (failure: Exception) {
            Log.d(TAG, "upload key=${push.key} revision=${push.revision} -> failed(${failure.javaClass.simpleName})")
        } finally {
            requestControl?.let { activeRequests -= it }
            completeAndLaunchNextUpload(
                complete = {
                    publication.withState {
                        if (!contributionIsCurrent(push.consentGeneration)) {
                            if (uploadCoordinator.inFlight == push.claim) {
                                deferredUpload = null
                                uploadCoordinator.revokeAdmissions()
                            }
                            return@withState null
                        }
                        val policyOutcome = when (outcome) {
                            is CommunityTrickplay.UploadOutcome.Stored -> TrickplayUploadCoordinator.Outcome.STORED
                            is CommunityTrickplay.UploadOutcome.Rejected -> TrickplayUploadCoordinator.Outcome.REJECTED
                            is CommunityTrickplay.UploadOutcome.Failed -> TrickplayUploadCoordinator.Outcome.FAILED
                        }
                        val completion = uploadCoordinator.complete(push.claim, policyOutcome)
                        if (!completion.applied) return@withState null
                        val deferred = deferredUpload
                        deferredUpload = null
                        completion.nextClaim?.let { nextClaim -> deferred?.takeIf { it.claim == nextClaim } }
                    }
                },
                launchNext = { next ->
                    if (contributionIsCurrent(next.consentGeneration)) {
                        Log.d(
                            TAG,
                            "upload draining deferred final key=${next.key} revision=${next.revision} " +
                                "frames=${next.frames.size}",
                        )
                        launchUpload(next)
                    }
                },
            )
        }
    }

    /** The immutable snapshot handed to a push, so the build never races the live [frames] buffer. */
    private data class PendingUpload(
        val claim: TrickplayUploadCoordinator.Claim,
        val revision: Long,
        val key: String,
        val imdb: String,
        val season: Int?,
        val episode: Int?,
        val durationBucket: Int,
        val srcHeight: Int,
        val interval: Double,
        val frames: List<CommunityTrickplay.CapturedFrame>,
        val consentGeneration: Long,
    )

    companion object {
        private const val TAG = "trickplay"

        /**
         * Standard cadence, replaced by the viewer selection on attachment. Every upload snapshots
         * its nominal interval alongside the actual time-stamped frames.
         */
        const val CAPTURE_INTERVAL_S: Double = 10.0

        /** Progressive pushes: at most one per minute. Apple's `minUploadIntervalS`. */
        private const val MIN_UPLOAD_INTERVAL_MS: Long = 60_000L

        /** Session frame buffer bound; the Worker caps at 600 tiles regardless. Apple's literal. */
        private const val MAX_SESSION_FRAMES = 600

        /** Apple's `nonBlackByteFloor`: at/above this an encoded frame is definitely real detail. */
        private const val NON_BLACK_BYTE_FLOOR = 8_000

        /** Apple's per-channel near-black threshold. */
        private const val BLACK_THRESHOLD = 30
    }
}
