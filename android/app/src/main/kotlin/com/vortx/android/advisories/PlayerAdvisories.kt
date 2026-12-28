package com.vortx.android.advisories

import android.content.res.Resources
import android.view.KeyEvent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.player.PlayerState
import kotlinx.coroutines.delay

@Composable
internal fun rememberPlayerAdvisories() = remember { PlayerAdvisories() }

/** This visit outlives individual decoder surfaces. Only the displayed panel can intercept dismissal. */
internal class PlayerAdvisories {
    private val starts = AdvisoryStarts()
    private var dismiss: (() -> Unit)? = null
    private var pressed: Pair<Int, Int>? = null

    fun key(event: KeyEvent): Boolean {
        if (event.keyCode != KeyEvent.KEYCODE_ESCAPE && event.keyCode != KeyEvent.KEYCODE_BUTTON_B) return false
        val stroke = event.deviceId to event.keyCode
        if (event.action == KeyEvent.ACTION_UP) {
            if (pressed != stroke) return false
            pressed = null
            return true
        }
        if (event.action != KeyEvent.ACTION_DOWN || !event.hasNoModifiers()) return false
        if (event.repeatCount > 0) return pressed == stroke
        pressed = null
        val close = dismiss ?: return false
        pressed = stroke
        close()
        return true
    }

    @Composable
    fun Banner(
        video: Playable, state: PlayerState, owner: PlaybackOwnerToken?, allowed: Boolean,
        tv: Boolean, chrome: Boolean, skipOwnsBack: Boolean, cancelShortcuts: () -> Unit, modifier: Modifier,
    ) {
        if (owner == null || !PlaybackOwnerEpoch.isCurrent(owner) || video.isTrailer || video.isLive) return
        val context = video.playbackContext ?: return
        val viewer = rememberAdvisoryViewer() ?: return
        // An opt-out never creates even a visit-local set of media keys.
        if (!remember(viewer) { viewer.read(emptySet(), playing = true) != null }) return
        val target = remember(video, owner, viewer) {
            playbackAdvisorySubject(
                viewer.profile, context.owner.profileId,
                bound = video.downloadedPlaybackAdmission?.let { it.ownerToken === owner && it.target == context }
                    ?: (context.nativeSessionRevision != null),
                privateSession = video.privateSession != null,
                type = context.type, id = context.contentId, video = context.videoId, selected = video.watchPartyVideoId,
                season = context.season.takeIf { context.hasExplicitSeason },
                number = context.episode.takeIf { context.hasExplicitEpisode },
            )
        } ?: return
        val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
        var panel by remember(target, viewer, video) { mutableStateOf<AdvisorySnapshot?>(null) }
        val canShow = allowed && lifecycle == Lifecycle.State.RESUMED && !state.hasError && !state.hasEnded
        val started = !state.isPaused && !state.isBuffering && !state.seekPending
        LaunchedEffect(target, viewer, video, started, state.startupEvidence, canShow) {
            if (!canShow) panel = null
            if (starts.claim(target, state.startupEvidence, started) && canShow && viewer.current() &&
                PlaybackOwnerEpoch.isCurrent(owner)) panel = viewer.read(setOf(target), playing = true)
        }
        val snapshot = panel ?: return
        if (!canShow || !viewer.current()) return
        LaunchedEffect(snapshot, target) {
            delay(snapshot.settings.seconds * 1_000L)
            panel = null
        }
        val dismissNotice = { cancelShortcuts(); panel = null }
        BackHandler(enabled = !skipOwnsBack, onBack = dismissNotice)
        DisposableEffect(snapshot, target, skipOwnsBack, cancelShortcuts) {
            if (!skipOwnsBack) dismiss = dismissNotice
            onDispose { dismiss = null }
        }
        val rows = snapshot.settings.present(video.contentAdvisories?.get(target).orEmpty(), snapshot.guides[target].orEmpty())
        AdvisoryBanner(rows, tv, chrome, skipOwnsBack, modifier, dismissNotice)
    }
}

private fun Resources.summary(rows: List<AdvisoryRow>): String = buildList {
    for (personal in listOf(true, false)) {
        val values = rows.filter { it.personal == personal && it.severity != null }
        if (values.isEmpty()) continue
        val origin = getString(if (personal) R.string.advisory_personal else R.string.advisory_metadata)
        val categories = values.joinToString(", ") {
            getString(R.string.advisory_pair, getString(it.category.word), getString(checkNotNull(it.severity).word))
        }
        add(getString(R.string.advisory_pair, origin, categories))
    }
    if (rows.any { it.hidden }) add(getString(R.string.advisory_spoilers_hidden))
    if (rows.any { !it.hidden && it.severity == null })
        add(getString(if (rows.all { !it.hidden && it.severity == null }) R.string.advisory_unavailable
            else R.string.advisory_partial))
}.joinToString("  •  ")

@Composable
private fun AdvisoryBanner(
    rows: List<AdvisoryRow>, tv: Boolean, chrome: Boolean, skipOwnsBack: Boolean, modifier: Modifier, close: () -> Unit,
) {
    val summary = LocalResources.current.summary(rows)
    val heading = stringResource(R.string.advisory_title)
    val title = if (skipOwnsBack) heading else stringResource(R.string.advisory_pair, heading,
        stringResource(if (tv) R.string.advisory_back else R.string.advisory_touch))
    val action = stringResource(R.string.advisory_dismiss)
    BoxWithConstraints(modifier.padding(start = 20.dp, top = if (chrome) 72.dp else 20.dp, end = 20.dp)) {
        Column(Modifier.widthIn(max = minOf(520.dp, maxWidth * 0.78f))
            .heightIn(max = maxHeight * 0.44f)
            .background(Color.Black.copy(alpha = 0.86f), RoundedCornerShape(12.dp))
            .focusProperties { canFocus = false }
            .clickable(onClickLabel = action, role = Role.Button, onClick = close)
            .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }
            .padding(horizontal = 14.dp, vertical = 10.dp)) {
            Text(title, color = Color.White, fontSize = 14.sp, fontWeight = FontWeight.SemiBold,
                maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(summary, color = Color.White, fontSize = 15.sp, lineHeight = 20.sp,
                maxLines = 5, overflow = TextOverflow.Ellipsis)
        }
    }
}
