package com.vortx.android.ui.viewmodel

import com.vortx.android.foryou.SmartWatched
import com.vortx.android.foryou.englishForYouTitle
import com.vortx.android.foryou.smartWatched
import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.vortx.android.data.AuthRepository
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.CatalogPreferencesStore
import com.vortx.android.data.ContinueWatchingDismissal
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.ui.tv.TvLibraryFocus
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.data.ContinueWatchingSnapshot
import com.vortx.android.data.HomeUpdate
import com.vortx.android.data.SearchPageAction
import com.vortx.android.data.SearchSavedTitles
import com.vortx.android.data.searchPagesForDisplay
import com.vortx.android.home.BecauseYouWatchedModel
import com.vortx.android.home.CollectionsHubBrowseState
import com.vortx.android.home.CollectionsHubCategory
import com.vortx.android.home.CollectionsHubModel
import com.vortx.android.home.CollectionsHubSnapshot
import com.vortx.android.home.CollectionsHubTarget
import com.vortx.android.home.CuratedCollectionsModel
import com.vortx.android.home.HomeCatalogLayout
import com.vortx.android.home.applyHomeLayout
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.home.HomeSuggestionSelection
import com.vortx.android.home.RecommendationSnapshot
import com.vortx.android.home.recommendationCurrent
import com.vortx.android.home.HomeTaste
import com.vortx.android.home.ImportedCatalogs
import com.vortx.android.home.ReleaseCalendarModel
import com.vortx.android.home.ReleaseCalendarOwner
import com.vortx.android.home.ReleaseCalendarRefresh
import com.vortx.android.home.ReleaseCalendarRailOutcome
import com.vortx.android.home.ReleaseFeed
import com.vortx.android.home.ReleaseWatchlist
import com.vortx.android.home.releaseProviders
import com.vortx.android.home.SimklRailsModel
import com.vortx.android.home.foldSimklUpcomingSeeds
import com.vortx.android.home.TopPicksModel
import com.vortx.android.home.TraktRailsModel
import com.vortx.android.home.TraktContinueWatchingModel
import com.vortx.android.home.TraktContinueWatchingReceipt
import com.vortx.android.home.ContinueWatchingPreferences
import com.vortx.android.home.ContinueWatchingSelection
import com.vortx.android.home.ContinueWatchingSource
import com.vortx.android.home.ContinueWatchingPermit
import com.vortx.android.home.SimklContinueWatchingModel
import com.vortx.android.home.continueWatchingOwnerIsKnown
import com.vortx.android.home.matchesContinueWatchingResume
import com.vortx.android.home.matchesContinueWatchingTarget
import com.vortx.android.home.withSelectedContinueWatchingRail
import com.vortx.android.home.ContinueWatchingRefreshJob
import com.vortx.android.home.boundContinueWatching
import com.vortx.android.home.importedCatalogRails
import com.vortx.android.home.upcomingMetaBases
import com.vortx.android.home.withBecauseYouWatchedRail
import com.vortx.android.home.withExternalWatchlistRails
import com.vortx.android.home.withImportedCatalogRails
import com.vortx.android.home.withEditorialCollectionsRails
import com.vortx.android.home.withReleaseCalendarRails
import com.vortx.android.home.withTopPicksRail
import com.vortx.android.home.withTraktContinueWatchingRail
import com.vortx.android.integrations.SIMKLAuth
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.integrations.TraktAuth
import com.vortx.android.library.WatchlistStore
import com.vortx.android.mediaserver.MediaServerCatalogsModel
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.mediaserver.withMediaServerRails
import com.vortx.android.model.AuthState
import com.vortx.android.model.AdvancedDiscoverFilters
import com.vortx.android.model.Catalog
import com.vortx.android.model.CoreSearchSuggestion
import com.vortx.android.model.DiscoverResult
import com.vortx.android.model.DiscoverQuery
import com.vortx.android.model.DiscoverRefinement
import com.vortx.android.model.LibraryResult
import com.vortx.android.model.LiveTypes
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.advancedDiscoverGenreOptions
import com.vortx.android.model.isAdvancedDiscoverSeriesContext
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.search.SearchHistoryStore
import com.vortx.android.search.SearchViewer
import com.vortx.android.ui.UiState
import com.vortx.android.ui.randompick.RandomLibraryFilter
import com.vortx.android.ui.randompick.RandomLibraryPickModel
import com.vortx.android.ui.randompick.RandomLibraryPickProfile
import com.vortx.android.ui.randompick.RandomPickPolicy
import com.vortx.android.ui.search.SearchHomeIndex
import com.vortx.android.ui.search.SearchHomeMatches
import com.vortx.android.ui.search.isSearchQueryEligible
import com.vortx.android.ui.search.searchSuggestionTitles
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.time.Year
import java.util.concurrent.atomic.AtomicLong

/** A lock can change while a tab and its cached results are off screen. Retire the
 * old cards locally, without turning a family-control edit into a provider request. */
internal fun CatalogRepository.onLiveProtectionChanged(scope: CoroutineScope, action: () -> Unit) {
    val locks = (this as? NativeCatalogRepository)?.liveLocks ?: return
    val original = locks.contentChanges.value
    scope.launch {
        locks.contentChanges.collect { if (it !== original) action() }
    }
}

/// Maps a repository [Result] to a [UiState], turning a thrown/failed add-on call into a visible
/// error instead of an empty screen. Shared by every catalog ViewModel.
private fun <T> Result<T>.toUiState(): UiState<T> = fold(
    onSuccess = { UiState.Success(it) },
    onFailure = { UiState.Error(it.message ?: "Something went wrong loading your add-ons.") },
)

internal data class ReleaseCalendarBoundary(
    val profileId: String,
    val accountId: String,
    val publisher: ContinueWatchingOwner? = null,
)

/** Keeps the release-cache generation stable across noisy ctx ticks and advances only on owner changes. */
internal class ReleaseCalendarOwnerTracker(initialBoundary: ReleaseCalendarBoundary) {
    private var boundary = initialBoundary
    private var generation = 0L

    fun ownerFor(nextBoundary: ReleaseCalendarBoundary): ReleaseCalendarOwner {
        if (nextBoundary != boundary) {
            boundary = nextBoundary
            generation += 1
        }
        return ReleaseCalendarOwner(nextBoundary.profileId, generation)
    }
}

private fun CatalogRepository.releaseCalendarAccountId(): String = when (
    val auth = (this as? AuthRepository)?.authState?.value
) {
    is AuthState.SignedIn -> "signed-in:${auth.uid ?: auth.email ?: "unknown"}"
    AuthState.SignedOut -> "signed-out"
    null -> "account-unavailable"
}

/// Home: Continue Watching + add-on catalog rails. Collects the repository's CONTINUOUS
/// [CatalogRepository.homeUpdates] stream for the ViewModel's lifetime (not a one-shot load): the
/// engine settles the board add-on by add-on, so rails must appear incrementally as each answers,
/// and a sign-in/sign-out mid-session must swap the rail set live -- both of which a single
/// `home()` call can never do (a device test showed exactly that: rails empty forever).
///
/// State contract: Loading (shimmer) until the FIRST non-empty rail set arrives; then Success,
/// updated in place on every later change. If nothing arrives within [EMPTY_TIMEOUT_MS], Error with
/// Retry -- never a silent black screen -- but collection continues, so data landing late still
/// replaces the error.
internal class HomeUpdateReducer {
    private var latestGeneration = Long.MIN_VALUE
    private var latestSequence = Long.MIN_VALUE
    private var latestProfileId: String? = null

    fun reduce(update: HomeUpdate): UiState<List<Catalog>>? {
        if (update.generation < latestGeneration) return null
        if (update.generation == latestGeneration && update.sequence < latestSequence) return null
        if (
            update.generation == latestGeneration &&
            latestProfileId != null &&
            latestProfileId != update.profileId
        ) return null

        latestGeneration = update.generation
        latestSequence = update.sequence
        latestProfileId = update.profileId
        return when {
            update.authoritative -> UiState.Success(update.rows)
            update.rows.isNotEmpty() -> UiState.Success(update.rows)
            else -> null
        }
    }
}

