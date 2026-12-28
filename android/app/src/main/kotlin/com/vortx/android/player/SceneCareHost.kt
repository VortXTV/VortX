package com.vortx.android.player

import android.hardware.display.DisplayManager
import android.view.Display
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.model.Playable
import com.vortx.android.profile.ProfileStore
import com.vortx.android.skip.MountedSkipIdentity
import com.vortx.android.sources.TrackViewer
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal class SceneMenu(
    val owner: Any, val plan: ScenePlan, val duration: Long, val media3: Boolean,
    val position: () -> Long?, val save: (ScenePlan) -> Boolean,
)

internal class SceneCare(
    val menu: SceneMenu? = null,
    val notice: SceneNotice? = null,
    val masking: Boolean = false,
    // Null means this visit has not established which scene boundaries apply.
    val previewRanges: List<SceneRange>? = null,
)

/** Do not display a personal editor or drive another screen during a presentation or mirror. */
@Composable
private fun singleSceneDisplay(): () -> Boolean {
    val view = LocalView.current
    val manager = LocalContext.current.getSystemService(DisplayManager::class.java) ?: return { false }
    val check = remember(manager, view) {
        {
            runCatching {
                val current = view.display
                current != null && current.isValid && current.displayId == Display.DEFAULT_DISPLAY &&
                    current.state == Display.STATE_ON && (current.flags and Display.FLAG_PRESENTATION) == 0 &&
                    manager.displays.singleOrNull()?.displayId == current.displayId
            }.getOrDefault(false)
        }
    }
    var allowed by remember(check) { mutableStateOf(check()) }
    DisposableEffect(check) {
        val listener = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(displayId: Int) { allowed = check() }
            override fun onDisplayRemoved(displayId: Int) { allowed = check() }
            override fun onDisplayChanged(displayId: Int) { allowed = check() }
        }
        val registered = runCatching { manager.registerDisplayListener(listener, null) }.isSuccess
        allowed = registered && check()
        onDispose { if (registered) manager.unregisterDisplayListener(listener) }
    }
    return if (allowed) check else { { false } }
}

internal class PlayerAuthority(val account: String, val generation: Long, proof: RecommendationOwner) {
    val slot = proof.slot + "." + proof.binding
    val current = proof.current
}

/** Reuse the verified adult account binding, including the parent link of a shared profile.
 * Only the opaque proof leaves the worker. No library or recommendation list is requested. */
