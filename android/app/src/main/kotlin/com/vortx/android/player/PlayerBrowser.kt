package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsHoveredAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.*
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.ui.components.EpisodeFinderDialog
import com.vortx.android.ui.components.RecommendationAction
import com.vortx.android.ui.components.RecommendationEdits
import com.vortx.android.ui.components.RecommendationUndo
import com.vortx.android.ui.components.rememberDetailRecommendations
import com.vortx.android.ui.components.admits
import com.vortx.android.ui.components.rememberEpisodeVisit
import com.vortx.android.catalog.AddonSimilarClient
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.catalog.SimilarClient
import com.vortx.android.catalog.collection
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.*
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.playlists.SavedMovieList
import com.vortx.android.playlists.SavedPlaylistDetail
import com.vortx.android.playlists.SavedPlaylistHandle
import com.vortx.android.ratings.EpisodeScores
import com.vortx.android.ratings.VortXRatingsClient
import com.vortx.android.ui.UiState
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.resolveRelatedDetailTitle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.Locale

/** The still-mounted detail owns navigation. Never carry a stream URL between titles. */
class PlayerBrowseHost internal constructor(
    internal val vm: DetailViewModel,
    internal val owner: ContinueWatchingOwner?,
    internal val current: () -> Boolean,
    internal val open: (MetaItem) -> Unit,
)

internal data class PlayerBrowseTitles(
    val collection: CollectionClient.MovieCollection? = null,
    val related: List<MetaItem> = emptyList(),
    val loading: Boolean = true,
    val resolvedIds: Set<String> = emptySet(),
) {
    fun playingAliases(detailId: String, routeId: String): Set<String> =
        resolvedIds + setOfNotNull(detailId, routeId, collection?.currentPartId)

    val collectionHeading: String
        get() = collection?.name.orEmpty().ifBlank { CollectionClient.collectionRowTitle("") }
}

/** Compare canonical public keys only. Cards and navigation retain the original saved IDs. */
internal fun playerMovieOrder(
    lists: List<SavedMovieList>,
    playing: Set<String>,
): Pair<SavedPlaylistHandle, CollectionClient.MovieCollection>? {
    val aliases = playing.mapNotNull { PlayerBrowseText.catalog(it, MediaType.MOVIE) }.toSet()
    val anchor = aliases.firstOrNull() ?: return null
    return lists.asSequence().mapNotNull { list ->
        val parts = linkedMapOf<String, MetaItem>()
        for (movie in list.movies) {
            if (movie.type != MediaType.MOVIE || movie.name.isBlank()) return@mapNotNull null
            val id = PlayerBrowseText.catalog(movie.id, movie.type) ?: return@mapNotNull null
            parts.putIfAbsent(if (id in aliases) anchor else id, movie)
        }
        val current = parts[anchor] ?: return@mapNotNull null
        if (parts.size < 2) return@mapNotNull null
        // A local display row only. Never use this ID for TMDB queries or queue operations.
        list.handle to CollectionClient.MovieCollection(0, list.name, parts.values.toList(), current.id)
    }.singleOrNull()
}

internal class PlayerSavedOrder(
    val movies: CollectionClient.MovieCollection,
    val current: () -> Boolean,
    val certify: suspend () -> Boolean,
) {
    fun overlay(fallback: PlayerBrowseTitles, poster: String?): PlayerBrowseTitles {
        if (!current()) return fallback
        val art = (fallback.collection?.parts.orEmpty() + fallback.related).mapNotNull { card ->
            val id = PlayerBrowseText.catalog(card.id, card.type) ?: return@mapNotNull null
            card.poster?.let { id to it }
        }.toMap()
        val hidden = mutableSetOf<String>()
        val cards = movies.parts.map { card ->
            val id = requireNotNull(PlayerBrowseText.catalog(card.id, card.type))
            hidden.add(id)
            card.copy(poster = art[id] ?: poster?.takeIf { card.id == movies.currentPartId })
        }
        return fallback.copy(collection = movies.copy(parts = cards),
            related = PlayerBrowseText.related(fallback.related, hidden))
    }
}

private suspend fun <T> optional(block: suspend () -> T): T? = try {
    block()
} catch (cancel: CancellationException) {
    throw cancel
} catch (_: Exception) {
    null
}

