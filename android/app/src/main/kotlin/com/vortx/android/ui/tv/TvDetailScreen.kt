package com.vortx.android.ui.tv

import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import com.vortx.android.ui.components.LiveBackupButton
import com.vortx.android.iptv.LiveBackupMenu
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.ui.details.DetailReadingControl
import com.vortx.android.ui.details.DetailSection
import com.vortx.android.ui.details.detailMoney
import com.vortx.android.ui.details.rememberDetailPage
import com.vortx.android.ui.components.EpisodeNavigation
import com.vortx.android.model.MediaType
import com.vortx.android.model.Episode
import com.vortx.android.model.DownloadRecord
import com.vortx.android.downloads.downloadedEpisode
import com.vortx.android.downloads.captureDownloadedSelection
import com.vortx.android.downloads.openDownloadedPlayback
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.ui.components.PrivatePlaybackAction
import com.vortx.android.ui.components.leadingScrim
import com.vortx.android.ui.components.rememberPrivateDetailPlayback
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.player.PlayerLaunchChoice
import com.vortx.android.player.PlayerLaunchPolicy
import com.vortx.android.preshow.rememberMovieWatch
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.DiscoverRegion
import com.vortx.android.catalog.FinancialsClient
import com.vortx.android.catalog.SimilarClient
import com.vortx.android.catalog.WatchProvider
import com.vortx.android.catalog.WatchProvidersClient
import com.vortx.android.library.WatchlistStore
import com.vortx.android.person.PersonSeed
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.ratings.MdbListRatings
import com.vortx.android.ratings.RatingPresentation
import com.vortx.android.ratings.RatingsFormat
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.admits
import com.vortx.android.ui.components.beginEpisodeBrowse
import com.vortx.android.ui.components.rememberEpisodePrefixAction
import com.vortx.android.ui.components.rememberEpisodeVisit
import com.vortx.android.ui.components.FilmOrderRail
import com.vortx.android.ratings.VortXRatingsClient
import com.vortx.android.ui.UiState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.randompick.RandomEpisodePickControls
import com.vortx.android.ui.randompick.rememberPrivateEpisodePick
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.screens.AutoWatchWhenReady
import com.vortx.android.ui.screens.launchDetailShare
import com.vortx.android.ui.screens.resolvedDetailPlayback
import com.vortx.android.ui.components.TITLE_LANGUAGE_CHIPS_TV_LIMIT
import com.vortx.android.ui.components.SeriesSubtitleDetailControl
import com.vortx.android.ui.components.TitleLanguageChipRow
import com.vortx.android.ui.components.TraktCommentActions
import com.vortx.android.ui.components.TraktManualCheckInAction
import com.vortx.android.ui.components.TraktRatingAction
import com.vortx.android.ui.components.rememberTorrentLabels
import com.vortx.android.ui.components.rememberPlayedTracks
import com.vortx.android.ui.components.rememberSourcePicker
import com.vortx.android.ui.components.ServerLookupNotices
import com.vortx.android.ui.components.rememberTitleLanguageChips
import com.vortx.android.ui.components.TorBoxWaitAnnouncer
import com.vortx.android.ui.components.rememberTorBoxWaitRows
import com.vortx.android.debrid.TorBoxUsenetWaitBoard
import com.vortx.android.debrid.TorBoxWaitAction
import com.vortx.android.ui.theme.GlassDropdownMenu
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxMenuChoice
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.viewerCanvas
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.DetailNavigationFence
import com.vortx.android.ui.viewmodel.Playback
import com.vortx.android.ui.viewmodel.resolveRelatedDetailTitle
import kotlinx.coroutines.Job
import com.vortx.android.ui.screens.DownloadedDetailFallback
import com.vortx.android.ui.screens.RecoveryDialog
import com.vortx.android.ui.screens.heroDownload
import com.vortx.android.ui.screens.rememberCompletedTitleDownloads
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal enum class TvDetailFocusTarget {
    WATCH,
    SECONDARY_ACTION,
}

/**
 * One initial request, plus one Watch retry if the loading-state request could not land. A page a VortX link opened
 * ([preferWatch]) wants Watch: the loading-state request only stands in until Watch is ready, and Watch then takes
 * focus unless the viewer has pressed a key in the meantime, so focus never moves away from where they put it.
 */
internal class TvDetailInitialFocus(private val preferWatch: Boolean = false) {
    private var settled = false
    private var secondaryAttempted = false
    private var watchAttempted = false
    private var lastTarget: TvDetailFocusTarget? = null
    private var standingIn = false
    private var viewerActed = false

    fun next(watchEnabled: Boolean): TvDetailFocusTarget? = when {
        settled -> null
        watchEnabled && !watchAttempted -> {
            watchAttempted = true
            TvDetailFocusTarget.WATCH
        }
        !watchEnabled && !secondaryAttempted -> {
            secondaryAttempted = true
            TvDetailFocusTarget.SECONDARY_ACTION
        }
        else -> null
    }.also { lastTarget = it ?: lastTarget }

    fun record(requestSucceeded: Boolean) {
        if (!requestSucceeded) return
        if (preferWatch && lastTarget == TvDetailFocusTarget.SECONDARY_ACTION && !viewerActed) {
            standingIn = true
            return
        }
        settled = true
    }

    /** The viewer pressed a key on this page: whatever holds focus now is theirs. */
    fun viewerActed() {
        viewerActed = true
        if (standingIn) settled = true
    }
}

