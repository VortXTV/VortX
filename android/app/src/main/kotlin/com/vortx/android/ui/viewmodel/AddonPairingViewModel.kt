package com.vortx.android.ui.viewmodel

import androidx.annotation.StringRes
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.vortx.android.R
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.AddonViewer
import com.vortx.android.data.addonViewers
import com.vortx.android.engine.AddonConfiguration
import com.vortx.android.pairing.AddonPairingClient
import com.vortx.android.pairing.AddonPairingProtocol.Authority
import com.vortx.android.pairing.AddonPairingReducer
import com.vortx.android.pairing.PairingDelivery
import com.vortx.android.pairing.PairingInstallOutcome
import com.vortx.android.ui.isPairingPage
import com.vortx.android.ui.pairingExpired
import com.vortx.android.ui.safeAddonHost
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.launch
import java.util.UUID

/// Install-by-QR pairing driver (Apple `AddonPairingView` + `AddonPairingReducer` + `AddonPairingClient`).
/// This device shows a QR of the relay page URL; a phone opens that page and pastes add-on manifest URLs;
/// this device polls the relay, claims each pending delivery, installs it through the SAME hardened install
/// path a pasted URL uses (so it syncs to the account + official apps), and acknowledges the outcome. The
/// phone is just a browser on the relay's page -- there is no phone-side app surface to build here.
class AddonPairingViewModel(
    private val repo: CatalogRepository,
    private val client: AddonPairingClient = AddonPairingClient(),
) : ViewModel() {
    sealed interface UiState {
        /// Minting the session (before the QR can be shown).
        data object Starting : UiState

        /// The QR is up; [items] are the manifests delivered so far and their install progress.
        data class Active(val pageUrl: String, val items: List<PairingItem>) : UiState

        /// The session could not start (or a fatal error). [canRetry] offers a Try-again.
        data class Failed(@StringRes val message: Int, val canRetry: Boolean) : UiState

        /// The relay closed / expired / released the session. [items] preserved so the user sees the result.
        data class Ended(val items: List<PairingItem>) : UiState
    }

    data class PairingItem(
        val deliveryId: String,
        val host: String?,
        val status: PairingItemStatus,
    )

    enum class PairingItemStatus { INSTALLING, INSTALLED, FAILED }

    private val _state = MutableStateFlow<UiState>(UiState.Starting)
    val state: StateFlow<UiState> = _state.asStateFlow()

    private var token: String? = null
    private var authority: Authority? = null
    private var pollJob: Job? = null
    private var expiresAt: Long? = null

    internal fun ownsPage(expected: AddonViewer, page: String): Boolean {
        val currentToken = token ?: return false
        return pairingOwner === expected && viewer.value === expected && expected.canEdit && expected.isCurrent() &&
            (state.value as? UiState.Active)?.pageUrl == page && isPairingPage(page, currentToken) && !pairingExpired(expiresAt)
    }

    /// Highest delivery revision fully resolved per delivery id (the dedupe key), and per-delivery attempt
    /// counts so a transient failure retries a bounded number of times.
    private val handledRevisionById = mutableMapOf<String, Int>()
    private val attemptById = mutableMapOf<String, Int>()

    /// Ordered UI items keyed by delivery id (insertion order preserved for a stable list).
    private val items = linkedMapOf<String, PairingItem>()

    internal val viewer = repo.addonViewers().stateIn(viewModelScope, SharingStarted.Eagerly, null)
    private var pairingOwner: AddonViewer? = null

    internal fun start(expected: AddonViewer) {
        if (viewer.value !== expected || !expected.canEdit || !expected.isCurrent()) return
        pairingOwner?.let(::stop)
        pairingOwner = expected
        handledRevisionById.clear()
        attemptById.clear()
        items.clear()
        token = null
        authority = null
        _state.value = UiState.Starting
        pollJob = viewModelScope.launch {
            requireViewer(expected)
            val session = client.createSession()
            requireViewer(expected)
            if (session == null) {
                _state.value = UiState.Failed(R.string.addon_pairing_start_failed, canRetry = true)
                return@launch
            }
            token = session.token
            authority = session.authority
            if (!isPairingPage(session.pageUrl, session.token)) {
                _state.value = UiState.Failed(R.string.addon_pairing_invalid, canRetry = true)
                return@launch
            }
            _state.value = UiState.Active(pageUrl = session.pageUrl, items = emptyList())
            pollLoop(expected)
        }
    }

    private suspend fun requireViewer(expected: AddonViewer) {
        currentCoroutineContext().ensureActive()
        if (pairingOwner !== expected || viewer.value !== expected || !expected.isCurrent()) {
            throw kotlinx.coroutines.CancellationException("Pairing viewer changed")
        }
    }

    private suspend fun pollLoop(expected: AddonViewer) {
        while (true) {
            requireViewer(expected)
            val currentToken = token ?: return
            val poll = client.poll(currentToken, authority)
            requireViewer(expected)
            poll?.expiresAtEpochSeconds?.let { expiresAt = it }
            if (pairingExpired(expiresAt)) {
                _state.value = UiState.Ended(items.values.toList())
                return
            }
            if (poll != null) {
                poll.authority?.let { authority = it }
                if (poll.closed || poll.terminal || poll.released) {
                    _state.value = UiState.Ended(items.values.toList())
                    return
                }
                processDeliveries(poll.deliveries, expected)
            }
            delay(POLL_INTERVAL_MS)
        }
    }

    private suspend fun processDeliveries(deliveries: List<PairingDelivery>, expected: AddonViewer) {
        val currentToken = token ?: return
        val currentAuthority = authority ?: return
        val fresh = AddonPairingReducer.freshDeliveries(deliveries, handledRevisionById)
        if (fresh.isEmpty()) return

        // Reflect the new deliveries as Installing before the network work, so the QR screen shows progress.
        fresh.forEach { delivery ->
            items[delivery.deliveryId] = PairingItem(
                deliveryId = delivery.deliveryId,
                host = safeAddonHost(delivery.url),
                status = PairingItemStatus.INSTALLING,
            )
        }
        publishItems()

        val refs = fresh.map(AddonPairingReducer::deliveryReference)
        val claim = client.claim(currentToken, currentAuthority, refs, AddonPairingReducer.mutationId("claim", refs))
        requireViewer(expected)
        // A dropped claim retries next tick; a stale claim means the authority moved on, so re-poll first.
        if (claim == null || claim.stale) return

        val acknowledgements = fresh.map { delivery ->
            val attempt = (attemptById[delivery.deliveryId] ?: 0) + 1
            attemptById[delivery.deliveryId] = attempt
            requireViewer(expected)
            val outcome = install(delivery.url, expected)
            requireViewer(expected)
            items[delivery.deliveryId] = items.getValue(delivery.deliveryId).copy(status = outcome.toItemStatus())
            if (AddonPairingReducer.isTerminal(outcome, attempt)) {
                handledRevisionById[delivery.deliveryId] = delivery.deliveryRevision
            }
            AddonPairingReducer.acknowledgement(delivery, outcome, attempt)
        }
        publishItems()

        client.ack(currentToken, currentAuthority, acknowledgements, AddonPairingReducer.mutationId("ack", refs))
    }

    private suspend fun install(url: String, expected: AddonViewer): PairingInstallOutcome {
        val result = expected.repo.installAddon(url)
        if (result.isSuccess) return PairingInstallOutcome.INSTALLED
        val message = result.exceptionOrNull()?.message.orEmpty()
        // A needs-configuration link is a permanent rejection; anything else may be transient (retry).
        return if (message == AddonConfiguration.NEEDS_CONFIGURATION_MESSAGE) {
            PairingInstallOutcome.REJECTED
        } else {
            PairingInstallOutcome.RETRYABLE
        }
    }

    private fun publishItems() {
        val current = _state.value
        if (current is UiState.Active) {
            _state.value = current.copy(items = items.values.toList())
        }
    }

    private fun PairingInstallOutcome.toItemStatus(): PairingItemStatus = when (this) {
        PairingInstallOutcome.INSTALLED, PairingInstallOutcome.ALREADY_INSTALLED -> PairingItemStatus.INSTALLED
        PairingInstallOutcome.REJECTED, PairingInstallOutcome.RETRYABLE -> PairingItemStatus.FAILED
    }

    override fun onCleared() {
        super.onCleared()
        pairingOwner?.let(::stop)
    }

    internal fun stop(expected: AddonViewer) {
        if (pairingOwner !== expected) return
        pairingOwner = null
        pollJob?.cancel()
        pollJob = null
        _state.value = UiState.Starting
        items.clear()
        expiresAt = null
        // Best-effort release so the relay retires the token promptly (Apple releases on sheet dismiss).
        // viewModelScope is already cancelling here, so run the single release on a short-lived detached
        // scope that completes on its own; if it never lands the token simply expires.
        val currentToken = token.also { token = null } ?: return
        val currentAuthority = authority.also { authority = null } ?: return
        val releaseScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        releaseScope.launch {
            try {
                client.release(currentToken, currentAuthority, "release-" + UUID.randomUUID().toString().take(12).replace("-", ""))
            } finally {
                releaseScope.cancel()
            }
        }
    }

    private companion object {
        const val POLL_INTERVAL_MS = 2_000L
    }
}
