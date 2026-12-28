package com.vortx.android.iptv

import com.vortx.android.data.AddonViewer
import com.vortx.android.model.InstalledAddon
import java.net.URI
import java.net.URISyntaxException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

internal data class IPTVCleanupActions(
    val ownerDigest: String,
    val isCurrent: () -> Boolean,
    val installedAddons: suspend () -> Result<List<InstalledAddon>>,
    val removeAddon: suspend (InstalledAddon) -> Result<Unit>,
    val revoke: suspend (String) -> Boolean,
)

internal fun iptvCleanupActions(viewer: AddonViewer): IPTVCleanupActions =
    IPTVCleanupActions(
        ownerDigest = requireNotNull(viewer.mainOwnerDigest),
        isCurrent = { viewer.canEdit && viewer.isCurrent() },
        installedAddons = viewer.repo::installedAddons,
        removeAddon = viewer.repo::removeAddon,
        revoke = IPTVConverterClient::revoke,
    )

/**
 * Testable application-start seam. The supplied scope owns the work beyond any screen lifetime; production
 * supplies the Application's supervised IO scope. Initialization and replay stay ordered in the same child.
 */
internal fun launchIPTVStartupCleanup(
    scope: CoroutineScope,
    initialize: () -> Unit,
    resumeAll: suspend () -> Boolean,
    onFailure: (Throwable) -> Unit,
): Job = scope.launch {
    try {
        initialize()
        resumeAll()
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        onFailure(error)
    }
}

internal sealed interface IPTVAddOutcome {
    data class Added(val cleanupJournalPending: Boolean) : IPTVAddOutcome
    data class Failed(
        val message: String,
        val cleanupState: IPTVCleanupFailureState,
    ) : IPTVAddOutcome
}

internal enum class IPTVCleanupFailureState {
    NONE,
    JOURNALED,
    UNCONFIRMED,
}

/**
 * Completes a Worker registration as a journaled transaction. The rollback intent is durable before add-on
 * installation starts. A successful local add is not reported until that intent is durably marked committed.
 */
