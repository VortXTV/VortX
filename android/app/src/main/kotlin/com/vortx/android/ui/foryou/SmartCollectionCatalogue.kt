package com.vortx.android.ui.foryou

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.ContinueWatchingSnapshot
import com.vortx.android.foryou.ForYouQuery
import com.vortx.android.foryou.ForYouTmdb.Discovery
import com.vortx.android.foryou.ForYouSource
import com.vortx.android.foryou.SmartCollection
import com.vortx.android.foryou.SmartCollectionRules
import com.vortx.android.foryou.SmartWatched
import com.vortx.android.foryou.smartWatched
import com.vortx.android.foryou.visibleTitles
import com.vortx.android.model.MetaItem
import java.time.LocalDate
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal enum class SmartResult { UNREQUESTED, INVALID, LOADING, FAILED, HISTORY_UNAVAILABLE, READY }
internal data class SmartCollectionRow(val status: SmartResult, val items: List<MetaItem> = emptyList())

/** One screen, one viewer. Title identity is the actual date-bound Discover query, independent of
 * collection name, pin, id and the local watched filter. No approximate matching on card summaries. */
internal class SmartCollectionCatalogue(
    private val day: LocalDate,
    val current: () -> Boolean,
    private val fetch: suspend (String?, String?) -> Discovery,
) {
    data class Data(
        internal val publisher: Any,
        val rows: Map<ForYouSource.Discover, Discovery?> = emptyMap(),
        val loading: ForYouSource.Discover? = null,
        val watched: SmartWatched? = null,
    )

    private val publisher = Any()
    val data = MutableStateFlow(Data(publisher))
    private val serial = Mutex()

    fun history(expected: ContinueWatchingOwner, snapshot: ContinueWatchingSnapshot?) {
        if (!current()) return
        val watched = smartWatched(expected, snapshot)
        data.update { it.copy(watched = watched) }
    }

    fun query(rules: SmartCollectionRules) = ForYouQuery.collectionSource(rules, day)
    fun savedQueries(collections: List<SmartCollection>) = collections.associateBy { query(it.rules) }
    private fun valid(rules: SmartCollectionRules) = (rules.yearFrom ?: 0) <= (rules.yearTo ?: Int.MAX_VALUE)

    fun row(rules: SmartCollectionRules, snapshot: Data = data.value): SmartCollectionRow {
        if (snapshot.publisher !== publisher || !current() || !valid(rules)) return SmartCollectionRow(SmartResult.INVALID)
        val key = query(rules)
        val raw = snapshot.rows[key] ?: return SmartCollectionRow(when {
            snapshot.loading == key -> SmartResult.LOADING
            key in snapshot.rows -> SmartResult.FAILED
            else -> SmartResult.UNREQUESTED
        })
        val visible = rules.visibleTitles(raw.items, snapshot.watched) ?: return SmartCollectionRow(SmartResult.HISTORY_UNAVAILABLE)
        if (raw.incomplete && visible.isEmpty()) {
            return SmartCollectionRow(if (snapshot.loading == key) SmartResult.LOADING else SmartResult.FAILED)
        }
        return SmartCollectionRow(SmartResult.READY, visible)
    }

    /** Saved rows and deliberate previews share one serial loader. A queued edit can lose authority
     * before issue, and even an uncooperative fetch cannot publish after cancellation or retirement. */
    suspend fun load(rules: SmartCollectionRules, retryFailed: Boolean = false,
                     requested: () -> Boolean = { true }) = serial.withLock {
        currentCoroutineContext().ensureActive()
        val key = query(rules)
        if (!valid(rules) || !current() || !requested()) return@withLock
        val rows = data.value.rows
        if (key in rows && (!retryFailed || row(rules).status != SmartResult.FAILED)) return@withLock
        data.update { it.copy(loading = key) }
        try {
            val items = try {
                fetch(key.movie, key.tv)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                null
            }
            currentCoroutineContext().ensureActive()
            if (current() && requested()) data.update { it.copy(rows = it.rows + (key to items)) }
        } finally {
            data.update { it.copy(loading = null) }
        }
    }
}
