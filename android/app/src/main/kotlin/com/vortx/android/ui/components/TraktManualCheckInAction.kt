package com.vortx.android.ui.components

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.integrations.TrackerRoute
import com.vortx.android.integrations.TraktAuth
import com.vortx.android.integrations.TraktCheckIn
import com.vortx.android.integrations.TraktPersonal
import com.vortx.android.integrations.TraktManualCheckInPolicy
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import org.json.JSONObject

/** Optional manual check-in for watching somewhere VortX cannot observe. This never writes watch history. */
@Composable
internal fun TraktManualCheckInAction(
    detail: MetaDetail,
    primaryEpisode: Episode?,
    resolving: Boolean,
    tv: Boolean,
    modifier: Modifier = Modifier,
) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    remember(context) { ScrobbleService.init(context.applicationContext); Unit }
    val settings by ScrobbleService.toggleChanges.collectAsStateWithLifecycle()
    val permission = remember(settings) { ScrobbleService.manualCheckInPermission() } ?: return
    val viewer = personalViewer(ratings = false) ?: return
    val profile by ProfileStore.shared.activeProfile.collectAsStateWithLifecycle()
    val profileId = profile?.id ?: return
    val target = TraktManualCheckInPolicy.target(detail, primaryEpisode) ?: return
    val owner = TraktManualCheckInPolicy.Owner(viewer.epoch, profileId, detail.id, target)
    var lifetime by remember { mutableStateOf(Any()) }
    val gate = remember(viewer, owner, permission, resolving, lifetime) {
        TraktPersonal.Gate { !resolving && permission() && viewer.current() }
    }
    DisposableEffect(gate) { onDispose { gate.retire() } }
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) {
        gate.retire()
        lifetime = Any()
    }
    var conflict by remember(gate) { mutableStateOf<TraktCheckIn.Conflict?>(null) }
    var state by remember(gate) { mutableStateOf(TraktManualCheckInPolicy.RequestState.IDLE) }
    var message by remember(gate) { mutableStateOf<String?>(null) }
    val pending = state == TraktManualCheckInPolicy.RequestState.IN_FLIGHT || resolving
    val label = when (state) {
        TraktManualCheckInPolicy.RequestState.SUCCESS -> "Checked in"
        TraktManualCheckInPolicy.RequestState.CONFLICT -> "Check-in conflict"
        TraktManualCheckInPolicy.RequestState.FAILURE -> "Check-in failed"
        else -> "I'm watching this"
    }
    val submit: (TraktCheckIn.Conflict?) -> Unit = { replacement ->
        if (gate.current() && (replacement == null ||
                (replacement === conflict && state == TraktManualCheckInPolicy.RequestState.CONFLICT))) {
            val next = TraktManualCheckInPolicy.begin(state, owner)
            if (next != null) {
                state = next
                conflict = null
                message = null
                scope.launch(start = CoroutineStart.UNDISPATCHED) {
                    var received: TraktCheckIn.Conflict? = null
                    val reply = try {
                        val post = TraktAuth.playbackPost(viewer.account, checkInEpoch = owner.accountEpoch) { received = it }
                        if (post == null) null else TraktCheckIn.submit(
                            TrackerRoute(gate::current, post), payload(owner.target), replacement,
                        )
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        null
                    } finally {
                        TraktManualCheckInPolicy.finish(owner)
                    }
                    val response = reply?.status
                    val result = when {
                        !gate.current() || !viewer.admitted() -> null
                        response == null -> TraktManualCheckInPolicy.RequestState.FAILURE
                        response in 200..299 -> TraktManualCheckInPolicy.RequestState.SUCCESS
                        response == 409 && received != null -> TraktManualCheckInPolicy.RequestState.CONFLICT
                        else -> TraktManualCheckInPolicy.RequestState.FAILURE
                    }
                    if (result != null && gate.current()) {
                        state = result
                        conflict = received.takeIf { result == TraktManualCheckInPolicy.RequestState.CONFLICT }
                        message = when {
                            result == TraktManualCheckInPolicy.RequestState.SUCCESS -> "Trakt accepted the check-in."
                            conflict != null && reply?.previousRemoved == true ->
                                "Trakt ended the previous check-in. Another check-in is now active."
                            conflict != null -> "Trakt already has another active check-in."
                            reply?.previousRemoved == true ->
                                "Trakt ended the previous check-in but did not confirm the new one."
                            response != null -> "Trakt could not check in (HTTP $response)."
                            else -> "The check-in could not be confirmed. Please try again."
                        }
                    }
                }
            }
        }
    }
    val action: () -> Unit = { submit(null) }
    if (tv) {
        TvFilterChip(label = if (pending) "Checking in…" else label, selected = state == TraktManualCheckInPolicy.RequestState.SUCCESS,
            onClick = action, modifier = modifier, enabled = !pending,
            stateDescription = "Check in to Trakt for ${detail.name}")
    } else {
        Chip(label = if (pending) "Checking in…" else label,
            selected = state == TraktManualCheckInPolicy.RequestState.SUCCESS,
            enabled = !pending,
            leadingIcon = null,
            onClick = action,
            modifier = modifier,
            stateDescription = "Check in to Trakt for ${detail.name}")
    }
    message?.let { text ->
        val shown = conflict
        val dismiss: () -> Unit = { if (shown === conflict) { message = null; conflict = null } }
        AlertDialog(
            onDismissRequest = dismiss,
            title = { Text(when (state) {
                TraktManualCheckInPolicy.RequestState.CONFLICT -> "Already watching something"
                TraktManualCheckInPolicy.RequestState.FAILURE -> "Could not check in"
                else -> "Trakt check-in"
            }) },
            text = { Text(text) },
            confirmButton = {
                if (shown != null) {
                    TextButton(onClick = { submit(shown) }) { Text("Check in here") }
                } else {
                    TextButton(onClick = { message = null }) { Text("OK") }
                }
            },
            dismissButton = if (shown != null) {
                { TextButton(onClick = dismiss) { Text("Keep it") } }
            } else null,
        )
    }
}

private fun payload(target: TraktManualCheckInPolicy.Target): String = when (target) {
    is TraktManualCheckInPolicy.Target.Movie -> JSONObject().put(
        "movie", JSONObject().put("ids", ids(target.id)),
    ).toString()
    is TraktManualCheckInPolicy.Target.EpisodeTarget -> JSONObject()
        .put("show", JSONObject().put("ids", ids(target.id)))
        .put("episode", JSONObject().put("season", target.season).put("number", target.episode))
        .toString()
}

private fun ids(id: String): JSONObject = JSONObject().apply {
    if (id.startsWith("tt")) put("imdb", id) else put("tmdb", id.removePrefix("tmdb:").toLong())
}