internal class IPTVAddCoordinator(
    private val store: IPTVPlaylistStore,
    private val installAddon: suspend (String) -> Result<Unit>,
    private val cleanupActions: IPTVCleanupActions,
) {
    fun canRegister(): Boolean = cleanupActions.isCurrent()

    suspend fun complete(
        registration: IPTVRegistration,
        playlist: IPTVPlaylist,
        credentials: IPTVCredentials,
    ): IPTVAddOutcome {
        if (!IPTVConverterClient.matchesRegistration(registration.slug, registration.manifestUrl) ||
            registration.slug != playlist.id || registration.manifestUrl != playlist.transportUrl) {
            return IPTVAddOutcome.Failed("Could not confirm this playlist.", IPTVCleanupFailureState.UNCONFIRMED)
        }
        when (store.registrationSlot(registration.slug)) {
            IPTVRegistrationSlot.CONFLICT ->
                return IPTVAddOutcome.Failed(
                    message = "This playlist registration already exists. Nothing changed.",
                    cleanupState = IPTVCleanupFailureState.NONE,
                )
            IPTVRegistrationSlot.UNAVAILABLE ->
                return IPTVAddOutcome.Failed(
                    message = "Could not verify secure playlist storage. It was not installed or revoked.",
                    cleanupState = IPTVCleanupFailureState.UNCONFIRMED,
                )
            IPTVRegistrationSlot.AVAILABLE -> Unit
        }
        val pending = IPTVPendingCleanup(
            slug = registration.slug,
            transportUrl = registration.manifestUrl,
            origin = IPTVCleanupOrigin.ADD_ROLLBACK,
            ownerDigest = cleanupActions.ownerDigest,
        )
        // No suspension or cancellation check before the original owner's receipt is durable.
        val journaled = store.beginCleanup(pending)
        val caller = currentCoroutineContext()
        caller.ensureActive()
        if (!journaled) {
            // A failed journal write is not evidence this capability is unused. Check again
            // after the inventory read, including any local recovery or concurrent import.
            val revoked = cleanupActions.isCurrent() &&
                cleanupActions.inventory()?.none { usesConverterSlug(it.transportUrl, registration.slug) } == true &&
                store.pendingCleanupState() !is IPTVPendingCleanupRead.UnavailableOrCorrupt &&
                store.registrationSlot(registration.slug) == IPTVRegistrationSlot.AVAILABLE &&
                store.playlists().none { usesConverterSlug(it.transportUrl, registration.slug) } &&
                attemptRevoke(cleanupActions, registration.slug)
            return IPTVAddOutcome.Failed(
                message = if (revoked) {
                    "Could not safely stage this playlist. It was not installed. Try again."
                } else {
                    "Could not safely stage this playlist or confirm removal of its hosted link. It was not installed."
                },
                cleanupState = if (revoked) {
                    IPTVCleanupFailureState.NONE
                } else {
                    IPTVCleanupFailureState.UNCONFIRMED
                },
            )
        }

        // Registration may have finished during a profile switch. Preserve its original-owner
        // rollback, without attempting an install or revocation under the replacement viewer.
        if (!cleanupActions.isCurrent()) return heldForOwner()
        caller.ensureActive()
        val install = try {
            installAddon(registration.manifestUrl)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            Result.failure(error)
        }
        caller.ensureActive()
        if (!cleanupActions.isCurrent()) return heldForOwner()
        if (install.isFailure) {
            val cleaned = IPTVCleanupCoordinator(store, cleanupActions).resume(registration.slug)
            return IPTVAddOutcome.Failed(
                message = "Could not install this playlist.",
                cleanupState = if (cleaned) {
                    IPTVCleanupFailureState.NONE
                } else {
                    IPTVCleanupFailureState.JOURNALED
                },
            )
        }

        val committed = store.whilePending(pending) {
            caller.ensureActive()
            cleanupActions.isCurrent() && store.add(playlist, credentials) && store.markCleanupCommitted(registration.slug)
        }
        if (!committed) {
            val cleaned = IPTVCleanupCoordinator(store, cleanupActions).resume(registration.slug)
            return IPTVAddOutcome.Failed(
                message = "Could not securely save this playlist. It was not added. Try again.",
                cleanupState = if (cleaned) {
                    IPTVCleanupFailureState.NONE
                } else {
                    IPTVCleanupFailureState.JOURNALED
                },
            )
        }

        val saved = pending.copy(disposition = IPTVCleanupDisposition.COMMITTED)
        return IPTVAddOutcome.Added(cleanupJournalPending = !store.whilePending(saved) { store.finishCleanup(registration.slug) })
    }

    private fun heldForOwner() = IPTVAddOutcome.Failed(
        "Playlist cleanup is pending for the original account.", IPTVCleanupFailureState.JOURNALED,
    )
}

/**
 * Resumes the durable nonsecret cleanup journal one idempotent stage at a time. Each stage is recorded only
 * after its side effect succeeds. Cancellation or process exit therefore repeats at most one idempotent
 * uninstall/revoke operation and never loses the slug needed for a later retry.
 */
