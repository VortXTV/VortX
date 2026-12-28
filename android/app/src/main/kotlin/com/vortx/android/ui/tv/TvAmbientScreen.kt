package com.vortx.android.ui.tv

import android.content.Context
import android.content.SharedPreferences
import android.os.SystemClock
import android.text.format.DateFormat
import android.view.KeyEvent as AndroidKeyEvent
import androidx.activity.compose.BackHandler
import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.onPreInterceptKeyBeforeSoftKeyboard
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.vortx.android.R
import com.vortx.android.ambient.AmbientFeed
import com.vortx.android.ambient.AmbientIdleController
import com.vortx.android.ambient.AmbientSlide
import com.vortx.android.config.RemoteConfig
import com.vortx.android.data.AuthRepository
import com.vortx.android.data.CatalogRepository
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailSurface
import com.vortx.android.home.recommendationBoard
import com.vortx.android.ui.components.rememberRecommendations
import com.vortx.android.library.WatchlistStore
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.ui.UiState
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.HomeViewModel
import com.vortx.android.ui.viewmodel.StremioXViewModelFactory
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Date
import java.util.Locale
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

/*
 * Ambient screen on Android TV, the twin of Apple's AmbientScreen.swift; the shared rules are AmbientIdleController.
 * TvAmbientHost wraps the browse shell. Every remote key restarts the countdown, and once the shell has sat untouched
 * for the chosen delay this profile's own shows fill the screen, drifting slowly and dimming in steps. Select on a
 * Continue Watching slide resumes it; any other key only closes the screen. Playback, a title page and the profile
 * picker replace the shell, so ambient never shows over them; a dialog (a PIN, an alert), an app in the background
 * or a TvAmbientBlocker also hold it back. After the maximum time the TV's own screen saver or sleep takes over.
 */

/** Ambient settings live in the shared app settings file, as every other setting does (device-local keys). */
internal object TvAmbientSettings {
    private const val FILE = "vortx_settings"

    fun prefs(context: Context): SharedPreferences =
        context.applicationContext.getSharedPreferences(FILE, Context.MODE_PRIVATE)

    // Typed reads (the ambient tick reads these every second); a value of the wrong type reads as the default.
    fun enabled(context: Context): Boolean = AmbientIdleController.isEnabled(
        runCatching { prefs(context).getBoolean(AmbientIdleController.ENABLED_KEY, false) }.getOrNull(),
    )

    fun setEnabled(context: Context, value: Boolean) {
        prefs(context).edit().putBoolean(AmbientIdleController.ENABLED_KEY, value).apply()
    }

    fun delayMinutes(context: Context): Int = AmbientIdleController.readDelayMinutes(
        runCatching {
            prefs(context).getInt(AmbientIdleController.DELAY_KEY, AmbientIdleController.DELAY_DEFAULT_MINUTES)
        }.getOrNull(),
    )

    fun setDelayMinutes(context: Context, minutes: Int) {
        prefs(context).edit().putInt(AmbientIdleController.DELAY_KEY, AmbientIdleController.delayMinutes(minutes)).apply()
    }

    fun genericArt(context: Context): Boolean = AmbientIdleController.usesGenericArt(
        runCatching { prefs(context).getBoolean(AmbientIdleController.GENERIC_ART_KEY, false) }.getOrNull(),
    )

    fun setGenericArt(context: Context, value: Boolean) {
        prefs(context).edit().putBoolean(AmbientIdleController.GENERIC_ART_KEY, value).apply()
    }
}

/** What the rotation shows, and the exact Home items a Select press may resume. */
internal data class TvAmbientFeed(val slides: List<AmbientSlide>, val resumeItems: Map<String, MetaItem>) {
    fun display(viewer: TvAmbientViewer?, shownSeconds: Double): TvAmbientDisplay {
        if (viewer == null || !viewer.token.isActive) return TvAmbientDisplay.GENERIC
        val slide = slides.getOrNull(AmbientIdleController.slideIndex(shownSeconds, slides.size))
        if (slide == null || slide.kind == AmbientSlide.Kind.GENERIC) return TvAmbientDisplay.GENERIC
        return TvAmbientDisplay(viewer, slide, resumeItems[slide.identity])
    }
}

