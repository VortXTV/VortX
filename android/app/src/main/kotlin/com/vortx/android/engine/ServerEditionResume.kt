package com.vortx.android.engine

import com.vortx.android.config.RemoteConfig
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.mediaserver.MediaServerSelection
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import java.lang.ref.WeakReference
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONObject

internal class ServerPositionUnavailable : IllegalStateException(
    "Couldn’t check your saved position. Select this version again in Sources to retry."
)

/** Local consent only. Every change retires the identity held by selections, receipts and pending clicks. */
internal class ServerEditionTrial {
    class Choice(val available: Boolean, val permits: ((String?) -> Boolean)? = null)

    private val chosen = MutableStateFlow(Choice(available = true))
    val state = chosen.asStateFlow()

    fun policy(available: Boolean) {
        chosen.update { if (it.available == available) it else Choice(available) }
    }

    fun checked(expected: Choice) =
        expected.permits?.invoke(null) == true && chosen.value === expected

    fun change(expected: Choice, next: ((String?) -> Boolean)?): Boolean {
        if (!expected.available || next?.invoke(null) == false) return false
        val replacement = Choice(true, next)
        if (!chosen.compareAndSet(expected, replacement)) return false
        if (next == null || checked(replacement)) return true
        chosen.compareAndSet(replacement, Choice(true))
        return false
    }

    fun access(profile: String): Choice? {
        val original = chosen.value
        val permits = original.permits ?: return null
        if (permits(profile)) return original.takeIf { chosen.value === it }
        chosen.compareAndSet(original, Choice(original.available))
        return null
    }

    companion object {
        const val FLAG = "serverSelection"
        val local = ServerEditionTrial()
    }
}

