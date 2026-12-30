package com.vortx.android.ui.screens

import com.vortx.android.ui.details.DetailReadingControl
import com.vortx.android.ui.details.DetailSection
import com.vortx.android.ui.details.EpisodeReadingControl
import com.vortx.android.ui.details.RelatedPages
import com.vortx.android.ui.details.detailMoney
import com.vortx.android.ui.details.readingScores
import com.vortx.android.ui.details.rememberDetailPage
import com.vortx.android.ui.tv.DetailTrailerLayer
import androidx.compose.ui.semantics.heading
import com.vortx.android.ui.components.PosterCardMenu
import com.vortx.android.ui.components.LiveBackupButton
import com.vortx.android.iptv.LiveBackupMenu
import com.vortx.android.ui.badges.SourceBadgeChooser
import com.vortx.android.ui.badges.SourceBadgeList
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.ui.semantics.semantics
import com.vortx.android.ui.components.RatingScore
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.runtime.produceState
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.Role
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.foundation.rememberScrollState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import coil3.compose.AsyncImage
import com.vortx.android.ui.components.FallbackArtwork
import com.vortx.android.ui.components.TraktCommentActions
import com.vortx.android.ui.components.TraktManualCheckInAction
import com.vortx.android.ui.components.TraktRatingAction
import com.vortx.android.ui.components.leadingScrim
import com.vortx.android.ui.components.rememberTorrentLabels
import com.vortx.android.sources.ShortlistPick
import com.vortx.android.ui.components.PlayedTracks
import com.vortx.android.ui.components.SourceShortlistButton
import com.vortx.android.ui.components.rememberShortlistProfile
import com.vortx.android.ui.components.withShortlistCost
import com.vortx.android.ui.components.rememberPlayedTracks
import com.vortx.android.VortXApplication
import com.vortx.android.catalog.AddonSimilarClient
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.DiscoverRegion
import com.vortx.android.catalog.FinancialsClient
import com.vortx.android.catalog.ReleaseDatesClient
import com.vortx.android.catalog.SimilarClient
import com.vortx.android.catalog.WatchAvailability
import com.vortx.android.catalog.WatchProvidersClient
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.R
import com.vortx.android.sources.SourceQuickFilterMemory
import com.vortx.android.sources.SourceQuickFilters
import com.vortx.android.sources.SourceSortPolicy
import com.vortx.android.sources.sortedSources
import com.vortx.android.sources.AnimeReleaseAccess
import com.vortx.android.sources.SourcePressKey
import com.vortx.android.ui.components.rememberAnimeOrder
import com.vortx.android.ui.components.rememberAnimeReleasePicker
import com.vortx.android.ui.components.SourceQuickFilterControls
import com.vortx.android.ui.components.rememberManualBest
import com.vortx.android.ui.components.rememberSourceFilterSession
import com.vortx.android.ui.components.NzbSortChip
import com.vortx.android.ui.components.hasDirectNzb
import com.vortx.android.ui.components.readyForPlayback
import com.vortx.android.nzb.NzbOrder
import com.vortx.android.ui.components.rememberSourceGuide
import com.vortx.android.ui.components.showSourceExplanations
import com.vortx.android.ui.components.rememberSourcePicker
import com.vortx.android.ui.components.serverCopyGroups
import com.vortx.android.ui.components.ServerLookupNotices
import com.vortx.android.ui.components.SourceMenuTarget
import com.vortx.android.ui.components.rememberLibrarySourceFilter
import com.vortx.android.ui.components.SourceSearchField
import com.vortx.android.ui.components.rememberSourceCountRevision
import androidx.compose.ui.res.stringResource
import com.vortx.android.library.WatchlistStore
import com.vortx.android.model.Episode
import com.vortx.android.model.DownloadRecord
import com.vortx.android.downloads.downloadedEpisode
import com.vortx.android.downloads.captureDownloadedSelection
import com.vortx.android.downloads.openDownloadedPlayback
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.ui.components.PrivatePlaybackAction
import com.vortx.android.ui.components.rememberPrivateDetailPlayback
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.model.TrackPreferences
import com.vortx.android.person.CastMember
import com.vortx.android.person.PersonSeed
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.player.PlayerLaunchChoice
import com.vortx.android.player.PlayerLaunchPolicy
import com.vortx.android.preshow.rememberMovieWatch
import com.vortx.android.metadata.PosterArtwork
import com.vortx.android.metadata.rememberBackdropTint
import com.vortx.android.metadata.MetadataProviderKeys
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ratings.MdbListClient
import com.vortx.android.ratings.RatingPresentation
import com.vortx.android.ratings.EpisodeScores
import com.vortx.android.ratings.MdbListRatings
import com.vortx.android.ratings.RatingsFormat
import com.vortx.android.ratings.VortXRatingsClient
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePinStore
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.trailer.TrailerCoordinator
import com.vortx.android.ui.UiState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.forSpeech
import com.vortx.android.ui.randompick.RandomEpisodePickControls
import com.vortx.android.ui.randompick.rememberPrivateEpisodePick
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.TITLE_LANGUAGE_CHIPS_PHONE_LIMIT
import com.vortx.android.ui.components.SeriesSubtitleDetailControl
import com.vortx.android.ui.components.TitleLanguageChipRow
import com.vortx.android.ui.components.rememberTitleLanguageChips
import com.vortx.android.ui.components.EpisodeNavigation
import com.vortx.android.ui.components.EpisodeNavigationControls
import com.vortx.android.ui.components.EpisodeOrder
import com.vortx.android.ui.components.admits
import com.vortx.android.ui.components.beginEpisodeBrowse
import com.vortx.android.ui.components.rememberEpisodePrefixAction
import com.vortx.android.ui.components.rememberEpisodeVisit
import com.vortx.android.ui.components.episodeOrderTarget
import com.vortx.android.ui.components.episodeRailTargetIndex
import com.vortx.android.ui.components.episodeRailPageIndex
import com.vortx.android.ui.components.cinemaCardFacts
import com.vortx.android.ui.components.DefaultEpisodeThumb
import com.vortx.android.ui.components.ErrorState
import com.vortx.android.ui.components.CinemaEpisodeCard
import com.vortx.android.ui.components.FilmOrderRail
import com.vortx.android.ui.components.PosterArt
import com.vortx.android.ui.components.PosterCard
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.components.SourceRow
import com.vortx.android.ui.components.SourceTorBoxWait
import com.vortx.android.ui.components.TorBoxWaitAnnouncer
import com.vortx.android.ui.components.TorBoxWaitRows
import com.vortx.android.ui.components.rememberTorBoxWaitRows
import com.vortx.android.debrid.TorBoxWaitAction
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.components.shimmer
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.theme.GlassDropdownMenu
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.vortxMenuChoice
import com.vortx.android.ui.theme.GlassIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.viewerCanvas
import com.vortx.android.ui.theme.artworkFill
import com.vortx.android.ui.theme.sourceNotice
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.vortxGlass
import com.vortx.android.ui.theme.vortxGlassChip
import com.vortx.android.ui.theme.vortxGlassToast
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.DetailNavigationFence
import com.vortx.android.ui.viewmodel.PersonViewModel
import com.vortx.android.ui.viewmodel.Playback
import com.vortx.android.ui.viewmodel.StremioXViewModelFactory
import com.vortx.android.ui.viewmodel.detailAudioLanguageOptions
import com.vortx.android.ui.viewmodel.resolveRelatedDetailTitle
import com.vortx.android.ui.viewmodel.rememberReplacingViewModelStoreOwner
import com.vortx.android.usenet.UsenetReleaseMemory
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import java.util.Locale

// Both signals use the same live one-shot owner. Never queue a second play on a redraw.
@Composable
internal fun AutoWatchWhenReady(
    viewModel: DetailViewModel,
    metaState: UiState<MetaDetail>,
    streamsState: UiState<List<StreamGroup>>,
    resolving: Boolean,
    onAutoWatchConsumed: () -> Boolean,
    play: () -> Unit,
) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val serverProgress by viewModel.serverProgress.collectAsStateWithLifecycle()
    val manualMovieRowsOnly by viewModel.manualMovieRowsOnly.collectAsStateWithLifecycle()
    val tryPlay by rememberUpdatedState {
        val current = viewModel.playback.value
        if (current !is Playback.Resolving && current !is Playback.Ready &&
            viewModel.meta.value is UiState.Success && viewModel.bestSource() != null && onAutoWatchConsumed()
        ) play()
    }
    LaunchedEffect(viewModel, metaState, streamsState, manualMovieRowsOnly, resolving, serverProgress?.pending) {
        if (!resolving && metaState is UiState.Success) tryPlay()
    }
    LaunchedEffect(viewModel, lifecycle) {
        if (viewModel.awaitDirectMovieReply() && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) tryPlay()
    }
}

internal data class ResolvedDetailPlayback(
    val playable: Playable,
    val metadata: MetaDetail,
)

/** A player route exists only when both the resolved source and real loaded detail metadata exist. */
internal fun resolvedDetailPlayback(
    playback: Playback,
    metaState: UiState<MetaDetail>,
): ResolvedDetailPlayback? {
    val ready = playback as? Playback.Ready ?: return null
    val loaded = metaState as? UiState.Success ?: return null
    return ResolvedDetailPlayback(ready.playable, loaded.data)
}

