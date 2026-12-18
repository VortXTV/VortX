package com.vortx.android.engine

import com.vortx.android.config.RemoteConfig
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.model.MediaType
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject

/** Compare the displayed order with a default video profile. No pick, provider or account operations. */
internal class VortxRankingShadow(
    enabled: (() -> Boolean)? = null,
    private val bindings: VortxRuntimeBindings = VortxJniBindings,
    private val report: (String) -> Unit = { message -> DiagnosticsLog.probe("sources") { message } },
    private val timeoutMs: Long = 250,
    private val gradeEnabled: () -> Boolean = { false },
) {
    enum class Mode { LEGACY, GRADE }

    private val injected = enabled

    fun enabled(): Boolean = mode() != null

    fun mode(): Mode? {
        if (injected != null) {
            if (!injected()) return null
            return if (gradeEnabled()) Mode.GRADE else Mode.LEGACY
        }
        // Both switches must come from one validated configuration.
        val config = RemoteConfig.current()
        if (!config.isFeatureOn(FLAG_KEY, false) || !DiagnosticsLog.probeEnabled) return null
        return if (config.isFeatureOn(GRADE_KEY, false)) Mode.GRADE else Mode.LEGACY
    }

    companion object {
        const val FLAG_KEY = "sourceOrderComparison"
        const val GRADE_KEY = "sourceGradeComparison"
        val shared = VortxRankingShadow()
        private const val MAX_ROWS = 64

        fun capture(eligible: List<StreamGroup>, displayed: List<StreamGroup>, owner: PlaybackOwnerToken,
                    mode: Mode, type: MediaType?, target: String?): Input? {
            val series = when (mode) {
                Mode.LEGACY -> target != null
                Mode.GRADE -> when (type) {
                    MediaType.MOVIE -> false
                    MediaType.SERIES -> if (target.isNullOrBlank()) return null else true
                    else -> return null
                }
            }
            val before = count(eligible)
            val after = count(displayed)
            if (before < 2 || after < 2) return null
            // Never query a prefix. Keep only the display identity used by the publication
            // fence, so the original source order cannot escape through a skipped comparison.
            if (before > MAX_ROWS || after > MAX_ROWS) {
                return Input(emptyList(), displayed, series, owner, mode, overLimit = true)
            }
            return Input(eligible, displayed, series, owner, mode)
        }

        private fun count(groups: List<StreamGroup>): Long =
            if (groups.size > MAX_ROWS) MAX_ROWS + 1L else groups.sumOf { it.streams.size.toLong() }

        fun bounded(groups: List<StreamGroup>): Boolean = count(groups) in 2L..MAX_ROWS
    }

    class Input(
        val eligible: List<StreamGroup>,
        val displayed: List<StreamGroup>,
        val series: Boolean,
        val owner: PlaybackOwnerToken,
        val mode: Mode = Mode.LEGACY,
        val overLimit: Boolean = false,
    )

    private val busy = AtomicBoolean()

    /** The viewer's scope owns the job. A slow synchronous call holds the single slot until it returns. */
    fun compare(scope: CoroutineScope, input: Input, current: () -> Boolean): Job? {
        fun admitted() = mode() == input.mode && PlaybackOwnerEpoch.isCurrent(input.owner)
        if (!admitted() || !busy.compareAndSet(false, true)) return null
        return scope.launch {
            if (!admitted() || !current()) return@launch
            val category = if (input.mode == Mode.GRADE) "source_grade" else "source_order"
            if (input.overLimit) {
                // Count only feature candidates. Look only for a pair, off the publication thread.
                val comparable = withContext(Dispatchers.Default) {
                    input.displayed.asSequence().flatMap { it.streams.asSequence() }
                        .filter { it.isFeatureCandidate }.take(2).count() == 2
                }
                if (comparable && admitted() && current()) report("$category skipped=over_limit")
                return@launch
            }
            // The publication witness belongs to the caller. Keep the timeout job when hopping back.
            val caller = currentCoroutineContext().minusKey(Job)
            val start = System.nanoTime()
            val result = withTimeoutOrNull(timeoutMs) {
                withContext(Dispatchers.Default) {
                    try {
                        compareOrder(input) { withContext(caller) { admitted() && current() } }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        "compared=0 agreeing=0 rejected=1"
                    } catch (_: LinkageError) {
                        "compared=0 agreeing=0 rejected=1"
                    }
                }
            } ?: return@launch
            currentCoroutineContext().ensureActive()
            val elapsed = (System.nanoTime() - start) / 1_000_000
            if (elapsed < timeoutMs && current() && admitted()) {
                report("$category $result durationMs=$elapsed")
            }
        }.also { it.invokeOnCompletion { busy.set(false) } }
    }

    private class Row(val group: StreamGroup, val source: StreamSource) {
        fun matches(other: Row): Boolean = group.addon == other.group.addon &&
            group.base == other.group.base && source === other.source
    }

    private fun rows(groups: List<StreamGroup>): List<Row>? {
        if (!bounded(groups)) return null
        return groups.flatMap { group -> group.streams.filter { it.isFeatureCandidate }.map { Row(group, it) } }
            .takeIf { it.size >= 2 }
    }

    private suspend fun compareOrder(input: Input, current: suspend () -> Boolean): String? {
        val grades = input.mode == Mode.GRADE
        val before = rows(input.eligible) ?: return null
        val shown = rows(input.displayed) ?: return null
        if (before.size != shown.size) return null
        // Preserve occurrences even for tied labels, repeated instances and different files in one pack.
        val used = BooleanArray(before.size)
        val order = shown.map { row ->
            val index = before.indices.firstOrNull { !used[it] && before[it].matches(row) } ?: return null
            used[index] = true
            index
        }
        val streams = JSONArray()
        val cached = JSONArray()
        for (original in before) {
            val row = original.source
            if (row.title.length > 1024 || (row.description?.length ?: 0) > 1024 ||
                (row.quality?.length ?: 0) > 1024 || (row.filename?.length ?: 0) > 1024) return null
            val (tokens, instant) = StreamRanking.comparisonTokens(row, grades)
            streams.put(JSONObject().put("title", tokens))
            cached.put(instant)
        }
        val kind = if (grades) "compare_streams" else "streams"
        val request = JSONObject().put("kind", kind).put("streams", streams).put("cached", cached)
            .put("contentKind", if (input.series) "series" else "movie")
        if (grades) request.put("version", 1) else request.put("prefs", JSONObject())
        currentCoroutineContext().ensureActive()
        if (!current() || mode() != input.mode || !PlaybackOwnerEpoch.isCurrent(input.owner)) return null
        val raw = VortxNativeRuntime.create(bindings, "comparison", "Comparison").use {
            if (!current() || mode() != input.mode || !PlaybackOwnerEpoch.isCurrent(input.owner)) return null
            currentCoroutineContext().ensureActive()
            it.resolve(request.toString())
        }
        currentCoroutineContext().ensureActive()
        require(raw.length <= 128 * 1024)
        val response = OHJson.Obj(raw.toByteArray())
        require(response.text("kind") == kind)
        val ranked = if (grades) {
            require(response.keys == setOf("kind", "version", "order") && OHJson.integer(response.raw("version")) == 1L)
            OHJson.array(response.raw("order"))
        } else {
            require(response.keys == setOf("kind", "ranked"))
            OHJson.array(response.raw("ranked"))
        }
        require(ranked.size == order.size)
        val seen = BooleanArray(order.size)
        var agreeing = 0
        ranked.forEachIndexed { position, bytes ->
            val index = OHJson.integer(if (grades) bytes else OHJson.Obj(bytes).raw("raw_index"))
            require(index < order.size && !seen[index.toInt()])
            seen[index.toInt()] = true
            if (index.toInt() == order[position]) agreeing++
        }
        return "compared=${order.size} agreeing=$agreeing rejected=0"
    }
}
