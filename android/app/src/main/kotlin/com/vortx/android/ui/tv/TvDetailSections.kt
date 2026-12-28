package com.vortx.android.ui.tv

import androidx.compose.foundation.border
import com.vortx.android.ratings.VortXRatingsClient
import com.vortx.android.ratings.MdbListRatings
import com.vortx.android.ratings.EpisodeScores
import androidx.compose.foundation.BorderStroke
import com.vortx.android.person.TMDBPersonClient
import androidx.compose.ui.graphics.Brush
import androidx.compose.runtime.setValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.key
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.res.stringResource
import com.vortx.android.R
import androidx.compose.runtime.getValue
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.background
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
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import coil3.compose.AsyncImage
import com.vortx.android.model.Episode
import com.vortx.android.model.DownloadRecord
import com.vortx.android.downloads.downloadedEpisode
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.person.CastMember
import com.vortx.android.person.PersonSeed
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.forSpeech
import com.vortx.android.ui.screens.PersonScreen
import com.vortx.android.ui.screens.spoilerVeiled
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.viewmodel.PersonViewModel
import com.vortx.android.ui.details.DetailPage
import com.vortx.android.ui.details.EpisodeReadingControl
import com.vortx.android.ui.details.readingScores
import com.vortx.android.ui.components.EpisodeNavigation
import com.vortx.android.ui.components.EpisodeNavigationControls
import com.vortx.android.ui.components.EpisodeOrder
import com.vortx.android.ui.components.EpisodePrefixAction
import com.vortx.android.ui.components.EpisodePrefixButton
import com.vortx.android.ui.components.EpisodeVisit
import com.vortx.android.ui.components.episodeOrderTarget
import com.vortx.android.ui.components.episodeRailTargetIndex
import com.vortx.android.ui.components.episodeGridPageStart
import kotlinx.coroutines.yield

internal data class TvSeasonPosterTarget(val scrollTo: Int?, val usePoster: Boolean)

internal fun tvSeasonPosterTarget(seasons: List<Int>, selected: Int, visibleKeys: List<Any>): TvSeasonPosterTarget {
    val index = seasons.indexOf(selected)
    return when {
        seasons.size <= 1 || index < 0 -> TvSeasonPosterTarget(null, false)
        selected in visibleKeys -> TvSeasonPosterTarget(null, true)
        else -> TvSeasonPosterTarget(index, false)
    }
}

