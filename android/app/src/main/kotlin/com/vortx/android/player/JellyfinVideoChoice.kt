package com.vortx.android.player

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.vortx.android.mediaserver.JellyfinCaptionRead
import com.vortx.android.mediaserver.JellyfinDecoder
import com.vortx.android.mediaserver.JellyfinVideoRoute
import com.vortx.android.mediaserver.MediaServerPlayback
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/** The sheet owns preparation. The exact mounted player alone can take ownership of the conversion. */
internal class JellyfinVideoChoice(
    private val lease: MediaServerPlayback,
    private val playback: () -> JellyfinTextEvidence?,
    private val capture: (JellyfinTextEvidence) -> (() -> Boolean)?,
    private val install: (JellyfinVideoRoute) -> Boolean,
    private val playing: () -> JellyfinVideoRoute?,
    private val restore: (JellyfinVideoRoute) -> Unit,
    private val supported: (JellyfinDecoder.Input) -> Boolean = JellyfinDecoder::supported,
) {
    class Offer(val original: JellyfinTextEvidence)
    private var pending: JellyfinCaptionRead? = null
    private var job: Job? = null
    var offered by mutableStateOf<Offer?>(null)
        private set
    var loading by mutableStateOf(false)
        private set
    var failed by mutableStateOf(false)
        private set

    fun current() = playing()?.takeIf(lease::ownsConversion)
    fun original(route: JellyfinVideoRoute) {
        if (current() === route) restore(route)
    }

    fun available() = lease.canConvertVideo() && playback() != null
    fun offer(): Offer? {
        if (pending != null || !lease.canConvertVideo()) return null
        val proof = playback() ?: return null
        return Offer(proof).also { offered = it; failed = false }
    }

    fun confirm(offer: Offer, scope: CoroutineScope, selected: () -> Unit) {
        if (pending != null || offer !== offered || failed) return
        val operation = if (lease.canConvertVideo() && playback() == offer.original)
            capture(offer.original)?.let(::JellyfinCaptionRead) else null
        if (operation == null || !operation.current()) {
            offered = null
            failed = true
            return
        }
        pending = operation
        loading = true
        job = scope.launch {
            var session: JellyfinVideoRoute? = null
            var installed = false
            try {
                session = lease.compatibleVideo(offer.original.output, operation, supported) ?: return@launch
                if (isActive && operation === pending && operation.current() && playback() == offer.original &&
                    lease.ownsConversion(session)) {
                    installed = install(session)
                    if (installed) selected()
                }
            } finally {
                if (!installed) session?.close()
                operation.cancel()
                if (pending === operation) {
                    pending = null
                    loading = false
                    failed = !installed
                    offered = null
                }
            }
        }
    }

    fun dismiss() {
        pending?.cancel()
        pending = null
        job?.cancel()
        job = null
        offered = null
        loading = false
        failed = false
    }
}