/// Title detail, driven by [DetailViewModel] -- movie/series per DESIGN-SYSTEM.md §4 "Detail":
/// a fixed hero banner (backdrop + dual scrim + bottom-left title block, NOT a full-page wash, the
/// landscape height clamp preserved) over a readable content column (the hero-actions cluster:
/// the one gold Watch/Resume [PrimaryButton] + Library/Sources chips -> synopsis -> credits ->
/// [series: season selector + episode list]). Movie = Watch + synopsis + credits; series adds the
/// season chips (long-press / "…" = bulk mark-watched) and the episode list (tap = choose sources for
/// that episode, checkmark = per-episode watched toggle). Quality/ranked "All sources" are separate;
/// this screen only exposes the raw per-add-on list behind the "Sources" chip, unranked.
@Composable
fun DetailScreen(
    viewModel: DetailViewModel,
    title: String,
    onBack: () -> Unit,
    onPlay: (Playable, MetaDetail, PlayerEngineRouter.Override) -> Unit,
    onPlayDownloaded: ((Playable, PlayerEngineRouter.Override) -> Unit)? = null,
    modifier: Modifier = Modifier,
    /** A one-shot request from Cinema Quick View; normal detail visits retain manual playback. */
    autoWatch: Boolean = false,
    onAutoWatchConsumed: () -> Boolean = { true },
    autoWatchAdmission: () -> Boolean = { true },
    autoWatchUserPlay: (() -> Boolean)? = null,
    onAutoWatchCancelled: () -> Boolean = { true },
    queueCount: Int = 0,
    queueAvailable: Boolean = false,
    onQueueAdd: (MetaDetail, Episode?, Boolean) -> Unit = { _, _, _ -> },
    onShowQueue: (() -> Unit)? = null,
    onQueueInteraction: () -> Boolean = onAutoWatchCancelled,
    partyRoom: com.vortx.android.party.WatchPartyRoom? = null,
    preshowRoute: () -> MetaItem? = { null },
    preshowParentCurrent: () -> Boolean = { false },
    liveBackups: LiveBackupMenu? = null,
    onPartyTitle: ((MetaItem) -> Unit)? = null,
    privateRoom: com.vortx.android.party.WatchPartyRoom? = partyRoom,
    beginPrivate: () -> Boolean = onQueueInteraction,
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
    val streamsState by viewModel.streams.collectAsStateWithLifecycle()
    val manualMovieRowsOnly by viewModel.manualMovieRowsOnly.collectAsStateWithLifecycle()
    val releaseMemory by viewModel.releaseMemory.collectAsStateWithLifecycle()
    val playback by viewModel.playback.collectAsStateWithLifecycle()
    val usenetWait by viewModel.usenetWatchWait.collectAsStateWithLifecycle()
    val selectedEpisodeId by viewModel.selectedEpisodeId.collectAsStateWithLifecycle()
    var sourceSort by remember(viewModel, selectedEpisodeId) { mutableStateOf("addon") }
    val episodeBrowseAnchor by viewModel.episodeBrowseAnchor.collectAsStateWithLifecycle()
    val selectedSeason by viewModel.selectedSeason.collectAsStateWithLifecycle()
    val mutationError by viewModel.mutationError.collectAsStateWithLifecycle()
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
    val pinUi by viewModel.pinUi.collectAsStateWithLifecycle()
    val sourceAudioLanguageHint by viewModel.sourceAudioLanguageHint.collectAsStateWithLifecycle()
    val cacheDisplayRevision by DebridKeys.credentialRevision.collectAsStateWithLifecycle()
    val playedTracks = if (viewModel.titleActionsAllowed) rememberPlayedTracks(viewModel, streamsState) else null
    val torrentLabel = rememberTorrentLabels(viewModel, cacheDisplayRevision, playedTracks)
    val watchlisted by viewModel.watchlisted.collectAsStateWithLifecycle()
    val randomEpisodePick by viewModel.randomEpisodePickState.collectAsStateWithLifecycle()
    // DET meta recovery: a non-`tt` catalog id nothing could resolve shows the terminal "Details
    // unavailable" page (with a working Try Again) instead of the old back-navigating error.
    val metaUnavailable by viewModel.metaUnavailable.collectAsStateWithLifecycle()
    // TorBox usenet waits: each one shows on its source row while this page is on screen. Leaving the page (Back,
    // the player, another title) stops waiting; TorBox keeps the job.
    val torBoxStatuses by remember(viewModel) { viewModel.torBoxWaitStatuses() }
        .collectAsStateWithLifecycle(emptyMap())
    DisposableEffect(viewModel) {
        viewModel.showTorBoxWaits()
        onDispose { viewModel.leaveTorBoxWaits() }
    }
    val torBoxStarting by viewModel.torBoxWaitStarting.collectAsStateWithLifecycle()
    TorBoxWaitAnnouncer(torBoxStatuses, torBoxStarting)
    val torBoxWaits = rememberTorBoxWaitRows(torBoxStatuses) { key, action ->
        if (action == TorBoxWaitAction.STOP_WAITING) viewModel.stopTorBoxWait(key) else viewModel.dismissTorBoxWait(key)
    }
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val episodeTitleId = (metaState as? UiState.Success)?.data?.id
    val episodeViewer = ProfileStore.sharedOrNull()?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val episodeFocusRequesters = remember(viewModel, episodeViewer, episodeTitleId) { mutableStateMapOf<String, FocusRequester>() }
    var restoreEpisodeFocusId by remember(viewModel, episodeViewer, episodeTitleId) { mutableStateOf<String?>(null) }

    // WARM-THE-PICK-ON-DETAIL-OPEN. Once the source groups for the current title/episode are in memory,
    // warm the connection to the ranked direct winner (header + seek index) so a tap-to-play starts faster.
    // Uses the groups already loaded here (no engine re-entry) and only ever warms a direct/HTTP source,
    // never a debrid one. Keyed on the loaded groups + selected episode so it re-warms when either changes.
    LaunchedEffect(streamsState, selectedEpisodeId) {
        val groups = (streamsState as? UiState.Success)?.data ?: return@LaunchedEffect
        val key = "detail:$title:${selectedEpisodeId ?: ""}"
        com.vortx.android.player.warm.SourceWarmer.warmFromGroups(context, groups, key)
    }

    // The download status line is a transient confirmation, not a persistent state: show it for a beat then
    // clear it (the live queue/progress lives on the Downloads screen). Keyed on the notice text so each new
    // message restarts the timer; a null notice cancels cleanly.
    LaunchedEffect(downloadNotice) {
        if (downloadNotice != null) {
            kotlinx.coroutines.delay(4_000)
            viewModel.clearDownloadNotice()
        }
    }

    // Detail-local navigation for the cast/person feature, kept OUT of VortXApp's own nav graph and
    // out of DetailViewModel (the media-servers wave owns those): a tapped cast tile opens the Person
    // page ([personTarget]); a Person-page filmography tile opens that title's own detail ([titleTarget]).
    // Both are plain overlay state on this screen, so no top-level route is added and neither wave collides.
    val detailListState = rememberLazyListState()
    val castMount = remember(viewModel) { com.vortx.android.player.PlaybackOwnerEpoch.capture() }
    var personTarget by remember(viewModel, episodeViewer, episodeTitleId) { mutableStateOf<PersonSeed?>(null) }
    var titleTarget by remember(viewModel) { mutableStateOf<MetaItem?>(null) }
    fun openNested(item: MetaItem) {
        // An active party needs the shell's exact title, metadata and accepted-source owner.
        if (onPartyTitle != null && partyRoom?.session?.activeRoom() == true) onPartyTitle(item)
        else titleTarget = item
    }

    // Nested title detail (opened from a Person page's filmography grid): a full DetailScreen for the
    // tapped title, built off the Application's shared repository so it reuses the exact detail flow
    // without threading a new callback through the app shell. System back closes it back to the Person page.
    titleTarget?.let { target ->
        val app = LocalContext.current.applicationContext as VortXApplication
        val nestedDebridKeys = remember(app) { DebridKeys(app) }
        val nestedCredentialRevision by DebridKeys.credentialRevision.collectAsStateWithLifecycle()
        val nestedSourceRevision by SourceSettingsRevision.observe(app).collectAsStateWithLifecycle()
        val nestedOwner = nestedDebridKeys.ownerToken()?.let { "${it.identity}:${it.generation}" } ?: "unknown"
        val nestedVmOwner = rememberReplacingViewModelStoreOwner(
            "${target.type}:${target.id}:$nestedOwner:$nestedCredentialRevision:$nestedSourceRevision",
        )
        val nestedVm: DetailViewModel = viewModel(
            viewModelStoreOwner = nestedVmOwner,
            key = "detail-nested-${target.type.id}-${target.id}-$nestedOwner:$nestedCredentialRevision:$nestedSourceRevision",
            factory = StremioXViewModelFactory(
                repo = app.catalogRepository,
                detailArgs = StremioXViewModelFactory.DetailArgs(target.type, target.id, target.name),
                appContext = app,
            ),
        )
        BackHandler { titleTarget = null }
        DetailScreen(
            viewModel = nestedVm,
            title = target.name,
            onBack = { titleTarget = null },
            onPlay = onPlay,
            onPlayDownloaded = onPlayDownloaded,
            privateRoom = privateRoom,
            preshowRoute = { target.takeIf { titleTarget === target && preshowParentCurrent() } },
            preshowParentCurrent = { titleTarget === target && preshowParentCurrent() },
            beginPrivate = { beginPrivate().also { if (it) nestedVm.abandonPlaybackRoute() } },
            modifier = modifier,
        )
        return
    }

    // Person page overlay (opened from a tappable cast tile below): shown in place of the detail body,
    // seeded for instant header paint. System back closes it back to this title.
    personTarget?.let { seed ->
        val personVm: PersonViewModel = viewModel(
            key = "person-${seed.id}",
            factory = PersonViewModel.Factory(seed.id),
        )
        BackHandler { personTarget = null }
        PersonScreen(
            viewModel = personVm,
            seed = seed,
            onBack = { personTarget = null },
            onOpenTitle = { item ->
                if (onQueueInteraction()) {
                    viewModel.clearRandomEpisodePick()
                    openNested(item)
                }
            },
            modifier = modifier,
        )
        return
    }

    // Only the uncovered Detail owns pending local picks. Disposal does not close an accepted player lease.
    DisposableEffect(viewModel) {
        onDispose { viewModel.clearRandomEpisodePick() }
    }

    // Returning from a player route, or a failed source resolve, must return the viewer to the episode they
    // were working on rather than dropping focus at the top of the LazyColumn.  The request is deferred until
    // the row is composed again (LazyColumn may have recycled it while the player was visible).
    LaunchedEffect(playback, restoreEpisodeFocusId) {
        val episodeId = restoreEpisodeFocusId ?: return@LaunchedEffect
        if (playback is Playback.Idle || playback is Playback.Failed) {
            delay(80)
            episodeFocusRequesters[episodeId]?.let { requester ->
                runCatching { requester.requestFocus() }
            }
        }
    }

    // View-local TMDB cast + synopsis-fallback enrichment, mirroring the Apple detail views' `loadCredits`:
    // the full cast (person ids + character + headshots) AND TMDB's overview (the synopsis fallback for a
    // title Cinemeta has no description for) through VortX's keyless signed edge, keyed off the meta's imdb
    // id. Fail-soft -- an empty result leaves the plain-name cast fallback + no fallback synopsis. Held here
    // (not in DetailViewModel) so the media-servers wave's ViewModel is untouched, as on iOS/tvOS.
    val loadedMeta = metaState as? UiState.Success
    // A provider-local ID can look exactly like an ordinary catalogue ID.
    val catalogDetail = loadedMeta?.data?.takeIf { viewModel.titleActionsAllowed }
    val trailerCard = catalogDetail?.let { viewModel.detailTrailerCard(it) }
    val trailerYouTubeId = catalogDetail?.trailerYouTubeId
    var trailerLanguageChips by remember(viewModel, trailerYouTubeId) { mutableStateOf<List<Pair<String, String>>>(emptyList()) }
    LaunchedEffect(viewModel, trailerYouTubeId) {
        trailerLanguageChips = emptyList()
        val id = trailerYouTubeId ?: return@LaunchedEffect
        val inventory = TrailerCoordinator.audioLanguages(context, id) ?: return@LaunchedEffect
        // WHY audit 04.2: mirror Apple's "Also available in" localized chip labels, but make the OTHER
        // trailer dubs actionable. The selected dub is represented by the normal Trailer affordance.
        trailerLanguageChips = inventory.available
            .filterNot { it == inventory.selected }
            .map { code ->
                val label = Locale.forLanguageTag(code).getDisplayLanguage(Locale.getDefault())
                    .ifBlank { code.uppercase(Locale.ROOT) }
                    .replaceFirstChar { if (it.isLowerCase()) it.titlecase(Locale.getDefault()) else it.toString() }
                code to label
            }
    }
    val advisoryViewer = com.vortx.android.advisories.rememberAdvisoryViewer()
    val page = rememberDetailPage(viewModel, loadedMeta?.data, advisoryViewer)
    val options = page.options
    val castImdbId = catalogDetail?.id
    val castType = catalogDetail?.type
    var credits by remember(viewModel, castImdbId, castType) { mutableStateOf<com.vortx.android.person.CastCredits?>(null) }
    val castMembers = credits?.members.orEmpty()
    val castMatches = if (viewModel.titleActionsAllowed && options.showCredits())
        com.vortx.android.ui.components.rememberCastMatches(viewModel, loadedMeta?.data, credits, castMount) else null
    var fallbackOverview by remember(castImdbId, castType) { mutableStateOf<String?>(null) }
    // Title language chips ("Also available in"): the languages this title's sources, the files played on this
    // device and the community say it comes in. Display only; Apple's iPhone row, placed after the credits.
    val titleLanguageChips = if (viewModel.titleActionsAllowed) rememberTitleLanguageChips(
        playedTracks = playedTracks,
        titleId = castImdbId,
        isSeries = castType == MediaType.SERIES,
        groups = (streamsState as? UiState.Success)?.data,
        limit = TITLE_LANGUAGE_CHIPS_PHONE_LIMIT,
    ) else emptyList()
    val hasDescription = !loadedMeta?.data?.description.isNullOrBlank()
    LaunchedEffect(viewModel, castImdbId, castType) {
        if (castImdbId != null && castImdbId.startsWith("tt") && castType != null) {
            credits = TMDBPersonClient.credits(castImdbId, castType)
        }
    }
    // DET synopsis fallback: reach for TMDB's overview only when the engine meta carries no description.
    LaunchedEffect(castImdbId, castType, hasDescription) {
        fallbackOverview = null
        if (!hasDescription && castImdbId != null && castImdbId.startsWith("tt") && castType != null) {
            fallbackOverview = TMDBPersonClient.overview(castImdbId, castType)
        }
    }

    // Show each available score immediately. The optional fill belongs only to this credential generation.
    val ratingsRevision by MetadataProviderKeys.credentialRevision.collectAsStateWithLifecycle()
    var primaryRatings by remember(castImdbId, castType) { mutableStateOf<MdbListRatings?>(null) }
    var primaryLoaded by remember(castImdbId, castType) { mutableStateOf(false) }
    LaunchedEffect(castImdbId, castType) {
        if (castImdbId != null && castImdbId.startsWith("tt") && castType != null) {
            primaryRatings = VortXRatingsClient.ratings(castImdbId, castType.id)
            primaryLoaded = true
        }
    }
    val viewer = ProfileStore.sharedOrNull()?.activeProfile?.collectAsStateWithLifecycle()?.value
    val fill = remember(castImdbId, castType, viewer?.id, viewer?.isKids) {
        if (castImdbId != null && castType != null && viewer?.isKids == false) {
            MdbListClient.DetailFill(castImdbId, castType.id, viewer.id)
        } else null
    }
    var personalRatings by remember(fill, ratingsRevision) { mutableStateOf<MdbListRatings?>(null) }
    LaunchedEffect(fill, primaryLoaded, ratingsRevision) {
        if (fill != null && primaryLoaded && RatingPresentation.needsFill(primaryRatings)) {
            val revision = ratingsRevision
            val result = fill.load(revision)
            if (revision == MetadataProviderKeys.credentialRevision.value) personalRatings = result
        }
    }
    val heroRatings = RatingPresentation.merged(primaryRatings, personalRatings, loadedMeta?.data?.imdbRating)
    val ratings = RatingPresentation.belowHero(heroRatings)

    // DET-3 "More Like This": the TMDB-recommendations leg keyed off the ROUTE id so the rail populates
    // BEFORE the engine meta resolves (Apple's `loadSimilarFallback`). Once meta lands with genres, the
    // add-on genre-similar leg (Cinemeta top-by-genre + franchise keyword) is merged BEHIND the deduped
    // recommendations (Apple's `loadSimilar`). Fail-soft on both legs.
    var similarItems by remember(viewModel) { mutableStateOf<List<MetaItem>>(emptyList()) }
    val recommendations = if (viewModel.titleActionsAllowed)
        com.vortx.android.ui.components.rememberDetailRecommendations(viewModel) else null
    val visibleSimilar = remember(recommendations, similarItems) {
        recommendations?.snapshot?.related(similarItems).orEmpty()
    }
    com.vortx.android.ui.components.RecommendationUndo(recommendations)
    val routeId = viewModel.routeId.takeIf { viewModel.titleActionsAllowed }
    val routeType = viewModel.routeType
    LaunchedEffect(viewModel, routeId, routeType) {
        similarItems = emptyList()
        if (routeId != null && routeId.startsWith("tt") && !isLiveType(routeType)) {
            similarItems = SimilarClient.similar(routeId, routeType)
        }
    }
    val similarGenres = catalogDetail?.genres
    val similarTitle = catalogDetail?.name
    LaunchedEffect(castImdbId, castType, similarGenres, similarTitle) {
        val id = castImdbId
        val type = castType
        if (id == null || type == null || isLiveType(type)) return@LaunchedEffect
        val recs = if (id.startsWith("tt")) SimilarClient.similar(id, type) else emptyList()
        val genre = if (!similarGenres.isNullOrEmpty()) {
            AddonSimilarClient.genreSimilar(type, id, similarGenres, similarTitle ?: "")
        } else {
            emptyList()
        }
        val merged = mergeSimilar(recs = recs, genre = genre, excludingId = id)
        if (merged.isNotEmpty()) similarItems = merged
    }

    // DET-6 "Where to Watch": legal region providers + the region's JustWatch page link, from TMDB (keyless
    // edge), honouring the user's region override before the device region ([DiscoverRegion]). Fail-soft.
    var watchAvail by remember(viewModel, castImdbId, castType) { mutableStateOf<WatchAvailability?>(null) }
    LaunchedEffect(castImdbId, castType) {
        watchAvail = null
        if (castImdbId != null && castImdbId.startsWith("tt") && castType != null && !isLiveType(castType)) {
            watchAvail = WatchProvidersClient.availability(castImdbId, castType, DiscoverRegion.effective(context))
        }
    }

    // DET financials / collection / release dates: MOVIES ONLY, off the keyless edge. Financials is gated on
    // the Home & Discover "Show budget & box office" setting. Fail-soft: null leaves each row / rail omitted.
    var financials by remember(viewModel, castImdbId, castType) { mutableStateOf<FinancialsClient.Financials?>(null) }
    var movieCollection by remember(viewModel, castImdbId) { mutableStateOf<CollectionClient.MovieCollection?>(null) }
    com.vortx.android.player.BindPostPlayCatalog(viewModel, loadedMeta?.data, recommendations, movieCollection, visibleSimilar)
    var releaseDates by remember(viewModel, castImdbId, castType) { mutableStateOf<ReleaseDatesClient.ReleaseDates?>(null) }
    val discoverPrefs = remember(context) { HomeDiscoverPreferences(context) }
    val showFinancials = discoverPrefs.showFinancials
    // Spoiler-safe mode + the session-only reveal set (DET spoiler-safe). The first tap on a veiled episode
    // reveals it here (read-only against watched state, never a watch write).
    val spoilerSafe = discoverPrefs.spoilerSafe
    var revealedEpisodeIds by remember(viewModel, episodeViewer, viewer?.id, episodeTitleId, spoilerSafe) {
        mutableStateOf<Set<String>>(emptySet())
    }
    LaunchedEffect(castImdbId, castType, showFinancials) {
        financials = null
        movieCollection = null
        releaseDates = null
        val id = castImdbId
        if (id != null && id.startsWith("tt") && castType == MediaType.MOVIE) {
            if (showFinancials) financials = FinancialsClient.financials(id, isSeries = false)
            movieCollection = CollectionClient.collection(id, isSeries = false)
            releaseDates = ReleaseDatesClient.releaseDates(id, isSeries = false, DiscoverRegion.effective(context))
        }
    }

    // Resolve a related-title card's `tmdb:` id to a `tt` id before opening it in the nested detail
    // overlay (the same fail-soft resolve the Person filmography grid uses); a lookup miss opens the
    // unresolved id so the page still appears, just sparser.
    val relatedLookupFence = remember(viewModel, viewModel.routeType, viewModel.routeId) { DetailNavigationFence() }
    var relatedLookupJob by remember(viewModel, viewModel.routeType, viewModel.routeId) { mutableStateOf<Job?>(null) }
    // A blocking HTTP lookup may outlive coroutine cancellation. Invalidate the fence when this detail
    // route is replaced/closed so a late response cannot populate a now-unrelated nested title.
    DisposableEffect(relatedLookupFence) {
        onDispose { relatedLookupFence.invalidate() }
    }
    val openRelated: (MetaItem) -> Unit = { item ->
        if (onQueueInteraction()) {
            viewModel.clearRandomEpisodePick()
            val generation = relatedLookupFence.begin()
            relatedLookupJob?.cancel()
            relatedLookupJob = scope.launch {
                val resolved = resolveRelatedDetailTitle(item)
                if (relatedLookupFence.accepts(generation)) openNested(resolved)
            }
        }
    }

    // Per-title, per-launch player selection. It is local Compose state only: no settings store is touched.
    // [pendingLaunchEnginePreference] freezes the choice at the initiating tap, so changing the menu while a
    // source resolves cannot silently retarget that already-started launch.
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
            downloadLaunch = scope.launch {
                val local = openDownloadedPlayback(context, record, selection, episodeTitle)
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
        // A preview or an explicitly different episode must not acknowledge the original queue target.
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

    // When a source resolves, hand the Playable up to navigation and reset, so returning from the
    // player lands back on detail rather than immediately re-launching.
    LaunchedEffect(playback, metaState) {
        val ready = playback as? Playback.Ready
        if (ready != null && !ready.isAdmitted()) {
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

    val resolving = playback is Playback.Resolving
    var sourcesOpen by remember(viewModel) { mutableStateOf(viewModel.choosingDownloadSource) }
    val scrolledSources by remember(detailListState) {
        androidx.compose.runtime.derivedStateOf {
            detailListState.layoutInfo.visibleItemsInfo.firstOrNull { it.key == "detail-source-controls" }
                ?.takeIf { it.offset < -detailListState.layoutInfo.viewportSize.height / 3 }?.index
        }
    }
    val currentDetail = (metaState as? UiState.Success)?.data
    val watchFocus = remember(viewModel) { FocusRequester() }
    val watch = rememberMovieWatch(viewModel, catalogDetail, preshowRoute, advisoryViewer, privateRoom,
        launchEnginePreference, beginManualPlayback, watchFocus, tv = false)
    val privatePlay = rememberPrivateDetailPlayback(
        viewModel, currentDetail, selectedEpisodeId, downloads, privateRoom,
        begin = { downloadLaunch?.cancel(); beginPrivate() },
    ) { video -> if (currentDetail != null) onPlay(video, currentDetail, launchEnginePreference) }
    val privateEpisode = rememberPrivateEpisodePick(
        viewModel, episodeViewer, currentDetail, selectedEpisodeId, onQueueInteraction, privatePlay,
    )
    val pickerState = rememberSourcePicker(viewModel, currentDetail, selectedEpisodeId, streamsState)
    val hasServerCopies = remember(pickerState) {
        (pickerState as? UiState.Success)?.data?.any { group -> group.streams.any { it.isMediaServer } } == true
    }
    val watchChoice = (pickerState as? UiState.Success)?.let { visible ->
        viewModel.bestSource()?.takeIf { top -> !top.isMediaServer || visible.data.any { top in it.streams } }
    }
    val showWatchExplanation = showSourceExplanations() && watchChoice != null
    val money = detailMoney(currentDetail, financials, showFinancials)
    val synopsis = options.synopsis(currentDetail?.description?.takeIf(String::isNotBlank) ?: fallbackOverview)
    val showStory = synopsis != null || currentDetail != null && !currentDetail.liveEvidence &&
        (currentDetail.type == MediaType.MOVIE || currentDetail.type == MediaType.SERIES)
    val showCast = options.showCredits() && currentDetail != null && (currentDetail.cast.isNotEmpty() ||
        castMembers.isNotEmpty() || currentDetail.directors.isNotEmpty() || currentDetail.writers.isNotEmpty())
    val relations = remember(currentDetail?.id, currentDetail?.type, currentDetail?.relations, viewModel.routeId) {
        currentDetail?.takeUnless { isLiveType(it.type) }?.let { detail ->
            com.vortx.android.model.MediaRelation.visible(detail.relations, setOf(detail.id, viewModel.routeId))
                .groupBy { it.kind }
        }.orEmpty()
    }
    val guide = currentDetail?.filmGuide?.forRoute(viewModel.routeId)?.takeIf {
        viewer?.isKids == false && currentDetail.type == MediaType.MOVIE && viewModel.isRouteAdmissionCurrent()
    }
    val collection = movieCollection?.takeIf { it.parts.size > 1 }
    val neighbors = collection?.releaseNeighbors()?.let { (previous, next) ->
        listOfNotNull(previous?.let { "Previous (Release Order)" to it }, next?.let { "Next (Release Order)" to it })
    }.orEmpty()
    val showSimilar = visibleSimilar.isNotEmpty() && currentDetail != null && !isLiveType(currentDetail.type)
    val relatedRows = relations.size + neighbors.size + (if (guide != null || collection != null) 1 else 0) +
        (if (showSimilar) 1 else 0)
    val detailFacts = (if (showWatchExplanation) 1 else 0) +
        (if (ratings != null) 1 else 0) +
        (if (money != null) 1 else 0) +
        (if (releaseDates?.let(ReleaseDatesClient::releaseDatesText) != null) 1 else 0)
    val railItemIndex = 3 + detailFacts +
        (if (sourcesOpen) 1 else 0) +
        options.beforeEpisodes(
            story = if (showStory) 1 else 0,
            providers = if (watchAvail != null && currentDetail != null && !isLiveType(currentDetail.type)) 1 else 0,
            cast = (if (showCast) 1 else 0) + (if (titleLanguageChips.isNotEmpty()) 1 else 0) +
                (if (castMatches != null) 1 else 0),
            related = relatedRows,
        )
    LaunchedEffect(viewModel, currentDetail?.id, selectedEpisodeId) {
        if (currentDetail != null && viewModel.takeContinueSourceChoice(currentDetail, selectedEpisodeId)) {
            sourcesOpen = true
            detailListState.requestScrollToItem(2 + detailFacts)
        }
    }
    LaunchedEffect(viewModel, currentDetail?.id) {
        if (currentDetail != null && viewModel.choosingDownloadSource && sourcesOpen && viewModel.isRouteAdmissionCurrent())
            detailListState.requestScrollToItem(2 + detailFacts)
    }
    LaunchedEffect(viewModel, playback) {
        if ((playback as? Playback.Failed)?.retryServerVersion == true &&
            viewModel.playback.value === playback && viewModel.isRouteAdmissionCurrent()) {
            sourcesOpen = true
            detailListState.requestScrollToItem(2 + detailFacts)
        }
    }
    LaunchedEffect(episodeBrowseAnchor, currentDetail?.id, railItemIndex) {
        val anchor = episodeBrowseAnchor ?: return@LaunchedEffect
        if (viewModel.episodeBrowseAnchor.value?.revision != anchor.revision) return@LaunchedEffect
        if (currentDetail?.videos?.any { it.id == anchor.videoId } != true) return@LaunchedEffect
        if (anchor.showSources) {
            if (selectedEpisodeId == anchor.videoId) {
                sourcesOpen = true
                detailListState.requestScrollToItem(2 + detailFacts)
            }
            viewModel.consumeEpisodeBrowseAnchor(anchor.revision)
            return@LaunchedEffect
        }
        restoreEpisodeFocusId = anchor.videoId
        detailListState.scrollToItem(railItemIndex)
        viewModel.consumeEpisodeBrowseAnchor(anchor.revision)
    }

    // Quick View deliberately delegates to the ordinary ranked source path. The request is consumed before
    // dispatch so recomposition, an arriving source group, or returning from the player cannot launch twice.
    if (autoWatch) {
        AutoWatchWhenReady(viewModel, metaState, streamsState, resolving, onAutoWatchConsumed) {
            beginPlayback { viewModel.playBestWhen(autoWatchAdmission, autoWatchUserPlay) }
        }
    }

    // Tablet (and any wide window): season posters and a grid of episode cards, the approved detail design.
    // A phone keeps the season chips and the swipeable episode rail.
    val screenWidthDp = LocalConfiguration.current.screenWidthDp
    val wideDetail = screenWidthDp >= 600
    val episodeColumns = ((screenWidthDp - 40 + 16) / (260 + 16)).coerceAtLeast(1)
    // Per-episode scores (IMDb, TMDB, Trakt) for the season on screen, from the VortX ratings service.
    val seriesForScores = (metaState as? UiState.Success)?.data?.takeIf { it.type == MediaType.SERIES }
    val seasonForScores = selectedSeason ?: seriesForScores?.videos?.firstOrNull()?.season
    val scoreId = seriesForScores?.id?.takeIf { viewModel.titleActionsAllowed }
    val episodeScores by key(scoreId, seasonForScores) {
        produceState<Map<Int, EpisodeScores>>(emptyMap()) {
            val id = scoreId ?: return@produceState
            val season = seasonForScores ?: return@produceState
            value = VortXRatingsClient.episodes(id, season) ?: emptyMap()
        }
    }
    val episodeVisit = rememberEpisodeVisit(viewModel, seriesForScores?.id.orEmpty(), seasonForScores ?: -1)
    val navigation = remember(episodeVisit, seriesForScores?.videos, seriesForScores?.watchedVideoIds,
        spoilerSafe, revealedEpisodeIds, episodeScores, options.hideText) {
        EpisodeNavigation(seriesForScores?.videos.orEmpty(), seasonForScores ?: -1, spoilerSafe,
            seriesForScores?.watchedVideoIds.orEmpty(), revealedEpisodeIds, episodeScores, hideSynopsis = options.hideText)
    }
    var order by remember(episodeVisit) { mutableStateOf(EpisodeOrder.ASCENDING) }
    val visibleOrder = if (order == EpisodeOrder.RATING && !navigation.canRate) EpisodeOrder.ASCENDING else order
    val episodeFilters = com.vortx.android.ui.episodes.rememberEpisodeChoiceSnapshot(viewModel, seriesForScores, privateRoom)
    val numbering = com.vortx.android.ui.episodes.rememberEpisodeOrderAccess(
        viewModel, seriesForScores, advisoryViewer, privateRoom, viewModel.titleActionsAllowed && !autoWatch && downloadLaunch?.isActive != true,
    )
    val episodeChoices = episodeFilters?.choices
    val episodes = remember(navigation, visibleOrder, episodeChoices, episodeChoices?.reveal) {
        val rows = navigation.ordered(visibleOrder)
        episodeChoices?.visible(rows) ?: rows
    }
    // An ambiguous catalogue must reach review safely, even when a provider repeated a video ID.
    val distinctEpisodeIds = remember(episodes) {
        val seen = hashSetOf<String>()
        episodes.all { seen.add(it.id) }
    }
    val seasonDownload = remember(navigation.natural, downloads) {
        navigation.natural.firstNotNullOfOrNull { downloadedEpisode(downloads, it) }
    }
    fun episodeVisitCurrent(): Boolean {
        val shown = (viewModel.meta.value as? UiState.Success)?.data ?: return false
        val season = viewModel.selectedSeason.value ?: shown.videos.firstOrNull()?.season ?: return false
        return shown === seriesForScores && episodeVisit.admits(viewModel, shown.id, season) && viewModel.isRouteAdmissionCurrent()
    }
    val markThrough = if (viewModel.titleActionsAllowed && seriesForScores != null && !autoWatch && downloadLaunch?.isActive != true) {
        rememberEpisodePrefixAction(viewModel, seriesForScores, episodeVisit, episodeViewer, tv = false, ::episodeVisitCurrent)
    } else null
    // A jump only positions the cards. The existing, separate card press still owns source selection.
    var jump by remember(viewModel, episodeViewer, seriesForScores?.id) { mutableStateOf<Episode?>(null) }
    var jumpRevision by remember(viewModel, episodeViewer, seriesForScores?.id) { mutableStateOf(0) }
    fun jumpToEpisode(target: Episode) {
        if (episodeVisitCurrent() && viewModel.beginEpisodeBrowse(beginDetailInteraction)) {
            episodeChoices?.revealFor(target)
            if (target.season != navigation.season) viewModel.selectSeason(target.season)
            restoreEpisodeFocusId = target.id
            jump = target
            jumpRevision++
        }
    }
    fun showPerson(person: PersonSeed) {
        if (page.current() && options.showCredits() && onQueueInteraction()) {
            viewModel.clearRandomEpisodePick()
            personTarget = person
        }
    }
    val firstEpisodeRow = railItemIndex + unlistedDownloads.size +
        (if (seriesForScores?.supplementalEpisodes?.isNotEmpty() == true) 1 else 0) +
        (if (seasonDownload != null && onPlayDownloaded != null) 1 else 0)
    LaunchedEffect(jumpRevision, episodeVisit, firstEpisodeRow, wideDetail, episodeColumns) {
        val target = jump ?: return@LaunchedEffect
        if (viewModel.selectedSeason.value?.let { it != target.season } == true) {
            jump = null
            return@LaunchedEffect
        }
        if (navigation.season != target.season) return@LaunchedEffect
        val index = episodes.indexOfFirst { it.id == target.id }
        jump = null
        if (index >= 0 && episodeVisitCurrent()) {
            detailListState.scrollToItem(firstEpisodeRow + if (wideDetail) index / episodeColumns else 0)
            if (wideDetail) {
                androidx.compose.runtime.withFrameNanos { }
                if (episodeVisitCurrent()) {
                    episodeFocusRequesters[target.id]?.let { runCatching { it.requestFocus() }.getOrDefault(false) }
                }
            }
        }
    }
    Box(modifier.fillMaxSize().viewerCanvas()) {
        if (onPlayDownloaded != null && downloads.isNotEmpty() && downloadDetail == null &&
            !viewModel.choosingDownloadSource && downloadAvailability.allowsMetadataFallback) {
            DownloadedDetailFallback(
                title = title,
                records = downloads,
                action = { record ->
                    PrimaryButton(
                        text = if (record.type == "movie") "Play Downloaded" else "Play Downloaded · ${record.displayTitle}",
                        onClick = { playDownloaded(record) },
                        leadingIcon = VortXIcons.playFill,
                    )
                },
                retry = { Chip(label = "Retry Details", selected = false, onClick = viewModel::retryMeta) },
            )
        } else when (val m = metaState) {
            // A non-`tt` catalog id that neither an add-on nor the one-shot recovery could resolve sits in
            // Loading with [metaUnavailable] set: show the terminal "Details unavailable" page (Try Again
            // genuinely re-attempts) instead of a permanent skeleton. A `tt` never reaches here (it gets a
            // placeholder hero + a working source list).
            is UiState.Loading -> if (metaUnavailable) {
                DetailUnavailable(onRetry = viewModel::retryMeta, modifier = Modifier.fillMaxSize())
            } else {
                DetailSkeleton(title)
            }
            // Replace the back-navigating error with a genuine retry (Apple's `retryMeta`).
            is UiState.Error -> ErrorState(m.message, onRetry = viewModel::retryMeta, modifier = Modifier.fillMaxSize())
            is UiState.Success -> LazyColumn(
                modifier = Modifier.fillMaxSize(),
                state = detailListState,
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.lg),
            ) {
                item {
                    Backdrop(m.data, heroRatings?.imdb, options.artwork(m.data), viewModel.titleActionsAllowed) {
                        if (!autoWatch && !sourcesOpen && downloadLaunch?.isActive != true && playback is Playback.Idle) {
                            DetailTrailerLayer(trailerCard, phone = true) {
                                page.current() && viewModel.playback.value is Playback.Idle &&
                                    privateRoom?.session?.activeRoom() != true && !detailListState.isScrollInProgress &&
                                    detailListState.firstVisibleItemIndex == 0 && detailListState.firstVisibleItemScrollOffset == 0
                            }
                        }
                    }
                }
                item {
                    Column {
                    val trackerSelection = selectedEpisodeId
                    ActionsCluster(
                        m = m.data,
                        titleActionsAllowed = viewModel.titleActionsAllowed,
                        primaryEpisode = viewModel.primaryEpisode(),
                        selectedEpisodeId = selectedEpisodeId,
                        trackerCurrent = { !autoWatch && downloadLaunch?.isActive != true &&
                            viewModel.canReadTraktComments(m.data, trackerSelection) },
                        comments = {
                            if (!autoWatch && !resolving && playback !is Playback.Ready && downloadLaunch?.isActive != true) {
                                TraktCommentActions(viewModel, m.data, selectedEpisodeId, tv = false)
                            }
                        },
                        watchEnabled = !manualMovieRowsOnly && viewModel.bestSource() != null && !resolving,
                        resolving = resolving,
                        stopWaiting = usenetWait?.takeIf { resolving }?.let { wait ->
                            { viewModel.stopWaitingForUsenet(wait); Unit }
                        },
                        sourcesOpen = sourcesOpen,
                        hasServerCopies = hasServerCopies,
                        launchPlayerChoices = launchPlayerChoices,
                        launchEnginePreference = launchEnginePreference,
                        onSelectLaunchEngine = { launchEnginePreference = it },
                        onWatch = watch,
                        watchFocus = watchFocus,
                        onPrivatePlay = privatePlay.takeUnless { autoWatch || playback is Playback.Ready },
                        onPlayDownloaded = heroDownload(
                            downloads, m.data.type,
                            if (selectedEpisodeId == null) viewModel.primaryEpisode()?.first
                            else m.data.videos.firstOrNull { it.id == selectedEpisodeId },
                        )?.takeIf { onPlayDownloaded != null }?.let { record -> { playDownloaded(record) } },
                        playFromStartEnabled = !manualMovieRowsOnly && !m.data.hasEpisodeChoices && viewModel.resumeAvailable() && !resolving,
                        onPlayFromStart = { beginManualPlayback { viewModel.playBest(fromStart = true) } },
                        onToggleSources = { if (onAutoWatchCancelled()) sourcesOpen = !sourcesOpen },
                        onToggleLibrary = viewModel::toggleLibrary,
                        watchlisted = watchlisted,
                        onToggleWatchlist = viewModel::toggleWatchlist,
                        onToggleWatched = { viewModel.setWatched(!(m.data.libraryItem?.isWatched ?: false)) },
                        hasTrailer = m.data.hasManualTrailer || trailerCard != null,
                        onTrailer = { beginUnqueuedPlayback { viewModel.playTrailer() } },
                        trailerLanguageChips = trailerLanguageChips,
                        onTrailerLanguage = { language ->
                            // Queue the override, then use the exact same ViewModel entry point as Trailer.
                            TrailerCoordinator.forceNextAudioLanguage(m.data.trailerYouTubeId.orEmpty(), language)
                            beginUnqueuedPlayback { viewModel.playTrailer() }
                        },
                    )
                    if (viewModel.titleActionsAllowed) com.vortx.android.ui.components.MoviePlayDetail(m.data, viewModel,
                        Modifier.padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm))
                    viewModel.bestSource()?.let(torrentLabel)?.let { route ->
                        Text(route, style = VortXTheme.type.label, modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge))
                    }
                    if (viewModel.titleActionsAllowed) com.vortx.android.party.WatchPartyDetailActions(
                        partyRoom, viewModel, m.data, selectedEpisodeId, beginUnqueuedPlayback,
                        choose = { if (onQueueInteraction()) sourcesOpen = true },
                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
                    )
                    com.vortx.android.advisories.AdvisoryControl(
                        viewModel, m.data, selectedEpisodeId, tv = false, manual = beginDetailInteraction, viewer = advisoryViewer,
                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                    )
                    if (liveBackups != null && !resolving && playback !is Playback.Ready) {
                        LiveBackupButton(liveBackups, tv = false, canSwitch = { viewModel.isRouteAdmissionCurrent() &&
                            viewModel.playback.value !is Playback.Resolving && viewModel.playback.value !is Playback.Ready },
                            exit = { viewModel.abandonPlaybackRoute() },
                            modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge))
                    }
                    if (!autoWatch && !resolving && playback !is Playback.Ready && downloadLaunch?.isActive != true) {
                        com.vortx.android.ui.library.TripDetailButton(
                            viewModel, m.data, movieCollection, episodeFilters, privateRoom, tv = false,
                            manual = beginDetailInteraction, openRelated = openRelated,
                            showSources = {
                                sourcesOpen = true
                                detailListState.requestScrollToItem(2 + detailFacts)
                            },
                            modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                        )
                    }
                    if (m.data.type == MediaType.SERIES && !m.data.hasEpisodeChoices &&
                        !viewModel.choosingDownloadSource && m.data.videos.isNotEmpty() && episodeFilters != null) {
                        val rendered = randomEpisodePick
                        RandomEpisodePickControls(
                            state = rendered, season = navigation.season, visible = navigation::visible,
                            current = { episodeVisitCurrent() && episodeFilters.current() && viewModel.randomEpisodePickState.value === rendered },
                            onConfigure = { if (onQueueInteraction()) viewModel.configureRandomEpisode(it) },
                            onPick = {
                                if (onQueueInteraction()) viewModel.pickRandomEpisode(m.data, episodeFilters)
                            },
                            onOpen = {
                                if (onQueueInteraction()) {
                                    viewModel.openRandomEpisode { episode ->
                                        sourcesOpen = true
                                        restoreEpisodeFocusId = episode.id
                                    }
                                }
                            },
                            onPlay = { beginUnqueuedPlayback { viewModel.playRandomEpisode() } },
                            onPrivatePlay = privateEpisode.takeUnless { autoWatch || playback is Playback.Ready },
                            pickEnabled = episodeFilters.shuffleReady,
                            playEnabled = !resolving,
                            modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
                        )
                    }
                    if (m.data.type == MediaType.MOVIE || m.data.type == MediaType.SERIES) {
                        onShowQueue?.takeIf { viewModel.titleActionsAllowed }?.let { show ->
                            com.vortx.android.ui.components.PlaybackQueueActions(
                                count = queueCount, enabled = queueAvailable && !m.data.hasEpisodeChoices && !resolving,
                                onAdd = { if (onQueueInteraction()) onQueueAdd(m.data,
                                    m.data.videos.firstOrNull { it.id == selectedEpisodeId }
                                        ?: viewModel.primaryEpisode()?.first, false) },
                                onPlayNext = { if (onQueueInteraction()) onQueueAdd(m.data,
                                    m.data.videos.firstOrNull { it.id == selectedEpisodeId }
                                        ?: viewModel.primaryEpisode()?.first, true) },
                                onShow = { if (onQueueInteraction()) show() },
                                modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.sm),
                            )
                        }
                    }
                    }
                }
                // The hero explains the same admitted row as Watch, even with the source list closed.
                if (showWatchExplanation && watchChoice != null) {
                    item {
                        val groups = remember(watchChoice) { listOf(StreamGroup(watchChoice.addon, listOf(watchChoice))) }
                        val guide = rememberSourceGuide(viewModel to selectedEpisodeId, groups, viewModel.manualSourcePreferences(),
                            maxOf(cacheDisplayRevision, DebridKeys.credentialRevision.value), viewModel.sourceObservations)
                        Text(
                            text = guide.explain(watchChoice, watch = true),
                            style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                            modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                        )
                    }
                }
                // IMDb is in the hero. Only add a row when another score is available.
                ratings?.let { r ->
                    item {
                        RatingsTokenStrip(
                            ratings = r,
                            modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                        )
                    }
                }
                // DET financials (MOVIES ONLY, gated on the "Show budget & box office" setting) + theatrical
                // / digital release dates: compact fact lines under the ratings.
                money?.let { text ->
                    item { DetailFactLine(text) }
                }
                releaseDates?.let { ReleaseDatesClient.releaseDatesText(it) }?.let { text ->
                    item { DetailFactLine(text) }
                }
                val supplemental = m.data.supplementalEpisodes
                if (supplemental.isNotEmpty()) {
                    item(key = "episode-choices") {
                        LazyRow(
                            contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
                            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                        ) {
                            items(supplemental, key = { it.id }) { episode ->
                                Chip(
                                    label = "S${episode.season} · E${episode.episode} · Find sources",
                                    selected = selectedEpisodeId == episode.id,
                                    onClick = {
                                        if (beginDetailInteraction() && viewModel.selectSupplementalEpisode(m.data, episode))
                                            sourcesOpen = true
                                    },
                                )
                            }
                        }
                    }
                }
                if (sourcesOpen) {
                    item(key = "detail-source-controls") {
                        SurfaceCard(modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge)) {
                            SourceBadgeList(tv = false, playbackPending = autoWatch || playback is Playback.Ready) {
                                ServerLookupNotices(viewModel, tv = false, onManualAction = onAutoWatchCancelled)
                                SourcesSection(
                                    state = pickerState,
                                    watchChoice = watchChoice,
                                    onFilterServerCopies = onAutoWatchCancelled,
                                    torrentLabel = torrentLabel,
                                    libraryModel = viewModel,
                                    onLibraryCheck = onAutoWatchCancelled,
                                    playedTracks = playedTracks,
                                    onShortlistPlay = { pick -> beginManualPlayback { viewModel.playShortlisted(pick) } },
                                    releases = releaseMemory,
                                    quickFilterScope = viewModel to selectedEpisodeId,
                                    animeAccess = viewModel.animeReleaseAccess(streamsState, selectedEpisodeId),
                                    currentCacheRevision = maxOf(cacheDisplayRevision, DebridKeys.credentialRevision.value),
                                    resolving = resolving,
                                    failure = (playback as? Playback.Failed)?.message,
                                    downloadNotice = downloadNotice,
                                    sort = sourceSort,
                                    onSortChange = { sourceSort = it },
                                    audioLanguageHint = sourceAudioLanguageHint,
                                    onAudioLanguageHintChange = { language -> if (onAutoWatchCancelled()) viewModel.setSourceAudioLanguageHint(language) },
                                    onRefresh = { if (onAutoWatchCancelled()) viewModel.refreshSources() },
                                    pin = pinUi,
                                    entryNoun = viewModel.pinEntryNoun,
                                    onPin = viewModel::pinSource,
                                    onUnpin = viewModel::unpinSource,
                                    onPlay = { source -> beginManualPlayback { viewModel.play(source) } },
                                    onPlayWithEngine = { source, engine ->
                                        beginPlaybackWithEngine(engine) { viewModel.play(source) }
                                    },
                                    onDownload = viewModel::download.takeIf { viewModel.titleActionsAllowed },
                                    torBoxWaits = torBoxWaits,
                                )
                            }
                        }
                    }
                }
                for (section in options.sections) when (section) {
                    DetailSection.STORY -> {
                        if (showStory) item(key = "detail-story") {
                            Column(Modifier.padding(horizontal = VortXTheme.spacing.edge),
                                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                                synopsis?.let {
                                    Text(text = it.displayLabel(multiline = true), style = VortXTheme.type.body, maxLines = 4, overflow = TextOverflow.Ellipsis)
                                }
                                DetailReadingControl(page, m.data, false, synopsis, heroRatings, money, castMembers, navigation,
                                    visibleEpisodes = {
                                        if (episodeFilters?.shuffleReady == true && episodeFilters.current())
                                            episodeChoices?.visible(m.data.videos) ?: m.data.videos else emptyList()
                                    }, manual = beginDetailInteraction, onPerson = ::showPerson, onJump = ::jumpToEpisode)
                            }
                        }
                    }
                    DetailSection.PROVIDERS -> {
                        watchAvail?.takeIf { !isLiveType(m.data.type) }?.let { avail ->
                            item(key = "detail-providers") {
                                WhereToWatchRail(
                                    availability = avail,
                                    onOpenLink = { url -> openExternalLink(context, url) },
                                )
                            }
                        }
                    }
                    DetailSection.CAST -> {
                        if (showCast) {
                            item(key = "detail-cast") {
                                CreditsSection(
                                    m = m.data,
                                    castMembers = castMembers,
                                    onPersonTap = { person ->
                                        if (onQueueInteraction()) {
                                            viewModel.clearRandomEpisodePick()
                                            personTarget = person
                                        }
                                    },
                                )
                            }
                        }
                        if (titleLanguageChips.isNotEmpty()) {
                            item(key = "title-languages") {
                                TitleLanguageChipRow(
                                    chips = titleLanguageChips,
                                    tv = false,
                                    horizontalPadding = VortXTheme.spacing.edge,
                                )
                            }
                        }
                        castMatches?.let { shelf ->
                            item(key = "cast-matches") {
                                com.vortx.android.ui.components.CastMatchShelf(
                                    shelf.page, tv = false, onHide = shelf.edits::hide,
                                    onOpen = { item ->
                                        if (onQueueInteraction() && shelf.admits(item)) {
                                            relatedLookupJob?.cancel()
                                            relatedLookupFence.invalidate()
                                            viewModel.clearRandomEpisodePick()
                                            openNested(item)
                                        }
                                    },
                                )
                            }
                        }
                    }
                    DetailSection.EPISODES -> {
                        if (unlistedDownloads.isNotEmpty()) {
                            items(unlistedDownloads, key = { "downloaded-${it.id}" }) { record ->
                                Chip(
                                    label = "Play Downloaded · ${record.displayTitle}",
                                    selected = false,
                                    onClick = { playDownloaded(record) },
                                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                                )
                            }
                        }
                        if (m.data.type == MediaType.SERIES && m.data.videos.isNotEmpty()) {
                            item {
                                if (viewModel.titleActionsAllowed) SeriesSubtitleDetailControl(
                                    viewModel, m.data, tv = false, manual = beginDetailInteraction,
                                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                                )
                                SeasonSelector(
                                    detail = m.data,
                                    titleActionsAllowed = viewModel.titleActionsAllowed,
                                    wide = wideDetail,
                                    selectedSeason = selectedSeason ?: m.data.videos.first().season,
                                    onSelectSeason = { season -> if (beginDetailInteraction()) viewModel.selectSeason(season) },
                                    onMarkSeasonWatched = viewModel::setSeasonWatched,
                                    onMarkSeriesWatched = viewModel::setWatched,
                                )
                                com.vortx.android.ui.episodes.EpisodeChoiceControls(
                                    episodeChoices, tv = false, manual = beginDetailInteraction,
                                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                                )
                                EpisodeNavigationControls(
                                    navigation, episodeVisit, visibleOrder, tv = false, numbering = numbering,
                                    isCurrent = ::episodeVisitCurrent,
                                    onOrder = { choice ->
                                        order = choice
                                        val rows = navigation.ordered(choice)
                                        restoreEpisodeFocusId = episodeOrderTarget(episodeChoices?.visible(rows) ?: rows,
                                            restoreEpisodeFocusId, selectedEpisodeId)
                                    },
                                    onJump = ::jumpToEpisode,
                                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                                )
                            }
                            val seasonForEpisodes = navigation.season
                            if (seasonDownload != null && onPlayDownloaded != null) {
                                item(key = "downloaded-season-$seasonForEpisodes") {
                                    Chip(
                                        label = "Play Downloaded Season",
                                        selected = false,
                                        leadingIcon = VortXIcons.playFill,
                                        onClick = { playDownloaded(seasonDownload) },
                                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                                    )
                                }
                            }
                            // One episode card, shared by the phone rail and the tablet grid.
                            val episodeCard: @Composable (Episode, Modifier) -> Unit = { episode, cardModifier ->
                                val episodeFocus = remember(episode.id) { FocusRequester() }
                                DisposableEffect(episode.id, episodeFocus, episodeFocusRequesters) {
                                    episodeFocusRequesters[episode.id] = episodeFocus
                                    onDispose {
                                        if (episodeFocusRequesters[episode.id] === episodeFocus) episodeFocusRequesters.remove(episode.id)
                                    }
                                }
                                val currentForSources = episode.id == selectedEpisodeId
                                val watched = episode.id in m.data.watchedVideoIds
                                // A veiled row's first tap reveals only; it never writes watched state or
                                // enters the source path before the viewer has chosen to see the spoiler.
                                val veiled = spoilerVeiled(spoilerSafe, watched, episode.id in revealedEpisodeIds)
                                CinemaEpisodeCard(
                                    code = if (episode.season > 0) "S${episode.season} · E${episode.episode}" else "Episode ${episode.episode}",
                                    title = if (veiled) stringResource(R.string.episode_find_hidden) else episode.title,
                                    overview = if (veiled) "Tap to reveal" else navigation.synopsis(episode),
                                    airDate = episode.released?.take(10),
                                    watched = watched,
                                    progress = episodeProgress(episode, m.data),
                                    onClick = {
                                        if (!episodeVisitCurrent()) return@CinemaEpisodeCard
                                        restoreEpisodeFocusId = episode.id
                                        if (veiled) {
                                            revealedEpisodeIds = revealedEpisodeIds + episode.id
                                        } else {
                                            if (beginDetailInteraction()) {
                                                if (viewModel.autoPickEnabled) sourcesOpen = true
                                                viewModel.selectEpisode(episode.id)
                                            }
                                        }
                                    },
                                    onToggleWatched = if (viewModel.titleActionsAllowed) ({
                                        viewModel.setVideoWatched(episode, episode.id !in m.data.watchedVideoIds)
                                    }) else null,
                                    onMarkThrough = markThrough?.forEpisode(episode),
                                    onPlayDownloaded = downloadedEpisode(downloads, episode)?.takeIf { onPlayDownloaded != null }
                                        ?.let { record -> { playDownloaded(record) } },
                                    runtime = m.data.runtime,
                                    quality = if (currentForSources) {
                                        (streamsState as? UiState.Success<List<StreamGroup>>)?.data
                                            ?.let(StreamRanking::tiers)?.filter { it != "Others" }?.joinToString(" / ")
                                    } else null,
                                    episodeAction = {
                                        EpisodeReadingControl(
                                            page, m.data, episode, false, navigation, castMembers, beginDetailInteraction,
                                            ::episodeVisitCurrent, ::showPerson,
                                        )
                                        com.vortx.android.ui.episodes.EpisodeLabelAction(
                                            episode, episodeChoices, tv = false, manual = beginDetailInteraction,
                                        )
                                    },
                                    focusRequester = episodeFocus,
                                    scores = m.data.readingScores(episode, navigation),
                                    thumb = { EpisodeThumb(episode, veiled = veiled, fallbackUrls = listOf(m.data.background, m.data.poster)) },
                                    modifier = cardModifier.then(
                                        if (currentForSources) {
                                            Modifier.border(BorderStroke(1.dp, VortXTheme.colors.accent), VortXShapes.card)
                                        } else {
                                            Modifier
                                        },
                                    ),
                                )
                            }
                            if (wideDetail) {
                                // Tablet: the whole season as rows of cards, read top to bottom with the page.
                                itemsIndexed(episodes.chunked(episodeColumns), key = { index, row ->
                                    if (distinctEpisodeIds) "episode-row-" + row.first().id else "duplicate-episode-row-$index"
                                }) { _, row ->
                                    Row(
                                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
                                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                                    ) {
                                        row.forEach { episode -> episodeCard(episode, Modifier.weight(1f)) }
                                        repeat(episodeColumns - row.size) { Spacer(Modifier.weight(1f)) }
                                    }
                                }
                            } else {
                            // One rail per season (keyed), so switching season never inherits the old scroll offset.
                            item(key = "episode-rail-$seasonForEpisodes") {
                                // The phone/touch episode surface is intentionally a cinematic rail, not a long
                                // flat list. Selection and source routing remain the existing per-episode owner.
                                val episodeRowState = rememberLazyListState()
                                LaunchedEffect(episodes, selectedEpisodeId, restoreEpisodeFocusId, jumpRevision) {
                                    val index = episodeRailTargetIndex(episodes.map { it.id }, restoreEpisodeFocusId ?: selectedEpisodeId)
                                        ?: episodeRailTargetIndex(episodes.map { it.id }, selectedEpisodeId)
                                    if (index != null) {
                                        episodeRowState.scrollToItem(index)
                                        kotlinx.coroutines.yield()
                                        episodeFocusRequesters[episodes[index].id]?.let { runCatching { it.requestFocus() } }
                                    }
                                }
                                Row(modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge), horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                                    Chip("Previous episodes", false, enabled = episodeRowState.canScrollBackward,
                                        leadingIcon = VortXIcons.chevronLeft, onClick = { scope.launch {
                                            episodeRowState.animateScrollToItem(episodeRailPageIndex(episodeRowState.firstVisibleItemIndex,
                                                episodeRowState.layoutInfo.visibleItemsInfo.size, episodes.size, false))
                                        } })
                                    Chip("Next episodes", false, enabled = episodeRowState.canScrollForward,
                                        leadingIcon = VortXIcons.chevronRight, onClick = { scope.launch {
                                            episodeRowState.animateScrollToItem(episodeRailPageIndex(episodeRowState.firstVisibleItemIndex,
                                                episodeRowState.layoutInfo.visibleItemsInfo.size, episodes.size, true))
                                        } })
                                }
                                LazyRow(
                                    state = episodeRowState,
                                    contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
                                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                                ) {
                                    itemsIndexed(episodes, key = { index, episode ->
                                        if (distinctEpisodeIds) episode.id else index
                                    }) { _, episode ->
                                        episodeCard(episode, Modifier.width(304.dp))
                                    }
                                }
                            }
                            }
                        }
                    }
                    DetailSection.RELATED -> {
                        relations.forEach { (kind, rows) ->
                            item(key = "relation-$kind") {
                                SimilarRail(m.data.type, rows.map { it.item }, openRelated, kind.label)
                            }
                        }
                        if (guide != null) item(key = "film-guide") {
                            FilmOrderRail(guide, viewModel, tv = false, onOpen = openRelated)
                        }
                        neighbors.forEach { (heading, neighbor) ->
                            item(key = "neighbor-$heading") {
                                SimilarRail(MediaType.MOVIE, listOf(neighbor), openRelated, heading)
                            }
                        }
                        if (guide == null && collection != null) item(key = "movie-collection") {
                            CollectionRail(collection = collection, onOpen = openRelated)
                        }
                        if (showSimilar) item(key = "more-like-this") {
                            SimilarRail(
                                type = m.data.type,
                                titles = visibleSimilar,
                                onOpen = { if (recommendations?.current() == true) openRelated(it) },
                                recommendations = recommendations,
                            )
                        }
                    }
                }
                item { Spacer(Modifier.height(VortXTheme.spacing.xl)) }
            }
        }
        if (sourcesOpen) scrolledSources?.let { index ->
            Chip("Back to top", selected = false, onClick = {
                scope.launch {
                    val controls = detailListState.layoutInfo.visibleItemsInfo.firstOrNull {
                        it.index == index && it.key == "detail-source-controls"
                    } ?: return@launch
                    detailListState.scrollToItem(controls.index, -detailListState.layoutInfo.viewportSize.height / 8)
                }
            }, modifier = Modifier.align(Alignment.BottomEnd).padding(VortXTheme.spacing.edge))
        }
        BackChip(onBack = onBack, modifier = Modifier.align(Alignment.TopStart))
        // DET share overflow: a top-right glass overflow disc (matching the Back chip glass) hosting Share,
        // shown once the meta has loaded so it can share the title's IMDb URL (else its name).
        loadedMeta?.data?.takeIf { viewModel.titleActionsAllowed }?.let { detail ->
            DetailOverflowChip(
                onShare = { launchDetailShare(context, detail.id, detail.name) },
                modifier = Modifier.align(Alignment.TopEnd),
            )
        }
        if (liveBackups != null && (metaState is UiState.Error || metaUnavailable)) {
            LiveBackupButton(liveBackups, tv = false, canSwitch = { viewModel.isRouteAdmissionCurrent() },
                exit = { viewModel.abandonPlaybackRoute() },
                modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = VortXTheme.spacing.edge))
        }
        mutationError?.let {
            // A resolve/mutation failure is transient and non-blocking (the page underneath stays
            // usable) -- a small pill at the bottom rather than a second full-screen error layer.
            Text(
                text = it,
                style = VortXTheme.type.label.copy(color = VortXTheme.colors.danger),
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(VortXTheme.spacing.md)
                    // Transient, non-blocking notice: the VortX glass toast (was a flat surface2 pill).
                    .vortxGlassToast(VortXShapes.chip)
                    .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
            )
        }
    }
}