/// The 10-foot season picker + episode browser for the TV Detail page, the couch analogue of the phone
/// `DetailScreen`'s `SeasonSelector` + `EpisodeRow` list and the mirror of Apple `app/SourcesTV/DetailView`.
/// It renders OVER the SAME [com.vortx.android.ui.viewmodel.DetailViewModel] the phone drives -- the season
/// list is the ViewModel's `selectedSeason`, choosing a season calls [onSelectSeason]
/// ([DetailViewModel.selectSeason]) and choosing an episode calls [onSelectEpisode]
/// ([DetailViewModel.selectEpisode]), so the hero Watch/Resume button and the source list retarget to that
/// episode exactly as they do on the phone.
///
/// PER-PROFILE HISTORY: the per-episode and per-season watched toggles route straight into
/// [onToggleWatched]/[onMarkSeasonWatched] ([DetailViewModel.setVideoWatched]/[setSeasonWatched]), which write
/// through the SAME `CatalogRepository` seam the phone uses. That seam is where the main-profile-via-engine /
/// overlay-profile-via-local-overlay split is enforced by the engine repository; this UI
/// never touches history directly, so an overlay profile can never mutate the account library from the couch.
@Composable
internal fun TvSeasonEpisodeSection(
    detail: MetaDetail,
    catalogId: String?,
    episodeChoices: com.vortx.android.ui.episodes.EpisodeChoices?,
    onEditEpisodes: () -> Boolean,
    visit: EpisodeVisit,
    visitCurrent: () -> Boolean,
    numbering: com.vortx.android.ui.episodes.EpisodeOrderAccess? = null,
    onJumpEpisode: (Episode) -> Unit,
    readingPage: DetailPage,
    castMembers: List<CastMember>,
    onPerson: (PersonSeed) -> Unit,
    spoilerSafe: Boolean,
    revealedEpisodeIds: Set<String>,
    onRevealEpisode: (String) -> Unit,
    selectedSeason: Int?,
    selectedEpisodeId: String?,
    focusRestoreEpisodeId: String? = null,
    focusRestoreRevision: Int = 0,
    onSelectSeason: (Int) -> Unit,
    onSelectEpisode: (String) -> Unit,
    onToggleWatched: ((Episode, Boolean) -> Unit)?,
    onMarkSeasonWatched: ((Int, Boolean) -> Unit)?,
    onMarkThrough: EpisodePrefixAction? = null,
    downloads: List<DownloadRecord> = emptyList(),
    playDownloaded: (DownloadRecord) -> Unit = {},
) {
    val seasons = remember(detail.videos) {
        detail.videos.map { it.season }.distinct().sorted()
    }
    val activeSeason = selectedSeason ?: seasons.firstOrNull() ?: detail.videos.firstOrNull()?.season ?: 1
    val episodeScores by key(catalogId, activeSeason) {
        produceState<Map<Int, EpisodeScores>>(emptyMap()) {
            if (catalogId != null) value = VortXRatingsClient.episodes(catalogId, activeSeason) ?: emptyMap()
        }
    }
    val navigation = remember(visit, detail.videos, spoilerSafe, detail.watchedVideoIds, revealedEpisodeIds,
        episodeScores, readingPage.options.hideText) {
        EpisodeNavigation(detail.videos, activeSeason, spoilerSafe, detail.watchedVideoIds, revealedEpisodeIds, episodeScores,
            hideSynopsis = readingPage.options.hideText)
    }
    var order by remember(visit) { mutableStateOf(EpisodeOrder.ASCENDING) }
    val visibleOrder = if (order == EpisodeOrder.RATING && !navigation.canRate) EpisodeOrder.ASCENDING else order
    val episodes = remember(navigation, visibleOrder, episodeChoices, episodeChoices?.reveal) {
        val rows = navigation.ordered(visibleOrder)
        episodeChoices?.visible(rows) ?: rows
    }
    val posterFocus = remember(visit) { FocusRequester() }
    val seasonActionFocus = remember(visit) { FocusRequester() }
    val posterRow = rememberLazyListState()
    val posterTarget by remember(posterRow, seasons, activeSeason) {
        derivedStateOf {
            tvSeasonPosterTarget(seasons, activeSeason, posterRow.layoutInfo.visibleItemsInfo.map { it.key })
        }
    }
    // An address jump can skip dozens of unmounted posters. Only the jump moves the strip.
    // If the viewer later scrolls it away, Up must still have a mounted destination.
    LaunchedEffect(visit, seasons, focusRestoreRevision) {
        posterTarget.scrollTo?.let { posterRow.scrollToItem(it) }
    }
    val seasonFocus = when {
        posterTarget.usePoster -> posterFocus
        onMarkSeasonWatched != null -> seasonActionFocus
        else -> FocusRequester.Default
    }
    val episodeFocusRequesters = remember(visit) { List(TV_EPISODE_PAGE) { FocusRequester() } }
    val seasonPosters by key(catalogId) {
        produceState(emptyMap<Int, String>()) {
            if (catalogId != null) value = runCatching { TMDBPersonClient.seasonPosters(catalogId) }.getOrDefault(emptyMap())
        }
    }
    // The season as a grid, one page of rows at a time: the page holding the current episode first, and
    // Previous / Next step a page. Only one page of cards is ever built, so a long season stays light.
    var pageStart by remember(visit) { mutableIntStateOf(0) }
    var orderTarget by remember(visit, focusRestoreEpisodeId, focusRestoreRevision, selectedEpisodeId) {
        mutableStateOf<String?>(null)
    }
    LaunchedEffect(visit, orderTarget, focusRestoreEpisodeId, focusRestoreRevision, selectedEpisodeId, episodes) {
        val ids = episodes.map { it.id }
        val index = episodeRailTargetIndex(ids, orderTarget ?: focusRestoreEpisodeId ?: selectedEpisodeId)
            ?: episodeRailTargetIndex(ids, selectedEpisodeId) ?: return@LaunchedEffect
        pageStart = episodeGridPageStart(index, TV_EPISODE_PAGE)
        withFrameNanos { }
        yield()
        if (index in pageStart until pageStart + TV_EPISODE_PAGE) {
            runCatching { episodeFocusRequesters[index - pageStart].requestFocus() }
        }
    }
    val start = pageStart.coerceAtMost(episodeGridPageStart(episodes.lastIndex, TV_EPISODE_PAGE))
    val page = episodes.subList(start, minOf(start + TV_EPISODE_PAGE, episodes.size))
    val seasonAllWatched = navigation.natural.isNotEmpty() && navigation.natural.all { it.id in detail.watchedVideoIds }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = TvDimens.rowGap),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        Text(
            text = "Episodes",
            style = VortXTheme.type.sectionTitle,
            modifier = Modifier.padding(horizontal = TvDimens.edge),
        )

        if (seasons.size > 1) {
            LazyRow(
                state = posterRow,
                contentPadding = PaddingValues(horizontal = TvDimens.edge, vertical = VortXTheme.spacing.xs),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                items(seasons, key = { it }) { season ->
                    val inSeason = detail.videos.filter { it.season == season }
                    TvSeasonPosterTile(
                        season = season,
                        poster = seasonPosters[season],
                        fallback = detail.poster,
                        selected = season == activeSeason,
                        complete = inSeason.isNotEmpty() && inSeason.all { it.id in detail.watchedVideoIds },
                        onClick = { onSelectSeason(season) },
                        modifier = if (season == activeSeason) Modifier.focusRequester(posterFocus) else Modifier,
                    )
                }
            }
        }

        // Bulk mark-the-season control (mirrors the phone SeasonSelector's season-level toggle).
        if (onMarkSeasonWatched != null && navigation.natural.isNotEmpty()) {
            Row(
                modifier = Modifier.padding(horizontal = TvDimens.edge),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            ) {
                TvFilterChip(
                    label = if (seasonAllWatched) "Mark season unwatched" else "Mark season watched",
                    selected = false,
                    onClick = { onMarkSeasonWatched(activeSeason, !seasonAllWatched) },
                    modifier = Modifier.focusRequester(seasonActionFocus),
                )
                navigation.natural.firstNotNullOfOrNull { downloadedEpisode(downloads, it) }?.let { record ->
                    TvFilterChip("Play Downloaded Season", false, onClick = { playDownloaded(record) })
                }
            }
        }

        com.vortx.android.ui.episodes.EpisodeChoiceControls(
            episodeChoices, tv = true, manual = onEditEpisodes, modifier = Modifier.padding(horizontal = TvDimens.edge),
        )
        EpisodeNavigationControls(
            navigation, visit, visibleOrder, tv = true, isCurrent = visitCurrent, numbering = numbering,
            onOrder = { choice ->
                order = choice
                val rows = navigation.ordered(choice)
                orderTarget = episodeOrderTarget(episodeChoices?.visible(rows) ?: rows,
                    focusRestoreEpisodeId, selectedEpisodeId)
            },
            onJump = onJumpEpisode,
            modifier = Modifier.padding(horizontal = TvDimens.edge),
        )
        if (episodes.size > TV_EPISODE_PAGE) {
            Row(
                modifier = Modifier.padding(horizontal = TvDimens.edge),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TvFilterChip("Previous episodes", false, enabled = start > 0, onClick = {
                    pageStart = (start - TV_EPISODE_PAGE).coerceAtLeast(0)
                })
                TvFilterChip("Next episodes", false, enabled = start + TV_EPISODE_PAGE < episodes.size, onClick = {
                    pageStart = start + TV_EPISODE_PAGE
                })
                Text(
                    text = "Episodes ${start + 1}–${start + page.size} of ${episodes.size}",
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                )
            }
        }
        Column(
            modifier = Modifier.padding(horizontal = TvDimens.edge),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.lg),
        ) {
            page.chunked(TV_EPISODE_COLUMNS).forEachIndexed { rowIndex, row ->
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
                    row.forEachIndexed { column, episode ->
                        val index = rowIndex * TV_EPISODE_COLUMNS + column
                        val watched = episode.id in detail.watchedVideoIds
                        val preview = TvEpisodePreview(episode, spoilerSafe, watched, episode.id in revealedEpisodeIds,
                            hasGuests = readingPage.options.showCredits() &&
                                !detail.information?.episode(episode)?.guests.isNullOrEmpty() && readingPage.editable)
                        TvEpisodeCard(
                            episode = preview.visible.copy(overview = navigation.synopsis(episode)),
                            veiled = preview.veiled,
                            titleHidden = preview.titleHidden,
                            watched = watched,
                            isCurrent = episode.id == selectedEpisodeId,
                            onSelect = { preview.select(onRevealEpisode, onSelectEpisode) },
                            onToggleWatched = onToggleWatched?.let { toggle -> { toggle(episode, !watched) } },
                            onMarkThrough = onMarkThrough?.forEpisode(episode),
                            onPlayDownloaded = downloadedEpisode(downloads, episode)?.let { record -> { playDownloaded(record) } },
                            episodeAction = {
                                EpisodeReadingControl(readingPage, detail, episode, true, navigation, castMembers,
                                    onEditEpisodes, visitCurrent, onPerson)
                                com.vortx.android.ui.episodes.EpisodeLabelAction(
                                    episode, episodeChoices, tv = true, manual = onEditEpisodes,
                                )
                            },
                            focusRequester = episodeFocusRequesters[index],
                            // The grid's first row hands Up to the season posters, as on Apple TV; deeper rows
                            // keep native grid navigation.
                            upFocusRequester = if (rowIndex == 0) seasonFocus else FocusRequester.Default,
                            modifier = Modifier.weight(1f),
                            scores = detail.readingScores(episode, navigation),
                        )
                    }
                    repeat(TV_EPISODE_COLUMNS - row.size) { Spacer(Modifier.weight(1f)) }
                }
            }
        }
    }
}