class HomeViewModel internal constructor(
    private val repo: CatalogRepository,
    private val railPreferences: HomeRailPreferences? = null,
    private val railSurface: HomeRailSurface = HomeRailSurface.PHONE,
    private val watchlistStore: WatchlistStore? = null,
    private val traktRails: TraktRailsModel = TraktRailsModel(),
    private val traktContinueWatching: TraktContinueWatchingModel = TraktContinueWatchingModel(),
    private val continueWatchingPreferences: ContinueWatchingPreferences? = null,
    private val simklContinueWatching: SimklContinueWatchingModel = SimklContinueWatchingModel(),
    private val simklRails: SimklRailsModel = SimklRailsModel(),
    private val becauseYouWatched: BecauseYouWatchedModel = BecauseYouWatchedModel(),
    private val mediaServerCatalogs: MediaServerCatalogsModel = MediaServerCatalogsModel(),
    private val importedCatalogs: ImportedCatalogs? = null,
    private val activeProfileId: () -> String = {
        ProfileStore.sharedOrNull()?.activeProfileId ?: UserProfile.OWNER_ID
    },
    private val dismissalDispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val scopeOverride: CoroutineScope? = null,
    private val confirmationTimeoutMs: Long = CONFIRMATION_TIMEOUT_MS,
    private val confirmationPollMs: Long = CONFIRMATION_POLL_MS,
    private val collectionsHub: CollectionsHubModel? = null,
    private val curatedCollections: CuratedCollectionsModel? = null,
    private val forYouStore: com.vortx.android.foryou.ForYouStore? = null,
    private val forYouTitle: (com.vortx.android.foryou.ForYouTitle) -> String = ::englishForYouTitle,
    private val catalogLayout: com.vortx.android.home.CatalogLayoutStore? = null,
) : ViewModel() {
    private val _catalogLayoutNote = MutableStateFlow(false)
    /**
     * True once, when Home first takes add-on catalogs off this device because the profile's synced layout
     * (made on another device) hides them. Home shows a short note until the viewer dismisses it.
     */
    val catalogLayoutNote: StateFlow<Boolean> = _catalogLayoutNote.asStateFlow()

    fun dismissCatalogLayoutNote() {
        catalogLayout?.markNoteSeen()
        _catalogLayoutNote.value = false
    }
    private val _state = MutableStateFlow<UiState<List<Catalog>>>(UiState.Loading)
    val state: StateFlow<UiState<List<Catalog>>> = _state.asStateFlow()
    private val _contentOwnerGeneration = MutableStateFlow(0L)
    val contentOwnerGeneration: StateFlow<Long> = _contentOwnerGeneration.asStateFlow()
    val homeCatalogLayout: StateFlow<HomeCatalogLayout> = railPreferences?.state
        ?.map { it.catalogLayout }
        ?.stateIn(
            scope = viewModelScope,
            started = SharingStarted.Eagerly,
            initialValue = railPreferences?.state?.value?.catalogLayout ?: HomeCatalogLayout.RAILS,
        ) ?: MutableStateFlow(HomeCatalogLayout.RAILS).asStateFlow()
    internal val collections: StateFlow<CollectionsHubSnapshot> = collectionsHub?.snapshot
        ?: MutableStateFlow(CollectionsHubSnapshot())
    /**
     * The Collections hub's position among the Home rails, and whether it is hidden, both derived from
     * Customize-Home (HomeRailPreferences). The hub is not a catalog, so it rides these instead of `arrange`:
     * the UI places it at [collectionsHubOrder]'s COLLECTIONS_HUB slot and drops it when [collectionsHubHidden].
     */
    internal val collectionsHubOrder: StateFlow<List<HomeRail>> = railPreferences?.let { prefs ->
        prefs.state.map { prefs.ordered(railSurface) }
            .stateIn(viewModelScope, SharingStarted.Eagerly, prefs.ordered(railSurface))
    } ?: MutableStateFlow(
        if (railSurface == HomeRailSurface.TV) HomeRail.tvDefaultOrder else HomeRail.phoneDefaultOrder,
    ).asStateFlow()
    internal val collectionsHubHidden: StateFlow<Boolean> = railPreferences?.let { prefs ->
        prefs.state.map { HomeRail.COLLECTIONS_HUB in it.hidden }
            .stateIn(viewModelScope, SharingStarted.Eagerly, HomeRail.COLLECTIONS_HUB in prefs.state.value.hidden)
    } ?: MutableStateFlow(false).asStateFlow()
    internal val collectionBrowse: StateFlow<CollectionsHubBrowseState> = collectionsHub?.browse
        ?: MutableStateFlow(CollectionsHubBrowseState())

    private val scope: CoroutineScope get() = scopeOverride ?: viewModelScope
    private var collectJob: Job? = null
    private var personalizedJob: Job? = null
    private val continueWatchingRefresh = ContinueWatchingRefreshJob()
    private var publishedPauses: List<MetaItem>? = null
    private var publishedPauseFailure: String? = null
    /** Monotonic guard for client-side rails; cancellation alone cannot stop a provider that ignores it. */
    private var personalizedGeneration = 0L
    private var baseRows: List<Catalog> = emptyList()
    private var topPicksItems: List<MetaItem> = emptyList()
    private var sourceHasRows = false
    private var upcomingEpisodes: List<MetaItem> = emptyList()
    private var upcomingMovies: List<MetaItem> = emptyList()
    private var traktWatchlist: List<MetaItem> = emptyList()
    private var traktContinueWatchingItems: List<MetaItem> = emptyList()
    private var continueWatchingStatus: String? = null
    private var acceptedContinueWatchingPermit: ContinueWatchingPermit? = null
    private var continueWatchingPermitToken: String? = null
    private var simklWatchlist: List<MetaItem> = emptyList()
    private var becauseYouWatchedRail: Catalog? = null
    private var mediaServerRails: List<Catalog> = emptyList()
    private var mediaServerOwner: com.vortx.android.player.PlaybackOwnerToken? = null
    // Editorial rails are GLOBAL (not profile-specific), like Apple's CuratedCollectionsModel, so they are
    // never cleared on an owner change; the model's own StateFlow keeps this field current.
    private var editorialRails: List<Catalog> = emptyList()
    private var importedRails: List<Catalog> = importedCatalogs?.catalogs?.value
        ?.let(::importedCatalogRails).orEmpty()
    private val topPicks = TopPicksModel()
    private val homeSelection = HomeSuggestionSelection()
    private var suggestionPermit: HomeTaste.Permit? = null
    private var suggestionJob: Job? = null
    private var suggestionHistory: List<MetaItem> = emptyList()
    private val releaseCalendar = ReleaseCalendarModel()
    private val calendarFeed = MutableStateFlow<ReleaseFeed?>(null)
    internal val releases = calendarFeed.asStateFlow()

    internal fun ownsCalendar(feed: ReleaseFeed, source: CatalogRepository) = source === repo &&
        releases.value === feed && homeWatchOwnerCurrent(feed.owner, feed.generation) &&
        repo.continueWatchingOwner() == feed.owner && feed.profile == activeProfileId() &&
        feed.watchlist.current(watchlistStore?.items?.value, SIMKLAuth.sessionBoundary.value)

    private val releaseOwnerTracker = ReleaseCalendarOwnerTracker(currentReleaseBoundary())
    private val pendingContinueWatchingDismissals = linkedSetOf<ContinueWatchingDismissal>()
    private val continueWatchingRollbacks = mutableMapOf<ContinueWatchingDismissal, ContinueWatchingRollback>()
    private val publishedOwner = MutableStateFlow<ContinueWatchingOwner?>(null)
    internal val homeWatchOwner = publishedOwner.asStateFlow()
    private var renderedOwner: ContinueWatchingOwner?
        get() = publishedOwner.value
        set(value) { publishedOwner.value = value }
    private var lastHomeSurprise: Pair<ContinueWatchingOwner, String>? = null
    private var latestAuthoritativeRows: List<Catalog>? = null
    // For You: rows from the profile's interests and smart collections pinned to Home (Apple parity).
    private var forYouCatalogs: List<Catalog> = emptyList()
    private var forYouOwned: Set<String> = emptySet()
    private var forYouHistory: Pair<ContinueWatchingOwner, SmartWatched>? = null
    private var forYouHistoryJob: Job? = null
    private val forYouRows = forYouStore?.let {
        com.vortx.android.foryou.ForYouRowsModel(scope = scope, onRows = { rows ->
            forYouCatalogs = com.vortx.android.foryou.forYouCatalogs(rows, forYouTitle)
            publishHome()
        })
    }
    private val _forYouUi = MutableStateFlow(com.vortx.android.foryou.ForYouUi())
    /** Whether For You shows, invites, or offers the first-run interests picker for the active profile. */
    internal val forYouUi: StateFlow<com.vortx.android.foryou.ForYouUi> = _forYouUi.asStateFlow()

    init {
        load()
        forYouStore?.let { store -> scope.launch { store.state.collectLatest { refreshForYou() } } }
        railPreferences?.let { prefs ->
            scope.launch {
                prefs.taste.revision.combine(prefs.state) { revision, state ->
                    Triple(revision, HomeRail.TOP_PICKS in state.hidden, HomeRail.BECAUSE_YOU_WATCHED in state.hidden)
                }.distinctUntilChanged().drop(1).collectLatest {
                    // No refresh of unrelated tracking, calendar or media services on consent changes.
                    retireSuggestions()
                    publishHome()
                    refreshSuggestions()
                }
            }
        }
        // Hiding For You in Customize Home also hides its invite.
        if (forYouStore != null) railPreferences?.let { prefs -> scope.launch { prefs.state.drop(1).collectLatest { refreshForYou() } } }
        continueWatchingPreferences?.let { preferences ->
            scope.launch { preferences.state.drop(1).collectLatest {
                clearSelectedContinueWatching()
                publishHome()
                refreshPersonalizedRails()
            } }
        }
        collectionsHub?.let { hub ->
            scope.launch {
                hub.settingsChanges.collectLatest {
                    hub.load()
                    hub.loadArtwork()
                }
            }
        }
        curatedCollections?.let { model ->
            scope.launch { model.settingsChanges.collectLatest { model.load() } }
            scope.launch {
                model.rails.collectLatest { rails ->
                    editorialRails = rails
                    publishHome()
                }
            }
        }
        scope.launch {
            // Detail-local watched ticks are not all ctx broadcasts. The repository's detail stream includes
            // ctx/library changes plus meta_details progress, so recommendation seeds refresh after a play or
            // watched toggle even when the Home board itself did not re-emit.
            repo.detailUpdates().drop(1).collectLatest {
                watchlistStore?.reload()
                refreshPersonalizedRails()
            }
        }
        (repo as? AuthRepository)?.let { authRepository ->
            scope.launch {
                authRepository.authState.collectLatest {
                    // Engine auth publication can follow its ctx tick. Re-sample the stable account
                    // identity here so that boundary invalidation cannot lose that race.
                    refreshPersonalizedRails()
                }
            }
        }
        ProfileStore.sharedOrNull()?.let { profileStore ->
            scope.launch {
                profileStore.activeProfile
                    .drop(1)
                    .collectLatest {
                        clearSelectedContinueWatching()
                        mediaServerCatalogs.clear()
                        mediaServerRails = emptyList()
                        publishHome()
                        refreshPersonalizedRails()
                    }
            }
        }
        watchlistStore?.let { store ->
            scope.launch {
                store.items.drop(1).collectLatest {
                    calendarFeed.value = null
                    refreshPersonalizedRails()
                }
            }
        }
        scope.launch {
            TraktAuth.sessionBoundary.drop(1).collectLatest {
                invalidateTraktPersonalizedRows()
                traktRails.clear()
                refreshPersonalizedRails()
            }
        }
        scope.launch {
            ScrobbleService.toggleChanges.drop(1).collectLatest {
                invalidateTraktPersonalizedRows(clearWatchlist = false)
                refreshPersonalizedRails()
            }
        }
        scope.launch {
            SIMKLAuth.sessionBoundary.drop(1).collectLatest {
                simklRails.clear()
                simklWatchlist = emptyList()
                calendarFeed.value = null
                clearSelectedContinueWatching()
                publishHome()
                refreshPersonalizedRails()
            }
        }
        scope.launch {
            MediaServerRepository.homePosters.drop(1).collectLatest {
                mediaServerCatalogs.clear()
                mediaServerRails = emptyList()
                publishHome()
                refreshPersonalizedRails()
            }
        }
        scope.launch {
            MediaServerRepository.configurationBoundary.drop(1).collectLatest {
                mediaServerRails = mediaServerCatalogs.configurationChanged(mediaServerOwner)
                publishHome()
                refreshPersonalizedRails()
            }
        }
        railPreferences?.homeLayout?.let { store ->
            scope.launch { store.revision.collectLatest { publishHome() } }
        }
        catalogLayout?.let { layout ->
            // A synced layout, a profile switch or an edit in Customize Home repaints Home in place.
            scope.launch { layout.state.drop(1).collectLatest { publishHome() } }
        }
        importedCatalogs?.let { registry ->
            scope.launch {
                registry.catalogs.drop(1).collectLatest { catalogs ->
                    importedRails = importedCatalogRails(catalogs)
                    publishHome()
                }
            }
        }
    }

    fun load() {
        collectJob?.cancel()
        personalizedJob?.cancel()
        personalizedGeneration += 1
        retireSuggestions()
        baseRows = emptyList()
        sourceHasRows = false
        upcomingEpisodes = emptyList()
        upcomingMovies = emptyList()
        calendarFeed.value = null
        traktWatchlist = emptyList()
        traktContinueWatchingItems = emptyList()
        clearSelectedContinueWatching()
        simklWatchlist = emptyList()
        mediaServerRails = emptyList()
        pendingContinueWatchingDismissals.clear()
        continueWatchingRollbacks.clear()
        latestAuthoritativeRows = null
        renderedOwner = null
        _state.value = UiState.Loading
        collectJob = scope.launch {
            val reducer = HomeUpdateReducer()
            // A profile change can start a second wait long after the launch timeout.
            launch {
                _state.map { it is UiState.Loading }.distinctUntilChanged().collectLatest { loading ->
                    if (!loading) return@collectLatest
                    delay(EMPTY_TIMEOUT_MS)
                    if (_state.value is UiState.Loading) {
                        _state.value = UiState.Error("Couldn't load your catalogs. Check your connection and try again.")
                    }
                }
            }
            val homeUpdates = railPreferences?.let { preferences ->
                repo.homeUpdates().combine(preferences.state) { update, _ ->
                    update.rows.isNotEmpty() to update
                }
            } ?: repo.homeUpdates().map { snapshot -> snapshot.rows.isNotEmpty() to snapshot }
            homeUpdates
                .catch { error ->
                    _state.value = UiState.Error(error.message ?: "Something went wrong loading your add-ons.")
                }
                .collect { (hasRows, update) ->
                    val owner = update.owner
                    val previousOwner = renderedOwner
                    if (owner != previousOwner && owner != repo.continueWatchingOwner()) return@collect
                    // A disconnected native session has no generation. Revoke the old
                    // board without rolling back the reducer's last accepted generation.
                    if (update.authoritative && update.rows.isEmpty() && owner.usesEngineHistory &&
                        owner.revision == 0L && !continueWatchingOwnerIsKnown(owner, owner.profileId)) {
                        renderedOwner = null
                        baseRows = emptyList()
                        sourceHasRows = false
                        latestAuthoritativeRows = null
                        pendingContinueWatchingDismissals.clear()
                        continueWatchingRollbacks.clear()
                        clearOwnerPersonalizedRows()
                        _state.value = UiState.Error("Your profile is unavailable. Reconnect and try again.")
                        return@collect
                    }
                    val reduced = reducer.reduce(update) ?: return@collect
                    // A queued emission remains stamped with the owner/revision it was produced under. Once
                    // a newer revision rendered, never let an older owner overwrite it.
                    if (previousOwner != null && owner.revision < previousOwner.revision) return@collect
                    if (previousOwner != null &&
                        owner.revision == previousOwner.revision &&
                        owner != previousOwner
                    ) {
                        return@collect
                    }
                    if (owner != previousOwner) {
                        pendingContinueWatchingDismissals.clear()
                        continueWatchingRollbacks.clear()
                        latestAuthoritativeRows = null
                        renderedOwner = owner
                        clearOwnerPersonalizedRows()
                        if (update.rows.isEmpty() && !update.authoritative) _state.value = UiState.Loading
                    }
                    // Live has its own viewer-filtered row. Raw catalogues must never become
                    // ordinary Home posters, surprise candidates or an unfiltered hero.
                    val rows = (reduced as UiState.Success).data.filterNot { it.type?.let(LiveTypes::contains) == true }
                    if (update.authoritative) {
                        pendingContinueWatchingDismissals.clear()
                        continueWatchingRollbacks.clear()
                    }
                    this@HomeViewModel.sourceHasRows = update.authoritative || hasRows
                    baseRows = rows
                    latestAuthoritativeRows = rows
                    publishHome()
                    refreshPersonalizedRails()
                }
        }
        publishHome()
        refreshPersonalizedRails()
        scope.launch { collectionsHub?.load() }
        scope.launch { collectionsHub?.loadArtwork() }
        scope.launch { curatedCollections?.load() }
    }

    internal fun openCollection(target: CollectionsHubTarget) {
        viewModelScope.launch { collectionsHub?.open(target) }
    }

    fun retryCollectionsHub() {
        viewModelScope.launch { collectionsHub?.load() }
    }

    fun retryCollection() {
        viewModelScope.launch { collectionsHub?.retry() }
    }

    internal fun selectCollectionCategory(category: CollectionsHubCategory) {
        viewModelScope.launch { collectionsHub?.selectCategory(category) }
    }

    fun loadMoreCollection() {
        viewModelScope.launch { collectionsHub?.loadMore() }
    }

    fun closeCollection() {
        collectionsHub?.closeBrowse()
    }

    override fun onCleared() {
        continueWatchingRefresh.clear()
        continueWatchingPreferences?.close()
        collectionsHub?.close()
        curatedCollections?.close()
        super.onCleared()
    }

    private fun refreshPersonalizedRails() {
        val owner = currentReleaseOwner()
        val historyOwner = repo.continueWatchingOwner()
        val generation = ++personalizedGeneration
        if (calendarFeed.value?.let { it.owner != historyOwner || it.generation != owner.generation } == true)
            calendarFeed.value = null
        if (applyReleaseCalendar(releaseCalendar.activate(owner))) publishHome()
        val rows = baseRows
        personalizedJob?.cancel()
        // Refresh independently: the calendar and other rails need not wait for artwork.
        refreshContinueWatchingOnFocus()
        personalizedJob = scope.launch {
            val libraryWork = async { repo.library() }
            val addonsWork = async { repo.installedAddons() }
            val libraryResult = libraryWork.await()
            val library = libraryResult.getOrNull()?.items.orEmpty()
            val continueWatching = rows.firstOrNull { it.id == "continue" }?.items.orEmpty()
            val localWatchlist = watchlistStore?.items?.value
            val watchlist = localWatchlist.orEmpty()
            val watchSession = SIMKLAuth.sessionBoundary.value
            fun requestIsCurrent(): Boolean =
                generation == personalizedGeneration &&
                    owner == currentReleaseOwner() &&
                    historyOwner == repo.continueWatchingOwner() &&
                    watchlistStore?.items?.value === localWatchlist && SIMKLAuth.sessionBoundary.value == watchSession

            if (!requestIsCurrent()) return@launch
            if (libraryResult.isSuccess) forYouOwned = (continueWatching + library).mapTo(hashSetOf()) { it.id }
            refreshForYou()
            if (libraryResult.isSuccess && historyOwner == renderedOwner) refreshSuggestions(library)
            else if (suggestionPermit != null) {
                retireSuggestions()
                publishHome()
            }
            val traktWork = async { traktRails.refresh() }
            val simklWork = async { simklRails.refresh() }
            val viewer = com.vortx.android.player.PlaybackOwnerEpoch.capture()
            fun publishServers(rows: List<Catalog>) {
                if (!requestIsCurrent()) return
                val serverRows = if (viewer?.isActive == true) mediaServerCatalogs.visibleRails(rows) else emptyList()
                val changed = serverRows != mediaServerRails || mediaServerOwner !== viewer
                mediaServerOwner = viewer
                mediaServerRails = rows
                if (changed) publishHome()
            }
            val mediaServerWork = async {
                publishServers(mediaServerCatalogs.refresh(::publishServers).rails)
            }
            val releaseWork = async {
                val addonsResult = addonsWork.await()
                if (libraryResult.isFailure || addonsResult.isFailure) return@async null
                // Fold the already-resolved SIMKL plan-to-watch seeds into the calendar seeds (base wins on
                // id, so a library / local-watchlist title is never duplicated by its SIMKL twin). simklRails
                // fails closed on a SIMKL session change (an empty list), so a disconnect drops the SIMKL
                // titles here. Awaiting simklWork here does not serialize the other rails (each is its own
                // async); it only orders the SIMKL fetch before the calendar build that consumes it.
                val simklSeeds = simklWork.await().items
                // Native Library appends recent viewing. Only real bookmarks may seed release dates.
                val saved = if (repo is NativeCatalogRepository) {
                    val roster = ProfileStore.sharedOrNull()?.pickerRoster?.value
                    val keys = if (roster != null && !roster.needsSelection && roster.activeID == owner.profileId)
                        repo.savedPosterUpdates(roster.mount, owner.profileId).first() else emptySet()
                    library.filter { it.type.id to it.id in keys }
                } else library
                if (!requestIsCurrent()) return@async null
                releaseCalendar.refresh(
                    owner = owner,
                    library = saved,
                    watchlist = foldSimklUpcomingSeeds(saved, watchlist, simklSeeds),
                    providers = releaseProviders(addonsResult.getOrThrow()),
                    metaBases = upcomingMetaBases(addonsResult.getOrThrow()),
                    onInvalidated = { invalidated ->
                        if (requestIsCurrent()) {
                            calendarFeed.value = null
                            if (applyReleaseCalendar(invalidated)) publishHome()
                        }
                    },
                )
            }
            val upcoming = releaseWork.await()
            val trakt = traktWork.await()
            val simkl = simklWork.await()
            mediaServerWork.await()
            if (!requestIsCurrent()) return@launch
            val upcomingChanged = upcoming?.let(::applyReleaseCalendar) == true
            renderedOwner?.takeIf { it == historyOwner }?.let { publisher ->
                val outcomes = listOf(upcoming?.episodeOutcome, upcoming?.movieOutcome)
                val limited = outcomes.any { it == ReleaseCalendarRailOutcome.RETAINED_AFTER_TRANSIENT_FAILURE ||
                    it == ReleaseCalendarRailOutcome.PARTIAL_AFTER_TRANSIENT_FAILURE }
                calendarFeed.value = ReleaseFeed(publisher, owner.profileId, owner.generation,
                    ReleaseWatchlist(localWatchlist, watchSession, simkl.items),
                    upcoming?.events.orEmpty(), limited, failed = upcoming == null)
            }
            val externalChanged = traktWatchlist != trakt.items || simklWatchlist != simkl.items
            traktWatchlist = trakt.items
            simklWatchlist = simkl.items
            if (
                upcomingChanged ||
                trakt.changed || simkl.changed || externalChanged
            ) {
                publishHome()
            }
        }
    }

    private val interestsOffered = mutableSetOf<String>()

    /** True once per profile per Home lifetime: the first-run interests picker is offered, then never
     * again this session even if dismissed with Back ("not now"). */
    internal fun claimFirstRunOffer(): Boolean {
        val ui = _forYouUi.value
        val profile = ui.profileId ?: return false
        // Twin of Apple: never before "Who's watching?" settles; `undecided` already needs this profile's loaded choices.
        if (ProfileStore.sharedOrNull()?.needsPicker == true) return false
        return ui.undecided && interestsOffered.add(profile.lowercase())
    }

    /** Recompute For You for the active profile: kids profiles and not-yet-known choices get nothing. */
    private fun refreshForYou() {
        val store = forYouStore ?: return
        val state = store.state.value
        val profile = state.profileId
        fun admitted() = state.ready && profile?.equals(activeProfileId(), ignoreCase = true) == true &&
            ProfileStore.sharedOrNull()?.let { it.active?.isKids != true && !it.needsPicker } != false
        val enabled = admitted()
        val owner = renderedOwner?.takeIf { candidate ->
            enabled && profile != null && state.origin?.owner != null &&
                state.collections.any { it.home && it.rules.hideWatched } &&
                continueWatchingOwnerIsKnown(candidate, profile) && repo.continueWatchingOwner() == candidate
        }
        forYouHistoryJob?.cancel()
        if (forYouHistory?.first != owner) forYouHistory = null
        val mounted = renderedOwner?.let { state.origin?.owner == null || it.profileId == profile } == true
        forYouRows?.refresh(profile, state.interests, state.collections, forYouOwned, forYouHistory?.second, enabled && mounted)
        if (owner != null) forYouHistoryJob = scope.launch {
            val history = repo.playbackHistorySnapshot(owner).getOrNull()
            coroutineContext.ensureActive()
            if (renderedOwner == owner && store.state.value == state && admitted()) {
                val watched = if (repo.continueWatchingOwner() == owner) smartWatched(owner, history) else null
                forYouHistory = watched?.let { owner to it }
                forYouRows?.updateWatched(watched)
            }
        }
        _forYouUi.value = com.vortx.android.foryou.forYouOpeningUi(state, enabled,
            railPreferences?.state?.value?.hidden?.contains(HomeRail.FOR_YOU) == true)
    }

    private fun currentContinueWatchingPermit(): ContinueWatchingPermit {
        val selection = continueWatchingPreferences?.current() ?: ContinueWatchingSelection()
        return ContinueWatchingPermit(repo.continueWatchingOwner(), activeProfileId(), repo.releaseCalendarAccountId(), selection,
            when (selection.source) {
                ContinueWatchingSource.TRAKT -> TraktAuth.currentSessionEpoch
                ContinueWatchingSource.SIMKL -> SIMKLAuth.currentSessionEpoch
                else -> null
            })
    }

    private fun clearSelectedContinueWatching() {
        continueWatchingRefresh.clear()
        publishedPauses = null
        publishedPauseFailure = null
        traktContinueWatching.clear(); simklContinueWatching.clear()
        traktContinueWatchingItems = emptyList(); acceptedContinueWatchingPermit = null; continueWatchingPermitToken = null
        val source = currentContinueWatchingPermit().selection.source
        continueWatchingStatus = if (source == ContinueWatchingSource.LOCAL) null else "Loading ${source.label} Continue Watching…"
    }

    private suspend fun refreshSelectedContinueWatching(permit: ContinueWatchingPermit) {
        val context = kotlinx.coroutines.currentCoroutineContext()
        fun current() = context.isActive && permit == currentContinueWatchingPermit()
        if (!current()) return
        val source = permit.selection.source
        if (source == ContinueWatchingSource.LOCAL) {
            if (traktContinueWatchingItems.isNotEmpty() || continueWatchingStatus != null) {
                traktContinueWatchingItems = emptyList(); continueWatchingStatus = null; publishHome()
            }
            return
        }
        val unavailable = when {
            source == ContinueWatchingSource.UNKNOWN -> "This Continue Watching source is unavailable. Choose a source in Home & Discover."
            !continueWatchingOwnerIsKnown(permit.owner, permit.profileId) || !permit.owner.usesEngineHistory ||
                !permit.accountId.startsWith("signed-in:") -> "Sign in to this profile's account to load ${source.label} Continue Watching."
            permit.sessionEpoch == null -> "Connect ${source.label} in Integrations to load Continue Watching."
            else -> null
        }
        if (unavailable != null) {
            traktContinueWatchingItems = emptyList(); continueWatchingStatus = unavailable
            acceptedContinueWatchingPermit = null; continueWatchingPermitToken = null; publishHome(); return
        }
        if (acceptedContinueWatchingPermit != permit) {
            traktContinueWatchingItems = emptyList(); continueWatchingStatus = "Loading ${source.label} Continue Watching…"
            acceptedContinueWatchingPermit = null; continueWatchingPermitToken = null; publishHome()
        }
        val (items, failure) = when (source) {
            ContinueWatchingSource.TRAKT -> traktContinueWatching.refresh(true, permit.selection.window).let { it.items to it.errorMessage }
            ContinueWatchingSource.SIMKL -> simklContinueWatching.refresh(true, permit.selection.window).let { it.items to it.errorMessage }
            else -> emptyList<MetaItem>() to null
        }
        if (!current()) return
        // A page arriving during the cache interval must not recreate every tap admission.
        // Date windows can shrink as the clock advances, even for the same pause list.
        if (permit.selection.window.cap != null && acceptedContinueWatchingPermit == permit &&
            publishedPauses === items && publishedPauseFailure == failure) return
        val visible = withContext(Dispatchers.Default) {
            boundContinueWatching(items, permit.selection.window, System.currentTimeMillis())
        }
        if (!current()) return
        val token = continueWatchingPermitToken?.takeIf { acceptedContinueWatchingPermit == permit }
            ?: java.util.UUID.randomUUID().toString()
        acceptedContinueWatchingPermit = permit; continueWatchingPermitToken = token
        val admission = com.vortx.android.home.ContinueWatchingAdmission {
            com.vortx.android.home.continueWatchingPermitIsCurrent(permit, currentContinueWatchingPermit(), renderedOwner,
                token, continueWatchingPermitToken) && acceptedContinueWatchingPermit == permit
        }
        publishedPauses = items
        publishedPauseFailure = failure
        traktContinueWatchingItems = visible.map { com.vortx.android.home.continueWatchingItemWithAdmission(it, token, admission) }
        continueWatchingStatus = failure ?: if (visible.isEmpty()) "No titles in progress on ${source.label}." else null
        publishHome()
    }

    /** Delayed Compose callbacks recheck profile/account/native owner, service session and preference revision. */
    fun isContinueWatchingTapCurrent(item: MetaItem): Boolean {
        val permit = currentContinueWatchingPermit()
        return if (item.continueWatchingPermit != null) {
            com.vortx.android.home.continueWatchingPermitIsCurrent(acceptedContinueWatchingPermit, permit, renderedOwner,
                item.continueWatchingPermit, continueWatchingPermitToken)
        } else permit.selection.source == ContinueWatchingSource.LOCAL && renderedOwner == permit.owner &&
            (continueWatchingPreferences == null || permit.owner.profileId == permit.profileId)
    }

    fun captureContinueWatchingAdmission(item: MetaItem): com.vortx.android.home.ContinueWatchingAdmission? {
        if (!isContinueWatchingTapCurrent(item)) return null
        val captured = currentContinueWatchingPermit()
        val token = item.continueWatchingPermit ?: return null
        return com.vortx.android.home.ContinueWatchingAdmission {
            com.vortx.android.home.continueWatchingPermitIsCurrent(captured, currentContinueWatchingPermit(), renderedOwner,
                token, continueWatchingPermitToken) && acceptedContinueWatchingPermit == captured
        }
    }

    /** Only retire an existing observation here. Native admission runs on the repository's IO collector. */
    internal fun homeWatchOwnerCurrent(owner: ContinueWatchingOwner, generation: Long): Boolean =
        publishedOwner.value === owner && _contentOwnerGeneration.value == generation &&
            continueWatchingOwnerIsKnown(owner, owner.profileId)

    internal fun homeWatchCurrent(rows: List<Catalog>, owner: ContinueWatchingOwner, generation: Long): Boolean =
        (_state.value as? UiState.Success)?.data === rows && homeWatchOwnerCurrent(owner, generation)

    /** A collected row list may still belong to the previous viewer during an account or profile change. */
    internal fun ownsAmbientRows(rows: List<Catalog>, profileId: String): Boolean {
        val owner = renderedOwner ?: return false
        return (_state.value as? UiState.Success)?.data === rows && continueWatchingOwnerIsKnown(owner, profileId) &&
            owner == repo.continueWatchingOwner()
    }

    internal fun localContinueWatchingResume(item: MetaItem, renderedDownloadId: String? = null): MetaItem? {
        val ownerToken = com.vortx.android.player.PlaybackOwnerEpoch.capture() ?: return null
        val original = currentContinueWatchingPermit()
        fun row() = (_state.value as? UiState.Success)?.data?.firstOrNull {
            it.id == HomeRail.CONTINUE_CATALOG_ID && !it.readOnly
        }?.items?.singleOrNull { it.matchesContinueWatchingTarget(item) }
        val admission = com.vortx.android.home.ContinueWatchingAdmission(ownerToken, renderedDownloadId,
            acceptsPosition = { row()?.matchesContinueWatchingResume(item) == true }) {
            original.selection.source == ContinueWatchingSource.LOCAL &&
                original == currentContinueWatchingPermit() && isContinueWatchingTapCurrent(item) && row() != null
        }
        return item.copy(continueWatchingAdmission = admission).takeIf { admission.canStart() }
    }

    /** Explicit Home choice: use loaded rows only, then re-admit that one title at the native boundary.
     * This opens ordinary Detail; it cannot resolve a source or start playback. Runs on the UI caller.
     */
    internal fun pickHomeSurprise(
        recommendations: RecommendationSnapshot?,
        nextInt: (Int) -> Int = kotlin.random.Random.Default::nextInt,
    ): MetaItem? {
        val store = ProfileStore.sharedOrNull() ?: return null
        val profile = store.active ?: return null
        if (store.needsPicker || activeProfileId() != profile.id) return null
        val owner = renderedOwner ?: return null
        if (owner.profileId != profile.id) return null
        val published = _state.value as? UiState.Success ?: return null
        fun current() = recommendations.recommendationCurrent(owner, railPreferences?.recommendations?.revision?.value)
        if (!current()) return null
        val candidates = RandomPickPolicy.homeCandidates(published.data, recommendations = recommendations)
        val previous = lastHomeSurprise?.takeIf { it.first == owner }?.second
        val chosen = RandomPickPolicy.pick(candidates, previous, { "${it.type.id}:${it.id}" }, nextInt) ?: return null
        val row = published.data.firstOrNull { chosen in it.items } ?: return null
        // Native admission checks account/profile/revision and parental policy under the Session lock.
        // Re-admit one exact item, not every loaded rail; never fetch or synthesize certification.
        val admitted = repo.admitClientHomeRows(listOf(row.copy(items = listOf(chosen))), owner)
            .getOrNull()?.singleOrNull()?.items?.singleOrNull() ?: return null
        if (!current() || admitted != chosen || _state.value != published || renderedOwner != owner ||
            store.needsPicker || store.active != profile || activeProfileId() != profile.id) return null
        lastHomeSurprise = owner to "${chosen.type.id}:${chosen.id}"
        return chosen
    }

    /** Home re-entry is a read-only refresh; provider models retain their activities-first throttle. */
    fun refreshContinueWatchingOnFocus() {
        val permit = currentContinueWatchingPermit()
        val changed = continueWatchingRefresh.permit?.let { it != permit } == true
        if (changed) clearSelectedContinueWatching()
        if (!homeOwnerReady(permit)) return
        if (changed) publishHome()
        continueWatchingRefresh.start(scope, permit, renderedOwner) { refreshSelectedContinueWatching(permit) }
    }

    // Auth or profile changes can precede the next Home emission. Retire the old
    // board now and reject queued pages from it while the new board is loading.
    private fun homeOwnerReady(permit: ContinueWatchingPermit): Boolean {
        // Preview has no profile binding. Disconnected sessions are handled before reduction.
        val profileBound = continueWatchingPreferences != null && permit.owner.usesEngineHistory &&
            continueWatchingOwnerIsKnown(permit.owner, permit.owner.profileId)
        if (renderedOwner == permit.owner && (!profileBound || permit.profileId == permit.owner.profileId)) return true
        if (_state.value is UiState.Success) _state.value = UiState.Loading
        return false
    }

    private fun currentReleaseBoundary() = ReleaseCalendarBoundary(
        profileId = activeProfileId(),
        accountId = repo.releaseCalendarAccountId(),
        publisher = repo.continueWatchingOwner(),
    )

    private fun currentReleaseOwner(): ReleaseCalendarOwner =
        releaseOwnerTracker.ownerFor(currentReleaseBoundary()).also { owner ->
            _contentOwnerGeneration.value = owner.generation
        }

    private fun applyReleaseCalendar(refresh: ReleaseCalendarRefresh): Boolean {
        val changed = upcomingEpisodes != refresh.episodes || upcomingMovies != refresh.movies
        upcomingEpisodes = refresh.episodes
        upcomingMovies = refresh.movies
        return changed
    }

    /** Clear every owner-derived client rail before the replacement owner can render. */
    private fun clearOwnerPersonalizedRows() {
        forYouHistoryJob?.cancel()
        forYouHistory = null
        forYouOwned = emptySet()
        // The replacement base rows have not been installed yet. Do not publish the old board.
        forYouCatalogs = emptyList()
        forYouRows?.clear(notify = false)
        personalizedJob?.cancel()
        personalizedGeneration += 1
        retireSuggestions()
        upcomingEpisodes = emptyList()
        upcomingMovies = emptyList()
        calendarFeed.value = null
        traktWatchlist = emptyList()
        traktContinueWatchingItems = emptyList()
        clearSelectedContinueWatching()
        simklWatchlist = emptyList()
        mediaServerRails = emptyList()
    }

    /** Clear visible Trakt-derived rows and revoke every stale personalized completion before cleanup work. */
    private fun invalidateTraktPersonalizedRows(clearWatchlist: Boolean = true) {
        personalizedJob?.cancel()
        personalizedGeneration += 1
        clearSelectedContinueWatching()
        if (clearWatchlist) traktWatchlist = emptyList()
        publishHome()
    }

    private fun currentSuggestions(): HomeTaste.Permit? {
        val prefs = railPreferences ?: return null
        val owner = renderedOwner ?: return null
        if (pendingContinueWatchingDismissals.any { it.owner == owner }) return null
        val permit = prefs.taste.permit(owner, prefs.state.value.hidden) ?: return null
        return permit.takeIf { owner == repo.continueWatchingOwner() }
    }

    private fun retireSuggestions() {
        suggestionJob?.cancel()
        suggestionPermit = null
        suggestionHistory = emptyList()
        topPicks.clear()
        becauseYouWatched.clear()
        topPicksItems = emptyList()
        becauseYouWatchedRail = null
    }

    private fun refreshSuggestions(loaded: List<MetaItem>? = null) {
        val permit = currentSuggestions()
        if (suggestionPermit != permit) {
            retireSuggestions()
            publishHome()
        }
        if (permit == null) return
        suggestionPermit = permit
        val history = baseRows.firstOrNull { it.id == HomeRail.CONTINUE_CATALOG_ID }?.items.orEmpty()
        suggestionHistory = history
        val ownerKey = personalizedOwnerKey(permit.owner)
        suggestionJob?.cancel()
        suggestionJob = scope.launch {
            // The captured epoch retires synchronously at every owner change. Avoid re-reading the
            // native session for every candidate while still checking it before and after the batch.
            // This predicate also runs at the actual IO boundary. Read thread-safe liveness only.
            val prefs = railPreferences ?: return@launch
            fun current() = isActive && prefs.taste.isLive(permit) &&
                (HomeRail.TOP_PICKS !in prefs.state.value.hidden) == permit.top &&
                (HomeRail.BECAUSE_YOU_WATCHED !in prefs.state.value.hidden) == permit.watched
            if (!current()) return@launch
            val library = loaded ?: repo.library().getOrNull()?.items
            if (!current()) return@launch
            if (library == null || currentSuggestions() != permit) {
                retireSuggestions()
                publishHome()
                return@launch
            }
            val top = async {
                if (!permit.top) return@async emptyList()
                topPicks.refresh(history, library, ownerKey, ::current) {
                    if (current()) { topPicksItems = emptyList(); publishHome() }
                }.items
            }
            val watched = async {
                if (!permit.watched) return@async null
                becauseYouWatched.refresh(history, library, ownerKey, ::current) {
                    if (current()) { becauseYouWatchedRail = null; publishHome() }
                }.rail
            }
            val items = top.await()
            val rail = watched.await()
            if (!current() || currentSuggestions() != permit) return@launch
            if (topPicksItems != items || becauseYouWatchedRail != rail) {
                topPicksItems = items
                becauseYouWatchedRail = rail
                publishHome()
            }
        }
    }

    private fun personalizedOwnerKey(owner: ContinueWatchingOwner): String = buildString {
        append(owner.profileId)
        append('|')
        append(owner.accountSlot)
        append('|')
        append(owner.principal)
        append('|')
        append(owner.usesEngineHistory)
        append('|')
        append(owner.revision)
    }

    private fun publishHome() {
        if (renderedOwner == null) return
        val permit = currentContinueWatchingPermit()
        if (!homeOwnerReady(permit)) return
        // Revoke pending providers before painting a replacement base, even while Library is still loading.
        if (suggestionPermit != null && (pendingContinueWatchingDismissals.isNotEmpty() ||
                suggestionHistory != baseRows.firstOrNull { it.id == HomeRail.CONTINUE_CATALOG_ID }?.items.orEmpty())) {
            retireSuggestions()
        }
        val hasClientRows = continueWatchingStatus != null || topPicksItems.isNotEmpty() || becauseYouWatchedRail != null ||
            traktWatchlist.isNotEmpty() || traktContinueWatchingItems.isNotEmpty() || simklWatchlist.isNotEmpty() || mediaServerRails.isNotEmpty() ||
            importedRails.isNotEmpty() || upcomingEpisodes.isNotEmpty() || upcomingMovies.isNotEmpty() ||
            editorialRails.isNotEmpty() || forYouCatalogs.isNotEmpty()
        if (!sourceHasRows && !hasClientRows && _state.value !is UiState.Success) return
        val ticket = suggestionPermit?.takeIf { it == currentSuggestions() }
        val picks = if (ticket?.top == true) topPicksItems else emptyList()
        val watched = if (ticket?.watched == true) becauseYouWatchedRail else null
        val topRows = withTopPicksRail(baseRows, picks)
        val becauseRows = withBecauseYouWatchedRail(topRows, watched)
        val local = permit.selection.source == ContinueWatchingSource.LOCAL
        if (local && renderedOwner == permit.owner && acceptedContinueWatchingPermit != permit) {
            acceptedContinueWatchingPermit = permit; continueWatchingPermitToken = java.util.UUID.randomUUID().toString()
        }
        val remoteCurrent = acceptedContinueWatchingPermit == permit
        val selectedRows = withSelectedContinueWatchingRail(becauseRows, permit.selection,
            if (remoteCurrent) traktContinueWatchingItems else emptyList(),
            if (local) null else continueWatchingStatus, System.currentTimeMillis())
        val traktContinueWatchingRows = if (local && continueWatchingPreferences != null) selectedRows.map { row ->
            if (row.id == HomeRail.CONTINUE_CATALOG_ID) row.copy(items = row.items.map {
                val captured = it.copy(continueWatchingPermit = continueWatchingPermitToken)
                com.vortx.android.home.continueWatchingItemWithAdmission(captured, continueWatchingPermitToken,
                    captureContinueWatchingAdmission(captured))
            }) else row
        } else selectedRows
        val externalRows = withExternalWatchlistRails(traktContinueWatchingRows, traktWatchlist, simklWatchlist)
        val serverRows = withMediaServerRails(
            externalRows,
            if (mediaServerOwner?.isActive == true) mediaServerCatalogs.visibleRails(mediaServerRails) else emptyList(),
        )
        val importedRows = withImportedCatalogRails(serverRows, importedRails)
        val calendarRows = withReleaseCalendarRails(importedRows, upcomingEpisodes, upcomingMovies)
        // Editorial rails are spliced last; HomeRailPreferences.arrange re-groups everything by HomeRail and
        // places them at the EDITORIAL_COLLECTIONS slot (phone default order only, so TV drops them).
        // The profile's catalog layout first, then the section rails arrange what is left.
        val enriched = applyCatalogLayout(withEditorialCollectionsRails(calendarRows, editorialRails) + forYouCatalogs)
        val rows = railPreferences?.let { preferences ->
            preferences.arrange(enriched, railSurface, preferences.state.value)
        } ?: enriched
        val visibleRows = renderedOwner?.let { owner ->
            withoutContinueWatchingItems(rows, pendingContinueWatchingDismissals, owner)
        } ?: rows
        // Native admission is the final boundary even for Trakt/Simkl/editorial/server rails.
        // Their presentation items cannot manufacture certification lost before this layer.
        val admitted = renderedOwner?.let { repo.admitClientHomeRows(visibleRows, it).getOrNull() } ?: emptyList()
        val visible = if (ticket != null && railPreferences != null && (picks.isNotEmpty() || watched != null)) {
            val ui = _forYouUi.value
            val currentInterests = ui.enabled && ui.profileId == ticket.owner.profileId && ui.openingState != null &&
                ui.openingState == forYouStore?.state?.value
            homeSelection.applyToAdmitted(ticket, admitted, if (currentInterests) forYouCatalogs else emptyList(),
                editorialRails, watched?.items?.firstOrNull(), isLive = railPreferences.taste::isLive)
        } else admitted
        val protected = renderedOwner?.let { (repo as? NativeCatalogRepository)?.livePolicy(it) }
        _state.value = UiState.Success(protected?.generalRows(visible) ?: visible)
    }

    /** The profile's synced catalog layout, the same hide and order rule Apple's Home board applies. */
    private fun applyCatalogLayout(rows: List<Catalog>): List<Catalog> {
        val store = catalogLayout ?: return rows
        val applied = com.vortx.android.home.CatalogLayoutPolicy.applyToHome(rows, store.state.value)
        if (applied.hiddenCount > 0 && !store.noteSeen) _catalogLayoutNote.value = true
        val local = railPreferences?.homeLayout ?: return applied.rows
        val viewer = local.owner() ?: return applied.rows
        val owner = renderedOwner ?: return applied.rows
        if (!viewer.admitsNative(owner.principal, owner.profileId)) return applied.rows
        return local.read(viewer).applyHomeLayout(applied.rows)
    }

    fun removeFromContinueWatching(item: MetaItem) {
        if (currentContinueWatchingPermit().selection.source != ContinueWatchingSource.LOCAL || !isContinueWatchingTapCurrent(item)) return
        val owner = renderedOwner ?: return
        val target = ContinueWatchingDismissal(owner, item.type, item.id)
        if (!pendingContinueWatchingDismissals.add(target)) return
        retireSuggestions()
        val current = (_state.value as? UiState.Success)?.data
        if (current != null) {
            captureContinueWatchingRollback(current, target)?.let { continueWatchingRollbacks[target] = it }
            publishHome()
        }
        scope.launch {
            val confirmed = withContext(dismissalDispatcher) {
                val removed = repo.removeFromContinueWatching(target)
                removed.isSuccess && awaitContinueWatchingAbsent(
                    target = target,
                    snapshot = { repo.continueWatchingSnapshot(owner) },
                    timeoutMs = confirmationTimeoutMs,
                    pollMs = confirmationPollMs,
                )
            }
            if (renderedOwner != owner) {
                pendingContinueWatchingDismissals.remove(target)
                continueWatchingRollbacks.remove(target)
            } else if (confirmed) {
                pendingContinueWatchingDismissals.remove(target)
                continueWatchingRollbacks.remove(target)
                latestAuthoritativeRows = latestAuthoritativeRows?.let {
                    withoutContinueWatchingItems(it, setOf(target), owner)
                }
                baseRows = withoutContinueWatchingItems(baseRows, setOf(target), owner)
                publishHome()
                refreshSuggestions()
            } else if (pendingContinueWatchingDismissals.remove(target)) {
                latestAuthoritativeRows?.let { rows ->
                    baseRows = continueWatchingRollbacks.remove(target)
                        ?.let { restoreContinueWatchingItem(rows, it) }
                        ?: rows
                }
                publishHome()
                refreshSuggestions()
            }
        }
    }

    fun loadNextPage(catalog: Catalog) {
        scope.launch { repo.loadHomeRowNextPage(catalog) }
    }

    fun loadMoreRows() {
        scope.launch { repo.loadMoreHomeRows() }
    }

    private companion object {
        const val EMPTY_TIMEOUT_MS = 15_000L
        const val CONFIRMATION_TIMEOUT_MS = 3_000L
        const val CONFIRMATION_POLL_MS = 75L
    }
}

