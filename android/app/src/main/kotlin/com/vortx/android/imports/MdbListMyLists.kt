package com.vortx.android.imports

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.SharedPreferences
import android.os.Bundle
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
 * - The requests are the viewer's own small daily MDBList allowance, shared with ratings. Syncs and profile
 *   switches that keep the same key read nothing ([MdbListUserLists.credentialChange]); rows are read again by
 *   themselves only when the app comes back to the foreground, at most every half hour.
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
    /** The last full read of the rows, or the last automatic attempt, so a failing service is not asked again on every return. */
    private var lastRowsRefresh: Long? = null
    private var pickerOpen = false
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
    fun loadForPicker() {
        scope.launch { pickerOpen = true }
        schedule(fetchLists = true, rowMode = RowMode.MISSING, throttled = false)
    }

    /** The picker left the screen: a later key change with nothing chosen waits until it opens again. */
    fun pickerClosed() {
        scope.launch { pickerOpen = false }
    }

    /** The app came back to the foreground: read the chosen rows again if the last read is half an hour old. */
    fun appForegrounded() = schedule(fetchLists = true, rowMode = RowMode.ALL, throttled = true)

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

    /** A sync, key edit or profile switch. Only a real change of key reads anything (see [MdbListUserLists.credentialChange]). */
    private suspend fun credentialsChanged() {
        val kids = isKids()
        val current = if (kids) null else {
            (MdbListUserLists.usableKey(readKey()) as? MdbListResult.Success)?.value?.let(MdbListUserLists::keyFingerprint)
        }
        val change = MdbListUserLists.credentialChange(
            previous = keyFingerprint,
            current = current,
            isKids = kids,
            hasShownLists = _state.value.shownIds.isNotEmpty(),
            pickerOpen = pickerOpen,
        )
        if (change.dropRows) dropEverything()
        // On Kids nothing is kept, so the first change back reads the chosen rows again.
        keyFingerprint = current
        when {
            kids -> _state.update { it.copy(phase = MdbListMyListsState.Phase.Kids) }
            change.reload -> schedule(fetchLists = true, rowMode = RowMode.ALL, throttled = false)
            change.dropRows -> _state.update { it.copy(phase = MdbListMyListsState.Phase.Idle) }
        }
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
            if (throttled) {
                val now = clock()
                if (!MdbListUserLists.shouldAutoRefresh(lastRowsRefresh, now, _state.value.shownIds.isNotEmpty())) return@launch
                lastRowsRefresh = now
            }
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
                is MdbListResult.Success -> {
                    val shown = MdbListUserLists.effectiveShown(_state.value.shownIds, result.value.lists.map { it.id })
                    if (shown != _state.value.shownIds) {
                        prefs.edit().putString(MdbListUserLists.SHOWN_LISTS_KEY, MdbListUserLists.encodeShownLists(shown)).apply()
                    }
                    _state.update {
                        it.copy(lists = result.value.lists, shownIds = shown, quota = result.value.quota,
                            rowFailure = null, phase = MdbListMyListsState.Phase.Loaded)
                    }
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

        if (_state.value.quota?.remaining == 0) {
            _state.update { it.copy(rowFailure = MdbListFailure.DAILY_LIMIT) }
            return
        }
        _state.update { it.copy(rowFailure = null) }
        for (id in shown) {
            if (rowMode == RowMode.MISSING && rows.containsKey(id)) continue
            val list = lists.firstOrNull { it.id == id } ?: continue
            _state.update { it.copy(loadingRows = it.loadingRows + id) }
            val read = MdbListUserLists.fetchItems(id, key, MdbListUserLists.ITEM_CAP, transport)
            if (!isCurrent(ticket)) return
            val failure = when (read) {
                is MdbListResult.Success -> {
                    _state.update { it.copy(quota = read.value.quota ?: it.quota) }
                    val items = resolve(read.value.entries)
                    if (!isCurrent(ticket)) return
                    if (items.isEmpty()) rows.remove(id) else rows[id] = catalog(list, items)
                    publishRows()
                    if (read.value.quota?.remaining == 0) MdbListFailure.DAILY_LIMIT else read.value.partialFailure
                }
                is MdbListResult.Failure -> read.failure
            }
            _state.update { it.copy(loadingRows = it.loadingRows - id) }
            if (failure == null) continue
            _state.update { it.copy(rowFailure = failure, quota = spent(it.quota, failure)) }
            if (failure == MdbListFailure.INVALID_KEY || failure == MdbListFailure.FORBIDDEN) {
                rows.clear()
                publishRows()
                break
            }
            if (failure == MdbListFailure.DAILY_LIMIT || failure == MdbListFailure.RATE_LIMITED) break
        }
        if (rowMode == RowMode.ALL && _state.value.rowFailure == null) lastRowsRefresh = clock()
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
                ).also { model ->
                    instance = model
                    (app as? Application)?.registerActivityLifecycleCallbacks(ForegroundWatcher(model::appForegrounded))
                }
            }
        }
    }
}

/**
 * Calls [onForeground] when the first activity starts after none were started, which is the app coming back to
 * the foreground. A rotation or other configuration change is not a return. Lifecycle callbacks arrive on the
 * main thread, so the count needs no lock.
 */
private class ForegroundWatcher(private val onForeground: () -> Unit) : Application.ActivityLifecycleCallbacks {
    private var started = 0
    private var recreating = false

    override fun onActivityStarted(activity: Activity) {
        if (recreating) {
            recreating = false
            return
        }
        if (started == 0) onForeground()
        started += 1
    }

    override fun onActivityStopped(activity: Activity) {
        if (activity.isChangingConfigurations) recreating = true
        else started = (started - 1).coerceAtLeast(0)
    }

    override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) = Unit
    override fun onActivityResumed(activity: Activity) = Unit
    override fun onActivityPaused(activity: Activity) = Unit
    override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) = Unit
    override fun onActivityDestroyed(activity: Activity) = Unit
}