/** Only inputs that can affect a provider result belong in this key. */
internal data class PlayerBrowseQuery(
    val id: String,
    val routeId: String,
    val type: MediaType,
    val name: String,
    val genres: List<String>,
    val guide: FilmWatchOrders.Match?,
) {
    val key = PlayerBrowseText.catalog(id, type) ?: PlayerBrowseText.catalog(routeId, type)
}

internal fun MetaDetail.browseQuery(routeId: String) = PlayerBrowseQuery(
    id, routeId, type, name, genres,
    if (type == MediaType.MOVIE) filmGuide?.forRoute(routeId)?.copy(completed = emptySet()) else null,
)

private suspend fun titles(
    query: PlayerBrowseQuery,
    current: () -> Boolean,
    publish: (PlayerBrowseTitles) -> Unit,
) = coroutineScope {
    val (id, routeId, type, name, genres, guide) = query
    val key = query.key ?: return@coroutineScope publish(PlayerBrowseTitles(loading = false))
    val imdb = guide?.current?.imdb ?: optional { TMDBPersonClient.imdbId(key, type) }?.takeIf { it.matches(Regex("tt[0-9]{5,12}")) }
    ensureActive()
    if (!current()) return@coroutineScope
    val recommendations = async {
        if (imdb == null) emptyList() else optional { SimilarClient.similar(imdb, type) }.orEmpty()
    }
    val genre = async {
        if (genres.isEmpty()) emptyList()
        else optional { AddonSimilarClient.genreSimilar(type, imdb ?: key, genres, name) }.orEmpty()
    }
    val collection = if (guide == null && imdb != null && type == MediaType.MOVIE) {
        optional { CollectionClient.collection(imdb, false) }?.takeIf { group ->
            group.parts.size > 1 && group.parts.any { it.id == group.currentPartId }
        }
    } else null
    val excluded = setOfNotNull(key, imdb, id, routeId, PlayerBrowseText.catalog(routeId, type)) +
        guide?.current?.aliases.orEmpty()
    publishPlayerBrowseTitles(collection, excluded, current, publish) {
        val aliases = guide?.aliases.orEmpty()
        (recommendations.await() + genre.await()).filterNot { it.type == MediaType.MOVIE && it.id in aliases }
    }
}

internal suspend fun publishPlayerBrowseTitles(
    collection: CollectionClient.MovieCollection?,
    excluded: Set<String>,
    current: () -> Boolean,
    publish: (PlayerBrowseTitles) -> Unit,
    related: suspend () -> List<MetaItem>,
) {
    currentCoroutineContext().ensureActive()
    if (!current()) return
    // The franchise can be browsed while the related providers are still running.
    if (collection != null) publish(PlayerBrowseTitles(collection, resolvedIds = excluded))
    val hidden = excluded + collection?.parts.orEmpty().map { it.id }
    val items = PlayerBrowseText.related(related(), hidden)
    currentCoroutineContext().ensureActive()
    if (current()) publish(PlayerBrowseTitles(collection, items, false, excluded))
}

