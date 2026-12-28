package com.vortx.android.preshow

import android.os.SystemClock
import android.widget.Toast
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalAccessibilityManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.advisories.AdvisorySubject
import com.vortx.android.advisories.AdvisoryViewer
import com.vortx.android.advisories.rememberAdvisoryViewer
import com.vortx.android.advisories.word
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.player.MpvEngineFactory
import com.vortx.android.player.PlayerEngineRouter
import com.vortx.android.ratings.RatingsFormat
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.screens.SettingsSection
import com.vortx.android.ui.screens.ToggleRow
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.tv.TvPlayButton
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.Playback
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

@Composable
internal fun PreshowSettingsSection() {
    val viewer = rememberAdvisoryViewer() ?: return
    var saved by remember(viewer) { mutableStateOf(viewer.preshow()) }
    val settings = saved ?: return
    var failed by remember(viewer) { mutableStateOf(false) }
    fun update(next: PreshowSettings) {
        failed = !viewer.savePreshow(settings, next)
        saved = viewer.preshow()
    }
    SettingsSection(stringResource(R.string.preshow_title), stringResource(R.string.preshow_local)) {
        ToggleRow(stringResource(R.string.preshow_enable), stringResource(R.string.preshow_detail), settings.enabled) {
            update(settings.copy(enabled = it))
        }
        if (settings.enabled) {
            ToggleRow(stringResource(R.string.preshow_ratings), stringResource(R.string.preshow_ratings_detail), settings.ratings) {
                update(settings.copy(ratings = it))
            }
            ToggleRow(stringResource(R.string.preshow_facts), stringResource(R.string.preshow_facts_detail), settings.facts) {
                update(settings.copy(facts = it))
            }
            ToggleRow(stringResource(R.string.preshow_trailer_option), stringResource(R.string.preshow_trailer_detail), settings.trailer) {
                update(settings.copy(trailer = it))
            }
        }
        if (failed || (settings.enabled && !settings.facts && !settings.ratings && !settings.trailer)) {
            Text(stringResource(if (failed) R.string.preshow_save_error else R.string.preshow_choose),
                Modifier.padding(12.dp).semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.label)
        }
    }
}