/** A late Trakt completion can assign Home only while the exact external session/toggle receipt still holds. */
internal fun isTraktContinueWatchingReceiptCurrent(
    receipt: TraktContinueWatchingReceipt,
    currentSessionEpoch: Long?,
    currentToggleRevision: Long,
    currentlyEnabled: Boolean,
): Boolean = currentlyEnabled &&
    receipt.sessionEpoch != null &&
    receipt.sessionEpoch == currentSessionEpoch &&
    receipt.toggleRevision == currentToggleRevision

private data class ContinueWatchingRollback(
    val row: Catalog,
    val rowIndex: Int,
    val item: MetaItem,
    val itemIndex: Int,
)

private fun captureContinueWatchingRollback(
    rows: List<Catalog>,
    target: ContinueWatchingDismissal,
): ContinueWatchingRollback? {
    val rowIndex = rows.indexOfFirst { it.id == "continue" }
    val row = rows.getOrNull(rowIndex) ?: return null
    val itemIndex = row.items.indexOfFirst { it.type == target.type && it.id == target.id }
    val item = row.items.getOrNull(itemIndex) ?: return null
    return ContinueWatchingRollback(row, rowIndex, item, itemIndex)
}

private fun restoreContinueWatchingItem(
    rows: List<Catalog>,
    rollback: ContinueWatchingRollback,
): List<Catalog> {
    val existingRowIndex = rows.indexOfFirst { it.id == rollback.row.id }
    if (existingRowIndex < 0) {
        val insertionIndex = rollback.rowIndex.coerceIn(0, rows.size)
        return rows.toMutableList().apply {
            add(insertionIndex, rollback.row.copy(items = listOf(rollback.item)))
        }
    }
    val existingRow = rows[existingRowIndex]
    if (existingRow.items.any { it.type == rollback.item.type && it.id == rollback.item.id }) return rows
    val restoredItems = existingRow.items.toMutableList().apply {
        add(rollback.itemIndex.coerceIn(0, size), rollback.item)
    }
    return rows.toMutableList().apply {
        this[existingRowIndex] = existingRow.copy(items = restoredItems)
    }
}

