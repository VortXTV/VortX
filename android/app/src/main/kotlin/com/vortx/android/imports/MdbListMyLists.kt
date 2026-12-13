package com.vortx.android.imports

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.home.ImportedCatalogs
import com.vortx.android.home.ImportedListCatalog
import com.vortx.android.home.ImportedListProvider
import com.vortx.android.metadata.MetadataProviderKeys
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ratings.MdbListClient
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** What the My MDBList lists screen shows. */
internal data class MdbListMyListsState(
    val lists: List<MdbListUserList> = emptyList(),
    val quota: MdbListQuota? = null,
    val phase: Phase = Phase.Idle,
    val shownIds: List<Int> = emptyList(),
    val loadingRows: Set<Int> = emptySet(),
    val rowFailure: MdbListFailure? = null,
) {
    sealed interface Phase {
        data object Idle : Phase
        data object Loading : Phase
        data object Loaded : Phase
        data object Kids : Phase
        data class Failed(val failure: MdbListFailure) : Phase
    }

    val remainingSlots: Int get() = (MdbListUserLists.MAX_SHOWN_LISTS - shownIds.size).coerceAtLeast(0)
}

/**
 * The viewer's own MDBList lists as Home rows, read with the API key they already saved for ratings. Kotlin twin
 * of Apple `MDBListMyListsModel` (app/SourcesShared/MDBListMyLists.swift).
 *
 * - Rows are LIVE and memory only: their titles are never written to preferences, a backup or the account. Only
 *   the choice of lists is kept, under [MdbListUserLists.SHOWN_LISTS_KEY] (device-local).
 * - Nothing is fetched until the viewer picks a list, and nothing at all on a Kids profile.
 * - Every request goes to api.mdblist.com through [MdbListClient.userListsTransport], which refuses redirects.
 * - A key change (typed, cleared, or another account's key after a profile switch) drops every row at once, and
 *   only lists the current key's `/lists/user` returns are ever read, so one account's list never shows under
 *   another.
 *
 * Every state change runs on [dispatcher] (the main thread in the app), the same single-owner rule Apple gets from
 * `@MainActor`; network and key reads hop off inside the transport and [readKey].
 */
