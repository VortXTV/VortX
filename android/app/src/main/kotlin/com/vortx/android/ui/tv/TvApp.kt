package com.vortx.android.ui.tv

import com.vortx.android.ui.components.liveBackupAccess
import com.vortx.android.ui.components.rememberLiveBackupMenu
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.LiveChannelVisit
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.ui.components.playerChannelSteps
import androidx.activity.compose.BackHandler
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import com.vortx.android.ui.keyedContent
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.MaterialTheme as TvMaterialTheme
import androidx.tv.material3.darkColorScheme as tvDarkColorScheme
import com.vortx.android.config.RemoteConfig
import com.vortx.android.data.AuthRepository
import com.vortx.android.data.CatalogRepository
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.PlaybackSessionLifecycle
import com.vortx.android.data.PreviewAuthRepository
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.captureProviderGesture
import com.vortx.android.deeplink.VortXDeepLinkEvent
import com.vortx.android.deeplink.admit
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.downloads.isDownloadedPlaybackOwnerCurrent
import com.vortx.android.downloads.isDownloadedPlaybackAdmissionCurrent
import com.vortx.android.downloads.nextDownloadedPlayback
import com.vortx.android.downloads.refreshDownloadedPlaybackAdmission
import com.vortx.android.ui.ContinueWatchingLaunch
import com.vortx.android.ui.ContinueWatchingProgress
import com.vortx.android.ui.ContinueWatchingRequest
import com.vortx.android.downloads.DownloadedContinueWatchingResult
import com.vortx.android.model.Episode
import com.vortx.android.VortXApplication
import com.vortx.android.player.atSourceSwitchPosition
import com.vortx.android.player.episodeRetryStart
import com.vortx.android.player.queue.PlaybackQueueState
import com.vortx.android.player.queue.PlaybackQueueToken
import com.vortx.android.player.queue.PlaybackQueueAcceptedTarget
import com.vortx.android.ui.ManualSourcePickOverlay
import com.vortx.android.ui.components.PlaybackQueueSheet
import com.vortx.android.ui.components.rememberPlaybackQueuePresentation
import com.vortx.android.ui.screens.SavedPlaylistScreen
import com.vortx.android.ui.screens.XperienceCollectionsEntry
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.player.BadSourceAutoRetrySetting
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.BingePrefetchConfig
import com.vortx.android.player.downloadedEndEpisode
import com.vortx.android.player.UpNextOverlay
import com.vortx.android.player.canObserveLocalBuffering
import com.vortx.android.player.rememberEpisodeEnd
import com.vortx.android.player.NextEpisodePreloadPolicy
import com.vortx.android.player.NextEpisodePreloadTaskOwner
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.player.PlayerEpisodeHistoryIdentity
import com.vortx.android.player.PlayerLaunchPolicy
import com.vortx.android.player.PlayerScreen
import com.vortx.android.player.PrivatePlayer
import com.vortx.android.player.PlayerSourceMenu
import com.vortx.android.player.PlayerBrowseHost
import com.vortx.android.player.allowsPostPlay
import com.vortx.android.player.PlayerEpisodeHandoffRequest
import com.vortx.android.player.advancePlayerEpisodeHistory
import com.vortx.android.preshow.preshowPreview
import com.vortx.android.profile.ProfileStore
import com.vortx.android.BuildConfig
import com.vortx.android.profile.ProfileSelectionRequest
import com.vortx.android.profile.ProfileSelectionHandoff
import com.vortx.android.profile.ProfilePickerEntry
import com.vortx.android.profile.profilePickerEntry
import com.vortx.android.ui.profilepicker.PickerProfilesUnavailable
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.components.LocalCardTrailerPlayer
import com.vortx.android.ui.components.rememberFailedTrailer
import com.vortx.android.ui.components.LocalSavedPosters
import com.vortx.android.ui.components.rememberSavedPosters
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.profilepicker.ProfileSelectionSurface
import com.vortx.android.ui.profilepicker.PickerFileRecoveryLanding
import com.vortx.android.ui.profilepicker.PickerRestoreStatusLanding
import com.vortx.android.ui.profilepicker.pickerRestoreStatusEntryAction
import com.vortx.android.ui.profilepicker.pickerRestoreStatusEntryCurrent
import com.vortx.android.ui.profilepicker.ProfilePickerAccountHost
import com.vortx.android.ui.profilepicker.rememberPickerAccountModel
import com.vortx.android.ui.profilepicker.rememberPickerFileRecoveryPause
import com.vortx.android.ui.profilepicker.currentPickerDiagnosticExportAllowed
import com.vortx.android.ui.profilepicker.ProfilePickerToolsHost
import com.vortx.android.ui.viewmodel.rememberPickerToolsModel
import com.vortx.android.sources.SourceSettingsRevision
import com.vortx.android.sync.VortXSyncManager
import com.vortx.android.sync.presentationKey
import com.vortx.android.update.UpdatePromptHost
import com.vortx.android.ui.detailViewModelKey
import com.vortx.android.ui.detailEpisodeRouteKey
import com.vortx.android.ui.theme.VortXAccents
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.prefs.normalizeAppearanceTextScale
import com.vortx.android.ui.theme.ViewerPresentation
import com.vortx.android.ui.randompick.RandomTitlePlayRequest
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.Playback
import com.vortx.android.ui.viewmodel.StremioXViewModelFactory
import com.vortx.android.ui.viewmodel.rememberDetailSourceRevision
import com.vortx.android.ui.viewmodel.rememberReplacingViewModelStoreOwner
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.launch