@Composable
internal fun PlayerBrowserSheet(
    host: PlayerBrowseHost,
    playable: Playable,
    tv: Boolean,
    accent: Color,
    onEpisode: (Episode) -> Unit,
    onTitle: (MetaItem) -> Unit,
    dismiss: () -> Unit,
) {
    val original = remember { host.vm }
    val owner = remember { host.owner }
    val live by rememberUpdatedState(host)
    val latestDismiss by rememberUpdatedState(dismiss)
    val state by original.meta.collectAsStateWithLifecycle()
    val selected by original.selectedEpisodeId.collectAsStateWithLifecycle()
    val detail = (state as? UiState.Success)?.data
    fun current() = original === live.vm && owner == live.owner && live.current() && original.meta.value === state
    if (detail == null || detail.type != original.routeType || !current()) {
        LaunchedEffect(Unit) { latestDismiss() }
        return
    }
    val context = LocalContext.current
    val protect = remember { HomeDiscoverPreferences(context).spoilerSafe }
    val index = remember(detail.videos, playable, selected) {
        PlayerBrowseIndex.build(detail, playable.playbackContext?.videoId, playable.mediaRef, selected)
    }
    val query = remember(detail, original.routeId) { detail.browseQuery(original.routeId) }
    val key = query.key
    var remote by remember(query) { mutableStateOf(PlayerBrowseTitles()) }
    var posters by remember(detail.id) { mutableStateOf(emptyMap<Int, String>()) }
    val release by original.releaseOrder.collectAsStateWithLifecycle()
    // Make the local rail available even if both recommendation providers are slow.
    // A changed order or checkmark must not cancel and repeat their work.
    val extras = remember(remote, query, detail.filmGuide, release) {
        val guide = detail.filmGuide?.takeIf { query.guide != null }
        if (guide == null) remote else remote.copy(
            collection = guide.collection(release),
            resolvedIds = remote.resolvedIds + guide.current.aliases,
        )
    }
    LaunchedEffect(query) {
        titles(query, current = {
            current() && (original.meta.value as? UiState.Success)?.data?.browseQuery(original.routeId) == query
        }) { remote = it }
    }
    LaunchedEffect(key, index.seasons.size > 1) {
        if (key != null && index.seasons.size > 1) {
            val art = optional { TMDBPersonClient.seasonPosters(key) }.orEmpty()
            ensureActive()
            if (current()) posters = art
        }
    }
    // Saved orders have their own revision and never restart the collection or recommendation work.
    val store = if (detail.type == MediaType.MOVIE && key != null && owner?.usesEngineHistory == true &&
        owner.principal.startsWith("account.")) {
        (context.applicationContext as? VortXApplication)?.savedPlaylistStore
    } else null
    LaunchedEffect(store, owner) {
        if (store != null && owner != null && current()) store.prepareMovieLists(owner)
    }
    val revision = store?.changes?.collectAsStateWithLifecycle()?.value
    val playing = extras.playingAliases(detail.id, original.routeId)
    var saved by remember(store, owner, revision, detail.id, playing) { mutableStateOf<PlayerSavedOrder?>(null) }
    LaunchedEffect(store, owner, revision, detail.id, playing) {
        if (store == null || owner == null || revision == null || !current()) return@LaunchedEffect
        val match = optional {
            withContext(Dispatchers.IO) {
                val lists = store.movieLists(owner) ?: return@withContext null
                playerMovieOrder(lists, playing)
            }
        } ?: return@LaunchedEffect
        ensureActive()
        val (handle, movies) = match
        if (current() && store.movieListCurrent(owner, handle, revision)) {
            saved = PlayerSavedOrder(movies, current = { store.movieListCurrent(owner, handle, revision) }) {
                withContext(Dispatchers.IO) { store.detail(owner, handle) is SavedPlaylistDetail.Supported }
            }
        }
    }
    val order = saved?.takeIf { it.current() }
    val recommendations = rememberDetailRecommendations(original)?.takeIf { it.snapshot.owner.native == owner }
    val visible = remember(extras, order, detail.poster, recommendations) {
        val ordered = order?.overlay(extras, detail.poster) ?: extras
        ordered.copy(related = recommendations?.snapshot?.related(ordered.related).orEmpty())
    }
    androidx.compose.runtime.key(original, owner, detail.id, playable) {
        PlayerBrowseDrawer(
            detail, index, visible, posters, key, protect, tv, accent, ::current, onEpisode, onTitle, dismiss, order,
            recommendations,
        )
    }
}

