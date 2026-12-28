package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.data.CatalogRepository
import com.vortx.android.downloads.captureDownloadedSelection
import com.vortx.android.downloads.openPrivateDownload
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.party.WatchPartyClientSession
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.player.PrivatePlaybackSession
import com.vortx.android.player.playerSourceChoices
import com.vortx.android.profile.ProfileStore
import com.vortx.android.search.PlayLinkTarget
import com.vortx.android.ui.screens.heroDownload
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch

@Composable
internal fun PrivatePlaybackAction(tv: Boolean, enabled: Boolean, onClick: () -> Unit) {
    if (ProfileStore.sharedOrNull()?.active?.isKids != false) return
    val title = stringResource(R.string.private_play_action)
    if (tv) TvFilterChip(title, selected = false, enabled = enabled, onClick = onClick)
    else Chip(title, selected = false, enabled = enabled, onClick = onClick)
}

private class PrivateChoice(val label: String, val source: StreamSource?, val resolve: suspend () -> Playable?)

@Composable
internal fun rememberPrivateDetailPlayback(
    viewModel: DetailViewModel,
    detail: MetaDetail?,
    target: String?,
    downloads: List<DownloadRecord>,
    room: WatchPartyRoom?,
    begin: () -> Boolean,
    onPlay: (Playable) -> Unit,
): () -> Unit {
    val context = LocalContext.current.applicationContext
    val downloadLabel = stringResource(R.string.private_play_download)
    return key(viewModel, detail, target) {
        rememberPrivatePlayback(room, onPlay) { session ->
            if (detail == null || !viewModel.isRouteAdmissionCurrent() || !begin()) return@rememberPrivatePlayback emptyList()
            val episode = detail.videos.singleOrNull { it.id == target }
                ?: detail.supplementalEpisodes.singleOrNull { it.id == target }
            val file = heroDownload(downloads, detail.type, episode)
            val selection = captureDownloadedSelection(session.owner)
            buildList {
                if (file != null && file.serverOriginal == null && selection != null) {
                    add(PrivateChoice(downloadLabel, null) {
                        if (!viewModel.privateSelectionCurrent(detail, target)) null
                        else openPrivateDownload(context, file, selection)?.takeIf {
                            viewModel.privateSelectionCurrent(detail, target)
                        }
                    })
                }
                playerSourceChoices(viewModel.privatePlaybackSources(), null).forEach { row ->
                    val label = listOf(row.label, row.detail).filter(String::isNotBlank).joinToString("\n")
                    add(PrivateChoice(label, row.source) { viewModel.resolvePrivateSource(row.source, detail, target) })
                }
            }
        }
    }
}

@Composable
internal fun rememberPrivateDownloadPlayback(
    room: WatchPartyRoom?,
    onPlay: (Playable) -> Unit,
    current: () -> Boolean = { true },
    begin: () -> Unit,
): (DownloadRecord) -> Unit {
    val context = LocalContext.current.applicationContext
    val label = stringResource(R.string.private_play_download)
    return rememberPrivatePlayback(room, onPlay) { session, record: DownloadRecord ->
        if (!current() || record.state != DownloadState.COMPLETED || record.serverOriginal != null)
            return@rememberPrivatePlayback emptyList()
        begin()
        val selection = captureDownloadedSelection(session.owner) ?: return@rememberPrivatePlayback emptyList()
        listOf(PrivateChoice(label, null) {
            if (current()) openPrivateDownload(context, record, selection)?.takeIf { current() } else null
        })
    }
}

@Composable
internal fun rememberPrivateLinkPlayback(
    link: PlayLinkTarget.Direct,
    repo: CatalogRepository,
    room: WatchPartyRoom?,
    onPlay: (Playable) -> Unit,
): () -> Unit {
    val label = stringResource(R.string.private_play_direct)
    return key(link.url, repo) {
        rememberPrivatePlayback(room, onPlay) { _ ->
            val source = StreamSource(link.url, "", link.title, url = link.url)
            listOf(PrivateChoice(label, source) { repo.resolveDirectLink(link.url, link.title).getOrNull() })
        }
    }
}