internal fun withoutContinueWatchingItems(
    rows: List<Catalog>,
    pending: Set<ContinueWatchingDismissal>,
    owner: ContinueWatchingOwner,
): List<Catalog> {
    val removed = pending.filterTo(hashSetOf()) { it.owner == owner }
    if (removed.isEmpty()) return rows
    return rows.mapNotNull { row ->
        if (row.id != "continue") return@mapNotNull row
        row.copy(
            items = row.items.filterNot { item ->
                ContinueWatchingDismissal(owner, item.type, item.id) in removed
            },
        ).takeIf { it.items.isNotEmpty() }
    }
}

internal suspend fun awaitContinueWatchingAbsent(
    target: ContinueWatchingDismissal,
    snapshot: suspend () -> Result<ContinueWatchingSnapshot>,
    timeoutMs: Long = 3_000L,
    pollMs: Long = 75L,
): Boolean = withTimeoutOrNull(timeoutMs) {
    var authoritative = snapshot().getOrNull() ?: return@withTimeoutOrNull false
    while (authoritative.owner == target.owner && authoritative.items.any { it.id == target.id && it.type == target.type }) {
        delay(pollMs)
        authoritative = snapshot().getOrNull() ?: return@withTimeoutOrNull false
    }
    authoritative.owner == target.owner
} ?: false

