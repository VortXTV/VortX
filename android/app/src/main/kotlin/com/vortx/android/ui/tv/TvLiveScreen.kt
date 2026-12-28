package com.vortx.android.ui.tv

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
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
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
import com.vortx.android.ui.components.LiveNumberOverlay
import com.vortx.android.ui.components.LiveReminderBanner
import com.vortx.android.ui.components.liveChannelActions
import com.vortx.android.ui.components.rememberDueReminder
import com.vortx.android.ui.components.rememberLiveNumberInput
import com.vortx.android.ui.components.rememberLiveNumbers
import com.vortx.android.ui.components.rememberLiveTVPreferences
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.delay

/// The 10-foot Live TV wall: a cinematic hero band that follows the focused channel, over D-pad-focus
/// rows of square CHANNEL TILES. The Android TV port of Apple's tvOS `LiveView`: driven by the SAME engine
/// board (via [LiveViewModel], which keeps only the live-TV / channel / events catalogs), channel art is a
/// logo on a neutral surface card, and selecting a channel opens the shared [TvDetailScreen] whose live
/// branch plays through the existing player. The TV guide ([TvLiveGuideScreen]) shows the same channels
/// against time. Above the add-on rows sit the profile's own Favourites and Recent channels with a Previous
/// chip; a reminder that falls due shows as a banner at the top of the rows. Hold Select on a channel to add or
/// remove the favourite; the remote's number keys jump to a channel by its guide number. Empty state nudges to
/// the Add-ons screen rather than a blank surface.
@Composable
fun TvLiveScreen(viewModel: LiveViewModel, onItem: (MetaItem, String) -> Unit, modifier: Modifier = Modifier) {
    com.vortx.android.ui.components.GuideSettingsSource(viewModel)
    val state by viewModel.state.collectAsStateWithLifecycle()
    val boardOwner by viewModel.boardOwner.collectAsStateWithLifecycle()
    when (val s = state) {
        is UiState.Loading -> TvLoading(modifier)
        is UiState.Error -> TvError(s.message, onRetry = viewModel::retry, modifier = modifier)
        is UiState.Success ->
            if (s.data.isEmpty() && boardOwner == null) {
                TvEmpty(
                    "No Live TV add-ons installed. Install an add-on that provides live TV, channels, or " +
                        "events in Settings > Add-ons and its channels will show up here.",
                    modifier,
                )
            } else {
                val publisher = boardOwner ?: return TvLoading(modifier)
                val live = rememberLiveTVPreferences(publisher)
                val openedFor = live.state.collectAsStateWithLifecycle().value
                val lockRevision = live.liveLocks?.changes?.collectAsStateWithLifecycle()?.value
                val current = {
                    live.liveLocks?.changes?.value === lockRevision &&
                        viewModel.isCurrentBoard(s, publisher, openedFor.profileId) &&
                        live.isCurrent(openedFor, publisher) && live.state.value.layoutRevision == openedFor.layoutRevision
                }
                if (!current()) return TvLoading(modifier)
                var showGuide by remember { mutableStateOf(false) }
                val board = rememberLiveBoard(s.data, live, openedFor, publisher, current) ?: return TvLoading(modifier)
                if (board === unreadableLiveBoard) return TvError(stringResource(R.string.live_station_read_error),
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
                // The wall, guide and remote share the same visible lineup.
                val channels = board.channels
                androidx.compose.runtime.key(publisher, openedFor.binding) {
                    CompositionLocalProvider(LocalLiveBoardCurrent provides current, LocalLiveStationBoard provides board,
                        LocalLiveRecordViewModel provides viewModel,
                        LocalFixtureViewer provides backupAccess?.let { FixtureViewer(publisher, it) }) {
                        if (onDemand && backupAccess != null) {
                            LiveSettingsGate(publisher, true, modifier, current, { onDemand = false }) { allowed ->
                                LiveOnDemandBrowser(viewModel, s, live, openedFor, publisher, backupAccess, allowed,
                                    tv = true, modifier = modifier, open = onItem) { onDemand = false }
                            }
                        } else if (transfer && backupAccess != null) {
                            LiveSettingsGate(publisher, true, modifier, current, { transfer = false }) { allowed ->
                                LiveTransferPanel(viewModel, s, board, live, openedFor, publisher, { backupAccess() && allowed() },
                                    tv = true, modifier = modifier) { transfer = false }
                            }
                        } else if (multiview && backupAccess != null) {
                            LiveMultiview(viewModel, s, board, publisher, backupAccess, tv = true) { multiview = false }
                        } else if (locking) {
                            LiveLockEditor(publisher, s.data, board, true, modifier) { locking = false }
                        } else if (editingBackups && backupAccess != null) {
                            LiveSettingsGate(publisher, true, modifier, current, { editingBackups = false }) { allowed ->
                                LiveBackupEditor(viewModel, s, board, live, openedFor, publisher, { backupAccess() && allowed() },
                                    tv = true, modifier = modifier) { editingBackups = false }
                            }
                        } else if (editing) {
                            LiveSettingsGate(publisher, true, modifier, current, { editing = false }) { allowed ->
                                CompositionLocalProvider(LocalLiveBoardCurrent provides allowed) {
                                    LiveChannelEditor(board, live, openedFor, publisher, tv = true, modifier = modifier) { editing = false }
                                }
                            }
                        } else if (showGuide && board.channels.isNotEmpty()) {
                            TvLiveGuideScreen(
                                channels = channels,
                                onOpen = { channel -> board.byKey[channel.key]?.let(open) },
                                onBack = { showGuide = false },
                            )
                        } else {
                            val numbers = rememberLiveNumbers(channels, live, openedFor, current)
                            val numberInput = rememberLiveNumberInput(numbers) { channel -> board.byKey[channel.key]?.let(open) }
                            BackHandler(enabled = numberInput.isShowing) { numberInput.cancel() }
                            Box(
                                modifier = modifier
                                    .fillMaxSize()
                                    .onPreviewKeyEvent { event -> event.type == KeyEventType.KeyDown && numberInput.onKey(event.nativeKeyEvent.keyCode) },
                            ) {
                                CompositionLocalProvider(LocalLiveTileNumbers provides numbers.byKey) {
                                    TvLiveContent(board, live, open, Modifier, onGuide = { numberInput.cancel(); showGuide = true },
                                        onLocks = { numberInput.cancel(); if (current()) locking = true },
                                        onOpenRecordings = numberInput::cancel,
                                        onDemand = backupAccess?.let { allowed -> {
                                            numberInput.cancel()
                                            if (allowed() && current()) onDemand = true
                                        } },
                                        onTransfer = backupAccess?.let { allowed -> {
                                            numberInput.cancel()
                                            if (allowed() && current()) transfer = true
                                        } },
                                        onMultiview = backupAccess?.let { allowed -> {
                                            numberInput.cancel()
                                            if (allowed() && current()) multiview = true
                                        } },
                                        onManage = {
                                            numberInput.cancel()
                                            if (current()) editing = true
                                        }, onBackups = backupAccess?.let { allowed -> {
                                            numberInput.cancel()
                                            if (allowed() && current()) editingBackups = true
                                        } })
                                }
                                LiveNumberOverlay(numberInput, Modifier.align(Alignment.TopEnd).padding(TvDimens.edge))
                            }
                        }
                    }
                }
            }
    }
}

/** One titled row on the wall: the profile's Favourites or Recent channels, or an add-on's catalog. */
internal data class TvLiveRail(val id: String, val title: String, val items: List<LiveStationBoard.Listing>)

@Composable
private fun TvLiveContent(
    board: LiveStationBoard,
    live: LiveTVPreferences,
    onItem: (LiveStationBoard.Listing) -> Unit,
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
    val colors = VortXTheme.colors
    val current = LocalLiveBoardCurrent.current
    val rows = board.rows
    val byKey = board.byKey
    val state by live.state.collectAsStateWithLifecycle()
    val due = rememberDueReminder(live)
    val history = rememberLiveHistoryAccess(live, state)
    val previous = state.previousKey?.takeIf { history?.invoke() == true }?.let { byKey[it] }
    val favouritesTitle = stringResource(R.string.live_favourites)
    val recentsTitle = stringResource(R.string.live_recent_channels)
    val canShowHistory = history?.invoke() == true
    val rails = remember(rows, byKey, state.favourites, state.recents, canShowHistory, favouritesTitle, recentsTitle) {
        buildList {
            board.favourites(state.favourites).takeIf { it.isNotEmpty() }?.let { add(TvLiveRail("live-favourites", favouritesTitle, it)) }
            if (canShowHistory) board.saved(state.recents).takeIf { it.isNotEmpty() }?.let { add(TvLiveRail("live-recents", recentsTitle, it)) }
            rows.forEach { if (it.items.isNotEmpty()) add(TvLiveRail(it.id, it.title, it.items)) }
        }
    }
    var heroItem by remember(board) {
        mutableStateOf(rows.firstOrNull { it.items.isNotEmpty() }?.items?.firstOrNull())
    }
    val firstCardFocus = remember { FocusRequester() }
    var hasReceivedFocus by remember { mutableStateOf(false) }
    val heroHeight = (LocalConfiguration.current.screenHeightDp * 0.5f).dp.coerceIn(280.dp, 460.dp)

    Column(modifier = modifier.fillMaxSize().background(colors.canvas)) {
        if (rails.isNotEmpty()) TvLiveHero(heroItem, modifier = Modifier.fillMaxWidth().height(heroHeight))
        LazyColumn(
            modifier = Modifier.fillMaxWidth().weight(1f),
            contentPadding = PaddingValues(top = TvDimens.rowGap, bottom = TvDimens.edge),
            verticalArrangement = Arrangement.spacedBy(TvDimens.rowGap),
        ) {
            if (due != null) {
                val (reminder, now) = due
                item(key = "live-reminder") {
                    val target = remember(board, reminder) { board.reminderTarget(reminder) }
                    val available = target != null
                    LiveReminderBanner(reminder, now, Modifier.padding(horizontal = TvDimens.edge).fillMaxWidth(), available = available) {
                        if (available) {
                            TvFilterChip(stringResource(R.string.live_watch), selected = true, leadingIcon = VortXIcons.playFill, onClick = {
                                live.watchReminder(reminder) { target?.takeIf { current() } }?.let(onItem)
                            })
                        }
                        TvFilterChip(stringResource(R.string.live_dismiss), selected = !available, onClick = { live.dismissReminder(reminder) })
                    }
                }
            }
            // The schedule view (every channel down the side, programmes across time) and the previous channel.
            item(key = "live-chips") {
                Row(
                    modifier = Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = TvDimens.edge),
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                ) {
                    if (board.channels.isNotEmpty()) TvFilterChip(stringResource(R.string.live_guide_title), false, onGuide)
                    if (onDemand != null) TvFilterChip(stringResource(R.string.live_vod_title), false, onDemand,
                        modifier = if (rails.isEmpty() && board.playlists.isEmpty() && board.lockSources.isEmpty())
                            Modifier.focusRequester(firstCardFocus) else Modifier)
                    if (onMultiview != null && board.channels.isNotEmpty()) {
                        TvFilterChip(stringResource(R.string.live_wall_title), false, onMultiview)
                    }
                    if (board.playlists.isNotEmpty()) {
                        TvFilterChip(stringResource(R.string.live_manage_channels), false, onManage,
                            modifier = if (rails.isEmpty()) Modifier.focusRequester(firstCardFocus) else Modifier)
                    }
                    if (board.lockSources.isNotEmpty()) {
                        TvFilterChip(stringResource(R.string.live_locks), false, onLocks,
                            modifier = if (rails.isEmpty() && board.playlists.isEmpty()) Modifier.focusRequester(firstCardFocus)
                                else Modifier)
                    }
                    if (onBackups != null && board.channels.isNotEmpty()) {
                        TvFilterChip(stringResource(R.string.live_backups), false, onBackups)
                    }
                    if (onTransfer != null && board.channels.isNotEmpty()) {
                        TvFilterChip(stringResource(R.string.live_transfer_title), false, onTransfer)
                    }
                    LiveRecordLibraryButton(tv = true, beforeOpen = onOpenRecordings)
                    LiveHistoryButton(live, state, history, tv = true, beforeOpen = onOpenRecordings)
                    if (previous != null) {
                        val description = stringResource(R.string.live_previous_description, guideStationText(previous.channel))
                        TvFilterChip(stringResource(R.string.live_previous, guideStationText(previous.channel)), selected = false, leadingIcon = VortXIcons.back,
                            onClick = { if (history?.invoke() == true) onItem(previous) }, modifier = Modifier.semantics { contentDescription = description })
                    }
                }
            }
            (board.visibilityMessage() ?: R.string.live_vod_no_live.takeIf { board.channels.isEmpty() })?.let { message ->
                item(key = "live-hidden") {
                    Text(stringResource(message), style = VortXTheme.type.body,
                        modifier = Modifier.padding(horizontal = TvDimens.edge))
                }
            }
            itemsIndexed(rails, key = { _, rail -> rail.id }) { index, rail ->
                TvChannelRow(
                    rail = rail,
                    state = state,
                    live = live,
                    onItem = { if (rail.id != "live-recents" || history?.invoke() == true) onItem(it) },
                    onFocused = { item ->
                        hasReceivedFocus = true
                        heroItem = item
                    },
                    firstCardFocus = if (index == 0) firstCardFocus else null,
                )
            }
        }
    }

    // Seed D-pad focus on the first channel so a fresh entry lands somewhere actionable (a TV has no touch
    // to bootstrap focus). The delay lets the LazyColumn/LazyRow lay out and attach the first card's node
    // before requestFocus -- without it requestFocus throws (swallowed) and the wall lands with no focus,
    // unusable by remote. Matches TvHomeScreen's seed pattern.
    LaunchedEffect(rows.firstOrNull()?.id) {
        delay(120)
        if (!hasReceivedFocus) runCatching { firstCardFocus.requestFocus() }
    }
}

