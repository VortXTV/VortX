package com.vortx.android.player

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.integrations.TraktPersonal
import com.vortx.android.model.MediaType
import com.vortx.android.model.PlaybackContext
import com.vortx.android.mediaserver.JellyfinProgress
import com.vortx.android.mediaserver.MediaServerPlayback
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
                authorized: () -> Boolean,
                read: suspend (TraktPersonal.Request, () -> Boolean) -> TraktPersonal.Result) {
        val check = pending.get() ?: return
        if (comparisonState != Comparison.OFFER || importState != Import.OFFER || this.preview() !== preview ||
            !authorized()) return
        val request = comparisonRequest(check) ?: return
        // First I/O holds the account guard. Only compare revocable witnesses inside it.
        val gate = TraktPersonal.Gate { pending.get() === check && check.current() && viewerCurrent() }
        comparisonGate = gate
        admitted = authorized
        comparisonState = Comparison.CHECKING
        comparison = scope.launch {
            gate.run({ live -> read(request, live) }) { result ->
                if (current(check) && authorized()) pause = result as? TraktPersonal.Pause
            }
            if (pending.get() === check) comparisonState = Comparison.CHECKED
        }
    }

    fun traktPreview() = pause?.takeIf { comparisonGate?.current() == true && preview() != null }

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
        if (importState == Import.CONFIRM || importState == Import.SAVING) return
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
        pause = null
        comparisonState = Comparison.OFFER
        importState = Import.OFFER
        local = null
        loading = false
        answer = null
    }
}