/// The Android TV shell: a three-state D-pad flow (Home browse -> Detail -> Player) that is the 10-foot
/// analogue of the phone [com.vortx.android.ui.VortXApp], reusing the exact same seams underneath.
///
/// This is the FIRST TV slice. It deliberately covers Home + Detail + Play only; the phone shell's Discover
/// / Library / Search / Settings tabs, the source long-press / pin menu, the episode+season browser, and
/// the in-player overlay are NOT reproduced here yet (see the honest gap list in the session report). What
/// IS here is real: the rows come from the same engine repository, the detail + play come from the same
/// [DetailViewModel], and playback runs on the same [PlayerScreen].
///
/// [repo]/[auth] default to the offline preview so a Compose @Preview / test can drive the TV shell without
/// the engine, exactly like [com.vortx.android.ui.VortXApp].
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
fun TvApp(
    repo: CatalogRepository = PreviewCatalogRepository(),
    auth: AuthRepository = PreviewAuthRepository(),
    syncManager: VortXSyncManager? = null,
    deepLinkEvent: VortXDeepLinkEvent? = null,
    onDeepLinkHandled: (VortXDeepLinkEvent) -> Unit = {},
) {
    val fileRecoveryPausedNow = rememberPickerFileRecoveryPause(syncManager?.pickerFileRecoveryPaused)
    val profileStore = ProfileStore.sharedOrNull()
    val activeProfile by (profileStore?.activeProfile?.collectAsStateWithLifecycle()
        ?: remember { mutableStateOf(null) })
    VortXTheme(
        accentId = activeProfile?.accentID ?: VortXAccents.default.id,
        oled = activeProfile?.oled ?: false,
    ) {
        var handledDeepLinkSequence by remember { mutableStateOf(Long.MIN_VALUE) }
        val latestDeepLinkEvent by rememberUpdatedState(deepLinkEvent)
        // A link waits here for a Kids profile's own Continue Watching; the wait outlives the effect restarting.
        val linkGate = remember { com.vortx.android.deeplink.VortXLinkGate() }
        // Ordinary browse navigation is metadata and survives the pre-profile Tools return.
        var shellDestination by rememberSaveable { mutableStateOf(TvDestination.HOME) }
        val pickerAccountModel = rememberPickerAccountModel(syncManager)
        val restoreExclusion = (LocalContext.current.applicationContext as? VortXApplication)
            ?.pickerAccountFileRestoreExclusion(syncManager)
        val pickerToolsModel = rememberPickerToolsModel(syncManager, externalRestore = restoreExclusion)
        val pickerToolsState by pickerToolsModel.state.collectAsStateWithLifecycle()
        val sessionUiState by (
            syncManager?.sessionUiState?.collectAsStateWithLifecycle()
                ?: remember { mutableStateOf<VortXSyncManager.SessionUiState?>(null) }
        )
        val app = LocalContext.current.applicationContext as? VortXApplication
        // The next episodes this device prepared for Up next go when the account signs out.
        val preparedPickPurge = remember(app) {
            com.vortx.android.ui.viewmodel.PreparedEpisodePickSignOutPurge {
                app?.let { com.vortx.android.ui.viewmodel.PreparedEpisodePickStore(it).forgetAll() }
            }
        }
        LaunchedEffect(sessionUiState) { preparedPickPurge.observe(sessionUiState) }
        val nativePickerHost = app != null && repo !is PreviewCatalogRepository
        val pickerRoster = rememberAdmittedPickerRoster(app, profileStore, syncManager, sessionUiState)
        val pickerEntry = profilePickerEntry(nativePickerHost,
            sessionUiState == VortXSyncManager.SessionUiState.SignedOut, pickerRoster)
        var manualPicker by remember(pickerRoster?.mount) { mutableStateOf(false) }
        val marker = rememberTvPinPrompt(LocalContext.current.applicationContext, pickerRoster?.takeIf {
            nativePickerHost && !it.launchConfirmed
        }) ?: return@VortXTheme
        val privatePicker = TvPinPrompt.requiresChoice(marker, pickerRoster)
        val showPicker = pickerEntry == ProfilePickerEntry.CHOOSE || privatePicker || (manualPicker && pickerRoster != null)
        val protectSignedOut = if (nativePickerHost && sessionUiState == VortXSyncManager.SessionUiState.SignedOut) {
            rememberSignedOutTvPrivacy(LocalContext.current.applicationContext) ?: return@VortXTheme
        } else false
        val pickerUnavailable = pickerEntry == ProfilePickerEntry.UNAVAILABLE || protectSignedOut
        val pickerFileRecoveryPaused = fileRecoveryPausedNow()
        val pickerAccountOpen by (pickerAccountModel?.pickerPresentationOpen?.collectAsStateWithLifecycle()
            ?: remember { mutableStateOf(false) })
        // A clean zero/one-profile launch may skip the ordinary picker. Give it an explicit cold entry.
        var dismissedFileRecoveryEntry by rememberSaveable(syncManager) { mutableStateOf(false) }
        val showFileRecoveryEntry = !dismissedFileRecoveryEntry && !showPicker &&
            pickerToolsModel.controller.restoreAvailable && sessionUiState == VortXSyncManager.SessionUiState.SignedOut
        LaunchedEffect(syncManager, sessionUiState) {
            // The landing is hidden while signed in. Offer it again after a confirmed sign-out.
            if (sessionUiState is VortXSyncManager.SessionUiState.SignedIn) dismissedFileRecoveryEntry = false
        }
        val restoreStatusOwner by pickerToolsModel.restoreStatusOwner.collectAsStateWithLifecycle()
        restoreStatusOwner?.let { original ->
            val statusAdmission = {
                pickerToolsModel.restoreStatusOwner.value === original && pickerToolsModel.controller.restoreAvailable &&
                    !fileRecoveryPausedNow() && pickerRestoreStatusEntryCurrent(syncManager, original)
            }
            if (statusAdmission()) {
                ProfilePickerToolsHost(pickerToolsModel, isTv = true,
                    diagnosticAdmission = ::currentPickerDiagnosticExportAllowed,
                    recoveryLanding = true, statusOnlyOwner = original, statusOnlyAdmission = statusAdmission) {
                    PickerRestoreStatusLanding(isTv = true) {
                        pickerToolsModel.closeRestoreStatus(original)
                    }
                }
            } else LaunchedEffect(original) {
                pickerToolsModel.closeRestoreStatus(original)
            }
            return@VortXTheme
        }
        var profileSelection by remember(pickerFileRecoveryPaused, pickerRoster?.mount) { mutableStateOf<ProfileSelectionRequest?>(null) }
        if (!pickerFileRecoveryPaused) profileSelection?.let { request ->
            val handoff = remember(request, auth) { ProfileSelectionHandoff(auth, native = true) }
            ProfileSelectionSurface(request, handoff,
                onComplete = { profileSelection = null; manualPicker = false },
                onChooseAgain = { profileSelection = null; manualPicker = true })
            return@VortXTheme
        }
        if (showPicker || pickerUnavailable || pickerAccountOpen || (pickerToolsState.open && pickerToolsModel.state.value.open) ||
            pickerFileRecoveryPaused || showFileRecoveryEntry) {
            // The picker owns Back, its nested editor and exact native selection admission.
            ProfilePickerAccountHost(syncManager, pickerAccountModel, diagnosticAdmission = ::currentPickerDiagnosticExportAllowed, retirePickerUi = { profileSelection = null },
                fileRecoveryPaused = pickerFileRecoveryPaused,
                accountScreen = { model, closeAccount, requestSignOut, diagnosticAdmission, notice ->
                    TvPickerVortXAccountScreen(model, closeAccount, onSignOutRequest = requestSignOut, diagnosticAdmission = diagnosticAdmission, dismissalNotice = notice)
                }) { control ->
                ProfilePickerToolsHost(pickerToolsModel, isTv = true,
                    diagnosticAdmission = ::currentPickerDiagnosticExportAllowed,
                    recoveryPaused = pickerFileRecoveryPaused,
                    recoveryLanding = pickerFileRecoveryPaused || showFileRecoveryEntry,
                    openRecoverySignIn = pickerAccountModel?.let { it::openPickerFileRecoverySignIn },
                    resumeRecoverySync = syncManager?.let { it::resumePickerFileRecovery },
                    entryInPicker = pickerFileRecoveryPaused || showFileRecoveryEntry || pickerUnavailable || pickerRoster == null) { toolsEntry ->
                    if (pickerFileRecoveryPaused || showFileRecoveryEntry) {
                        PickerFileRecoveryLanding(isTv = true, accountControl = control, toolsEntry = toolsEntry,
                            onContinue = if (pickerFileRecoveryPaused) null else ({ dismissedFileRecoveryEntry = true }))
                    } else if (pickerUnavailable || pickerRoster == null) {
                        PickerProfilesUnavailable(isTv = true, accountControl = control, toolsEntry = toolsEntry)
                    } else TvWhosWatching(pickerRoster, onDone = { manualPicker = false },
                        onSelected = { profileSelection = it }, accountControl = control,
                        allowShortcut = !manualPicker, marker = marker)
                }
            }
            return@VortXTheme
        }

        // Only after the picker, PIN and account recovery surfaces have yielded to content.
        if (nativePickerHost && pickerRoster != null && pickerRoster.profiles.size == 1) LaunchedEffect(pickerRoster) {
            if (app?.isPickerRosterCurrent(syncManager, pickerRoster) == true)
                profileStore?.profileContentPresented(pickerRoster)
        }

        val queueApplicationContext = LocalContext.current.applicationContext
        val playbackQueue = remember(queueApplicationContext) {
            (queueApplicationContext as? VortXApplication)?.playbackQueue
        }
        val queueState by (playbackQueue?.state?.collectAsStateWithLifecycle()
            ?: remember { mutableStateOf<PlaybackQueueState?>(null) })

        // The title currently open in Detail; null = the Home browse wall.
        var detail by remember { mutableStateOf<MetaItem?>(null) }
        var unavailableContinueWatching by remember { mutableStateOf<String?>(null) }
        if (!fileRecoveryPausedNow()) unavailableContinueWatching?.let { message ->
            androidx.compose.material3.AlertDialog(onDismissRequest = { unavailableContinueWatching = null },
                title = { androidx.compose.material3.Text("Continue Watching") }, text = { androidx.compose.material3.Text(message) },
                confirmButton = { androidx.compose.material3.TextButton(onClick = { unavailableContinueWatching = null }) { androidx.compose.material3.Text("OK") } })
        }
        var detailGeneration by remember { mutableStateOf(0L) }
        val castReturn = remember(repo, activeProfile) { com.vortx.android.person.CastMatchReturn() }
        var liveVisit by remember(activeProfile) { mutableStateOf<LiveChannelVisit?>(null) }
        var importedCollectionsEntry by rememberSaveable { mutableStateOf<String?>(null) }
        var importedFromHome by rememberSaveable { mutableStateOf(true) }
        var importedReturnSignal by remember { mutableStateOf(0) }
        fun openImportedCollections(fromHome: Boolean) {
            importedFromHome = fromHome
            importedCollectionsEntry = java.util.UUID.randomUUID().toString()
        }
        var pendingLibraryPlay by remember { mutableStateOf<RandomTitlePlayRequest?>(null) }
        var pendingLocalResume by remember { mutableStateOf<ContinueWatchingRequest?>(null) }
        // The title page visit a VortX link opened: it takes the link's time and puts focus on Watch.
        var linkRoute by remember { mutableStateOf<com.vortx.android.deeplink.VortXLinkRoute?>(null) }
        var pendingQueuePlay by remember { mutableStateOf<PlaybackQueueToken?>(null) }
        var pendingQueueAccepted by remember { mutableStateOf(false) }
        var pendingQueueAutomatic by remember { mutableStateOf(false) }
        var showingPlaybackQueueFor by remember { mutableStateOf<ContinueWatchingOwner?>(null) }
        var showingSavedPlaylistFor by remember { mutableStateOf<ContinueWatchingOwner?>(null) }
        var savedPlaylistStore by remember { mutableStateOf<com.vortx.android.playlists.SavedPlaylistStore?>(null) }
        var queuePolicyEpoch by remember(repo) { mutableStateOf(0L) }
        // The resolved source currently playing; null = not in the player. The DETAIL page resolves a
        // chosen source into this [Playable] (through [DetailViewModel]); the shell then covers everything
        // with the player, exactly as the phone shell keys [PlayerScreen] off its own `playing` slot.
        var playing by remember { mutableStateOf<Playable?>(null) }
        var playingMeta by remember { mutableStateOf<MetaDetail?>(null) }
        var playingEngineOverride by remember {
            mutableStateOf(PlayerLaunchPolicy.defaultPreference(MpvEngineFactory.isBundled))
        }
        val autoAdvanceStreak = remember { intArrayOf(0) }
        var searchFocusRestoreSignal by remember { mutableStateOf(0) }
        val automaticEngineFor: (Playable) -> PlayerEngineRouter.Override = { candidate ->
            PlayerLaunchPolicy.effectivePreference(
                requested = PlayerEngineRouter.Override.AUTO,
                playable = candidate,
                mpvAvailable = MpvEngineFactory.isBundled,
            )
        }

        fun isLibraryPlayCurrent(request: RandomTitlePlayRequest): Boolean {
            if (fileRecoveryPausedNow()) return false
            val store = profileStore ?: return false
            val owner = repo.continueWatchingOwner()
            // Use the actual roster selection, never activeProfileId's owner fallback.
            val profile = store.active
            return request.isCurrent(
                currentOwner = owner,
                currentProfile = profile,
                needsPicker = store.needsPicker,
                currentType = detail?.type,
                currentId = detail?.id,
                currentDetailGeneration = detailGeneration,
            ) && pendingQueuePlay.let { queue ->
                queue == null || (queue.owner == request.owner && queue.entry.item.type == request.type &&
                    queue.entry.item.id == request.id &&
                    (pendingQueueAccepted || playbackQueue?.accepts(queue) == true))
            } && repo.continueWatchingOwner() == owner && store.active == profile && !store.needsPicker
        }
        fun retireLibraryPlayRoute() {
            pendingQueuePlay = null
            pendingQueueAccepted = false
            pendingQueueAutomatic = false
            if (pendingLibraryPlay == null && pendingLocalResume == null) return
            // Revoke callbacks synchronously, before the bounded ViewModel owner is forgotten.
            pendingLibraryPlay = null
            pendingLocalResume = null
            detailGeneration += 1
            detail = null
            playing = null
            playingMeta = null
        }
        fun openDetail(item: MetaItem, tryLocalResume: Boolean = false) {
            if (fileRecoveryPausedNow() || item.continueWatchingAdmission?.isCurrent() == false) return
            retireLibraryPlayRoute()
            linkRoute = null
            item.continueWatchingUnavailableMessage?.let { message ->
                unavailableContinueWatching = "${item.name}\n\n$message"
                return
            }
            detailGeneration += 1
            if (tryLocalResume) pendingLocalResume = ContinueWatchingRequest.capture(queueApplicationContext, item, detailGeneration)
            detail = pendingLocalResume?.item ?: item
        }
        fun openLiveItem(vm: LiveViewModel, item: MetaItem, stationKey: String?) {
            if (fileRecoveryPausedNow()) return
            val selected = vm.channelVisit(item, detailGeneration, stationKey) ?: return
            if (!vm.admitsChannel(selected, item)) return
            val previous = detailGeneration
            openDetail(item)
            if (detailGeneration != previous) liveVisit = selected.forLiveRoute(detailGeneration,
                LiveTVPreferences.shared(queueApplicationContext), liveBackupAccess(selected.owner, profileStore))
        }
        fun openLibraryPlay(item: MetaItem, randomPlay: Boolean = false, providerGesture: (() -> Boolean)? = null) {
            if (fileRecoveryPausedNow()) return
            retireLibraryPlayRoute()
            val store = profileStore ?: return
            val profile = store.active ?: return
            if (store.needsPicker || item.continueWatchingAdmission?.isCurrent() == false) return
            item.continueWatchingUnavailableMessage?.let { message ->
                unavailableContinueWatching = "${item.name}\n\n$message"
                return
            }
            val request = RandomTitlePlayRequest(
                type = item.type,
                id = item.id,
                owner = repo.continueWatchingOwner(),
                profile = profile,
                detailGeneration = detailGeneration + 1,
                randomPlay = randomPlay,
                providerGesture = providerGesture,
            )
            if (!request.isCurrent(
                    currentOwner = repo.continueWatchingOwner(),
                    currentProfile = store.active,
                    needsPicker = store.needsPicker,
                    currentType = item.type,
                    currentId = item.id,
                    currentDetailGeneration = request.detailGeneration,
                )) return
            detailGeneration = request.detailGeneration
            detail = item
            pendingLibraryPlay = request
        }
        fun openAmbientResume(item: MetaItem) {
            openDetail(item, tryLocalResume = true)
        }
        LaunchedEffect(repo, profileStore, activeProfile, playbackQueue, queueState?.revision) {
            fun retireIfChanged() {
                if (fileRecoveryPausedNow()) return
                val owner = repo.continueWatchingOwner()
                playbackQueue?.bindOwner(owner)
                if (showingPlaybackQueueFor != null && showingPlaybackQueueFor != owner) showingPlaybackQueueFor = null
                if (showingSavedPlaylistFor != null && showingSavedPlaylistFor != owner) showingSavedPlaylistFor = null
                val request = pendingLibraryPlay ?: return
                if (!isLibraryPlayCurrent(request)) retireLibraryPlayRoute()
            }
            retireIfChanged()
            repo.ctxUpdates().collect {
                queuePolicyEpoch += 1
                retireIfChanged()
            }
        }

        val listHost = LocalTvListHost.current
        val listToken = listHost?.listToken
        LaunchedEffect(listToken, pickerRoster, showPicker, pickerUnavailable, pickerFileRecoveryPaused) {
            if (listToken == null || listHost == null || showPicker || pickerUnavailable || pickerFileRecoveryPaused ||
                pickerRoster == null || app?.isPickerRosterCurrent(syncManager, pickerRoster) != true) return@LaunchedEffect
            val target = app.tvLists?.resolve(listToken)
            if (listHost.listToken != listToken) return@LaunchedEffect
            listHost.listToken = null
            if (target == null || fileRecoveryPausedNow() || !app.isPickerRosterCurrent(syncManager, pickerRoster) ||
                !target.current()) return@LaunchedEffect
            playing = null
            playingMeta = null
            importedCollectionsEntry = null
            showingPlaybackQueueFor = null
            autoAdvanceStreak[0] = 0
            openDetail(target.item)
        }

        LaunchedEffect(deepLinkEvent, pickerRoster) {
            val event = deepLinkEvent ?: return@LaunchedEffect
            // The picker and any PIN come first, under the account roster that is current now.
            fun linkMustWait() = event.sequence <= handledDeepLinkSequence || latestDeepLinkEvent != event || fileRecoveryPausedNow() ||
                (nativePickerHost && (pickerRoster == null || app?.isPickerRosterCurrent(syncManager, pickerRoster) != true ||
                    pickerRoster.needsSelection))
            if (linkMustWait()) return@LaunchedEffect
            // Then the Kids rule: a Kids profile opens only titles in its own Continue Watching.
            val admission = linkGate.admit(event, profileStore, repo)
            if (linkMustWait()) return@LaunchedEffect
            if (admission == com.vortx.android.deeplink.VortXDeepLinks.Admission.DROP) {
                handledDeepLinkSequence = event.sequence
                onDeepLinkHandled(event)
                return@LaunchedEffect
            }
            // The page opens on the link's episode with Watch focused; nothing starts until the viewer presses it.
            val target = event.target
            retireLibraryPlayRoute()
            importedCollectionsEntry = null
            showingPlaybackQueueFor = null
            playing = null
            playingMeta = null
            autoAdvanceStreak[0] = 0
            detailGeneration += 1
            detail = target.toMetaItem()
            linkRoute = com.vortx.android.deeplink.VortXLinkRoute(target, detailGeneration)
            handledDeepLinkSequence = event.sequence
            onDeepLinkHandled(event)
        }

        val appContext = LocalContext.current.applicationContext
        // Collect session truth so an account-generation transition recreates the title ViewModel and drops
        // account-derived cache badges/resume refs on TV just as it does in the phone shell.
        val debridOwnerEpoch = syncManager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()
            ?.value?.presentationKey ?: "unknown"
        val debridCredentialRevision by DebridKeys.credentialRevision.collectAsStateWithLifecycle()
        val latestSourceRevision by SourceSettingsRevision.observe(appContext).collectAsStateWithLifecycle()
        val detailViewer = profileStore?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
        val sourceSettingsRevision = rememberDetailSourceRevision(
            latestSourceRevision, playing?.isTrailer == false, detailGeneration, detailViewer,
        )
        // Keep the mounted player. Each new delivery still validates its own live credentials.
        val detailDeliveryRevision = rememberDetailSourceRevision(
            debridCredentialRevision, playing?.isTrailer == false, detailGeneration, detailViewer,
        )
        val detailSourceEpoch = "$debridOwnerEpoch:$detailDeliveryRevision:$sourceSettingsRevision"
        val partyRoom = com.vortx.android.party.rememberWatchPartyRoom(
            syncManager, repo, television = true, detail, playing != null, playingMeta, detailSourceEpoch,
        ) { item -> openDetail(item) }
        val detailVmOwner = rememberReplacingViewModelStoreOwner(
            detail?.let {
                "$detailGeneration:${it.type}:${it.id}:${detailEpisodeRouteKey(it.preferredEpisode)}:$detailSourceEpoch:${it.continueWatchingAdmission?.let(System::identityHashCode)}"
            } ?: "no-detail:$detailSourceEpoch",
            viewer = detailViewer,
        )
        // A scope tied to the whole shell (not the player layer), so the end-of-playback engine write (final
        // progress tick + Player unload) still completes after the player leaves composition -- the same
        // reason the phone shell uses an app-scoped coroutine for this.
        val appScope = rememberCoroutineScope()
        val playbackSessions = remember(repo, appScope, appContext) {
            PlaybackSessionLifecycle(repo, appScope) {
                android.widget.Toast.makeText(appContext, com.vortx.android.R.string.playback_save_unconfirmed,
                    android.widget.Toast.LENGTH_SHORT).show()
            }
        }

        // Player is the topmost layer. When a source resolves to a [Playable] it covers Home/Detail and back
        // returns to the detail page underneath. The begin/report/end-playback-session calls mirror
        // VortXApp exactly, so Continue Watching + resume track on TV the same way they do on the phone.
        val playable = playing
        val failedTrailer = rememberFailedTrailer(detailGeneration, tv = true) {
            nativePickerHost && playing == null && activeProfile?.isKids == false &&
                profileStore?.needsPicker == false && !fileRecoveryPausedNow()
        }
        val onImportedItem: (MetaItem) -> Unit = { item ->
            retireLibraryPlayRoute()
            if (item.continueWatchingAdmission?.isCurrent() != false) {
                if (item.continueWatchingUnavailableMessage != null) unavailableContinueWatching = "${item.name}\n\n${item.continueWatchingUnavailableMessage}"
                else { detailGeneration += 1; detail = item }
            }
        }
        // The ordinary shell is removed by Detail and Player. Keep the original import entry ABOVE those
        // branches, hide only its dialog while covered, and retire only on explicit exit/reload/disposal.
        importedCollectionsEntry?.let { originalEntry -> key(originalEntry) {
            TvMaterialTheme(colorScheme = tvDarkColorScheme()) {
                XperienceCollectionsEntry(entryId = originalEntry,
                    factory = StremioXViewModelFactory(repo = repo, auth = auth, appContext = queueApplicationContext,
                        homeSurface = HomeRailSurface.TV),
                    visible = detail == null && playable == null, tv = true, dialog = true,
                    onBack = { if (importedCollectionsEntry == originalEntry) { importedCollectionsEntry = null; importedReturnSignal++ } },
                    onReload = { if (importedCollectionsEntry == originalEntry) openImportedCollections(importedFromHome) },
                    onItem = onImportedItem)
            }
        } }
        val playerDetail = detail
        val playerVm: DetailViewModel? = if (
            playable != null && playerDetail != null && !playable.isTrailer && playable.downloadedPlaybackAdmission == null &&
                playable.privateSession == null
        ) {
            viewModel(
                viewModelStoreOwner = detailVmOwner,
                key = detailViewModelKey(
                    prefix = "tv-detail",
                    typeId = playerDetail.type.id,
                    mediaId = playerDetail.id,
                    ownerEpoch = detailSourceEpoch,
                    preferredEpisode = playerDetail.preferredEpisode,
                ),
                factory = StremioXViewModelFactory(
                    repo = repo,
                    detailArgs = StremioXViewModelFactory.DetailArgs(
                        playerDetail.type,
                        playerDetail.id,
                        playerDetail.name,
                        playerDetail.preferredEpisode,
                        playerDetail.continueWatchingAdmission,
                        liveStation = liveVisit?.selectionFor(detailGeneration, playerDetail),
                    ),
                    appContext = appContext,
                ),
            )
        } else {
            null
        }
        fun returnToBrowse() {
            // Revoke an unresolved attempt before hiding the player. Coroutine cancellation is cooperative,
            // so the lease fence must lose authority before any late resolver callback can publish.
            playerVm?.abandonPlaybackRoute()
            pendingQueuePlay = null
            pendingQueueAccepted = false
            pendingQueueAutomatic = false
            pendingLibraryPlay = null
            playing = null
            if (shellDestination == TvDestination.SEARCH) searchFocusRestoreSignal++
        }
        val queuePolicyForComposition = queuePolicyEpoch
        val queueProfileForComposition = profileStore?.active
        fun matchesQueueProfile(owner: ContinueWatchingOwner): Boolean {
            if (fileRecoveryPausedNow()) return false
            val store = profileStore ?: return false
            return !store.needsPicker && store.active?.id == owner.profileId &&
                store.active == queueProfileForComposition && queuePolicyEpoch == queuePolicyForComposition
        }
        // Capture once per composition. A later action still has to prove the same live account and revision.
        fun queueOwnerIsSelected(owner: ContinueWatchingOwner): Boolean =
            matchesQueueProfile(owner) && repo.continueWatchingOwner() == owner
        val currentQueueOwner = repo.continueWatchingOwner()
        val selectedQueueOwner = currentQueueOwner.takeIf { matchesQueueProfile(it) }
        val visibleQueueState = rememberPlaybackQueuePresentation(
            source = queueState,
            repo = repo,
            owner = selectedQueueOwner,
            profile = queueProfileForComposition,
            policyEpoch = queuePolicyForComposition,
        )
        fun openQueuePlay(token: PlaybackQueueToken, automatic: Boolean = false): Boolean {
            if (fileRecoveryPausedNow()) return false
            val queue = playbackQueue ?: return false
            val store = profileStore ?: return false
            val profile = store.active ?: return false
            val visible = visibleQueueState ?: return false
            if (store.needsPicker || profile.id != token.owner.profileId ||
                profile != queueProfileForComposition || queuePolicyEpoch != queuePolicyForComposition ||
                repo.continueWatchingOwner() != token.owner || !queue.accepts(token) ||
                !visible.ready || visible.owner != token.owner || visible.revision != token.revision ||
                visible.order.epoch != token.orderEpoch || visible.entries.none { it == token.entry }) return false
            // Revoke the outgoing resolver before moving to an ordinary detail/source route.
            // The item carries only catalog metadata; it cannot reuse another viewer's resolved URL.
            val gesture = if (automatic) null else captureProviderGesture()
            playerVm?.abandonPlaybackRoute()
            playing = null
            playingMeta = null
            openLibraryPlay(token.entry.item, providerGesture = gesture)
            val request = pendingLibraryPlay
            if (request == null || request.owner != token.owner || !isLibraryPlayCurrent(request) ||
                !queue.accepts(token)) {
                retireLibraryPlayRoute()
                return false
            }
            pendingQueuePlay = token
            pendingQueueAccepted = false
            pendingQueueAutomatic = automatic
            showingPlaybackQueueFor = null
            return true
        }
        LaunchedEffect(showingSavedPlaylistFor, currentQueueOwner) {
            if (showingSavedPlaylistFor != null && showingSavedPlaylistFor != currentQueueOwner) {
                showingSavedPlaylistFor = null
            }
        }
        if (!fileRecoveryPausedNow() && showingPlaybackQueueFor == currentQueueOwner && visibleQueueState != null) {
            PlaybackQueueSheet(
                state = visibleQueueState,
                onDismiss = { if (queueOwnerIsSelected(currentQueueOwner)) showingPlaybackQueueFor = null },
                onManageSavedPlaylists = {
                    if (showingPlaybackQueueFor == currentQueueOwner && queueOwnerIsSelected(currentQueueOwner)) {
                        val app = queueApplicationContext as? VortXApplication
                        val controller = app?.savedPlaylistStore
                        if (controller != null) {
                            savedPlaylistStore = controller
                            showingSavedPlaylistFor = currentQueueOwner
                            showingPlaybackQueueFor = null
                        }
                    }
                },
                onPlay = { entry ->
                    if (showingPlaybackQueueFor == currentQueueOwner && queueOwnerIsSelected(currentQueueOwner)) {
                        playbackQueue?.captureVisible(visibleQueueState, entry)?.let { openQueuePlay(it) }
                    }
                },
                onOrder = { action ->
                    if (showingPlaybackQueueFor == currentQueueOwner && queueOwnerIsSelected(currentQueueOwner)) {
                        playbackQueue?.toggleOrder(visibleQueueState, action)
                    }
                },
                onMove = { id, delta ->
                    if (showingPlaybackQueueFor == currentQueueOwner && queueOwnerIsSelected(currentQueueOwner)) {
                        playbackQueue?.moveVisible(visibleQueueState, id, delta)
                    }
                },
                onRemove = { id ->
                    if (showingPlaybackQueueFor == currentQueueOwner && queueOwnerIsSelected(currentQueueOwner)) {
                        playbackQueue?.removeVisible(visibleQueueState, id)
                    }
                },
                onRetry = {
                    if (queueOwnerIsSelected(currentQueueOwner)) playbackQueue?.retryLoad(currentQueueOwner)
                },
            )
        }
        val playlistOwner = showingSavedPlaylistFor
        val playlistStore = savedPlaylistStore
        if (playlistOwner != null && playlistStore != null && playlistOwner == currentQueueOwner) {
            BackHandler { showingSavedPlaylistFor = null }
            androidx.compose.ui.window.Dialog(
                onDismissRequest = { showingSavedPlaylistFor = null },
                properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false),
            ) {
                androidx.compose.runtime.key(playlistOwner) {
                    SavedPlaylistScreen(
                        store = playlistStore,
                        queue = requireNotNull(playbackQueue),
                        owner = playlistOwner,
                        ownerIsCurrent = selectedQueueOwner == playlistOwner,
                        visibleQueue = visibleQueueState,
                        policyEpoch = queuePolicyForComposition,
                        onOpenQueue = {
                            if (showingSavedPlaylistFor == playlistOwner && queueOwnerIsSelected(playlistOwner)) {
                                showingSavedPlaylistFor = null
                                showingPlaybackQueueFor = playlistOwner
                            }
                        },
                        onBack = { showingSavedPlaylistFor = null },
                    )
                }
            }
        }

        fun openStation(selected: LiveChannelVisit) {
            if (playing != null || detailGeneration != selected.generation || fileRecoveryPausedNow() ||
                !selected.vm.admitsChannel(selected, selected.item)) return
            val previous = detailGeneration
            openDetail(selected.item)
            if (detailGeneration != previous) liveVisit = selected.forRoute(detailGeneration)
        }
        val backups = rememberLiveBackupMenu(liveVisit, detail, playable, profileStore,
            onRoute = { detailGeneration == it && shellDestination == TvDestination.LIVE && showingPlaybackQueueFor == null &&
                !fileRecoveryPausedNow() },
            open = ::openStation,
        )
        if (playable != null) {
            playerVm?.let { com.vortx.android.ui.components.MovieFileDialog(it.movieFiles) }
            // The player is a separate early-return branch, so it must enter the TV Material scope here
            // rather than inheriting the browse shell's scope below. This keeps TV focus surfaces and their
            // pressed/selected locals available without changing the phone PlayerScreen host.
            TvMaterialTheme(colorScheme = tvDarkColorScheme()) {
            if (playable.privateSession != null) {
                PrivatePlayer(playable, playingEngineOverride, isTvPlayer = true) {
                    if (playing === playable) playing = null
                }
                return@TvMaterialTheme
            }
            // History identity for the engine playback session; an in-player episode switch advances it so
            // the finished episode's history session ends and the new episode's begins.
            var historyIdentity by remember(playable) {
                mutableStateOf(PlayerEpisodeHistoryIdentity(playable))
            }
            // Queue advancement and history share the SAME immutable original-owner witness.
            val historyOwnerToken = remember(historyIdentity) { repo.continueWatchingOwner() }
            val playbackHistory = remember(historyIdentity) {
                // The full owner token is captured SYNCHRONOUSLY at play launch (this remember runs once
                // per identity) and the repository verifies it under the owner fence when the async
                // begin executes -- any profile/account/principal/revision change in between fails
                // closed instead of retargeting the session.
                TvPlaybackHistorySession(historyIdentity, playbackSessions, historyOwnerToken)
            }
            DisposableEffect(historyIdentity, playerVm) {
                onDispose { playerVm?.recordLastStreamProgress(playbackHistory.lastProgress, force = true) }
            }
            val playerSourceState = if (playerVm != null) {
                playerVm.streams.collectAsStateWithLifecycle().value
            } else {
                null
            }
            val playerSourceOptions = remember(playerVm, playerSourceState) {
                playerVm?.playerSourceOptions() ?: PlayerSourceMenu.Empty
            }
            val playerQualityOptions = remember(playerVm, playerSourceState) {
                playerVm?.playerQualityOptions()
            }
            val playerEpisodeOptions = remember(playerVm, playerSourceState) {
                playerVm?.playerEpisodeOptions().orEmpty()
            }
            // A warm task belongs to this accepted episode and complete profile/source owner.
            // Disposing or replacing either cancels real I/O, not just its eventual publication.
            val keys = remember(appContext) { DebridKeys(appContext) }
            val playerDebridOwner = remember(sessionUiState, debridOwnerEpoch) {
                keys.ownerToken()?.let { "${it.identity}:${it.generation}" } ?: "unknown"
            }
            val playerOwnerKey = "${activeProfile?.id}:$detailSourceEpoch:$playerDebridOwner:${playerDetail?.type}:${playerDetail?.id}"
            val currentPlayerPrincipal = activeProfile?.id to playerDebridOwner
            val launchedPlayerPrincipal = remember(playable) { currentPlayerPrincipal }
            val launchedPlayerViewModel = remember(playable) { playerVm }
            DisposableEffect(launchedPlayerViewModel) {
                val release = launchedPlayerViewModel?.captureContinueWatchingExit()
                onDispose { release?.invoke() }
            }
            val preloadPolicy = remember(historyIdentity, playerOwnerKey) { NextEpisodePreloadPolicy() }
            val preloadScope = rememberCoroutineScope()
            val preloadTaskOwner = remember(historyIdentity, playerOwnerKey) {
                NextEpisodePreloadTaskOwner(preloadScope) { android.os.SystemClock.elapsedRealtime() }
            }
            fun cancelPreload() {
                preloadTaskOwner.cancel()
                preloadPolicy.invalidate()
            }
            LaunchedEffect(preloadTaskOwner, app) {
                app?.networkUse?.state?.collect { use ->
                    if (!use.online) {
                        preloadTaskOwner.pauseSpeculation(preloadPolicy)
                        launchedPlayerViewModel?.pauseNextVideoRead()
                    }
                }
            }
            DisposableEffect(historyIdentity, playerOwnerKey) {
                onDispose {
                    cancelPreload()
                    launchedPlayerViewModel?.stopNextVideo()
                }
            }
            var retryingSource by remember(playable) { mutableStateOf(false) }
            var recoveringNearEnd by remember(playable) { mutableStateOf(false) }
            var manualSourcePick by remember(playable) { mutableStateOf(false) }
            fun ownsReplacement(): Boolean = playing === playable && playerVm === launchedPlayerViewModel &&
                launchedPlayerPrincipal == currentPlayerPrincipal && repo.continueWatchingOwner() == historyOwnerToken &&
                playerVm?.isRouteAdmissionCurrent() == true
            var upNext by remember(historyIdentity) { mutableStateOf<Episode?>(null) }
            var downloadedUpNext by remember(playable) {
                mutableStateOf<Pair<Playable, CompletableDeferred<Boolean?>>?>(null)
            }
            var advancingEpisode by remember(playable) { mutableStateOf(false) }
            var episodeHandoffSequence by remember(playable) { mutableStateOf(0L) }
            var episodeResolveSequence by remember(playable) { mutableStateOf(0L) }
            var episodeHandoffRequest by remember(playable) { mutableStateOf<PlayerEpisodeHandoffRequest?>(null) }
            var retryResumePositionMs by remember(playable) { mutableStateOf(playable.startPositionMs) }
            var retryOpening by remember(historyIdentity) { mutableStateOf(false) }
            var openingMount by remember { mutableStateOf<Any?>(null) }
            val retryPlayback = if (playerVm != null) {
                playerVm.playback.collectAsStateWithLifecycle().value
            } else {
                Playback.Idle
            }
            fun exitPlayer() {
                cancelPreload()
                advancingEpisode = false
                episodeHandoffRequest = null
                retryingSource = false
                manualSourcePick = false
                autoAdvanceStreak[0] = 0
                returnToBrowse()
            }
            // The VM can rebuild its selected episode for another profile while the old file
            // is still mounted. Never advance/retry that file against the new viewer's route.
            LaunchedEffect(currentPlayerPrincipal, playerVm, advancingEpisode, retryingSource, playable) {
                if (launchedPlayerPrincipal != currentPlayerPrincipal ||
                    (launchedPlayerViewModel !== playerVm && (advancingEpisode || retryingSource))) {
                    exitPlayer()
                } else if (launchedPlayerViewModel !== playerVm) {
                    // Audio/source preference edits must not stop healthy mounted playback.
                    // Retire only continuation work; the rebuilt VM does not own this episode.
                    cancelPreload()
                }
            }
            LaunchedEffect(retryingSource, retryPlayback) {
                if (!retryingSource || playerVm == null || launchedPlayerViewModel !== playerVm || launchedPlayerPrincipal != currentPlayerPrincipal) return@LaunchedEffect
                when (val state = retryPlayback) {
                    is Playback.Ready -> {
                        if (playerVm.playback.value !== state) return@LaunchedEffect
                        if (!ownsReplacement() || !state.isAdmitted()) {
                            if (ownsReplacement() && playerVm.retryExpiredReady(state)) return@LaunchedEffect
                            playerVm.clearPlayback()
                            retryingSource = false
                            manualSourcePick = false
                            state.playable.playbackLease?.close()
                            return@LaunchedEffect
                        }
                        playerVm.acceptPlayerMount(state.playable)
                        playerVm.clearPlayback()
                        retryingSource = false
                        val replacement = if (manualSourcePick) {
                            state.playable.atSourceSwitchPosition(retryResumePositionMs, historyIdentity.playable).copy(userForcedSource = true)
                        } else state.playable
                        val start = replacement.episodeRetryStart(historyIdentity.playable, retryResumePositionMs, retryOpening)
                        openingMount = replacement.mountIdentity.takeIf { start != null && start > 0L }
                        playing = if (start != null) replacement.copy(startPositionMs = start) else replacement
                        manualSourcePick = false
                    }
                    is Playback.Failed -> {
                        playerVm.clearPlayback()
                        if (!ownsReplacement()) {
                            exitPlayer()
                        } else if (recoveringNearEnd) {
                            retryingSource = false
                        } else if (!manualSourcePick && !playerVm.retryNextSource(retryResumePositionMs)) {
                            manualSourcePick = true
                        }
                    }
                    Playback.Idle -> if (!manualSourcePick && playerVm.playback.value === Playback.Idle) {
                        if (!ownsReplacement()) exitPlayer()
                        else if (recoveringNearEnd) retryingSource = false else manualSourcePick = true
                    }
                    else -> Unit
                }
            }
            // D-pad Back pops the player back to the detail page rather than exiting the app.
            BackHandler(onBack = ::exitPlayer)
            val movieCompletion = com.vortx.android.ui.components.rememberMovieCompletion(historyIdentity.playable, historyOwnerToken)
            DisposableEffect(historyIdentity) {
                val beginHistory = playable.downloadedPlaybackAdmission == null || isDownloadedPlaybackAdmissionCurrent(playable)
                if (beginHistory) playbackHistory.begin()
                onDispose {
                    if (beginHistory) {
                        val completion = movieCompletion.value
                        playbackHistory.end { receipt -> completion?.accept(receipt) }
                    }
                }
            }
            val queueMount = remember(playable) { pendingQueuePlay?.takeIf { pendingQueueAccepted && it.ownsMount(playable) } }
            com.vortx.android.ui.episodes.BindEpisodeAdvance(playerVm, partyRoom,
                queueMount != null || !visibleQueueState?.entries.isNullOrEmpty(), historyIdentity.playable.watchPartyVideoId)
            DisposableEffect(queueMount) { onDispose { queueMount?.retireMount() } }
            fun chooseEpisodeSource(episodeId: String) {
                if (ownsReplacement() && !retryingSource) {
                    cancelPreload()
                    pendingQueuePlay = null
                    pendingQueueAccepted = false
                    pendingQueueAutomatic = false
                    pendingLibraryPlay = null
                    autoAdvanceStreak[0] = 0
                    playerVm?.showEpisodeSources(episodeId)
                    playing = null
                }
            }
            val episodeEnd = rememberEpisodeEnd(playerVm, historyIdentity) {
                ownsReplacement() && !advancingEpisode && !retryingSource && !manualSourcePick &&
                    queueMount == null && showingPlaybackQueueFor == null && visibleQueueState?.entries.isNullOrEmpty() &&
                    !fileRecoveryPausedNow() && canObserveLocalBuffering(partyRoom?.session?.state?.value?.phase, false)
            }
            PlayerScreen(
                watchPartyRoom = partyRoom,
                partySource = { playerVm?.partyAcceptedSource(it) },
                playable = playable,
                onMoviePresentation = movieCompletion.value?.coverage?.observe,
                onDownloadedNaturalEnd = downloadedEnd@{ ended, admission ->
                    fun isCurrent() = admission.isCurrent() && ended === playable && playing === playable &&
                        launchedPlayerPrincipal == currentPlayerPrincipal &&
                        repo.continueWatchingOwner() == historyOwnerToken && isDownloadedPlaybackOwnerCurrent(ended)
                    if (!isCurrent()) return@downloadedEnd false
                    val next = nextDownloadedPlayback(appContext, ended) ?: return@downloadedEnd false
                    if (!isCurrent() || !isDownloadedPlaybackAdmissionCurrent(next)) return@downloadedEnd false
                    val choice = CompletableDeferred<Boolean?>()
                    val offer = next to choice
                    downloadedUpNext = offer
                    try {
                        val automatic = choice.await() ?: return@downloadedEnd false
                        if (!isCurrent()) return@downloadedEnd false
                        val admittedNext = refreshDownloadedPlaybackAdmission(appContext, next) ?: return@downloadedEnd false
                        if (!isCurrent() || !isDownloadedPlaybackAdmissionCurrent(admittedNext)) return@downloadedEnd false
                        autoAdvanceStreak[0] = if (automatic) autoAdvanceStreak[0] + 1 else 0
                        playingEngineOverride = automaticEngineFor(admittedNext)
                        playingMeta = null
                        playing = admittedNext
                        true
                    } finally {
                        choice.cancel()
                        if (downloadedUpNext === offer) downloadedUpNext = null
                    }
                },
                liveChannels = playerChannelSteps(
                    liveVisit, playerDetail, playable, historyOwnerToken, profileStore,
                    onRoute = { detailGeneration == it && shellDestination == TvDestination.LIVE && !fileRecoveryPausedNow() },
                    ownsMount = { ownsReplacement() && !retryingSource && !manualSourcePick && !advancingEpisode &&
                        episodeHandoffRequest == null && showingPlaybackQueueFor == null },
                    liveBackups = backups?.takeIf { !retryingSource && !manualSourcePick && !advancingEpisode &&
                        episodeHandoffRequest == null && ownsReplacement() },
                    openRecent = ::openStation,
                    open = { vm, item -> openLiveItem(vm, item, null) },
                ),
                queueCount = visibleQueueState?.entries?.size ?: 0,
                onShowQueue = visibleQueueState?.let { {
                    if (queueOwnerIsSelected(currentQueueOwner)) showingPlaybackQueueFor = currentQueueOwner
                } },
                onQueueNaturalEnd = {
                    // PlayerScreen only invokes this after its original real-completion gates.
                    // A new profile/account or abandoned source may never advance this old file.
                    if (!ownsReplacement() || manualSourcePick || playerDetail == null || playingMeta?.id != playerDetail.id ||
                        playingMeta?.type != playerDetail.type || advancingEpisode || retryingSource ||
                        episodeHandoffRequest != null) {
                        false
                    } else {
                        val next = playbackQueue?.captureNext(visibleQueueState, historyOwnerToken,
                            queueMount, historyIdentity.playable)
                        if (next == null) false else {
                            cancelPreload()
                            openQueuePlay(next, automatic = true)
                        }
                    }
                },
                engineOverride = playingEngineOverride,
                autoAdvanceCount = autoAdvanceStreak[0],
                onBingePrompted = { autoAdvanceStreak[0] = 0 },
                sourceOptions = playerSourceOptions,
                qualityOptions = playerQualityOptions,
                episodeOptions = playerEpisodeOptions,
                browseHost = playerVm?.takeIf {
                    it.titleActionsAllowed && queueProfileForComposition?.isKids == false && !retryingSource && !manualSourcePick &&
                        (it.routeType == MediaType.MOVIE || it.routeType == MediaType.SERIES) &&
                        !advancingEpisode && pendingQueuePlay == null
                }?.let { vm ->
                    PlayerBrowseHost(vm, owner = historyOwnerToken, current = {
                        ownsReplacement() && !retryingSource && !manualSourcePick &&
                            !advancingEpisode && pendingQueuePlay == null &&
                            queueOwnerIsSelected(historyOwnerToken)
                    }, postPlayAllowed = {
                        queueMount == null && showingPlaybackQueueFor == null && episodeHandoffRequest == null &&
                            playbackQueue?.state?.value?.allowsPostPlay(historyOwnerToken) == true
                    }, open = { target ->
                        // PlayerScreen performs normal teardown first, including the final progress write.
                        if (playing == null && queueOwnerIsSelected(historyOwnerToken)) {
                            openDetail(target)
                        }
                    })
                },
                currentSource = playerVm?.currentPlayerSource(),
                automaticSwitches = { _ ->
                    if (ownsReplacement() && !retryingSource && !advancingEpisode) {
                        playerVm?.admittedAutomaticSwitches().orEmpty()
                    } else emptyList()
                },
                onEpisodeSources = ::chooseEpisodeSource,
                onSwitchSource = playerVm?.takeIf { it === launchedPlayerViewModel && !retryingSource }?.let { vm ->
                    { source, playAdmission, automatic ->
                        check(!retryingSource) { "Source retry in progress" }
                        check(launchedPlayerPrincipal == currentPlayerPrincipal) { "Playback owner changed" }
                        cancelPreload()
                        upNext = null
                        advancingEpisode = false
                        autoAdvanceStreak[0] = 0
                        try { vm.resolveSourceSwitch(source, playAdmission, automatic) } finally { cancelPreload() }
                    }
                },
                onSwitchEpisode = playerVm?.takeIf { it === launchedPlayerViewModel && !retryingSource }?.let { vm ->
                    { episodeId, playAdmission, automatic, advance, confirmedEnglish, resumeRequested, requestCurrent ->
                        check(!retryingSource) { "Source retry in progress" }
                        check(launchedPlayerPrincipal == currentPlayerPrincipal) { "Playback owner changed" }
                        upNext = null
                        val sequence = ++episodeResolveSequence
                        val identity = historyIdentity
                        val target = NextEpisodePreloadPolicy.Target(episodeId, identity.acceptedRevision)
                        advancingEpisode = true
                        try {
                            vm.resolveEpisodeSwitch(episodeId, playAdmission, automatic, advance, confirmedEnglish, requestCurrent, resumeRequested) { remaining, publication, current ->
                                preloadTaskOwner.handoff(preloadPolicy, target, publication, remaining) {
                                    requestCurrent() && ownsReplacement() && historyIdentity === identity &&
                                        sequence == episodeResolveSequence && !retryingSource && !manualSourcePick && current()
                                }
                            }
                        } finally {
                            if (sequence == episodeResolveSequence) advancingEpisode = false
                        }
                    }
                },
                episodeHandoffRequest = episodeHandoffRequest,
                episodeEnd = episodeEnd,
                onEpisodeHandoffQueued = { sequence ->
                    if (episodeHandoffRequest?.sequence == sequence) episodeHandoffRequest = null
                },
                onAudioIntentChanged = { intent ->
                    cancelPreload()
                    if (ownsReplacement()) launchedPlayerViewModel?.notePlaybackAudioIntent(intent)
                },
                onServerSourceSwitched = { replacement, acceptedRevision ->
                    if (ownsReplacement()) {
                        historyIdentity = advancePlayerEpisodeHistory(historyIdentity, replacement, acceptedRevision)
                    }
                },
                onEpisodeSwitched = { replacement, acceptedRevision, automatic ->
                    autoAdvanceStreak[0] = if (automatic) autoAdvanceStreak[0] + 1 else 0
                    historyIdentity = advancePlayerEpisodeHistory(
                        current = historyIdentity,
                        replacement = replacement,
                        acceptedRevision = acceptedRevision,
                    )
                },
                onSourcePresented = { video, progressOwner, heardLanguage, hasShown, repairLanguage ->
                    if (ownsReplacement()) {
                        playerVm?.confirmPresentedSource(video, progressOwner, heardLanguage, hasShown, repairLanguage)
                        episodeEnd.preload?.wake()
                    }
                },
                onBingeDimensions = { video, width, height ->
                    if (playing === playable && launchedPlayerViewModel === playerVm && launchedPlayerPrincipal == currentPlayerPrincipal && repo.continueWatchingOwner() == historyOwnerToken) {
                        playerVm?.recordBingeDimensions(video, width, height)
                        episodeEnd.preload?.wake()
                    }
                },
                onWarmNext = onWarmNext@{ positionMs, durationMs, playingVideo ->
                    if (!ownsReplacement() || advancingEpisode || retryingSource || manualSourcePick) return@onWarmNext null
                    if (launchedPlayerViewModel !== playerVm) return@onWarmNext null
                    if (launchedPlayerPrincipal != currentPlayerPrincipal) return@onWarmNext null
                    val vm = playerVm ?: return@onWarmNext null
                    if (playingVideo == null || !NextEpisodePreloadPolicy.isCommitted(positionMs, durationMs)) return@onWarmNext null
                    val next = vm.nextEpisode() ?: return@onWarmNext null
                    if (visibleQueueState?.entries.isNullOrEmpty()) {
                        vm.preloadNextVideo(playingVideo, next.id, positionMs, durationMs)
                    }
                    val target = NextEpisodePreloadPolicy.Target(next.id, historyIdentity.acceptedRevision)
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (preloadPolicy.isReady(target) && !vm.hasPreparedNextEpisode(next.id)) preloadPolicy.warmFailed(target, now)
                    // The warm the ready value got when it became ready: the only one it may get again.
                    val retained = vm.preparedNextRetained(next.id)
                    // The next episode's prefetch arm: the prepared value, read without claiming it, once it stays
                    // settled for the rest of this file. The guards above are the episode resolver's own; a queue
                    // that would take this end never arms.
                    val prefetch = BingePrefetchConfig.holdMs(positionMs, durationMs, RemoteConfig::isFeatureOn)
                        ?.takeIf { visibleQueueState?.entries.isNullOrEmpty() &&
                            preloadPolicy.isTransportSettled(target, retained) }
                        ?.let { vm.preparedNextForPrefetch(next.id, it) }
                    val attempt = preloadPolicy.evaluate(
                        target, positionMs, durationMs, now,
                        attemptTimeoutMs = vm.nextEpisodePreparationTimeoutMs(),
                        retained = retained,
                        readyForLookup = { vm.canPrepareNextEpisode(playingVideo, next.id) },
                    ) ?: return@onWarmNext prefetch
                    preloadTaskOwner.launch(
                        target = target,
                        attempt = attempt,
                        prepare = {
                            if (attempt.kind == NextEpisodePreloadPolicy.AttemptKind.REWARM) {
                                vm.rewarmPreparedNextEpisode(next.id)
                            } else {
                                vm.warmNextEpisode(next.id)
                            }
                        },
                        onComplete = { ready ->
                            val result = preloadPolicy.complete(attempt, ready, android.os.SystemClock.elapsedRealtime())
                            if (result == NextEpisodePreloadPolicy.Completion.READY) episodeEnd.preload?.wake()
                        },
                        timeoutMs = (attempt.deadlineMs - android.os.SystemClock.elapsedRealtime()).coerceAtLeast(0L),
                    )
                    // A warm attempt launched on this tick may still change the value: arm on a later tick.
                    null
                },
                onBack = ::exitPlayer,
                onTrailerRefused = { offer -> if (playing === playable) failedTrailer.value = offer },
                onError = ::exitPlayer,
                onEnded = {
                    if (!advancingEpisode && episodeHandoffRequest == null && playing === playable) {
                        val next = episodeEnd.next()
                        if (next != null) upNext = next else exitPlayer()
                    }
                },
                episodeRecoveryPending = retryingSource && recoveringNearEnd,
                resumePendingEpisode = openingMount != null && openingMount === playable.mountIdentity,
                onSourceFailed = if (playerVm != null && playerVm === launchedPlayerViewModel && !advancingEpisode && BadSourceAutoRetrySetting.isEnabled(appContext)) {
                    { positionMs, failed, nearEnd, resumePending ->
                        if (!ownsReplacement()) {
                            exitPlayer()
                        } else if (!retryingSource) {
                            cancelPreload()
                            advancingEpisode = false
                            retryResumePositionMs = positionMs
                            retryOpening = resumePending
                            recoveringNearEnd = nearEnd
                            retryingSource = true
                            if ((failed == null || !playerVm.retryDirectSource(failed, positionMs)) &&
                                !playerVm.retrySameSource(positionMs) && (nearEnd || !playerVm.retryNextSource(positionMs))) {
                                if (nearEnd) retryingSource = false else manualSourcePick = true
                            }
                        }
                    }
                } else {
                    null
                },
                onProgress = { point ->
                    playbackHistory.report(point)
                    if (ownsReplacement()) playerVm?.recordPlaybackProgress(point)
                },
                // TV player additions: the per-stream Share QR (a magnet for a torrent, else the raw URL) and
                // the 10-foot audio/subtitle language + forced-policy sheets and hidden-chrome D-pad skip pill.
                shareLink = if (playerVm?.titleActionsAllowed == false) null else tvStreamShareLink(playable),
                isTvPlayer = true,
            )
            downloadedUpNext?.let { (next, choice) ->
                UpNextOverlay(
                    episode = next.downloadedEndEpisode(), tv = true, offer = choice, interactive = episodeEnd.interactive,
                    current = { choice.isActive && playing === playable && launchedPlayerPrincipal == currentPlayerPrincipal &&
                        repo.continueWatchingOwner() == historyOwnerToken && isDownloadedPlaybackOwnerCurrent(playable) &&
                        isDownloadedPlaybackAdmissionCurrent(next) && !fileRecoveryPausedNow() },
                    onPlayNow = { choice.complete(false) },
                    onAutoAdvance = { choice.complete(true) },
                    onCancel = { choice.complete(null) },
                )
            }
            upNext?.let { next ->
                fun current() = upNext === next && episodeEnd.accepts(next)
                fun requestNext(automatic: Boolean) {
                    if (!current() || episodeHandoffRequest != null) return
                    upNext = null
                    episodeHandoffRequest = PlayerEpisodeHandoffRequest(++episodeHandoffSequence, next, automatic)
                }
                UpNextOverlay(
                    episode = next, tv = true, current = ::current, interactive = episodeEnd.interactive,
                    interaction = episodeEnd.interaction, offer = episodeEnd.terminal,
                    onPlayNow = { requestNext(automatic = false) },
                    onAutoAdvance = { requestNext(automatic = true) },
                    onChooseSource = { if (current()) chooseEpisodeSource(next.id) },
                    onCancel = { if (current()) exitPlayer() },
                    onRetire = {
                        if (upNext === next && playing === playable) {
                            upNext = null
                            if (episodeEnd.terminal?.invoke() == true) exitPlayer()
                        }
                    },
                )
            }
            if (manualSourcePick && playerVm != null && ownsReplacement()) {
                androidx.compose.ui.window.Dialog(
                    onDismissRequest = ::exitPlayer,
                    properties = androidx.compose.ui.window.DialogProperties(usePlatformDefaultWidth = false),
                ) {
                    ManualSourcePickOverlay(
                        candidates = playerVm.manualSourceOptions(),
                        menu = playerSourceOptions,
                        liveBackups = backups?.takeIf { ownsReplacement() && retryPlayback !is Playback.Resolving },
                        tv = true,
                        backupCurrent = { manualSourcePick && ownsReplacement() &&
                            playerVm.playback.value !is Playback.Resolving && playerVm.playback.value !is Playback.Ready },
                        resolving = retryPlayback is Playback.Resolving,
                        onPick = {
                            if (ownsReplacement()) {
                                partyRoom?.markManual(playerVm.selectedEpisodeId.value ?: playerVm.routeId)
                                playerVm.play(it)
                            }
                        },
                        onRefind = {
                            if (ownsReplacement()) {
                                playerVm.refreshSources()
                                playing = null
                            }
                        },
                        onClose = ::exitPlayer,
                    )
                }
            }
            }
            return@VortXTheme
        }

        // Home + Detail live under androidx.tv's own MaterialTheme so the focus-first tv-material `Surface`
        // tiles resolve their CompositionLocals (its ClickableSurfaceDefaults read the tv color scheme for
        // any default not passed explicitly). VortXTheme still supplies every VortX design token the content
        // reads (colors/type/spacing); the two themes coexist -- one owns tv-component defaults, the other
        // owns the brand tokens.
        CompositionLocalProvider(
            LocalCardTrailerPlayer provides if (!nativePickerHost || playing != null || activeProfile?.isKids != false ||
                profileStore?.needsPicker != false || fileRecoveryPausedNow()) null else { trailer ->
                if (playing == null && trailer.isTrailer && !fileRecoveryPausedNow()) {
                    playingEngineOverride = automaticEngineFor(trailer)
                    playingMeta = null
                    autoAdvanceStreak[0] = 0
                    playing = trailer
                }
            },
            LocalSavedPosters provides rememberSavedPosters(repo, pickerRoster),
        ) {
        ViewerPresentation(
            enabled = !fileRecoveryPausedNow(),
            profileScale = normalizeAppearanceTextScale(activeProfile?.textScale ?: 1.0).toFloat(),
        ) {
        TvMaterialTheme(colorScheme = tvDarkColorScheme()) {
            // The launch update prompt (sideload channel): floated over the browse/detail shell but never the
            // player (this block only composes when nothing is playing -- the player branch returns above).
            // Reads the SAME process-wide UpdateChecker the phone shell reads (armed in VortXApplication).
            UpdatePromptHost()
            val current = detail
            if (current != null) {
                val routeGeneration = detailGeneration
                val resume = pendingLocalResume
                val local = resume?.local
                if (resume != null && local != null && !resume.localChecked && resume.matches(current, routeGeneration)) {
                    LaunchedEffect(local) {
                        fun ownsRoute() = pendingLocalResume === resume &&
                            detailGeneration == local.detailGeneration && detail === local.item
                        fun canPlay() = ownsRoute() && playing == null && !fileRecoveryPausedNow() &&
                            !showPicker && profileStore?.needsPicker == false && resume.isCurrent()
                        val result = if (canPlay()) local.open(appContext) else DownloadedContinueWatchingResult.Unavailable
                        if (!ownsRoute()) return@LaunchedEffect
                        val accepted = canPlay() && result is DownloadedContinueWatchingResult.Ready &&
                            isDownloadedPlaybackAdmissionCurrent(result.playable)
                        pendingLocalResume = if (canPlay() && result == DownloadedContinueWatchingResult.Missing)
                            resume.copy(localChecked = true) else null
                        if (accepted) {
                            autoAdvanceStreak[0] = 0
                            playingEngineOverride = automaticEngineFor(result.playable)
                            playingMeta = null
                            playing = result.playable
                        }
                    }
                    ContinueWatchingProgress { if (pendingLocalResume === resume) retireLibraryPlayRoute() }
                    return@TvMaterialTheme
                }
                val libraryPlayRequest = pendingLibraryPlay
                val queuePlayRequest = pendingQueuePlay
                val queuePlayAutomatic = pendingQueueAutomatic
                keyedContent(current.type, current.id, detailGeneration) {
                    // The bounded owner also includes this visit's generation: a fresh Library Play
                    // cannot inherit an older selection, pending source or consumed auto-watch intent.
                    val mixLaunch = libraryPlayRequest?.mixLaunch
                    val detailVm: DetailViewModel = viewModel(
                        viewModelStoreOwner = detailVmOwner,
                        key = detailViewModelKey(
                            prefix = "tv-detail",
                            typeId = current.type.id,
                            mediaId = current.id,
                            ownerEpoch = detailSourceEpoch,
                            preferredEpisode = current.preferredEpisode,
                        ),
                        factory = StremioXViewModelFactory(
                            repo = repo,
                            detailArgs = StremioXViewModelFactory.DetailArgs(
                                current.type,
                                current.id,
                                current.name,
                                current.preferredEpisode,
                                current.continueWatchingAdmission,
                                continueWatchingCard = resume?.takeIf {
                                    it.localChecked && it.matches(current, detailGeneration) && it.isCurrent()
                                }?.item,
                                liveStation = liveVisit?.selectionFor(detailGeneration, current),
                                seriesMix = mixLaunch,
                                queueAdmission = queuePlayRequest?.let {
                                    com.vortx.android.player.queue.PlaybackQueuePolicy.openingCheck(appContext, repo, playbackQueue, it)
                                },
                            ),
                            appContext = appContext,
                        ),
                    )
                    fun acceptsMixEpisode(loaded: MetaDetail? = null) = mixLaunch?.acceptsMixEpisode(
                        detailVm.meta.value, detailVm.selectedEpisodeId.value, loaded) != false
                    // The page a VortX link opened takes the link's time, once. Watch stays the viewer's press.
                    val pageLink = linkRoute?.takeIf { it.isFor(current.type, current.id, routeGeneration) }
                    LaunchedEffect(detailVm, pageLink) {
                        val link = pageLink ?: return@LaunchedEffect
                        detailVm.offerLinkStart(link.link)
                    }
                    if (resume != null && resume.localChecked && resume.matches(current, routeGeneration)) {
                        ContinueWatchingLaunch(resume, detailVm,
                            current = {
                                pendingLocalResume === resume && detailGeneration == routeGeneration && detail === current &&
                                    playing == null && !fileRecoveryPausedNow() && !showPicker && profileStore?.needsPicker == false
                            },
                            cancel = { if (pendingLocalResume === resume) retireLibraryPlayRoute() },
                            finish = { if (pendingLocalResume === resume) pendingLocalResume = null },
                        ) { video, metadata ->
                            autoAdvanceStreak[0] = 0
                            playingEngineOverride = automaticEngineFor(video)
                            playingMeta = metadata.takeIf { detailVm.titleActionsAllowed }
                            playing = video
                        }
                        return@keyedContent
                    }
                    val preshowMovie = remember(current) { current.preshowPreview() }
                    TvDetailScreen(
                        liveBackups = backups,
                        viewModel = detailVm,
                        partyRoom = partyRoom,
                        preshowRoute = {
                            preshowMovie?.takeIf {
                                detail === current && detailGeneration == routeGeneration && playing == null && pageLink == null &&
                                    pendingQueuePlay == null && showingPlaybackQueueFor == null && pendingLibraryPlay == null &&
                                    pendingLocalResume == null && showingSavedPlaylistFor == null && !fileRecoveryPausedNow()
                            }
                        },
                        title = current.name,
                        onBack = {
                            if (routeGeneration == detailGeneration && detail === current) {
                                detailVm.abandonPlaybackRoute()
                                retireLibraryPlayRoute()
                                detailGeneration += 1
                                detail = castReturn.pop(current, routeGeneration, detailGeneration)
                            }
                        },
                        onOpenCastMatch = { target, admitted ->
                            if (routeGeneration == detailGeneration && detail === current &&
                                !fileRecoveryPausedNow() && playing == null && admitted()) {
                                openDetail(target)
                                if (detail === target) {
                                    castReturn.push(current, routeGeneration, target, detailGeneration, admitted)
                                }
                            }
                        },
                        onPlay = { resolved, loadedMeta, requestedEngine ->
                            if (resolved.privateSession != null) {
                                if (playing == null && detailGeneration == routeGeneration && detail?.type == current.type &&
                                    detail?.id == current.id && detailVm.isRouteAdmissionCurrent() && !fileRecoveryPausedNow() &&
                                    pendingQueuePlay == null && resolved.privateSession.current()) {
                                    playingEngineOverride = PlayerLaunchPolicy.effectivePreference(
                                        requested = requestedEngine, playable = resolved, mpvAvailable = MpvEngineFactory.isBundled,
                                    )
                                    playingMeta = null
                                    playing = resolved
                                } else resolved.privateSession.close()
                                return@TvDetailScreen
                            }
                            val request = pendingLibraryPlay
                            val currentRoute = detailGeneration == routeGeneration &&
                                detail?.type == current.type && detail?.id == current.id &&
                                (request == null || isLibraryPlayCurrent(request)) &&
                                (mixLaunch == null || (request?.mixLaunch === mixLaunch && !resolved.isTrailer && acceptsMixEpisode(loadedMeta))) &&
                                (queuePlayRequest == null || (pendingQueuePlay === queuePlayRequest &&
                                    PlaybackQueueAcceptedTarget.matches(queuePlayRequest.entry, loadedMeta,
                                        detailVm.selectedEpisodeId.value, resolved.isTrailer) &&
                                    (pendingQueueAccepted || playbackQueue?.accepts(queuePlayRequest) == true)))
                            if (currentRoute && detailVm.isRouteAdmissionCurrent()) {
                                // The original catalog route remains the lease witness after mount.
                                // Retire only this exact queue entry; a failed acknowledgement may not play.
                                val firstQueueMount = queuePlayRequest?.takeUnless { pendingQueueAccepted }
                                val firstQueueAcceptance = firstQueueMount != null
                                val acknowledged = queuePlayRequest == null || pendingQueueAccepted || run {
                                    pendingQueueAccepted = true
                                    if (playbackQueue?.consumeAfterAccepted(queuePlayRequest) == true) true else {
                                        pendingQueueAccepted = false
                                        false
                                    }
                                }
                                if (!acknowledged) {
                                    resolved.playbackLease?.close()
                                    return@TvDetailScreen
                                }
                                if (queuePlayRequest == null || !pendingQueueAutomatic) {
                                    autoAdvanceStreak[0] = 0
                                } else if (firstQueueAcceptance && queuePlayAutomatic) {
                                    autoAdvanceStreak[0] += 1
                                }
                                playingEngineOverride = PlayerLaunchPolicy.effectivePreference(
                                    requested = requestedEngine,
                                    playable = resolved,
                                    mpvAvailable = MpvEngineFactory.isBundled,
                                )
                                playingMeta = loadedMeta.takeIf { detailVm.titleActionsAllowed }
                                detailVm.acceptPlayerMount(resolved)
                                mixLaunch?.mounted(appScope)
                                firstQueueMount?.bindMount(resolved)
                                playing = resolved
                                // Keep the consumed Random request and original token live for lease
                                // admission/retries. Later edits affect future entries, not this stream.
                            } else resolved.playbackLease?.close()
                        },
                        autoWatch = pendingLibraryPlay?.let { request ->
                            !request.consumed && isLibraryPlayCurrent(request)
                        } == true,
                        autoWatchUserPlay = when {
                            queuePlayRequest != null && !queuePlayAutomatic -> libraryPlayRequest?.providerGesture
                            libraryPlayRequest?.randomPlay == true && !libraryPlayRequest.consumed -> libraryPlayRequest.providerGesture
                            else -> null
                        },
                        autoWatchAdmission = {
                            libraryPlayRequest != null && libraryPlayRequest.sameIntent(pendingLibraryPlay) &&
                                isLibraryPlayCurrent(libraryPlayRequest) && acceptsMixEpisode()
                        },
                        onAutoWatchConsumed = consume@{
                            val request = libraryPlayRequest ?: return@consume false
                            val ownsRoute = request.sameIntent(pendingLibraryPlay) &&
                                routeGeneration == detailGeneration &&
                                detail?.type == current.type && detail?.id == current.id
                            if (!ownsRoute || pendingLibraryPlay?.consumed != false) {
                                // An old composition must not consume or retire a replacement intent.
                                false
                            } else {
                                val admitted = isLibraryPlayCurrent(request) && acceptsMixEpisode()
                                if (admitted) {
                                    // Consumption changes only the one-shot flag, not its resolve witness.
                                    pendingLibraryPlay = request.copy(consumed = true)
                                } else {
                                    retireLibraryPlayRoute()
                                    detailVm.abandonPlaybackRoute()
                                }
                                admitted
                            }
                        },
                        onAutoWatchCancelled = {
                            val request = libraryPlayRequest
                            val admitted = detailGeneration == routeGeneration &&
                                detail?.type == current.type && detail?.id == current.id &&
                                (request == null || (request.sameIntent(pendingLibraryPlay) && isLibraryPlayCurrent(request))) &&
                                (queuePlayRequest == null || (pendingQueuePlay === queuePlayRequest &&
                                    queueOwnerIsSelected(currentQueueOwner)))
                            if (request != null && request.sameIntent(pendingLibraryPlay)) {
                                if (admitted && queuePlayRequest != null) {
                                    // Picking another source changes how this queued title resolves,
                                    // not which queue entry accepted playback must acknowledge.
                                    pendingLibraryPlay = request.copy(consumed = true)
                                    pendingQueueAutomatic = false
                                } else {
                                    pendingQueuePlay = null
                                    pendingQueueAccepted = false
                                    pendingQueueAutomatic = false
                                    pendingLibraryPlay = null
                                }
                                detailVm.abandonPlaybackRoute()
                            }
                            // A deliberate manual action owns the existing Detail; do not replace it.
                            admitted
                        },
                        onPlayDownloaded = { local, requestedEngine ->
                            if (playing == null && detailGeneration == routeGeneration &&
                                detail?.id == current.id && detail?.type == current.type &&
                                isDownloadedPlaybackAdmissionCurrent(local)) {
                                playingEngineOverride = PlayerLaunchPolicy.effectivePreference(
                                    requested = requestedEngine,
                                    playable = local,
                                    mpvAvailable = MpvEngineFactory.isBundled,
                                )
                                playingMeta = null
                                autoAdvanceStreak[0] = 0
                                playing = local
                            }
                        },
                        onQueueInteraction = {
                            val request = libraryPlayRequest
                            val admitted = detailGeneration == routeGeneration &&
                                detail?.type == current.type && detail?.id == current.id &&
                                (request == null || (request.sameIntent(pendingLibraryPlay) && isLibraryPlayCurrent(request))) &&
                                (queuePlayRequest == null || (pendingQueuePlay === queuePlayRequest &&
                                    queueOwnerIsSelected(currentQueueOwner)))
                            if (admitted) {
                                pendingQueuePlay = null
                                pendingQueueAccepted = false
                                pendingQueueAutomatic = false
                                pendingLibraryPlay = null
                                detailVm.abandonPlaybackRoute(preserveRandomEpisodePick = true)
                            }
                            admitted
                        },
                        queueCount = visibleQueueState?.entries?.size ?: 0,
                        queueAvailable = visibleQueueState?.ready == true && queueState?.let {
                            it.ready && it.owner == currentQueueOwner && it.entries.size < 100
                        } == true,
                        onQueueAdd = { loaded, episode, playNext ->
                            val owner = visibleQueueState?.owner
                            val selected = detailVm.selectedEpisodeId.value
                            appScope.launch {
                                val added = owner != null && playbackQueue != null &&
                                    com.vortx.android.player.queue.PlaybackQueuePolicy.addFromDetail(
                                        appContext, repo, playbackQueue, owner, loaded, episode, selected, playNext,
                                    ) {
                                        detailGeneration == routeGeneration && detail === current && queueOwnerIsSelected(owner) &&
                                            detailVm.isRouteAdmissionCurrent() && loaded.id == current.id && loaded.type == current.type &&
                                            detailVm.selectedEpisodeId.value == selected &&
                                            (detailVm.meta.value as? com.vortx.android.ui.UiState.Success)?.data === loaded
                                    }
                                if (!added && detailGeneration == routeGeneration && detail === current) {
                                    android.widget.Toast.makeText(appContext, com.vortx.android.R.string.playlist_add_failed,
                                        android.widget.Toast.LENGTH_SHORT).show()
                                }
                            }
                        },
                        onShowQueue = visibleQueueState?.let { {
                            if (queueOwnerIsSelected(currentQueueOwner)) showingPlaybackQueueFor = currentQueueOwner
                        } },
                        // A Person-page filmography tile (opened from the detail's cast rail) resolves a
                        // title and opens it as a fresh detail, reusing the SAME detail slot the browse wall
                        // uses -- the couch analogue of the phone actor -> film walk.
                        onOpenTitle = {
                            retireLibraryPlayRoute()
                            detailGeneration += 1
                            detail = it
                        },
                        // A page a VortX link opened lands on Watch once it is ready, unless the viewer has moved.
                        focusWatchWhenReady = pageLink != null,
                    )
                }
            } else {
                // The browse layer: the left-rail shell over the five top-level surfaces (Home / Discover /
                // Library / Search / Settings). It sits UNDER this detail/player block, so opening a title
                // from ANY surface routes through the same `detail` slot and the existing Home -> Detail ->
                // Play flow is unchanged.
                // The ambient screen wraps only the browse shell: playback, a title page and the profile picker
                // replace it, so ambient can never show over them; open sheets and alerts hold it back too.
                TvAmbientHost(
                    repo = repo,
                    auth = auth,
                    blocked = fileRecoveryPausedNow() || unavailableContinueWatching != null ||
                        showingPlaybackQueueFor != null || showingSavedPlaylistFor != null,
                    onResume = ::openAmbientResume,
                ) {
                    TvShell(
                        partyRoom = partyRoom,
                        onLiveItem = ::openLiveItem,
                        onCalendarStation = { vm, item, key ->
                            com.vortx.android.ui.components.calendarVisit(vm, item, key, detailGeneration,
                                LiveTVPreferences.shared(queueApplicationContext), profileStore)?.let(::openStation)
                        },
                        onOpenProfilePickerTools = if (shellDestination == TvDestination.SETTINGS)
                            pickerRestoreStatusEntryAction(syncManager, pickerToolsModel.controller.restoreAvailable,
                                fileRecoveryPausedNow, pickerToolsModel::openRestoreStatus)
                        else null,
                        onProfileSelected = {
                            retireLibraryPlayRoute()
                            profileSelection = it
                        },
                        repo = repo,
                        auth = auth,
                        destination = shellDestination,
                        onDestinationChange = {
                            retireLibraryPlayRoute()
                            shellDestination = it
                        },
                        searchFocusRestoreSignal = searchFocusRestoreSignal,
                        onRestoreSearchFocus = { searchFocusRestoreSignal++ },
                        onImportedCollections = ::openImportedCollections,
                        importedCollectionsOpen = importedCollectionsEntry != null,
                        importedFromHome = importedFromHome,
                        importedReturnSignal = importedReturnSignal,
                        onItem = { openDetail(it) },
                        onLocalResume = { openDetail(it, tryLocalResume = true) },
                        onRandomPlay = { item, gesture -> openLibraryPlay(item, randomPlay = true, providerGesture = gesture) },
                        onMixPlay = mix@{ launch ->
                            if (playing != null || detail != null || fileRecoveryPausedNow() || !launch.current()) return@mix false
                            openLibraryPlay(launch.item, randomPlay = true, providerGesture = launch.gesture)
                            val request = pendingLibraryPlay?.takeIf { it.providerGesture === launch.gesture }
                                ?: return@mix false
                            pendingLibraryPlay = request.copy(mixLaunch = launch)
                            true
                        },
                        // A finished download plays straight into the shared player slot (no detail page), the same
                        // slot a streamed source resolves into. Clears any stale detail meta so the player reads the
                        // local file, not a previous title's badges.
                        onPlayLocal = { local ->
                            val downloaded = local.downloadedPlaybackAdmission != null
                            if (playing == null && detail == null && !fileRecoveryPausedNow() &&
                                local.privateSession?.current() != false &&
                                local.providerIsCurrent() && (!downloaded || isDownloadedPlaybackAdmissionCurrent(local))) {
                                retireLibraryPlayRoute()
                                autoAdvanceStreak[0] = 0
                                playingEngineOverride = automaticEngineFor(local)
                                playingMeta = null
                                playing = local
                            }
                        },
                        syncManager = syncManager,
                    )
                }
            }
        }
        }
        }
    }
}

