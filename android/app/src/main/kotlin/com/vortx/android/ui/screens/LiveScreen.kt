package com.vortx.android.ui.screens

import com.vortx.android.ui.components.LiveMultiview
import com.vortx.android.ui.components.LiveOnDemandBrowser
import com.vortx.android.ui.components.LiveTransferPanel
import com.vortx.android.ui.components.LiveBackupEditor
import com.vortx.android.ui.components.LiveRecordLibraryButton
import com.vortx.android.ui.components.LiveHistoryButton
import com.vortx.android.ui.components.LocalLiveRecordViewModel
import com.vortx.android.ui.components.LiveLockEditor
import com.vortx.android.ui.components.LiveSettingsGate
import com.vortx.android.ui.components.rememberLiveBackupAccess
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import com.vortx.android.ui.components.LiveNumberOverlay
import com.vortx.android.ui.components.rememberLiveNumberInput
import com.vortx.android.ui.components.rememberLiveNumbers
import androidx.compose.foundation.border
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import com.vortx.android.R
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveStationBoard
import com.vortx.android.ui.components.visibilityMessage
import com.vortx.android.iptv.LiveTVPreferences
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.iptv.key
import com.vortx.android.iptv.legacyKey
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.EmptyState
import com.vortx.android.ui.components.ErrorState
import com.vortx.android.ui.components.LiveChannelMenu
import com.vortx.android.ui.components.LiveChannelEditor
import com.vortx.android.ui.components.LocalLiveStationBoard
import com.vortx.android.ui.components.LocalLiveTileNumbers
import com.vortx.android.ui.components.rememberLiveBoard
import com.vortx.android.ui.components.unreadableLiveBoard
import com.vortx.android.ui.components.FixtureViewer
import com.vortx.android.ui.components.guideListingText
import com.vortx.android.ui.components.guideStationText
import com.vortx.android.ui.components.LocalFixtureViewer
import com.vortx.android.ui.components.LocalLiveBoardCurrent
import com.vortx.android.ui.components.rememberLiveHistoryAccess
import com.vortx.android.ui.components.LiveReminderBanner
import com.vortx.android.ui.components.LoadingRail
import com.vortx.android.ui.components.RailHeader
import com.vortx.android.ui.components.liveChannelActions
import com.vortx.android.ui.components.rememberDueReminder
import com.vortx.android.ui.components.rememberLiveTVPreferences
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