/** Live grant and selection are process-local. Optional device witnesses always require a fresh engine check. */
internal class ServerEditionResume(
    private val playbackAccess: (String) -> Any? = ServerEditionTrial.local::access,
    private val enabled: () -> Boolean = { RemoteConfig.isFeatureOn(ServerEditionTrial.FLAG, true) },
    private val history: () -> ServerEditionHistory? = { MediaServerRepository.editionHistory },
) {
    /** A remembered file authorizes a pending choice only. The mounted player owns its own server lease. */
    class Automatic(val index: Int, @Volatile private var pending: (() -> Boolean)? = null) {
        fun current() = pending?.invoke() != false
        fun begin() {
            check(current()) { "Choose a server version to play." }
            pending = null
        }
    }

    private class Selection(
        context: PlaybackContext, server: MediaServerSelection,
        val digest: String, val viewer: PlaybackOwnerToken, val access: Any, val generation: Long,
        val owner: VortxNativeOwner, val video: String, val automatic: Automatic?,
    ) {
        val context = WeakReference(context)
        private val selection = WeakReference(server)
        // The player can release its lease before the final progress report runs.
        // Retain only the mounted file's live check, never the pending row or the reader.
        private var mountedCheck: (() -> Boolean)? = null
        fun mount() { mountedCheck = selection.get()?.current }

        fun current(currentAccess: Any?) = access === currentAccess && PlaybackOwnerEpoch.isCurrent(viewer) &&
            generation == MediaServerRepository.configurationBoundary.value &&
            runCatching { (mountedCheck ?: selection.get()?.current)?.invoke() == true }.getOrDefault(false)
    }

    private class Receipt(val point: ServerEditionHistory.Point, val viewer: PlaybackOwnerToken, val access: Any)
    // A Ready may overlap another lookup. Equal movie/episode contexts are separate launches.
    // Selection only references its context and server weakly, so abandoned files are not retained.
    private val pending = mutableListOf<Selection>()
    private var selected: Selection? = null
    private var receipt: Receipt? = null

    fun clear() { selected = null; receipt = null }
    fun forgetReceipt() { receipt = null }

    /** Read device consent on discovery's IO dispatcher. Ranking consults only this published cache. */
    fun prepare(owner: VortxNativeOwner) {
        if (enabled()) history()?.grant(owner.scope.accountID, owner.profileID)
    }

    private fun currentAccess(owner: VortxNativeOwner): Any? =
        history()?.grant(owner.scope.accountID, owner.profileID) ?: playbackAccess(owner.profileID)

    fun preferred(owner: VortxNativeOwner, context: PlaybackContext, candidates: List<MediaServerSelection>): Automatic? {
        val store = history()?.takeIf { enabled() }
        val grant = store?.grant(owner.scope.accountID, owner.profileID, cachedOnly = true)
        if (grant != null) {
            val video = ServerEditionHistory.video(owner, context)
            val previous = store.saved(grant, video)
            if (previous != null) {
                val index = candidates.indices.singleOrNull { i ->
                    val file = candidates[i].editionDigest ?: return@singleOrNull false
                    ServerEditionHistory.proof(grant, video, file) == previous.digest
                } ?: return null
                val viewer = PlaybackOwnerEpoch.capture() ?: return null
                return Automatic(index) {
                    enabled() && PlaybackOwnerEpoch.isCurrent(viewer) && history() === store &&
                        store.saved(grant, video) === previous
                }
            }
        }
        return if (candidates.size == 1 && !candidates.first().requiresEditionResume) Automatic(0) else null
    }

    /** Zero means no matching position. Null means a known position could not be verified.
     * A failed or cancelled lookup must leave the receipt available for a fresh tap. */
    fun selected(owner: VortxNativeOwner, context: PlaybackContext, server: MediaServerSelection,
                 automatic: Automatic? = null, requestedStartMs: Long? = null,
                 resolve: (JSONObject) -> JSONObject): Long? {
        fun noPosition(): Long { forgetReceipt(); return requestedStartMs ?: 0L }
        pending.removeAll { it.context.get().let { captured -> captured == null || captured === context } }
        if (!enabled() || context.nativeSessionRevision != owner.revision ||
            context.owner != PlaybackContext.Owner(owner.profileID, true) || context.videoId.isBlank()) return noPosition()
        val viewer = PlaybackOwnerEpoch.capture() ?: return noPosition()
        val access = currentAccess(owner) ?: return noPosition()
        val file = server.editionDigest ?: return noPosition()
        val generation = MediaServerRepository.configurationBoundary.value
        val video = ServerEditionHistory.video(owner, context)
        val device = access as? ServerEditionHistory.Grant
        val digest = if (device == null) ServerEditionHistory.digest("resume-v1", video, owner.revision, generation, file)
            else ServerEditionHistory.proof(device, video, file)
        val next = Selection(context, server, digest, viewer, access, generation, owner, video, automatic)
        if (!next.current(currentAccess(owner))) return noPosition()
        val local = receipt
        val previous = if (device != null) history()?.saved(device, video)
            else local?.takeIf { it.viewer === viewer && it.access === access }?.point
        if (previous == null || previous.digest != digest) {
            pending.add(next)
            return noPosition()
        }
        // A user-supplied time does not consume the saved point. The new player still has
        // to adopt its own pending selection before any progress can replace that point.
        if (requestedStartMs != null) {
            pending.add(next)
            return requestedStartMs
        }
        val request = JSONObject().put("kind", "edition_resume").put("version", 1)
            .put("profileId", owner.profileID).put("id", context.videoId)
            .put("selectedEdition", digest).put("recordedEdition", previous.digest)
            .put("offsetMs", previous.offset).put("durationMs", previous.duration).put("updatedAt", previous.updatedAt)
        // Older engines reject this query. Title-only history cannot establish an edition.
        val reply = query(resolve, request) ?: return null
        val offset = reply.integer("offsetMs") ?: return null
        if (reply.length() != 3 || reply.opt("kind") != "edition_resume" || reply.integer("version") != 1L ||
            (offset != 0L && offset != previous.offset) || !enabled() || !next.current(currentAccess(owner)) ||
            (if (device != null) history()?.saved(device, video) !== previous else receipt !== local)) return null
        pending.add(next)
        if (offset == 0L || device != null) forgetReceipt()
        return offset
    }

    fun begin(context: PlaybackContext) {
        val next = pending.firstOrNull { it.context.get() === context }
        if (next == null) {
            if (selected?.context?.get() !== context) clear()
            return
        }
        next.automatic?.begin()
        pending.remove(next)
        next.mount()
        selected = next
    }

    fun end(context: PlaybackContext) {
        if (selected?.context?.get() === context) selected = null
    }

    /** A switch within a mounted history session must not attribute the replacement's ticks to the old file. */
    private fun admitted(context: PlaybackContext): Selection? {
        val bound = selected ?: return null
        if (bound.context.get() !== context) return null
        if (enabled() && bound.current(currentAccess(bound.owner))) return bound
        clear()
        return null
    }

    fun beforeReport(context: PlaybackContext, resolve: (JSONObject) -> JSONObject): Long? {
        admitted(context) ?: return null
        receipt = null
        val prior = point(context, resolve) ?: return null
        if (prior.has("resume") && prior.isNull("resume")) return 0
        return prior.optJSONObject("resume")?.integer("updatedAt")?.takeIf { it > 0 }
    }

    fun afterReport(context: PlaybackContext, before: Long?, result: List<String>, offset: Long, duration: Long,
                    resolve: (JSONObject) -> JSONObject) {
        if (before == null || result.singleOrNull()?.let { JSONObject(it).opt("ok") } != true) return
        val bound = admitted(context) ?: return
        val reply = point(context, resolve) ?: return
        if (admitted(context) !== bound) return
        val grant = bound.access as? ServerEditionHistory.Grant
        if (reply.has("resume") && reply.isNull("resume")) {
            if (grant != null) history()?.record(grant, bound.video, null, before)
            return
        }
        val point = reply.optJSONObject("resume") ?: return
        val stamp = point.integer("updatedAt") ?: return
        if (offset <= 0 || offset >= duration || stamp <= before || point.integer("offsetMs") != offset ||
            point.integer("durationMs") != duration) return
        val confirmed = ServerEditionHistory.Point(bound.digest, offset, duration, stamp)
        if (grant == null) receipt = Receipt(confirmed, bound.viewer, bound.access)
        else history()?.record(grant, bound.video, confirmed, before)
    }

    fun completed(context: PlaybackContext) {
        val bound = admitted(context) ?: return
        val grant = bound.access as? ServerEditionHistory.Grant
        if (grant != null) history()?.record(grant, bound.video, null, Long.MAX_VALUE)
        clear()
    }

    private fun point(context: PlaybackContext, resolve: (JSONObject) -> JSONObject) =
        query(resolve, JSONObject().put("kind", "resume_point").put("id", context.videoId))
            ?.takeIf { it.opt("kind") == "resume_point" }

    private fun query(resolve: (JSONObject) -> JSONObject, request: JSONObject) = try {
        resolve(request)
    } catch (cancelled: kotlinx.coroutines.CancellationException) {
        throw cancelled
    } catch (_: Exception) { null }

    private fun JSONObject.integer(key: String): Long? = when (val value = opt(key)) {
        is Int -> value.toLong()
        is Long -> value
        else -> null
    }
}