/**
 * Owns the TV shell's history callbacks for one [Playable]. Trailers receive no history handle, so
 * periodic progress, the player's final progress callback, and composition disposal cannot reach the
 * resident feature's history session. Ordinary playables retain the existing ordered lifecycle.
 */
internal class TvPlaybackHistorySession(
    historyIdentity: PlayerEpisodeHistoryIdentity,
    private val playbackSessions: PlaybackSessionLifecycle,
    /// The full ContinueWatchingOwner-grade token captured at play launch. Begin hands exactly this
    /// token (with the bound media context) to the repository, whose owner fence fails closed on any
    /// profile/account/principal/route/revision change since capture -- never retargets.
    private val ownerToken: ContinueWatchingOwner?,
) {
    private val handle = if (historyIdentity.playable.isTrailer) null else playbackSessions.newHandle()
        .takeIf { historyIdentity.playable.privateSession == null && !historyIdentity.playable.isLive }

    /// The immutable playback identity captured at construction (the TV port of Apple binding the
    /// launch `PlaybackMeta` once). Begin hands exactly this context to the repository, so later
    /// shell or engine state changes cannot retarget the session's history writes.
    private val boundContext = if (historyIdentity.playable.isTrailer) null else historyIdentity.playable.playbackContext

    private val progress = handle?.let { com.vortx.android.player.PlaybackProgressCache(playbackSessions, it) }
    private val localProgressOwner = java.util.UUID.randomUUID().toString()
    internal val lastProgress: com.vortx.android.player.PlayerProgressSnapshot? get() = progress?.snapshot

    fun begin() {
        val activeHandle = handle ?: return
        playbackSessions.begin(activeHandle, boundContext, ownerToken)
    }

    fun report(positionMs: Long, durationMs: Long) = report(
        com.vortx.android.player.PlayerProgressSnapshot(localProgressOwner, positionMs, durationMs))

    fun report(point: com.vortx.android.player.PlayerProgressSnapshot) {
        progress?.report(point)
    }

    fun end(onDurableWatch: (com.vortx.android.data.DurableWatchedPlaybackReceipt) -> Unit = {}) {
        progress?.end(onDurableWatch)
    }
}

/// The raw usable link this stream can be shared to a phone as, or null when there is nothing shareable. A
/// torrent's loopback URL (`127.0.0.1:PORT/...`) is meaningless on another device, so a magnet URI is rebuilt
/// from its 40-hex info-hash; a direct or resolved-debrid HTTP(S) stream shares its own URL; a local offline
/// download (a `file://` URL) and a loopback with no extractable hash share nothing. Mirrors Apple's in-player
/// `shareLink`, which is what the TV player's QR row encodes.
private fun tvStreamShareLink(playable: Playable): String? {
    if (playable.privateSession != null || playable.isTrailer) return null
    val url = playable.url
    if (playable.isTorrent) {
        val hash = TV_INFO_HASH_REGEX.find(url)?.value ?: return null
        return "magnet:?xt=urn:btih:${hash.lowercase()}"
    }
    return if (url.startsWith("http://", ignoreCase = true) || url.startsWith("https://", ignoreCase = true)) {
        url
    } else {
        null
    }
}

private val TV_INFO_HASH_REGEX = Regex("[0-9a-fA-F]{40}")