internal data class TvAmbientViewer(val token: PlaybackOwnerToken, val profileId: String, val isKids: Boolean)

/** The remote acts on the exact frame selected for display, even at a rotation boundary. */
internal data class TvAmbientDisplay(val viewer: TvAmbientViewer?, val slide: AmbientSlide, private val item: MetaItem?) {
    fun resumeFor(current: TvAmbientViewer?): MetaItem? =
        item?.takeIf { slide.resumable && viewer != null && viewer == current && viewer.token.isActive }

    companion object {
        val GENERIC = TvAmbientDisplay(null, AmbientSlide.GENERIC, null)
    }
}

/** Swallow the remote key that dismissed ambient through its release, then resume at most once. */
internal class TvAmbientPress {
    private var swallowKeyCode: Int? = null
    private var pendingResume: TvAmbientDisplay? = null

    fun arm(keyCode: Int, resume: TvAmbientDisplay?) {
        swallowKeyCode = keyCode
        pendingResume = resume
    }

    fun intercept(keyCode: Int, freshDown: Boolean, release: Boolean, onRelease: (TvAmbientDisplay) -> Unit): Boolean {
        // A focus handoff can drop KeyUp. A new press, even on the same key, owns its own release.
        if (freshDown) clear()
        if (swallowKeyCode != keyCode) return false
        if (release) {
            val pending = pendingResume
            clear()
            pending?.let(onRelease)
        }
        return true
    }

    private fun clear() {
        swallowKeyCode = null
        pendingResume = null
    }
}

/**
 * Builds the rotation from Home's loaded rows (already under the profile's Kids and maturity rules) and the
 * profile's watchlist. Continue Watching is only this device's own row: a read-only row from another service never
 * resumes. Today's episodes come from the upcoming episodes row, and show their show's own art from another row,
 * never the episode still.
 */
internal fun buildTvAmbientFeed(
    rows: List<Catalog>,
    watchlist: List<MetaItem>,
    isKids: Boolean,
    genericArt: Boolean,
    now: Instant,
    zone: ZoneId,
    locale: Locale,
    forYouRows: List<Catalog> = rows,
): TvAmbientFeed {
    val upcomingId = HomeRail.UPCOMING_EPISODES.catalogId
    val continueWatching = rows.firstOrNull { it.id == HomeRail.CONTINUE_CATALOG_ID && !it.readOnly }?.items.orEmpty()
    val art = HashMap<String, String>()
    (rows.filter { it.id != upcomingId }.flatMap { it.items } + watchlist).forEach { item ->
        (item.background ?: item.poster)?.let { art.putIfAbsent(artKey(item), it) }
    }
    // The upcoming row captions each episode "S1E2 · Dec 13" in this device's locale and zone (ReleaseCalendarModel).
    val today = "· " + DateTimeFormatter.ofPattern("MMM d", locale).withZone(zone).format(now)
    val airingToday = rows.firstOrNull { it.id == upcomingId }?.items.orEmpty()
        .filter { it.type == MediaType.SERIES && it.caption?.endsWith(today) == true }
    val forYou = forYouRows.filter { HomeRail.forCatalog(it) == HomeRail.FOR_YOU }.flatMap { it.items }

    fun candidate(item: MetaItem, resumes: Boolean, picture: String?) = AmbientFeed.Candidate(
        id = item.id,
        type = item.type.id,
        title = item.name,
        poster = picture,
        // Up next: the stored episode is finished, so the title page chooses the next one.
        videoId = item.preferredEpisode?.takeIf { resumes && !it.upNext }?.videoIdentity,
        resumeSeconds = item.resumeSeconds?.takeIf { resumes && it > 0 },
    )

    val slides = AmbientFeed.build(
        continueWatching = continueWatching.map { candidate(it, resumes = true, picture = it.background ?: it.poster) },
        airingToday = airingToday.map { candidate(it, resumes = false, picture = art[artKey(it)]) },
        watchlist = watchlist.map { candidate(it, resumes = false, picture = it.background ?: it.poster) },
        forYou = forYou.map { candidate(it, resumes = false, picture = it.background ?: it.poster) },
        isKids = isKids,
        genericArt = genericArt,
    )
    val byIdentity = continueWatching.associateBy { "${AmbientSlide.Kind.CONTINUE_WATCHING.id}:${it.type.id}:${it.id}" }
    val resumeItems = slides.filter { it.resumable }.mapNotNull { slide -> byIdentity[slide.identity]?.let { slide.identity to it } }
    return TvAmbientFeed(slides, resumeItems.toMap())
}