internal class DiscoverPaginationState {
    private var exhausted = false
    private var countAtLoad = 0
    private var generation = 0L

    fun reset() {
        exhausted = false
        countAtLoad = 0
        generation += 1L
    }

    fun begin(itemCount: Int): Long {
        countAtLoad = itemCount
        return generation
    }

    fun settle(token: Long, result: DiscoverResult): DiscoverResult? {
        if (token != generation) return null
        if (result.items.size <= countAtLoad) exhausted = true
        return surface(result)
    }

    fun surface(result: DiscoverResult): DiscoverResult {
        if (result.filters.pageGeneration != null) return result
        val hasNextPage = result.filters.hasNextPage || (!exhausted && result.items.isNotEmpty())
        return result.copy(filters = result.filters.copy(hasNextPage = hasNextPage))
    }

    fun isCurrent(token: Long): Boolean = token == generation
}

/// Discover: the engine-driven type/catalog/genre pivot. REPLACES the old static-[MediaType]
/// chip switch: that switch dispatched the SAME `args: null` Load regardless of which chip was tapped
/// (see [com.vortx.android.engine.EngineActions.loadDiscover]'s old doc), so every type/catalog
/// selection rendered the exact same rail -- the "Discover chips are inert" bug this session fixes.
/// Every selection now re-dispatches the chip's own `request` JSON verbatim (never reconstructed), and
/// filters + items come back from a SINGLE engine round-trip (see
/// the engine repository's discover mapping).
class DiscoverViewModel(
    private val repo: CatalogRepository,
    private val catalogPreferences: CatalogPreferencesStore = CatalogPreferencesStore.inMemory(),
    private val currentYear: () -> Int = { Year.now().value },
    private val filterFillFloor: Int = FILTER_FILL_FLOOR,
) : ViewModel() {
    private val _state = MutableStateFlow<UiState<DiscoverResult>>(UiState.Loading)
    val state: StateFlow<UiState<DiscoverResult>> = _state.asStateFlow()

    private val _loadingMore = MutableStateFlow(false)
    val loadingMore: StateFlow<Boolean> = _loadingMore.asStateFlow()
    private val _pageFailed = MutableStateFlow(false)
    val pageFailed = _pageFailed.asStateFlow()
    private var automaticPages = 0
    private data class GridReturn(val type: MediaType, val id: String, val query: DiscoverQuery)
    private var gridReturn: GridReturn? = null

    val advancedFilters: StateFlow<AdvancedDiscoverFilters> = catalogPreferences.filters
    private val _refinement = MutableStateFlow(DiscoverRefinement())
    internal val refinement = _refinement.asStateFlow()
    private var selectedOwner: ContinueWatchingOwner? = null
    private val _localOnly = MutableStateFlow(false)
    internal val localOnly = _localOnly.asStateFlow()
    private val query get() = DiscoverQuery(advancedFilters.value, refinement.value)

    internal fun isCurrentDiscover(result: DiscoverResult): Boolean =
        (_state.value as? UiState.Success)?.data === result && selectJob?.isActive != true &&
            result.owner == repo.continueWatchingOwner()

    internal fun acceptsDiscoverItem(result: DiscoverResult, item: MetaItem, shown: DiscoverQuery): Boolean =
        shown == query && isCurrentDiscover(result) && result.items.any { it === item } &&
            shown.matches(item, java.time.Clock.systemDefaultZone(), currentYear(), localOnly.value) && isCurrentDiscover(result)

    internal fun applyDiscoverQuery(result: DiscoverResult, next: DiscoverQuery, restored: Boolean = false): Boolean {
        if (!next.refinement.valid || !isCurrentDiscover(result)) return false
        _localOnly.value = restored || next.refinement.activeCount > 0
        if (query != next) gridReturn = null
        _refinement.value = next.refinement
        catalogPreferences.setFilters(next.filters)
        return true
    }

    private var currentRequestJson: String? = null
    private var everLoaded = false
    private var selectJob: Job? = null
    private var pageJob: Job? = null
    private val pagination = DiscoverPaginationState()
    private val selectionGeneration = AtomicLong()

    /// Group-1 reactivity (see [CatalogRepository.ctxUpdates]): re-drives the CURRENT selection
    /// whenever an add-on is installed/removed or the signed-in identity changes, so Discover's
    /// catalogs/chips pick up the new add-on set live instead of needing a stray chip tap or a restart
    /// (device finding 1c). Runs for the ViewModel's whole lifetime, independent of [select]/[selectJob]
    /// (a manual pivot cancels/replaces the in-flight load same as before; this just ALSO fires that
    /// same load path on an external change). The FIRST tick (fired immediately on collection, see
    /// [CatalogRepository.ctxUpdates]) is the screen's normal entry-point load, replacing the old
    /// `init { select(null) }`.
    init {
        viewModelScope.launch {
            repo.ctxUpdates().collect { reconcileSelection() }
        }
        repo.onLiveProtectionChanged(viewModelScope) {
            val current = (_state.value as? UiState.Success)?.data
            val viewer = repo.continueWatchingOwner()
            val rules = (repo as? NativeCatalogRepository)?.livePolicy(viewer)
                ?: return@onLiveProtectionChanged
            if (!rules.protected) return@onLiveProtectionChanged
            beginSelection(false)
            currentRequestJson = null
            _state.value = UiState.Success(if (current?.owner == viewer) rules.generalDiscover(current)
                else DiscoverResult(owner = viewer))
        }
        viewModelScope.launch {
            advancedFilters.drop(1).collectLatest {
                automaticPages = 0
                gridReturn = null
                maybeAutoFillFilteredGrid()
            }
        }
    }

    /// The ctx-change re-drive (see [init]'s doc). Device finding: with the "TV" type chip selected
    /// showing one add-on's channels, removing that add-on left both the stale channels AND the dead
    /// type/catalog chip on screen until the user tapped another chip or restarted. A straight
    /// `select(currentRequestJson, ...)` re-dispatch can't fix this -- [currentRequestJson] is the
    /// engine's own verbatim `request` for the now-uninstalled add-on's catalog, and re-selecting the
    /// EXACT SAME request the engine already has selected does not force it to recompute `selectable`
    /// against the current add-on set, so both the stale grid and the stale chip stick around.
    ///
    /// Instead: always ask for the engine's own DEFAULT selection first ([requestJson] = null), which
    /// always recomputes `selectable` fresh from whatever add-ons are CURRENTLY installed (mirrors a
    /// first-time entry into Discover, and the engine/Apple's own fallback). If the user's prior pick
    /// is still offered among that fresh `selectable` (the common case -- an unrelated add-on
    /// installed/removed, or nothing to do with the current selection), immediately re-select it so
    /// their place in Discover isn't reset just because *something* changed -- this is what keeps
    /// "installing an add-on adds its chips/catalogs live" working. If it is NOT offered anymore (its
    /// add-on was the one removed), the fresh default result IS the reconciled state: the dead
    /// channels and the dead chip are both gone, with no chip tap or restart needed.
    private fun reconcileSelection() {
        val owner = repo.continueWatchingOwner()
        val changed = selectedOwner != owner
        if (changed) {
            currentRequestJson = null
            _refinement.value = DiscoverRefinement()
            _localOnly.value = false
        }
        selectedOwner = owner
        val requestJson = currentRequestJson
        val token = beginSelection(!everLoaded || changed)
        selectJob = viewModelScope.launch {
            val fresh = repo.discover(null)
            if (selectionGeneration.get() != token || owner != repo.continueWatchingOwner()) return@launch
            val stillOffered = requestJson != null && fresh.getOrNull()?.filters?.let { f ->
                f.types.any { it.requestJson == requestJson } ||
                    f.catalogs.any { it.requestJson == requestJson } ||
                    f.genres.any { it.requestJson == requestJson }
            } == true
            if (selectionGeneration.get() != token || owner != repo.continueWatchingOwner()) return@launch
            val result = if (stillOffered) repo.discover(requestJson) else fresh
            if (selectionGeneration.get() != token || owner != repo.continueWatchingOwner()) return@launch
            currentRequestJson = if (stillOffered) requestJson else null
            _state.value = result.mapCatching {
                check(it.owner == null || it.owner == owner)
                pagination.surface(it.copy(owner = owner))
            }.toUiState()
            everLoaded = true
        }
        selectJob?.autoFillOnSuccess(token)
    }

    /// Pivot to a specific type/catalog/genre. [requestJson] is null for the engine's own default
    /// (first load, and the entry point for the whole screen), or a chip's `requestJson` from the
    /// current [DiscoverResult.filters]. [showLoading] is false for a background re-drive (an add-on
    /// change while the user is already browsing a selection) so the grid doesn't flash back to the
    /// shimmer underneath them.
    fun select(requestJson: String?, showLoading: Boolean = true) {
        val owner = repo.continueWatchingOwner()
        if (owner != selectedOwner) return
        currentRequestJson = requestJson
        val token = beginSelection(showLoading)
        selectJob = viewModelScope.launch {
            val result = repo.discover(requestJson)
            if (selectionGeneration.get() != token || owner != repo.continueWatchingOwner()) return@launch
            _state.value = result.mapCatching {
                check(it.owner == null || it.owner == owner)
                pagination.surface(it.copy(owner = owner))
            }.toUiState()
            everLoaded = true
        }
        selectJob?.autoFillOnSuccess(token)
    }

    fun retry() = select(currentRequestJson)

    internal fun rememberGridReturn(item: MetaItem) {
        if (selectJob?.isActive != true) gridReturn = GridReturn(item.type, item.id, query)
    }

    internal fun takeGridReturn(): MetaItem? {
        val target = gridReturn ?: return null
        gridReturn = null
        if (target.query != query) return null
        val result = (_state.value as? UiState.Success)?.data ?: return null
        return filteredItems(result).firstOrNull { it.type == target.type && it.id == target.id }
    }

    fun setAdvancedFilters(filters: AdvancedDiscoverFilters) {
        val result = (_state.value as? UiState.Success)?.data ?: return
        applyDiscoverQuery(result, DiscoverQuery(filters))
    }

    fun clearAdvancedFilters() = setAdvancedFilters(AdvancedDiscoverFilters.EMPTY)

    fun filteredItems(result: DiscoverResult): List<MetaItem> {
        if (result.owner != repo.continueWatchingOwner()) return emptyList()
        val applied = query
        if (applied.activeCount == 0) return result.items
        val clock = java.time.Clock.systemDefaultZone()
        val snapshot = java.time.Clock.fixed(clock.instant(), clock.zone)
        val year = currentYear()
        val strict = localOnly.value
        return result.items.filter { applied.matches(it, snapshot, year, strict) }
    }

    fun advancedGenreOptions(result: DiscoverResult): List<String> = advancedDiscoverGenreOptions(result)

    fun showsAdvancedSeasonFilters(result: DiscoverResult): Boolean = isAdvancedDiscoverSeriesContext(result)

    /// "Load more" (DESIGN-SYSTEM.md §4 "Discover / Search": "'Load more' (per-catalog skip)"). The
    /// engine APPENDS the next page to the already-loaded catalog, so the returned items already
    /// contain everything loaded so far -- no manual merge needed here.
    fun loadMore() {
        automaticPages = 0
        requestPage()
    }

    private fun requestPage() {
        val current = (_state.value as? UiState.Success)?.data ?: return
        if (!current.filters.hasNextPage || _loadingMore.value || !isCurrentDiscover(current)) return
        val token = pagination.begin(current.items.size)
        _loadingMore.value = true
        _pageFailed.value = false
        pageJob = viewModelScope.launch {
            var shouldAutoFill = false
            try {
                val page = current.filters.pageGeneration?.let { repo.discoverNextPage(it) } ?: repo.discoverNextPage()
                page.onSuccess { result ->
                    if (current.owner != repo.continueWatchingOwner() ||
                        result.owner != null && result.owner != current.owner) return@onSuccess
                    pagination.settle(token, result.copy(owner = current.owner))?.let {
                        _state.value = UiState.Success(it)
                        shouldAutoFill = true
                    }
                }.onFailure { if (pagination.isCurrent(token)) _pageFailed.value = true }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Throwable) {
                if (pagination.isCurrent(token)) _pageFailed.value = true
            } finally {
                if (pagination.isCurrent(token)) _loadingMore.value = false
            }
            if (shouldAutoFill) maybeAutoFillFilteredGrid()
        }
    }

    /** Pulls additional pages while strict client filters leave too few visible cards. */
    private fun maybeAutoFillFilteredGrid() {
        val current = (_state.value as? UiState.Success)?.data ?: return
        val filters = advancedFilters.value
        if (localOnly.value || !filters.isActive || filteredItems(current).size >= filterFillFloor ||
            !current.filters.hasNextPage || _pageFailed.value || _loadingMore.value || automaticPages >= MAX_AUTOMATIC_PAGES) return
        automaticPages++
        requestPage()
    }

    private fun beginSelection(showLoading: Boolean): Long {
        val token = selectionGeneration.incrementAndGet()
        selectJob?.cancel()
        resetPagination()
        if (showLoading) _state.value = UiState.Loading
        return token
    }

    private fun Job.autoFillOnSuccess(token: Long) {
        invokeOnCompletion { error ->
            if (error == null && selectionGeneration.get() == token) {
                viewModelScope.launch {
                    if (selectionGeneration.get() == token) maybeAutoFillFilteredGrid()
                }
            }
        }
    }

    private fun resetPagination() {
        pagination.reset()
        gridReturn = null
        automaticPages = 0
        _pageFailed.value = false
        pageJob?.cancel()
        pageJob = null
        _loadingMore.value = false
    }

    private companion object {
        const val MAX_AUTOMATIC_PAGES = 4
        const val FILTER_FILL_FLOOR = 18
    }
}