/// Live TV: the engine's live-TV / channel / events catalogs rendered as rows of square CHANNEL TILES,
/// distinct from the 2:3 poster rails the rest of the app uses. The Android port of Apple's `iOSLiveView`:
/// channel art is a logo on a neutral card (not box-art), tapping a channel opens the shared
/// [DetailScreen] (whose live branch plays through the existing player), and [LiveGuideScreen] shows the same
/// channels against time. Above the add-on rows sit the profile's own Favourites and Recent channels with a
/// Previous chip, and a reminder that falls due shows as a banner at the top. Touch and hold a channel to add or
/// remove the favourite. When no installed add-on exposes a live catalog the screen
/// nudges the user to the Add-ons tab rather than showing a blank surface.
@Composable
fun LiveScreen(viewModel: LiveViewModel, onItem: (MetaItem, String) -> Unit, modifier: Modifier = Modifier) {
    com.vortx.android.ui.components.GuideSettingsSource(viewModel)
    val state by viewModel.state.collectAsStateWithLifecycle()
    val boardOwner by viewModel.boardOwner.collectAsStateWithLifecycle()
    when (val s = state) {
        is UiState.Loading -> LiveLoadingColumn(modifier)
        is UiState.Error -> ErrorState(s.message, onRetry = viewModel::retry, modifier = modifier)
        is UiState.Success ->
            if (s.data.isEmpty() && boardOwner == null) {
                // Mirrors Apple `iOSLiveView.emptyState`: no CTA, just a nudge -- switching to the Add-ons
                // tab is owned by the shell, so this stays guidance rather than a button.
                EmptyState(
                    "No Live TV add-ons installed. Install an add-on that provides live TV, channels, or " +
                        "events in Settings > Add-ons and its channels will show up here.",
                    modifier,
                )
            } else {
                val publisher = boardOwner ?: return LiveLoadingColumn(modifier)
                val live = rememberLiveTVPreferences(publisher)
                val openedFor = live.state.collectAsStateWithLifecycle().value
                val lockRevision = live.liveLocks?.changes?.collectAsStateWithLifecycle()?.value
                val current = {
                    live.liveLocks?.changes?.value === lockRevision &&
                        viewModel.isCurrentBoard(s, publisher, openedFor.profileId) &&
                        live.isCurrent(openedFor, publisher) && live.state.value.layoutRevision == openedFor.layoutRevision
                }
                if (!current()) return LiveLoadingColumn(modifier)
                var showGuide by rememberSaveable { mutableStateOf(false) }
                val board = rememberLiveBoard(s.data, live, openedFor, publisher, current) ?: return LiveLoadingColumn(modifier)
                if (board === unreadableLiveBoard) return ErrorState(stringResource(R.string.live_station_read_error),
                    onRetry = viewModel::retry, modifier = modifier)
                var locking by remember(board) { mutableStateOf(false) }
                var editing by remember(board) { mutableStateOf(false) }
                val backupAccess = rememberLiveBackupAccess(publisher)
                var onDemand by remember(board, backupAccess) { mutableStateOf(false) }
                var transfer by remember(board, backupAccess) { mutableStateOf(false) }
                var multiview by remember(board, backupAccess) { mutableStateOf(false) }
                var editingBackups by remember(board, backupAccess, openedFor.backupRevision) { mutableStateOf(false) }
                // The tile, guide, Previous and reminders all lead to source selection.
                val open: (LiveStationBoard.Listing) -> Unit = { listing ->
                    if (current() && live.isCurrent(openedFor) && current()) onItem(listing.item, listing.channel.key)
                }
                androidx.compose.runtime.key(publisher, openedFor.binding) {
                    CompositionLocalProvider(LocalLiveBoardCurrent provides current, LocalLiveStationBoard provides board,
                        LocalLiveRecordViewModel provides viewModel,
                        LocalFixtureViewer provides backupAccess?.let { FixtureViewer(publisher, it) }) {
                        if (onDemand && backupAccess != null) {
                            LiveSettingsGate(publisher, false, modifier, current, { onDemand = false }) { allowed ->
                                LiveOnDemandBrowser(viewModel, s, live, openedFor, publisher, backupAccess, allowed,
                                    tv = false, modifier = modifier, open = onItem) { onDemand = false }
                            }
                        } else if (transfer && backupAccess != null) {
                            LiveSettingsGate(publisher, false, modifier, current, { transfer = false }) { allowed ->
                                LiveTransferPanel(viewModel, s, board, live, openedFor, publisher, { backupAccess() && allowed() },
                                    tv = false, modifier = modifier) { transfer = false }
                            }
                        } else if (multiview && backupAccess != null) {
                            LiveMultiview(viewModel, s, board, publisher, backupAccess, tv = false) { multiview = false }
                        } else if (locking) {
                            LiveLockEditor(publisher, s.data, board, false, modifier) { locking = false }
                        } else if (editingBackups && backupAccess != null) {
                            LiveSettingsGate(publisher, false, modifier, current, { editingBackups = false }) { allowed ->
                                LiveBackupEditor(viewModel, s, board, live, openedFor, publisher, { backupAccess() && allowed() },
                                    tv = false, modifier = modifier) { editingBackups = false }
                            }
                        } else if (editing) {
                            LiveSettingsGate(publisher, false, modifier, current, { editing = false }) { allowed ->
                                CompositionLocalProvider(LocalLiveBoardCurrent provides allowed) {
                                    LiveChannelEditor(board, live, openedFor, publisher, tv = false, modifier = modifier) { editing = false }
                                }
                            }
                        } else if (showGuide && board.channels.isNotEmpty()) {
                            val channels = board.channels
                            LiveGuideScreen(
                                channels = channels,
                                onOpen = { channel -> board.byKey[channel.key]?.let(open) },
                                onBack = { showGuide = false },
                            )
                        } else {
                            val numbers = rememberLiveNumbers(board.channels, live, openedFor, current)
                            val input = rememberLiveNumberInput(numbers) { board.byKey[it.key]?.let(open) }
                            BackHandler(enabled = input.isShowing) { input.cancel() }
                            Box(modifier.fillMaxSize().onPreviewKeyEvent {
                                it.type == KeyEventType.KeyDown && input.onKey(it.nativeKeyEvent.keyCode)
                            }) {
                                CompositionLocalProvider(LocalLiveTileNumbers provides numbers.byKey) {
                                    LiveContent(board, live, open, Modifier, onGuide = { input.cancel(); showGuide = true },
                                        onLocks = { input.cancel(); if (current()) locking = true },
                                        onOpenRecordings = input::cancel,
                                        onDemand = backupAccess?.let { allowed -> {
                                            input.cancel()
                                            if (allowed() && current()) onDemand = true
                                        } },
                                        onTransfer = backupAccess?.let { allowed -> {
                                            input.cancel()
                                            if (allowed() && current()) transfer = true
                                        } },
                                        onMultiview = backupAccess?.let { allowed -> {
                                            input.cancel()
                                            if (allowed() && current()) multiview = true
                                        } },
                                        onManage = { input.cancel(); if (current()) editing = true },
                                        onBackups = backupAccess?.let { allowed -> {
                                            input.cancel()
                                            if (allowed() && current()) editingBackups = true
                                        } })
                                }
                                LiveNumberOverlay(input, Modifier.align(Alignment.TopEnd).padding(VortXTheme.spacing.edge))
                            }
                        }
                    }
                }
            }
    }
}

