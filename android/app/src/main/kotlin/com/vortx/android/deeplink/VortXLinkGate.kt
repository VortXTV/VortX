package com.vortx.android.deeplink

import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.ContinueWatchingSnapshot
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.home.continueWatchingOwnerIsKnown
import com.vortx.android.profile.ProfileStore
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.delay

/** What a Kids profile's own Continue Watching says about a link's title. */
internal data class KidsContinueWatching(val loaded: Boolean, val contains: Boolean) {
    companion object {
        val NOT_LOADED = KidsContinueWatching(loaded = false, contains = false)
    }
}

/**
 * Whether a delivered VortX link may open its title page in the Android phone and TV shells. The shells ask only
 * once the profile picker and any PIN are done under the current account roster, so this decides the Kids rule,
 * the twin of Apple's `TopShelfPlan.linkDecision` for an open link: a Kids profile opens a title from a link only
 * when it is in that profile's own Continue Watching, and waits for that list to load. The wait looks again every
 * [HOLD_POLL_MS] and gives up after [HOLD_LIMIT_MS], the same limits as Apple TV, iPhone, iPad and Mac. It starts at
 * the first hold for a link, so a shell that asks again for the same link (a new roster, say) does not restart it.
 *
 * The answer is [VortXDeepLinks.Admission.OPEN] or [VortXDeepLinks.Admission.DROP], never a hold. Nothing here starts
 * playback: the shell opens the title page with Play ready.
 */
internal class VortXLinkGate(
    private val now: () -> Long = { android.os.SystemClock.elapsedRealtime() },
    private val pause: suspend (Long) -> Unit = { delay(it) },
    private val log: (String) -> Unit = { DiagnosticsLog.log("deeplink", it) },
) {
    private var heldSequence: Long? = null
    private var heldSince = 0L

    suspend fun admit(
        event: VortXDeepLinkEvent,
        isKids: () -> Boolean,
        kidsContinueWatching: suspend (VortXDeepLink) -> KidsContinueWatching,
    ): VortXDeepLinks.Admission {
        while (true) {
            val kids = isKids()
            val list = if (kids) kidsContinueWatching(event.target) else KidsContinueWatching.NOT_LOADED
            // A profile switch during the read is looked at again, never decided with the profile that left.
            if (kids != isKids()) continue
            when (VortXDeepLinks.admission(kids, list.loaded, list.contains)) {
                VortXDeepLinks.Admission.OPEN -> return settle(event, VortXDeepLinks.Admission.OPEN)
                VortXDeepLinks.Admission.DROP -> {
                    log("link dropped: the title is not in this Kids profile's Continue Watching")
                    return settle(event, VortXDeepLinks.Admission.DROP)
                }
                VortXDeepLinks.Admission.HOLD -> {
                    if (now() - holdStart(event) >= HOLD_LIMIT_MS) {
                        log("link dropped: this Kids profile's Continue Watching did not load in time")
                        return settle(event, VortXDeepLinks.Admission.DROP)
                    }
                    pause(HOLD_POLL_MS)
                }
            }
        }
    }

    private fun holdStart(event: VortXDeepLinkEvent): Long {
        if (heldSequence != event.sequence) {
            heldSequence = event.sequence
            heldSince = now()
            log("link waits for this Kids profile's Continue Watching")
        }
        return heldSince
    }

    private fun settle(event: VortXDeepLinkEvent, admission: VortXDeepLinks.Admission): VortXDeepLinks.Admission {
        if (heldSequence == event.sequence) heldSequence = null
        return admission
    }

    companion object {
        const val HOLD_LIMIT_MS = 10_000L
        const val HOLD_POLL_MS = 1_000L
    }
}

/** The shells' question: the active profile, and that profile's own Continue Watching under the current owner. */
internal suspend fun VortXLinkGate.admit(
    event: VortXDeepLinkEvent,
    profiles: ProfileStore?,
    repo: CatalogRepository,
): VortXDeepLinks.Admission {
    if (repo is com.vortx.android.engine.NativeCatalogRepository &&
        !repo.generalTitleAllowed(event.target.type, event.target.id)) return VortXDeepLinks.Admission.DROP
    return admit(event, isKids = { profiles?.activeIsKids == true }) { link ->
        readKidsContinueWatching(
            link,
            activeProfileId = { profiles?.active?.id },
            needsPicker = { profiles?.needsPicker != false },
            currentOwner = repo::continueWatchingOwner,
            snapshot = repo::continueWatchingSnapshot,
        )
    }
}

/**
 * What the active Kids profile's own Continue Watching says about [link]'s title. The list counts as loaded only
 * when it was read for the profile that is active now, under an account owner the engine could name that is still
 * current after the read, and holds at least one title (an empty list has not loaded yet, as on Apple). A picker
 * still owed, a failed read, or any change of profile or owner during the read is "not loaded", so the gate waits
 * and then drops rather than opening on evidence that belongs to someone else.
 */
internal suspend fun readKidsContinueWatching(
    link: VortXDeepLink,
    activeProfileId: () -> String?,
    needsPicker: () -> Boolean,
    currentOwner: () -> ContinueWatchingOwner,
    snapshot: suspend (ContinueWatchingOwner) -> Result<ContinueWatchingSnapshot>,
): KidsContinueWatching {
    val profile = activeProfileId() ?: return KidsContinueWatching.NOT_LOADED
    if (needsPicker()) return KidsContinueWatching.NOT_LOADED
    val owner = currentOwner()
    if (!continueWatchingOwnerIsKnown(owner, profile)) return KidsContinueWatching.NOT_LOADED
    val read = try {
        snapshot(owner).getOrNull()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    } ?: return KidsContinueWatching.NOT_LOADED
    val unchanged = read.owner == owner && activeProfileId() == profile && !needsPicker() && currentOwner() == owner
    if (!unchanged || read.items.isEmpty()) return KidsContinueWatching.NOT_LOADED
    return KidsContinueWatching(loaded = true, contains = read.items.any { it.type == link.type && it.id == link.id })
}