/// The TV title page, driven by the SAME [DetailViewModel] as the phone [com.vortx.android.ui.screens.DetailScreen]
/// (constructed once in [TvApp] via the shared factory). It renders a 10-foot two-pane layout -- a
/// cinematic backdrop with the title/meta/synopsis + a Watch CTA on the left, a focusable source list on
/// the right -- but every action routes back through the same ViewModel: [DetailViewModel.playBest] for the
/// hero Watch, [DetailViewModel.play] for a chosen source, and the [DetailViewModel.playback] state machine
/// for the resolve. When a source resolves to a [Playable] it is handed up via [onPlay], exactly as the
/// phone screen does (DetailScreen's `LaunchedEffect(playback)` -> `onPlay` + `clearPlayback`).
///
/// Because the source list comes from [DetailViewModel], the active profile's Kids content guard applies on
/// TV with no extra code -- it is enforced inside the ViewModel's source-ranking context, not in the UI.
///
/// Seasons, episodes, watched actions, source filters/pins, cast and related rails below the hero use
/// the shared repositories and ViewModel. Keep this route independent of old prototype gap lists;
/// physical remote/layout parity is a separate acceptance check, not an absent-feature assumption.
@Composable
fun TvDetailScreen(
    viewModel: DetailViewModel,
    title: String,
    onBack: () -> Unit,
    onPlay: (Playable, MetaDetail, PlayerEngineRouter.Override) -> Unit,
    onPlayDownloaded: ((Playable, PlayerEngineRouter.Override) -> Unit)? = null,
    modifier: Modifier = Modifier,
    onOpenTitle: (MetaItem) -> Unit = {},
    autoWatch: Boolean = false,
    onAutoWatchConsumed: () -> Boolean = { true },
    autoWatchAdmission: () -> Boolean = { true },
    autoWatchUserPlay: (() -> Boolean)? = null,
    onAutoWatchCancelled: () -> Boolean = { true },
    onQueueInteraction: () -> Boolean = onAutoWatchCancelled,
    queueCount: Int = 0,
    queueAvailable: Boolean = false,
    onQueueAdd: (MetaDetail, Episode?, Boolean) -> Unit = { _, _, _ -> },
    onShowQueue: (() -> Unit)? = null,
    /** A VortX link opened this page: Watch takes focus once it is ready, unless the viewer has moved. */
    focusWatchWhenReady: Boolean = false,
    partyRoom: com.vortx.android.party.WatchPartyRoom? = null,
    preshowRoute: () -> MetaItem? = { null },
    liveBackups: LiveBackupMenu? = null,
    onOpenCastMatch: ((MetaItem, () -> Boolean) -> Unit)? = null,
) {
    DisposableEffect(viewModel, autoWatch, partyRoom) {
        viewModel.browsingMovie = !autoWatch
        viewModel.moviePartyActive = partyRoom?.session?.let { it::activeRoom }
        onDispose {
            viewModel.browsingMovie = false
            viewModel.moviePartyActive = null
        }
    }
    val metaState by viewModel.meta.collectAsStateWithLifecycle()
    val liveUnavailable = liveBackups != null && viewModel.metaUnavailable.collectAsStateWithLifecycle().value
    val streamsState by viewModel.streams.collectAsStateWithLifecycle()
    val playback by viewModel.playback.collectAsStateWithLifecycle()
    val watchlisted by viewModel.watchlisted.collectAsStateWithLifecycle()
    val detailScope = rememberCoroutineScope()
    val downloadContext = LocalContext.current
    val launchPlayerChoices = remember { PlayerLaunchPolicy.choices(MpvEngineFactory.isBundled) }
    var launchEnginePreference by remember {
        mutableStateOf(PlayerLaunchPolicy.defaultPreference(MpvEngineFactory.isBundled))
    }
    var pendingLaunchEnginePreference by remember { mutableStateOf(launchEnginePreference) }
    var downloadLaunch by remember(viewModel) { mutableStateOf<Job?>(null) }
    DisposableEffect(viewModel) { onDispose { downloadLaunch?.cancel() } }
    val downloadDetail = (metaState as? UiState.Success)?.data
    val downloadTitleIds = if (viewModel.titleActionsAllowed) setOfNotNull(viewModel.routeId, downloadDetail?.id) else emptySet()
    val downloadAvailability = rememberCompletedTitleDownloads(downloadTitleIds, viewModel.routeType, downloadDetail != null)
    val downloads = downloadAvailability.records
    val unlistedDownloads = remember(downloadAvailability, downloadDetail, onPlayDownloaded != null) {
        if (onPlayDownloaded != null && downloadDetail?.type == MediaType.SERIES) {
            downloadAvailability.unlistedEpisodes(downloadDetail.videos)
        } else emptyList()
    }
    val beginDetailInteraction: () -> Boolean = {
        downloadLaunch?.cancel()
        onQueueInteraction()
    }
    val playDownloaded: (DownloadRecord) -> Unit = { record ->
        val onReady = onPlayDownloaded
        val selection = captureDownloadedSelection()
        if (onReady != null && selection != null && beginDetailInteraction()) {
            partyRoom?.markManual(record.videoId)
            viewModel.abandonPlaybackRoute()
            val preference = launchEnginePreference
            val episodeTitle = downloadDetail?.videos?.firstOrNull {
                it.id == record.videoId && it.season == record.season && it.episode == record.episode
            }?.title
            downloadLaunch = detailScope.launch {
                val local = openDownloadedPlayback(downloadContext, record, selection, episodeTitle)
                if (local != null && viewModel.isRouteAdmissionCurrent()) onReady(local, preference)
            }
        }
    }
    val beginPlayback: (() -> Unit) -> Unit = { action ->
        downloadLaunch?.cancel()
        pendingLaunchEnginePreference = launchEnginePreference
        action()
    }
    val beginManualPlayback: (() -> Unit) -> Unit = { action ->
        if (onAutoWatchCancelled()) {
            if (viewModel.titleActionsAllowed) partyRoom?.markManual(viewModel.selectedEpisodeId.value ?: viewModel.routeId)
            beginPlayback(action)
        }
    }
    val beginUnqueuedPlayback: (() -> Unit) -> Unit = { action ->
        if (onQueueInteraction()) beginPlayback(action)
    }
    val beginPlaybackWithEngine: (PlayerEngineRouter.Override, () -> Unit) -> Unit = { engine, action ->
        downloadLaunch?.cancel()
        if (onAutoWatchCancelled()) {
            if (viewModel.titleActionsAllowed) partyRoom?.markManual(viewModel.selectedEpisodeId.value ?: viewModel.routeId)
            pendingLaunchEnginePreference = engine
            action()
        }
    }

    BackHandler { onBack() }

    // TorBox usenet waits: each one shows under its source row while this page is on screen. Leaving the page
    // (Back, the player, another title) stops waiting; TorBox keeps the job.
    val torBoxStatuses by remember(viewModel) { viewModel.torBoxWaitStatuses() }
        .collectAsStateWithLifecycle(emptyMap())
    DisposableEffect(viewModel) {
        viewModel.showTorBoxWaits()
        onDispose { viewModel.leaveTorBoxWaits() }
    }
    val torBoxStarting by viewModel.torBoxWaitStarting.collectAsStateWithLifecycle()
    TorBoxWaitAnnouncer(torBoxStatuses, torBoxStarting)

    // A resolved source -> hand the Playable to the shell (which shows the player) and reset the ViewModel's
    // playback latch, mirroring the phone DetailScreen exactly.
    LaunchedEffect(playback, metaState) {
        val ready = playback as? Playback.Ready
        if (ready != null && !ready.isAdmitted()) {
            if (viewModel.retryExpiredReady(ready)) return@LaunchedEffect
            if (viewModel.playback.value === ready) {
                ready.playable.playbackLease?.close()
                viewModel.clearPlayback()
            }
            return@LaunchedEffect
        }
        val resolved = resolvedDetailPlayback(playback, metaState) ?: return@LaunchedEffect
        if (viewModel.playback.value !== playback) return@LaunchedEffect
        onPlay(resolved.playable, resolved.metadata, pendingLaunchEnginePreference)
        viewModel.clearPlayback()
    }

    // Consume before dispatch; the immutable request admission also stays attached to the resolver.
    val resolving = playback is Playback.Resolving
    if (autoWatch) {
        AutoWatchWhenReady(viewModel, metaState, streamsState, resolving, onAutoWatchConsumed) {
            beginPlayback { viewModel.playBestWhen(autoWatchAdmission, autoWatchUserPlay) }
        }
    }

    Box(modifier = modifier.fillMaxSize().viewerCanvas(tv = true)) {
        if (onPlayDownloaded != null && downloads.isNotEmpty() && downloadDetail == null &&
            !viewModel.choosingDownloadSource && downloadAvailability.allowsMetadataFallback) {
            val localFocus = remember { FocusRequester() }
            DownloadedDetailFallback(
                title = title,
                records = downloads,
                action = { record ->
                    TvPlayButton(
                        label = if (record.type == "movie") "Play Downloaded" else "Play Downloaded · ${record.displayTitle}",
                        enabled = true,
                        onClick = { playDownloaded(record) },
                        focusRequester = localFocus.takeIf { record == downloads.first() },
                    )
                },
                retry = { TvFilterChip(label = "Retry Details", selected = false, onClick = viewModel::retryMeta) },
            )
            LaunchedEffect(localFocus) { runCatching { localFocus.requestFocus() } }
        } else when (val meta = metaState) {
            is UiState.Loading -> if (liveUnavailable) {
                TvError(androidx.compose.ui.res.stringResource(com.vortx.android.R.string.live_channel_unavailable),
                    onRetry = viewModel::retryMeta)
            } else TvDetailLoading(title)
            // Retry must retain this detail route. Sending the remote Back here used to discard the title
            // instead of retrying its failed metadata request.
            is UiState.Error -> TvError(meta.message, onRetry = viewModel::retryMeta)
            is UiState.Success -> TvDetailContent(
                liveBackups = liveBackups,
                partyRoom = partyRoom,
                viewModel = viewModel,
                detail = meta.data,
                preshowRoute = preshowRoute,
                onPrivatePlay = { onPlay(it, meta.data, launchEnginePreference) },
                torBoxStatuses = torBoxStatuses,
                streamsState = streamsState,
                playback = playback,
                playbackPending = autoWatch || playback is Playback.Ready,
                openingDownload = downloadLaunch?.isActive == true,
                watchlisted = watchlisted,
                launchPlayerChoices = launchPlayerChoices,
                launchEnginePreference = launchEnginePreference,
                onSelectLaunchEngine = { launchEnginePreference = it },
                beginPlayback = beginManualPlayback,
                beginUnqueuedPlayback = beginUnqueuedPlayback,
                beginPlaybackWithEngine = beginPlaybackWithEngine,
                onOpenTitle = onOpenTitle,
                onOpenCastMatch = onOpenCastMatch,
                onManualAction = onAutoWatchCancelled,
                onQueueInteraction = beginDetailInteraction,
                downloads = if (onPlayDownloaded != null) downloads else emptyList(),
                unlistedDownloads = unlistedDownloads,
                playDownloaded = playDownloaded,
                queueCount = queueCount,
                queueAvailable = queueAvailable,
                onQueueAdd = onQueueAdd,
                onShowQueue = onShowQueue,
                focusWatchWhenReady = focusWatchWhenReady,
            )
        }
        if (liveBackups != null && (metaState is UiState.Error || liveUnavailable)) {
            LiveBackupButton(liveBackups, tv = true, canSwitch = { viewModel.isRouteAdmissionCurrent() },
                exit = { viewModel.abandonPlaybackRoute() },
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = TvDimens.edge))
        }
    }
}