@Composable
private fun LiveContent(
    board: LiveStationBoard,
    live: LiveTVPreferences,
    open: (LiveStationBoard.Listing) -> Unit,
    modifier: Modifier,
    onGuide: () -> Unit,
    onOpenRecordings: () -> Unit,
    onDemand: (() -> Unit)?,
    onTransfer: (() -> Unit)?,
    onMultiview: (() -> Unit)?,
    onManage: () -> Unit,
    onLocks: () -> Unit,
    onBackups: (() -> Unit)?,
) {
    val current = LocalLiveBoardCurrent.current
    val rows = board.rows
    val byKey = board.byKey
    val state by live.state.collectAsStateWithLifecycle()
    val due = rememberDueReminder(live)
    val favourites = remember(state.favourites, byKey) { board.favourites(state.favourites) }
    val history = rememberLiveHistoryAccess(live, state)
    val recents = if (history?.invoke() == true) remember(state.recents, byKey) { board.saved(state.recents) } else emptyList()
    val previous = state.previousKey?.takeIf { history?.invoke() == true }?.let { byKey[it] }
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(top = VortXTheme.spacing.md, bottom = VortXTheme.spacing.xl),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.lg),
    ) {
        if (due != null) {
            val (reminder, now) = due
            item(key = "live-reminder") {
                val target = remember(board, reminder) { board.reminderTarget(reminder) }
                val available = target != null
                LiveReminderBanner(reminder, now, Modifier.padding(horizontal = VortXTheme.spacing.edge).fillMaxWidth(), available = available) {
                    if (available) {
                        Chip(stringResource(R.string.live_watch), selected = true, leadingIcon = VortXIcons.playFill, onClick = {
                            live.watchReminder(reminder) { target?.takeIf { current() } }?.let(open)
                        })
                    }
                    Chip(stringResource(R.string.live_dismiss), selected = !available, onClick = { live.dismissReminder(reminder) })
                }
            }
        }
        // The schedule view (every channel down the side, programmes across time) and the previous channel.
        item(key = "live-chips") {
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = VortXTheme.spacing.edge),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            ) {
                if (board.channels.isNotEmpty()) Chip(stringResource(R.string.live_guide_title), false, onGuide)
                if (onDemand != null) Chip(stringResource(R.string.live_vod_title), false, onDemand)
                if (onMultiview != null && board.channels.isNotEmpty()) {
                    Chip(stringResource(R.string.live_wall_title), false, onMultiview)
                }
                if (board.playlists.isNotEmpty()) Chip(stringResource(R.string.live_manage_channels), false, onManage)
                if (board.lockSources.isNotEmpty()) Chip(stringResource(R.string.live_locks), false, onLocks)
                if (onBackups != null && board.channels.isNotEmpty()) {
                    Chip(stringResource(R.string.live_backups), false, onBackups)
                }
                if (onTransfer != null && board.channels.isNotEmpty()) {
                    Chip(stringResource(R.string.live_transfer_title), false, onTransfer)
                }
                LiveRecordLibraryButton(tv = false, beforeOpen = onOpenRecordings)
                LiveHistoryButton(live, state, history, tv = false)
                if (previous != null) {
                    val description = stringResource(R.string.live_previous_description, guideStationText(previous.channel))
                    Chip(stringResource(R.string.live_previous, guideStationText(previous.channel)), selected = false, leadingIcon = VortXIcons.back,
                        onClick = { if (history?.invoke() == true) open(previous) }, modifier = Modifier.semantics { contentDescription = description })
                }
            }
        }
        (board.visibilityMessage() ?: R.string.live_vod_no_live.takeIf { board.channels.isEmpty() })?.let { message ->
            item(key = "live-hidden") {
                Text(stringResource(message), style = VortXTheme.type.body,
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.edge))
            }
        }
        if (favourites.isNotEmpty()) {
            item(key = "live-favourites") { ChannelRail(stringResource(R.string.live_favourites), favourites, state, live, open) }
        }
        if (recents.isNotEmpty()) {
            item(key = "live-recents") {
                ChannelRail(stringResource(R.string.live_recent_channels), recents, state, live) {
                    if (history?.invoke() == true) open(it)
                }
            }
        }
        items(rows, key = { it.id }) { row ->
            ChannelRail(row.title, row.items, state, live, open)
        }
    }
}

