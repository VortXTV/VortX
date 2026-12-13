package com.vortx.android.engine

import com.vortx.android.config.RemoteConfig
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.mediaserver.MediaServerSelection
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import java.lang.ref.WeakReference
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import org.json.JSONArray
import org.json.JSONObject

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

/** One process-local receipt, under the repository monitor. Never persist or sync server identity. */
internal class ServerEditionResume(
    private val playbackAccess: (String) -> Any? = ServerEditionTrial.local::access,
    private val enabled: () -> Boolean = { RemoteConfig.isFeatureOn(ServerEditionTrial.FLAG, true) },
) {
    private class Selection(
        context: PlaybackContext, server: MediaServerSelection,
        val digest: String, val viewer: PlaybackOwnerToken, val access: Any, val generation: Long,
    ) {
        val context = WeakReference(context)
        private val selection = WeakReference(server)
        fun current(currentAccess: Any?) = access === currentAccess && PlaybackOwnerEpoch.isCurrent(viewer) &&
            generation == MediaServerRepository.configurationBoundary.value &&
            runCatching { selection.get()?.current?.invoke() == true }.getOrDefault(false)
    }

    private class Receipt(val digest: String, val viewer: PlaybackOwnerToken, val access: Any,
                          val offset: Long, val duration: Long, val updatedAt: Long)
    private var selected: Selection? = null
    private var receipt: Receipt? = null

    fun clear() { selected = null; receipt = null }

    /** The foreground resolver mints a distinct context even for a repeat selection of the same row. */
    fun selected(owner: VortxNativeOwner, context: PlaybackContext, server: MediaServerSelection,
                 resolve: (JSONObject) -> JSONObject): Long {
        val previous = receipt
        clear()
        if (!enabled() || context.nativeSessionRevision != owner.revision ||
            context.owner != PlaybackContext.Owner(owner.profileID, true) || context.videoId.isBlank()) return 0
        val viewer = PlaybackOwnerEpoch.capture() ?: return 0
        val access = playbackAccess(owner.profileID) ?: return 0
        val file = server.editionDigest ?: return 0
        val generation = MediaServerRepository.configurationBoundary.value
        val facts = JSONArray(listOf("resume-v1", owner.scope.digest, owner.profileID, owner.revision, generation,
            context.type, context.contentId, context.videoId, context.season, context.episode, file))
        val digest = MessageDigest.getInstance("SHA-256").digest(facts.toString().toByteArray(Charsets.UTF_8))
            .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        val next = Selection(context, server, digest, viewer, access, generation)
        if (!next.current(playbackAccess(owner.profileID))) return 0
        selected = next
        if (previous == null || previous.viewer !== viewer || previous.access !== access || previous.digest != digest) return 0
        val request = JSONObject().put("kind", "edition_resume").put("version", 1)
            .put("profileId", owner.profileID).put("id", context.videoId)
            .put("selectedEdition", digest).put("recordedEdition", previous.digest)
            .put("offsetMs", previous.offset).put("durationMs", previous.duration).put("updatedAt", previous.updatedAt)
        // Older engines reject this query. Title-only history cannot establish an edition.
        val reply = query(resolve, request) ?: return 0
        if (reply.length() != 3 || reply.opt("kind") != "edition_resume" || reply.integer("version") != 1L ||
            reply.integer("offsetMs") != previous.offset || !enabled() || !next.current(playbackAccess(owner.profileID))) return 0
        receipt = previous
        return previous.offset
    }

    fun begin(context: PlaybackContext) {
        if (selected?.context?.get() !== context) clear()
    }

    fun end(context: PlaybackContext) {
        if (selected?.context?.get() === context) selected = null
    }

    /** A switch within a mounted history session must not attribute the replacement's ticks to the old file. */
    private fun admitted(context: PlaybackContext): Selection? {
        val bound = selected ?: return null
        if (bound.context.get() !== context) return null
        if (enabled() && bound.current(playbackAccess(context.owner.profileId))) return bound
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
        if (before == null || offset <= 0 || offset >= duration ||
            result.singleOrNull()?.let { JSONObject(it).opt("ok") } != true) return
        val bound = admitted(context) ?: return
        val point = point(context, resolve)?.optJSONObject("resume") ?: return
        val stamp = point.integer("updatedAt") ?: return
        if (stamp > before && point.integer("offsetMs") == offset && point.integer("durationMs") == duration &&
            admitted(context) === bound) receipt = Receipt(bound.digest, bound.viewer, bound.access, offset, duration, stamp)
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