/// Library: the engine-driven type/sort pivot + add/remove. Re-loads on every filter switch and
/// after a library mutation, keeping the currently applied [requestJson] so a remove doesn't silently
/// reset the user's filter/sort choice.
class LibraryViewModel(private val repo: CatalogRepository) : ViewModel() {
    private val _state = MutableStateFlow<UiState<LibraryResult>>(UiState.Loading)
    val state: StateFlow<UiState<LibraryResult>> = _state.asStateFlow()
    private var genreProfileID: String? = null
    private val _genreScope = MutableStateFlow<Pair<String?, ContinueWatchingOwner?>>(null to null)
    internal val genreScope = _genreScope.asStateFlow()
    internal var tvReturnFocus: TvLibraryFocus? = null
        private set

    internal fun rememberTvCard(focus: TvLibraryFocus, item: MetaItem, open: (() -> Unit)?, mark: Boolean?,
                                choice: com.vortx.android.integrations.TrackerLibraryChoice?,
                                onRefresh: (TvLibraryFocus) -> Unit) {
        val library = (_state.value as? UiState.Success)?.data ?: return
        val live = focus.rebind(item, library.owner, library.items) ?: return
        if (!focus.current() || repo.continueWatchingOwner() != focus.owner) return
        tvReturnFocus = focus
        if (open != null) {
            open()
            return
        }
        val native = repo as? NativeCatalogRepository ?: return
        val request = currentRequestJson
        viewModelScope.launch {
            if (mark == null) com.vortx.android.integrations.TrackerLibraryChoice.run(choice) {
                native.removeLibraryCard(live.id, focus.owner, live.type) { focus.current() && choice?.current?.invoke() != false }
            } else native.markLibraryCard(live, mark, focus.owner, focus::current)
            if (tvReturnFocus !== focus || currentRequestJson != request || !focus.current()) return@launch
            val result = repo.library(request)
            if (tvReturnFocus === focus && currentRequestJson == request &&
                result.getOrNull()?.owner == focus.owner && focus.current()) {
                publishLibrary(result)
                onRefresh(focus)
            }
        }
    }