/// One Live row: a titled, horizontally-scrolling band of square [ChannelTile]s. The twin of `PosterRail`
/// for live content -- same header language, but square channel tiles instead of 2:3 poster cards.
@Composable
internal fun ChannelRail(
    title: String,
    items: List<LiveStationBoard.Listing>,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    open: (LiveStationBoard.Listing) -> Unit,
) {
    Column {
        RailHeader(title = guideListingText(title))
        LazyRow(
            contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            items(items, key = { item -> item.channel.key }) { item ->
                ChannelTile(item.item, item.channel, state, live, onClick = { open(item) })
            }
        }
    }
}

/// A square (1:1) channel tile: the channel's logo (preferred) or poster, fit on a neutral surface card so
/// logos with transparency / odd aspect ratios read cleanly -- channels rarely have box-art, so a `fit` on
/// a surface beats a `fill` crop. The channel name sits below, like a poster card. Mirrors Apple's
/// `iOSLiveView.ChannelTile`. A star marks a favourite; touch and hold (or a TalkBack action) adds or removes it.
@Composable
private fun ChannelTile(item: MetaItem, channel: LiveGuideChannel, state: LiveTVPreferences.State, live: LiveTVPreferences, onClick: () -> Unit) {
    val colors = VortXTheme.colors
    // Logo first (the channel mark), else poster; both are channel-identifying art.
    val name = guideStationText(channel)
    val caption = LocalLiveTileNumbers.current[channel.key]?.let { "$it · $name" } ?: name
    val artUrl = item.logo?.takeUnless { it.isBlank() } ?: item.poster?.takeUnless { it.isBlank() }
    val key = state.favouriteKey(channel)
    var menuOpen by remember(state.binding, channel.key) { mutableStateOf(false) }
    val actions = liveChannelActions(channel, state, live)
    Column(
        modifier = Modifier
            .width(CHANNEL_TILE_SIZE.dp)
            .combinedClickable(onClick = onClick, onLongClick = { menuOpen = true })
            .semantics { customActions = actions },
    ) {
        LiveChannelMenu(menuOpen, { menuOpen = false }, channel, state, live)
        Box(
            modifier = Modifier
                .size(CHANNEL_TILE_SIZE.dp)
                .clip(VortXShapes.card)
                .background(colors.control)
                .border(0.5.dp, colors.hairline, VortXShapes.card),
            contentAlignment = Alignment.Center,
        ) {
            // The fallback broadcast glyph sits behind the art, so an art-less channel (or a logo that
            // fails to load) still reads as a channel rather than an empty card.
            Icon(
                imageVector = VortXIcons.live,
                contentDescription = null,
                tint = colors.textTertiary,
                modifier = Modifier.size(32.dp),
            )
            if (artUrl != null && name == channel.name) {
                AsyncImage(
                    model = artUrl,
                    contentDescription = null,
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize().padding(VortXTheme.spacing.sm),
                )
            }
            if (key in state.favourites) {
                Icon(
                    imageVector = VortXIcons.starFill,
                    contentDescription = stringResource(R.string.live_favourite),
                    tint = colors.accentBright,
                    modifier = Modifier.align(Alignment.TopEnd).padding(6.dp).size(18.dp),
                )
            }
        }
        Text(
            text = caption,
            style = VortXTheme.type.label.copy(color = colors.textSecondary),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(top = 6.dp),
        )
    }
}

@Composable
private fun LiveLoadingColumn(modifier: Modifier) {
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(top = VortXTheme.spacing.xl, bottom = VortXTheme.spacing.xl),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xl),
    ) {
        items(List(3) { it }) { LoadingRail(title = "Loading Live TV") }
    }
}

/// Square-tile side, in dp. Roughly the phone poster width (124dp) so a Live row shares the browse rhythm.
private const val CHANNEL_TILE_SIZE = 124