/// Merge the More-Like-This legs (DET-3): the deduped TMDB recommendations FIRST, then the add-on
/// genre-similar leg behind, dropping the seed and any id already carried by the recommendations. Mirrors
/// Apple `loadSimilar`'s `merged = recs + items` with the existing-id filter.
private fun mergeSimilar(
    recs: List<MetaItem>,
    genre: List<MetaItem>,
    excludingId: String,
): List<MetaItem> {
    val seen = HashSet<String>()
    val out = ArrayList<MetaItem>(recs.size + genre.size)
    for (item in recs) {
        if (item.id == excludingId) continue
        if (seen.add(item.id)) out += item
    }
    for (item in genre) {
        if (item.id == excludingId) continue
        if (seen.add(item.id)) out += item
    }
    return out
}

/// The terminal "Details unavailable" page (DET meta recovery): a non-`tt` catalog id nothing could resolve.
/// Centered in the viewport with the standard margins and the shared primary button, so Try Again ([onRetry],
/// wired to [DetailViewModel.retryMeta]) reads as part of this surface. Mirrors Apple's `metaUnavailableScreen`.
/// The tablet Trailer action beside Play: glass, clapperboard icon, the same height as Play.
@Composable
private fun TrailerHeroButton(onClick: () -> Unit, modifier: Modifier = Modifier) {
    Row(
        modifier = modifier
            .vortxGlass(shape = VortXShapes.control, fill = VortXTheme.colors.artworkFill(), shadow = VortXGlass.Shadow.pill)
            .clickable(role = Role.Button, onClick = onClick)
            .padding(horizontal = 24.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(VortXIcons.clapperboard, contentDescription = null, tint = VortXTheme.colors.textPrimary, modifier = Modifier.size(20.dp))
        Text(text = "Trailer", style = VortXTheme.type.label.copy(fontWeight = FontWeight.Bold, color = VortXTheme.colors.textPrimary))
    }
}

@Composable
private fun DetailUnavailable(onRetry: () -> Unit, modifier: Modifier = Modifier) {
    Column(
        modifier = modifier.padding(VortXTheme.spacing.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.lg, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(text = "Details unavailable", style = VortXTheme.type.screenTitle)
        Text(
            text = "This catalog item could not be matched to metadata your installed add-ons can load.",
            style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            textAlign = TextAlign.Center,
        )
        PrimaryButton(text = "Try Again", onClick = onRetry, modifier = Modifier.widthIn(max = 240.dp))
    }
}

/// The contextual Back chip (DESIGN-SYSTEM.md §4 Detail "contextual Back chip top-left"), floating
/// over the backdrop rather than a Material top app bar -- Detail has no app-bar chrome, matching the
/// blueprint's fixed hero + content column, not a Scaffold shell.
@Composable
private fun BackChip(onBack: () -> Unit, modifier: Modifier = Modifier) {
    Row(
        modifier = modifier
            .windowInsetsPadding(WindowInsets.statusBars)
            .padding(VortXTheme.spacing.md)
            // The contextual Back chip floats over the backdrop as VortX glass (was a flat black scrim pill).
            // The chip is chrome, distinct from the backdrop art below it, which stays clean.
            .vortxGlass(
                shape = VortXShapes.chip,
                fill = VortXTheme.colors.artworkFill(VortXGlass.navigationFillAlpha),
                highlight = 0.35f,
                shadow = VortXGlass.Shadow.pill,
            ),
    ) {
        IconButton(onClick = onBack) {
            GlassIcon(VortXIcons.back, contentDescription = "Back", tint = Color.White)
        }
    }
}

/// Skeleton shimmer loading state (DESIGN-SYSTEM.md §3 "skeleton shimmer for loading, never a bare
/// spinner as the whole state"): a backdrop-shaped block + a few text-line blocks. [title] (the poster
/// card's name, passed down from whichever rail the user tapped) renders immediately instead of a
/// shimmering line, so the transition into Detail reads as instant even before `meta_details` answers.
@Composable
private fun DetailSkeleton(title: String) {
    Column(
        modifier = Modifier.fillMaxSize().padding(top = VortXTheme.spacing.xl),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
            Box(modifier = Modifier.fillMaxWidth().height(heroHeight(maxWidth)).shimmer())
        }
        Column(
            modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Text(text = title.displayLabel(), style = VortXTheme.type.screenTitle, modifier = Modifier.semantics { heading() }, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Box(modifier = Modifier.fillMaxWidth(0.4f).heightIn(min = 16.dp, max = 16.dp).clip(VortXShapes.chip).shimmer())
            Box(modifier = Modifier.width(140.dp).heightIn(min = 48.dp, max = 48.dp).clip(VortXShapes.control).shimmer())
        }
    }
}

/// Cinematic hero banner (DESIGN-SYSTEM.md §4 Detail "hero banner"): a real backdrop image (falls back
/// to the brand-tinted gradient with no artwork yet) behind a dual scrim -- a vertical fade to canvas
/// (readability against the content column below) plus a leading horizontal fade (readability behind
/// the bottom-left title block) -- with the title/logo + single-line meta row anchored bottom-left.
@Composable
private fun Backdrop(m: MetaDetail, imdb: Double?, original: String?, titleActionsAllowed: Boolean,
    trailer: @Composable () -> Unit) {
    val colors = VortXTheme.colors
    // BoxWithConstraints + an explicitly computed height, NOT `.heightIn(max = 260.dp).aspectRatio(...)`
    // -- that combination is the actual bug behind the tablet "synopsis painted over the hero"
    // report (Tab S11 Ultra, both a movie and a series). `fillMaxWidth()` forces this Box's width
    // constraints to be FIXED (min == max == the available width). Compose's `aspectRatio` solver can
    // only honor a fixed width by deriving height = width / ratio; when that derived height exceeds
    // the `heightIn` cap on any width above ~462dp (i.e. virtually every tablet, in EITHER
    // orientation, not just a short landscape viewport) none of its four solve attempts (max-width,
    // max-height, min-width, min-height) satisfy both the fixed width AND the capped height
    // simultaneously, so it silently falls back to `IntSize(constraints.minWidth, constraints.minHeight)`
    // -- a width-only, ZERO-HEIGHT box. The LazyColumn item collapses to 0dp, so `ActionsCluster` and
    // the synopsis start rendering at the very top of the screen while the hero's own (unclipped, per
    // Compose's no-implicit-clip default) title/backdrop content still draws at its natural size --
    // the visual overlap. Computing the height ourselves from the ACTUAL measured width sidesteps the
    // solver entirely: it is always well-defined, always <= the 260dp cap, and the content column
    // below can never start before the hero's real bottom edge, at any width or orientation.
    BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .height(heroHeight(maxWidth)),
        ) {
            // Route the backdrop through the artwork router: ERDB bakes ratings/quality onto backdrops when
            // active, otherwise the original add-on/metahub backdrop (or the poster) is used unchanged.
            val rawBackdrop = m.background?.takeIf { it.isNotBlank() } ?: m.poster
            val backdropUrl = original ?: if (titleActionsAllowed) PosterArtwork.backdrop(m.id, rawBackdrop) else rawBackdrop
            // Dominant-color tint (item 6): the alpha-weighted average of the decoded backdrop, washed into
            // the lower hero band so the banner blends into a color drawn from the art itself, not a fixed
            // neutral. Null until it resolves (or on any miss), so the band keeps its scrim-only look.
            val tint by rememberBackdropTint(backdropUrl)
            if (backdropUrl.isNullOrBlank()) {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(Brush.verticalGradient(listOf(colors.surface2, colors.canvas))),
                )
            } else {
                FallbackArtwork(
                    urls = listOf(backdropUrl, rawBackdrop, m.poster),
                    contentDescription = null,
                    modifier = Modifier.fillMaxSize()
                        .background(Brush.verticalGradient(listOf(colors.surface2, colors.canvas))),
                )
            }
            trailer()
            tint?.let { bandTint ->
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(
                            Brush.verticalGradient(
                                0f to bandTint.copy(alpha = 0f),
                                1f to bandTint.copy(alpha = 0.42f),
                            ),
                        ),
                )
            }
            // Dual scrim: a vertical fade to the canvas color (blends the banner into the content
            // column) layered with a leading (bottom-left) radial-ish darkening so the title block
            // stays readable over bright artwork -- never a full-page wash (§7 anti-pattern), the
            // scrim only lives inside this fixed-height banner.
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(
                        Brush.verticalGradient(
                            0f to Color.Transparent,
                            0.55f to colors.canvas.copy(alpha = 0.35f),
                            1f to colors.canvas,
                        ),
                    ),
            )
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(
                        leadingScrim(Color.Black.copy(alpha = 0.55f), 0.6f),
                    ),
            )
            Column(
                modifier = Modifier.align(Alignment.BottomStart).padding(VortXTheme.spacing.md),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                DetailTitle(m, titleActionsAllowed)
                MetaRow(m, imdb)
            }
        }
    }
}