internal class IPTVCleanupCoordinator(
    private val store: IPTVPlaylistStore,
    private val actions: IPTVCleanupActions,
) {
    suspend fun resumeAll(): Boolean {
        var complete = true
        val cleanups = when (val state = store.pendingCleanupState()) {
            is IPTVPendingCleanupRead.Available -> state.cleanups
            IPTVPendingCleanupRead.Absent -> return true
            IPTVPendingCleanupRead.UnavailableOrCorrupt -> return false
        }
        for (cleanup in cleanups) {
            if (!resume(cleanup.slug)) complete = false
        }
        return complete
    }

    suspend fun resume(slug: String): Boolean {
        var cleanup = when (val state = current(slug)) {
            is CurrentCleanup.Found -> state.cleanup
            CurrentCleanup.Absent -> return true
            CurrentCleanup.Unavailable -> return false
        }
        fun admitted() = actions.isCurrent() && cleanup.ownerDigest == actions.ownerDigest &&
            (current(slug) as? CurrentCleanup.Found)?.cleanup == cleanup
        if (!admitted()) return false
        if (cleanup.disposition == IPTVCleanupDisposition.COMMITTED) {
            return store.whilePending(cleanup) { store.finishCleanup(slug) }
        }

        if (!IPTVConverterClient.matchesRegistration(slug, cleanup.transportUrl)) return false

        // A saved native acknowledgement belongs to the previous installation. Before a
        // retry, verify that no newer add-on or URL alias is using the same converter slug.
        suspend fun inventory() = actions.inventory()?.takeIf { admitted() }
        var installed: InstalledAddon? = null
        if (!cleanup.addonRemoved || !cleanup.workerRevoked) {
            val addons = inventory() ?: return false
            for (addon in addons) {
                if (addon.transportUrl == cleanup.transportUrl) {
                    if (cleanup.addonRemoved || installed != null) return false
                    installed = addon
                } else if (usesConverterSlug(addon.transportUrl, slug)) return false
            }
        }
        fun stillAbsent() = store.playlists().none { it.id == slug || usesConverterSlug(it.transportUrl, slug) }
        if (cleanup.localRemoved) {
            if (!stillAbsent()) return false
        } else {
            val removed = store.whilePending(cleanup) {
                store.playlists().none { row ->
                    if (row.id == slug) row.transportUrl != cleanup.transportUrl else usesConverterSlug(row.transportUrl, slug)
                } && store.remove(slug) && store.markCleanupLocalRemoved(slug)
            }
            if (!removed) return false
            cleanup = cleanup.copy(localRemoved = true)
        }

        if (!cleanup.addonRemoved) {
            if (!admitted()) return false
            if (installed != null) {
                val removed = try {
                    actions.removeAddon(installed)
                } catch (error: CancellationException) {
                    throw error
                } catch (_: Exception) {
                    return false
                }
                if (removed.isFailure || !admitted()) return false
            }
            if (!store.whilePending(cleanup) { store.markCleanupAddonRemoved(slug) }) return false
            cleanup = cleanup.copy(addonRemoved = true)
        }

        if (!cleanup.workerRevoked) {
            // A reinstall can also race the suspended native removal itself.
            if (installed != null && inventory()?.none { usesConverterSlug(it.transportUrl, slug) } != true) return false
            if (!admitted() || !stillAbsent() || !attemptRevoke(actions, slug) || !admitted()) return false
            if (!store.whilePending(cleanup) { store.markCleanupWorkerRevoked(slug) }) return false
            cleanup = cleanup.copy(workerRevoked = true)
        }

        return admitted() && store.whilePending(cleanup) { store.finishCleanup(slug) }
    }

    private fun current(slug: String): CurrentCleanup =
        when (val state = store.pendingCleanupState()) {
            is IPTVPendingCleanupRead.Available ->
                state.cleanups.firstOrNull { it.slug == slug }
                    ?.let(CurrentCleanup::Found)
                    ?: CurrentCleanup.Absent
            IPTVPendingCleanupRead.Absent -> CurrentCleanup.Absent
            IPTVPendingCleanupRead.UnavailableOrCorrupt -> CurrentCleanup.Unavailable
        }

    private sealed interface CurrentCleanup {
        data class Found(val cleanup: IPTVPendingCleanup) : CurrentCleanup
        data object Absent : CurrentCleanup
        data object Unavailable : CurrentCleanup
    }
}

private suspend fun IPTVCleanupActions.inventory(): List<InstalledAddon>? = try {
    installedAddons().getOrNull()
} catch (error: CancellationException) {
    throw error
} catch (_: Exception) {
    null
}

private fun usesConverterSlug(raw: String, slug: String): Boolean {
    val url = try { URI(raw.trim()).normalize() } catch (_: URISyntaxException) { return true }
    val host = url.host ?: return true
    if (!host.trimEnd('.').equals("iptv.vortx.tv", ignoreCase = true)) return false
    val path = url.path?.split('/')?.filter(String::isNotEmpty) ?: return true
    if (path.any { it == "." || it == ".." || '\\' in it }) return true
    return path.firstOrNull() == "c" && path.getOrNull(1) == slug
}

private suspend fun attemptRevoke(actions: IPTVCleanupActions, slug: String): Boolean =
    try {
        actions.isCurrent() && actions.revoke(slug)
    } catch (error: CancellationException) {
        throw error
    } catch (_: Exception) {
        false
    }