private fun artKey(item: MetaItem) = "${item.type.id}:${item.id}"

/** Screens inside the shell that ambient must never cover (the profile list, for one) register while shown. */
@Stable
internal class TvAmbientBlocks {
    var count by mutableIntStateOf(0)
        private set

    fun add() {
        count += 1
    }

    fun remove() {
        count = (count - 1).coerceAtLeast(0)
    }
}

internal val LocalTvAmbientBlocks = staticCompositionLocalOf<TvAmbientBlocks?> { null }
internal val LocalTvAmbientShowing = compositionLocalOf { false }
internal val LocalTvHeroCovered = compositionLocalOf { false }

/** Holds the ambient screen back for as long as the calling screen is shown. */
@Composable
internal fun TvAmbientBlocker() {
    val blocks = LocalTvAmbientBlocks.current ?: return
    DisposableEffect(blocks) {
        blocks.add()
        onDispose { blocks.remove() }
    }
}

@Stable
private class AmbientIdleState {
    var lastActivity by mutableLongStateOf(SystemClock.elapsedRealtime())
    var now by mutableLongStateOf(lastActivity)
    var blocked by mutableStateOf(true)
    var enabled by mutableStateOf(AmbientIdleController.ENABLED_DEFAULT)
    var remoteAllowed by mutableStateOf(AmbientIdleController.REMOTE_DEFAULT)
    var delayMinutes by mutableIntStateOf(AmbientIdleController.DELAY_DEFAULT_MINUTES)

    private val idleSeconds: Double get() = (now - lastActivity) / 1000.0
    val phase: AmbientIdleController.Phase
        get() = AmbientIdleController.phase(enabled, remoteAllowed, blocked, idleSeconds, delayMinutes)
    val shownSeconds: Double get() = AmbientIdleController.shownSeconds(idleSeconds, delayMinutes)

    fun noteActivity() {
        lastActivity = SystemClock.elapsedRealtime()
        now = lastActivity
    }