@Composable
private fun DetailTitle(m: MetaDetail, titleActionsAllowed: Boolean) {
    var logoFailed by remember(m.logo) { mutableStateOf(false) }
    // Resolve the hero logo the same way every Apple hero/detail slot does (PosterArtwork.resolvedLogo):
    // fanart.tv clearlogo first when the fanart toggle is on (item 4), else the ERDB-aware add-on/metahub
    // logo (item 2). The add-on logo shows immediately and a fanart/ERDB logo swaps in once resolved, so the
    // band never blanks. Instant (no network) when both toggles are off.
    var resolvedLogo by remember(titleActionsAllowed, m.id, m.logo) { mutableStateOf(m.logo) }
    LaunchedEffect(titleActionsAllowed, m.id, m.logo) {
        if (titleActionsAllowed) resolvedLogo = PosterArtwork.resolvedLogo(m.id, m.type.id, m.logo)
    }
    val logo = detailLogoUrl(resolvedLogo, logoFailed)
    if (logo != null) {
        AsyncImage(
            model = logo,
            contentDescription = m.name.displayLabel(),
            contentScale = ContentScale.Fit,
            onError = { logoFailed = true },
            modifier = Modifier.widthIn(max = 320.dp).fillMaxWidth().height(110.dp).semantics { heading() },
        )
    } else {
        Text(
            text = m.name.displayLabel(),
            modifier = Modifier.semantics { heading() },
            style = VortXTheme.type.hero,
            color = Color.White,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

internal fun detailLogoUrl(raw: String?, failed: Boolean): String? =
    raw?.trim()?.takeIf { it.isNotEmpty() && !failed }

/// The hero banner's height for a given measured [width]: the true 16:9-of-width height, clamped to
/// the 260dp cap -- computed directly instead of via `.heightIn(max = …).aspectRatio(…)`, whose
/// constraint solver cannot satisfy a FIXED width (`fillMaxWidth()`) together with a capped height
/// once the aspect-correct height would exceed that cap (see [Backdrop]'s doc comment for the full
/// root-cause trace). A plain arithmetic min() has no such failure mode at any width.
private fun heroHeight(width: Dp): Dp = minOf(width * 9f / 16f, 260.dp)

/// rating · year · runtime · genres, the same one-line metadata strip as tvOS `metaRow`.
@Composable
private fun MetaRow(m: MetaDetail, imdb: Double?) {
    Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        imdb?.let { rating ->
            Row(
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    VortXIcons.starFill,
                    contentDescription = null,
                    tint = VortXTheme.colors.accentBright,
                    modifier = Modifier.size(14.dp),
                )
                MetaText(RatingsFormat.imdb(rating))
            }
        }
        m.releaseInfo?.let { MetaText(it) }
        m.runtime?.let { MetaText(it) }
        if (m.genres.isNotEmpty()) {
            MetaText(m.genres.take(3).joinToString(" · "))
        }
    }
}

@Composable
private fun MetaText(text: String) {
    Text(text = text.displayLabel(), style = VortXTheme.type.label.copy(color = Color.White.copy(alpha = 0.82f)))
}

/// Secondary scores use the same token order and scales as the card badges.
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun RatingsTokenStrip(ratings: MdbListRatings, modifier: Modifier = Modifier) {
    val tokens = RatingsFormat.tokens(ratings)
    if (tokens.isEmpty()) return
    // Every provider's score can outgrow a phone's width, so the strip wraps onto a second line.
    FlowRow(
        modifier = modifier,
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        tokens.forEach { token ->
            RatingScore(
                token,
                textSize = 13,
                modifier = Modifier.semantics(mergeDescendants = true) {
                    contentDescription = "${token.label} ${token.value}"
                },
            )
        }
    }
}

/// The hero-actions cluster (DESIGN-SYSTEM.md §4 Detail): the ONE gold Watch/Resume [PrimaryButton] +
/// a Sources chip (toggles the raw per-add-on list below, unranked) + a Library chip
/// reflecting the engine's saved state. For a series the button label/target follows
/// [primaryEpisode] (Resume S1 E3 vs Play S1 E1); the movie-level watched toggle rides the same
/// checkmark affordance the episode rows use, exposed here as a small icon on the Library chip's row.
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ActionsCluster(
    m: MetaDetail,
    titleActionsAllowed: Boolean,
    primaryEpisode: Pair<Episode, Boolean>?,
    selectedEpisodeId: String?,
    trackerCurrent: () -> Boolean,
    comments: @Composable () -> Unit,
    watchEnabled: Boolean,
    resolving: Boolean,
    stopWaiting: (() -> Unit)?,
    sourcesOpen: Boolean,
    hasServerCopies: Boolean,
    launchPlayerChoices: List<PlayerLaunchChoice>,
    launchEnginePreference: PlayerEngineRouter.Override,
    onSelectLaunchEngine: (PlayerEngineRouter.Override) -> Unit,
    onWatch: () -> Unit,
    watchFocus: FocusRequester,
    onPrivatePlay: (() -> Unit)?,
    onPlayDownloaded: (() -> Unit)?,
    playFromStartEnabled: Boolean,
    onPlayFromStart: () -> Unit,
    onToggleSources: () -> Unit,
    onToggleLibrary: (MetaDetail, com.vortx.android.integrations.TrackerLibraryChoice?) -> Unit,
    watchlisted: Boolean,
    onToggleWatchlist: () -> Unit,
    onToggleWatched: () -> Unit,
    hasTrailer: Boolean,
    onTrailer: () -> Unit,
    trailerLanguageChips: List<Pair<String, String>>,
    onTrailerLanguage: (String) -> Unit,
) {
    val watchLabel = when {
        stopWaiting != null -> "Preparing Usenet…"
        resolving -> "Starting…"
        primaryEpisode != null -> {
            val (video, isResume) = primaryEpisode
            val prefix = if (isResume) "Resume" else "Play"
            val code = if (video.season > 0) "S${video.season} E${video.episode}" else "Episode ${video.episode}"
            "$prefix $code"
        }
        else -> "Watch"
    }
    val inLibrary = m.libraryItem?.savedToLibrary == true
    val isWatched = m.libraryItem?.isWatched == true

    Column(
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        // Tablet: Trailer sits beside Play at the same height (the approved detail design); a phone keeps
        // Play on its own and Trailer in the chip row.
        val trailerBesidePlay = hasTrailer && LocalConfiguration.current.screenWidthDp >= 600
        Row(
            modifier = Modifier.height(IntrinsicSize.Min),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            PrimaryButton(
                text = watchLabel,
                modifier = Modifier.focusRequester(watchFocus),
                onClick = onWatch,
                enabled = watchEnabled,
                loading = resolving,
                leadingIcon = if (!resolving) VortXIcons.playFill else null,
            )
            if (trailerBesidePlay) TrailerHeroButton(onClick = onTrailer, modifier = Modifier.fillMaxHeight())
        }
        // Keep Watch in its own full-width CTA row.  Secondary controls use a wrapping flow so a narrow
        // phone never compresses labels into a clipped horizontal strip or creates a second scroll surface.
        FlowRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            if (stopWaiting != null) {
                Chip(label = "Stop waiting", stateDescription = "Preparing Usenet", selected = false, onClick = stopWaiting)
            }
            DetailPlayerChoiceChip(
                choices = launchPlayerChoices,
                selected = launchEnginePreference,
                onSelect = onSelectLaunchEngine,
            )
            if (onPrivatePlay != null && (m.type == MediaType.MOVIE || m.type == MediaType.SERIES)) {
                PrivatePlaybackAction(tv = false, enabled = !resolving, onClick = onPrivatePlay)
            }
            onPlayDownloaded?.let { Chip(label = "Play Downloaded", selected = false, leadingIcon = VortXIcons.playFill, onClick = it) }
            if (titleActionsAllowed) com.vortx.android.ui.components.TrackerLibraryAction(
                m, inLibrary, tv = false, onToggle = onToggleLibrary, current = trackerCurrent,
            )
            if (titleActionsAllowed && WatchlistStore.isSafeId(m.id)) {
                Chip(
                    label = if (watchlisted) "In Watchlist" else "Watchlist",
                    selected = watchlisted,
                    leadingIcon = VortXIcons.starFill,
                    onClick = onToggleWatchlist,
                )
            }
            Chip(
                label = if (!sourcesOpen && hasServerCopies) "Sources · Server copies" else "Sources",
                idleAlpha = VortXGlass.sourceFillAlpha,
                selected = sourcesOpen,
                leadingIcon = VortXIcons.listBullet,
                onClick = onToggleSources,
            )
            // DET-14: a secondary "Play from start" beside the primary Resume, shown only when a saved
            // resume position exists. Plays the SAME best stream from 0:00 without clearing the stored
            // resume point (the primary Resume still seeks there). Hidden for a fresh title and while a
            // resolve is in flight, so it can never be a dead press.
            if (playFromStartEnabled) {
                Chip(
                    label = "Play from start",
                    selected = false,
                    leadingIcon = VortXIcons.playFill,
                    onClick = onPlayFromStart,
                )
            }
            // Manual YouTube and direct trailers share the same player handoff.
            if (hasTrailer && !trailerBesidePlay) {
                Chip(
                    label = "Trailer",
                    selected = false,
                    leadingIcon = VortXIcons.clapperboard,
                    onClick = onTrailer,
                )
            }
            if (titleActionsAllowed) TraktManualCheckInAction(
                detail = m,
                primaryEpisode = if (selectedEpisodeId == null) primaryEpisode?.first
                    else m.videos.singleOrNull { it.id == selectedEpisodeId },
                resolving = resolving, tv = false, routeCurrent = trackerCurrent,
            )
            if (titleActionsAllowed) TraktRatingAction(detail = m, resolving = resolving, tv = false, selected = selectedEpisodeId,
                routeCurrent = trackerCurrent)
            comments()
            // Movie-level watched toggle (a series marks watched per-episode/season via the
            // SeasonSelector's chips instead, since there's no single "the" episode here).
            if (titleActionsAllowed && m.videos.isEmpty() && !m.hasEpisodeChoices) {
                Chip(
                    label = if (isWatched) "Watched" else "Mark Watched",
                    selected = isWatched,
                    leadingIcon = VortXIcons.checkmarkCircle,
                    onClick = onToggleWatched,
                )
            }
        }
        if (!titleActionsAllowed) Text(stringResource(R.string.live_vod_playback_note), style = VortXTheme.type.label)
        if (trailerLanguageChips.isNotEmpty()) {
            // WHY audit 04.2: unlike Apple's display-only availability pills, these trailer dub chips replay
            // the same YouTube id immediately with the tapped language forced through TrailerCoordinator.
            Text(
                text = stringResource(R.string.trailer_languages_heading),
                style = VortXTheme.type.eyebrow.copy(color = VortXTheme.colors.textTertiary),
            )
            LazyRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                items(trailerLanguageChips, key = { it.first }) { (code, label) ->
                    Chip(
                        label = label,
                        selected = false,
                        enabled = !resolving,
                        onClick = { onTrailerLanguage(code) },
                    )
                }
            }
        }
    }
}