/// The featured hero band: the focused channel's art under a dual scrim (left fade for legibility, bottom
/// fade to canvas), with the bottom-left name block. The 10-foot analogue of the phone tile's quieter
/// presentation, and the Live twin of the Home `TvHero`.
@Composable
private fun TvLiveHero(listing: LiveStationBoard.Listing?, modifier: Modifier) {
    val item = listing?.item
    val name = listing?.let { guideStationText(it.channel) }
    val colors = VortXTheme.colors
    Box(modifier = modifier) {
        TvBackdrop(
            url = if (listing?.channel?.name == name) item?.background ?: item?.logo ?: item?.poster else null,
            seed = item?.id ?: "vortx-live",
            modifier = Modifier.fillMaxSize(),
        )
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Brush.horizontalGradient(0f to colors.canvas, 0.6f to Color.Transparent)),
        )
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Brush.verticalGradient(0.35f to Color.Transparent, 1f to colors.canvas)),
        )
        if (name != null) {
            Column(
                modifier = Modifier
                    .align(Alignment.BottomStart)
                    .fillMaxWidth(0.6f)
                    .padding(start = TvDimens.edge, end = TvDimens.edge, bottom = TvDimens.edge),
            ) {
                Text(text = "LIVE TV", style = VortXTheme.type.eyebrow)
                Text(
                    text = name,
                    style = VortXTheme.type.hero,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(top = VortXTheme.spacing.xs),
                )
            }
        }
    }
}

