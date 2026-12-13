package com.vortx.android.engine

import com.vortx.android.config.RemoteConfig
import com.vortx.android.diagnostics.DiagnosticsLog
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
    val enabled: () -> Boolean = { RemoteConfig.isFeatureOn(FLAG_KEY, false) && DiagnosticsLog.probeEnabled },
    private val bindings: VortxRuntimeBindings = VortxJniBindings,
    private val report: (String) -> Unit = { message -> DiagnosticsLog.probe("sources") { message } },
    private val timeoutMs: Long = 250,
) {
    companion object {
        const val FLAG_KEY = "sourceOrderComparison"
        val shared = VortxRankingShadow()
        private const val MAX_ROWS = 64

        fun bounded(groups: List<StreamGroup>): Boolean =
            groups.size <= MAX_ROWS && groups.sumOf { it.streams.size.toLong() } in 2L..MAX_ROWS
    }

    class Input(
        val eligible: List<StreamGroup>,
        val displayed: List<StreamGroup>,
        val series: Boolean,
        val owner: PlaybackOwnerToken,
    )

    private val busy = AtomicBoolean()

    /** The viewer's scope owns the job. A slow synchronous call holds the single slot until it returns. */
    fun compare(scope: CoroutineScope, input: Input, current: () -> Boolean): Job? {
        if (!enabled() || !busy.compareAndSet(false, true)) return null
        return scope.launch {
            if (!enabled() || !current() || !PlaybackOwnerEpoch.isCurrent(input.owner)) return@launch
            val start = System.nanoTime()
            val result = withTimeoutOrNull(timeoutMs) {
                withContext(Dispatchers.Default) {
                    try {
                        compareOrder(input)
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
            if (elapsed < timeoutMs && current() && enabled() && PlaybackOwnerEpoch.isCurrent(input.owner)) {
                report("source_order $result durationMs=$elapsed")
            }
        }.also { it.invokeOnCompletion { busy.set(false) } }
    }

    private class Row(val group: StreamGroup, val source: StreamSource) {
        fun matches(other: Row): Boolean = group.addon == other.group.addon &&
            group.base == other.group.base && source === other.source
    }

    private fun rows(groups: List<StreamGroup>): List<Row>? {
        if (!bounded(groups)) return null
        return groups.flatMap { group -> group.streams.filterNot { it.isYouTubeTrailer }.map { Row(group, it) } }
            .takeIf { it.size >= 2 }
    }

    private suspend fun compareOrder(input: Input): String? {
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
            val (tokens, instant) = StreamRanking.comparisonTokens(row)
            streams.put(JSONObject().put("title", tokens))
            cached.put(instant)
        }
        val request = JSONObject().put("kind", "streams").put("streams", streams).put("cached", cached)
            .put("contentKind", if (input.series) "series" else "movie").put("prefs", JSONObject()).toString()
        currentCoroutineContext().ensureActive()
        if (!enabled() || !PlaybackOwnerEpoch.isCurrent(input.owner)) return null
        val raw = VortxNativeRuntime.create(bindings, "comparison", "Comparison").use { it.resolve(request) }
        currentCoroutineContext().ensureActive()
        require(raw.length <= 128 * 1024)
        val response = OHJson.Obj(raw.toByteArray())
        require(response.keys == setOf("kind", "ranked") && response.text("kind") == "streams")
        val ranked = OHJson.array(response.raw("ranked"))
        require(ranked.size == order.size)
        val seen = BooleanArray(order.size)
        var agreeing = 0
        ranked.forEachIndexed { position, bytes ->
            val index = OHJson.integer(OHJson.Obj(bytes).raw("raw_index"))
            require(index < order.size && !seen[index.toInt()])
            seen[index.toInt()] = true
            if (index.toInt() == order[position]) agreeing++
        }
        return "compared=${order.size} agreeing=$agreeing rejected=0"
    }
}
