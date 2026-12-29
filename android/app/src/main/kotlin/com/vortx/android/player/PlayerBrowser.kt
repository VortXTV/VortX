package com.vortx.android.player

import android.content.Context
import android.content.SharedPreferences
import android.view.WindowManager
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.CubicBezierEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsHoveredAsState
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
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
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.key.*
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.DialogWindowProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.ui.components.EpisodeFinderDialog
import com.vortx.android.ui.components.EpisodeOrder
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.episodes.EpisodeChoiceSnapshot
import com.vortx.android.ui.episodes.rememberEpisodeChoiceSnapshot
import com.vortx.android.ui.randompick.FinderShuffle
import com.vortx.android.ui.components.ArtworkOverFallback
import com.vortx.android.ui.components.BrowseMotion
import com.vortx.android.ui.components.FallbackArtwork
import com.vortx.android.ui.components.RecommendationEdits
import com.vortx.android.ui.components.RecommendationUndo
import com.vortx.android.ui.components.rememberDetailRecommendations
import com.vortx.android.ui.components.rememberEpisodeVisit
import com.vortx.android.catalog.AddonSimilarClient
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.catalog.SimilarClient
import com.vortx.android.catalog.collection
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.home.HiddenRecommendation
import com.vortx.android.model.*
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.playlists.SavedMovieList
import com.vortx.android.playlists.SavedPlaylistDetail
import com.vortx.android.playlists.SavedPlaylistHandle
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ratings.CardRatingStore
import com.vortx.android.ratings.EpisodeScores
import com.vortx.android.ratings.MdbListRatings
import com.vortx.android.ratings.RatingPresentation
import com.vortx.android.ratings.VortXRatingsClient
import com.vortx.android.ui.components.RatingScoresPlate
import com.vortx.android.ui.PosterViewportGeometryPolicy
import com.vortx.android.ui.UiState
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.theme.GlassIcon
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXMotion
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.rememberGlassOpaque
import com.vortx.android.ui.theme.vortxGlass
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.resolveRelatedDetailTitle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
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
    internal val postPlayAllowed: () -> Boolean = { false },
)

internal data class PlayerBrowseTitles(
    val collection: CollectionClient.MovieCollection? = null,
    val related: List<MetaItem> = emptyList(),
    val loading: Boolean = true,
    val resolvedIds: Set<String> = emptySet(),
    val relatedTmdb: Map<String, Int> = emptyMap(),
) {
    fun playingAliases(detailId: String, routeId: String): Set<String> =
        resolvedIds + setOfNotNull(detailId, routeId, collection?.currentPartId)

    val collectionHeading: String
        get() = collection?.name.orEmpty().ifBlank { CollectionClient.collectionRowTitle("") }
}

