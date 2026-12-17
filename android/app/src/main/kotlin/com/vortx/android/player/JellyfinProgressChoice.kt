package com.vortx.android.player

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.integrations.ResumeDecision
import com.vortx.android.integrations.TraktPersonal
import com.vortx.android.model.MediaType
import com.vortx.android.model.PlaybackContext
import com.vortx.android.mediaserver.JellyfinProgress
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.mediaserver.watchCheckpoint
import com.vortx.android.mediaserver.ServerSettingsViewer
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

internal fun PlayerState.admitsProgressChoice() = !hasEnded && !hasError && engineFallbackReason == null &&
    (startupEvidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME ||
        startupEvidence == PlaybackStartupEvidence.SAME_MEDIA_REMOUNT)

/** Closing More or changing sources retires all reads and uncommitted confirmations. */
internal class JellyfinProgressChoice(
    private val lease: MediaServerPlayback,
    private val playback: () -> PlayerState?,
    private val captureSource: () -> (() -> Boolean)?,
    private val seek: (Long) -> Unit,
    private val context: PlaybackContext? = null,
    private val repository: NativeCatalogRepository? = null,
) {
    private class Check(val durationMs: Long, val current: () -> Boolean)
    private val pending = AtomicReference<Check?>(null)
    private var job: Job? = null
    private var comparison: Job? = null
    private var comparisonGate: TraktPersonal.Gate? = null
    private var admitted: (() -> Boolean)? = null
    private var refresh: ((CoroutineScope, ResumeDecision.Change?) -> Unit)? = null
    private var review by mutableStateOf<ResumeDecision.Review?>(null)
    var changed by mutableStateOf(false)
        private set
    private var pause by mutableStateOf<TraktPersonal.Pause?>(null)
    enum class Comparison { OFFER, CHECKING, CHECKED }
    var comparisonState by mutableStateOf(Comparison.OFFER)
        private set
    enum class Import { OFFER, CONFIRM, SAVING, SAVED, UNCONFIRMED }
    var importState by mutableStateOf(Import.OFFER)
        private set
    private var local by mutableStateOf<NativeCatalogRepository.WatchReview?>(null)
    private var answer by mutableStateOf<JellyfinProgress?>(null)
    var loading by mutableStateOf(false)
        private set

    private fun activeState() = playback()?.takeIf { state ->
        state.admitsProgressChoice() && lease.canCheckProgress(state.durationMs)
    }

    fun available() = activeState() != null

    /** The same foreground load, viewer and file witnesses as the manual comparison.
     * Poll only during confirmed playback. A new login, source or opt-in needs a fresh capture. */
    suspend fun syncWhilePlaying() {
        val context = context ?: return
        val repository = repository ?: return
        val server = lease.watchServerId ?: return
        val edition = watchCheckpoint(lease.editionHandle ?: return, context.type, context.contentId, context.videoId)
        if (!lease.ownsProgress(context)) return
        val viewer = ServerSettingsViewer(MediaServerRepository.viewer() ?: return,
            ProfileStore.sharedOrNull()?.preparedPlaybackAccess ?: return)
        val settings = MediaServerRepository.watchPreference(server, viewer, MediaServerRepository.configurationBoundary.value,
            context.owner.profileId) ?: return
        val grant = settings.grant() ?: return
        val source = captureSource() ?: return
        val duration = activeState()?.durationMs ?: return
        val job = currentCoroutineContext()
        val current = { job.isActive && source() && lease.watchServerId == server && settings.grant() == grant }
        while (current() && activeState()?.durationMs == duration) {
            val previous = settings.previous(grant, edition)
            val agreed = repository.syncJellyfinWatch(lease, context, duration, previous, current)
            if (!current()) return
            if (agreed != null) settings.record(grant, edition, agreed)
            // The position only adjusts polling cadence. The native history receipt decides completion.
            val nearEnd = (activeState()?.positionMs ?: 0) >= duration * 0.88
            delay(if (agreed == false && nearEnd) 8_000L else 30_000L)
        }
    }

    fun check(scope: CoroutineScope): Boolean {
        val state = activeState() ?: return false
        val check = Check(state.durationMs, captureSource() ?: return false)
        if (!check.current() || !pending.compareAndSet(null, check)) return false
        loading = true
        job = scope.launch {
            val result = lease.checkProgress(check.durationMs) { pending.get() === check && check.current() }
            val review = if (result?.exactTitle == true && context != null && current(check)) {
                repository?.reviewJellyfinWatch(lease, context, check.durationMs) { pending.get() === check && check.current() }
            } else null
            if (pending.get() === check) {
                answer = result?.takeIf { current(check) }
                local = review.takeIf { answer != null }
                loading = false
            }
        }
        return true
    }

    private fun current(check: Check) = pending.get() === check && check.current() &&
        activeState()?.durationMs == check.durationMs

    fun preview(): JellyfinProgress? {
        val check = pending.get() ?: return null
        return answer?.takeIf { current(check) }
    }

    fun localReview(preview: JellyfinProgress) = local?.takeIf { this.preview() === preview }

    fun reviewImport(preview: JellyfinProgress) {
        if (importState == Import.OFFER && preview.watched && localReview(preview)?.watched == false &&
            comparisonState != Comparison.CHECKING) importState = Import.CONFIRM
    }

    fun confirmImport(scope: CoroutineScope, preview: JellyfinProgress) {
        val check = pending.get() ?: return
        val review = localReview(preview) ?: return
        if (importState != Import.CONFIRM || !preview.watched || review.watched || context == null || repository == null) return
        importState = Import.SAVING
        job = scope.launch {
            val saved = repository.importJellyfinWatch(lease, context, check.durationMs, preview, review,
                foreground = { current(check) }) {
                pending.get() === check && check.current()
            }
            if (current(check)) importState = if (saved) Import.SAVED else Import.UNCONFIRMED
        }
    }

    private fun comparisonRequest(check: Check): TraktPersonal.Request? {
        if (context == null || answer?.exactTitle != true || !lease.ownsProgress(context)) return null
        return TraktPersonal.title(MediaType.fromId(context.type), context.contentId)
            ?.playback(context.season, context.episode, check.durationMs)
    }

    fun canCompare() = pending.get()?.let { comparisonRequest(it) } != null

    fun compare(scope: CoroutineScope, preview: JellyfinProgress, viewerCurrent: () -> Boolean,
                authorized: () -> Boolean, decisions: ResumeDecision.Access? = null,
                resumeAllowed: () -> Boolean = authorized,
                read: suspend (TraktPersonal.Request, () -> Boolean) -> TraktPersonal.Result) {
        val check = pending.get() ?: return
        if (comparisonState != Comparison.OFFER || importState != Import.OFFER || this.preview() !== preview ||
            !authorized()) return
        val request = comparisonRequest(check) ?: return
        // First I/O holds the account guard. Only compare revocable witnesses inside it.
        val gate = TraktPersonal.Gate { pending.get() === check && check.current() && viewerCurrent() }
        comparisonGate = gate
        admitted = resumeAllowed
        fun fetch(scope: CoroutineScope, change: ResumeDecision.Change?) {
            comparisonState = Comparison.CHECKING
            review = null
            pause = null
            changed = false
            comparison = scope.launch {
                var verified: ResumeDecision.Review? = null
                var staleServer = false
                gate.run({ live ->
                    val result = read(request, live)
                    if (result is TraktPersonal.Pause && result.playbackId != null && decisions != null &&
                        context != null && context.owner.usesEngineHistory && !preview.watched && preview.lastPlayed != null &&
                        preview.positionMs > 0 && result.positionMs != preview.positionMs &&
                        lease.watchServerId != null && live() && resumeAllowed()) {
                        val identity = lease.resumeIdentity(context, check.durationMs, preview, live)
                        staleServer = identity == null
                        val pair = identity?.let { ResumeDecision.match(context, it, check.durationMs, preview, result) }
                        if (pair != null && live() && resumeAllowed()) {
                            verified = withContext(Dispatchers.IO) {
                                decisions.resolve(pair, change) {
                                    live() && lease.watchServerId != null && lease.canCheckProgress(check.durationMs)
                                }
                            }
                        }
                    }
                    result
                }) { result ->
                    if (current(check) && resumeAllowed()) {
                        review = verified
                        if (!staleServer && (change == null || verified != null)) pause = result as? TraktPersonal.Pause
                    }
                }
                if (pending.get() === check) {
                    changed = staleServer || change != null && review == null
                    comparisonState = Comparison.CHECKED
                }
            }
        }
        refresh = ::fetch
        fetch(scope, null)
    }

    fun resumeReview() = review?.takeIf { lease.watchServerId != null && traktPreview() != null }

    fun resolve(scope: CoroutineScope, shown: ResumeDecision.Review, source: ResumeDecision.Source?) {
        if (shown !== resumeReview() || comparisonState != Comparison.CHECKED || admitted?.invoke() != true ||
            importState != Import.OFFER || shown.choice == source) return
        refresh?.invoke(scope, ResumeDecision.Change(shown, source))
    }

    fun traktPreview() = pause?.takeIf { comparisonGate?.current() == true && preview() != null }

    fun chooseSaved(shown: ResumeDecision.Review, server: JellyfinProgress, tracker: TraktPersonal.Pause, shownPositionMs: Long) {
        if (shown !== resumeReview() || server !== preview() || tracker !== traktPreview() || admitted?.invoke() != true) return
        when (shown.choice) {
            ResumeDecision.Source.JELLYFIN -> choose(server, shownPositionMs)
            ResumeDecision.Source.TRAKT -> chooseTrakt(tracker, shownPositionMs)
            null -> Unit
        }
    }

    fun chooseTrakt(offered: TraktPersonal.Pause, shownPositionMs: Long) {
        if (offered === traktPreview() && admitted?.invoke() == true) choosePosition(offered.positionMs, shownPositionMs)
    }

    fun restart(preview: JellyfinProgress, shownPositionMs: Long) {
        if (this.preview() === preview) choosePosition(0L, shownPositionMs)
    }

    fun canSeek(preview: JellyfinProgress, shownPositionMs: Long): Boolean {
        val check = pending.get() ?: return false
        return preview === answer && current(check) && !preview.watched && preview.positionMs in 1L until check.durationMs &&
            shownPositionMs in 0L until check.durationMs && shownPositionMs != preview.positionMs
    }

    /** A forward offer must never become a rewind if playback passed the target before the tap. */
    fun choose(preview: JellyfinProgress, shownPositionMs: Long) {
        if (canSeek(preview, shownPositionMs)) choosePosition(preview.positionMs, shownPositionMs)
    }

    private fun choosePosition(target: Long, shownPositionMs: Long) {
        // Even a queued click on the previous sheet must not bypass a pending or failed recheck.
        if (changed || comparisonState == Comparison.CHECKING || importState == Import.CONFIRM || importState == Import.SAVING) return
        val live = activeState() ?: return
        if (target !in 0L until live.durationMs || shownPositionMs !in 0L until live.durationMs || target == shownPositionMs) return
        if (live.positionMs !in 0L until live.durationMs ||
            target.compareTo(shownPositionMs) != target.compareTo(live.positionMs)) return
        dismiss()
        seek(target)
    }

    fun dismiss() {
        pending.set(null)
        job?.cancel()
        job = null
        comparisonGate?.retire()
        comparisonGate = null
        comparison?.cancel()
        comparison = null
        admitted = null
        refresh = null
        review = null
        changed = false
        pause = null
        comparisonState = Comparison.OFFER
        importState = Import.OFFER
        local = null
        loading = false
        answer = null
    }
}
