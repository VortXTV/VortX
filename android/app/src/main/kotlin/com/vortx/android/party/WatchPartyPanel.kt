package com.vortx.android.party

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.zxing.BarcodeFormat
import com.google.zxing.MultiFormatWriter
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** Shared touch/D-pad surface. No saved state, network request, or implicit join from opening a link. */
@Composable
internal fun WatchPartyButton(session: WatchPartyClientSession?, modifier: Modifier = Modifier, open: () -> Unit) {
    TextButton(onClick = open, enabled = session != null, modifier = modifier) { Text("Watch party") }
}

@Composable
internal fun WatchPartyPanel(session: WatchPartyClientSession, localVideo: String, onDismiss: () -> Unit) {
    val state by session.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val busy = state.phase == WatchPartyClientSession.UiState.Phase.CONNECTING
    val connected = state.phase == WatchPartyClientSession.UiState.Phase.CONNECTED
    val draft = remember(session, state.phase, localVideo) {
        if (busy || connected) null else session.InviteDraft()
    }
    var rawInvite by remember(draft) { mutableStateOf("") }
    var invalidInvite by remember(draft) { mutableStateOf(false) }
    var review by remember(draft) { mutableStateOf<WatchPartyClientSession.InviteReview?>(null) }
    var unavailable by remember(draft) { mutableStateOf(false) }
    var sharedLink by remember(session) { mutableStateOf<String?>(null) }
    DisposableEffect(draft) { onDispose { draft?.close() } }
    LaunchedEffect(draft) {
        if (draft == null) return@LaunchedEffect
        while (draft.current()) delay(250)
        rawInvite = ""
        review = null
        unavailable = true
    }
    LaunchedEffect(state.phase, state.canShare) {
        if (!state.canShare || state.phase != WatchPartyClientSession.UiState.Phase.CONNECTED) sharedLink = null
    }
    fun close() {
        draft?.close()
        review = null
        sharedLink = null
        rawInvite = ""
        onDismiss()
    }
    val ticket = review
    if (draft != null && ticket != null) {
        val cancelFocus = remember(ticket) { FocusRequester() }
        AlertDialog(
            onDismissRequest = ::close,
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
            title = { Text("Review invitation") },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("Playing on this device")
                    Text(localVideo)
                    Text("Confirm the title, episode and edition with your host. The link can’t verify the host, their video or whether the room is open.")
                    Text("VortX uses your account and invite code to join. Others see the member count. The host can sync play, pause and position for the same video using encrypted controls. Your source stays private.")
                    Text("Leaving ends the party for everyone.")
                }
            },
            dismissButton = {
                TextButton(onClick = ::close, modifier = Modifier.focusRequester(cancelFocus)) { Text("Cancel") }
                LaunchedEffect(ticket) { cancelFocus.requestFocus() }
            },
            confirmButton = {
                Button(onClick = {
                    if (review === ticket) {
                        review = null
                        if (!draft.confirm(ticket)) unavailable = true
                    }
                }) { Text("Join party") }
            },
        )
        return
    }
    AlertDialog(
        onDismissRequest = ::close,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
        title = { Text("Watch together") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(when (state.phase) {
                    WatchPartyClientSession.UiState.Phase.IDLE -> "Choose the same title at 1× speed on each device. Everyone uses their own sources and account."
                    WatchPartyClientSession.UiState.Phase.CONNECTING -> "Connecting…"
                    WatchPartyClientSession.UiState.Phase.CONNECTED -> "${state.members} connected · ${if (state.leader) "You control playback" else "Following the host"}"
                    WatchPartyClientSession.UiState.Phase.CLOSED -> "Party ended. You can start or join another."
                    WatchPartyClientSession.UiState.Phase.FAILED -> "The party could not connect or its permission expired. Check your connection and join again."
                })
                if (connected) PartyChatPanel(session)
                Text("Invites include a private room key. Share them only with people you want to watch with. Leaving closes this party for everyone. Rooms last up to 20 minutes. Invite links expire within two minutes.")
                if (unavailable) {
                    Text("Reopen Watch party while signed in and playing a video at 1×. Ask for a fresh invite if needed.")
                } else if (draft != null) {
                    Button(onClick = {
                        if (review == null && draft.current()) {
                            invalidInvite = false
                            rawInvite = ""
                            draft.close()
                            session.create()
                        } else unavailable = true
                    }) { Text("Start a party") }
                    OutlinedTextField(
                        value = rawInvite,
                        onValueChange = { text ->
                            if (review == null) {
                                invalidInvite = text.length > 1024 || text.toByteArray(Charsets.UTF_8).size > 1024
                                rawInvite = if (invalidInvite) "" else text
                            }
                        },
                        label = { Text("Paste an invite link") },
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                        singleLine = true,
                        isError = invalidInvite,
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Button(onClick = {
                        if (review == null) {
                            review = draft.preview(rawInvite)
                            rawInvite = ""
                            unavailable = !draft.current()
                            invalidInvite = review == null && !unavailable
                        }
                    }, enabled = rawInvite.isNotEmpty()) { Text("Review invite") }
                    if (invalidInvite) Text("Paste the complete VortX invitation link. You can ask the host to share it again.")
                }
                if (state.leader && connected && !state.canShare) Text("The invite window has closed. Restart the party to invite someone else.")
                if (state.canShare && connected) {
                    Button(onClick = { sharedLink = session.shareLink() }) { Text("Show invite QR") }
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        TextButton(onClick = {
                            session.shareLink()?.let { link ->
                                val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                                clipboard?.setPrimaryClip(ClipData.newPlainText("Watch party invite", link))
                            }
                        }) { Text("Copy invite") }
                        TextButton(onClick = {
                            session.shareLink()?.let { link ->
                                val intent = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, link)
                                context.startActivity(Intent.createChooser(intent, "Share watch party"))
                            }
                        }) { Text("Share") }
                    }
                    sharedLink?.let { link ->
                        Text("Copy the complete invite from your message or QR scanner and paste it into Watch party in VortX. Automatic app links are not enabled.")
                        PartyQr(link)
                    }
                }
                if (connected || busy) TextButton(onClick = { sharedLink = null; rawInvite = ""; session.leave() }) { Text("Leave party") }
            }
        },
        confirmButton = { TextButton(onClick = ::close) { Text("Done") } },
    )
}