/** Phone/touch player picker. The menu reads the flavor-filtered policy, so Play never names an absent mpv. */
@Composable
private fun DetailPlayerChoiceChip(
    choices: List<PlayerLaunchChoice>,
    selected: PlayerEngineRouter.Override,
    onSelect: (PlayerEngineRouter.Override) -> Unit,
) {
    var menuOpen by remember { mutableStateOf(false) }
    val current = choices.firstOrNull { it.preference == selected } ?: choices.first()
    Box {
        Chip(
            label = "Player · ${current.label}",
            idleAlpha = VortXGlass.sourceFillAlpha,
            selected = selected != PlayerEngineRouter.Override.AUTO,
            leadingIcon = VortXIcons.playRectangle,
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

/// DET share overflow: a top-right glass disc (matching the [BackChip] glass) whose menu hosts Share -- the
/// title's IMDb URL (or its name when there is no imdb id), via the platform share sheet, fail-soft when no
/// activity can handle it. Mirrors Apple's hero overflow chrome (share lives here, not as a hero chip).
@Composable
private fun DetailOverflowChip(onShare: () -> Unit, modifier: Modifier = Modifier) {
    var menuOpen by remember { mutableStateOf(false) }
    Box(
        modifier = modifier
            .windowInsetsPadding(WindowInsets.statusBars)
            .padding(VortXTheme.spacing.md)
            .vortxGlass(
                shape = VortXShapes.chip,
                fill = VortXTheme.colors.artworkFill(VortXGlass.navigationFillAlpha),
                highlight = 0.35f,
                shadow = VortXGlass.Shadow.pill,
            ),
    ) {
        IconButton(onClick = { menuOpen = true }) {
            Icon(VortXIcons.moreHoriz, contentDescription = "More", tint = Color.White)
        }
        GlassDropdownMenu(expanded = menuOpen, onDismissRequest = { menuOpen = false }) {
            DropdownMenuItem(
                text = { Text("Share") },
                onClick = { menuOpen = false; onShare() },
            )
        }
    }
}

/// A compact fact line under the hero ratings (DET financials / release dates), tertiary tone so it reads as
/// supporting metadata, at the standard screen edge inset.
@Composable
private fun DetailFactLine(text: String) {
    Text(
        text = text,
        style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
    )
}

/// Live content (a channel / TV type) has no TMDB recommendations or watch providers, so the DET-3
/// More Like This and DET-6 Where to Watch rails are gated off it, mirroring Apple's `LiveTypes` guard.
private fun isLiveType(type: MediaType): Boolean = type == MediaType.CHANNEL || type == MediaType.TV

/// Cast & Crew (DESIGN-SYSTEM.md §4 Detail "credits"), ported from the Apple detail views' cast rail:
/// when TMDB credits resolved ([castMembers] non-empty), the cast shows as a horizontal rail of
/// headshot tiles that tap through to the Person page (real person id only); otherwise it falls back to
/// the engine's plain categorized-`links` cast names (no extra call, no headshots), exactly like the
/// Apple `railCastMembers` fallback. Director / Writer stay plain credit lines either way.
@Composable
private fun CreditsSection(
    m: MetaDetail,
    castMembers: List<CastMember>,
    onPersonTap: (PersonSeed) -> Unit,
) {
    // DET-13: a chevron disclosure on the Cast & Crew header, defaulting to expanded (Apple's default),
    // remembered per title so re-opening the same title keeps its fold state within the session.
    var expanded by remember(m.id) { mutableStateOf(DETAIL_CREDITS_DEFAULT_EXPANDED) }
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clickable { expanded = toggledDetailCredits(expanded) }
                .padding(horizontal = VortXTheme.spacing.edge),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(text = "Cast & Crew", style = VortXTheme.type.sectionTitle)
            Icon(
                imageVector = if (expanded) VortXIcons.chevronUp else VortXIcons.chevronDown,
                contentDescription = if (expanded) "Collapse cast and crew" else "Expand cast and crew",
                tint = VortXTheme.colors.textTertiary,
            )
        }
        if (expanded) {
            val railMembers = m.displayCast(castMembers)
            if (railMembers.isNotEmpty()) {
                CastRail(members = railMembers, onPersonTap = onPersonTap)
            }
            m.directors.takeIf { it.isNotEmpty() }?.let { CreditLine("Director", it) }
            m.writers.takeIf { it.isNotEmpty() }?.let { CreditLine("Writer", it) }
        }
    }
}

internal const val DETAIL_CREDITS_DEFAULT_EXPANDED = true

internal fun toggledDetailCredits(expanded: Boolean): Boolean = !expanded

/// The horizontal full-cast rail: one [CastTile] per member, scrolling edge-to-edge (its own leading/
/// trailing inset rather than a padded parent) so tiles slide under the screen edge like the hub rails.
@Composable
internal fun CastRail(members: List<CastMember>, onPersonTap: (PersonSeed) -> Unit) {
    LazyRow(
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
    ) {
        // No item key: TMDB cast ids are effectively unique here, but keying by a possibly-repeated id
        // risks the duplicate-key crash the grid screens guard against, and this list is static per title.
        items(members) { member ->
            CastTile(
                member = member,
                // Only a real TMDB person id opens the Person page; a name-only entry stays a plain tile.
                onTap = if (member.isTappable) {
                    { onPersonTap(PersonSeed(member.id, member.name, member.profileUrl)) }
                } else {
                    null
                },
            )
        }
    }
}

/// One cast entry: a circular headshot (initials-disc fallback), the actor name, and the character
/// beneath -- mirroring the Apple `castMemberTile`. Clickable only when [onTap] is non-null.
@Composable
private fun CastTile(member: CastMember, onTap: (() -> Unit)?) {
    Column(
        modifier = Modifier
            .width(84.dp)
            .then(if (onTap != null) Modifier.clickable(onClick = onTap) else Modifier),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Box(
            modifier = Modifier
                .size(72.dp)
                .clip(CircleShape)
                .background(VortXTheme.colors.surface2),
            contentAlignment = Alignment.Center,
        ) {
            if (member.profileUrl.isNullOrBlank()) {
                Text(
                    text = castInitials(member.name.displayLabel().forSpeech()),
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                )
            } else {
                AsyncImage(
                    model = member.profileUrl,
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }
        Text(
            text = member.name.displayLabel(),
            style = VortXTheme.type.label,
            textAlign = TextAlign.Center,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
        member.character?.let {
            Text(
                text = it.displayLabel(),
                style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                textAlign = TextAlign.Center,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

private fun castInitials(name: String): String =
    name.split(" ").filter { it.isNotBlank() }.take(2)
        .mapNotNull { it.firstOrNull()?.uppercase() }.joinToString("")

@Composable
private fun CreditLine(role: String, names: List<String>) {
    Text(
        text = "$role: ${names.take(6).joinToString(", ") { it.displayLabel() }}",
        style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
        maxLines = 2,
        overflow = TextOverflow.Ellipsis,
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge),
    )
}

/// DET-3 "More Like This": a horizontal rail of related-title poster tiles (TMDB recommendations off the
/// keyless edge), each opening the nested detail overlay via [onOpen]. Mirrors the Apple detail view's
/// `moreLikeThisSection`; the caller already dropped an empty list, so this always has tiles to show.
@Composable
private fun SimilarRail(
    type: MediaType, titles: List<MetaItem>, onOpen: (MetaItem) -> Unit, heading: String? = null,
    recommendations: com.vortx.android.ui.components.RecommendationEdits? = null,
) {
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        Column(modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge)) {
            Text(
                text = (if (heading != null) "Relations" else if (type == MediaType.SERIES) "Similar Series" else "Similar Movies").uppercase(),
                style = VortXTheme.type.eyebrow,
            )
            Text(text = heading ?: "More Like This", style = VortXTheme.type.sectionTitle)
        }
        RelatedPages(titles, tv = false, Modifier.padding(horizontal = VortXTheme.spacing.edge)) { rows ->
            LazyRow(
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
            ) {
                // No item key: TMDB ids are effectively unique here, but keying by a possibly-repeated id
                // risks the duplicate-key crash the grid screens guard against, and this list is static.
                items(rows) { item ->
                    com.vortx.android.ui.components.RecommendationPoster(item, recommendations, Modifier.width(120.dp)) {
                        PosterCard(
                            menuItem = item,
                            menu = PosterCardMenu.TRAILER_ONLY,
                            title = item.name,
                            subtitle = cinemaCardFacts(item),
                            onClick = { onOpen(item) },
                            modifier = Modifier.width(120.dp),
                            cinema = true,
                            art = { PosterArt(item.poster, item.name, id = item.id, type = item.type.id, fallbackIMDb = item.imdbRating) },
                        )
                    }
                }
            }
        }
    }
}

/// DET franchise/collection rail (MOVIES ONLY): the TMDB collection this movie belongs to, in release
/// order, reusing the [SimilarRail] poster-tile idiom. The header frames "Part of the <X> Collection"
/// ([CollectionClient.collectionRowTitle]); each tile opens the nested detail overlay via [onOpen] (the same
/// tmdb->tt resolve the More-Like-This rail uses). The caller already hid a single-part collection.
@Composable
internal fun CollectionRail(collection: CollectionClient.MovieCollection, onOpen: (MetaItem) -> Unit, filmPosition: Int? = null) {
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        if (filmPosition == null) Column(modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge)) {
            Text(text = "Collection".uppercase(), style = VortXTheme.type.eyebrow)
            Text(
                text = CollectionClient.collectionRowTitle(collection.name).displayLabel(),
                style = VortXTheme.type.sectionTitle,
            )
        }
        LazyRow(
            state = androidx.compose.foundation.lazy.rememberLazyListState(filmPosition ?: 0),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
        ) {
            // No item key: tmdb ids are effectively unique here, but keying by a possibly-repeated id risks
            // the duplicate-key crash the grid screens guard against, and this list is static per title.
            items(collection.parts) { item ->
                PosterCard(
                    menuItem = item,
                    menu = PosterCardMenu.TRAILER_ONLY,
                    title = if (item.watched) "✓ " + item.name else item.name,
                    subtitle = cinemaCardFacts(item),
                    onClick = { onOpen(item) },
                    modifier = Modifier.width(120.dp),
                    cinema = true,
                    art = { PosterArt(item.poster, item.name, id = item.id, type = item.type.id, fallbackIMDb = item.imdbRating) },
                )
            }
        }
    }
}

/// DET-6 "Where to Watch": a horizontal rail of legal region streaming providers (TMDB watch/providers off
/// the keyless edge). Each dark brand mark sits on a warm near-white plate so it stays legible on the app's
/// dark chrome, mirroring the Apple `whereToWatchSection` plate treatment. When the region's JustWatch page
/// link is present, the header is tappable and opens it via [onOpenLink]. The caller already dropped an empty
/// result, so this always has providers to show.
@Composable
private fun WhereToWatchRail(availability: WatchAvailability, onOpenLink: (String) -> Unit) {
    val link = availability.link
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .then(if (link != null) Modifier.clickable { onOpenLink(link) } else Modifier)
                .padding(horizontal = VortXTheme.spacing.edge),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(text = "Where to Watch", style = VortXTheme.type.sectionTitle)
            // The JustWatch deep link (parsed off the region bucket) opens the full options page.
            if (link != null) {
                Icon(
                    imageVector = VortXIcons.link,
                    contentDescription = "Open on JustWatch",
                    tint = VortXTheme.colors.textTertiary,
                    modifier = Modifier.size(16.dp),
                )
            }
        }
        LazyRow(
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
        ) {
            items(availability.providers) { provider ->
                Column(
                    modifier = Modifier.width(64.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Box(
                        modifier = Modifier
                            .size(48.dp)
                            .clip(VortXShapes.control)
                            .background(WATCH_PROVIDER_PLATE),
                        contentAlignment = Alignment.Center,
                    ) {
                        if (!provider.logoUrl.isNullOrBlank()) {
                            AsyncImage(
                                model = provider.logoUrl,
                                contentDescription = null,
                                contentScale = ContentScale.Fit,
                                modifier = Modifier.fillMaxSize().padding(6.dp),
                            )
                        } else {
                            Text(
                                text = castInitials(provider.name),
                                style = VortXTheme.type.label.copy(color = Color(0xFF1A1712)),
                            )
                        }
                    }
                    Text(
                        text = provider.name.displayLabel(),
                        style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                        textAlign = TextAlign.Center,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        }
    }
}

/// The warm near-white plate behind a Where-to-Watch provider mark: TMDB provider logos are dark /
/// brand-hued app icons that read as "very dark" on the app's dark chrome, so each sits on a light plate
/// to stay legible and whole, the Android analogue of Apple's `BundledLogo.plateFill`.
private val WATCH_PROVIDER_PLATE = Color(0xFFF3F0EA)

/// Season chips (DESIGN-SYSTEM.md §4 "season selector"): always rendered even for a single season, the
/// only home of the bulk mark-watched menu (long-press a chip, or the trailing "…" chip), mirroring
/// tvOS `CoreSeasonedEpisodes`'s season row.
@Composable
private fun SeasonSelector(
    detail: MetaDetail,
    wide: Boolean,
    titleActionsAllowed: Boolean,
    selectedSeason: Int,
    onSelectSeason: (Int) -> Unit,
    onMarkSeasonWatched: (Int, Boolean) -> Unit,
    onMarkSeriesWatched: (Boolean) -> Unit,
) {
    val seasons = detail.videos.map { it.season }.distinct().sorted()
    var menuSeason by remember { mutableStateOf<Int?>(null) }
    val episodeCount = detail.videos.count { it.season == selectedSeason }

    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        Column(modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge)) {
            Text(text = "Episodes".uppercase(), style = VortXTheme.type.eyebrow)
            Text(
                text = "$episodeCount episode${if (episodeCount == 1) "" else "s"}",
                style = VortXTheme.type.sectionTitle,
            )
        }
        if (wide && titleActionsAllowed) {
            SeasonPosterStrip(detail, seasons, selectedSeason, onSelectSeason, onMarkSeasonWatched, onMarkSeriesWatched)
            return@Column
        }
        LazyRow(
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
        ) {
            items(seasons, key = { it }) { season ->
                Box {
                    Chip(
                        label = seasonLabel(season),
                        selected = season == selectedSeason,
                        onClick = { onSelectSeason(season) },
                        onLongClick = if (titleActionsAllowed) ({ menuSeason = season }) else null,
                    )
                    if (titleActionsAllowed) SeasonMenu(
                        expanded = menuSeason == season,
                        onDismiss = { menuSeason = null },
                        seasonLabel = seasonLabel(season),
                        onMarkSeasonWatched = { onMarkSeasonWatched(season, it) },
                        onMarkSeriesWatched = onMarkSeriesWatched,
                    )
                }
            }
            if (titleActionsAllowed) item {
                Box {
                    Chip(
                        label = "",
                        selected = false,
                        leadingIcon = VortXIcons.moreHoriz,
                        onClick = { menuSeason = MENU_ALL_SEASONS },
                    )
                    SeasonMenu(
                        expanded = menuSeason == MENU_ALL_SEASONS,
                        onDismiss = { menuSeason = null },
                        seasonLabel = seasonLabel(selectedSeason),
                        onMarkSeasonWatched = { onMarkSeasonWatched(selectedSeason, it) },
                        onMarkSeriesWatched = onMarkSeriesWatched,
                    )
                }
            }
        }
    }
}

/// Tablet season selector: each season as its own poster (the series poster stands in, numbered, where TMDB
/// has none), the current one ringed in the accent and a check on a fully watched season. Long-press keeps
/// the watched menu the phone's season chips carry. Mirrors Apple `seasonPosterStrip` on iPad and Mac.
@Composable
private fun SeasonPosterStrip(
    detail: MetaDetail,
    seasons: List<Int>,
    selectedSeason: Int,
    onSelectSeason: (Int) -> Unit,
    onMarkSeasonWatched: (Int, Boolean) -> Unit,
    onMarkSeriesWatched: (Boolean) -> Unit,
) {
    val posters by produceState(emptyMap<Int, String>(), detail.id) {
        value = runCatching { TMDBPersonClient.seasonPosters(detail.id) }.getOrDefault(emptyMap())
    }
    var menuSeason by remember { mutableStateOf<Int?>(null) }
    LazyRow(
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.xs),
    ) {
        items(seasons, key = { it }) { season ->
            val episodes = detail.videos.filter { it.season == season }
            Box {
                SeasonPosterTile(
                    label = seasonLabel(season),
                    badge = if (season == 0) "SP" else "$season",
                    poster = posters[season],
                    fallback = detail.poster,
                    selected = season == selectedSeason,
                    complete = episodes.isNotEmpty() && episodes.all { it.id in detail.watchedVideoIds },
                    onClick = { onSelectSeason(season) },
                    onLongClick = { menuSeason = season },
                )
                SeasonMenu(
                    expanded = menuSeason == season,
                    onDismiss = { menuSeason = null },
                    seasonLabel = seasonLabel(season),
                    onMarkSeasonWatched = { onMarkSeasonWatched(season, it) },
                    onMarkSeriesWatched = onMarkSeriesWatched,
                )
            }
        }
    }
}

private val SEASON_POSTER_WIDTH = 88.dp

@Composable
private fun SeasonPosterTile(
    label: String,
    badge: String,
    poster: String?,
    fallback: String?,
    selected: Boolean,
    complete: Boolean,
    onClick: () -> Unit,
    onLongClick: () -> Unit,
) {
    val colors = VortXTheme.colors
    Column(
        modifier = Modifier
            .width(SEASON_POSTER_WIDTH)
            .combinedClickable(role = Role.Button, onClick = onClick, onLongClick = onLongClick)
            .semantics { this.selected = selected },
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Box(
            modifier = Modifier
                .width(SEASON_POSTER_WIDTH)
                .aspectRatio(2f / 3f)
                .graphicsLayer { alpha = if (selected) 1f else 0.72f }
                .clip(VortXShapes.chip)
                .border(
                    BorderStroke(if (selected) 2.5.dp else 1.dp, if (selected) colors.accent else colors.textPrimary.copy(alpha = 0.08f)),
                    VortXShapes.chip,
                )
                .background(colors.hairline),
        ) {
            AsyncImage(
                model = poster ?: fallback,
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )
            // The series poster is standing in: name the season on the art so the tiles differ.
            if (poster == null) {
                Text(
                    text = badge,
                    style = VortXTheme.type.sectionTitle,
                    fontWeight = FontWeight.Black,
                    color = Color.White,
                    modifier = Modifier
                        .align(Alignment.BottomStart)
                        .fillMaxWidth()
                        .background(Brush.verticalGradient(listOf(Color.Transparent, Color.Black.copy(alpha = 0.75f))))
                        .padding(VortXTheme.spacing.sm),
                )
            }
            if (complete) {
                Icon(
                    imageVector = VortXIcons.checkmarkCircle,
                    contentDescription = null,
                    tint = colors.accent,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(6.dp)
                        .size(20.dp)
                        .background(colors.control, CircleShape),
                )
            }
        }
        Text(
            text = label,
            style = VortXTheme.type.label,
            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
            color = if (selected) colors.textPrimary else colors.textSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

private data class SourceAddonEntry(val id: String?, val label: String, val count: Int)

/// Meta-embedded and stream-resource groups from one exact configuration share a tab. Display names
/// are labels only: independently configured transports with equal names remain separate entries.
private fun sourceAddonEntries(groups: List<StreamGroup>): List<SourceAddonEntry> =
    listOf(SourceAddonEntry(null, "All", groups.sumOf { it.streams.size })) + groups
        .groupBy { it.sourceInstanceId }
        .map { (id, same) -> SourceAddonEntry(id, same.first().addon, same.sumOf { it.streams.size }) }

private fun sourceGroupsMatchingInstance(groups: List<StreamGroup>, id: String?): List<StreamGroup> =
    groups.filter { id == null || it.sourceInstanceId == id }

private fun sourceRowMenuIdentity(group: StreamGroup, source: StreamSource): Pair<String, String> =
    group.sourceInstanceId to source.id

/// Add-on names as the source navigation: two-line accent tabs ("All" first, then each add-on in the incoming
/// order) with ‹ › buttons that step the row three names at a time, since a mouse or a keyboard cannot swipe
/// it the way a finger or trackpad can. Mirrors Apple `sourceAddonTabs`.
@Composable
private fun SourceAddonStrip(
    entries: List<SourceAddonEntry>,
    selected: String?,
    onSelect: (String?) -> Unit,
) {
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()
    val selectedIndex = entries.indexOfFirst { it.id == selected }.coerceAtLeast(0)
    LaunchedEffect(selectedIndex) {
        val visible = listState.layoutInfo.visibleItemsInfo
        if (visible.none { it.index == selectedIndex }) listState.animateScrollToItem(selectedIndex)
    }
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        SourceAddonStepButton(forward = false, enabled = listState.canScrollBackward) {
            scope.launch { listState.animateScrollToItem((listState.firstVisibleItemIndex - ADDON_STRIP_STEP).coerceAtLeast(0)) }
        }
        LazyRow(
            state = listState,
            modifier = Modifier.weight(1f),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            // All has its own key; exact configured identities survive reorder and same-name labels.
            itemsIndexed(entries, key = { _, entry -> entry.id?.let { "instance:$it" } ?: "all" }) { _, entry ->
                SourceAddonTab(title = entry.label, count = entry.count, selected = entry.id == selected) { onSelect(entry.id) }
            }
        }
        SourceAddonStepButton(forward = true, enabled = listState.canScrollForward) {
            scope.launch {
                listState.animateScrollToItem((listState.firstVisibleItemIndex + ADDON_STRIP_STEP).coerceAtMost(entries.lastIndex))
            }
        }
    }
}

/// How many add-on names one ‹ › press moves the strip by.
private const val ADDON_STRIP_STEP = 3

@Composable
private fun SourceAddonTab(title: String, count: Int, selected: Boolean, onClick: () -> Unit) {
    val colors = VortXTheme.colors
    val tone = if (selected) colors.glassAction(VortXGlass.chipSelectedAlpha).ink else colors.textPrimary
    val name = title.displayLabel()
    val sources = "$count source${if (count == 1) "" else "s"}"
    Column(
        modifier = Modifier
            .widthIn(min = 104.dp, max = 280.dp)
            .vortxGlassChip(selected = selected, idleAlpha = VortXGlass.sourceFillAlpha)
            .clickable(role = Role.Button, onClickLabel = stringResource(R.string.addon_show_sources, name), onClick = onClick)
            .semantics { this.selected = selected }
            .padding(horizontal = VortXTheme.spacing.md, vertical = VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Text(text = name.uppercase(), style = VortXTheme.type.eyebrow, color = tone, maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(text = sources, style = VortXTheme.type.eyebrow, color = tone, maxLines = 1)
    }
}

@Composable
private fun SourceAddonStepButton(forward: Boolean, enabled: Boolean, onClick: () -> Unit) {
    val colors = VortXTheme.colors
    IconButton(onClick = onClick, enabled = enabled, modifier = Modifier.size(48.dp)) {
        Box(
            modifier = Modifier.size(34.dp).vortxGlassChip(selected = false, idleAlpha = VortXGlass.sourceFillAlpha),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = if (forward) VortXIcons.chevronRight else VortXIcons.chevronLeft,
                contentDescription = if (forward) "Scroll add-ons forward" else "Scroll add-ons back",
                tint = if (enabled) colors.textPrimary else colors.textTertiary,
            )
        }
    }
}

/// Sentinel for the trailing "…" chip's own menu instance (distinct from any real season number).
private const val MENU_ALL_SEASONS = Int.MIN_VALUE

private fun seasonLabel(season: Int): String = if (season == 0) "Specials" else "Season $season"

/// The bulk mark-watched menu shared by a season chip's long-press and the trailing "…" chip
/// (DESIGN-SYSTEM.md §4 Detail "per-season and whole-series watched controls in a long-press menu on
/// season chips AND a visible … menu"). Four actions: this season watched/unwatched, whole series
/// watched/unwatched.
@Composable
private fun SeasonMenu(
    expanded: Boolean,
    onDismiss: () -> Unit,
    seasonLabel: String,
    onMarkSeasonWatched: (Boolean) -> Unit,
    onMarkSeriesWatched: (Boolean) -> Unit,
) {
    GlassDropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        DropdownMenuItem(text = { Text("Mark $seasonLabel watched") }, onClick = { onMarkSeasonWatched(true); onDismiss() })
        DropdownMenuItem(text = { Text("Mark $seasonLabel unwatched") }, onClick = { onMarkSeasonWatched(false); onDismiss() })
        DropdownMenuItem(text = { Text("Mark whole series watched") }, onClick = { onMarkSeriesWatched(true); onDismiss() })
        DropdownMenuItem(text = { Text("Mark whole series unwatched") }, onClick = { onMarkSeriesWatched(false); onDismiss() })
    }
}

/// [EpisodeRow]'s `thumb` slot for a real episode: a Coil [AsyncImage] of the video's thumbnail, falling
/// back to the default placeholder -- the same slot-fill pattern as [com.vortx.android.ui.components.PosterArt].
/// While veiled, only series artwork can mount. Older devices may not support blur.
@Composable
private fun EpisodeThumb(episode: Episode, veiled: Boolean = false, fallbackUrls: List<String?> = emptyList()) {
    Box(modifier = Modifier.fillMaxSize()) {
        val artModifier = if (veiled) Modifier.fillMaxSize().blur(14.dp) else Modifier.fillMaxSize()
        FallbackArtwork(
            urls = if (veiled) fallbackUrls else listOf(episode.thumbnail) + fallbackUrls,
            contentDescription = episode.title.takeUnless { veiled }?.displayLabel(),
            modifier = artModifier,
            placeholder = { DefaultEpisodeThumb() },
        )
        if (veiled) {
            Box(
                modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.35f)),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = VortXIcons.eyeSlash,
                    contentDescription = "Spoiler hidden",
                    tint = Color.White.copy(alpha = 0.9f),
                    modifier = Modifier.size(22.dp),
                )
            }
        }
    }
}

/// 0f..1f in-progress fraction for one episode, from the library item's saved position when it matches
/// this video (the same match rule as tvOS `episodeProgress`); null (no stripe) otherwise, including
/// for an already-watched episode (its dim + check communicate state, not a stripe).
private fun episodeProgress(episode: Episode, detail: MetaDetail): Float? {
    val lib = detail.libraryItem ?: return null
    if (episode.id in detail.watchedVideoIds) return null
    if (lib.videoId != episode.id) return null
    return lib.progress
}

/// The local list order can change without modifying Watch or the Quality menu.
private val sourceSortOptions: List<Pair<String, String>> = listOf(
    "addon" to "Add-on",
    "best" to "Best",
    "size" to "Size",
    "seeders" to "Seeders",
)

/// The sources section: the assembled, ranked stream list. A header with the source count and the
/// sort chips, then one [SourceRow] per stream.
/// [resolving] dims the rows while a resolve is in flight, and [failure] surfaces a resolve error inline.
/// Long-pressing a row opens the pin menu (pin for this show/movie, pin everywhere, unpin), Apple's
/// `.contextMenu { pinMenu(...) }`; the row whose stream the effective [pin] floats to the top wears a
/// "Pinned" badge, computed with the SAME [SourcePinStore.matches] the ranker bonus uses.
@Composable
private fun SourcesSection(
    state: UiState<List<StreamGroup>>,
    watchChoice: StreamSource?,
    onFilterServerCopies: () -> Boolean,
    torrentLabel: (StreamSource) -> String?,
    libraryModel: DetailViewModel,
    onLibraryCheck: () -> Boolean,
    playedTracks: PlayedTracks?,
    onShortlistPlay: (ShortlistPick) -> Unit,
    releases: UsenetReleaseMemory.Snapshot,
    quickFilterScope: Any,
    animeAccess: AnimeReleaseAccess?,
    currentCacheRevision: Long,
    resolving: Boolean,
    failure: String?,
    downloadNotice: String?,
    sort: String,
    onSortChange: (String) -> Unit,
    audioLanguageHint: String?,
    onAudioLanguageHintChange: (String?) -> Unit,
    onRefresh: () -> Unit,
    pin: DetailViewModel.PinUi,
    entryNoun: String,
    onPin: (StreamSource, SourcePinScope) -> Unit,
    onUnpin: (SourcePinScope) -> Unit,
    onPlay: (StreamSource) -> Unit,
    onPlayWithEngine: (StreamSource, PlayerEngineRouter.Override) -> Unit,
    onDownload: ((StreamSource) -> Unit)?,
    torBoxWaits: TorBoxWaitRows = TorBoxWaitRows.NONE,
) {
    // DET-2 grouped/collapsible source list state: the per-add-on filter ("All" = null), the remembered
    // collapsed add-on set, the render window (grown by "Show more"), and the two-level Quality menu.
    var sourceFilter by remember { mutableStateOf<String?>(null) }
    var sourceJumpRevision by remember { mutableStateOf(0) }
    var serverOnly by remember(quickFilterScope) { mutableStateOf(false) }
    val allCollapsed = remember { mutableStateOf(emptySet<String>()) }
    val serverCollapsed = remember(quickFilterScope) { mutableStateOf(emptySet<String>()) }
    var collapsed by if (serverOnly) serverCollapsed else allCollapsed
    var qualityOpen by remember { mutableStateOf(false) }
    var qualityTier by remember { mutableStateOf<String?>(null) }
    var audioOpen by remember { mutableStateOf(false) }
    // Remember filters (Sources settings, Display): a new title or episode opens with this profile's last chips
    // when the setting is on. The search always starts empty and is never kept.
    val appContext = LocalContext.current.applicationContext
    val quickFilterMemory = remember(appContext) { SourceQuickFilterMemory(appContext) }
    var nzbOrder by remember(quickFilterScope) { mutableStateOf(NzbOrder.ORIGINAL) }
    var quickFilters by remember(quickFilterScope) { mutableStateOf(quickFilterMemory.restored()) }
    val clipboard = LocalClipboardManager.current
    // Compact source rows (SET-10, Apple `vortx.streams.compactLabels`). Read live off SharedPreferences so
    // returning from the Sources settings screen recomposes this and reflects the new density immediately;
    // NOT remembered, deliberately, exactly like the Settings summary rows do (OtherScreens.kt).
    val displayPrefs = SourcePreferencesStore(LocalContext.current.applicationContext)
    val shortlist = rememberShortlistProfile(libraryModel, playedTracks)
    val format = shortlist?.settings
    val compactRows = displayPrefs.compactStreamLabels || format?.compact == true
    Column(
        modifier = Modifier.padding(VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        when (state) {
            is UiState.Loading -> Text("Finding sources…", style = VortXTheme.type.sectionTitle)
            is UiState.Error -> {
                Text(state.message, style = VortXTheme.type.body)
                Chip(label = stringResource(R.string.source_guide_retry), selected = false, enabled = !resolving,
                    onClick = onRefresh)
            }
            is UiState.Success -> {
                val groups = state.data
                val anime = if (serverOnly) null else rememberAnimeReleasePicker(animeAccess, groups)
                val total = groups.sumOf { it.streams.size }
                val effectiveSourceFilter = sourceFilter?.takeIf { id -> groups.any { it.sourceInstanceId == id } }
                val filteredGroups = sourceGroupsMatchingInstance(groups, effectiveSourceFilter)
                val facetIndex = rememberSourceFilterSession(quickFilterScope, filteredGroups, currentCacheRevision)
                val guide = rememberSourceGuide(quickFilterScope, groups, libraryModel.manualSourcePreferences(),
                    currentCacheRevision, libraryModel.sourceObservations)
                val result = facetIndex.matchingGroups(quickFilters, currentCacheRevision).let { guide.matching(it) }
                val matches = result.orEmpty()
                val copies = remember(facetIndex, matches) { serverCopyGroups(matches).filter { it.streams.isNotEmpty() } }
                val serverCount = copies.sumOf { it.streams.size }
                val listed = if (serverOnly) copies else result
                val library = if (serverOnly) null else key(facetIndex) {
                    rememberLibrarySourceFilter(libraryModel, listed, currentCacheRevision, resolving)
                }
                val displayed = if (listed == null) emptyList() else library?.filter?.displayed(listed) ?: listed
                // Sorting owns no filter state. Keep the library check mounted while Best scores the feed.
                val ranked = if (sort == "best") rememberManualBest(quickFilterScope, groups,
                    libraryModel.manualSourcePreferences(), pin.resolved, releases) else groups
                val facetGroups = remember(sort, displayed, groups, ranked) {
                    when {
                        sort == "addon" -> SourceSortPolicy.addonGroups(displayed, groups)
                        ranked !== groups -> SourceSortPolicy.bestGroups(displayed, ranked)
                        else -> displayed
                    }
                }
                var renderLimit by remember(quickFilterScope, effectiveSourceFilter, quickFilters, serverOnly,
                    library?.filter?.isFiltering) { mutableStateOf(SOURCE_WINDOW_INITIAL) }
                var pinMenuFor by remember(quickFilterScope, listed, library, library?.filter?.isFiltering) {
                    mutableStateOf<SourceMenuTarget<Pair<String, String>>?>(null)
                }
                val facetCount = facetGroups.sumOf { it.streams.size }
                val sourceAnchors = remember(groups.map { it.sourceInstanceId }) {
                    groups.associate { it.sourceInstanceId to BringIntoViewRequester() }
                }
                // A selected add-on is an actual jump into its source section as well as the established
                // filter. The parent LazyColumn owns the scroll, and the incoming/user order is retained.
                val rowsReady by rememberUpdatedState(result != null)
                LaunchedEffect(effectiveSourceFilter, sourceJumpRevision) {
                    val id = effectiveSourceFilter ?: return@LaunchedEffect
                    // A typed query temporarily removes the section until the matching rows are mounted.
                    snapshotFlow { rowsReady }.first { it }
                    sourceAnchors[id]?.bringIntoView()
                }
                // Defer the full language scan until the menu or its selected label needs it.
                val availableAudioLanguages by remember(facetIndex) { lazy { detailAudioLanguageOptions(filteredGroups) } }
                // Header + the "Re-find" escape hatch: re-query the add-ons fresh so an expired/dead source
                // (or an empty result) is replaced. All the work lives in [DetailViewModel.refreshSources];
                // this only calls [onRefresh]. Disabled mid-resolve so a re-find can't race an in-flight play.
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(text = "Sources · $total · " + guide.providers(groups), style = VortXTheme.type.sectionTitle,
                        modifier = Modifier.weight(1f))
                    Chip(
                        label = "Re-find",
                        idleAlpha = VortXGlass.sourceFillAlpha,
                        selected = false,
                        enabled = !resolving,
                        leadingIcon = VortXIcons.refresh,
                        onClick = onRefresh,
                    )
                }
                if (serverOnly || serverCount > 0) {
                    Chip(
                        label = if (serverOnly) "Show all matches" else "Server copies · $serverCount",
                        selected = serverOnly,
                        idleAlpha = VortXGlass.sourceFillAlpha,
                        onClick = {
                            if (onFilterServerCopies()) {
                                serverOnly = !serverOnly
                                serverCollapsed.value = emptySet()
                                pinMenuFor = null
                                renderLimit = SOURCE_WINDOW_INITIAL
                            }
                        },
                    )
                }
                if (total > 0) {
                    // The add-on strip ("All" + one per group), only when there is more than one add-on to
                    // filter between (Apple's `sourceAddonTabs`, shown for groups.count > 1).
                    if (groups.size > 1) {
                        SourceAddonStrip(
                            entries = remember(groups, sort) {
                                sourceAddonEntries(if (sort == "addon") SourceSortPolicy.addonTabs(groups) else groups)
                            },
                            selected = effectiveSourceFilter,
                            onSelect = { id ->
                                if (id != null) {
                                    collapsed = collapsed - id
                                    sourceJumpRevision += 1
                                }
                                sourceFilter = id
                            },
                        )
                    }
                    // Search: every typed word must match the add-on, the release text or its parsed facts. It is a
                    // list filter like the chips below, so Reset list filters clears it too.
                    SourceSearchField(
                        query = quickFilters.search,
                        showExplanations = guide.showExplanations,
                        onChange = {
                            quickFilters = quickFilters.copy(search = it)
                            pinMenuFor = null
                            renderLimit = SOURCE_WINDOW_INITIAL
                        },
                        modifier = Modifier.fillMaxWidth(),
                    )
                    // Source sort + the two-level Quality menu + Copy all links, on one scrolling row.
                    Row(
                        modifier = Modifier.horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Chip(label = guide.button, selected = guide.compatibleOnly, idleAlpha = VortXGlass.sourceFillAlpha,
                            onClick = {
                                if (onFilterServerCopies()) {
                                    guide.toggle()
                                    pinMenuFor = null
                                    renderLimit = SOURCE_WINDOW_INITIAL
                                }
                            })
                        if (shortlist != null && playedTracks != null) SourceShortlistButton(
                            model = libraryModel, profile = shortlist, tracks = playedTracks, guide = guide,
                            groups = facetGroups, best = watchChoice, revision = currentCacheRevision,
                            tv = false, resolving = resolving, onManual = onLibraryCheck, onPlay = onShortlistPlay,
                        )
                        sourceSortOptions.forEach { (key, label) ->
                            Chip(
                                label = label,
                                selected = key == sort,
                                idleAlpha = VortXGlass.sourceFillAlpha,
                                onClick = { onSortChange(key) },
                            )
                        }
                        if (filteredGroups.hasDirectNzb()) NzbSortChip(false, nzbOrder) {
                            if (onFilterServerCopies()) nzbOrder = it
                        }
                        if (anime != null) Chip(
                            label = "Anime list", idleAlpha = VortXGlass.sourceFillAlpha,
                            selected = anime.matches != null, enabled = !resolving, onClick = anime.open,
                        )
                        // DET-2 two-level Quality menu: resolution tier (4K / 1080p / 720p / Others) then the
                        // flavour variants inside it (Dolby Vision · Remux, HDR · Atmos, …). A second nested
                        // DropdownMenu is the Compose idiom for the tvOS two-step quality dialog. Plays the
                        // chosen variant straight through [onPlay]. Hidden until at least one tier resolves.
                        // Quality choices are built from the active add-on filter, so a visible option always
                        // maps to a source the viewer can actually play in the selected provider scope.
                        val hasQualityOptions = remember(facetIndex) { StreamRanking.hasQualityOptions(filteredGroups) }
                        val tiers by remember(facetIndex) { lazy { StreamRanking.tiers(filteredGroups) } }
                        if (hasQualityOptions) {
                            Box {
                                Chip(
                                    label = "Quality",
                                    idleAlpha = VortXGlass.sourceFillAlpha,
                                    selected = qualityOpen,
                                    leadingIcon = VortXIcons.chevronUpDown,
                                    onClick = { qualityOpen = true; qualityTier = null },
                                )
                                GlassDropdownMenu(
                                    expanded = qualityOpen && qualityTier == null,
                                    onDismissRequest = { qualityOpen = false },
                                ) {
                                    tiers.forEach { tier ->
                                        DropdownMenuItem(
                                            text = { Text(tier) },
                                            onClick = { qualityTier = tier },
                                        )
                                    }
                                }
                                val activeTier = qualityTier
                                GlassDropdownMenu(
                                    expanded = qualityOpen && activeTier != null,
                                    onDismissRequest = { qualityOpen = false; qualityTier = null },
                                ) {
                                    DropdownMenuItem(
                                        text = { Text(stringResource(R.string.tv_debrid_action_back)) },
                                        onClick = { qualityTier = null },
                                    )
                                    if (activeTier != null) {
                                        StreamRanking.variantOptions(filteredGroups, activeTier).forEach { (label, source) ->
                                            DropdownMenuItem(
                                                text = { Text(label) },
                                                onClick = {
                                                    qualityOpen = false
                                                    qualityTier = null
                                                    onPlay(source)
                                                },
                                            )
                                        }
                                    }
                                }
                            }
                        }
                        // This is deliberately a session-only source hint, not the persistent player-audio
                        // setting. Selecting it re-ranks the groups already in memory through the ViewModel.
                        Box {
                            Chip(
                                label = audioLanguageHint?.let { code ->
                                    TrackPreferences.commonLanguages.firstOrNull { it.first == code }?.second ?: code
                                } ?: "Audio",
                                selected = audioOpen || audioLanguageHint != null,
                                idleAlpha = VortXGlass.sourceFillAlpha,
                                onClick = { audioOpen = true },
                            )
                            GlassDropdownMenu(
                                expanded = audioOpen,
                                onDismissRequest = { audioOpen = false },
                            ) {
                                val automatic = if (audioLanguageHint == null) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha) else null
                                DropdownMenuItem(
                                    modifier = Modifier.vortxMenuChoice(automatic),
                                    text = { Text(if (audioLanguageHint == null) "✓ Auto" else "Auto",
                                        color = automatic?.ink ?: VortXTheme.colors.textPrimary) },
                                    onClick = {
                                        audioOpen = false
                                        onAudioLanguageHintChange(null)
                                    },
                                )
                                availableAudioLanguages.forEach { (code, name) ->
                                    val language = if (audioLanguageHint == code) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha) else null
                                    DropdownMenuItem(
                                        modifier = Modifier.vortxMenuChoice(language),
                                        text = { Text(if (audioLanguageHint == code) "✓ $name" else name,
                                            color = language?.ink ?: VortXTheme.colors.textPrimary) },
                                        onClick = {
                                            audioOpen = false
                                            onAudioLanguageHintChange(code)
                                        },
                                    )
                                }
                            }
                        }
                        // Copy every playable (direct / debrid / HLS) link for pasting into a debrid panel or
                        // another player; shown only when at least one source carries a copyable URL.
                        val links = remember(facetIndex) { copyableSourceLinks(filteredGroups) }
                        if (links.isNotEmpty()) {
                            Chip(
                                label = "Copy all links",
                                idleAlpha = VortXGlass.sourceFillAlpha,
                                selected = false,
                                onClick = { clipboard.setText(AnnotatedString(links.joinToString("\n"))) },
                            )
                        }
                        SourceQuickFilterControls(
                            filters = quickFilters,
                            comparisonGroups = facetGroups,
                            onChange = {
                                quickFilters = it
                                quickFilterMemory.remember(it)
                                pinMenuFor = null
                                renderLimit = SOURCE_WINDOW_INITIAL
                            },
                            button = { label, selected, click -> Chip(label = label, selected = selected, onClick = click,
                                idleAlpha = VortXGlass.sourceFillAlpha) },
                        )
                    }
                    if (result == null) LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                    else Text(
                        (if (serverOnly) "Server copies" else "List filters") +
                            " · $facetCount of ${filteredGroups.sumOf { it.streams.size }} sources" +
                            if (guide.showExplanations) {
                                ". Range/codec are provider-reported; cache Unknown means not confirmed. " +
                                    "Quality, Audio and Watch Now stay unchanged. " + stringResource(R.string.source_guide_scope)
                            } else "",
                        style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                    )
                }
                SourcePinStore.repinAction(pin.resolved, facetGroups, entryNoun)?.let { action ->
                    Text("Several add-ons match your saved pin. Touch and hold the source you want, then choose “$action”.",
                        style = VortXTheme.type.body.copy(color = VortXTheme.colors.textPrimary))
                }
                library?.let { it.filter.Control(tv = false, visible = listed != null, onManual = onLibraryCheck) }
                failure?.let {
                    Text(text = it, style = VortXTheme.type.body.copy(color = VortXTheme.colors.textPrimary),
                        modifier = Modifier.sourceNotice(VortXTheme.colors.danger))
                }
                // Keep the accent on the edge so light profiles can read the download notice.
                downloadNotice?.let {
                    Text(text = it, style = VortXTheme.type.body.copy(color = VortXTheme.colors.textPrimary),
                        modifier = Modifier.sourceNotice(VortXTheme.colors.accent))
                }
                if (result != null && guide.compatibleOnly && facetCount == 0) {
                    Text(stringResource(R.string.source_guide_empty), style = VortXTheme.type.body)
                } else if (result != null && serverOnly && facetCount == 0) {
                    Text("No matching server copies. Choose Show all matches to return.", style = VortXTheme.type.body)
                } else if (total == 0) {
                    Text("No sources yet -- your add-ons may still be answering.", style = VortXTheme.type.body)
                } else if (result != null && facetCount == 0) {
                    Text(
                        if (quickFilters.search.isActive) stringResource(R.string.source_search_no_match)
                        else "No sources match these list filters. Choose All or Reset list filters.",
                        style = VortXTheme.type.body,
                    )
                }
                // DET-2 grouped, collapsible, windowed list. One tappable header per add-on (name + count +
                // chevron, remembered collapsed set) with its rows beneath, filtered by the active chip. The
                // window caps how many rows are built at once (a popular title returns thousands); "Show more"
                // grows it. Collapsed groups emit a header only and spend no budget (Apple's `windowedPlan`).
                // Groups + streams are already ranked best-first by the assembly; sort reorders WITHIN a group.
                val filtered = facetGroups
                val pages = renderLimit.cursor()
                var shownRows = 0
                val reading = StreamRanking.reading()
                val useAddonOrder = displayPrefs.useAddonOrder || reading.useAddonOrder
                val animeOrder = rememberAnimeOrder(anime, pinMenuFor != null)
                val countRevision = rememberSourceCountRevision(currentCacheRevision)
                var previewFacts: SourceRowFacts? = null
                val anchoredAddons = HashSet<String>()
                for (group in filtered) {
                    if (guide.compatibleOnly && group.streams.isEmpty()) continue
                    val instanceId = group.sourceInstanceId
                    val isCollapsed = instanceId in collapsed
                    // One exact configuration can contribute both embedded and resource groups. Anchor
                    // only its first section; same-name configurations keep independent requesters.
                    val sourceAnchor = sourceAnchors[instanceId]?.takeIf { anchoredAddons.add(instanceId) }
                    SourceGroupHeader(
                        addon = group.addon,
                        count = group.streams.size,
                        collapsed = isCollapsed,
                        onToggle = {
                            collapsed = if (isCollapsed) collapsed - instanceId else collapsed + instanceId
                        },
                        modifier = sourceAnchor?.let { Modifier.bringIntoViewRequester(it) } ?: Modifier,
                    )
                    val page = pages.page(group, isCollapsed)
                    if (!isCollapsed && page.shown > 0) {
                        val sorted = sortedStreamsInGroup(group.streams, sort)
                            .let { animeOrder?.order(it, sort, pin.resolved != null, useAddonOrder) ?: it }
                            .let { library?.filter?.promote(it) ?: it }
                            .let { nzbOrder.arrange(it, releases, torBoxWaits::readyForPlayback) }
                        val take = page.shown
                        shownRows += take
                        sorted.take(take).forEach row@ { source ->
                            val notice = source.archiveNotice
                            if (notice != null) {
                                Text(notice.displayLabel(multiline = true), color = VortXTheme.colors.textPrimary, modifier = Modifier.fillMaxWidth()
                                    .vortxGlass(VortXShapes.control, fill = VortXTheme.colors.artworkFill(VortXGlass.sourceFillAlpha),
                                        shadow = VortXGlass.Shadow.card)
                                    .padding(12.dp))
                                return@row
                            }
                            val facts = remember(source, reading, countRevision) { StreamRanking.badgeFacts(source, reading) }
                            if (previewFacts == null) previewFacts = facts
                            val pinned = pin.resolved?.let { SourcePinStore.matches(source, group.pinOrigin, it) } == true
                            val rowMenuIdentity = sourceRowMenuIdentity(group, source)
                            StreamRowWithPinMenu(
                                source = source,
                                route = torrentLabel(source),
                                explanation = withShortlistCost(source, guide.explain(source, watch = source === watchChoice)),
                                facts = remember(facts, format) { format?.present(facts) ?: facts },
                                release = StreamRanking.releaseLabel(source, releases) ?: anime?.matches?.label(source),
                                pinned = pinned,
                                canPin = group.pinOrigin != null,
                                resolving = resolving,
                                pin = pin,
                                entryNoun = entryNoun,
                                menuOpen = pinMenuFor?.matches(rowMenuIdentity, source) == true,
                                onOpenMenu = { pinMenuFor = SourceMenuTarget(rowMenuIdentity, source) },
                                onDismissMenu = { pinMenuFor = null },
                                onPlay = onPlay,
                                onPlayWithEngine = onPlayWithEngine,
                                onDownload = onDownload,
                                onRecover = libraryModel::offerRecovery,
                                onPin = onPin,
                                onUnpin = onUnpin,
                                // SET-10: thread the live compact-rows setting through the DET-2 grouped layout.
                                compact = compactRows,
                            )
                            SourceTorBoxWait(source, torBoxWaits) { onPlay(source) }
                        }
                    }
                    if (!isCollapsed && page.remaining > 0) {
                        Chip(label = page.label, selected = false, leadingIcon = VortXIcons.chevronDown,
                            onClick = { renderLimit = renderLimit.expand(page) })
                    }
                }
                SourceBadgeChooser(hasRows = shownRows > 0, resolving = resolving, previewFacts = previewFacts)
            }
        }
    }
}