    fun readSettings(context: Context) {
        enabled = TvAmbientSettings.enabled(context)
        delayMinutes = TvAmbientSettings.delayMinutes(context)
        remoteAllowed = RemoteConfig.isFeatureOn(AmbientIdleController.REMOTE_FEATURE, AmbientIdleController.REMOTE_DEFAULT)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun TvAmbientHost(
    repo: CatalogRepository,
    auth: AuthRepository,
    blocked: Boolean,
    onResume: (MetaItem) -> Unit,
    content: @Composable () -> Unit,
) {
    val appContext = LocalContext.current.applicationContext
    val state = remember { AmbientIdleState() }
    val blocks = remember { TvAmbientBlocks() }
    val windowFocused = LocalWindowInfo.current.isWindowFocused
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val isBlocked = blocked || blocks.count > 0 || !windowFocused || WindowInsets.isImeVisible ||
        !lifecycle.isAtLeast(Lifecycle.State.RESUMED)
    LaunchedEffect(isBlocked) {
        state.blocked = isBlocked
        state.noteActivity()
    }
    LaunchedEffect(state, appContext) {
        while (isActive) {
            state.readSettings(appContext)
            state.now = SystemClock.elapsedRealtime()
            delay(if (state.enabled) 1_000L else 5_000L)
        }
    }
    val phase by remember(state) { derivedStateOf { state.phase } }
    val showing = !isBlocked && phase == AmbientIdleController.Phase.SHOWING

    // Keeps the TV screen saver away while ambient counts down or shows; lets go at the maximum time.
    val view = LocalView.current
    val holdsScreen = phase.holdsSystemIdle
    DisposableEffect(view, holdsScreen) {
        if (holdsScreen) view.keepScreenOn = true
        onDispose { if (holdsScreen) view.keepScreenOn = false }
    }

    // Home's own rows for this profile: the same activity-scoped Home model the shell shows, never a second load.
    val home: HomeViewModel? = if (state.enabled) {
        val factory = remember(repo, auth, appContext) {
            StremioXViewModelFactory(repo = repo, auth = auth, appContext = appContext, homeSurface = HomeRailSurface.TV)
        }
        viewModel<HomeViewModel>(factory = factory)
    } else {
        null
    }
    val profiles = if (home != null) ProfileStore.sharedOrNull() else null
    val activeProfile = profiles?.activeProfile?.collectAsStateWithLifecycle()?.value
    val pendingPress = remember(isBlocked, activeProfile) { TvAmbientPress() }
    val displayed = if (showing && home != null) {
        ambientDisplay(home, state.shownSeconds, activeProfile)
    } else {
        TvAmbientDisplay.GENERIC
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .onPreInterceptKeyBeforeSoftKeyboard { event ->
                // The on-screen keyboard can consume the key before it reaches onPreviewKeyEvent.
                if (event.type == KeyEventType.KeyDown && state.phase != AmbientIdleController.Phase.SHOWING) {
                    state.noteActivity()
                }
                false
            }
            .pointerInput(state) {
                awaitPointerEventScope {
                    var swallow = false
                    while (true) {
                        val event = awaitPointerEvent(PointerEventPass.Initial)
                        if (event.type == PointerEventType.Press || event.type == PointerEventType.Move ||
                            event.type == PointerEventType.Scroll
                        ) {
                            if (state.phase == AmbientIdleController.Phase.SHOWING) swallow = true
                            state.noteActivity()
                        }
                        // Keep consuming through release even after the overlay has disappeared.
                        if (swallow) event.changes.forEach { it.consume() }
                        if (event.changes.none { it.pressed }) swallow = false
                    }
                }
            }
            .onPreviewKeyEvent { event ->
                val native = event.nativeKeyEvent
                val consumed = pendingPress.intercept(
                    keyCode = native.keyCode,
                    freshDown = event.type == KeyEventType.KeyDown && native.repeatCount == 0,
                    release = event.type == KeyEventType.KeyUp,
                ) { pending ->
                    if (!isBlocked && !native.isCanceled && activeProfile == profiles?.active &&
                        state.phase == AmbientIdleController.Phase.WAITING
                    ) {
                        pending.resumeFor(currentAmbientViewer(appContext))?.let { item ->
                            home?.localContinueWatchingResume(item)?.let(onResume)
                        }
                    }
                }
                if (consumed) return@onPreviewKeyEvent true
                if (isBlocked || state.phase != AmbientIdleController.Phase.SHOWING) {
                    if (event.type == KeyEventType.KeyDown) state.noteActivity()
                    return@onPreviewKeyEvent false
                }
                if (event.type != KeyEventType.KeyDown) return@onPreviewKeyEvent true
                val press = when (native.keyCode) {
                    AndroidKeyEvent.KEYCODE_DPAD_CENTER, AndroidKeyEvent.KEYCODE_ENTER,
                    AndroidKeyEvent.KEYCODE_NUMPAD_ENTER, AndroidKeyEvent.KEYCODE_BUTTON_A -> AmbientIdleController.Press.SELECT
                    AndroidKeyEvent.KEYCODE_BACK, AndroidKeyEvent.KEYCODE_ESCAPE,
                    AndroidKeyEvent.KEYCODE_BUTTON_B -> AmbientIdleController.Press.BACK
                    else -> AmbientIdleController.Press.OTHER
                }
                val outcome = AmbientIdleController.pressOutcome(state.phase, press, displayed.slide.resumable)
                pendingPress.arm(native.keyCode, displayed.takeIf { showing && outcome == AmbientIdleController.PressOutcome.RESUME })
                state.noteActivity()
                true
            },
    ) {
        CompositionLocalProvider(
            LocalTvAmbientBlocks provides blocks,
            LocalTvAmbientShowing provides showing,
            LocalTvHeroCovered provides isBlocked,
        ) {
            content()
        }
        if (showing) {
            // Registered while shown, so it outranks every handler in the shell: Back only closes ambient.
            BackHandler { state.noteActivity() }
            // A privacy change must dispose the outgoing Crossfade, including its old artwork.
            key(displayed.viewer) {
                TvAmbientScreen(state = state, slide = displayed.slide)
            }
        }
    }
}

private fun currentAmbientViewer(context: Context): TvAmbientViewer? {
    val token = PlaybackOwnerEpoch.capture() ?: return null
    val store = ProfileStore.sharedOrNull() ?: return null
    val profile = store.active ?: return null
    if (store.needsPicker || TvAmbientSettings.genericArt(context) || !token.isActive) return null
    return TvAmbientViewer(token, profile.id, profile.isKids)
}

/** Scoped to this showing only. Until Home belongs to the same viewer, show no personal data. */
@Composable
private fun ambientDisplay(home: HomeViewModel, shownSeconds: Double, activeProfile: UserProfile?): TvAmbientDisplay {
    val appContext = LocalContext.current.applicationContext
    val viewer = remember { currentAmbientViewer(appContext) } ?: return TvAmbientDisplay.GENERIC
    if (activeProfile?.id != viewer.profileId || activeProfile?.isKids != viewer.isKids ||
        viewer != currentAmbientViewer(appContext)
    ) return TvAmbientDisplay.GENERIC

    val homeState by home.state.collectAsStateWithLifecycle()
    val watchlistStore = WatchlistStore.shared(appContext)
    val watchlist by watchlistStore.items.collectAsStateWithLifecycle()
    val rows = (homeState as? UiState.Success)?.data ?: return TvAmbientDisplay.GENERIC
    if (!home.ownsAmbientRows(rows, viewer.profileId) || watchlist !== watchlistStore.items.value) {
        return TvAmbientDisplay.GENERIC
    }
    val recommendations = rememberRecommendations()?.snapshot
    val owner by home.homeWatchOwner.collectAsStateWithLifecycle()
    val feed = remember(viewer, rows, watchlist, recommendations, owner) {
        // Only the generated slide source changes. Keep existing art for explicit upcoming episodes.
        buildTvAmbientFeed(rows, watchlist, viewer.isKids, false, Instant.now(), ZoneId.systemDefault(), Locale.getDefault(),
            forYouRows = recommendations.recommendationBoard(rows, owner))
    }
    return feed.display(viewer, shownSeconds)
}

/** One slide and, under Reduce Motion, the slide window its picture holds still for. */
private data class AmbientFrame(val slide: AmbientSlide, val window: Int)

@Composable
private fun TvAmbientScreen(state: AmbientIdleState, slide: AmbientSlide) {
    val reduced = VortXTheme.reducedMotion || !com.vortx.android.ui.prefs.currentVisualEffects().ambientMotion
    val shown = state.shownSeconds
    // Sample wall time on the idle tick. Elapsed time drives the rotation, even across clock changes.
    val minute = System.currentTimeMillis() / 60_000L
    val window = if (reduced) (shown / AmbientIdleController.SLIDE_SECONDS).toInt() else 0
    val drift = AmbientIdleController.drift(shown, reduced)
    val glide = if (reduced) snap<Float>() else tween<Float>(durationMillis = 1_000, easing = LinearEasing)
    val driftX by animateFloatAsState(drift.x.toFloat(), glide, label = "ambientDriftX")
    val driftY by animateFloatAsState(drift.y.toFloat(), glide, label = "ambientDriftY")
    val shade by animateFloatAsState(1f - AmbientIdleController.dimLevel(shown).toFloat(), tween(3_000), label = "ambientDim")
    val density = LocalDensity.current
    val label = when (slide.kind) {
        AmbientSlide.Kind.GENERIC -> stringResource(R.string.ambient_label_generic)
        AmbientSlide.Kind.CONTINUE_WATCHING -> stringResource(R.string.ambient_label_continue, slide.title.displayLabel())
        else -> stringResource(R.string.ambient_label_other, slide.title.displayLabel(), ambientCaption(slide.kind))
    }
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .semantics { contentDescription = label },
    ) {
        Crossfade(targetState = AmbientFrame(slide, window), animationSpec = if (reduced) snap() else tween(1_600), label = "ambientSlide") { frame ->
            // Under Reduce Motion each picture keeps its own still position, so the move hides inside the fade.
            val held = if (reduced) AmbientIdleController.drift(frame.window * AmbientIdleController.SLIDE_SECONDS.toDouble(), true) else null
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer {
                        translationX = with(density) { (held?.x?.toFloat() ?: driftX).dp.toPx() }
                        translationY = with(density) { (held?.y?.toFloat() ?: driftY).dp.toPx() }
                    },
            ) {
                AmbientSlideArt(frame.slide, minute)
            }
        }
        Box(modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = shade)))
    }
}