@Composable
internal fun PlayerBrowseDrawer(
    detail: MetaDetail,
    index: PlayerBrowseIndex,
    extras: PlayerBrowseTitles,
    posters: Map<Int, String>,
    key: String?,
    protect: Boolean,
    tv: Boolean,
    accent: Color,
    current: () -> Boolean,
    onEpisode: (Episode) -> Unit,
    onTitle: (MetaItem) -> Unit,
    dismiss: () -> Unit,
    order: PlayerSavedOrder? = null,
    recommendations: RecommendationEdits? = null,
) {
    val latestOrder by rememberUpdatedState(order)
    val latestDismiss by rememberUpdatedState(dismiss)
    val latestTitle by rememberUpdatedState(onTitle)
    val latestEpisode by rememberUpdatedState(onEpisode)
    val active by rememberUpdatedState(current)
    val rows = remember(index, extras, tv) {
        PlayerBrowseRows(index, extras.collection?.parts.orEmpty(), extras.related, extras.collection?.currentPartId,
            includeFinder = tv)
    }
    val path = remember(detail.id, index.current) { Any() }
    var deliberate by remember(path) { mutableStateOf<BrowseFocus?>(null) }
    val focus = deliberate?.takeIf(rows::contains) ?: if (tv) rows.initial() else null
    var lastEpisode by remember(path) { mutableStateOf<String?>(null) }
    val activeId = lastEpisode?.takeIf(index.byId::containsKey) ?: index.episodes.getOrNull(index.anchor)?.id
    val season = index.byId[activeId]?.season
    val visit = rememberEpisodeVisit(path, detail.id, season ?: -1)
    var findIn by remember(visit) { mutableStateOf<Int?>(null) }
    val ratings = remember(key) { mutableStateMapOf<Int, Map<Int, EpisodeScores>>() }
    LaunchedEffect(key, season) {
        if (key != null && season != null && season !in ratings) {
            kotlinx.coroutines.delay(160)
            if (!active()) return@LaunchedEffect
            val result = optional { VortXRatingsClient.episodes(key, season) }.orEmpty()
            ensureActive()
            if (active()) ratings[season] = result
        }
    }
    val scope = androidx.compose.runtime.key(detail.id, order) { rememberCoroutineScope() }
    var pendingTitle by remember(detail.id, order) { mutableStateOf<Job?>(null) }
    val episodeScroll = rememberLazyListState(initialFirstVisibleItemIndex = index.anchor)
    val vertical = rememberLazyListState()
    fun focusOn(next: BrowseFocus?) {
        if (next != deliberate) pendingTitle?.cancel()
        if (next?.row == BrowseRow.EPISODES) lastEpisode = next.id
        deliberate = next
    }
    fun showFinder() {
        if (season == null || !active() || pendingTitle != null || index.episodes.size <= 1 ||
            !visit.admits(path, detail.id, season)) return
        // A touch drag can leave the previously focused season entirely off screen.
        val visible = episodeScroll.layoutInfo.visibleItemsInfo
        findIn = if (tv || visible.any { it.key == activeId }) season
            else visible.firstOrNull { it.offset >= 0 }?.let { index.episodes.getOrNull(it.index)?.season } ?: season
    }
    fun jumpTo(episode: Episode) {
        if (season == null || !active() || pendingTitle != null || !visit.admits(path, detail.id, season)) return
        val i = index.episodes.indexOfFirst { it.id == episode.id }
        if (i < 0 || index.episodes[i] !== episode) return
        lastEpisode = episode.id
        focusOn(if (tv) BrowseFocus(BrowseRow.EPISODES, episode.id) else null)
        vertical.requestScrollToItem(0)
        episodeScroll.requestScrollToItem(i)
    }
    fun pick(card: BrowseFocus) {
        if (!active() || !rows.contains(card) || pendingTitle != null || findIn != null) return
        when (card.row) {
            BrowseRow.SEASONS -> {
                val i = index.seasonStart(card.id.toIntOrNull() ?: return)
                val episode = index.episodes.getOrNull(i) ?: return
                jumpTo(episode)
            }
            BrowseRow.FINDER -> showFinder()
            BrowseRow.EPISODES -> {
                if (!visit.admits(path, detail.id, season ?: -1)) return
                val episode = index.byId[card.id] ?: return
                if (index.concealed(card.id, detail.watchedVideoIds, protect, focus)) {
                    focusOn(card)
                    return
                }
                if (!episode.mayAutoAdvance()) return
                if (card.id != index.current) latestEpisode(episode)
                latestDismiss()
            }
            BrowseRow.COLLECTION, BrowseRow.RELATED -> {
                if (latestOrder !== order || order?.current?.invoke() == false) return
                val group = extras.collection
                val items = if (card.row == BrowseRow.COLLECTION) group?.parts.orEmpty() else extras.related
                val title = items.firstOrNull { it.id == card.id } ?: return
                if (title.id == group?.currentPartId) { latestDismiss(); return }
                scope.launch(start = CoroutineStart.UNDISPATCHED) {
                    pendingTitle = currentCoroutineContext().job
                    try {
                        val item = if (card.row == BrowseRow.COLLECTION && order != null) {
                            if (optional { order.certify() } != true) return@launch
                            title
                        } else resolveRelatedDetailTitle(title)
                        ensureActive()
                        if (active() && latestOrder === order && order?.current?.invoke() != false) latestTitle(item)
                    } finally {
                        pendingTitle = null
                    }
                }
            }
        }
    }
    var hideFocused by remember(path, focus) { mutableStateOf(false) }
    val related = if (recommendations != null && focus?.row == BrowseRow.RELATED)
        extras.related.firstOrNull { it.id == focus.id } else null
    fun hideRelated(item: MetaItem) {
        if (!active() || recommendations?.current() != true || pendingTitle != null || findIn != null ||
            extras.related.none { it === item }) return
        hideFocused = false
        if (focus?.row == BrowseRow.RELATED && focus.id == item.id) focusOn(rows.afterHidingRelated(focus))
        recommendations.hide(item)
    }
    val remote = remember { FocusRequester() }
    val missing = deliberate?.let { !rows.contains(it) } == true
    LaunchedEffect(missing) {
        if (missing) {
            if (detail.type == MediaType.MOVIE) focusOn(null) else latestDismiss()
        }
    }
    if (missing && detail.type != MediaType.MOVIE) return
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        RecommendationUndo(recommendations)
        val finderSeason = findIn
        if (finderSeason != null) {
            val navigation = remember(index, finderSeason, detail.watchedVideoIds, protect) {
                index.navigation(finderSeason, detail.watchedVideoIds, protect)
            }
            EpisodeFinderDialog(navigation, tv, onJump = ::jumpTo, dismiss = { findIn = null })
        }
        LaunchedEffect(tv, finderSeason) { if (tv && finderSeason == null) remote.requestFocus() }
        LaunchedEffect(focus?.row, rows.rows) {
            if (tv && focus != null) {
                val i = rows.rows.indexOf(focus.row)
                if (i >= 0) vertical.scrollToItem(i)
            }
        }
        LaunchedEffect(vertical.isScrollInProgress, episodeScroll.isScrollInProgress) {
            if (!tv && (vertical.isScrollInProgress || episodeScroll.isScrollInProgress)) focusOn(null)
        }
        Box(Modifier.fillMaxSize().focusRequester(remote).onPreviewKeyEvent { event ->
            if (event.type != KeyEventType.KeyDown || findIn != null) return@onPreviewKeyEvent false
            if (event.key == Key.Search && event.nativeKeyEvent.hasNoModifiers() && index.episodes.size > 1) {
                if (event.nativeKeyEvent.repeatCount == 0) showFinder()
                return@onPreviewKeyEvent true
            }
            if (event.key == Key.Escape) {
                // A held key can follow focus back from the nested episode finder.
                if (event.nativeKeyEvent.repeatCount == 0) dismiss()
                return@onPreviewKeyEvent true
            }
            if (!tv) return@onPreviewKeyEvent false
            val keyEvent = event.nativeKeyEvent
            if (!keyEvent.hasNoModifiers()) return@onPreviewKeyEvent false
            when (event.key) {
                Key.DirectionUp, Key.DirectionDown, Key.DirectionLeft, Key.DirectionRight -> {
                    val x = when (event.key) { Key.DirectionLeft -> -1; Key.DirectionRight -> 1; else -> 0 }
                    val y = when (event.key) { Key.DirectionUp -> -1; Key.DirectionDown -> 1; else -> 0 }
                    if (related != null && (y > 0 || y < 0 && hideFocused)) {
                        hideFocused = y > 0
                        return@onPreviewKeyEvent true
                    }
                    val next = rows.move(focus, x, y, activeId)
                    if (next == null && y < 0) dismiss() else if (next != null) focusOn(next)
                    true
                }
                Key.Enter, Key.NumPadEnter, Key.DirectionCenter, Key.ButtonA -> {
                    if (keyEvent.repeatCount == 0 && focus != null) {
                        if (hideFocused && related != null) hideRelated(related) else pick(focus)
                    }
                    true
                }
                else -> false
            }
        }.focusable(tv)) {
            Box(Modifier.matchParentSize().focusProperties { canFocus = false }.clickable(
                interactionSource = null, indication = null, onClickLabel = "Close browsing", onClick = dismiss,
            ))
            Column(
                Modifier.align(Alignment.BottomCenter).fillMaxWidth().fillMaxHeight(if (tv) 0.74f else 0.78f)
                    .background(Brush.verticalGradient(listOf(Color(0xE6111111), Color(0xFC050505))))
                    .windowInsetsPadding(WindowInsets.safeDrawing),
            ) {
                if (!tv) Row(
                    Modifier.fillMaxWidth().padding(start = 16.dp, end = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(detail.name, Modifier.weight(1f), color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    IconButton(onClick = dismiss) { Icon(Icons.Default.ExpandMore, "Close browsing", tint = Color.White) }
                }
                if (pendingTitle != null) LinearProgressIndicator(Modifier.fillMaxWidth(), color = accent)
                LazyColumn(state = vertical, contentPadding = PaddingValues(vertical = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(18.dp)) {
                    items(rows.rows, key = { it.name }) rowItem@{ row ->
                        val ids = rows.ids(row)
                        val chosen = focus?.takeIf { it.row == row }
                        val heading = when (row) {
                            BrowseRow.EPISODES -> "Episodes"
                            BrowseRow.SEASONS -> "Seasons"
                            BrowseRow.FINDER -> {
                                TextButton(
                                    onClick = { pick(BrowseFocus(row, ids.first())) },
                                    modifier = Modifier.padding(start = 18.dp).focusProperties { canFocus = false }
                                        .then(if (chosen != null) Modifier.border(2.dp, Color.White, RoundedCornerShape(8.dp)) else Modifier),
                                ) {
                                    Icon(Icons.Default.Search, null, tint = Color.White)
                                    Text(stringResource(R.string.episode_find), Modifier.padding(start = 8.dp), color = Color.White)
                                }
                                return@rowItem
                            }
                            BrowseRow.COLLECTION -> extras.collectionHeading
                            BrowseRow.RELATED -> "More like this"
                        }
                        val horizontal = if (row == BrowseRow.EPISODES) episodeScroll else rememberLazyListState()
                        val anchor = index.anchor
                        LaunchedEffect(chosen, anchor, ids) {
                            val i = if (tv && chosen != null) ids.indexOf(chosen.id)
                                else if (row == BrowseRow.EPISODES && deliberate == null && lastEpisode == null) anchor
                                else if (row == BrowseRow.COLLECTION && deliberate == null) rows.collectionAnchor else -1
                            if (i >= 0) {
                                val view = horizontal.layoutInfo
                                val inView = view.visibleItemsInfo.any {
                                    it.index == i && it.offset >= 0 && it.offset + it.size <= view.viewportEndOffset
                                }
                                if (!inView) horizontal.scrollToItem(i)
                            }
                        }
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(heading, Modifier.padding(start = 18.dp, bottom = 8.dp), color = Color.White,
                                fontSize = if (tv) 18.sp else 16.sp, fontWeight = FontWeight.SemiBold)
                            if (!tv && row == BrowseRow.EPISODES && ids.size > 1) {
                                TextButton(onClick = ::showFinder, modifier = Modifier.padding(start = 8.dp)) {
                                    Icon(Icons.Default.Search, null, tint = Color.White)
                                    Text(stringResource(R.string.episode_find), Modifier.padding(start = 6.dp), color = Color.White)
                                }
                            }
                        }
                        // Keep the previous card outside the viewport when Next is at the leading edge.
                        LazyRow(modifier = Modifier.padding(start = 18.dp), state = horizontal,
                            contentPadding = PaddingValues(end = 18.dp),
                            horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            items(ids, key = { it }) { id ->
                                val cell = BrowseFocus(row, id)
                                val ep = if (row == BrowseRow.EPISODES) index.byId[id] else null
                                val hidden = ep != null && index.concealed(id, detail.watchedVideoIds, protect, focus.takeIf { finderSeason == null })
                                val item = when (row) {
                                    BrowseRow.COLLECTION -> extras.collection?.parts?.firstOrNull { it.id == id }
                                    BrowseRow.RELATED -> extras.related.firstOrNull { it.id == id }
                                    else -> null
                                }
                                val score = ep?.takeUnless { hidden }?.let { ratings[it.season]?.get(it.episode)?.headline }
                                    ?.takeIf { it.isFinite() && it > 0 && it <= 10 }
                                val art = when {
                                    ep != null -> if (hidden) detail.poster else ep.thumbnail ?: detail.poster
                                    row == BrowseRow.SEASONS -> posters[id.toInt()] ?: detail.poster
                                    else -> item?.poster
                                }
                                val caption = if (ep == null || hidden) "" else PlayerBrowseText.teaser(ep.overview)
                                // The last episode can lead the row without stretching its hit target.
                                val slot = if (ep != null && id == ids.last()) Modifier.fillParentMaxWidth() else Modifier
                                Column(slot) {
                                    BrowserCard(
                                        label = when {
                                            ep != null -> "S" + ep.season + " E" + ep.episode
                                            row == BrowseRow.SEASONS -> "Season " + id
                                            item?.watched == true -> "✓ " + item.name
                                            else -> item?.name.orEmpty()
                                        }, art = art, tv = tv, episode = ep != null, caption = caption, score = score,
                                        active = (ep != null && id == index.current) ||
                                            (row == BrowseRow.COLLECTION && id == extras.collection?.currentPartId),
                                        selectedSeason = row == BrowseRow.SEASONS && id == season?.toString(),
                                        accent = accent, hidden = hidden, focused = cell == focus && !hideFocused,
                                        onFocus = { if (it) focusOn(cell) else if (deliberate == cell) focusOn(null) },
                                        onClick = { pick(cell) },
                                    )
                                    if (recommendations != null && row == BrowseRow.RELATED && item != null) {
                                        Box(Modifier.width(if (tv) 108.dp else 92.dp)) {
                                            RecommendationAction(item, { hideRelated(item) }, player = true,
                                                remote = tv, focused = cell == focus && hideFocused)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (extras.related.isEmpty()) item {
                        Column(Modifier.padding(horizontal = 18.dp, vertical = 8.dp)) {
                            Text("More like this", fontWeight = FontWeight.SemiBold, color = Color.White)
                            if (extras.loading) CircularProgressIndicator(Modifier.padding(top = 8.dp).size(20.dp), color = accent)
                            else Text("No recommendations available", color = Color.LightGray)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun BrowserCard(
    label: String,
    art: String?,
    tv: Boolean,
    episode: Boolean,
    caption: String,
    score: Double?,
    active: Boolean,
    selectedSeason: Boolean,
    accent: Color,
    hidden: Boolean,
    focused: Boolean,
    onFocus: (Boolean) -> Unit,
    onClick: () -> Unit,
) {
    val width = if (episode) (if (tv) 196 else 156).dp else (if (tv) 108 else 92).dp
    val shape = RoundedCornerShape(8.dp)
    val interactions = remember { MutableInteractionSource() }
    val hover by interactions.collectIsHoveredAsState()
    val latestFocus by rememberUpdatedState(onFocus)
    if (!tv) {
        DisposableEffect(hover) {
            if (hover) latestFocus(true)
            onDispose { if (hover) latestFocus(false) }
        }
        DisposableEffect(Unit) { onDispose { latestFocus(false) } }
    }
    Column(
        Modifier.width(width).focusProperties { canFocus = !tv }
            .onFocusChanged { if (!tv) onFocus(it.hasFocus) }
            .clickable(
                interactionSource = interactions, indication = null, role = Role.Button,
                onClickLabel = if (hidden) "Reveal preview" else null, onClick = onClick,
            ),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        Box(Modifier.fillMaxWidth().aspectRatio(if (episode) 16f / 9 else 2f / 3)
            .clip(shape).background(Color.White.copy(alpha = 0.12f))
            .then(if (focused) Modifier.border(if (tv) 3.dp else 2.dp, Color.White, shape) else Modifier)) {
            // Never mount the hidden still, including on devices without hardware blur.
            key(art, hidden) {
                AsyncImage(art, null, Modifier.matchParentSize().then(if (hidden) Modifier.blur(14.dp) else Modifier),
                    contentScale = ContentScale.Crop)
            }
            if (hidden) {
                Box(Modifier.matchParentSize().background(Color.Black.copy(alpha = 0.55f)))
                Icon(Icons.Default.VisibilityOff, "Preview hidden", Modifier.align(Alignment.Center).size(21.dp), tint = Color.White)
            }
            if (score != null) Text(
                "★ " + String.format(Locale.getDefault(), "%.1f", score),
                Modifier.align(Alignment.TopEnd).padding(6.dp).background(Color.Black.copy(alpha = 0.86f), shape)
                    .padding(horizontal = 7.dp, vertical = 2.dp),
                color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
            )
            if (active) Icon(Icons.Default.PlayArrow, "Now playing",
                Modifier.align(Alignment.BottomStart).padding(6.dp).size(22.dp)
                    .background(Color.Black.copy(alpha = 0.8f), shape).padding(2.dp), tint = Color.White)
        }
        Text(label, color = if (active || selectedSeason) accent else Color.White,
            maxLines = if (episode) 1 else 2, overflow = TextOverflow.Ellipsis,
            fontSize = if (tv) 15.sp else 14.sp, fontWeight = FontWeight.SemiBold)
        if (episode) Text(caption, minLines = 2, maxLines = 2, overflow = TextOverflow.Ellipsis,
            fontSize = if (tv) 14.sp else 12.sp, lineHeight = if (tv) 17.sp else 15.sp,
            color = Color.White.copy(alpha = 0.84f))
    }
}