private const val TV_EPISODE_COLUMNS = 4
private const val TV_EPISODE_PAGE = TV_EPISODE_COLUMNS * 3
private val TV_SEASON_POSTER_WIDTH = 104.dp

/// One season as its own focusable poster (the series poster stands in, numbered, where TMDB has none),
/// ringed in the accent when it is the season shown and checked when fully watched. Mirrors Apple TV
/// `seasonPosterTile`.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvSeasonPosterTile(
    season: Int,
    poster: String?,
    fallback: String?,
    selected: Boolean,
    complete: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = VortXTheme.colors
    Column(
        modifier = Modifier.width(TV_SEASON_POSTER_WIDTH),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Surface(
            onClick = onClick,
            modifier = modifier.fillMaxWidth().aspectRatio(2f / 3f),
            shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.chip),
            colors = ClickableSurfaceDefaults.colors(
                containerColor = colors.control,
                focusedContainerColor = colors.control,
                disabledContainerColor = colors.control,
            ),
            scale = ClickableSurfaceDefaults.scale(focusedScale = 1.06f),
            border = ClickableSurfaceDefaults.border(
                border = Border(
                    border = BorderStroke(if (selected) 3.dp else 1.dp, if (selected) colors.accent else colors.textPrimary.copy(alpha = 0.08f)),
                    shape = VortXShapes.chip,
                ),
                focusedBorder = Border(
                    border = BorderStroke(TvDimens.focusBorder, colors.accentBright),
                    shape = VortXShapes.chip,
                ),
            ),
        ) {
            Box(modifier = Modifier.fillMaxSize()) {
                AsyncImage(
                    model = poster ?: fallback,
                    contentDescription = null,
                    contentScale = ContentScale.Crop,
                    alpha = if (selected) 1f else 0.7f,
                    modifier = Modifier.fillMaxSize(),
                )
                if (poster == null) {
                    Text(
                        text = if (season == 0) "SP" else "$season",
                        style = VortXTheme.type.sectionTitle.copy(color = Color.White, fontWeight = FontWeight.Black),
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
                            .padding(8.dp)
                            .size(22.dp)
                            .background(colors.control, CircleShape),
                    )
                }
            }
        }
        Text(
            text = if (season > 0) "Season $season" else "Specials",
            style = VortXTheme.type.label.copy(
                color = if (selected) colors.textPrimary else colors.textSecondary,
                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
            ),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

// Remove both fields before the card can request an image or expose a summary to TalkBack.
internal class TvEpisodePreview(
    episode: Episode, spoilerSafe: Boolean, watched: Boolean, revealed: Boolean, hasGuests: Boolean = false,
) {
    val titleHidden = spoilerVeiled(spoilerSafe, watched, revealed)
    val veiled = titleHidden &&
        (hasGuests || !episode.thumbnail.isNullOrBlank() || !episode.overview.isNullOrBlank())
    val visible = if (veiled) episode.copy(thumbnail = null, overview = null) else episode

    fun select(reveal: (String) -> Unit, open: (String) -> Unit) {
        if (veiled) reveal(visible.id) else open(visible.id)
    }
}

/// One episode as a focusable card + its own watched toggle, a horizontal-rail card the couch analogue of the
/// phone `EpisodeRow`. Select reveals a hidden card first, then opens it. The toggle beneath it is a
/// second D-pad target that marks it watched/unwatched. [isCurrent] rings the episode whose sources are shown
/// in the hero above, so "what Watch/Resume will play" stays legible while browsing the season.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvEpisodeCard(
    episode: Episode,
    veiled: Boolean,
    titleHidden: Boolean,
    watched: Boolean,
    isCurrent: Boolean,
    onSelect: () -> Unit,
    onToggleWatched: (() -> Unit)?,
    focusRequester: FocusRequester,
    upFocusRequester: FocusRequester,
    episodeAction: @Composable () -> Unit,
    onPlayDownloaded: (() -> Unit)? = null,
    onMarkThrough: ((FocusRequester) -> Unit)? = null,
    modifier: Modifier = Modifier.width(288.dp),
    scores: MdbListRatings? = null,
) {
    val colors = VortXTheme.colors
    Column(
        modifier = modifier,
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Surface(
            onClick = onSelect,
            modifier = Modifier
                .fillMaxWidth()
                .focusRequester(focusRequester)
                .focusProperties { up = upFocusRequester },
            shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.card),
            colors = ClickableSurfaceDefaults.colors(
                containerColor = colors.control,
                contentColor = colors.textPrimary,
                focusedContainerColor = colors.control,
                focusedContentColor = colors.textPrimary,
                disabledContainerColor = colors.control,
            ),
            scale = ClickableSurfaceDefaults.scale(focusedScale = 1.04f),
            border = ClickableSurfaceDefaults.border(
                focusedBorder = Border(
                    border = BorderStroke(TvDimens.focusBorder, colors.accentBright),
                    shape = VortXShapes.card,
                ),
            ),
        ) {
            Column {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .aspectRatio(16f / 9f)
                        .clip(VortXShapes.card)
                        .background(colors.surface2),
                ) {
                    if (veiled) {
                        Icon(
                            imageVector = VortXIcons.eyeSlash,
                            contentDescription = null,
                            tint = colors.textSecondary,
                            modifier = Modifier.align(Alignment.Center).size(32.dp),
                        )
                    } else if (!episode.thumbnail.isNullOrBlank()) {
                        AsyncImage(
                            model = episode.thumbnail,
                            contentDescription = null,
                            contentScale = ContentScale.Crop,
                            modifier = Modifier.fillMaxSize(),
                        )
                    }
                    if (watched) {
                        Box(modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.45f)))
                        Icon(
                            imageVector = VortXIcons.checkmarkCircle,
                            contentDescription = "Watched",
                            tint = colors.accentBright,
                            modifier = Modifier.align(Alignment.TopEnd).padding(8.dp).size(24.dp),
                        )
                    }
                    scores?.let {
                        com.vortx.android.ui.components.RatingScoresPlate(
                            it,
                            textSize = 13,
                            modifier = Modifier.align(Alignment.TopStart).padding(8.dp).padding(end = 36.dp)
                                .background(VortXGlass.scrimColor.copy(alpha = VortXGlass.episodeShadeAlpha), VortXShapes.pill),
                        )
                    }
                    if (isCurrent) {
                        val selection = colors.glassAction(VortXGlass.chipSelectedAlpha)
                        Box(
                            modifier = Modifier
                                .align(Alignment.BottomStart)
                                .padding(8.dp)
                                .clip(VortXShapes.pill)
                                .background(selection.fill)
                                .border(1.dp, colors.accentBright, VortXShapes.pill)
                                .padding(horizontal = 10.dp, vertical = 2.dp),
                        ) {
                            Text(
                                text = "Selected",
                                style = VortXTheme.type.eyebrow.copy(color = selection.ink),
                            )
                        }
                    }
                }
                Column(modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp)) {
                    Text(
                        text = episodeCode(episode),
                        style = VortXTheme.type.label.copy(color = colors.textPrimary),
                    )
                    Text(
                        text = if (titleHidden) stringResource(R.string.episode_find_hidden) else episode.title.displayLabel(),
                        style = VortXTheme.type.body.copy(fontWeight = FontWeight.SemiBold),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.padding(top = 2.dp),
                    )
                    val summary = if (veiled) "Select to reveal" else episode.overview?.displayLabel(multiline = true)
                    summary?.takeIf { it.isNotBlank() }?.let {
                        Text(
                            text = it,
                            style = VortXTheme.type.label.copy(color = colors.textSecondary),
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.padding(top = 4.dp),
                        )
                    }
                }
            }
        }
        if (onToggleWatched != null) TvFilterChip(
            label = if (watched) "Watched" else "Mark watched",
            selected = watched,
            onClick = onToggleWatched,
        )
        onMarkThrough?.let { EpisodePrefixButton(episodeCode(episode), tv = true, it) }
        episodeAction()
        onPlayDownloaded?.let { TvFilterChip("Play Downloaded", false, onClick = it) }
    }
}