internal fun ambientTime(minute: Long, format: java.text.DateFormat): String = format.format(Date(minute * 60_000L))

@Composable
private fun AmbientSlideArt(slide: AmbientSlide, minute: Long) {
    val colors = VortXTheme.colors
    val context = LocalContext.current
    val generic = slide.kind == AmbientSlide.Kind.GENERIC
    Box(modifier = Modifier.fillMaxSize()) {
        if (generic || slide.poster == null) {
            Box(
                modifier = Modifier.fillMaxSize().background(
                    Brush.linearGradient(listOf(colors.accent.copy(alpha = 0.35f), colors.canvas, Color.Black)),
                ),
            )
        } else {
            com.vortx.android.ui.components.FallbackArtwork(
                urls = listOf(slide.poster), contentDescription = null, modifier = Modifier.fillMaxSize(),
                crossfade = false,
            )
        }
        Box(
            modifier = Modifier.fillMaxSize().background(
                Brush.verticalGradient(0.45f to Color.Transparent, 1f to colors.canvas.copy(alpha = 0.9f)),
            ),
        )
        // The clock moves with the picture, so nothing on screen stays on the same pixels for the hour.
        Column(
            modifier = Modifier.align(Alignment.TopEnd).padding(top = 48.dp, end = 64.dp),
            horizontalAlignment = Alignment.End,
        ) {
            Text(
                text = ambientTime(minute, DateFormat.getTimeFormat(context)),
                style = if (generic) VortXTheme.type.hero else VortXTheme.type.sectionTitle,
                color = colors.textPrimary,
            )
            if (generic) {
                Text(
                    text = DateTimeFormatter.ofLocalizedDate(FormatStyle.FULL).withLocale(Locale.getDefault())
                        .withZone(ZoneId.systemDefault()).format(Instant.ofEpochSecond(minute * 60L)),
                    style = VortXTheme.type.label,
                    color = colors.textSecondary,
                )
            }
        }
        if (!generic) {
            Column(
                modifier = Modifier
                    .align(Alignment.BottomStart)
                    .padding(start = 64.dp, bottom = 56.dp)
                    .widthIn(max = 760.dp),
            ) {
                Text(text = ambientCaption(slide.kind).uppercase(), style = VortXTheme.type.eyebrow, color = colors.textSecondary)
                Spacer(modifier = Modifier.height(8.dp))
                if (slide.title.isNotEmpty()) {
                    Text(text = slide.title.displayLabel(), style = VortXTheme.type.hero, color = colors.textPrimary, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                if (slide.resumable) {
                    Spacer(modifier = Modifier.height(12.dp))
                    Text(text = stringResource(R.string.ambient_resume_hint), style = VortXTheme.type.label, color = colors.textPrimary)
                }
            }
        }
    }
}

@Composable
private fun ambientCaption(kind: AmbientSlide.Kind): String = when (kind) {
    AmbientSlide.Kind.CONTINUE_WATCHING -> stringResource(R.string.ambient_kind_continue)
    AmbientSlide.Kind.AIRING_TODAY -> stringResource(R.string.ambient_kind_today)
    AmbientSlide.Kind.WATCHLIST -> stringResource(R.string.ambient_kind_watchlist)
    AmbientSlide.Kind.FOR_YOU -> stringResource(R.string.ambient_kind_for_you)
    AmbientSlide.Kind.GENERIC -> ""
}