/// One titled focus row of square [TvChannelCard]s: the D-pad moves focus left/right within the row and
/// up/down between rows; the focused channel drives the hero via [onFocused].
@Composable
internal fun TvChannelRow(
    rail: TvLiveRail,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    onItem: (LiveStationBoard.Listing) -> Unit,
    onFocused: (LiveStationBoard.Listing) -> Unit,
    firstCardFocus: FocusRequester?,
) {
    Column(modifier = Modifier.focusGroup()) {
        Text(
            text = guideListingText(rail.title),
            style = VortXTheme.type.sectionTitle,
            modifier = Modifier.padding(start = TvDimens.edge, bottom = VortXTheme.spacing.sm),
        )
        LazyRow(
            contentPadding = PaddingValues(horizontal = TvDimens.edge),
            horizontalArrangement = Arrangement.spacedBy(TvDimens.cardGap),
        ) {
            itemsIndexed(rail.items, key = { _, it -> it.channel.key }) { i, item ->
                TvChannelCard(
                    item = item.item,
                    channel = item.channel,
                    state = state,
                    live = live,
                    onClick = { onItem(item) },
                    onFocused = { onFocused(item) },
                    focusRequester = if (i == 0) firstCardFocus else null,
                )
            }
        }
    }
}

/// A D-pad-focusable square (1:1) channel tile: the channel's logo (preferred) or poster, fit on a neutral
/// surface card. Built on androidx.tv's `Surface` so focus scales it up, lights the accent-bright ring, and
/// fires [onClick] on the D-pad center key. Mirrors Apple tvOS `LiveView.ChannelTile`. Holding Select opens the
/// channel's menu (favourite); TalkBack offers the same as an action. A star marks a favourite.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvChannelCard(
    item: MetaItem,
    channel: LiveGuideChannel,
    state: LiveTVPreferences.State,
    live: LiveTVPreferences,
    onClick: () -> Unit,
    onFocused: () -> Unit,
    focusRequester: FocusRequester?,
) {
    val colors = VortXTheme.colors
    val name = guideStationText(channel)
    val caption = LocalLiveTileNumbers.current[channel.key]?.let { "$it · $name" } ?: name
    val artUrl = item.logo?.takeUnless { it.isBlank() } ?: item.poster?.takeUnless { it.isBlank() }
    var focused by remember { mutableStateOf(false) }
    var menuOpen by remember(state.binding, channel.key) { mutableStateOf(false) }
    val key = state.favouriteKey(channel)
    val actions = liveChannelActions(channel, state, live)
    Column(modifier = Modifier.width(TvDimens.posterWidth)) {
        LiveChannelMenu(menuOpen, { menuOpen = false }, channel, state, live)
        Surface(
            onClick = onClick,
            onLongClick = { menuOpen = true },
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(1f)
                .semantics { customActions = actions; contentDescription = caption }
                .onFocusChanged {
                    focused = it.isFocused
                    if (it.isFocused) onFocused()
                }
                .then(if (focusRequester != null) Modifier.focusRequester(focusRequester) else Modifier),
            shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.card),
            colors = ClickableSurfaceDefaults.colors(
                containerColor = colors.control,
                contentColor = colors.textPrimary,
                focusedContainerColor = colors.control,
                focusedContentColor = colors.textPrimary,
                disabledContainerColor = colors.control,
            ),
            scale = ClickableSurfaceDefaults.scale(focusedScale = TvDimens.focusScale),
            border = ClickableSurfaceDefaults.border(
                focusedBorder = Border(
                    border = BorderStroke(TvDimens.focusBorder, colors.accentBright),
                    shape = VortXShapes.card,
                ),
            ),
        ) {
            Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                Icon(
                    imageVector = VortXIcons.live,
                    contentDescription = null,
                    tint = colors.textTertiary,
                    modifier = Modifier.size(44.dp),
                )
                if (artUrl != null && name == channel.name) {
                    AsyncImage(
                        model = artUrl,
                        contentDescription = null,
                        contentScale = ContentScale.Fit,
                        modifier = Modifier.fillMaxSize().padding(VortXTheme.spacing.md),
                    )
                }
                if (key in state.favourites) {
                    Icon(
                        imageVector = VortXIcons.starFill,
                        contentDescription = stringResource(R.string.live_favourite),
                        tint = colors.accentBright,
                        modifier = Modifier.align(Alignment.TopEnd).padding(10.dp).size(24.dp),
                    )
                }
            }
        }
        Text(
            text = caption,
            style = VortXTheme.type.cardTitle.copy(
                color = if (focused) colors.textPrimary else colors.textPrimary.copy(alpha = 0.85f),
            ),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(top = 8.dp),
        )
    }
}