@Composable
private fun TvDetailContent(
    liveBackups: LiveBackupMenu?,
    partyRoom: com.vortx.android.party.WatchPartyRoom?,
    viewModel: DetailViewModel,
    detail: MetaDetail,
    preshowRoute: () -> MetaItem?,
    onPrivatePlay: (Playable) -> Unit,
    torBoxStatuses: Map<String, TorBoxUsenetWaitBoard.Status>,
    streamsState: UiState<List<com.vortx.android.model.StreamGroup>>,
    playback: Playback,
    playbackPending: Boolean,
    openingDownload: Boolean,
    watchlisted: Boolean,
    launchPlayerChoices: List<PlayerLaunchChoice>,
    launchEnginePreference: PlayerEngineRouter.Override,
    onSelectLaunchEngine: (PlayerEngineRouter.Override) -> Unit,
    beginPlayback: (() -> Unit) -> Unit,
    beginUnqueuedPlayback: (() -> Unit) -> Unit,
    beginPlaybackWithEngine: (PlayerEngineRouter.Override, () -> Unit) -> Unit,
    onOpenTitle: (MetaItem) -> Unit,
    onOpenCastMatch: ((MetaItem, () -> Boolean) -> Unit)?,
    onManualAction: () -> Boolean,
    onQueueInteraction: () -> Boolean,
    downloads: List<DownloadRecord>,
    unlistedDownloads: List<DownloadRecord>,
    playDownloaded: (DownloadRecord) -> Unit,
    queueCount: Int,
    queueAvailable: Boolean,
    onQueueAdd: (MetaDetail, Episode?, Boolean) -> Unit,
    onShowQueue: (() -> Unit)?,
    focusWatchWhenReady: Boolean,
) {
    val context = LocalContext.current
    val colors = VortXTheme.colors
    // The release memory the source list was ranked with; the source rows read their release label from it.
    val releaseMemory by viewModel.releaseMemory.collectAsStateWithLifecycle()
    // Each TorBox wait shows under its source row (the page above shows, stops and announces them).
    val torBoxWaits = rememberTorBoxWaitRows(torBoxStatuses) { key, action ->
        if (action == TorBoxWaitAction.STOP_WAITING) viewModel.stopTorBoxWait(key) else viewModel.dismissTorBoxWait(key)
    }
    val playFocus = remember { FocusRequester() }
    val advisoryViewer = com.vortx.android.advisories.rememberAdvisoryViewer()
    val page = rememberDetailPage(viewModel, detail, advisoryViewer, tv = true)
    val options = page.options
    val watch = rememberMovieWatch(viewModel, detail.takeIf { viewModel.titleActionsAllowed }, preshowRoute, advisoryViewer, partyRoom,
        launchEnginePreference, beginPlayback, playFocus, tv = true)
    val secondaryFocus = remember { FocusRequester() }
    val sourcesFocus = remember { FocusRequester() }
    val seriesAction = if (viewModel.titleActionsAllowed && detail.type == MediaType.SERIES && !detail.hasEpisodeChoices && detail.videos.isNotEmpty()) {
        TvSeriesWatchAction(viewModel, detail, onManualAction)
    } else null
    val initialFocus = remember(detail.id) { TvDetailInitialFocus(preferWatch = focusWatchWhenReady) }
    val manualMovieRowsOnly by viewModel.manualMovieRowsOnly.collectAsStateWithLifecycle()
    val hasSources = !manualMovieRowsOnly && !detail.hasEpisodeChoices && (streamsState as? UiState.Success)?.data?.any { it.streams.isNotEmpty() } == true
    val serverProgress by viewModel.serverProgress.collectAsStateWithLifecycle()
    val watchEnabled = hasSources && playback !is Playback.Resolving && serverProgress?.pending != true
    val trailerCard = viewModel.detailTrailerCard(detail)
    val hasTrailer = detail.hasManualTrailer || trailerCard != null
    com.vortx.android.ui.components.DetailTrailerOffer(viewModel, playback, tv = true,
        trigger = secondaryFocus.takeIf { hasTrailer })
    val trailerModifier = if (hasTrailer) Modifier.focusRequester(secondaryFocus) else Modifier
    val saveModifier = if (hasTrailer) Modifier else Modifier.focusRequester(secondaryFocus)
    val scope = rememberCoroutineScope()

    // Selected season/episode come from the SAME [DetailViewModel] the phone drives, so choosing a season or
    // episode below retargets the hero Watch/Resume + the source list, exactly as the phone screen does.
    val selectedSeason by viewModel.selectedSeason.collectAsStateWithLifecycle()
    val selectedEpisodeId by viewModel.selectedEpisodeId.collectAsStateWithLifecycle()
    val privatePlay = rememberPrivateDetailPlayback(
        viewModel, detail, selectedEpisodeId, downloads, partyRoom, onQueueInteraction, onPrivatePlay,
    )
    var sourceSort by remember(viewModel, selectedEpisodeId) { mutableStateOf("addon") }
    val pickerState = rememberSourcePicker(viewModel, detail, selectedEpisodeId, streamsState)
    val randomEpisodePick by viewModel.randomEpisodePickState.collectAsStateWithLifecycle()
    val episodeBrowseAnchor by viewModel.episodeBrowseAnchor.collectAsStateWithLifecycle()
    val episodeViewer = ProfileStore.sharedOrNull()?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val privateEpisode = rememberPrivateEpisodePick(
        viewModel, episodeViewer, detail, selectedEpisodeId, onQueueInteraction, privatePlay,
    )
    val episodeFilters = com.vortx.android.ui.episodes.rememberEpisodeChoiceSnapshot(viewModel, detail, partyRoom)
    var focusRestoreEpisodeId by remember(viewModel, episodeViewer, detail.id) { mutableStateOf<String?>(null) }
    var focusRestoreRevision by remember(viewModel, episodeViewer, detail.id) { mutableStateOf(0) }
    LaunchedEffect(episodeBrowseAnchor) {
        val anchor = episodeBrowseAnchor ?: return@LaunchedEffect
        if (viewModel.episodeBrowseAnchor.value?.revision != anchor.revision) return@LaunchedEffect
        if (anchor.showSources) {
            if (selectedEpisodeId == anchor.videoId) {
                initialFocus.viewerActed()
                initialFocus.record(runCatching { sourcesFocus.requestFocus() }.getOrDefault(false))
            }
            viewModel.consumeEpisodeBrowseAnchor(anchor.revision)
            return@LaunchedEffect
        }
        focusRestoreEpisodeId = anchor.videoId
        focusRestoreRevision++
        viewModel.consumeEpisodeBrowseAnchor(anchor.revision)
    }
    LaunchedEffect(playback) {
        if (focusRestoreEpisodeId != null && playback is Playback.Failed) focusRestoreRevision++
        if (focusRestoreEpisodeId != null && playback is Playback.Idle) focusRestoreRevision++
    }

    // Relation cards can fire several TMDB->IMDb requests before the first edge response returns.  Cancel
    // the superseded request and fence its result so a late prequel/sequel response cannot open the wrong
    // nested title.  Unsupported live/custom types are returned unchanged by the shared resolver.
    val relatedLookupFence = remember(viewModel, detail.id, detail.type) { DetailNavigationFence() }
    var relatedLookupJob by remember(viewModel, detail.id, detail.type) { mutableStateOf<Job?>(null) }
    // Cancellation is cooperative, while the edge client may be inside a blocking socket call. The
    // invalidation fence closes that race when this title leaves the composition or changes identity.
    DisposableEffect(relatedLookupFence) {
        onDispose { relatedLookupFence.invalidate() }
    }
    val openRelated: (MetaItem) -> Unit = { item ->
        if (onQueueInteraction()) {
            val generation = relatedLookupFence.begin()
            relatedLookupJob?.cancel()
            relatedLookupJob = scope.launch {
                val resolved = resolveRelatedDetailTitle(item)
                if (relatedLookupFence.accepts(generation)) onOpenTitle(resolved)
            }
        }
    }

    // Source-list depth state, from the SAME [DetailViewModel] the phone drives: the remembered sort, the
    // effective pin, and the transient offline-download notice. The couch source list re-ranks / re-badges off
    // these exactly as the phone SourcesSection does; there is no second copy of any of it.
    val pinUi by viewModel.pinUi.collectAsStateWithLifecycle()
    val sourceAudioLanguageHint by viewModel.sourceAudioLanguageHint.collectAsStateWithLifecycle()
    val cacheDisplayRevision by com.vortx.android.debrid.DebridKeys.credentialRevision.collectAsStateWithLifecycle()
    val playedTracks = if (viewModel.titleActionsAllowed) rememberPlayedTracks(viewModel, streamsState) else null
    val torrentLabel = rememberTorrentLabels(viewModel, cacheDisplayRevision, playedTracks)
    val downloadNotice by viewModel.downloadNotice.collectAsStateWithLifecycle()
    com.vortx.android.ui.components.PeerDownloadConfirmation(viewModel)
    com.vortx.android.ui.components.MovieFileDialog(viewModel.movieFiles)
    com.vortx.android.ui.components.ServerDownloadConfirmation(viewModel)
    val recovery by viewModel.recovery.collectAsStateWithLifecycle()
    recovery?.let { prompt ->
        key(prompt) {
            RecoveryDialog(prompt, { if (viewModel.recovery.value === prompt) viewModel.dismissRecovery() }) { original, parity, digest ->
                viewModel.confirmRecovery(prompt, original, parity, digest)
            }
        }
    }
    DisposableEffect(viewModel) { onDispose { viewModel.dismissRecovery() } }

    // View-local Person overlay + TMDB cast enrichment, mirroring the phone [DetailScreen] (held in the view,
    // not the shared ViewModel -- the credits fetch is view-local on iOS/tvOS too). Credits come from VortX's
    // keyless, signed catalog edge, keyed off the meta's imdb id and reset per title.
    var personTarget by remember(viewModel, detail.id, episodeViewer) { mutableStateOf<PersonSeed?>(null) }
    val catalogId = detail.id.takeIf { viewModel.titleActionsAllowed }
    val castMount = remember(viewModel) { com.vortx.android.player.PlaybackOwnerEpoch.capture() }
    var credits by remember(viewModel, detail.id, detail.type) { mutableStateOf<com.vortx.android.person.CastCredits?>(null) }
    var fallbackOverview by remember(viewModel, detail.id, detail.type) { mutableStateOf<String?>(null) }
    val synopsis = options.synopsis(detail.description?.takeIf(String::isNotBlank) ?: fallbackOverview)
    val castMembers = credits?.members.orEmpty()
    val castMatches = if (viewModel.titleActionsAllowed && options.showCredits())
        com.vortx.android.ui.components.rememberCastMatches(viewModel, detail, credits, castMount) else null
    LaunchedEffect(viewModel, catalogId, detail.type) {
        if (catalogId != null && catalogId.startsWith("tt")) {
            credits = TMDBPersonClient.credits(catalogId, detail.type) { fallbackOverview = it }
        }
    }

    // View-local detail-breadth enrichment off the SAME keyless, edge-signed phone clients the phone
    // [com.vortx.android.ui.screens.DetailScreen] fetches (held in the view, not the shared ViewModel, exactly
    // as the cast credits are): the VortX cross-provider ratings token strip ([VortXRatingsClient]), the
    // Where-to-Watch providers ([WatchProvidersClient]), and the More-Like-This rail ([SimilarClient]).
    // Fail-soft -- a non-`tt` id / live type / down edge leaves each null/empty and its rail is simply omitted.
    var vortxRatings by remember(viewModel, catalogId, detail.type) { mutableStateOf<MdbListRatings?>(null) }
    val heroRatings = RatingPresentation.merged(vortxRatings, fallbackIMDb = detail.imdbRating)
    var similarItems by remember(viewModel, detail.id, detail.type) { mutableStateOf<List<MetaItem>>(emptyList()) }
    val recommendations = if (viewModel.titleActionsAllowed)
        com.vortx.android.ui.components.rememberDetailRecommendations(viewModel) else null
    val visibleSimilar = remember(recommendations, similarItems) {
        recommendations?.snapshot?.related(similarItems).orEmpty()
    }
    com.vortx.android.ui.components.RecommendationUndo(recommendations)
    var watchProviders by remember(viewModel, catalogId) { mutableStateOf<List<WatchProvider>>(emptyList()) }
    LaunchedEffect(viewModel, catalogId, detail.type) {
        vortxRatings = null
        similarItems = emptyList()
        watchProviders = emptyList()
        if (catalogId != null && catalogId.startsWith("tt")) {
            vortxRatings = VortXRatingsClient.ratings(catalogId, detail.type.id)
            similarItems = SimilarClient.similar(catalogId, detail.type)
            watchProviders =
                WatchProvidersClient.availability(catalogId, detail.type, DiscoverRegion.effective(context))
                    ?.providers.orEmpty()
        }
    }

    // DET financials + franchise/collection rails (MOVIES ONLY), off the SAME keyless phone clients the phone
    // [com.vortx.android.ui.screens.DetailScreen] uses. Financials is gated on the cross-device "Show budget &
    // box office" setting (`vortx.detail.showFinancials`); the collection rail always resolves. Fail-soft: a
    // non-`tt` id / series / down edge leaves each null and its line/rail is simply omitted. Mirrors Apple
    // `DetailView.swift`'s `loadFinancials` + `loadCollection`.
    val discoverPrefs = remember(context) { HomeDiscoverPreferences(context) }
    val showFinancials = discoverPrefs.showFinancials
    var financials by remember(viewModel, catalogId) { mutableStateOf<FinancialsClient.Financials?>(null) }
    var movieCollection by remember(viewModel, detail.id) { mutableStateOf<CollectionClient.MovieCollection?>(null) }
    com.vortx.android.player.BindPostPlayCatalog(viewModel, detail, recommendations, movieCollection, visibleSimilar)
    LaunchedEffect(viewModel, catalogId, detail.type, showFinancials) {
        financials = null
        movieCollection = null
        if (catalogId != null && catalogId.startsWith("tt") && detail.type == MediaType.MOVIE) {
            if (showFinancials) financials = FinancialsClient.financials(catalogId, isSeries = false)
            movieCollection = CollectionClient.collection(catalogId, isSeries = false)
        }
    }
    // Title language chips ("Also available in"), Apple TV's row: worked out before the person overlay can take
    // the page so opening a cast member does not throw the row away.
    val titleLanguageChips = if (viewModel.titleActionsAllowed) rememberTitleLanguageChips(
        playedTracks = playedTracks,
        titleId = detail.id,
        isSeries = detail.type == MediaType.SERIES,
        groups = (streamsState as? UiState.Success)?.data,
        limit = TITLE_LANGUAGE_CHIPS_TV_LIMIT,
    ) else emptyList()

    val scrollState = rememberScrollState()
    val money = detailMoney(detail, financials, showFinancials)
    val spoilerSafe = discoverPrefs.spoilerSafe
    val profileId = ProfileStore.sharedOrNull()?.activeProfile?.collectAsStateWithLifecycle()?.value?.id
    var revealed by key(episodeViewer) {
        remember(viewModel, profileId, detail.id, spoilerSafe) { mutableStateOf(emptySet<String>()) }
    }
    val firstSeason = remember(detail.videos) { detail.videos.minOfOrNull { it.season } ?: 0 }
    val visit = rememberEpisodeVisit(viewModel, detail.id, selectedSeason ?: firstSeason)
    fun visitCurrent() = visit.admits(viewModel, detail.id, viewModel.selectedSeason.value ?: firstSeason) &&
        (viewModel.meta.value as? UiState.Success)?.data === detail && viewModel.isRouteAdmissionCurrent()
    val episodeChoices = episodeFilters?.choices
    val appearanceNavigation = remember(visit, detail.videos, detail.watchedVideoIds, spoilerSafe, revealed) {
        EpisodeNavigation(detail.videos, selectedSeason ?: firstSeason, spoilerSafe, detail.watchedVideoIds, revealed)
    }
    fun jumpToEpisode(target: Episode) {
        if (visitCurrent() && viewModel.beginEpisodeBrowse(onQueueInteraction)) {
            episodeChoices?.revealFor(target)
            if (target.season != selectedSeason) viewModel.selectSeason(target.season)
            focusRestoreEpisodeId = target.id
            focusRestoreRevision++
        }
    }
    fun showPerson(person: PersonSeed) {
        if (page.current() && options.showCredits() && onQueueInteraction()) personTarget = person
    }

    // A tapped cast tile takes over the whole detail body with the Person page, mirroring the phone overlay.
    val openPerson = personTarget
    if (openPerson != null) {
        TvPersonOverlay(
            seed = openPerson,
            onOpenTitle = { if (onQueueInteraction()) { onOpenTitle(it); personTarget = null } },
            onBack = { personTarget = null },
        )
        return
    }

    DisposableEffect(viewModel) {
        onDispose { viewModel.clearRandomEpisodePick() }
    }

    BoxWithConstraints(modifier = Modifier.fillMaxSize().onPreviewKeyEvent { if (it.type == KeyEventType.KeyDown) initialFocus.viewerActed(); false }) {
        val bandHeight = maxHeight
        Column(modifier = Modifier.fillMaxSize().verticalScroll(scrollState)) {
            // The cinematic hero band fills the first screen; episodes + cast scroll up from beneath it.
            Box(modifier = Modifier.fillMaxWidth().height(bandHeight)) {
        TvBackdrop(
            url = options.artwork(detail) ?: detail.background,
            fallbackUrls = listOf(detail.background, detail.poster),
            seed = detail.id,
            modifier = Modifier.fillMaxSize(),
        )
        if (!playbackPending && !openingDownload && playback is Playback.Idle) {
            DetailTrailerLayer(trailerCard, phone = false) {
                page.current() && viewModel.playback.value is Playback.Idle && partyRoom?.session?.activeRoom() != true &&
                    !scrollState.isScrollInProgress && scrollState.value == 0
            }
        }
        // Left-to-right + bottom scrims so the left-pane text and the right-pane list both stay legible over
        // the artwork.
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(leadingScrim(colors.canvas, 0.85f, colors.canvas.copy(alpha = 0.35f))),
        )
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Brush.verticalGradient(0.4f to Color.Transparent, 1f to colors.canvas)),
        )

        Row(
            modifier = Modifier.fillMaxSize().padding(TvDimens.edge),
            verticalAlignment = Alignment.Bottom,
        ) {
            // Hero content + Watch CTA.
            Column(modifier = Modifier.weight(0.52f)) {
                Text(text = detail.type.label.uppercase(), style = VortXTheme.type.eyebrow)
                Text(
                    text = detail.name.displayLabel(),
                    style = VortXTheme.type.hero,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = VortXTheme.spacing.xs).semantics { heading() },
                )
                if (viewModel.titleActionsAllowed) com.vortx.android.ui.components.MoviePlayDetail(detail, viewModel,
                    Modifier.padding(top = VortXTheme.spacing.sm))
                val metaLine = listOfNotNull(
                    detail.releaseInfo,
                    heroRatings?.imdb?.let { "★ ${RatingsFormat.imdb(it)}" },
                    detail.runtime,
                    detail.genres.firstOrNull(),
                ).joinToString("   ·   ")
                if (metaLine.isNotBlank()) {
                    Text(
                        text = metaLine.displayLabel(),
                        style = VortXTheme.type.label.copy(color = colors.textSecondary),
                        modifier = Modifier.padding(top = VortXTheme.spacing.sm),
                    )
                }
                synopsis?.let {
                    Text(
                        text = it.displayLabel(multiline = true),
                        style = VortXTheme.type.body.copy(color = colors.textSecondary),
                        maxLines = 4,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(top = VortXTheme.spacing.md).fillMaxWidth(0.95f),
                    )
                }

                Spacer(Modifier.height(TvDimens.rowGap))

                val resolving = playback is Playback.Resolving
                val manualWait by viewModel.usenetWatchWait.collectAsStateWithLifecycle()
                val usenetWait = manualWait?.takeIf { resolving }
                val isResume = ((detail.libraryItem?.timeOffsetMs) ?: 0L) > 0L
                Row(verticalAlignment = Alignment.CenterVertically) {
                    TvPlayButton(
                        label = when {
                            usenetWait != null -> "Usenet…"
                            resolving -> "Starting…"
                            isResume -> "Resume"
                            else -> "Watch"
                        },
                        enabled = hasSources && !resolving,
                        onClick = watch,
                        focusRequester = playFocus,
                    )
                    heroDownload(
                        downloads, detail.type,
                        if (selectedEpisodeId == null) viewModel.primaryEpisode()?.first
                        else detail.videos.firstOrNull { it.id == selectedEpisodeId },
                    )?.let { record ->
                        Spacer(Modifier.width(VortXTheme.spacing.sm))
                        TvPlayButton(label = "Play Downloaded", enabled = true, onClick = { playDownloaded(record) })
                    }
                    Spacer(Modifier.width(VortXTheme.spacing.sm))
                    // Either manual trailer is the first focus fallback while Watch waits for sources.
                    if (hasTrailer) {
                        TvFilterChip(
                            label = "Trailer",
                            selected = false,
                            onClick = { beginUnqueuedPlayback { viewModel.playTrailer() } },
                            modifier = trailerModifier,
                            leadingIcon = VortXIcons.clapperboard,
                        )
                        Spacer(Modifier.width(VortXTheme.spacing.sm))
                    }
                    // Sources is an explicit peer of Watch, not a distant right-pane discovery task.
                    // It parks the remote on the source pane's stable Re-find control, from which the
                    // ranked Watch Now row and filters are one deterministic D-pad step away.
                    TvFilterChip(
                        label = "Sources",
                        idleAlpha = VortXGlass.sourceFillAlpha,
                        selected = false,
                        onClick = { runCatching { sourcesFocus.requestFocus() } },
                    )
                    if (resolving) {
                        Spacer(Modifier.width(VortXTheme.spacing.md))
                        CircularProgressIndicator(
                            color = colors.accent,
                            modifier = Modifier.height(28.dp).width(28.dp),
                        )
                    }
                }

                if (usenetWait != null) {
                    Spacer(Modifier.height(VortXTheme.spacing.sm))
                    val stopFocus = remember { FocusRequester() }
                    LaunchedEffect(usenetWait) {
                        withFrameNanos { }
                        if (viewModel.usenetWatchWait.value === usenetWait && viewModel.isRouteAdmissionCurrent()) {
                            runCatching { stopFocus.requestFocus() }
                        }
                    }
                    TvFilterChip(
                        label = "Stop waiting",
                        stateDescription = "Preparing Usenet",
                        modifier = Modifier.focusRequester(stopFocus),
                        idleAlpha = VortXGlass.sourceFillAlpha,
                        selected = false,
                        onClick = {
                            if (viewModel.stopWaitingForUsenet(usenetWait) && focusRestoreEpisodeId == null) {
                                scope.launch {
                                    withFrameNanos { }
                                    if (viewModel.playback.value is Playback.Idle && viewModel.isRouteAdmissionCurrent()) {
                                        runCatching { playFocus.requestFocus() }
                                    }
                                }
                            }
                        },
                    )
                }

                if (!viewModel.titleActionsAllowed) Text(
                    androidx.compose.ui.res.stringResource(com.vortx.android.R.string.live_vod_playback_note),
                    style = VortXTheme.type.label,
                )
                if (viewModel.titleActionsAllowed) com.vortx.android.party.WatchPartyDetailActions(
                    partyRoom, viewModel, detail, selectedEpisodeId, beginUnqueuedPlayback,
                    choose = { if (onManualAction()) runCatching { sourcesFocus.requestFocus() } },
                    showEntry = false,
                )
                viewModel.bestSource()?.let(torrentLabel)?.let { route ->
                    Text(route, style = VortXTheme.type.label)
                }
                val trackerSelection = selectedEpisodeId
                val trackerCurrent = { !playbackPending && !openingDownload &&
                    viewModel.canReadTraktComments(detail, trackerSelection) }
                // Keep the primary Watch CTA in its own fixed row. Secondary actions can outgrow the
                // standard 52% TV pane, so they live in a focus-aware LazyRow that D-pad scrolls instead
                // of clipping the trailing Save/Watchlist actions off-screen.
                Spacer(Modifier.height(VortXTheme.spacing.sm))
                LazyRow(
                    modifier = Modifier.fillMaxWidth(),
                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                ) {
                    if (detail.type == MediaType.MOVIE || detail.type == MediaType.SERIES) item(key = "private-play") {
                        PrivatePlaybackAction(tv = true, enabled = !resolving && !playbackPending, onClick = privatePlay)
                    }
                    item(key = "content-advisories") {
                        com.vortx.android.advisories.AdvisoryControl(
                            viewModel, detail, selectedEpisodeId, tv = true, manual = onQueueInteraction, viewer = advisoryViewer,
                        )
                    }
                    if (viewModel.titleActionsAllowed && partyRoom != null) item(key = "watch-party") { TvWatchPartyAction(partyRoom) }
                    if (viewModel.titleActionsAllowed) item {
                        TraktManualCheckInAction(
                            detail = detail,
                            primaryEpisode = if (trackerSelection == null) viewModel.primaryEpisode()?.first
                                else detail.videos.singleOrNull { it.id == trackerSelection },
                            resolving = playback is Playback.Resolving, tv = true, routeCurrent = trackerCurrent,
                        )
                    }
                    if (viewModel.titleActionsAllowed) item {
                        Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                            TraktRatingAction(detail = detail, resolving = playback is Playback.Resolving, tv = true,
                                selected = trackerSelection, routeCurrent = trackerCurrent)
                        }
                    }
                    if (!playbackPending && !openingDownload && !resolving) item(key = "trip-review") {
                        com.vortx.android.ui.library.TripDetailButton(
                            viewModel, detail, movieCollection, episodeFilters, partyRoom, tv = true,
                            manual = onQueueInteraction, openRelated = openRelated,
                            showSources = {
                                initialFocus.viewerActed()
                                scope.launch {
                                    scrollState.scrollTo(0)
                                    initialFocus.record(runCatching { sourcesFocus.requestFocus() }.getOrDefault(false))
                                }
                            },
                        )
                    }
                    if (!playbackPending && !openingDownload && !resolving) item(key = "trakt-comments") {
                        Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                            TraktCommentActions(viewModel, detail, selectedEpisodeId, tv = true)
                        }
                    }
                    if (viewModel.titleActionsAllowed) item {
                        com.vortx.android.ui.components.TrackerLibraryAction(
                            detail, detail.libraryItem?.savedToLibrary == true, tv = true,
                            onToggle = viewModel::toggleLibrary, current = trackerCurrent, modifier = saveModifier,
                        )
                    }
                    if (seriesAction != null) item {
                        TvFilterChip(label = androidx.compose.ui.res.stringResource(com.vortx.android.R.string.tv_series_watch),
                            selected = false, onClick = seriesAction)
                    }
                    item {
                        TvDetailPlayerChoiceChip(
                            choices = launchPlayerChoices,
                            selected = launchEnginePreference,
                            onSelect = onSelectLaunchEngine,
                        )
                    }
                    if (viewModel.titleActionsAllowed && onShowQueue != null) {
                        if (!detail.hasEpisodeChoices && (detail.type == MediaType.MOVIE || detail.type == MediaType.SERIES)) {
                            item {
                                TvFilterChip(
                                    label = "Add to queue",
                                    selected = false,
                                    enabled = queueAvailable && playback !is Playback.Resolving,
                                    onClick = {
                                        if (onQueueInteraction()) onQueueAdd(detail,
                                            detail.videos.firstOrNull { it.id == selectedEpisodeId } ?: viewModel.primaryEpisode()?.first,
                                            false)
                                    },
                                )
                            }
                            item {
                                TvFilterChip(
                                    label = "Play next",
                                    selected = false,
                                    enabled = queueAvailable && playback !is Playback.Resolving,
                                    onClick = {
                                        if (onQueueInteraction()) onQueueAdd(detail,
                                            detail.videos.firstOrNull { it.id == selectedEpisodeId } ?: viewModel.primaryEpisode()?.first,
                                            true)
                                    },
                                )
                            }
                        }
                        item {
                            TvFilterChip(
                                label = "Queue ($queueCount)",
                                selected = false,
                                onClick = { if (onQueueInteraction()) onShowQueue() },
                            )
                        }
                    }
                    if (viewModel.titleActionsAllowed && WatchlistStore.isSafeId(detail.id)) {
                        item {
                            TvFilterChip(
                                label = if (watchlisted) "In Watchlist" else "Watchlist",
                                selected = watchlisted,
                                onClick = viewModel::toggleWatchlist,
                            )
                        }
                    }
                    // DET-10: share the title's IMDb page (or its name when there is no imdb id) via the
                    // platform share sheet; fail-soft when no activity can handle the intent.
                    if (viewModel.titleActionsAllowed) item {
                        TvFilterChip(
                            label = "Share",
                            selected = false,
                            onClick = { launchDetailShare(context, detail.id, detail.name) },
                        )
                    }
                }
                (playback as? Playback.Failed)?.let {
                    Text(
                        text = it.message,
                        style = VortXTheme.type.label.copy(color = colors.danger),
                        modifier = Modifier.padding(top = VortXTheme.spacing.sm),
                    )
                }
            }

            Spacer(Modifier.width(TvDimens.edge))

            // Focusable source-list DEPTH: add-on grouping, sort, per-add-on filter, a quality-tier picker,
            // pin-to-top, and Watch-Now prominence, all off the SAME [DetailViewModel] the phone drives.
            Column(modifier = Modifier.weight(0.48f).fillMaxHeight()) {
                // Header + the "Re-find" escape hatch (D-pad focusable): re-query the add-ons fresh so an
                // expired/dead source, or an exhausted ladder, is replaced. All logic lives in
                // [DetailViewModel.refreshSources]; this only calls it. Disabled visual is unnecessary here
                // because a re-find while resolving simply re-begins the fence the resolve rides.
                Row(
                    modifier = Modifier.fillMaxWidth().padding(bottom = VortXTheme.spacing.sm),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        text = "Sources",
                        style = VortXTheme.type.sectionTitle,
                    )
                    TvFilterChip(
                        label = "Re-find",
                        selected = false,
                        onClick = { if (onManualAction()) viewModel.refreshSources() },
                        modifier = Modifier.focusRequester(sourcesFocus),
                    )
                }
                if (liveBackups != null && !playbackPending && playback !is Playback.Resolving) {
                    LiveBackupButton(liveBackups, tv = true, canSwitch = { viewModel.isRouteAdmissionCurrent() &&
                        viewModel.playback.value !is Playback.Resolving && viewModel.playback.value !is Playback.Ready },
                        exit = { viewModel.abandonPlaybackRoute() })
                }
                ServerLookupNotices(viewModel, tv = true, onManualAction = onManualAction)
                TvSourceList(
                    streamsState = pickerState,
                    onFilterServerCopies = onManualAction,
                    torrentLabel = torrentLabel,
                    libraryModel = viewModel,
                    onLibraryCheck = onManualAction,
                    playedTracks = playedTracks,
                    onShortlistPlay = { pick -> beginPlayback { viewModel.playShortlisted(pick) } },
                    releases = releaseMemory,
                    quickFilterScope = viewModel to selectedEpisodeId,
                    animeAccess = viewModel.animeReleaseAccess(streamsState, selectedEpisodeId),
                    currentCacheRevision = maxOf(cacheDisplayRevision, com.vortx.android.debrid.DebridKeys.credentialRevision.value),
                    best = viewModel.bestSource(),
                    resolving = playback is Playback.Resolving,
                    playbackPending = playbackPending,
                    failure = (playback as? Playback.Failed)?.message,
                    downloadNotice = downloadNotice,
                    sort = sourceSort,
                    onSortChange = { sourceSort = it },
                    audioLanguageHint = sourceAudioLanguageHint,
                    onAudioLanguageHintChange = { language -> if (onManualAction()) viewModel.setSourceAudioLanguageHint(language) },
                    pin = pinUi,
                    entryNoun = viewModel.pinEntryNoun,
                    onPlay = { source -> beginPlayback { viewModel.play(source) } },
                    onPlayWithEngine = { source, engine ->
                        beginPlaybackWithEngine(engine) { viewModel.play(source) }
                    },
                    onDownload = viewModel::download.takeIf { viewModel.titleActionsAllowed },
                    onPin = viewModel::pinSource,
                    onUnpin = viewModel::unpinSource,
                    torBoxWaits = torBoxWaits,
                )
            }
        }
            }

            // VortX cross-provider critic scores (Rotten Tomatoes / Metacritic / TMDB) as a token strip just
            // beneath the hero band -- additive to the IMDb score already in the hero meta line, shown only
            // when the ratings service returned at least one.
            RatingPresentation.belowHero(heroRatings)?.let { r ->
                TvRatingsStrip(
                    ratings = r,
                    modifier = Modifier.padding(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.sm),
                )
            }

            money?.let { text ->
                TvFinancialsLine(
                    text = text,
                    modifier = Modifier.padding(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.xs),
                )
            }

            for (section in options.sections) key(section) {
                when (section) {
                    DetailSection.STORY -> {
                        Column(Modifier.padding(horizontal = TvDimens.edge)) {
                            DetailReadingControl(page, detail, true, synopsis, heroRatings, money, castMembers,
                                appearanceNavigation, visibleEpisodes = {
                                    if (episodeFilters?.shuffleReady == true && episodeFilters.current())
                                        episodeChoices?.visible(detail.videos) ?: detail.videos else emptyList()
                                }, manual = onQueueInteraction, onPerson = ::showPerson, onJump = ::jumpToEpisode)
                        }
                        // Title language chips ("Also available in"), with the other title facts beneath the hero band. Display
                        // only: the row adds no D-pad stop, and TalkBack reads it as one line.
                        TitleLanguageChipRow(
                            chips = titleLanguageChips,
                            tv = true,
                            modifier = Modifier.padding(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.sm),
                        )
                    }
                    DetailSection.EPISODES -> {
                        // A series gains a focusable season picker + episode rail beneath the hero. Choosing an episode
                        // selects it (loading its sources up top) and scrolls back to the hero where Watch/Resume now
                        // targets it; the per-episode + per-season watched toggles route through the ViewModel's
                        // profile-aware history writes.
                        if (detail.type == MediaType.SERIES && !detail.hasEpisodeChoices &&
                            !viewModel.choosingDownloadSource && detail.videos.isNotEmpty() && episodeFilters != null) {
                            val rendered = randomEpisodePick
                            RandomEpisodePickControls(
                                state = rendered, season = selectedSeason ?: detail.videos.minOf { it.season },
                                visible = { !discoverPrefs.spoilerSafe || it.id in detail.watchedVideoIds },
                                current = { episodeFilters.current() && viewModel.randomEpisodePickState.value === rendered && viewModel.isRouteAdmissionCurrent() &&
                                    (viewModel.meta.value as? UiState.Success)?.data === detail &&
                                    ProfileStore.sharedOrNull()?.preparedPlaybackAccess === episodeViewer },
                                onConfigure = { if (onQueueInteraction()) viewModel.configureRandomEpisode(it) },
                                onPick = { if (onQueueInteraction()) viewModel.pickRandomEpisode(detail, episodeFilters) },
                                onOpen = {
                                    if (onQueueInteraction()) {
                                        viewModel.openRandomEpisode { episode ->
                                            focusRestoreEpisodeId = episode.id
                                            focusRestoreRevision++
                                            scope.launch { scrollState.animateScrollTo(0) }
                                        }
                                    }
                                },
                                onPlay = { beginUnqueuedPlayback { viewModel.playRandomEpisode() } },
                                onPrivatePlay = privateEpisode.takeUnless { playbackPending || openingDownload },
                                pickEnabled = episodeFilters.shuffleReady,
                                playEnabled = playback !is Playback.Resolving,
                                tv = true,
                                modifier = Modifier.padding(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.sm),
                            )
                        }
                        if (unlistedDownloads.isNotEmpty()) {
                            LazyRow(
                                contentPadding = PaddingValues(horizontal = TvDimens.edge),
                                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                            ) {
                                items(unlistedDownloads, key = { it.id }) { record ->
                                    TvPlayButton(
                                        label = "Play Downloaded · ${record.displayTitle}",
                                        enabled = true,
                                        onClick = { playDownloaded(record) },
                                    )
                                }
                            }
                        }
                        val supplemental = detail.supplementalEpisodes
                        if (supplemental.isNotEmpty()) {
                            LazyRow(
                                contentPadding = PaddingValues(horizontal = TvDimens.edge),
                                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                            ) {
                                items(supplemental, key = { it.id }) { episode ->
                                    TvFilterChip(
                                        label = "S${episode.season} · E${episode.episode} · Find sources",
                                        selected = selectedEpisodeId == episode.id,
                                        onClick = {
                                            if (onQueueInteraction() && viewModel.selectSupplementalEpisode(detail, episode))
                                                runCatching { sourcesFocus.requestFocus() }
                                        },
                                    )
                                }
                            }
                        }
                        if (detail.type == MediaType.SERIES && detail.videos.isNotEmpty()) {
                            if (viewModel.titleActionsAllowed) SeriesSubtitleDetailControl(
                                viewModel, detail, tv = true, manual = onQueueInteraction,
                                modifier = Modifier.padding(horizontal = TvDimens.edge),
                            )
                            val markThrough = if (viewModel.titleActionsAllowed && !playbackPending && !openingDownload) {
                                rememberEpisodePrefixAction(viewModel, detail, visit, episodeViewer, tv = true, ::visitCurrent)
                            } else null
                            val numbering = com.vortx.android.ui.episodes.rememberEpisodeOrderAccess(
                                viewModel, detail, advisoryViewer, partyRoom,
                                viewModel.titleActionsAllowed && !playbackPending && !openingDownload,
                            )
                            TvSeasonEpisodeSection(
                                catalogId = catalogId,
                                numbering = numbering,
                                episodeChoices = episodeChoices,
                                onEditEpisodes = onQueueInteraction,
                                detail = detail,
                                visit = visit,
                                visitCurrent = ::visitCurrent,
                                onJumpEpisode = ::jumpToEpisode,
                                readingPage = page,
                                castMembers = castMembers,
                                onPerson = ::showPerson,
                                spoilerSafe = spoilerSafe,
                                revealedEpisodeIds = revealed,
                                onRevealEpisode = { episodeId ->
                                    if (!visitCurrent()) return@TvSeasonEpisodeSection
                                    val previous = viewModel.episodeBrowseAnchor.value?.revision
                                    if (onQueueInteraction()) {
                                        // Cancelling queued playback can ask to refocus the old episode.
                                        // Consume just that request and keep the viewer on this card.
                                        viewModel.episodeBrowseAnchor.value?.takeIf {
                                            !it.showSources && it.revision != previous
                                        }?.let { viewModel.consumeEpisodeBrowseAnchor(it.revision) }
                                        focusRestoreEpisodeId = episodeId
                                        revealed = revealed + episodeId
                                    }
                                },
                                selectedSeason = selectedSeason,
                                selectedEpisodeId = selectedEpisodeId,
                                focusRestoreEpisodeId = focusRestoreEpisodeId,
                                focusRestoreRevision = focusRestoreRevision,
                                onSelectSeason = { season -> if (onQueueInteraction()) viewModel.selectSeason(season) },
                                onSelectEpisode = { episodeId ->
                                    if (visitCurrent() && onQueueInteraction()) {
                                        focusRestoreEpisodeId = episodeId
                                        focusRestoreRevision++
                                        viewModel.selectEpisode(episodeId)
                                        scope.launch { scrollState.animateScrollTo(0) }
                                    }
                                },
                                onToggleWatched = viewModel::setVideoWatched.takeIf { viewModel.titleActionsAllowed },
                                onMarkThrough = markThrough,
                                onMarkSeasonWatched = viewModel::setSeasonWatched.takeIf { viewModel.titleActionsAllowed },
                                downloads = downloads,
                                playDownloaded = playDownloaded,
                            )
                        }
                    }
                    DetailSection.CAST -> {
                        if (options.showCredits()) TvCastCreditsSection(
                            detail = detail,
                            castMembers = castMembers,
                            onPersonTap = ::showPerson,
                        )

                        if (castMatches != null && onOpenCastMatch != null) {
                            com.vortx.android.ui.components.CastMatchShelf(
                                castMatches.page, tv = true, onHide = castMatches.edits::hide,
                                onOpen = { item ->
                                    if (onQueueInteraction() && castMatches.admits(item)) {
                                        relatedLookupJob?.cancel()
                                        relatedLookupFence.invalidate()
                                        onOpenCastMatch(item, castMatches.page.current)
                                    }
                                },
                            )
                        }
                    }
                    DetailSection.PROVIDERS -> {
                        // Where to Watch: legal region providers (TMDB, keyless edge). Gated off live content (no
                        // providers) and an empty result, so it never leaves a blank band.
                        if (watchProviders.isNotEmpty() && !tvIsLiveType(detail.type)) {
                            TvWhereToWatchRail(
                                providers = watchProviders,
                                modifier = Modifier.padding(top = TvDimens.rowGap),
                            )
                        }
                    }
                    DetailSection.RELATED -> {
                        com.vortx.android.model.MediaRelation.visible(
                            if (tvIsLiveType(detail.type)) emptyList() else detail.relations,
                            setOf(detail.id, viewModel.routeId),
                        )
                            .groupBy { it.kind }.forEach { (kind, relations) ->
                                TvSimilarRail(
                                    type = detail.type,
                                    titles = relations.map { it.item },
                                    onOpen = openRelated,
                                    heading = kind.label,
                                    modifier = Modifier.padding(top = TvDimens.rowGap),
                                )
                            }
                        // DET franchise/collection rail (MOVIES ONLY): the TMDB collection this movie belongs to, in
                        // release order, rendered JUST ABOVE More Like This (Apple parity). Hidden for a single-part
                        // collection. Each tile resolves its tmdb: id to a tt id before opening, the same fail-soft resolve
                        // the More Like This rail uses.
                        val guide = detail.filmGuide?.forRoute(viewModel.routeId)?.takeIf {
                            detail.type == MediaType.MOVIE && viewModel.isRouteAdmissionCurrent() &&
                                ProfileStore.sharedOrNull()?.activeProfile?.collectAsStateWithLifecycle()?.value?.isKids == false
                        }
                        if (guide != null) {
                            FilmOrderRail(guide, viewModel, tv = true, onOpen = openRelated, modifier = Modifier.padding(top = TvDimens.rowGap))
                        }
                        movieCollection?.takeIf { it.parts.size > 1 }?.let { collection ->
                            val (previous, next) = collection.releaseNeighbors()
                            listOf("Previous (Release Order)" to previous, "Next (Release Order)" to next)
                                .forEach { (heading, neighbor) ->
                                    if (neighbor != null) TvSimilarRail(
                                        type = MediaType.MOVIE,
                                        titles = listOf(neighbor),
                                        onOpen = openRelated,
                                        heading = heading,
                                        modifier = Modifier.padding(top = TvDimens.rowGap),
                                    )
                                }
                            if (guide == null) TvCollectionRail(
                                collection = collection,
                                onOpen = openRelated,
                                modifier = Modifier.padding(top = TvDimens.rowGap),
                            )
                        }

                        // More Like This: TMDB recommendations as focusable poster tiles that open the title (resolving
                        // the tile's tmdb: id to a tt id first, the same fail-soft resolve the phone SimilarRail uses).
                        // Gated off live content and an empty result.
                        if (visibleSimilar.isNotEmpty() && !tvIsLiveType(detail.type)) {
                            TvSimilarRail(
                                type = detail.type,
                                titles = visibleSimilar,
                                onOpen = { if (recommendations?.current() == true) openRelated(it) },
                                onNotInterested = recommendations?.let { it::hide },
                                modifier = Modifier.padding(top = TvDimens.rowGap, bottom = TvDimens.edge),
                            )
                        }
                    }
                }
            }
        }
    }

    // While sources settle, Save is the stable enabled target. If that request could not land, Watch
    // gets one retry when it becomes enabled. A successful secondary request is never displaced.
    if (viewModel.choosingDownloadSource) {
        LaunchedEffect(detail.id) {
            if (viewModel.isRouteAdmissionCurrent()) {
                initialFocus.record(runCatching { sourcesFocus.requestFocus() }.getOrDefault(false))
            }
        }
    } else LaunchedEffect(detail.id, watchEnabled, selectedEpisodeId) {
        if (viewModel.takeContinueSourceChoice(detail, selectedEpisodeId)) {
            initialFocus.viewerActed()
            val focused = runCatching { sourcesFocus.requestFocus() }.getOrDefault(false)
            initialFocus.record(focused)
            if (focused) return@LaunchedEffect
        }
        delay(140)
        if (focusRestoreEpisodeId != null) return@LaunchedEffect
        val target = initialFocus.next(watchEnabled) ?: return@LaunchedEffect
        val requestSucceeded = runCatching {
            when (target) {
                TvDetailFocusTarget.WATCH -> playFocus.requestFocus()
                TvDetailFocusTarget.SECONDARY_ACTION ->
                    if (!viewModel.titleActionsAllowed && !hasTrailer) sourcesFocus.requestFocus() else secondaryFocus.requestFocus()
            }
        }.getOrDefault(false)
        initialFocus.record(requestSucceeded)
    }
}