/** Mounted above the scrolling actions. Only a manual Watch reaches here, before the resolver starts. */
@Composable
internal fun rememberMovieWatch(
    vm: DetailViewModel, detail: MetaDetail?, route: () -> MetaItem?, viewer: AdvisoryViewer?, room: WatchPartyRoom?,
    player: PlayerEngineRouter.Override, begin: (() -> Unit) -> Unit,
    watch: FocusRequester, tv: Boolean,
): () -> Unit {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val context = LocalContext.current
    val view = LocalView.current
    val configuration = LocalConfiguration.current
    val latestRoute by rememberUpdatedState(route)
    val latestRoom by rememberUpdatedState(room)
    val latestPlayer by rememberUpdatedState(player)
    var active by remember(vm) { mutableStateOf<PreshowVisit?>(null) }
    var restore by remember(vm) { mutableStateOf(false) }
    var generation by remember(vm) { mutableLongStateOf(0L) }
    DisposableEffect(vm, viewer, room, player, lifecycle, configuration, view) {
        fun retire() {
            generation++
            active?.cancel()
            active = null
        }
        val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_PAUSE) retire() }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            retire()
        }
    }
    LaunchedEffect(restore) {
        if (restore) {
            withFrameNanos { }
            if (lifecycle.currentState == Lifecycle.State.RESUMED) watch.requestIfAttached()
            restore = false
        }
    }
    active?.let { visit ->
        PreshowDialog(visit, tv) { choice ->
            if (active !== visit) return@PreshowDialog
            active = null
            if (choice == Choice.CANCEL || choice == Choice.CHANGED || !visit.current()) {
                visit.cancel()
                restore = true
                if (choice != Choice.CANCEL && lifecycle.currentState == Lifecycle.State.RESUMED) {
                    Toast.makeText(context, R.string.preshow_changed, Toast.LENGTH_SHORT).show()
                }
            } else visit.finish()
        }
    }
    return watch@{
        if (active != null || vm.playback.value is Playback.Ready || vm.playback.value is Playback.Resolving ||
            lifecycle.currentState != Lifecycle.State.RESUMED) return@watch
        val movie = route()
        val party = room?.session?.state?.value
        if (detail == null || movie == null || viewer == null || room?.showing == true ||
            party?.phase == Phase.CONNECTING || party?.phase == Phase.CONNECTED ||
            !preshowPlayer(player, MpvEngineFactory.isBundled)) {
            begin { vm.playBest() }
            return@watch
        }
        val settings = viewer.preshow()
        if (settings?.enabled != true) {
            begin { vm.playBest() }
            return@watch
        }
        val subject = AdvisorySubject.title(detail.type.id, detail.id)
        val guide = if (settings.ratings && subject != null && detail.contentAdvisories != null)
            viewer.read(setOf(subject), playing = true) else null
        val plan = settings.plan(movie, detail, guide)
        val target = if (plan == null) null else vm.preshowTarget(detail)
        if (plan == null || target == null) {
            begin { vm.playBest() }
            return@watch
        }
        val stamp = generation
        val credentials = DebridKeys.credentialRevision.value
        val display = view.display?.displayId
        fun admitted() = generation == stamp && viewer.current() && lifecycle.currentState == Lifecycle.State.RESUMED &&
            latestRoute() === movie && latestPlayer == player && latestRoom === room && room?.showing != true &&
            room?.session?.state?.value === party && DebridKeys.credentialRevision.value == credentials &&
            view.isAttachedToWindow && view.display?.displayId == display
        fun current() = admitted() && viewer.preshowCurrent(settings, guide) && vm.acceptsPreshow(detail, target)
        begin {
            if (current()) active = PreshowVisit(plan, ::current,
                play = { vm.playAfterPreshow(detail, target, ::admitted) },
                preview = { vm.preshowTrailer(detail, target) })
            else if (admitted()) Toast.makeText(context, R.string.preshow_changed, Toast.LENGTH_SHORT).show()
        }
    }
}

private enum class Choice { WATCH, CANCEL, CHANGED }

private fun FocusRequester.requestIfAttached() {
    try { requestFocus() } catch (_: IllegalStateException) { /* The route has already left. */ }
}