    internal fun finishTvFocus(focus: TvLibraryFocus) {
        if (tvReturnFocus === focus) tvReturnFocus = null
    }

    private val randomPicker = RandomLibraryPickModel(
        scope = viewModelScope,
        captureOwner = repo::continueWatchingOwner,
        captureProfile = {
            ProfileStore.sharedOrNull()?.let { store ->
                store.active?.let { RandomLibraryPickProfile(it, selectionReady = !store.needsPicker) }
            }
        },
        readLibrary = { repo.library(null) },
    )
    internal val randomPickState = randomPicker.state

    private var currentRequestJson: String? = null
    private var everLoaded = false
    private var loadJob: Job? = null

    /// Group-1 reactivity (see [CatalogRepository.ctxUpdates]): Library is DERIVED state
    /// (`ctx.library`), so an Add-to-Library from Detail/a poster, or a Remove from this screen's OWN
    /// trash badge, must re-render this grid the instant either happens -- not only on the next screen
    /// visit or a stray filter-chip tap (device finding 1a). Collected for the ViewModel's whole
    /// lifetime; the FIRST tick (fired immediately, see [CatalogRepository.ctxUpdates]) is the screen's
    /// normal entry-point load, replacing the old `init { load(null) }`.
    init {
        viewModelScope.launch {
            repo.ctxUpdates().collect {
                randomPicker.clear()
                load(currentRequestJson, showLoading = !everLoaded)
            }
        }
        repo.onLiveProtectionChanged(viewModelScope) {
            randomPicker.clear()
            tvReturnFocus = null
            load(currentRequestJson)
        }
        viewModelScope.launch {
            // A locked/pending profile handoff can intentionally suppress repository ctx emission.
            ProfileStore.sharedOrNull()?.activeProfile?.collect { profile ->
                if (genreProfileID != profile?.id) {
                    genreProfileID = profile?.id
                    _genreScope.value = genreProfileID to null
                }
                randomPicker.clear()
            }
        }
    }

    internal fun pickRandom(filter: RandomLibraryFilter = randomPickState.value.filter) = randomPicker.pick(filter)

    internal fun clearRandomPick() = randomPicker.clear()

    /** Explicit UI Open/Play only; the model re-reads local membership before accepting navigation. */
    internal fun randomPickForAction(onAccepted: (MetaItem) -> Unit) = randomPicker.openPreview(onAccepted)

    fun load(requestJson: String?, showLoading: Boolean = true) {
        currentRequestJson = requestJson
        loadJob?.cancel()
        if (showLoading) _state.value = UiState.Loading
        loadJob = viewModelScope.launch {
            publishLibrary(repo.library(requestJson))
            everLoaded = true
        }
    }

    private fun publishLibrary(result: Result<LibraryResult>) {
        result.getOrNull()?.let { library ->
            _genreScope.value = library.owner?.let { it.profileId to it } ?: (genreProfileID to null)
        }
        _state.value = result.toUiState()
    }

    fun retry() = load(currentRequestJson)

    /// Remove a title from the Library (the grid's per-poster "x" control). [repo.removeFromLibrary] is
    /// itself a ctx broadcast, so [ctxUpdates] also re-loads independently -- this explicit reload just
    /// keeps the removal feeling instant rather than waiting on the next event tick.
    internal fun remove(item: MetaItem, choice: com.vortx.android.integrations.TrackerLibraryChoice?) {
        val result = (_state.value as? UiState.Success)?.data ?: return
        if (result.items.none { it === item }) return
        viewModelScope.launch {
            if (choice?.current?.invoke() == false) return@launch
            com.vortx.android.integrations.TrackerLibraryChoice.run(choice) {
                if (repo is NativeCatalogRepository) {
                    val owner = result.owner ?: return@run
                    repo.removeLibraryCard(item.id, owner, item.type) { choice?.current?.invoke() != false }
                } else repo.removeFromLibrary(item.id)
            }
            publishLibrary(repo.library(currentRequestJson))
        }
    }

    /// Mark/unmark a saved title watched from the TV Library card's long-press menu (the 10-foot analogue of
    /// the phone poster quick-action). Fires the engine's card-level `MetaItemMarkAsWatched`
    /// ([repo.setCatalogWatched]) -- itself a ctx broadcast, so [ctxUpdates] re-loads the grid; the explicit
    /// reload just keeps the watched dot feeling instant.
    fun markWatched(item: MetaItem, isWatched: Boolean) {
        viewModelScope.launch {
            repo.setCatalogWatched(item, isWatched)
            publishLibrary(repo.library(currentRequestJson))
        }
    }
}

/** One owner-fenced read for the two non-library projections shown at the top of the Library landing. */
data class LibraryLandingResult(
    val owner: ContinueWatchingOwner,
    val continueWatching: List<MetaItem>,
    val playbackHistory: List<MetaItem>,
)

/**
 * Keeps Library's Continue Watching rail and full playback History coherent across profile/account
 * changes. It intentionally does not derive either list from `library()`; native playback may contain an
 * unsaved watched title, while a saved title can still be unwatched.
 */
class LibraryLandingViewModel(private val repo: CatalogRepository) : ViewModel() {
    private val _state = MutableStateFlow<UiState<LibraryLandingResult>>(UiState.Loading)
    val state: StateFlow<UiState<LibraryLandingResult>> = _state.asStateFlow()

    private var loadJob: Job? = null
    private var everLoaded = false

    init {
        viewModelScope.launch {
            repo.ctxUpdates().collect { load(showLoading = !everLoaded) }
        }
        repo.onLiveProtectionChanged(viewModelScope) { load(showLoading = true) }
    }

    fun retry() = load(showLoading = true)

    internal fun localContinueWatchingResume(owner: ContinueWatchingOwner, item: MetaItem): MetaItem? {
        val ownerToken = com.vortx.android.player.PlaybackOwnerEpoch.capture() ?: return null
        if (!continueWatchingOwnerIsKnown(owner, owner.profileId)) return null
        fun row() = (_state.value as? UiState.Success)?.data?.takeIf { it.owner == owner }
            ?.continueWatching?.singleOrNull { it.matchesContinueWatchingTarget(item) }
        val admission = com.vortx.android.home.ContinueWatchingAdmission(downloadedResumeOwner = ownerToken,
            acceptsPosition = { row()?.matchesContinueWatchingResume(item) == true }) {
            repo.continueWatchingOwner() == owner && row() != null
        }
        return item.copy(continueWatchingAdmission = admission).takeIf { admission.canStart() }
    }

    /** Keep the Library-local Continue Watching rail's long-press removal functional without creating Home. */
    fun removeFromContinueWatching(item: MetaItem) {
        val owner = repo.continueWatchingOwner()
        viewModelScope.launch {
            repo.removeFromContinueWatching(ContinueWatchingDismissal(owner, item.type, item.id))
                .onSuccess { load(showLoading = false) }
        }
    }

    private fun load(showLoading: Boolean) {
        loadJob?.cancel()
        if (showLoading) _state.value = UiState.Loading
        loadJob = viewModelScope.launch {
            _state.value = loadLibraryLanding(repo).toUiState()
            everLoaded = true
        }
    }
}

/** Shared by the UI ViewModel and its contract test so an owner switch cannot publish mixed projections. */
internal suspend fun loadLibraryLanding(repo: CatalogRepository): Result<LibraryLandingResult> = runCatching {
    val owner = repo.continueWatchingOwner()
    val history = repo.playbackHistorySnapshot(owner).getOrThrow()
    val continueWatching = repo.continueWatchingSnapshot(owner).getOrThrow()
    check(history.owner == owner) { "Playback history owner changed." }
    check(continueWatching.owner == owner) { "Continue Watching owner changed." }
    check(repo.continueWatchingOwner() == owner) { "Library landing owner changed." }
    LibraryLandingResult(
        owner = owner,
        continueWatching = continueWatching.items,
        playbackHistory = history.items,
    )
}

/// The current query can have local cards while its debounced add-on search loads or fails.
internal data class SearchScreenState(
    val query: String,
    val content: UiState<List<MetaItem>>,
    val isLoading: Boolean = false,
    val pageActions: List<SearchPageAction> = emptyList(),
    val viewerGeneration: Long = 0,
    val peopleAllowed: Boolean = false,
    val local: SearchHomeMatches = SearchHomeMatches(),
) {
    val items: List<MetaItem> = local.merge((content as? UiState.Success)?.data.orEmpty())
}