/** D-pad player picker. It is an additive secondary chip, so the established Trailer/Save focus target stays. */
@Composable
private fun TvDetailPlayerChoiceChip(
    choices: List<PlayerLaunchChoice>,
    selected: PlayerEngineRouter.Override,
    onSelect: (PlayerEngineRouter.Override) -> Unit,
) {
    var menuOpen by remember { mutableStateOf(false) }
    val current = choices.firstOrNull { it.preference == selected } ?: choices.first()
    Box {
        TvFilterChip(
            label = "Player · ${current.label}",
            idleAlpha = VortXGlass.sourceFillAlpha,
            selected = selected != PlayerEngineRouter.Override.AUTO,
            stateDescription = "Selected player: ${current.label}. Applies to this launch only.",
            onClick = { menuOpen = true },
        )
        GlassDropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
            choices.forEach { choice ->
                val active = if (choice.preference == selected) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha) else null
                DropdownMenuItem(
                    modifier = Modifier.vortxMenuChoice(active),
                    text = {
                        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(
                                text = if (choice.preference == selected) {
                                    "${choice.label} · Selected"
                                } else {
                                    choice.label
                                },
                                style = VortXTheme.type.label.copy(color = active?.ink ?: VortXTheme.colors.textPrimary),
                            )
                            Text(
                                text = choice.detail,
                                style = VortXTheme.type.label.copy(color = active?.ink ?: VortXTheme.colors.textPrimary),
                            )
                        }
                    },
                    onClick = {
                        onSelect(choice.preference)
                        menuOpen = false
                    },
                )
            }
        }
    }
}

/// Loading state for the detail page: the title the browse wall already knew (so the page has an identity
/// the instant it opens) over the spinner, instead of a bare spinner while `meta_details` resolves.
@Composable
private fun TvDetailLoading(title: String) {
    val colors = VortXTheme.colors
    Column(
        modifier = Modifier.fillMaxSize().padding(TvDimens.edge),
        verticalArrangement = Arrangement.Center,
    ) {
        Text(
            text = title.displayLabel(),
            style = VortXTheme.type.hero,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        Spacer(Modifier.height(TvDimens.rowGap))
        CircularProgressIndicator(color = colors.accent)
    }
}