@Composable
private fun PreshowDialog(visit: PreshowVisit, tv: Boolean, finish: (Choice) -> Unit) {
    Dialog(onDismissRequest = { finish(Choice.CANCEL) }, properties = DialogProperties(
        dismissOnClickOutside = false, usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        val window = LocalWindowInfo.current
        val skip = remember(visit) { FocusRequester() }
        val input = LocalInputModeManager.current
        val accessibility = LocalAccessibilityManager.current
        val timer = remember(visit) { PreshowTimer(visit.plan, accessibility?.calculateRecommendedTimeoutMillis(
            PreshowTimer.CARD_MS, containsText = true, containsControls = true,
        )) }
        var preview by remember(visit) { mutableStateOf(false) }
        var elapsed by remember(visit, preview) { mutableLongStateOf(0L) }
        val previewTimer = preview
        val duration = if (previewTimer) PreshowVisit.PREVIEW_MS else timer.durationMs
        val end by rememberUpdatedState(finish)
        LaunchedEffect(visit, preview) {
            if (withTimeoutOrNull(1_500L) { snapshotFlow { window.isWindowFocused }.first { it } } != true) {
                end(Choice.CANCEL)
                return@LaunchedEffect
            }
            launch {
                snapshotFlow { window.isWindowFocused }.first { !it }
                end(Choice.CANCEL)
            }
            launch {
                snapshotFlow { input.inputMode == InputMode.Keyboard }.first { it }
                skip.requestIfAttached()
            }
            val started = SystemClock.elapsedRealtime()
            while (elapsed < duration) {
                if (!visit.current()) {
                    end(Choice.CHANGED)
                    return@LaunchedEffect
                }
                delay(minOf(duration - elapsed, 1_000L))
                elapsed = SystemClock.elapsedRealtime() - started
            }
            // Ignore a card timer that raced the explicit trailer press in this frame.
            if (visit.previewing == previewTimer)
                end(if (window.isWindowFocused) Choice.WATCH else Choice.CANCEL)
        }
        val colors = VortXTheme.colors
        val title = stringResource(R.string.preshow_title)
        val starts = stringResource(R.string.preshow_starts)
        val left = if (preview) (duration - elapsed).coerceAtLeast(0L) else timer.remaining(elapsed)
        Box(Modifier.fillMaxSize().background(colors.canvas)
            .background(Brush.radialGradient(listOf(colors.accent.copy(alpha = .10f), colors.canvas)))
            .semantics { paneTitle = "$title. $starts" }
            .onPreviewKeyEvent {
                if (it.key != Key.Escape) false else {
                    if (it.type == KeyEventType.KeyUp) finish(Choice.CANCEL)
                    true
                }
            }, contentAlignment = Alignment.Center) {
            if (preview) PreshowTrailer(visit) {
                end(if (window.isWindowFocused) Choice.WATCH else Choice.CANCEL)
            }
            val panel = if (preview) Modifier.align(Alignment.BottomCenter).background(colors.canvas.copy(alpha = .92f))
                else Modifier
            Column(panel.widthIn(max = 720.dp).fillMaxWidth().verticalScroll(rememberScrollState()).padding(20.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(if (preview) 8.dp else 18.dp)) {
                if (preview) {
                    Text(stringResource(R.string.preshow_preview), Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        style = VortXTheme.type.label)
                } else {
                    Text(title.uppercase(), style = VortXTheme.type.eyebrow, color = colors.textSecondary)
                    CardContent(timer.card(elapsed))
                }
                Text(stringResource(R.string.preshow_countdown, (left + 999) / 1000),
                    Modifier.clearAndSetSemantics { }, style = VortXTheme.type.label)
                FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterHorizontally),
                    verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    val label = stringResource(R.string.preshow_skip)
                    val play = { if (window.isWindowFocused) finish(Choice.WATCH) }
                    if (tv) TvPlayButton(label, true, play, focusRequester = skip)
                    else PrimaryButton(label, play, Modifier.focusRequester(skip).focusRing())
                    if (!preview && visit.plan.trailer) Option(tv, stringResource(R.string.preshow_trailer)) {
                        if (window.isWindowFocused && visit.startPreview()) preview = true
                    }
                    Option(tv, stringResource(R.string.preshow_cancel)) { finish(Choice.CANCEL) }
                }
            }
        }
    }
}

@Composable
private fun CardContent(card: PreshowCard) {
    val labels = when (card) {
        is PreshowCard.Ratings -> listOfNotNull(
            card.certificate?.let { stringResource(R.string.preshow_certificate, it) },
            card.score?.let { stringResource(R.string.preshow_imdb, RatingsFormat.imdb(it)) },
        ) + card.warnings.map { (category, severity) ->
            stringResource(R.string.advisory_pair, stringResource(category.word), stringResource(severity.word))
        }
        is PreshowCard.Facts -> listOfNotNull(
            card.year?.let { stringResource(R.string.preshow_release, it.toString()) },
            card.minutes?.let { stringResource(R.string.preshow_runtime, it) },
        )
        PreshowCard.Trailer -> listOf(stringResource(R.string.preshow_available))
    }
    Column(Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(labels.first(), Modifier.semantics { heading() }, style = VortXTheme.type.hero, textAlign = TextAlign.Center)
        labels.drop(1).forEach { Text(it, style = VortXTheme.type.sectionTitle, textAlign = TextAlign.Center) }
    }
}

@Composable
private fun Modifier.focusRing(): Modifier {
    var focused by remember { mutableStateOf(false) }
    val ring = if (focused) Modifier.border(2.dp, VortXTheme.colors.textPrimary, VortXShapes.control) else Modifier
    return onFocusChanged { focused = it.hasFocus }.then(ring)
}

@Composable
private fun Option(tv: Boolean, label: String, onClick: () -> Unit) {
    if (tv) TvFilterChip(label, selected = false, onClick = onClick, dialog = true)
    else Chip(label, selected = false, onClick = onClick, modifier = Modifier.heightIn(min = 48.dp).focusRing(), dialog = true)
}