/** Only use the admitted recommendation and fresh, public scores already on this device. */
internal fun browseRelatedRatings(item: MetaItem, tmdb: Int?): MdbListRatings? {
    if (item.serverTitleOnly || item.inferredEditorialType || item.liveEvidence) return null
    val id = PlayerBrowseText.catalog(item.id, item.type) ?: return null
    val imdb = item.imdbRating?.trim()?.toDoubleOrNull()?.takeIf { it > 0.0 && it <= 10.0 }
    val percent = tmdb?.takeIf { id.startsWith("tmdb:") && it in 1..100 }
    return RatingPresentation.merged(
        CardRatingStore.cached(id, item.type.id),
        MdbListRatings(imdb = imdb, tmdb = percent),
    )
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
    fun overlay(fallback: PlayerBrowseTitles, poster: String?, background: String? = null): PlayerBrowseTitles {
        if (!current()) return fallback
        val art = (fallback.collection?.parts.orEmpty() + fallback.related).mapNotNull { card ->
            val id = PlayerBrowseText.catalog(card.id, card.type) ?: return@mapNotNull null
            id to card
        }.toMap()
        val hidden = mutableSetOf<String>()
        val cards = movies.parts.map { card ->
            val id = requireNotNull(PlayerBrowseText.catalog(card.id, card.type))
            hidden.add(id)
            val match = art[id]
            val playing = card.id == movies.currentPartId
            card.copy(
                poster = match?.poster ?: poster?.takeIf { playing },
                background = match?.background ?: background?.takeIf { playing },
            )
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
    val tmdbScores = mutableMapOf<String, Int>()
    val recommendations = async {
        if (imdb == null) emptyList() else optional {
            SimilarClient.similar(imdb, type) { card, score -> tmdbScores[card] = score }
        }.orEmpty()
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
    publishPlayerBrowseTitles(collection, excluded, current, publish, tmdbScores) {
        val aliases = guide?.aliases.orEmpty()
        (recommendations.await() + genre.await()).filterNot { it.type == MediaType.MOVIE && it.id in aliases }
    }
}

internal suspend fun publishPlayerBrowseTitles(
    collection: CollectionClient.MovieCollection?,
    excluded: Set<String>,
    current: () -> Boolean,
    publish: (PlayerBrowseTitles) -> Unit,
    tmdbScores: Map<String, Int> = emptyMap(),
    related: suspend () -> List<MetaItem>,
) {
    currentCoroutineContext().ensureActive()
    if (!current()) return
    // The franchise can be browsed while the related providers are still running.
    if (collection != null) publish(PlayerBrowseTitles(collection, resolvedIds = excluded))
    val hidden = excluded + collection?.parts.orEmpty().map { it.id }
    val items = PlayerBrowseText.related(related(), hidden)
    currentCoroutineContext().ensureActive()
    if (!current()) return
    // Read scores only after awaiting the same response and keep only the cards admitted to the row.
    val scores = items.mapNotNull { item -> tmdbScores[item.id]?.let { item.id to it } }.toMap()
    publish(PlayerBrowseTitles(collection, items, false, excluded, scores))
}

private fun SharedPreferences.browseStyle() = PosterStylePreferences.State(
    width = PosterStylePreferences.WidthPreset.fromWire(getString(PosterStylePreferences.WIDTH_KEY, null)),
    radius = PosterStylePreferences.RadiusPreset.fromWire(getString(PosterStylePreferences.RADIUS_KEY, null)),
    landscape = getBoolean(PosterStylePreferences.LANDSCAPE_KEY, false),
)

/** Sync and Restore also write these keys without going through the settings screen. */
internal fun observeBrowseStyle(prefs: SharedPreferences, publish: (PosterStylePreferences.State) -> Unit): () -> Unit {
    var active = true
    val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (active) when (key) {
            null, PosterStylePreferences.LANDSCAPE_KEY, PosterStylePreferences.WIDTH_KEY,
            PosterStylePreferences.RADIUS_KEY -> publish(prefs.browseStyle())
        }
    }
    prefs.registerOnSharedPreferenceChangeListener(listener)
    publish(prefs.browseStyle())
    return { active = false; prefs.unregisterOnSharedPreferenceChangeListener(listener) }
}

@Composable
internal fun PlayerBrowserSheet(
    host: PlayerBrowseHost,
    playable: Playable,
    tv: Boolean,
    accent: Color,
    onEpisode: (Episode) -> Unit,
    onTitle: (MetaItem) -> Unit,
    onBack: () -> Unit,
    dismiss: () -> Unit,
    mini: PlayerMini? = null,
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
    val settings = remember(context) {
        context.applicationContext.getSharedPreferences(HomeDiscoverPreferences.PREFS_FILE, Context.MODE_PRIVATE)
    }
    var style by remember(settings) { mutableStateOf(settings.browseStyle()) }
    DisposableEffect(settings) { onDispose(observeBrowseStyle(settings) { style = it }) }
    val visible = remember(extras, order, detail.poster, detail.background, recommendations) {
        val ordered = order?.overlay(extras, detail.poster, detail.background) ?: extras
        ordered.copy(related = recommendations?.snapshot?.related(ordered.related).orEmpty())
    }
    androidx.compose.runtime.key(original, owner, detail.id, playable) {
        PlayerBrowseDrawer(
            detail, index, visible, posters, key, protect, tv, accent, ::current, onEpisode, onTitle, dismiss, order,
            recommendations, style = style, onBack = { if (current()) onBack() else dismiss() },
            filters = rememberEpisodeChoiceSnapshot(original, detail, playing = index.current), mini = mini,
        )
    }
}

internal fun browsePanelColor(opaque: Boolean, tint: Color, surface: Color): Color =
    VortXGlass.control(opaque, surface, tint, alpha = 0.25f)

private val browseEnter = CubicBezierEasing(.26f, .1f, .18f, 1f)
private val browseExit = CubicBezierEasing(.32f, 0f, .54f, 1f)

internal fun browseSlideDuration(opening: Boolean, current: Float, reduced: Boolean): Int = when {
    reduced -> 0
    opening -> (460 * (1f - current)).toInt()
    else -> (300 * current).toInt()
}

private suspend fun LazyListState.reveal(index: Int, reduced: Boolean, alignStart: Boolean = false) {
    if (index < 0) return
    val view = layoutInfo
    // Horizontal cells share a width. Use the adjacent measured cell when the next one is just offscreen.
    val item = view.visibleItemsInfo.firstOrNull { it.index == index }
        ?: if (!alignStart && view.orientation == Orientation.Horizontal)
            view.visibleItemsInfo.firstOrNull { kotlin.math.abs(it.index - index) == 1 } else null
    if (item == null) {
        if (reduced) scrollToItem(index) else animateScrollToItem(index)
        return
    }
    val neighbor = (index - item.index) * (item.size + view.mainAxisItemSpacing)
    val delta = if (alignStart) item.offset else browseScrollDelta(item.offset, item.size, view.viewportEndOffset, neighbor)
    if (delta != 0) {
        if (reduced) scrollBy(delta.toFloat())
        else animateScrollBy(delta.toFloat(), tween(350, easing = VortXMotion.easing))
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
    style: PosterStylePreferences.State = PosterStylePreferences.State(),
    onBack: () -> Unit = dismiss,
    episodeAccess: () -> Any? = { ProfileStore.sharedOrNull()?.preparedPlaybackAccess },
    filters: EpisodeChoiceSnapshot? = null,
    mini: PlayerMini? = null,
) {
    val latestOrder by rememberUpdatedState(order)
    val latestDismiss by rememberUpdatedState(dismiss)
    val latestTitle by rememberUpdatedState(onTitle)
    val latestEpisode by rememberUpdatedState(onEpisode)
    val active by rememberUpdatedState(current)
    val latestIndex by rememberUpdatedState(index)
    val latestExtras by rememberUpdatedState(extras)
    val reduced = VortXTheme.reducedMotion
    val landscape = style.landscape
    val leading = browseLeading(tv)
    val panel = browsePanelColor(rememberGlassOpaque(), accent, VortXTheme.colors.surface1)
    val progress = remember { Animatable(if (reduced) 1f else 0f) }
    var afterExit by remember { mutableStateOf<(() -> Unit)?>(null) }
    val entered = remember { CompletableDeferred<Unit>() }
    val path = remember(detail.id, index.current) { Any() }
    val ratings = remember(key) { mutableStateMapOf<Int, Map<Int, EpisodeScores>>() }
    var ordering by remember(path) { mutableStateOf<Pair<Int, EpisodeOrder>?>(null) }
    val sortedSeason = ordering?.first
    val sortedScores = sortedSeason?.let { ratings[it] }.orEmpty()
    val displayed = remember(index, ordering, detail.watchedVideoIds, protect, sortedScores) {
        ordering?.let { (number, order) ->
            index.presented(index.navigation(number, detail.watchedVideoIds, protect, sortedScores), order)
        } ?: index
    }
    val rows = remember(displayed, extras, tv) {
        PlayerBrowseRows(displayed, extras.collection?.parts.orEmpty(), extras.related, extras.collection?.currentPartId,
            includeFinder = tv)
    }
    var deliberate by remember(path) { mutableStateOf<BrowseFocus?>(null) }
    var miniFocus by remember(mini?.visit) { mutableStateOf<MiniAction?>(null) }
    val focus = if (miniFocus != null) null else deliberate?.takeIf(rows::contains) ?: if (tv) rows.initial() else null
    var lastEpisode by remember(path) { mutableStateOf<String?>(null) }
    val activeId = lastEpisode?.takeIf(index.byId::containsKey) ?: index.episodes.getOrNull(index.anchor)?.id
    val season = index.byId[activeId]?.season
    val visit = rememberEpisodeVisit(path, detail.id, season ?: -1)
    var findIn by remember(visit) { mutableStateOf<Int?>(null) }
    LaunchedEffect(key, season, afterExit) {
        if (afterExit == null && key != null && season != null && season !in ratings) {
            entered.await()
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
    val remembered = remember(path) { mutableMapOf<BrowseRow, String>() }
    val episodeFade = remember { Animatable(1f) }
    var jump by remember(path) { mutableStateOf<String?>(null) }
    var menu by remember(path, recommendations) { mutableStateOf<MetaItem?>(null) }
    var held by remember(path, recommendations) { mutableStateOf<BrowsePress?>(null) }
    val timeout = LocalViewConfiguration.current.longPressTimeoutMillis
    fun close(action: () -> Unit = { latestDismiss() }) {
        if (afterExit != null) return
        pendingTitle?.cancel()
        held = null
        menu = null
        afterExit = action
    }
    fun focusOn(next: BrowseFocus?) {
        if (afterExit != null) return
        if (next != deliberate) {
            pendingTitle?.cancel()
            held = null
            jump = null
        }
        if (next != null) remembered[next.row] = next.id
        if (next?.row == BrowseRow.EPISODES) lastEpisode = next.id
        deliberate = next
    }
    fun visitCurrent() = episodeAccess()?.let { visit.current(it, path, detail.id, season ?: -1) } == true
    fun showFinder() {
        if (afterExit != null || season == null || !active() || pendingTitle != null || index.episodes.size <= 1 ||
            !visitCurrent()) return
        // A touch drag can leave the previously focused season entirely off screen.
        val visible = episodeScroll.layoutInfo.visibleItemsInfo
        findIn = if (tv || visible.any { it.key == activeId }) season
            else visible.firstOrNull { it.offset >= 0 }?.let { displayed.episodes.getOrNull(it.index)?.season } ?: season
    }
    fun jumpTo(episode: Episode) {
        if (afterExit != null || season == null || !active() || pendingTitle != null || !visitCurrent()) return
        val i = index.episodes.indexOfFirst { it.id == episode.id }
        if (i < 0 || index.episodes[i] !== episode) return
        lastEpisode = episode.id
        focusOn(if (tv) BrowseFocus(BrowseRow.EPISODES, episode.id) else null)
        jump = episode.id
    }
    fun pick(card: BrowseFocus) {
        if (afterExit != null || menu != null || jump != null || !active() || !rows.contains(card) ||
            pendingTitle != null || findIn != null) return
        when (card.row) {
            BrowseRow.SEASONS -> {
                val i = displayed.seasonStart(card.id.toIntOrNull() ?: return)
                val episode = displayed.episodes.getOrNull(i) ?: return
                jumpTo(episode)
            }
            BrowseRow.FINDER -> showFinder()
            BrowseRow.EPISODES -> {
                if (!visitCurrent()) return
                val episode = index.byId[card.id] ?: return
                if (index.concealed(card.id, detail.watchedVideoIds, protect, focus)) {
                    focusOn(card)
                    return
                }
                if (!episode.mayAutoAdvance()) return
                close {
                    if (card.id != index.current && active() && latestIndex.byId[card.id] === episode &&
                        visitCurrent()) latestEpisode(episode)
                    latestDismiss()
                }
            }
            BrowseRow.COLLECTION, BrowseRow.RELATED -> {
                if (latestOrder !== order || order?.current?.invoke() == false) return
                val group = extras.collection
                val items = if (card.row == BrowseRow.COLLECTION) group?.parts.orEmpty() else extras.related
                val title = items.firstOrNull { it.id == card.id } ?: return
                if (title.id == group?.currentPartId) { close(); return }
                scope.launch(start = CoroutineStart.UNDISPATCHED) {
                    pendingTitle = currentCoroutineContext().job
                    try {
                        val item = if (card.row == BrowseRow.COLLECTION && order != null) {
                            if (optional { order.certify() } != true) return@launch
                            title
                        } else resolveRelatedDetailTitle(title)
                        ensureActive()
                        pendingTitle = null
                        if (active() && latestOrder === order && order?.current?.invoke() != false) close {
                            val available = if (card.row == BrowseRow.COLLECTION)
                                latestExtras.collection?.parts.orEmpty() else latestExtras.related
                            if (active() && latestOrder === order && order?.current?.invoke() != false &&
                                available.any { it.id == title.id && it.type == title.type }) latestTitle(item)
                            else latestDismiss()
                        }
                    } finally {
                        pendingTitle = null
                    }
                }
            }
        }
    }
    val editableTitles = remember(recommendations, extras.related) {
        if (recommendations == null) emptyList() else extras.related.filter { HiddenRecommendation.from(it) != null }
    }
    val related = if (focus?.row == BrowseRow.RELATED) editableTitles.firstOrNull { it.id == focus.id } else null
    fun options(item: MetaItem) {
        held = null
        if (afterExit == null && active() && recommendations?.current() == true && pendingTitle == null &&
            findIn == null && latestExtras.related.any { it === item }) menu = item
    }
    fun hideRelated(item: MetaItem) {
        if (menu !== item) return
        menu = null
        if (afterExit != null || !active() || recommendations?.current() != true || pendingTitle != null ||
            findIn != null || latestExtras.related.none { it === item }) return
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
    val latestBack by rememberUpdatedState(onBack)
    fun back() = close { latestBack() }
    fun chooseMini(action: MiniAction) {
        if (mini == null || afterExit != null || findIn != null || menu != null || !active()) return
        if (action != MiniAction.TOGGLE) {
            pendingTitle?.cancel()
            held = null
            jump = null
        }
        mini.visit.perform(action)
    }
    Dialog(onDismissRequest = { back() }, properties = DialogProperties(
        usePlatformDefaultWidth = false, decorFitsSystemWindows = mini == null,
    )) {
        // The panel supplies the only tint. A platform scrim would also dim the uncovered video.
        val window = (LocalView.current.parent as? DialogWindowProvider)?.window
        DisposableEffect(window) {
            window?.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            window?.setWindowAnimations(0)
            onDispose { }
        }
        LaunchedEffect(afterExit, reduced) {
            val finish = afterExit
            val opening = finish == null
            val target = if (opening) 1f else 0f
            val duration = browseSlideDuration(opening, progress.value, reduced)
            if (duration == 0) progress.snapTo(target)
            else progress.animateTo(target, tween(duration, easing = if (opening) browseEnter else browseExit))
            if (finish == null) entered.complete(Unit) else finish()
        }
        RecommendationUndo(recommendations)
        val finderSeason = findIn
        if (finderSeason != null) {
            val scores = ratings[finderSeason].orEmpty()
            val navigation = remember(index, finderSeason, detail.watchedVideoIds, protect, scores) {
                index.navigation(finderSeason, detail.watchedVideoIds, protect, scores)
            }
            // Check eligibility against the full inventory before intersecting it with the
            // manually browseable rows. A future or mismatched twin must still veto its ID.
            val excluded = remember(index, detail.videos) {
                detail.videos.mapNotNullTo(mutableSetOf()) { row ->
                    row.id.takeIf { it == index.current || it !in index.byId }
                }
            }
            fun finderCurrent() = active() && visitCurrent() && findIn == finderSeason && afterExit == null
            EpisodeFinderDialog(navigation, tv, onJump = ::jumpTo, dismiss = { findIn = null },
                order = ordering?.takeIf { it.first == finderSeason }?.second ?: EpisodeOrder.ASCENDING,
                onOrder = { if (finderCurrent()) ordering = finderSeason to it },
                shuffle = if (filters != null && index.current != null) {
                    FinderShuffle(detail, index.current, excluded, filters, ::finderCurrent)
                } else null,
            )
        }
        LaunchedEffect(tv, finderSeason, menu, recommendations?.change) {
            if (tv && finderSeason == null && menu == null && recommendations?.change == null) remote.requestFocus()
        }
        LaunchedEffect(held, timeout) {
            val press = held ?: return@LaunchedEffect
            kotlinx.coroutines.delay(timeout)
            if (held === press && latestExtras.related.any { it === press.item }) options(press.item)
        }
        LaunchedEffect(menu, extras.related) {
            if (menu != null && extras.related.none { it === menu }) menu = null
        }
        LaunchedEffect(focus?.row, rows.rows, jump, style, reduced) {
            if (jump == null && tv && focus != null) vertical.reveal(rows.rows.indexOf(focus.row), reduced)
        }
        val episodeFocus = focus?.takeIf { tv && it.row == BrowseRow.EPISODES }?.id
        LaunchedEffect(episodeFocus, jump, displayed, style, reduced) {
            val destination = jump
            val id = destination ?: episodeFocus
            val i = if (id != null) displayed.episodes.indexOfFirst { it.id == id }
                else if (lastEpisode == null && deliberate == null) displayed.anchor else -1
            // One visit owns both axes. A no-op horizontal move must not cancel a vertical return.
            coroutineScope {
                if (destination != null) launch { vertical.reveal(0, reduced, alignStart = true) }
                if (i >= 0 && index.episodes.isNotEmpty()) launch {
                    if (destination != null && !reduced && episodeScroll.layoutInfo.visibleItemsInfo.none { it.index == i }) {
                        // A distant season can be hundreds of cells away. Change it under a short fade.
                        episodeFade.animateTo(0f, tween(90))
                        episodeScroll.scrollToItem(i)
                    } else episodeScroll.reveal(i, reduced, alignStart = destination != null)
                }
            }
            if (episodeFade.value != 1f) episodeFade.animateTo(1f, VortXMotion.stateAware(reduced))
            if (jump == destination) jump = null
        }
        LaunchedEffect(vertical.isScrollInProgress, episodeScroll.isScrollInProgress) {
            if (!tv && (vertical.isScrollInProgress || episodeScroll.isScrollInProgress)) focusOn(null)
        }
        val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
        val frame = mini?.layout
        val outer = if (frame == null) Modifier else Modifier.windowInsetsPadding(WindowInsets.safeDrawing)
        Box(Modifier.fillMaxSize().then(outer).focusRequester(remote)
            .playerSheetBackKeys(path.takeIf { findIn == null && menu == null }, ::back)
            .onPreviewKeyEvent { event ->
            if (afterExit != null) return@onPreviewKeyEvent true
            if (findIn != null || menu != null) return@onPreviewKeyEvent false
            val native = event.nativeKeyEvent
            val activate = event.key.isBrowseActivation()
            if (tv && activate && event.type == KeyEventType.KeyUp) {
                val press = held
                held = null
                when (press?.release(related, native.keyCode, native.eventTime, timeout, native.isCanceled)) {
                    BrowseActivation.OPEN -> focus?.let(::pick)
                    BrowseActivation.OPTIONS -> related?.let(::options)
                    null -> Unit
                }
                return@onPreviewKeyEvent true
            }
            if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
            val button = miniFocus
            if (tv && button != null && native.hasNoModifiers()) {
                when {
                    activate -> if (native.repeatCount == 0) chooseMini(button)
                    event.key == Key.DirectionDown -> miniFocus = null
                    event.key == Key.DirectionLeft -> miniFocus = button.move(-1, rtl)
                    event.key == Key.DirectionRight -> miniFocus = button.move(1, rtl)
                    event.key != Key.DirectionUp -> return@onPreviewKeyEvent false
                }
                return@onPreviewKeyEvent true
            }
            if (related != null && event.key == Key.F10 && event.isShiftPressed) {
                if (native.repeatCount == 0) options(related)
                return@onPreviewKeyEvent true
            }
            if (event.key == Key.Search && native.hasNoModifiers() && index.episodes.size > 1) {
                if (native.repeatCount == 0) showFinder()
                return@onPreviewKeyEvent true
            }
            if (!tv || !native.hasNoModifiers()) return@onPreviewKeyEvent false
            if (activate) {
                if (native.repeatCount == 0 && focus != null) {
                    if (related != null) held = BrowsePress(related, native.keyCode, native.eventTime)
                    else pick(focus)
                }
                return@onPreviewKeyEvent true
            }
            when (event.key) {
                Key.DirectionUp, Key.DirectionDown, Key.DirectionLeft, Key.DirectionRight -> {
                    val x = when (event.key) { Key.DirectionLeft -> -1; Key.DirectionRight -> 1; else -> 0 }
                    val y = when (event.key) { Key.DirectionUp -> -1; Key.DirectionDown -> 1; else -> 0 }
                    val next = rows.move(focus, x, y, activeId, remembered, rtl = rtl)
                    if (next == null && y < 0) {
                        if (mini == null) back() else {
                            held = null
                            pendingTitle?.cancel()
                            miniFocus = MiniAction.RESTORE
                        }
                    } else if (next != null) focusOn(next)
                    true
                }
                else -> false
            }
        }.focusable(tv)) {
            val panelBounds = if (frame == null) {
                Box(Modifier.matchParentSize().focusProperties { canFocus = false }.clickable(
                    interactionSource = null, indication = null, onClickLabel = stringResource(R.string.mini_close_browser),
                    onClick = { close() },
                ))
                Modifier.align(Alignment.BottomCenter).fillMaxWidth().fillMaxHeight(if (tv) 0.74f else 0.78f)
            } else {
                Box(Modifier.align(Alignment.TopStart).offset(y = frame.top.dp).size(frame.videoWidth.dp, frame.videoHeight.dp)
                    .focusProperties { canFocus = false }.clickable(
                        interactionSource = null, indication = null, onClickLabel = stringResource(R.string.mini_restore),
                        onClick = { chooseMini(MiniAction.RESTORE) },
                    ))
                MiniPlayerBar(mini, tv, miniFocus, afterExit == null, ::chooseMini)
                Modifier.align(Alignment.BottomEnd).size(frame.browserWidth.dp, frame.browserHeight.dp)
            }
            val radius = if (tv) 40.dp else 25.dp
            Column(
                panelBounds
                    .graphicsLayer {
                        // Slide from the actual edge. Fading this entire glass layer also required
                        // an offscreen buffer the size of the drawer on every frame over the video.
                        translationY = size.height * (1f - progress.value)
                    }
                    .vortxGlass(RoundedCornerShape(topStart = radius, topEnd = radius),
                        fill = panel, shadow = VortXGlass.Shadow.flat)
                    .windowInsetsPadding(WindowInsets.safeDrawing),
            ) {
                if (!tv) Row(
                    Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(start = 16.dp, end = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(detail.name.displayLabel(), Modifier.weight(1f).semantics { heading() }, color = Color.White, style = browseInk,
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (mini == null) IconButton(onClick = { close() }) {
                        GlassIcon(Icons.Default.ExpandMore, stringResource(R.string.mini_close_browser))
                    }
                }
                Box(Modifier.fillMaxWidth().height(4.dp)) {
                    if (pendingTitle != null) LinearProgressIndicator(Modifier.fillMaxWidth(), color = accent)
                }
                BrowseRails(vertical) { viewport, height ->
                    items(rows.rows, key = { it.name }) rowItem@{ row ->
                        val ids = rows.ids(row)
                        val chosen = focus?.takeIf { it.row == row }
                        val heading = when (row) {
                            BrowseRow.EPISODES -> stringResource(R.string.player_episodes)
                            BrowseRow.SEASONS -> stringResource(R.string.discover_seasons)
                            BrowseRow.FINDER -> {
                                val ring by animateFloatAsState(if (chosen != null) 1f else 0f,
                                    VortXMotion.stateAware(reduced), label = "finder focus")
                                TextButton(
                                    onClick = { pick(BrowseFocus(row, ids.first())) },
                                    modifier = Modifier.padding(start = leading).focusProperties { canFocus = false }
                                        .border(2.dp, Color.White.copy(alpha = ring), RoundedCornerShape(8.dp)),
                                ) {
                                    GlassIcon(Icons.Default.Search, null)
                                    Text(stringResource(R.string.episode_find), Modifier.padding(start = 8.dp),
                                        color = Color.White, style = browseInk)
                                }
                                return@rowItem
                            }
                            BrowseRow.COLLECTION -> extras.collectionHeading
                            BrowseRow.RELATED -> stringResource(R.string.post_play_related)
                        }
                        val horizontal = if (row == BrowseRow.EPISODES) episodeScroll else rememberLazyListState(
                            initialFirstVisibleItemIndex = when (row) {
                                BrowseRow.COLLECTION -> rows.collectionAnchor
                                BrowseRow.SEASONS -> ids.indexOf(season?.toString()).coerceAtLeast(0)
                                else -> 0
                            },
                        )
                        LaunchedEffect(chosen, ids, viewport, height, style, reduced) {
                            if (tv && chosen != null && row != BrowseRow.EPISODES) {
                                horizontal.reveal(ids.indexOf(chosen.id), reduced)
                            }
                        }
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(heading.displayLabel(), Modifier.padding(start = leading).semantics { heading() }, color = Color.White, style = browseInk,
                                fontSize = if (tv) 18.sp else 16.sp, lineHeight = 24.sp, fontWeight = FontWeight.SemiBold,
                                maxLines = 1, overflow = TextOverflow.Ellipsis)
                            if (!tv && row == BrowseRow.EPISODES && ids.size > 1) {
                                TextButton(onClick = ::showFinder, modifier = Modifier.padding(start = 8.dp)) {
                                    GlassIcon(Icons.Default.Search, null)
                                    Text(stringResource(R.string.episode_find), Modifier.padding(start = 6.dp),
                                        color = Color.White, style = browseInk)
                                }
                            }
                        }
                        val density = LocalDensity.current
                        val layout = remember(viewport, height, density, tv, row, style, reduced) {
                            BrowseCardLayout(viewport, tv, row, style, reduced, height, density)
                        }
                        BrowseMotion(horizontal) {
                            val episodes = row == BrowseRow.EPISODES
                            LazyRow(
                                modifier = Modifier.padding(start = leading - layout.gutter)
                                    .then(if (episodes) Modifier.graphicsLayer { alpha = episodeFade.value } else Modifier),
                                state = horizontal, contentPadding = PaddingValues(top = layout.headroom, end = layout.tail),
                            ) {
                                items(ids, key = { it }) { id ->
                                    val cell = BrowseFocus(row, id)
                                    val ep = if (episodes) index.byId[id] else null
                                    val hidden = ep != null && index.concealed(id, detail.watchedVideoIds, protect,
                                        focus.takeIf { finderSeason == null })
                                    val item = when (row) {
                                        BrowseRow.COLLECTION -> extras.collection?.parts?.firstOrNull { it.id == id }
                                        BrowseRow.RELATED -> extras.related.firstOrNull { it.id == id }
                                        else -> null
                                    }
                                    val score = ep?.takeUnless { hidden }?.let { ratings[it.season]?.get(it.episode)?.headline }
                                        ?.takeIf { it.isFinite() && it > 0 && it <= 10 }
                                    val poster = if (row == BrowseRow.SEASONS) posters[id.toInt()] else null
                                    val art = remember(index, detail, cell, item, poster, landscape, hidden, protect) {
                                        index.artwork(cell, detail, item, poster, landscape, protect, hidden)
                                    }
                                    val caption = if (ep == null || hidden) "" else PlayerBrowseText.teaser(ep.overview).displayLabel()
                                    val relatedScores = if (row == BrowseRow.RELATED && item != null) {
                                        val percent = extras.relatedTmdb[id]
                                        remember(item, percent) { browseRelatedRatings(item, percent) }
                                    } else null
                                    val editable = item?.takeIf { row == BrowseRow.RELATED && it in editableTitles }
                                    Box(Modifier.padding(horizontal = layout.gutter)) {
                                        BrowserCard(
                                            layout = layout,
                                            label = when {
                                                ep != null -> "S" + ep.season + " E" + ep.episode
                                                row == BrowseRow.SEASONS -> stringResource(R.string.episode_chart_season, id.toInt())
                                                item?.watched == true -> "✓ " + item.name.displayLabel()
                                                else -> item?.name.orEmpty().displayLabel()
                                            }, art = art, tv = tv, episode = ep != null, caption = caption, score = score,
                                            relatedScores = relatedScores,
                                            active = (ep != null && id == index.current) ||
                                                (row == BrowseRow.COLLECTION && id == extras.collection?.currentPartId),
                                            selectedSeason = row == BrowseRow.SEASONS && id == season?.toString(),
                                            accent = accent, hidden = hidden, focused = cell == focus,
                                            onFocus = { if (it) focusOn(cell) else if (deliberate == cell) focusOn(null) },
                                            onOptions = if (editable != null) ({ options(editable) }) else null,
                                            onClick = { pick(cell) },
                                        )
                                        if (editable != null && menu === editable) {
                                            BrowseOptions(tv, onHide = { hideRelated(editable) }, dismiss = { menu = null })
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (extras.related.isEmpty()) item {
                        Column(Modifier.padding(horizontal = leading, vertical = 8.dp)) {
                            Text(stringResource(R.string.post_play_related), fontWeight = FontWeight.SemiBold, color = Color.White, style = browseInk)
                            if (extras.loading) CircularProgressIndicator(Modifier.padding(top = 8.dp).size(20.dp), color = accent)
                            else Text("No recommendations available", color = Color.White, style = browseInk)
                        }
                    }
                }
            }
        }
    }
}

private val browseInk
    @Composable get() = LocalTextStyle.current.copy(shadow = VortXGlass.inkShadow)

@Composable
private fun BrowseRails(state: LazyListState, content: LazyListScope.(Dp, Dp) -> Unit) {
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val width = maxWidth
        val height = maxHeight - 24.dp
        BrowseMotion(state) {
            LazyColumn(state = state, contentPadding = PaddingValues(vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(18.dp)) { content(width, height) }
        }
    }
}

private fun browseLeading(tv: Boolean) = if (tv) PosterViewportGeometryPolicy.TV_EDGE_INSET.dp else 18.dp

/** Measure the drawer itself so a docked player, a split window and a full TV use the same focus rules. */
internal class BrowseCardLayout(
    viewport: Dp, tv: Boolean, row: BrowseRow, style: PosterStylePreferences.State, reduced: Boolean,
    railHeight: Dp = Dp.Infinity, density: Density = Density(1f),
) {
    private val episodes = row == BrowseRow.EPISODES
    private val wide = episodes || style.landscape
    private val spacious = viewport >= 960.dp
    val leading = browseLeading(tv)
    val gutter = if (tv) 21.dp else if (spacious) 14.dp else 10.dp
    val headroom = if (tv) 28.dp else if (spacious) 19.dp else 15.dp
    val lift = if (reduced) 0.dp else if (tv) 6.dp else 3.dp
    val focusScale = if (reduced) 1f else if (tv) 1.055f else 1.04f
    val radius = when {
        style.radius != PosterStylePreferences.RadiusPreset.ROUNDED -> style.radius.radius
        tv -> 26.dp
        spacious -> 19.dp
        else -> style.radius.radius
    }
    val labelLines = if (episodes || row == BrowseRow.SEASONS) 1 else 2
    val labelLine = if (tv) 19.sp else 17.sp
    val captionLine = if (tv) 17.sp else 15.sp
    val gap = if (tv) 10.dp else 6.dp
    val aspect = if (wide) 16f / 9 else 2f / 3

    // Keep the title and synopsis in view on a short TV or rotated phone. Tiny docks can still scroll.
    private val pictureHeight = with(density) {
        val heading = 24.sp.toDp().coerceAtLeast(if (episodes && !tv) 48.dp else 0.dp)
        val labels = labelLine.toDp() * labelLines + gap + if (episodes) captionLine.toDp() * 2 + gap else 0.dp
        railHeight - heading - headroom - labels
    }
    private val available = (viewport - leading * 2).coerceAtLeast(1.dp)
    val width = when {
        !wide -> when {
            tv -> style.width.tvWidth
            spacious -> style.width.regularWidth
            else -> style.width.compactWidth
        }
        tv -> PosterViewportGeometryPolicy.TV_CINEMATIC_CARD_WIDTH.dp
        spacious -> 264.dp
        else -> ((available - gutter * 2) / 2).coerceIn(152.dp, 192.dp)
    }.coerceAtMost((pictureHeight * aspect).coerceAtLeast(if (wide) 152.dp else 92.dp)).coerceAtMost(available)

    // Each item owns its focus gutters. Even a finale or last film can align under the heading.
    val tail = if (row == BrowseRow.EPISODES || row == BrowseRow.COLLECTION) {
        (viewport - leading - width - gutter).coerceAtLeast(leading - gutter)
    } else leading - gutter
}

private fun Key.isBrowseActivation() = when (this) {
    Key.Enter, Key.NumPadEnter, Key.DirectionCenter, Key.ButtonA -> true
    else -> false
}

@Composable
private fun BrowseOptions(tv: Boolean, onHide: () -> Unit, dismiss: () -> Unit) {
    val action = remember { FocusRequester() }
    var pressed by remember { mutableStateOf<Key?>(null) }
    DropdownMenu(expanded = true, onDismissRequest = dismiss, containerColor = VortXTheme.colors.canvas) {
        DropdownMenuItem(
            text = { Text(stringResource(R.string.recommendation_not_interested)) },
            leadingIcon = { Icon(Icons.Default.VisibilityOff, null) },
            modifier = Modifier.focusRequester(action).onPreviewKeyEvent { event ->
                // The release of the hold that opened this popup is not a second confirmation.
                if (!event.key.isBrowseActivation()) return@onPreviewKeyEvent false
                if (event.type == KeyEventType.KeyDown && event.nativeKeyEvent.repeatCount == 0) pressed = event.key
                if (event.type == KeyEventType.KeyUp) {
                    if (event.key == pressed && !event.nativeKeyEvent.isCanceled) onHide()
                    pressed = null
                }
                true
            },
            onClick = onHide,
        )
        LaunchedEffect(tv) { if (tv) { withFrameNanos { }; action.requestFocus() } }
    }
}

@Composable
private fun BrowserCard(
    layout: BrowseCardLayout,
    label: String,
    art: BrowseArtwork,
    tv: Boolean,
    episode: Boolean,
    caption: String,
    score: Double?,
    relatedScores: MdbListRatings?,
    active: Boolean,
    selectedSeason: Boolean,
    accent: Color,
    hidden: Boolean,
    focused: Boolean,
    onFocus: (Boolean) -> Unit,
    onOptions: (() -> Unit)?,
    onClick: () -> Unit,
) {
    val shape = RoundedCornerShape(layout.radius)
    val interactions = remember { MutableInteractionSource() }
    val hover by interactions.collectIsHoveredAsState()
    val pressed by interactions.collectIsPressedAsState()
    val reduced = VortXTheme.reducedMotion
    val focus by animateFloatAsState(if (focused) 1f else 0f,
        VortXMotion.heroAware(reduced), label = "browse focus")
    val press by animateFloatAsState(if (pressed && !reduced) VortXMotion.PRESS_SCALE else 1f,
        VortXMotion.stateAware(reduced), label = "browse press")
    val action = if (onOptions != null) stringResource(R.string.recommendation_hide_title, label) else null
    val latestFocus by rememberUpdatedState(onFocus)
    if (!tv) {
        DisposableEffect(hover) {
            if (hover) latestFocus(true)
            onDispose { if (hover) latestFocus(false) }
        }
        DisposableEffect(Unit) { onDispose { latestFocus(false) } }
    }
    Column(
        Modifier.width(layout.width).focusProperties { canFocus = !tv }
            .onFocusChanged { if (!tv) onFocus(it.hasFocus) }
            .semantics {
                if (onOptions != null && action != null) {
                    customActions = listOf(CustomAccessibilityAction(action) { onOptions(); true })
                }
            }
            .combinedClickable(
                interactionSource = interactions, indication = null, role = Role.Button,
                onLongClick = onOptions, onLongClickLabel = action,
                onClickLabel = if (hidden) "Reveal preview" else null, onClick = onClick,
            ),
        verticalArrangement = Arrangement.spacedBy(layout.gap),
    ) {
        Box(Modifier.fillMaxWidth().aspectRatio(layout.aspect)
            .graphicsLayer {
                val scale = (1f + (layout.focusScale - 1f) * focus) * press
                scaleX = scale
                scaleY = scale
                translationY = -layout.lift.toPx() * focus
                shadowElevation = (3f + 11f * focus).dp.toPx()
                ambientShadowColor = accent
                spotShadowColor = accent
                this.shape = shape
                clip = true
            }
            .background(Color.Black.copy(alpha = .32f))) {
            // Discard a revealed painter synchronously. No outgoing still may fade through concealment.
            key(art, hidden) {
                if (art.wide && !hidden) {
                    ArtworkOverFallback(art.backdrops, null, fallback = {
                        FallbackArtwork(art.posters, null, Modifier.fillMaxSize(),
                            contentScale = ContentScale.Fit, crossfade = false)
                    })
                } else {
                    val urls = if (hidden) art.posters else art.posters + art.backdrops
                    FallbackArtwork(urls, null, Modifier.matchParentSize().then(if (hidden) Modifier.blur(14.dp) else Modifier),
                        crossfade = false)
                }
            }
            if (hidden) {
                Box(Modifier.matchParentSize().background(Color.Black.copy(alpha = 0.55f)))
                Icon(Icons.Default.VisibilityOff, stringResource(R.string.episode_find_hidden),
                    Modifier.align(Alignment.Center).size(21.dp), tint = Color.White)
            }
            if (!hidden && relatedScores != null) RatingScoresPlate(
                ratings = relatedScores, textSize = if (tv) 13 else 10,
                modifier = Modifier.align(Alignment.TopStart).padding(if (tv) 10.dp else 6.dp),
            )
            if (score != null) Text(
                "★ " + String.format(Locale.getDefault(), "%.1f", score),
                Modifier.align(Alignment.TopEnd).padding(6.dp).background(Color.Black.copy(alpha = 0.86f), shape)
                    .padding(horizontal = 7.dp, vertical = 2.dp),
                color = Color.White, fontSize = 12.sp, fontWeight = FontWeight.SemiBold,
            )
            if (active) Icon(Icons.Default.PlayArrow, stringResource(R.string.playback_info_section_player),
                Modifier.align(Alignment.BottomStart).padding(6.dp).size(22.dp)
                    .background(Color.Black.copy(alpha = 0.8f), shape).padding(2.dp), tint = Color.White)
            Box(Modifier.matchParentSize().border(1.dp, Color.White.copy(alpha = .16f), shape))
            Box(Modifier.matchParentSize().graphicsLayer { alpha = focus }
                .border(if (tv) 4.dp else 2.dp, Color.White, shape))
        }
        Text(label, color = if (active || selectedSeason) VortXTheme.colors.accentBright else Color.White, style = browseInk,
            minLines = layout.labelLines, maxLines = layout.labelLines, overflow = TextOverflow.Ellipsis,
            fontSize = if (tv) 15.sp else 14.sp, lineHeight = layout.labelLine, fontWeight = FontWeight.SemiBold)
        if (episode) Text(caption, minLines = 2, maxLines = 2, overflow = TextOverflow.Ellipsis, style = browseInk,
            fontSize = if (tv) 14.sp else 12.sp, lineHeight = layout.captionLine,
            color = Color.White.copy(alpha = 0.84f))
    }
}
