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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.vortx.android.R
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.integrations.TrackerActions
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

/** A manual check-in can become a watched entry when the title ends on Trakt. */
@Composable
internal fun TraktManualCheckInAction(
    detail: MetaDetail,
    primaryEpisode: Episode?,
    resolving: Boolean,
    tv: Boolean,
    routeCurrent: () -> Boolean,
    modifier: Modifier = Modifier,
) {
    val scope = rememberCoroutineScope()
    val context = LocalContext.current
    remember(context) { ScrobbleService.init(context.applicationContext); Unit }
    val settings by ScrobbleService.toggleChanges.collectAsStateWithLifecycle()
    val permission = remember(settings) { ScrobbleService.manualCheckInPermission() } ?: return
    if (detail.liveEvidence || detail.hasEpisodeChoices || !routeCurrent()) return
    val viewer = personalViewer(ratings = false, tracking = true) ?: return
    val profile by ProfileStore.shared.activeProfile.collectAsStateWithLifecycle()
    val profileId = profile?.id?.takeIf { it == viewer.profileId } ?: return
    val target = TraktManualCheckInPolicy.target(detail, primaryEpisode) ?: return
    val owner = TraktManualCheckInPolicy.Owner(viewer.epoch, profileId, detail.id, target)
    var lifetime by remember { mutableStateOf(Any()) }
    val gate = remember(viewer, owner, permission, resolving, lifetime) {
        TraktPersonal.Gate { !resolving && permission() && viewer.current() && routeCurrent() }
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
        TraktManualCheckInPolicy.RequestState.SUCCESS -> stringResource(R.string.tracker_check_in_success)
        TraktManualCheckInPolicy.RequestState.CONFLICT -> stringResource(R.string.tracker_check_in_conflict)
        TraktManualCheckInPolicy.RequestState.FAILURE -> stringResource(R.string.tracker_check_in_failed)
        else -> when (target) {
            is TraktManualCheckInPolicy.Target.EpisodeTarget ->
                stringResource(R.string.tracker_check_in_episode, target.season, target.episode)
            else -> stringResource(R.string.tracker_check_in)
        }
    }
    val submit: (TraktCheckIn.Conflict?) -> Unit = { replacement ->
        if (gate.current() && viewer.resumeAdmitted() && (replacement == null ||
                (replacement === conflict && state == TraktManualCheckInPolicy.RequestState.CONFLICT))) {
            val next = TraktManualCheckInPolicy.begin(state, owner)
            if (next != null) {
                state = next
                conflict = null
                message = null
                scope.launch(start = CoroutineStart.UNDISPATCHED) {
                    var received: TraktCheckIn.Conflict? = null
                    val reply = try {
                        TrackerActions.checkIn(viewer.ledger, owner.target, gate::current) { receipt ->
                            val post = TraktAuth.playbackPost(viewer.account, checkInEpoch = owner.accountEpoch,
                                checkInReceipt = receipt) { received = it } ?: return@checkIn TraktCheckIn.Result(null)
                            TraktCheckIn.submit(TrackerRoute(gate::current, post), payload(owner.target), replacement)
                        }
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
                            else -> "The check-in could not be confirmed. Check your activity on Trakt."
                        }
                    }
                }
            }
        }
    }
    var confirming by remember(gate) { mutableStateOf(false) }
    val action: () -> Unit = { if (gate.current() && viewer.admitted()) confirming = true }
    if (confirming) AlertDialog(
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        onDismissRequest = { confirming = false },
        title = { Text(label) },
        text = { Text(stringResource(R.string.tracker_check_in_consent, detail.name)) },
        confirmButton = {
            TextButton(onClick = {
                if (confirming) {
                    confirming = false
                    submit(null)
                }
            }) { Text(stringResource(R.string.tracker_check_in)) }
        },
        dismissButton = { TextButton(onClick = { confirming = false }) { Text(stringResource(R.string.tracker_cancel)) } },
    )
    val enabled = !pending && state != TraktManualCheckInPolicy.RequestState.SUCCESS &&
        state != TraktManualCheckInPolicy.RequestState.FAILURE
    if (tv) {
        TvFilterChip(label = if (pending) stringResource(R.string.tracker_check_in_pending) else label, selected = state == TraktManualCheckInPolicy.RequestState.SUCCESS,
            onClick = action, modifier = modifier, enabled = enabled,
            stateDescription = "$label · ${detail.name}")
    } else {
        Chip(label = if (pending) stringResource(R.string.tracker_check_in_pending) else label,
            selected = state == TraktManualCheckInPolicy.RequestState.SUCCESS,
            enabled = enabled,
            leadingIcon = null,
            onClick = action,
            modifier = modifier,
            stateDescription = "$label · ${detail.name}")
    }
    message?.let { text ->
        val shown = conflict
        val dismiss: () -> Unit = { if (shown === conflict) { message = null; conflict = null } }
        AlertDialog(
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
            onDismissRequest = dismiss,
            title = { Text(when (state) {
                TraktManualCheckInPolicy.RequestState.CONFLICT -> "Already watching something"
                TraktManualCheckInPolicy.RequestState.FAILURE -> "Could not check in"
                else -> "Trakt check-in"
            }) },
            text = { Text(if (shown == null) text else text + " " + stringResource(R.string.tracker_replace)) },
            confirmButton = {
                if (shown != null) {
                    TextButton(onClick = { submit(shown) }) { Text(stringResource(R.string.tracker_replace_confirm)) }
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