@Composable
private fun PartyChatPanel(session: WatchPartyClientSession) {
    // Keep observing the erase on pause. Neither lines nor keyboard input belong in saved state.
    val offered by session.chat.collectAsState()
    val view = offered?.takeIf(session::chatVisible) ?: return
    val phone = view.device == WatchPartyChat.Device.PHONE
    when (view.mode) {
        WatchPartyChat.Mode.OFF -> {
            Text("Optional encrypted chat. Only people in this party who turn it on can see messages. " +
                "Each device keeps up to eight messages for one minute.")
            Button(onClick = { session.setChat(view.ticket, true) }) { Text("Turn on party chat") }
        }
        WatchPartyChat.Mode.ENABLING ->
            TextButton(onClick = { session.setChat(view.ticket, false) }) { Text("Cancel chat request") }
        WatchPartyChat.Mode.MUTING -> Text("Turning off chat…")
        WatchPartyChat.Mode.ON -> {
            TextButton(onClick = { session.setChat(view.ticket, false) }) { Text("Mute and clear chat") }
            if (phone) {
                CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
                    var draft by remember(view.ticket) { mutableStateOf("") }
                    var rejected by remember(view.ticket) { mutableStateOf(false) }
                    OutlinedTextField(
                        value = draft,
                        onValueChange = { text ->
                            rejected = text.length > 240 || text.toByteArray().size > 240
                            draft = if (rejected) "" else text
                        },
                        label = { Text("Short message") },
                        singleLine = true,
                        isError = rejected,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Button(onClick = {
                        rejected = !session.sendChat(view.ticket, draft)
                        if (!rejected) draft = ""
                    }, enabled = draft.isNotBlank()) { Text("Send message") }
                    if (rejected) Text("Use up to 240 bytes of plain text. Leave out links, invites and account details. Wait two seconds between messages.")
                }
            } else {
                Text("Join this party on your phone to send messages.")
            }
            if (view.lines.isEmpty()) Text("New messages will appear here.")
            for (line in view.lines.asReversed()) {
                Text(if (line.mine) "You · ${line.text}" else "Member · ${line.text}")
            }
        }
    }
}

@Composable
private fun PartyQr(link: String) {
    val bitmap by produceState<Bitmap?>(null, link) {
        value = withContext(Dispatchers.Default) {
            runCatching {
                val matrix = MultiFormatWriter().encode(link, BarcodeFormat.QR_CODE, 256, 256,
                    mapOf(EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M, EncodeHintType.MARGIN to 2))
                val pixels = IntArray(256 * 256) { offset -> if (matrix[offset % 256, offset / 256]) 0xff000000.toInt() else 0xffffffff.toInt() }
                Bitmap.createBitmap(pixels, 256, 256, Bitmap.Config.ARGB_8888)
            }.getOrNull()
        }
    }
    bitmap?.let { Image(it.asImageBitmap(), contentDescription = "Private watch party invite QR code", modifier = Modifier.size(256.dp)) }
}