internal class MdbListMyListsModel(
    private val prefs: SharedPreferences,
    private val readKey: suspend () -> String?,
    private val isKids: () -> Boolean,
    private val transport: MdbListTransport,
    private val resolve: suspend (List<MdbListItemEntry>) -> List<MetaItem>,
    private val publish: (List<ImportedListCatalog>) -> Unit,
    dispatcher: CoroutineDispatcher,
    private val clock: () -> Long = System::currentTimeMillis,
) {
    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val _state = MutableStateFlow(
        MdbListMyListsState(shownIds = MdbListUserLists.decodeShownLists(prefs.getString(MdbListUserLists.SHOWN_LISTS_KEY, null))),
    )
    val state: StateFlow<MdbListMyListsState> = _state.asStateFlow()

    private val started = AtomicBoolean(false)
    private var work: Job? = null
    private var generation = 0
    private var keyFingerprint: String? = null
    private var lastRowsRefresh: Long? = null
    private val rows = linkedMapOf<Int, ImportedListCatalog>()

    private enum class RowMode { NONE, MISSING, ALL }

    // Strong reference: Android only weakly retains preference listeners.
    private val profileListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == ProfileStore.ACTIVE_KIDS_KEY || key == ProfileStore.ACTIVE_PROFILE_KEY) {
            scope.launch { credentialsChanged() }
        }
    }

    /** Begin following key and profile changes and paint the chosen rows. Safe to call more than once. */
    fun start(keyRevision: StateFlow<Long>? = null) {
        if (!started.compareAndSet(false, true)) return
        prefs.registerOnSharedPreferenceChangeListener(profileListener)
        keyRevision?.let { revision ->
            scope.launch { revision.drop(1).collect { credentialsChanged() } }
        }
        if (_state.value.shownIds.isNotEmpty()) schedule(fetchLists = true, rowMode = RowMode.ALL, throttled = true)
    }

    /** The picker opened: read the viewer's lists and any chosen row not yet on Home. */
    fun loadForPicker() = schedule(fetchLists = true, rowMode = RowMode.MISSING, throttled = false)

    /** The viewer asked for fresh lists and rows. */
    fun refreshNow() = schedule(fetchLists = true, rowMode = RowMode.ALL, throttled = false)

    /** Show or hide one list. Hiding drops its row at once with no request; showing reads only that list. */
    fun setShown(id: Int, shown: Boolean) {
        if (id <= 0) return
        scope.launch {
            val next = _state.value.shownIds.filterNot { it == id } + if (shown) listOf(id) else emptyList()
            _state.update { it.copy(shownIds = next) }
            prefs.edit().putString(MdbListUserLists.SHOWN_LISTS_KEY, MdbListUserLists.encodeShownLists(next)).apply()
            if (!shown) {
                rows.remove(id)
                publishRows()
            } else {
                schedule(fetchLists = _state.value.lists.isEmpty(), rowMode = RowMode.MISSING, throttled = false)
            }
        }
    }

    private suspend fun credentialsChanged() {
        val current = (MdbListUserLists.usableKey(readKey()) as? MdbListResult.Success)?.value?.let(MdbListUserLists::keyFingerprint)
        if (current != keyFingerprint || isKids()) dropEverything()
        keyFingerprint = current
        schedule(fetchLists = true, rowMode = RowMode.ALL, throttled = false)
    }

    private fun dropEverything() {
        work?.cancel()
        generation += 1
        rows.clear()
        lastRowsRefresh = null
        _state.update { it.copy(lists = emptyList(), quota = null, loadingRows = emptySet(), rowFailure = null) }
        publishRows()
    }

    private fun schedule(fetchLists: Boolean, rowMode: RowMode, throttled: Boolean) {
        scope.launch {
            val last = lastRowsRefresh
            if (throttled && last != null && clock() - last < REFRESH_INTERVAL_MS) return@launch
            work?.cancel()
            generation += 1
            val ticket = generation
            work = scope.launch { perform(ticket, fetchLists, rowMode) }
        }
    }

    private fun CoroutineScope.isCurrent(ticket: Int): Boolean = ticket == generation && isActive

    private suspend fun CoroutineScope.perform(ticket: Int, fetchLists: Boolean, rowMode: RowMode) {
        if (isKids()) {
            rows.clear()
            publishRows()
            _state.update { it.copy(phase = MdbListMyListsState.Phase.Kids) }
            return
        }
        val key = when (val usable = MdbListUserLists.usableKey(readKey())) {
            is MdbListResult.Success -> usable.value
            is MdbListResult.Failure -> {
                keyFingerprint = null
                rows.clear()
                publishRows()
                _state.update { it.copy(lists = emptyList(), quota = null, phase = MdbListMyListsState.Phase.Failed(usable.failure)) }
                return
            }
        }
        if (!isCurrent(ticket)) return
        val fingerprint = MdbListUserLists.keyFingerprint(key)
        if (fingerprint != keyFingerprint) {
            rows.clear()
            _state.update { it.copy(lists = emptyList(), quota = null) }
            publishRows()
            keyFingerprint = fingerprint
        }

        if (fetchLists || _state.value.lists.isEmpty()) {
            _state.update { it.copy(phase = MdbListMyListsState.Phase.Loading) }
            val result = MdbListUserLists.fetchMyLists(key, transport)
            if (!isCurrent(ticket)) return
            when (result) {
                is MdbListResult.Success -> _state.update {
                    it.copy(lists = result.value.lists, quota = result.value.quota ?: it.quota, phase = MdbListMyListsState.Phase.Loaded)
                }
                is MdbListResult.Failure -> {
                    _state.update { it.copy(phase = MdbListMyListsState.Phase.Failed(result.failure), quota = spent(it.quota, result.failure)) }
                    // A refused key or account can no longer read these lists; a busy or offline moment can.
                    if (result.failure == MdbListFailure.INVALID_KEY || result.failure == MdbListFailure.FORBIDDEN) {
                        rows.clear()
                        publishRows()
                    }
                    return
                }
            }
        }

        val lists = _state.value.lists
        val shown = MdbListUserLists.effectiveShown(_state.value.shownIds, lists.map { it.id })
        rows.keys.retainAll(shown.toSet())
        publishRows()
        if (rowMode == RowMode.NONE) return

        _state.update { it.copy(rowFailure = null) }
        var failure: MdbListFailure? = null
        for (id in shown) {
            if (rowMode == RowMode.MISSING && rows.containsKey(id)) continue
            val list = lists.firstOrNull { it.id == id } ?: continue
            _state.update { it.copy(loadingRows = it.loadingRows + id) }
            val read = MdbListUserLists.fetchItems(id, key, MdbListUserLists.ITEM_CAP, transport)
            if (!isCurrent(ticket)) return
            when (read) {
                is MdbListResult.Success -> {
                    _state.update { it.copy(quota = read.value.quota ?: it.quota) }
                    val items = resolve(read.value.entries)
                    if (!isCurrent(ticket)) return
                    if (items.isEmpty()) rows.remove(id) else rows[id] = catalog(list, items)
                    _state.update { it.copy(loadingRows = it.loadingRows - id) }
                    publishRows()
                }
                is MdbListResult.Failure -> {
                    failure = read.failure
                    _state.update { it.copy(loadingRows = it.loadingRows - id, rowFailure = read.failure, quota = spent(it.quota, read.failure)) }
                }
            }
            // Out of requests or no longer allowed: stop here and keep the rows already on Home.
            if (failure == MdbListFailure.DAILY_LIMIT || failure == MdbListFailure.RATE_LIMITED || failure == MdbListFailure.INVALID_KEY) break
        }
        if (rowMode == RowMode.ALL && failure == null) lastRowsRefresh = clock()
    }

    /** The daily limit means nothing is left today, whatever the last successful answer said. */
    private fun spent(quota: MdbListQuota?, failure: MdbListFailure): MdbListQuota? =
        if (failure == MdbListFailure.DAILY_LIMIT) (quota ?: MdbListQuota(null, 0, null)).copy(remaining = 0) else quota

    /** Hands the rows to Home in the viewer's MDBList order. */
    private fun publishRows() {
        val snapshot = _state.value
        val ordered = MdbListUserLists.effectiveShown(snapshot.shownIds, snapshot.lists.map { it.id }).mapNotNull { rows[it] }
        publish(ordered)
    }

    companion object {
        /** Rows are read again at most this often unless the viewer asks. */
        const val REFRESH_INTERVAL_MS = 30L * 60L * 1000L

        fun catalog(list: MdbListUserList, items: List<MetaItem>) = ImportedListCatalog(
            id = list.rowId,
            title = list.name,
            provider = ImportedListProvider.MDBLIST,
            sourceUrl = list.sourceUrl,
            items = items,
        )

        @Volatile private var instance: MdbListMyListsModel? = null

        fun sharedOrNull(): MdbListMyListsModel? = instance

        fun shared(context: Context): MdbListMyListsModel = instance ?: synchronized(this) {
            instance ?: run {
                val app = context.applicationContext
                MdbListMyListsModel(
                    prefs = app.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE),
                    readKey = { withContext(Dispatchers.IO) { MetadataProviderKeys(app).value(MetadataProviderKeys.Slot.MDBLIST) } },
                    isKids = {
                        app.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
                            .getBoolean(ProfileStore.ACTIVE_KIDS_KEY, false)
                    },
                    transport = MdbListClient.userListsTransport,
                    resolve = { entries -> MdbListUserListFetcher.resolve(app, entries) },
                    publish = { live -> ImportedCatalogs.shared(app).publishMdbListLive(live) },
                    dispatcher = Dispatchers.Main.immediate,
                ).also { instance = it }
            }
        }
    }
}