/// The render window for the DET-2 grouped source list: how many rows are built up front, and the step
/// "Show more" grows it by. Bounded so a title returning thousands of sources never instantiates them all
/// at once (the Compose analogue of the tvOS OOM guard behind Apple's LazyVStack window).
private val SOURCE_WINDOW_INITIAL = com.vortx.android.sources.SourcePages(initial = 60, step = 60)

/// Streams inside one add-on group, ordered by the chosen sort: Best leaves the engine ranking intact;
/// Size and Seeders sort descending WITHIN the group (unknown values sink, sizeForSort 0 / seedersForSort
/// -1), so the grouping survives. Mirrors Apple `sortedStreams`.
private fun sortedStreamsInGroup(streams: List<StreamSource>, sort: String): List<StreamSource> =
    sortedSources(streams, sort)

/// Every playable direct / debrid / HLS link across the groups, de-duplicated, for "Copy all links".
/// Torrents with no pre-resolved URL are skipped (they resolve through the debrid path at play time and
/// have nothing to paste), matching Apple's copy-links behaviour. Empty -> the caller hides the chip.
private fun copyableSourceLinks(groups: List<StreamGroup>): List<String> =
    groups.flatMap { it.streams }.mapNotNull { it.url ?: it.externalUrl }.distinct()