@OptIn(ExperimentalCoroutinesApi::class)
class SearchViewModel(
    private val repo: CatalogRepository,
    private val historyStore: SearchHistoryStore,
    scopeOverride: CoroutineScope? = null,
) : ViewModel() {
    /// A query paired with whether it should be debounced. Typing carries `debounce = true` (the calm
    /// 350ms settle); an IME "Search" submit re-issues the SAME text with `debounce = false` so the search
    /// runs immediately (mirrors Apple's `.onSubmit` skipping the debounce `Task.sleep`). The `debounce`
    /// flag differs, so the flatMapLatest below cancels the pending debounced run and dispatches at once.
    private data class SearchRequest(val text: String, val debounce: Boolean, val viewer: SearchViewer?, val generation: Long = 0)
    private val _request = MutableStateFlow(SearchRequest("", true, historyStore.viewer()))
    private val idle = SearchScreenState("", UiState.Success(emptyList()))
    // Only the shared search keeps a short window for Back. Derived collectors must release it
    // immediately or their own timeout doubles that window and keeps Home updates running.
    private val whileVisible = SharingStarted.WhileSubscribed(replayExpirationMillis = 0)
    private val pageRequests = Channel<SearchPageAction>(capacity = 1)
    private var viewerGeneration = 0L
    private var dispatched: SearchRequest? = null
    val query: StateFlow<String> = _request
        .map { it.text }
        .stateIn(scopeOverride ?: viewModelScope, SharingStarted.Eagerly, "")

    private val _history = MutableStateFlow(historyStore.load())
    val history: StateFlow<List<String>> = _history.asStateFlow()

    private val stateScope = scopeOverride ?: viewModelScope
    internal val liveStations = LiveViewModel(repo, stateScope, searchProjection = true)

    init {
        repo.onLiveProtectionChanged(stateScope) {
            viewerGeneration++
            dispatched = null
            pageRequests.tryReceive()
            _request.value = SearchRequest("", true, historyStore.viewer(), viewerGeneration)
        }
        // The same profile ID can exist under two accounts. Retire old queries even when the
        // activity still owns this ViewModel and no Search screen is currently collecting it.
        stateScope.launch {
            historyStore.viewers.collect { viewer ->
                if (_request.value.viewer != viewer) {
                    viewerGeneration++
                    liveStations.publishSearch(null)
                    dispatched = null
                    _request.value = SearchRequest("", true, viewer, viewerGeneration)
                    pageRequests.tryReceive() // Only one click can be buffered.
                }
                _history.value = historyStore.load(viewer)
            }
        }
    }

    // Match StateFlow's equality. A quick edit and undo can be conflated to the same request.
    private fun current(request: SearchRequest) =
        request.viewer != null && request == _request.value && request.viewer == historyStore.viewer()

    private val catalogState: StateFlow<SearchScreenState> = _request
        .flatMapLatest { request ->
            val rawQuery = request.text
            val generation = request.generation
            dispatched = null
            flow {
                val q = rawQuery.trim()
                if (!current(request)) {
                    emit(idle)
                    return@flow
                }
                if (isSearchQueryEligible(q)) {
                    emit(SearchScreenState(rawQuery, UiState.Loading, isLoading = true))
                    // An IME submit re-issues the same text with debounce = false so the search fires now.
                    if (request.debounce) delay(SEARCH_DEBOUNCE_MS)
                    if (!current(request)) {
                        emit(idle)
                        return@flow
                    }
                } else {
                    // An empty native query also revokes the previous ticket. Clear the previous
                    // viewer’s cards and source actions before waiting for that IO operation.
                    emit(idle.copy(query = rawQuery))
                }
                dispatched = request
                emitAll(
                    repo.searchPagesForDisplay(q, pageRequests.receiveAsFlow(), request.viewer?.hidden.orEmpty().toSet()) { mount, profile ->
                        historyStore.admits(request.viewer, mount, profile)
                    }
                        .map { (items, isLoading, actions, peopleAllowed) ->
                            if (!current(request)) return@map idle
                            // A raw station hit lacks the exact visible membership and safe route.
                            val titles = items.filterNot { LiveTypes.contains(it.type.id) }
                            val content = if (isLoading && titles.isEmpty()) {
                                UiState.Loading
                            } else {
                                UiState.Success(titles)
                            }
                            SearchScreenState(rawQuery, content, isLoading, actions,
                                peopleAllowed = peopleAllowed && isSearchQueryEligible(q) && request.viewer?.kids == false)
                        }
                        .catch { error ->
                            if (!current(request)) return@catch emit(idle)
                            emit(
                                SearchScreenState(
                                    rawQuery,
                                    UiState.Error(error.message ?: "Something went wrong loading your add-ons."),
                                ),
                            )
                        },
                )
            }.map { it.copy(viewerGeneration = generation) }
        }
        .stateIn(stateScope, SharingStarted.WhileSubscribed(5_000, replayExpirationMillis = 0), idle)

    // One Home subscription for cards, completions and live stations. Keep it out of the
    // five-second Back window and normalize the native board off the UI thread once per update.
    private val searchHome = _request.map { it.generation to it.viewer }.distinctUntilChanged()
        .flatMapLatest { (generation, viewer) ->
            flow<HomeUpdate?> {
                emit(null)
                if (viewer != null && viewer == historyStore.viewer()) {
                    if (repo is NativeCatalogRepository) {
                        emitAll(repo.searchHomeUpdates { mount, profile -> historyStore.admits(viewer, mount, profile) })
                    } else emitAll(repo.homeUpdates())
                }
            }.catch { emit(null) }.map { home ->
                val admitted = home?.takeIf { viewer != null && (viewer.account == null || it.profileId.equals(viewer.profile, ignoreCase = true)) }
                if (generation == viewerGeneration && viewer == historyStore.viewer()) {
                    liveStations.publishSearch(admitted?.takeIf { viewer?.kids == false && it.profileId == viewer.profile })
                }
                fun index() = SearchHomeIndex(admitted?.rows.orEmpty(), viewer?.hidden)
                generation to if (admitted != null && repo is NativeCatalogRepository) {
                    withContext(Dispatchers.Default) { index() }
                } else index()
            }
        }

    // Typing must not wait for an older provider to finish cancelling. Reuse this projection
    // through the incremental catalog updates instead of rescanning Home on each response.
    private val localTitles = combine(_request, searchHome) { request, (generation, index) ->
        request to if (generation == request.generation) index.matches(request.text) else SearchHomeMatches()
    }

    internal val screenState: StateFlow<SearchScreenState> = combine(catalogState, localTitles) { screen, (request, local) ->
        val latest = _request.value
        if (!current(latest)) return@combine idle.copy(viewerGeneration = viewerGeneration)
        val active = if (screen.viewerGeneration == viewerGeneration && screen.query == latest.text) screen else {
            val loading = isSearchQueryEligible(latest.text)
            SearchScreenState(latest.text, if (loading) UiState.Loading else UiState.Success(emptyList()),
                isLoading = loading, viewerGeneration = viewerGeneration)
        }
        if (request == latest) active.copy(local = local) else active
    }.stateIn(stateScope, whileVisible, idle)

    val state: StateFlow<UiState<List<MetaItem>>> = screenState
        .map { if (it.items.isEmpty()) it.content else UiState.Success(it.items) }
        .stateIn(stateScope, whileVisible, UiState.Success(emptyList()))

    // Suggestions use the same viewer and typed text, so submitting during debounce does not
    // re-read the Library. A failed lookup must not terminate later queries.
    private val engineSuggestions = _request.map { it.viewer to it.text }.distinctUntilChanged()
        .flatMapLatest { (viewer, text) ->
            flow {
                emit(emptyList<CoreSearchSuggestion>())
                if (viewer != null && viewer == historyStore.viewer() && isSearchQueryEligible(text.trim())) {
                    emitAll(repo.searchSuggestionUpdates(text.trim()))
                }
            }.catch { emit(emptyList()) }.map { (viewer to text) to it }
        }

    val suggestions: StateFlow<List<String>> = combine(screenState, engineSuggestions) { screen, (engineQuery, engine) ->
        val request = _request.value
        if (!current(request) || screen.viewerGeneration != viewerGeneration || screen.query != request.text ||
            engineQuery != (request.viewer to screen.query)) return@combine emptyList()
        searchSuggestionTitles(
            query = screen.query,
            continueWatching = screen.local.watching,
            engineSuggestions = engine.filterNot { LiveTypes.contains(it.type) },
            currentResults = (screen.content as? UiState.Success)?.data.orEmpty(),
            homeBoard = screen.local.titles,
        )
    }.stateIn(stateScope, whileVisible, emptyList())

    internal fun loadSearchPage(action: SearchPageAction) {
        val screen = screenState.value
        if (current(_request.value) && !screen.isLoading && screen.query == _request.value.text && action in screen.pageActions) {
            pageRequests.trySend(action)
        }
    }

    fun onQueryChange(value: String) {
        val request = _request.value
        if (current(request) && request.text != value) _request.value = request.copy(text = value, debounce = true)
    }

    /** Skip only a pending delay. A second IME event must not replace an active or settled batch. */
    fun submitQuery() {
        val request = _request.value
        if (current(request) && request.debounce && request != dispatched && isSearchQueryEligible(request.text.trim())) {
            _request.value = request.copy(debounce = false)
        }
    }

    fun recordHistory() {
        val request = _request.value
        if (!current(request)) return
        historyStore.add(request.text, request.viewer)
        _history.value = historyStore.load(request.viewer)
    }

    /** Bind each rendered field to its viewer. Delayed input must not act as the next account. */
    internal fun controls(displayed: SearchScreenState) = Controls(displayed)
    internal inner class Controls(private val displayed: SearchScreenState) {
        val viewerGeneration get() = displayed.viewerGeneration
        private fun active() = viewerGeneration == this@SearchViewModel.viewerGeneration && current(_request.value)
        fun type(text: String) { if (active()) onQueryChange(text) }
        fun submit() { if (active()) submitQuery() }
        fun pick(term: String) {
            if (!active() || displayed.query != _request.value.text ||
                (term !in history.value && term !in suggestions.value)) return
            val request = _request.value
            if (request.text.trim() == term.trim()) submitQuery()
            else _request.value = request.copy(text = term, debounce = false)
        }
        fun acceptsResult() = active() && displayed.query == _request.value.text
        fun acceptsPeople() = acceptsResult() && displayed.peopleAllowed && screenState.value.peopleAllowed
        fun acceptsRecommendations(owner: ContinueWatchingOwner): Boolean {
            val viewer = _request.value.viewer ?: return false
            return acceptsResult() && !viewer.kids && viewer.profile == owner.profileId &&
                viewer.account != null && owner.principal.equals("account.${viewer.account.id}", ignoreCase = true)
        }
        fun acceptsTitle(item: MetaItem, saved: SearchSavedTitles?): Boolean {
            if (!acceptsResult()) return false
            if (saved != null && saved.items.any { it === item }) return saved.current()
            val latest = screenState.value
            return latest.query == displayed.query && latest.viewerGeneration == viewerGeneration &&
                item in latest.items
        }
        fun unfilteredTitles(saved: SearchSavedTitles?): List<MetaItem> =
            screenState.value.items +
                saved?.takeIf { it.current() }?.items.orEmpty()
        fun savedTitles(): Flow<SearchSavedTitles> {
            val viewer = _request.value.viewer
            if (!acceptsResult() || viewer == null || viewer.kids || repo !is NativeCatalogRepository) {
                return flowOf(SearchSavedTitles())
            }
            return repo.searchSavedTitles(displayed.query) { mount, profile ->
                acceptsResult() && historyStore.admits(viewer, mount, profile)
            }
        }
        fun open(): Boolean {
            if (!acceptsResult()) return false
            recordHistory()
            return active()
        }
        fun clear() {
            if (!active()) return
            historyStore.clear(_request.value.viewer)
            _history.value = emptyList()
        }
    }

    private companion object {
        const val SEARCH_DEBOUNCE_MS = 350L
    }
}
