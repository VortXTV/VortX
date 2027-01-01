package com.vortx.android.iptv

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.HomeUpdate
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.model.Catalog
import com.vortx.android.model.LiveTypes
import com.vortx.android.ui.UiState
import com.vortx.android.ui.viewmodel.HomeUpdateReducer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.launch
import kotlinx.coroutines.isActive

/// Live TV: the Android twin of Apple's `iOSLiveView` / tvOS `LiveView`. It renders the engine board's
/// live-TV / channel / events catalogs (the ones an installed IPTV / live add-on exposes -- including
/// the ones the hosted `iptv.vortx.tv` converter installs from a user's M3U or Xtream login) as a
/// dedicated surface, distinct from the VOD Home. Like Apple, it REUSES the engine + player wholesale:
/// there is no local M3U parse and no in-app EPG, the channels flow through the same catalog pipeline the
/// rest of the app renders, and tapping one opens the shared detail page whose live branch plays the
/// stream through the existing player. This ViewModel only re-projects the board.
///
/// It collects the SAME continuous [CatalogRepository.homeUpdates] stream Home does (so a live add-on
/// installed mid-session makes its channels appear here live, and a sign-in/out swaps the set), then
/// keeps ONLY the rows whose catalog [Catalog.type] is a live type ([LiveTypes]). It also asks the
/// repository to widen the board to every catalog ([CatalogRepository.ensureLiveCatalogsLoaded]),
/// because live catalogs are usually ordered after an add-on's movie/series catalogs and so fall outside
/// the default board window -- the Android analogue of Apple `CoreBridge.ensureLiveCatalogsLoaded`,
/// called on entry and whenever the installed add-on set changes.
class LiveViewModel internal constructor(
    private val repo: CatalogRepository,
    private val scopeOverride: CoroutineScope? = null,
    internal val searchProjection: Boolean = false,
    private val liveLocks: LiveLockStore? = (repo as? NativeCatalogRepository)?.liveLocks,
) : ViewModel() {

    private val _state = MutableStateFlow<UiState<List<Catalog>>>(UiState.Loading)
    val state: StateFlow<UiState<List<Catalog>>> = _state.asStateFlow()

    private val scope: CoroutineScope get() = scopeOverride ?: viewModelScope
    private var collectJob: Job? = null
    // StateFlow can coalesce equal row lists across a viewer change. Observe their publisher separately.
    private val publisher = MutableStateFlow<ContinueWatchingOwner?>(null)
    internal val boardOwner = publisher.asStateFlow()
    private val vod = MutableStateFlow<LiveVodFeed?>(null)
    internal val onDemandFeed = vod.asStateFlow()
    @Volatile private var displayedVod: LiveVodPage? = null

    internal fun ownsGuide(source: CatalogRepository) = repo === source && scope.isActive

    override fun onCleared() {
        LiveViewingDirectory.clear(this)
        super.onCleared()
    }

    internal fun isCurrentBoard(
        expected: UiState<List<Catalog>>, owner: ContinueWatchingOwner?, profileId: String,
    ): Boolean {
        if (expected !is UiState.Success || owner == null || owner.profileId != profileId) return false
        fun current() = state.value === expected && boardOwner.value == owner
        return current() && repo.continueWatchingOwner() == owner && current()
    }

    internal fun channelVisit(item: MetaItem, generation: Long, key: String? = null): LiveChannelVisit? {
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        val board = state.value as? UiState.Success ?: return null
        val owner = boardOwner.value ?: return null
        if (key?.startsWith("vod.") == true) {
            val page = displayedVod ?: return null
            val offer = page.index.offer(key) ?: return null
            if (offer.item !== item || page.board !== board || page.feed.owner != owner ||
                !page.current() || repo.continueWatchingOwner() != owner) return null
            val channel = LiveGuideChannel(item.id, item.type.id, item.name, null, offer.base, legacyAllowed = false)
            val retained = page.retained
            val onBoard = { retained() && PlaybackOwnerEpoch.isCurrent(epoch) }
            val selected = LiveStationSelection(owner, channel, onDemand = true, onBoard = onBoard)
            return LiveChannelVisit(this, owner, generation, item, board, selected) {
                onBoard() && repo.continueWatchingOwner() == owner
            }
        }
        if (!item.liveEvidence) return null
        val locks = liveLocks?.read(owner.accountSlot)
        val protected = locks?.rules?.protected == true
        val visible = if (protected) LiveStationBoard(board.data, emptyMap(), false, checkNotNull(locks).rules,
            published = (repo as? NativeCatalogRepository)?.livePolicy(owner)) else null
        if (visible != null && visible.rows.none { row -> row.items.any { it.item === item } }) return null
        val channel = (visible?.channels ?: LiveGuidePolicy.channels(board.data)).singleOrNull {
            it.id == item.id && it.type == item.type.id && (key == null || it.key == key)
        } ?: return null
        val source = if (protected) guideDigest(channel.addonBase) else null
        val onBoard = { boardOwner.value == owner && state.value === board && PlaybackOwnerEpoch.isCurrent(epoch) &&
            liveLocks?.read(owner.accountSlot) === locks && (source == null || repo !is NativeCatalogRepository ||
                repo.livePolicy(owner).allowsStation(source, channel.id)) }
        // Search can exclude other installations with the same ID. Its reduced inventory
        // cannot prove an unqualified key is unique or widen the provider set.
        val station = LiveStationSelection(owner, if (searchProjection) channel.copy(legacyAllowed = false) else channel,
            exact = protected, onBoard = onBoard)
        if (board.data.none { row -> station.belongsTo(row) && row.items.any { it === item } } ||
            repo.continueWatchingOwner() != owner || !onBoard()) return null
        return LiveChannelVisit(this, owner, generation, item, board, station) {
            onBoard() && repo.continueWatchingOwner() == owner
        }
    }

    /** Read the same admitted board, without scanning providers. The tap remains pinned to this exact
     * item and installation even when a progress event later retires the management snapshot. */
    internal suspend fun onDemandPage(
        expected: UiState.Success<List<Catalog>>, owner: ContinueWatchingOwner, access: () -> Boolean,
    ): LiveVodPage? {
        val feed = vod.value ?: return null
        val revision = liveLocks?.changes?.value
        fun retained() = access() && vod.value === feed && state.value === expected && boardOwner.value == owner &&
            liveLocks?.changes?.value === revision
        if (searchProjection || feed.owner != owner || !retained() || repo.continueWatchingOwner() != owner) return null
        val snapshot = repo.addonManagementSnapshot().getOrNull() ?: return null
        currentCoroutineContext().ensureActive()
        if (!retained()) return null
        val policy = (repo as? NativeCatalogRepository)?.livePolicy(owner)
            ?: liveLocks?.read(owner.accountSlot)?.rules?.onBoard(expected.data + feed.rows) ?: LiveLockRules()
        val admitted = repo.admitClientHomeRows(feed.rows, owner).getOrNull() ?: return null
        val page = LiveVodPage(LiveOnDemandIndex(admitted, expected.data, snapshot.addons, policy),
            expected, feed, snapshot, ::retained)
        currentCoroutineContext().ensureActive()
        if (!page.current() || repo.continueWatchingOwner() != owner) return null
        displayedVod = page
        return page
    }

    internal suspend fun moreOnDemand(page: LiveVodPage, catalog: Catalog): Boolean {
        if (displayedVod !== page || page.index.more.none { it === catalog } ||
            !page.current() || repo.continueWatchingOwner() != page.feed.owner) return false
        val result = repo.loadHomeRowNextPage(catalog)
        currentCoroutineContext().ensureActive()
        return result.isSuccess
    }

    /** Only local installation metadata. A stale board cannot restore a disabled provider or group. */
    internal suspend fun backupIndex(
        board: LiveStationBoard, expected: UiState.Success<List<Catalog>>, publisher: ContinueWatchingOwner,
        current: () -> Boolean,
    ): LiveBackupIndex? = localIndex(board, expected, publisher, current)?.second

    internal suspend fun recordingSources(
        board: LiveStationBoard, expected: UiState.Success<List<Catalog>>, publisher: ContinueWatchingOwner,
        current: () -> Boolean,
    ): LiveRecordSources? {
        val (snapshot, index) = localIndex(board, expected, publisher, current) ?: return null
        return LiveRecordSources(snapshot, index).takeIf { it.current() && current() }
    }

    internal suspend fun localIndex(
        board: LiveStationBoard, expected: UiState.Success<List<Catalog>>, publisher: ContinueWatchingOwner,
        current: () -> Boolean,
    ): Pair<AddonManagementSnapshot, LiveBackupIndex>? {
        fun valid() = current() && isCurrentBoard(expected, publisher, publisher.profileId) &&
            (liveLocks == null || liveLocks.read(publisher.accountSlot).rules === board.locks)
        if (!valid()) return null
        val snapshot = repo.addonManagementSnapshot().getOrNull() ?: return null
        currentCoroutineContext().ensureActive()
        if (!valid() || repo.admitClientHomeRows(expected.data, publisher).getOrNull() != expected.data) return null
        val index = LiveBackupIndex(expected.data, board, snapshot.addons)
        currentCoroutineContext().ensureActive()
        return (snapshot to index).takeIf { snapshot.publishIfCurrent {} && valid() }
    }

    /** A manual station change opens the selected list's own detail page, never a programme or an
     * automatic retry. Revalidate after suspension and pin even a globally unique station to that list. */
    internal suspend fun selectBackup(
        from: LiveChannelVisit, board: LiveStationBoard, links: LiveBackupLinks, target: String, current: () -> Boolean,
    ): LiveChannelVisit? {
        val access = from.backupAccess ?: return null
        fun valid() = current() && from.vm === this && from.current() && from.backupPrimary == links.primary
        if (!valid()) return null
        val index = backupIndex(board, from.board, from.owner, ::valid) ?: return null
        val choice = index.options(links, from.station.channel.stationKey).singleOrNull { it.key == target } ?: return null
        val item = choice.listing.item
        val next = channelVisit(item, from.generation, choice.listing.channel.key)
            ?.linkedRoute(from.generation, links.primary, access) ?: return null
        currentCoroutineContext().ensureActive()
        return next.takeIf { it.board === from.board && it.owner == from.owner && admitsChannel(it, item) && valid() }
    }

    internal suspend fun tuningInstallation(visit: LiveChannelVisit): AddonManagementSnapshot? {
        if (visit.vm !== this || !visit.current() || visit.station.onDemand) return null
        val snapshot = repo.addonManagementSnapshot().getOrNull() ?: return null
        currentCoroutineContext().ensureActive()
        if (!admitsChannel(visit, visit.item)) return null
        return snapshot.takeIf { LiveBackupIndex.permitsTuning(visit, it.addons) && visit.current() }
    }

    internal fun admitsChannel(visit: LiveChannelVisit, item: MetaItem): Boolean {
        if (visit.vm !== this || !visit.current()) return false
        if (visit.station.onDemand) {
            if (item !== visit.item) return false
            val row = vod.value?.rows?.firstOrNull { catalog ->
                visit.station.belongsTo(catalog) && catalog.items.any { it === item }
            } ?: return false
            val admitted = repo.admitClientHomeRows(listOf(row.copy(items = listOf(item))), visit.owner).getOrNull()
            return admitted?.singleOrNull()?.items?.singleOrNull() === item && visit.current()
        }
        if (item !== visit.item && liveLocks?.read(visit.owner.accountSlot)?.rules?.protected == true &&
            channelVisit(item, visit.generation) == null) return false
        val row = visit.board.data.firstOrNull { catalog ->
            (item !== visit.item || visit.station.belongsTo(catalog)) && catalog.items.any { it === item }
        } ?: return false
        val admitted = repo.admitClientHomeRows(listOf(row.copy(items = listOf(item))), visit.owner).getOrNull()
        return admitted?.singleOrNull()?.items?.singleOrNull() == item && visit.current()
    }

    /** The search surface already observes a per-installation, viewer-admitted Home feed.
     * Reuse it without widening the board or asking an excluded source for anything. */
    internal fun publishSearch(update: HomeUpdate?) {
        check(searchProjection)
        val rows = update?.rows.orEmpty().filter(::isLiveRow)
        val owner = update?.owner?.takeIf { rows.isNotEmpty() && it.profileId == update.profileId }
        if (publisher.value != owner) {
            publisher.value = null
            _state.value = UiState.Loading
        }
        _state.value = if (owner == null) UiState.Loading else UiState.Success(rows)
        publisher.value = owner
    }

    init {
        if (!searchProjection) observeLive()
    }

    private fun observeLive() {
        if (scopeOverride == null) LiveViewingDirectory.observe(this)
        load()
        // Re-widen the board whenever the installed add-on set (or sign-in identity) changes, mirroring
        // Apple LiveView's `onChange(of: core.addons.count) { core.ensureLiveCatalogsLoaded() }`: an
        // add-on that provides live catalogs must make its channels appear here without a manual reload.
        scope.launch {
            // ensureLiveCatalogsLoaded() already returns Result and catches its own dispatch failures, so
            // no outer runCatching is needed here -- wrapping it would only swallow a real
            // CancellationException and break structured cancellation of this collector.
            repo.ctxUpdates().collect { repo.ensureLiveCatalogsLoaded() }
        }
    }

    fun load() {
        if (searchProjection) return
        collectJob?.cancel()
        displayedVod = null
        vod.value = null
        publisher.value = null
        _state.value = UiState.Loading
        collectJob = scope.launch {
            val reducer = HomeUpdateReducer()
            // Watchdog: an engine that never settles a board (no network AND no cache) must fall to the
            // composed empty nudge rather than shimmering forever, matching Home's own watchdog.
            launch {
                delay(EMPTY_TIMEOUT_MS)
                if (_state.value is UiState.Loading) _state.value = UiState.Success(emptyList())
            }
            ((repo as? NativeCatalogRepository)?.liveBoardUpdates() ?: repo.homeUpdates())
                .catch { error ->
                    _state.value = UiState.Error(error.message ?: "Couldn't load Live TV. Check your connection and try again.")
                }
                .collect { update ->
                    // Widen toward the full board on every tick; it no-ops once fully loaded. The return
                    // value tells us when the board has finished loading, so an empty live set is only
                    // shown as "no Live TV add-ons" once the whole board has settled -- never mid-load. Use
                    // the method's own Result (it catches its own dispatch failures) and let a real
                    // CancellationException propagate rather than swallowing it in an outer runCatching.
                    val boardFullyLoaded = repo.ensureLiveCatalogsLoaded().getOrDefault(true)
                    // A non-null reduction is a real board snapshot (a non-empty board, or an authoritative
                    // sign-out clear), so reaching here means the board has content to classify.
                    val reduced = reducer.reduce(update) ?: return@collect
                    val liveRows = (reduced as UiState.Success).data.filter(::isLiveRow)
                    val films = reduced.data.filter { it.vodRow() && LiveGuidePolicy.listingBase(it) != null }
                    vod.value = if (update.profileId == update.owner.profileId && (liveRows.isNotEmpty() || films.isNotEmpty()))
                        LiveVodFeed(update.owner, films) else null
                    if (displayedVod?.feed !== vod.value) displayedVod = null
                    // Keep Main's editor reachable if the last protected source has disappeared.
                    publisher.value = update.owner.takeIf {
                        it.profileId == update.profileId && (liveRows.isNotEmpty() || films.isNotEmpty() || boardFullyLoaded &&
                            it.principal.startsWith("account.") && liveLocks?.read(it.accountSlot)?.rules?.protected == true)
                    }
                    when {
                        liveRows.isNotEmpty() -> _state.value = UiState.Success(liveRows)
                        // Empty live set is a real, settled answer only once the WHOLE board has loaded
                        // (every catalog range-loaded); until then it is just "the live catalogs, ordered
                        // last, have not hydrated yet", so hold Loading rather than flashing the nudge.
                        boardFullyLoaded -> _state.value = UiState.Success(emptyList())
                        else -> Unit
                    }
                }
        }
    }

    fun retry() = load()

    /// A board row is Live TV when its declared catalog [Catalog.type] is a live type (tv / channel /
    /// events / ...). Continue Watching and the client-side personalized rails carry no engine type and
    /// so are never live. Mirrors Apple `CoreBridge.liveBoardRows` (`boardRows.filter { LiveTypes.contains($0.type) }`).
    private fun isLiveRow(catalog: Catalog): Boolean =
        catalog.type?.let(LiveTypes::contains) == true

    private companion object {
        const val EMPTY_TIMEOUT_MS = 15_000L
    }
}