/// "S2 · E5" / "Episode 5", numeric and not localized (episode numbering is universal), matching the phone
/// `EpisodeRow`'s code line.
private fun episodeCode(episode: Episode): String =
    if (episode.season > 0) "S${episode.season} · E${episode.episode}" else "Episode ${episode.episode}"

/// The 10-foot Cast & Crew rail, the couch analogue of the phone `DetailScreen`'s `CreditsSection` +
/// `CastRail` and the mirror of Apple `app/SourcesTV/DetailView`'s cast row. [castMembers] is the SAME
/// keyless, signed TMDB credits path the phone detail screen fetches view-locally
/// ([com.vortx.android.person.TMDBPersonClient.credits]); a tappable tile (a real TMDB person id) hands a
/// [PersonSeed] up through [onPersonTap] so the caller can push the Person page. Add-on roles remain
/// display-only, and the director and writer lines are independent of the cast lookup.
@Composable
fun TvCastCreditsSection(
    detail: MetaDetail,
    castMembers: List<CastMember>,
    onPersonTap: (PersonSeed) -> Unit,
) {
    val members = detail.displayCast(castMembers)
    val hasAny = members.isNotEmpty() ||
        detail.directors.isNotEmpty() || detail.writers.isNotEmpty()
    if (!hasAny) return

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = TvDimens.rowGap, bottom = TvDimens.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        Text(
            text = "Cast & Crew",
            style = VortXTheme.type.sectionTitle,
            modifier = Modifier.padding(horizontal = TvDimens.edge),
        )
        if (members.isNotEmpty()) {
            LazyRow(
                contentPadding = PaddingValues(horizontal = TvDimens.edge),
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                items(members) { member ->
                    TvCastTile(
                        member = member,
                        onTap = if (member.isTappable) {
                            { onPersonTap(PersonSeed(member.id, member.name, member.profileUrl)) }
                        } else {
                            null
                        },
                    )
                }
            }
        }
        if (detail.directors.isNotEmpty() || detail.writers.isNotEmpty()) {
            Column(
                modifier = Modifier.padding(horizontal = TvDimens.edge),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            ) {
                detail.directors.takeIf { it.isNotEmpty() }?.let { TvCreditLine("Director", it) }
                detail.writers.takeIf { it.isNotEmpty() }?.let { TvCreditLine("Writer", it) }
            }
        }
    }
}