/// A tappable per-add-on header (name + source count + chevron) that folds its rows away, the collapsible
/// section head of the DET-2 grouped list (Apple's `sectionHeader`). Styled as a glass row so the grouping
/// reads as a deliberate raised card.
@Composable
private fun SourceGroupHeader(addon: String, count: Int, collapsed: Boolean, onToggle: () -> Unit, modifier: Modifier = Modifier) {
    Row(
        modifier = modifier
            .fillMaxWidth()
            .clickable(onClick = onToggle)
            .vortxGlass(VortXShapes.chip, fill = VortXTheme.colors.artworkFill(VortXGlass.sourceFillAlpha),
                highlight = 0.28f, shadow = VortXGlass.Shadow.disc)
            .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = addon.displayLabel().uppercase(),
            modifier = Modifier.weight(1f).semantics { heading() },
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            style = VortXTheme.type.eyebrow.copy(color = VortXTheme.colors.textPrimary),
        )
        Text(
            text = "$count",
            style = VortXTheme.type.label.copy(color = VortXTheme.colors.textPrimary),
        )
        Icon(
            imageVector = if (collapsed) VortXIcons.chevronDown else VortXIcons.chevronUp,
            contentDescription = stringResource(if (collapsed) R.string.addon_expand_sources else R.string.addon_collapse_sources,
                addon.displayLabel()),
            tint = VortXTheme.colors.textPrimary,
        )
    }
}