private fun capturePrivateSession(room: WatchPartyRoom?): PrivatePlaybackSession? {
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val access = profiles.preparedPlaybackAccess ?: return null
    return PrivatePlaybackSession.capture {
        val phase = room?.session?.state?.value?.phase
        ProfileStore.sharedOrNull() === profiles && profiles.preparedPlaybackAccess === access &&
            profiles.active?.isKids == false && !profiles.needsPicker && room?.showing != true &&
            phase != WatchPartyClientSession.UiState.Phase.CONNECTING && phase != WatchPartyClientSession.UiState.Phase.CONNECTED
    }
}

private class PrivatePrompt(val session: PrivatePlaybackSession?, val choices: List<PrivateChoice>) {
    var transferred = false
    fun cancel() { if (!transferred) session?.close() }
}

/** Lives above the scrolling action row so recycling a chip cannot reopen or transfer a pending request. */
@Composable
private fun rememberPrivatePlayback(
    room: WatchPartyRoom?,
    onPlay: (Playable) -> Unit,
    choices: (PrivatePlaybackSession) -> List<PrivateChoice>,
): () -> Unit {
    val open = rememberPrivatePlayback<Unit>(room, onPlay) { session, _ -> choices(session) }
    return { open(Unit) }
}

@Composable
private fun <Target> rememberPrivatePlayback(
    room: WatchPartyRoom?,
    onPlay: (Playable) -> Unit,
    choices: (PrivatePlaybackSession, Target) -> List<PrivateChoice>,
): (Target) -> Unit {
    val viewer = ProfileStore.sharedOrNull()?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    var prompt by remember(room, viewer) { mutableStateOf<PrivatePrompt?>(null) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val openPlayer by rememberUpdatedState(onPlay)
    prompt?.let { request -> key(request) {
        val scope = rememberCoroutineScope()
        val cancel = remember { FocusRequester() }
        var pending by remember { mutableStateOf(false) }
        var failed by remember { mutableStateOf(false) }
        fun dismiss() {
            request.cancel()
            if (prompt === request) prompt = null
        }
        DisposableEffect(lifecycle) {
            val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) dismiss() }
            lifecycle.addObserver(observer)
            onDispose {
                lifecycle.removeObserver(observer)
                request.cancel()
            }
        }
        val session = request.session
        AlertDialog(
            onDismissRequest = ::dismiss,
            title = { Text(stringResource(R.string.private_play_title)) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text(stringResource(R.string.private_play_scope))
                    Text(stringResource(R.string.private_play_limits))
                    val message = when {
                        session == null -> R.string.private_play_denied
                        failed -> R.string.private_play_failed
                        pending -> R.string.private_play_opening
                        request.choices.isEmpty() -> R.string.private_play_unavailable
                        else -> null
                    }
                    if (message != null) Text(stringResource(message), Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                    else if (session != null) request.choices.forEach { choice ->
                        TextButton(
                            modifier = Modifier.fillMaxWidth(),
                            onClick = {
                                if (pending || prompt !== request) return@TextButton
                                pending = true
                                scope.launch {
                                    val video = try {
                                        session.acquire(choice.source, choice.resolve)
                                    } catch (_: Exception) {
                                        currentCoroutineContext().ensureActive()
                                        null
                                    }
                                    if (video == null || prompt !== request || !session.current() ||
                                        !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                                        session.close()
                                        failed = true
                                    } else {
                                        request.transferred = true
                                        prompt = null
                                        openPlayer(video)
                                    }
                                }
                            },
                        ) { Text(choice.label, maxLines = 4) }
                    }
                }
            },
            confirmButton = {
                LaunchedEffect(pending) {
                    androidx.compose.runtime.withFrameNanos { }
                    cancel.requestFocus()
                }
                TextButton(onClick = ::dismiss, modifier = Modifier.focusRequester(cancel)) {
                    Text(stringResource(R.string.private_play_cancel))
                }
            },
        )
    } }
    return { target ->
        if (prompt == null && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
            val session = capturePrivateSession(room)
            prompt = PrivatePrompt(session, session?.let { choices(it, target) }.orEmpty())
        }
    }
}