@Composable
internal fun rememberPlayerAuthority(app: VortXApplication, viewer: TrackViewer): PlayerAuthority? {
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val manager = app.syncManager ?: return null
    val roster = profiles.pickerRoster.collectAsState().value ?: return null
    val access by profiles.preparedPlaybackChanges.collectAsState()
    val session = roster.mount as? VortxNativeSession ?: return null
    // Bootstrap can install the roster before its picker mount is published.
    app.nativeStreamingAccounts().changes.collectAsState().value
    manager.pickerAccountRevision.collectAsState().value
    val originalVisit = remember(viewer) { session.addonViewer.value }
    val visit by session.addonViewer.collectAsState()
    val update by session.updates.collectAsState()
    val recovery by manager.pickerFileRecoveryPaused.collectAsState()
    fun admitted() = viewer.retainedBy(TrackViewer.current(app)) && !manager.pickerFileRecoveryPaused.value &&
        profiles.preparedPlaybackAccess === viewer.access && session.addonViewer.value === originalVisit &&
        profiles.isUnrestrictedAdult(roster)
    if (access !== viewer.access || visit !== originalVisit || recovery || !admitted() ||
        !app.isPickerRosterCurrent(manager, roster)) return null
    var proof by remember(viewer, roster) { mutableStateOf<PlayerAuthority?>(null) }
    LaunchedEffect(viewer, roster, update) {
        if (proof?.current?.invoke() == true) return@LaunchedEffect
        proof = try {
            withContext(Dispatchers.IO) {
                session.withCurrentRead { read ->
                    val original = read.owner
                    val native = ContinueWatchingOwner(original.profileID, original.scope.digest,
                        original.scope.accountID, usesEngineHistory = true, revision = original.revision)
                    RecommendationOwner.capture(roster.account.id, roster.account.generation, viewer.profileId,
                        native, read.state) { session.sourceGenerationMatches(original) && admitted() }
                        ?.let { PlayerAuthority(roster.account.id, roster.account.generation, it) }
                }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
    }
    return proof?.takeIf { it.current() }
}

@Composable
internal fun rememberSceneCare(
    guard: SceneGuard, engine: PlayerEngine, state: PlayerState, playable: Playable,
    title: MountedSkipIdentity?, viewer: TrackViewer?, sheet: MutableState<ControlSheet>, authority: PlayerAuthority?,
    eligible: Boolean, transport: Boolean, audible: Boolean, canIssue: () -> Boolean,
    admitState: (() -> Boolean) -> Boolean, maySkip: (SceneRange) -> Boolean, seek: (Long) -> Unit,
): SceneCare {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsState()
    val context = LocalContext.current.applicationContext as? VortXApplication ?: return SceneCare()
    val output = engine as? SceneOutput ?: return SceneCare()
    val load = state.seekLoad
    val duration = state.durationMs
    // A title without a stable identity cannot have a saved scene plan.
    if (title == null) return SceneCare(previewRanges = emptyList())
    if (playable.privateSession != null || viewer == null ||
        playable.playbackContext?.owner?.profileId?.let { it != viewer.profileId } == true ||
        !state.startupEvidence.canPrepareQualityMenu || state.startupEvidence == PlaybackStartupEvidence.AUDIO_ONLY ||
        duration <= 0 || !eligible || !phase.isAtLeast(Lifecycle.State.RESUMED)) return SceneCare()

    val profiles = ProfileStore.sharedOrNull() ?: return SceneCare()
    val roster = profiles.pickerRoster.collectAsState().value ?: return SceneCare()
    if (!profiles.isUnrestrictedAdult(roster) || !viewer.retainedBy(TrackViewer.current(context))) return SceneCare()
    val owner = authority?.takeIf { it.current() } ?: return SceneCare()
    val account = roster.account.id
    val local = remember(context) { captionFile(context) }
    val opening = sheet.value == ControlSheet.MORE || sheet.value == ControlSheet.SCENE_CARE
    var used by remember(guard, account) { mutableStateOf(hasScenePlans(local, account, viewer.profileId)) }
    if (!used && !opening) return SceneCare(previewRanges = emptyList())
    val slot = owner.slot
    val file = remember(guard, title, duration, owner) {
        val key = sceneKey(account, viewer.profileId, slot, title, duration)
        key?.let { SceneFile(local, it, duration, owner.current) }
    } ?: return SceneCare()
    var saved by remember(file) { mutableStateOf(file.read()) }
    LaunchedEffect(file) {
        if (!used) return@LaunchedEffect
        val admitted = admitState {
            if (!owner.current()) false else {
                retainSceneBinding(local, account, viewer.profileId, slot)
                true
            }
        }
        if (!admitted) saved = null
    }
    val plan = saved ?: return SceneCare()
    if (!opening && !plan.enabled && plan.mask.isEmpty()) return SceneCare(previewRanges = emptyList())

    val display = singleSceneDisplay()
    val currentIssue by rememberUpdatedState(canIssue)
    val currentAdmission by rememberUpdatedState(admitState)
    val currentTransport by rememberUpdatedState(transport)
    val currentSkip by rememberUpdatedState(maySkip)
    val currentSeek by rememberUpdatedState(seek)
    val liveFile by rememberUpdatedState(file)
    fun current() = liveFile === file && owner.current() && context.isPickerRosterCurrent(context.syncManager, roster) &&
        lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && display() && currentIssue() &&
        engine.state.value.let { it.seekLoad == load && it.durationMs == duration } && engine.canReplay(load)

    if (!current()) return SceneCare()
    val mounted = remember(file) { mutableStateOf(true) }
    DisposableEffect(file) {
        onDispose {
            mounted.value = false
            guard.suspendActions()
        }
    }
    var pauseRevision by remember(file) { mutableStateOf(0L) }
    DisposableEffect(file, plan.mask, lifecycle, pauseRevision) {
        val remove = if (plan.mask.isNotEmpty() && current()) output.sceneWords(load, plan.mask) else null
        // Background audio can continue when composition is suspended. Release synchronously.
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) {
                guard.suspendActions()
                remove?.invoke()
                pauseRevision++
            }
        }
        lifecycle.addObserver(observer)
        onDispose {
            lifecycle.removeObserver(observer)
            remove?.invoke()
        }
    }

    var notice by remember(file) { mutableStateOf<SceneNotice?>(null) }
    val menuOpen = sheet.value != ControlSheet.NONE
    LaunchedEffect(file, plan, transport, menuOpen, pauseRevision, state.positionMs, state.seekRevision, state.seekPending, state.isPaused,
        state.isBuffering, audible) {
        val sample = engine.state.value
        fun acting() = mounted.value && current() && currentTransport &&
            engine.state.value.let { it.hasPlaybackReceipt() && !it.isPaused && it.seekRevision == sample.seekRevision }
        notice = guard.advance(plan, sample.positionMs, sample.seekRevision, sample.seekPending,
            transport && acting(), currentSkip,
            mute = { if (audible && acting()) output.sceneMute(load) else null },
            seek = { target ->
                if (sheet.value != ControlSheet.NONE || !acting() || engine.currentPositionMs !in sample.positionMs.coerceAtLeast(0) until target) false
                else {
                    currentSeek(target)
                    engine.state.value.let { it.seekLoad == load && it.seekRevision != sample.seekRevision }
                }
            }, menuOpen = menuOpen)
    }

    fun editing() = mounted.value && sheet.value == ControlSheet.SCENE_CARE && current() &&
        engine.state.value.hasPlaybackReceipt()
    val menu = if (opening) SceneMenu(file, plan, duration, engine is ExoPlayerEngine,
        position = { if (editing()) engine.currentPositionMs.coerceIn(0, duration) else null },
        save = { draft ->
            val next = if (draft.empty) ScenePlan() else draft
            val accepted = editing() && currentAdmission { mounted.value && saved == plan && file.save(plan, next) }
            if (accepted) {
                saved = next
                if (!next.empty) used = true
            }
            accepted
        }) else null
    return SceneCare(menu, notice.takeIf { transport && (it != SceneNotice.MUTED || guard.muting) },
        plan.mask.isNotEmpty(), if (plan.enabled) plan.ranges else emptyList())
}