/// One source row plus its long-press pin/download menu, extracted from [SourcesSection] so the grouped
/// windowed loop stays legible. Everything the row draws besides the add-on's own text comes from one
/// [StreamRanking.rowFacts] reading, display only: the quality pill, the cached badge (cream on the accent
/// tint, never for the viewer's own media server), the range and audio pills, and the quiet facts line
/// (class, codec, Direct, size, the display seeder count on torrents, language codes). Screen readers hear
/// the same facts spelled out through [StreamRanking.spokenRowFacts].
@Composable
private fun StreamRowWithPinMenu(
    source: StreamSource,
    route: String?,
    explanation: String,
    facts: SourceRowFacts,
    // What this device remembers about the usenet release, read by the caller from the list state it renders.
    release: String?,
    pinned: Boolean,
    canPin: Boolean,
    resolving: Boolean,
    pin: DetailViewModel.PinUi,
    entryNoun: String,
    menuOpen: Boolean,
    onOpenMenu: () -> Unit,
    onDismissMenu: () -> Unit,
    onPlay: (StreamSource) -> Unit,
    onPlayWithEngine: (StreamSource, PlayerEngineRouter.Override) -> Unit,
    onDownload: ((StreamSource) -> Unit)?,
    onRecover: (StreamSource) -> Unit,
    onPin: (StreamSource, SourcePinScope) -> Unit,
    onUnpin: (SourcePinScope) -> Unit,
    // SET-10: compact source rows (Apple `vortx.streams.compactLabels`). Additive default keeps callers unchanged.
    compact: Boolean = false,
) = key(SourcePressKey(source)) {
    val spokenFacts = remember(facts) { StreamRanking.spokenRowFacts(facts) }
    Box {
        SourceRow(
            addon = source.addon,
            route = if (source.hasServerDecoders) stringResource(R.string.jf_decoder_hint) else route,
            title = source.title,
            description = source.description,
            quality = facts.quality,
            isTorrent = source.isTorrent,
            pills = facts.pills,
            facts = facts.facts,
            spokenFacts = spokenFacts,
            explanation = explanation,
            enabled = !resolving,
            pinned = pinned,
            cached = facts.showsCached,
            compact = compact,
            release = release,
            onClick = { onPlay(source) },
            onLongClick = onOpenMenu,
        )
        GlassDropdownMenu(expanded = menuOpen, onDismissRequest = onDismissMenu) {
            PlayerLaunchPolicy.sourceChoices(source, MpvEngineFactory.isBundled).forEach { choice ->
                DropdownMenuItem(
                    text = { Text("Play with ${choice.label}") },
                    onClick = { onDismissMenu(); onPlayWithEngine(source, choice.preference) },
                )
            }
            if (onDownload == null) return@GlassDropdownMenu
            // The download create-path entry point (DownloadManager.CREATE_PATH_WIRED): save this source
            // for offline viewing. First item because it is the reason the menu most often gets opened now.
            DropdownMenuItem(
                text = {
                    Text(if (source.isMediaServer) "Check offline availability"
                        else "Download for offline · " + StreamRanking.downloadSizeHint(source))
                },
                onClick = { onDismissMenu(); onDownload(source) },
            )
            val repair = com.vortx.android.usenet.RepairOptIn.local.state.collectAsStateWithLifecycle().value
            if (com.vortx.android.usenet.RepairOptIn.local.current(repair) &&
                com.vortx.android.usenet.RepairOptIn.offers(source)) {
                DropdownMenuItem(
                    text = { Text("Repair a local download…") },
                    onClick = {
                        onDismissMenu()
                        if (com.vortx.android.usenet.RepairOptIn.local.current(repair)) onRecover(source)
                    },
                )
            }
            if (canPin) {
                DropdownMenuItem(
                    text = { Text("Pin for this $entryNoun") },
                    onClick = { onDismissMenu(); onPin(source, SourcePinScope.ENTRY) },
                )
                DropdownMenuItem(
                    text = { Text("Pin everywhere") },
                    onClick = { onDismissMenu(); onPin(source, SourcePinScope.GLOBAL) },
                )
            }
            if (pin.hasEntry) {
                DropdownMenuItem(
                    text = { Text("Unpin this $entryNoun") },
                    onClick = { onDismissMenu(); onUnpin(SourcePinScope.ENTRY) },
                )
            }
            if (pin.hasGlobal) {
                DropdownMenuItem(
                    text = { Text("Unpin everywhere") },
                    onClick = { onDismissMenu(); onUnpin(SourcePinScope.GLOBAL) },
                )
            }
        }
    }
}
