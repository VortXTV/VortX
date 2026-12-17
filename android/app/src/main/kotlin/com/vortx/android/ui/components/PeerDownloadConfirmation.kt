package com.vortx.android.ui.components

import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.delay

@Composable
internal fun PeerDownloadConfirmation(viewModel: DetailViewModel) {
    val shown by viewModel.peerDownload.collectAsStateWithLifecycle()
    DisposableEffect(viewModel) {
        onDispose { viewModel.dismissPeerDownload() }
    }
    val prompt = shown ?: return
    val cancel = remember(prompt) { FocusRequester() }
    LaunchedEffect(prompt) {
        while (prompt.current()) delay(500L)
        if (viewModel.peerDownload.value === prompt) viewModel.dismissPeerDownload()
    }
    if (!prompt.current()) return
    AlertDialog(
        onDismissRequest = viewModel::dismissPeerDownload,
        title = { Text("Download using peers?") },
        text = {
            Text("${prompt.row.displayTitle} · Torrent file index ${prompt.offer.index}\n\n" +
                "This device will connect directly to other peers. They can see your IP address. " +
                "The transfer may upload data and use mobile data. Only download content you’re authorised to share.\n\n" +
                stringResource(when {
                    prompt.resumeId != null -> R.string.download_peer_recheck
                    viewModel.choosingDownloadSource -> R.string.download_peer_start_again
                    else -> R.string.download_peer_progress
                }),
                modifier = Modifier.verticalScroll(rememberScrollState()))
        },
        dismissButton = {
            TextButton(onClick = viewModel::dismissPeerDownload, modifier = Modifier.focusRequester(cancel)) {
                Text("Cancel")
            }
            LaunchedEffect(prompt) { cancel.requestFocus() }
        },
        confirmButton = {
            if (viewModel.choosingDownloadSource) {
                TextButton(onClick = { viewModel.confirmPeerDownload(prompt, startOver = true) }) {
                    Text(stringResource(R.string.download_peer_restart))
                }
            }
            if (prompt.resumeId != null || !viewModel.choosingDownloadSource) {
                TextButton(onClick = { viewModel.confirmPeerDownload(prompt) }) {
                    Text(if (prompt.resumeId == null) "Download using peers" else stringResource(R.string.download_peer_resume))
                }
            }
        },
    )
}
