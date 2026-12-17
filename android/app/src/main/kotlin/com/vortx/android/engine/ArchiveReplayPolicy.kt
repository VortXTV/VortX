package com.vortx.android.engine

import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import org.json.JSONObject

/** Numbers identify process-local comparisons only. Server ids, metadata and locations stay in the adapter. */
internal class ArchiveReplayPolicy(
    private val profileId: String,
    val current: () -> Boolean,
    private val resolve: (JSONObject) -> JSONObject,
) {
    private companion object {
        val handles = AtomicLong()
        fun fresh() = handles.incrementAndGet().also { check(it > 0L) }
    }

    /** Created for a new decoder load, independently of any guide selection or tap. */
    class Mount { val reference = fresh() }

    private val owner = fresh()

    /** One selection under this native owner, on one provider channel, for one exact occurrence. */
    inner class Selection internal constructor(private val start: Long, private val end: Long) {
        private val provider = fresh()
        private val event = fresh()

        /** Called only after the adapter revalidates the exact recording and its single clear original. */
        fun approve(
            authorizedStart: Long, authorizedEnd: Long, serverDateMs: Long, ageMs: Long,
            explicitReplay: Boolean, clearOriginal: Boolean,
        ): Boolean {
            if (!explicitReplay || !clearOriginal || start < 0 || end <= start || end > serverDateMs ||
                start != authorizedStart || end != authorizedEnd || ageMs !in 0L..30_000L || !current()) return false
            return confirm(authorizedStart, authorizedEnd, serverDateMs, ageMs, mount = null)
        }

        /** Only the currently mounted clear, dated DVR window can attest to an in-progress broadcast. */
        fun approveStartOver(mount: Mount, first: Long, edge: Long, now: Long, clearOriginal: Boolean): Boolean {
            if (!clearOriginal || first <= 0L || first > start || start % 1000L != 0L || end % 1000L != 0L ||
                edge <= start || edge / 1000L * 1000L <= start || edge > now || now >= end ||
                now - edge !in 0L..30_000L || !current()) return false
            return confirm(first, edge, now, now - edge, mount)
        }

        private fun confirm(first: Long, edge: Long, serverDateMs: Long, ageMs: Long, mount: Mount?): Boolean {
            val recording = mount?.reference ?: fresh()
            val request = JSONObject().put("kind", "archive_replay").put("version", 1)
                .put("profileId", profileId).put("explicitReplay", true).put("clearOriginal", true)
                .put("currentOwner", owner).put("currentProvider", provider)
                .put("selectedOwner", owner).put("selectedProvider", provider)
                .put("selectedEvent", event).put("authorizedEvent", event)
                .put("selectedStartMs", start).put("selectedEndMs", end)
                .put("authorizedStartMs", start).put("authorizedEndMs", end)
                .put("recordingRef", recording).put("archiveStartMs", first).put("archiveEndMs", edge)
                .put("serverDateMs", serverDateMs).put("clockAgeMs", ageMs)
            if (mount != null) request.put("action", "start_over").put("mountedSeekableRef", mount.reference)
            val reply = try {
                resolve(request)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                return false
            } catch (_: LinkageError) {
                return false
            }
            fun exact(key: String, expected: Long) = when (val value = reply.opt(key)) {
                is Long -> value == expected
                is Int -> value.toLong() == expected
                else -> false
            }
            return reply.length() == 5 && reply.opt("kind") == "archive_replay" &&
                exact("version", 1) && exact("recordingRef", recording) &&
                exact("startMs", start) && exact("endMs", if (mount != null) edge / 1000L * 1000L else end) && current()
        }
    }
}