/// One cast entry: a circular headshot (initials-disc fallback), the name, and the character beneath,
/// mirroring the phone `CastTile`. A focusable tv `Surface` only when [onTap] is non-null (a real TMDB person
/// id); a name-only entry is a plain, non-focusable tile with nothing to look up.
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
internal fun TvCastTile(member: CastMember, onTap: (() -> Unit)?) {
    val colors = VortXTheme.colors
    val body: @Composable () -> Unit = {
        Column(
            modifier = Modifier.width(140.dp).padding(vertical = 10.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            Box(
                modifier = Modifier.size(96.dp).clip(CircleShape).background(colors.surface2),
                contentAlignment = Alignment.Center,
            ) {
                if (member.profileUrl.isNullOrBlank()) {
                    Text(
                        text = castInitials(member.name.displayLabel().forSpeech()),
                        style = VortXTheme.type.sectionTitle.copy(color = colors.textTertiary),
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
                style = VortXTheme.type.label.copy(fontWeight = FontWeight.SemiBold),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            member.character?.takeIf { it.isNotBlank() }?.let {
                Text(
                    text = it.displayLabel(),
                    style = VortXTheme.type.eyebrow.copy(color = colors.textTertiary),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
    if (onTap == null) {
        body()
    } else {
        Surface(
            onClick = onTap,
            shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.card),
            colors = ClickableSurfaceDefaults.colors(
                containerColor = colors.control,
                contentColor = colors.textPrimary,
                focusedContainerColor = colors.control,
                focusedContentColor = colors.textPrimary,
                disabledContainerColor = colors.control,
            ),
            scale = ClickableSurfaceDefaults.scale(focusedScale = 1.06f),
            border = ClickableSurfaceDefaults.border(
                focusedBorder = Border(
                    border = BorderStroke(TvDimens.focusBorder, colors.accentBright),
                    shape = VortXShapes.card,
                ),
            ),
        ) {
            body()
        }
    }
}

/// A "Director: A, B" style credit line for the plain-name fallback, mirroring the phone `CreditLine`.
@Composable
private fun TvCreditLine(role: String, names: List<String>) {
    val colors = VortXTheme.colors
    Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Text(
            text = "$role:",
            style = VortXTheme.type.label.copy(color = colors.textTertiary, fontWeight = FontWeight.SemiBold),
        )
        Text(
            text = names.joinToString(", ") { it.displayLabel() },
            style = VortXTheme.type.label.copy(color = colors.textSecondary),
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

private fun castInitials(name: String): String =
    name.split(" ").filter { it.isNotBlank() }.take(2).mapNotNull { it.firstOrNull()?.uppercase() }.joinToString("")

/// The Person page hosted as a detail-local overlay on TV, reusing the SAME phone
/// [com.vortx.android.ui.screens.PersonScreen] and [PersonViewModel] (the keyless TMDB person + filmography
/// path). Keyed per person id so an actor -> co-star walk gets a fresh instance. [onOpenTitle] hands a
/// resolved filmography title back up so the caller can open it as a new detail.
@Composable
fun TvPersonOverlay(seed: PersonSeed, onOpenTitle: (MetaItem) -> Unit, onBack: () -> Unit) {
    val personVm: PersonViewModel = viewModel(
        key = "tv-person-${seed.id}",
        factory = PersonViewModel.Factory(seed.id),
    )
    Box(modifier = Modifier.fillMaxSize().background(VortXTheme.colors.canvas)) {
        PersonScreen(
            viewModel = personVm,
            seed = seed,
            onBack = onBack,
            onOpenTitle = onOpenTitle,
            showWebLinks = false, // TV has no browser
        )
    }
}
