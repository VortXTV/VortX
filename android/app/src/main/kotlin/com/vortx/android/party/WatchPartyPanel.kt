package com.vortx.android.party

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.os.PersistableBundle
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.border
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.background
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.ContentScale
import coil3.compose.AsyncImage
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Groups
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material3.IconButton
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.zxing.BarcodeFormat
import com.vortx.android.R
import com.google.zxing.MultiFormatWriter
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import com.vortx.android.party.WatchPartyClientSession.EndNotice
import com.vortx.android.party.WatchPartyClientSession.ResumeNotice
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.LocalVortXColors
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.artworkFill
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.dialogControl
import com.vortx.android.ui.theme.glassButtonColors
import com.vortx.android.ui.theme.rememberGlassOpaque
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private val WatchPartyClientSession.UiState.partyStatus: String
    get() = when (phase) {
        Phase.IDLE -> "Start or join"
        Phase.CONNECTING -> "Connecting"
        Phase.CONNECTED -> if (leader) "Hosting" else "Following the host"
        Phase.CLOSED -> if (endNotice == EndNotice.CONFIRMED) "Party ended" else "Disconnected"
        Phase.FAILED -> "Connection lost"
    }

internal val WatchPartyClientSession.UiState.partyActionDescription: String
    get() = if (phase == Phase.CONNECTED) "$partyStatus · $members joined" else partyStatus

/** Visible on the normal player surface. Neither focus nor composition performs a service call. */
@Composable
internal fun WatchPartyButton(session: WatchPartyClientSession, modifier: Modifier = Modifier,
    compact: Boolean = false, open: () -> Unit) {
    val state by session.state.collectAsStateWithLifecycle()
    var focused by remember { mutableStateOf(false) }
    val joined = if (state.phase != Phase.CONNECTED) ""
        else if (compact) " · ${state.members}" else " · ${state.members} joined"
    Button(
        onClick = open,
        elevation = ButtonDefaults.elevatedButtonElevation(),
        colors = ButtonDefaults.buttonColors(
            containerColor = VortXTheme.colors.artworkFill(),
            disabledContainerColor = VortXTheme.colors.artworkFill(),
            contentColor = Color.White,
        ),
        border = if (focused) BorderStroke(3.dp, Color.White) else BorderStroke(1.dp, Color.White.copy(alpha = 0.6f)),
        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 8.dp),
        modifier = modifier.onFocusChanged { focused = it.isFocused }.semantics { stateDescription = state.partyStatus },
    ) {
        Icon(Icons.Filled.Groups, contentDescription = null, modifier = Modifier.size(20.dp))
        Spacer(Modifier.width(6.dp))
        Text("Watch Party$joined", style = MaterialTheme.typography.labelLarge.copy(color = LocalContentColor.current),
            maxLines = 1)
    }
}

private val secureDialog = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn)

@Composable
internal fun WatchPartyPanel(session: WatchPartyClientSession, localVideo: String,
    room: WatchPartyRoom? = null, chooseLocalSource: () -> Boolean = { false },
    exitForTitle: () -> Unit = {}, onDismiss: () -> Unit) {
    val state by session.state.collectAsStateWithLifecycle()
    if (state.endNotice == EndNotice.PENDING) {
        AlertDialog(onDismissRequest = onDismiss, properties = secureDialog,
            containerColor = VortXTheme.colors.canvas, title = { Text("Ending Watch Party…") },
            text = { Text("You’ve disconnected. Waiting for confirmation that the party ended for everyone.") },
            confirmButton = { TextButton(onClick = onDismiss) { Text(if (localVideo.isEmpty()) "Close" else "Back to video") } })
        return
    }
    if (state.phase != Phase.CONNECTED && state.phase != Phase.CONNECTING) {
        PartyLobby(session, state, localVideo, onDismiss)
        return
    }
    val connecting = state.phase == Phase.CONNECTING
    var leaving by remember(session, state.phase) { mutableStateOf(false) }
    var takingBreak by remember(session, state.phase) { mutableStateOf(false) }
    val safeFocus = remember { FocusRequester() }
    fun dismiss() {
        if (leaving || takingBreak) {
            leaving = false
            takingBreak = false
        } else {
            if (connecting) session.cancelConnecting()
            onDismiss()
        }
    }
    val role = (if (state.leader) "You’re the host" else "Following the host") + " · ${state.members} joined"
    val controls: @Composable () -> Unit = {
        if (state.leader) {
            if (state.resumeNotice == ResumeNotice.RESUMED) {
                Text("Party resumed. Send everyone the new invite. Old links no longer work.")
            }
            if (state.canShare) PartyHostInvite(session) else {
                Text(if (state.inviteFailed) "Couldn’t get a new invite. Try again."
                    else "Your link expired. Everyone already watching stays connected.")
                RoomAction(if (state.refreshingInvite) "Getting invite…" else "New invitation",
                    enabled = !state.refreshingInvite) { session.newInvitation() }
            }
            if (state.canTakeBreak) {
                if (!LocalTvRoom.current) TextButton(onClick = { takingBreak = true }) { Text("Take a break") }
            }
        } else {
            Text("The host controls play, pause and seeking. Keep VortX open at 1×.")
            val timing by session.localTiming.collectAsStateWithLifecycle()
            timing?.let { GuestTiming(session, it) }
        }
        PartyChatPanel(session, room?.takeIf { it.session === session }?.nicknames)
    }
    if (room?.television == true && !connecting && !leaving && !takingBreak) {
        Dialog(onDismissRequest = ::dismiss,
            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn, usePlatformDefaultWidth = false)) {
            TvPartyRoomContent(
                role = role, back = if (localVideo.isEmpty()) "Back to browsing" else "Back to video",
                onBack = ::dismiss, onLeave = { leaving = true },
                onBreak = if (state.leader && state.canTakeBreak) ({ takingBreak = true }) else null,
                titleContent = { PartyNow(room, state.leader, chooseLocalSource, exitForTitle, onDismiss) },
                controls = controls,
            )
        }
        return
    }
    AlertDialog(
        containerColor = VortXTheme.colors.canvas,
        onDismissRequest = ::dismiss,
        properties = secureDialog,
        title = { Text(when { leaving -> "End Watch Party?"; takingBreak -> "Take a break?"; else -> "Watch Party" }) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                when {
                    leaving -> Text("This ends the party for everyone. You can’t resume it. Your own video stays open.")
                    takingBreak -> Text("Guests will disconnect. Open Watch Party on this device and profile before the 24 hours are up, then choose Resume party and send a new invite.")
                    connecting -> Text("Connecting to the party…")
                    else -> {
                        Text(role, Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                        if (room != null) PartyNow(room, state.leader, chooseLocalSource, exitForTitle, onDismiss)
                        else Text(localVideo)
                        controls()
                    }
                }
            }
        },
        dismissButton = {
            if (!connecting) {
                TextButton(onClick = {
                    if (leaving) session.leave()
                    else if (takingBreak) {
                        if (!session.takeBreak()) takingBreak = false
                    } else leaving = true
                }) { Text(when { leaving -> "End for everyone"; takingBreak -> "Take a break"; else -> "Leave party" }) }
            }
        },
        confirmButton = {
            TextButton(onClick = ::dismiss, modifier = Modifier.focusRequester(safeFocus)) {
                Text(when { leaving || takingBreak -> "Stay in party"; connecting -> "Cancel"; localVideo.isEmpty() -> "Back to browsing"; else -> "Back to video" })
            }
            LaunchedEffect(leaving, takingBreak, connecting) { safeFocus.requestFocus() }
        },
    )
}

@Composable
private fun GuestTiming(session: WatchPartyClientSession, timing: WatchPartyLocalTiming) {
    val label = when {
        timing.offsetMs > 0 -> stringResource(R.string.party_timing_ahead, timing.offsetMs)
        timing.offsetMs < 0 -> stringResource(R.string.party_timing_behind, -timing.offsetMs)
        else -> stringResource(R.string.party_timing_room)
    }
    Text(label, Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = MaterialTheme.typography.titleMedium)
    Text(stringResource(if (timing.pending) R.string.party_timing_pending else R.string.party_timing_notice))
    FlowRow(Modifier.fillMaxWidth().focusGroup(), horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)) {
        RoomAction(stringResource(R.string.party_timing_back), enabled = timing.offsetMs > -2_000L, style = RoomStyle.OUTLINED) {
            session.adjustTiming(timing.id, WatchPartyLocalTiming.Edit.BEHIND)
        }
        RoomAction(stringResource(R.string.party_timing_forward), enabled = timing.offsetMs < 2_000L, style = RoomStyle.OUTLINED) {
            session.adjustTiming(timing.id, WatchPartyLocalTiming.Edit.AHEAD)
        }
        RoomAction(stringResource(R.string.party_timing_match), style = RoomStyle.OUTLINED) {
            session.adjustTiming(timing.id, WatchPartyLocalTiming.Edit.ROOM)
        }
    }
}

private val LocalTvRoom = staticCompositionLocalOf { false }
private enum class RoomStyle { PRIMARY, OUTLINED, TEXT }

@Composable
private fun RoomAction(label: String, modifier: Modifier = Modifier, enabled: Boolean = true,
    style: RoomStyle = RoomStyle.PRIMARY, chat: Boolean = false, onClick: () -> Unit) {
    if (!LocalTvRoom.current) {
        when (style) {
            RoomStyle.PRIMARY -> GlassButton(onClick, modifier, enabled) { Text(label) }
            RoomStyle.OUTLINED -> OutlinedButton(onClick, modifier, enabled, colors = glassButtonColors()) { Text(label) }
            RoomStyle.TEXT -> if (chat) ChatTextButton(label, enabled, modifier, onClick)
                else TextButton(onClick, modifier, enabled) { Text(label) }
        }
        return
    }
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    val control = if (chat) null else colors.dialogControl()
    val ink = control?.ink ?: colors.textPrimary
    Button(onClick, modifier.heightIn(min = 48.dp).onFocusChanged { focused = it.isFocused }, enabled,
        colors = ButtonDefaults.buttonColors(
            containerColor = control?.fill ?: colors.control,
            disabledContainerColor = colors.control,
            contentColor = ink,
        ),
        contentPadding = PaddingValues(horizontal = 16.dp, vertical = 10.dp),
        border = if (focused) BorderStroke(3.dp, ink) else BorderStroke(1.dp, ink.copy(alpha = 0.6f)),
    ) {
        Text(label, style = MaterialTheme.typography.labelLarge.copy(color = LocalContentColor.current,
            fontSize = 17.sp, lineHeight = 22.sp))
    }
}

/** Keep room actions next to the title. Scrolling a long synopsis or chat never moves the exit. */
@Composable
internal fun TvPartyRoomContent(role: String, back: String, onBack: () -> Unit, onLeave: () -> Unit,
    onBreak: (() -> Unit)?, titleContent: @Composable () -> Unit, controls: @Composable () -> Unit) {
    val safeFocus = remember { FocusRequester() }
    CompositionLocalProvider(LocalTvRoom provides true) {
        Surface(
            color = VortXTheme.colors.canvas,
            modifier = Modifier.widthIn(max = 1_120.dp).heightIn(max = 640.dp)
                .fillMaxWidth(0.9f).fillMaxHeight(0.9f),
            shape = MaterialTheme.shapes.extraLarge,
        ) {
            Column(Modifier.padding(horizontal = 24.dp, vertical = 20.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically) {
                    Text("Watch Party", style = MaterialTheme.typography.titleLarge)
                    Text(role, Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                }
                Row(Modifier.weight(1f).fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(24.dp)) {
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(8.dp)) { titleContent() }
                    Column(Modifier.weight(1f).focusGroup().verticalScroll(rememberScrollState()),
                        verticalArrangement = Arrangement.spacedBy(8.dp)) { controls() }
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    if (onBreak != null) RoomAction("Take a break", onClick = onBreak)
                    RoomAction("Leave party", onClick = onLeave)
                    Spacer(Modifier.weight(1f))
                    RoomAction(back, Modifier.focusRequester(safeFocus), onClick = onBack)
                }
            }
        }
        // The window can gain focus in touch mode, before its buttons accept the remote.
        // Only request once so navigation and returning from a child dialog keep their focus.
        val window = LocalWindowInfo.current
        val input = LocalInputModeManager.current
        LaunchedEffect(safeFocus) {
            snapshotFlow { window.isWindowFocused && input.inputMode == InputMode.Keyboard }.first { it }
            safeFocus.requestFocus()
        }
    }
}

@Composable
private fun PartyNow(room: WatchPartyRoom, host: Boolean, chooseLocal: () -> Boolean,
    exitForTitle: () -> Unit, close: () -> Unit) {
    val presence by room.session.presence.collectAsStateWithLifecycle()
    val recommendation by room.search.choice.collectAsStateWithLifecycle()
    val label = when (presence.stage) {
        PartyStage.BROWSING -> if (host) "Browse and choose a title for the party." else "Host is choosing what to watch"
        PartyStage.SELECTING -> if (host) "Choose a source to start watching." else "Host is choosing a source"
        PartyStage.WATCHING -> if (host) "Now watching" else "Host is watching"
    }
    Text(label, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
    val info = presence.selection
    if (info != null) {
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Box(Modifier.width(80.dp).height(120.dp).background(MaterialTheme.colorScheme.surfaceVariant),
                contentAlignment = Alignment.Center) {
                Text(if (info.type == "series") "Series" else "Movie")
                info.artworkUrl()?.let { link ->
                    AsyncImage(link, contentDescription = null, modifier = Modifier.matchParentSize(),
                        contentScale = ContentScale.Crop)
                }
            }
            Column {
                Text(info.title, style = MaterialTheme.typography.titleMedium)
                if (info.type == "series" && info.episode > 0) Text("Season ${info.season} · Episode ${info.episode}")
                if (info.overview.isNotBlank()) Text(info.overview, style = MaterialTheme.typography.bodyMedium, maxLines = 6)
            }
        }
    }
    if (host) return
    val request = recommendation?.takeIf { it.target.mediaId == presence.mediaId } ?: return
    Text(when {
        request.searching -> "Looking for sources in your add-ons…"
        request.manual -> "You choose your own source."
        request.match != null -> "Matching source selected. We’ll check it again on your device."
        presence.stage == PartyStage.SELECTING -> "Your sources will be compared when the host starts watching."
        else -> "No single match found. Choose a source on this device."
    })
    fun open(manual: Boolean) {
        if (!room.current(request)) return
        if (manual && chooseLocal()) {
            close()
        } else if (room.openTarget(request, manual)) {
            close()
            exitForTitle()
        }
    }
    if (!request.manual) {
        Text("Matching direct sources can start after a five-second countdown. Choose another source to cancel.")
        RoomAction(if (request.match == null) "Open title" else "Use matching source",
            Modifier.fillMaxWidth()) { open(false) }
    }
    RoomAction("Choose another source", Modifier.fillMaxWidth(), style = RoomStyle.OUTLINED) { open(true) }
}

@Composable
private fun PartyLobby(
    session: WatchPartyClientSession, state: WatchPartyClientSession.UiState, localVideo: String, onDismiss: () -> Unit,
) {
    val phase = state.phase
    val draft = remember(session, phase, localVideo) { session.InviteDraft() }
    var ready by remember(draft) { mutableStateOf<Boolean?>(null) }
    var retry by remember(draft) { mutableStateOf(0) }
    var expired by remember(draft) { mutableStateOf(false) }
    var joining by remember(draft) { mutableStateOf(false) }
    var resumable by remember(draft) { mutableStateOf(false) }
    var pairing by remember(draft) { mutableStateOf(false) }
    var error by remember(draft) { mutableStateOf<String?>(null) }
    var review by remember(draft) { mutableStateOf<WatchPartyClientSession.InviteReview?>(null) }
    val firstAction = remember { FocusRequester() }
    val tv = remember(draft) { draft.canPairByPhone() }
    DisposableEffect(draft) { onDispose { draft.close() } }
    LaunchedEffect(draft, retry) {
        ready = null
        ready = draft.available()
    }
    LaunchedEffect(draft) {
        while (draft.current()) {
            resumable = draft.canResume()
            delay(250)
        }
        review = null
        pairing = false
        expired = true
    }
    fun close() {
        draft.close()
        review = null
        onDismiss()
    }
    val ticket = review
    if (ticket != null) {
        PartyReview(localVideo, decline = ::close) {
            if (review === ticket) {
                review = null
                if (!draft.confirm(ticket)) expired = true
            }
        }
        return
    }
    if (pairing) {
        PartyPhonePairing(draft, cancel = { draft.cancelPairing(); pairing = false }) {
            pairing = false
            review = it
            if (it == null) error = "Couldn’t pair. Try a new code or paste the invite."
        }
        return
    }
    fun back() {
        if (joining) {
            joining = false
            error = null
        } else close()
    }
    AlertDialog(
        containerColor = VortXTheme.colors.canvas,
        onDismissRequest = ::back,
        properties = secureDialog,
        title = { Text(if (joining) "Join a party" else "Watch Party") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (!joining && !expired) {
                    val message = when (state.endNotice) {
                        EndNotice.CONFIRMED -> "The party ended for everyone."
                        EndNotice.UNCONFIRMED -> "You’ve disconnected. We couldn’t confirm that the party ended for everyone."
                        else -> null
                    }
                    message?.let { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
                }
                when {
                    expired -> Text("Your review expired or playback changed. Reopen Watch Party and check the invite again.")
                    ready == null -> Text("Checking Watch Party…")
                    ready == false -> {
                        Text("Watch Party is unavailable right now. Check your connection and try again.")
                        GlassButton(onClick = { retry++ }, modifier = Modifier.focusRequester(firstAction)) { Text("Try again") }
                    }
                    joining -> {
                        PartyInviteInput(draft, tv, firstAction, pair = { error = null; pairing = true }) {
                            review = it
                            error = if (it == null) "Use the complete private link from the host." else null
                        }
                        error?.let { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
                    }
                    else -> {
                        when {
                            state.resumeNotice == ResumeNotice.BUSY && resumable ->
                                Text("Your previous connection is still active. Wait up to 30 seconds, then try again.")
                            state.resumeNotice == ResumeNotice.ENDED -> Text("That party ended or expired.")
                            phase == Phase.CLOSED && !resumable && state.endNotice == null -> Text("You’re no longer connected to the party.")
                            phase == Phase.FAILED -> Text("Couldn’t connect. Check the title, connection and invite.")
                        }
                        if (resumable) {
                            Text("Your previous party may still be open. Resume it and send a new invite.")
                            GlassButton(onClick = { if (!draft.resume()) resumable = false },
                                modifier = Modifier.fillMaxWidth().focusRequester(firstAction)) { Text("Resume party") }
                        }
                        Text("Invite friends now or while you watch. Chat as you browse, then pick a title and choose a source on each device. Playback stays in sync at 1×.")
                        GlassButton(onClick = { if (!draft.create()) expired = true },
                            modifier = Modifier.fillMaxWidth().then(if (resumable) Modifier else Modifier.focusRequester(firstAction))) {
                            Text("Start a party")
                        }
                        OutlinedButton(onClick = { joining = true }, modifier = Modifier.fillMaxWidth(), colors = glassButtonColors()) { Text("Join a party") }
                        Text("Parties last up to 24 hours. Private links last up to 30 minutes. The host can send a new one without restarting.")
                    }
                }
                LaunchedEffect(ready, joining, expired, resumable) {
                    if (ready != null && !expired) firstAction.requestFocus()
                }
            }
        },
        confirmButton = { TextButton(onClick = ::back) { Text(if (joining) "Back" else "Close") } },
    )
}

@Composable
private fun PartyReview(localVideo: String, decline: () -> Unit, confirm: () -> Unit) {
    val cancelFocus = remember { FocusRequester() }
    AlertDialog(
        containerColor = VortXTheme.colors.canvas,
        onDismissRequest = decline,
        properties = secureDialog,
        title = { Text("Review invitation") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (localVideo.isNotBlank()) {
                    Text("Playing on this device")
                    Text(localVideo)
                }
                Text("Only join someone you trust. When the host picks a title, VortX looks for a matching source in your add-ons. You can choose a different source.")
                Text("VortX uses your account and invite code to join. Others see how many joined. The host syncs playback with encrypted controls. Your source stays private.")
                Text("Leaving ends the party for everyone. Confirm within 2 minutes.")
            }
        },
        dismissButton = {
            TextButton(onClick = decline, modifier = Modifier.focusRequester(cancelFocus)) { Text("Decline") }
            LaunchedEffect(cancelFocus) { cancelFocus.requestFocus() }
        },
        confirmButton = { GlassButton(onClick = confirm) { Text("Join party") } },
    )
}

@Composable
private fun PartyInviteInput(
    draft: WatchPartyClientSession.InviteDraft, tv: Boolean, firstAction: FocusRequester,
    pair: () -> Unit, review: (WatchPartyClientSession.InviteReview?) -> Unit,
) {
    val context = LocalContext.current
    var input by remember(draft) { mutableStateOf("") }
    var tooLong by remember(draft) { mutableStateOf(false) }
    if (tv) {
        GlassButton(onClick = pair, modifier = Modifier.fillMaxWidth().focusRequester(firstAction)) { Text("Pair by phone") }
        Text("Scan a code with your phone, or enter the host’s invite on this TV.")
    } else {
        Text("Copy the host’s private link, then paste it here. You’ll review it before joining.")
    }
    GlassButton(onClick = {
        if (draft.current()) {
            // Plain text only. Never resolve a content URI, start another app or read on focus.
            val raw = runCatching {
                val clip = context.getSystemService(ClipboardManager::class.java)?.primaryClip
                clip?.takeIf { it.itemCount == 1 }?.getItemAt(0)?.text?.takeIf { it.length <= 1024 }?.toString()
            }.getOrNull()
            input = ""
            tooLong = false
            review(draft.preview(raw.orEmpty()))
        }
    }, modifier = Modifier.fillMaxWidth().then(if (tv) Modifier else Modifier.focusRequester(firstAction))) {
        Text("Paste invite")
    }
    CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
        OutlinedTextField(
            value = input,
            onValueChange = { value ->
                tooLong = value.length > 1024 || value.toByteArray(Charsets.UTF_8).size > 1024
                input = if (tooLong) "" else value
            },
            label = { Text("Invite link") },
            visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
            singleLine = true,
            isError = tooLong,
            modifier = Modifier.fillMaxWidth(),
        )
    }
    if (tooLong) Text("That link is too long. Copy just the invite.")
    OutlinedButton(onClick = {
        val raw = input
        input = ""
        review(draft.preview(raw))
    }, enabled = input.isNotEmpty(), modifier = Modifier.fillMaxWidth(), colors = glassButtonColors()) { Text("Review invite") }
}

@Composable
private fun PartyPhonePairing(
    draft: WatchPartyClientSession.InviteDraft, cancel: () -> Unit,
    finish: (WatchPartyClientSession.InviteReview?) -> Unit,
) {
    var qr by remember(draft) { mutableStateOf<String?>(null) }
    LaunchedEffect(draft) {
        val result = draft.pairByPhone { qr = it }
        qr = null
        finish(result)
    }
    PartyQrDialog(qr, "Pair by phone",
        "Scan with your phone and paste the host’s invite. Review it here on your TV. This code expires in 2 minutes.",
        "Cancel pairing", cancel)
}

@Composable
private fun PartyHostInvite(session: WatchPartyClientSession) {
    val context = LocalContext.current
    var qr by remember(session) { mutableStateOf<String?>(null) }
    var notice by remember(session) { mutableStateOf<String?>(null) }
    val countdown by produceState<Int?>(null, session) {
        do {
            val seconds = session.inviteSecondsRemaining()
            value = seconds
            if (seconds <= 0) break
            delay(1_000)
        } while (true)
    }
    val remaining = countdown ?: return
    if (remaining <= 0) {
        Text("This invite has expired.")
        return
    }
    val seconds = (remaining % 60).toString().padStart(2, '0')
    Text("Private invite · ${remaining / 60}:$seconds left")
    val tv = LocalTvRoom.current
    if (tv) {
        RoomAction("Show invite QR", Modifier.fillMaxWidth()) { qr = session.shareLink() }
        Text("Keep VortX open. The link includes your room key. Share it only with people you trust.")
    } else Text("Keep VortX open. Share only with people you trust. This link includes the room key. After it expires, choose New invitation.")
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        RoomAction("Share invite", Modifier.weight(1f)) {
            val link = session.shareLink()
            val shared = link != null && runCatching {
                val intent = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, link)
                context.startActivity(Intent.createChooser(intent, "Share Watch Party invite"))
            }.isSuccess
            notice = if (shared) null else "Can’t share here. Try the QR code."
        }
        RoomAction("Copy invite", Modifier.weight(1f), style = RoomStyle.OUTLINED) {
            val link = session.shareLink()
            val copied = link != null && runCatching {
                val clip = ClipData.newPlainText("Private Watch Party invite", link)
                clip.description.extras = PersistableBundle().apply {
                    putBoolean("android.content.extra.IS_SENSITIVE", true)
                }
                checkNotNull(context.getSystemService(ClipboardManager::class.java)).setPrimaryClip(clip)
            }.isSuccess
            notice = if (copied) "Private invite copied." else "Can’t copy here. Try the QR code."
        }
    }
    notice?.let { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
    if (!tv) TextButton(onClick = { qr = session.shareLink() }) { Text("Show invite QR") }
    qr?.let {
        PartyQrDialog(it, "Private invite", "Scan with your phone to share the invite. ${remaining / 60}:$seconds left.",
            "Hide invite QR") { qr = null }
    }
}

@Composable
private fun PartyChatPanel(session: WatchPartyClientSession, names: WatchPartyNicknameStore?) {
    // Keep observing the erase on pause. Neither lines nor keyboard input belong in saved state.
    val offered by session.chat.collectAsState()
    val view = offered?.takeIf(session::chatVisible) ?: return
    val phone = view.device == WatchPartyChat.Device.PHONE
    val companion by session.phone.collectAsState()
    DisposableEffect(session) { onDispose { session.dismissPhoneSetup() } }
    when (view.mode) {
        WatchPartyChat.Mode.OFF -> {
            if (LocalTvRoom.current) {
                Text("End-to-end encrypted for members who opt in and phones they approve. Messages disappear after a minute or eight newer messages.")
            } else Text("Chat is optional and end-to-end encrypted. Only members who turn it on and phones they approve can read new messages. Messages disappear after a minute or eight newer messages.")
            RoomAction("Turn on party chat") { session.setChat(view.ticket, true) }
        }
        WatchPartyChat.Mode.ENABLING ->
            RoomAction("Cancel chat request", style = RoomStyle.TEXT) { session.setChat(view.ticket, false) }
        WatchPartyChat.Mode.MUTING -> Text("Turning off chat…")
        WatchPartyChat.Mode.ON -> {
            // Keep the separate approval and QR windows outside the active chat palette.
            val inlinePhone = companion?.takeIf {
                it.phase == WatchPartyPhone.Phase.AVAILABLE || it.phase == WatchPartyPhone.Phase.LINKED
            }
            if (inlinePhone == null) companion?.let { PartyChatPhone(session, it) }
            val palette = VortXTheme.colors
            val tint = VortXGlass.control(rememberGlassOpaque(), palette.surface1, palette.accent, VortXGlass.inlineChatFillAlpha)
            PartyChatContent {
                Column(Modifier.fillMaxWidth().background(tint, MaterialTheme.shapes.medium).padding(8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    inlinePhone?.let { PartyChatPhone(session, it) }
                    RoomAction("Mute and clear chat", style = RoomStyle.TEXT, chat = true) {
                        session.setChat(view.ticket, false)
                    }
                    if (phone) {
                        CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
                            key(view.ticket, names) { PartyChatComposer(session, view, names) }
                        }
                    } else if (companion == null) {
                        Text("You can read chat on TV. To send a message, join on your phone or tablet.")
                    }
                    if (!phone && companion != null) {
                        Text("Set or change your nickname on the paired phone.")
                        if (session.state.value.followingHost) Text(stringResource(R.string.party_request_phone))
                    }
                    PartyChatLines(view.lines)
                }
            }
        }
    }
}

/** Scope chat ink to the live messages and composer. Invitations and pairing dialogs retain normal chrome. */
@Composable
internal fun PartyChatContent(expanded: Boolean = true, content: @Composable () -> Unit) {
    val palette = VortXTheme.colors
    val scheme = MaterialTheme.colorScheme
    val opaque = rememberGlassOpaque()
    val ink = if (expanded) VortXGlass.chatInk(palette.accent, opaque) else scheme.onSurface
    val chatPalette = remember(palette, expanded, opaque) {
        if (!expanded) palette else {
            val label = VortXGlass.chatInk(palette.accent, opaque, control = true)
            palette.copy(
                control = VortXGlass.control(opaque, palette.surface1, palette.accent, VortXGlass.nestedChatControlAlpha),
                textPrimary = label, textTertiary = label.copy(alpha = 0.68f),
            )
        }
    }
    val chatScheme = remember(scheme, ink, chatPalette, expanded) {
        if (expanded) scheme.copy(primary = chatPalette.textPrimary, onSurface = ink, onSurfaceVariant = ink) else scheme
    }
    MaterialTheme(colorScheme = chatScheme) {
        CompositionLocalProvider(LocalContentColor provides ink, LocalVortXColors provides chatPalette, content = content)
    }
}

@Composable
private fun ChatTextButton(label: String, enabled: Boolean, modifier: Modifier = Modifier, onClick: () -> Unit) {
    TextButton(onClick, modifier, enabled, colors = glassButtonColors()) {
        Text(label, color = LocalContentColor.current)
    }
}

@Composable
internal fun chatIconColors() = IconButtonDefaults.iconButtonColors(
    containerColor = VortXTheme.colors.control,
    contentColor = VortXTheme.colors.textPrimary,
    disabledContainerColor = VortXTheme.colors.control,
    disabledContentColor = VortXTheme.colors.textTertiary,
)

@Composable
private fun chatFieldColors(hasText: Boolean) = VortXTheme.colors.let { colors ->
    OutlinedTextFieldDefaults.colors(
        focusedContainerColor = colors.control, unfocusedContainerColor = colors.control,
        disabledContainerColor = colors.control, errorContainerColor = colors.control,
        focusedTextColor = colors.textPrimary, unfocusedTextColor = colors.textPrimary,
        disabledTextColor = colors.textTertiary, errorTextColor = colors.textPrimary,
        focusedBorderColor = colors.textPrimary, unfocusedBorderColor = colors.textPrimary.copy(alpha = 0.60f),
        cursorColor = colors.textPrimary, errorCursorColor = colors.textPrimary,
        unfocusedLabelColor = if (hasText) MaterialTheme.colorScheme.onSurface else colors.textPrimary,
        focusedLabelColor = MaterialTheme.colorScheme.onSurface,
    )
}

@Composable
internal fun PartyChatComposer(
    session: WatchPartyClientSession, view: WatchPartyChat.View, names: WatchPartyNicknameStore?,
    compact: Boolean = false,
) {
    val scope = rememberCoroutineScope()
    var nickname by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(names != null) }
    var editing by remember { mutableStateOf(false) }
    var candidate by remember { mutableStateOf("") }
    var nameError by remember { mutableStateOf<String?>(null) }
    var draft by remember { mutableStateOf("") }
    var rejected by remember { mutableStateOf(false) }
    var overflow by remember { mutableStateOf(false) }
    if (names != null) {
        LaunchedEffect(names) {
            val saved = withContext(Dispatchers.IO) { runCatching { names.read() } }
            if (session.chatVisible(view)) {
                nickname = saved.getOrNull()
                if (saved.isFailure) nameError = "Couldn’t load your nickname. Messages will show Member."
                busy = false
            }
        }
        fun save(name: String?) {
            if (busy || !session.chatVisible(view)) return
            busy = true
            scope.launch {
                if (!session.chatVisible(view)) return@launch
                val saved = withContext(Dispatchers.IO) { runCatching { names.write(name) }.isSuccess }
                if (!session.chatVisible(view)) return@launch
                busy = false
                if (saved) {
                    nickname = name
                    nameError = null
                    editing = false
                    candidate = ""
                } else nameError = "Couldn’t update your nickname on this device. Try again."
            }
        }
        if (editing) {
            val valid = names.allowed(candidate)
            OutlinedTextField(
                value = candidate,
                colors = chatFieldColors(candidate.isNotEmpty()),
                onValueChange = { candidate = if (it.length <= 240) it else "" },
                label = { Text("Nickname") }, singleLine = true, enabled = !busy,
                isError = candidate.isNotEmpty() && valid == null,
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false),
                modifier = Modifier.fillMaxWidth(),
            )
            Text("Saved only for this profile on this device. Everyone in chat sees it on your new messages.")
            if (valid == null) Text("Use 1–20 characters, up to 48 bytes. Start with a letter or number. Avoid roles, account details and long numbers.")
            Row {
                ChatTextButton("Save", !busy && valid != null) { valid?.let(::save) }
                ChatTextButton("Clear", !busy) { save(null) }
                ChatTextButton("Cancel", !busy) { editing = false; candidate = "" }
            }
        } else if (!compact) {
            ChatTextButton(nickname?.let { "Edit nickname · $it" } ?: "Add a nickname", !busy) {
                candidate = nickname.orEmpty()
                editing = true
            }
        }
        nameError?.let { Text(it, Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
    }
    if (editing) return
    val tooLong = overflow || WatchPartyNickname.tooLong(nickname, draft)
    fun send(text: String) {
        if (busy || text.isBlank() || WatchPartyNickname.tooLong(nickname, text)) return
        rejected = !session.sendChat(view.ticket, text, nickname)
        if (!rejected && text == draft) draft = ""
    }
    if (!compact) {
        val guest = session.state.value.followingHost
        if (guest) Text(stringResource(R.string.party_request_notice))
        val ready = stringResource(R.string.party_request_ready)
        val pause = stringResource(R.string.party_request_pause)
        val resume = stringResource(R.string.party_request_resume)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (message in if (guest) listOf(ready, pause, resume) else listOf(ready, pause)) {
                ChatTextButton(message, !busy) {
                    if (guest) rejected = !session.sendRequest(view.ticket, message, nickname)
                    else send(message)
                }
            }
        }
    }
    val canSend = !busy && !tooLong && draft.isNotBlank()
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        OutlinedTextField(
            value = draft,
            colors = chatFieldColors(draft.isNotEmpty()),
            onValueChange = {
                overflow = it.length > 240
                if (!overflow) draft = it
                rejected = false
            },
            label = { Text(if (compact) "Message" else "Short message") },
            singleLine = true, isError = tooLong || rejected,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password,
                autoCorrectEnabled = false, imeAction = ImeAction.Send),
            keyboardActions = KeyboardActions(onSend = { if (!tooLong) send(draft) }),
            modifier = Modifier.weight(1f),
        )
        if (compact) IconButton(onClick = { send(draft) }, enabled = canSend, colors = chatIconColors()) {
            Icon(Icons.AutoMirrored.Filled.Send, contentDescription = "Send message")
        }
    }
    if (!compact) GlassButton(onClick = { send(draft) }, enabled = canSend) {
        Text("Send message", color = LocalContentColor.current)
    }
    if (tooLong) Text("Message too long. Use up to ${WatchPartyNickname.bodyLimit(nickname)} bytes with your current chat name.")
    else if (rejected) Text("Leave out links, invites and account details. Wait two seconds between messages.")
}

@Composable
internal fun PartyChatLines(lines: List<WatchPartyChat.Line>, tv: Boolean = LocalTvRoom.current) {
    if (lines.isEmpty()) Text("New messages will appear here.")
    for (line in lines.asReversed()) {
        val label = WatchPartyNickname.label(line.text, line.mine)
        if (tv) key(line) {
            // Focus brings each message into the TV viewport. A message is never a button.
            var focused by remember { mutableStateOf(false) }
            Text(
                label, color = if (focused && MaterialTheme.colorScheme.onSurface != Color.Black) Color.White
                    else MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }.focusable()
                    .border(2.dp, if (focused) MaterialTheme.colorScheme.onSurface else Color.Transparent, MaterialTheme.shapes.small)
                    .padding(12.dp),
            )
        } else Text(label, color = MaterialTheme.colorScheme.onSurface)
    }
}

/** The optional RGB hint belongs only in the displayed companion fragment, never in a ticket or invite. */
internal fun String?.withChatAccent(accent: Color): String? {
    if (this == null || accent == Color.Unspecified ||
        !startsWith("https://party.vortx.tv/chat#v=1&room=") || contains("&accent=")) return this
    val rgb = (accent.toArgb() and 0xFFFFFF).toString(16).padStart(6, '0').uppercase()
    return this + "&accent=" + rgb
}

@Composable
private fun PartyChatPhone(session: WatchPartyClientSession, view: WatchPartyPhone.View) {
    fun disconnect() { session.disconnectPhone(view.ticket) }
    when (view.phase) {
        WatchPartyPhone.Phase.AVAILABLE -> {
            RoomAction("Chat on phone", chat = true) { session.openPhone(view.ticket) }
            Text("Scan a private QR code and check the six digits here. No app needed on the phone.")
        }
        WatchPartyPhone.Phase.OPENING, WatchPartyPhone.Phase.SCAN ->
            PartyQrDialog(view.qr.withChatAccent(VortXTheme.colors.accent), "Chat on phone",
                "Scan with your phone’s camera, then tap Connect. Approve only if both codes match. ${view.secondsLeft} seconds left.",
                "Cancel pairing", ::disconnect)
        WatchPartyPhone.Phase.APPROVE, WatchPartyPhone.Phase.APPROVING -> {
            val deciding = view.phase == WatchPartyPhone.Phase.APPROVE
            val safeFocus = remember(view.ticket) { FocusRequester() }
            AlertDialog(
                containerColor = VortXTheme.colors.canvas,
                onDismissRequest = ::disconnect,
                properties = secureDialog,
                title = { Text(if (deciding) "Do the codes match?" else "Connecting your phone…") },
                text = {
                    Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        if (deciding) {
                            Text(checkNotNull(view.code), style = MaterialTheme.typography.headlineMedium)
                            Text("Only approve if you see these digits on your phone. The phone can read and send new chat messages.")
                            if (view.host && session.canControlPhone()) {
                                Text(if (view.television) "This phone can see playback time, play, pause, skip and change TV audio and subtitles during this party, including future episodes. Controls wait while you browse."
                                    else "Controls let this phone play, pause or skip during this party, including future episodes. Controls wait while you browse.")
                            }
                            Text("${view.secondsLeft} seconds left.")
                            GlassButton(onClick = { session.approvePhone(view.ticket, controls = false) },
                                modifier = Modifier.fillMaxWidth()) { Text(if (view.host) "Chat only" else "Allow chat") }
                            if (view.host && session.canControlPhone()) {
                                OutlinedButton(onClick = { session.approvePhone(view.ticket, controls = true) },
                                    modifier = Modifier.fillMaxWidth(), colors = glassButtonColors()) { Text("Chat & controls") }
                            }
                        }
                    }
                },
                confirmButton = {
                    TextButton(onClick = ::disconnect, modifier = Modifier.focusRequester(safeFocus)) {
                        Text(if (deciding) "Deny" else "Cancel pairing")
                    }
                    LaunchedEffect(safeFocus) { safeFocus.requestFocus() }
                },
            )
        }
        WatchPartyPhone.Phase.LINKED -> {
            Text(if (view.remote) "Phone connected for chat and controls. Go back to the video to use the controls."
                else "Phone connected for chat only.", Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            Text("Keep the phone tab open. Muting chat or leaving the party disconnects the phone.")
            if (view.host && !view.remote && session.canControlPhone()) {
                RoomAction("Pair again with controls", style = RoomStyle.OUTLINED, chat = true) {
                    if (session.disconnectPhone(view.ticket)) {
                        session.phone.value?.takeIf { it.phase == WatchPartyPhone.Phase.AVAILABLE }
                            ?.let { session.openPhone(it.ticket) }
                    }
                }
            }
            RoomAction("Disconnect phone", style = RoomStyle.OUTLINED, chat = true, onClick = ::disconnect)
        }
    }
}

/** Keep the whole code visible even when a phone is in landscape or a TV has overscan. */
@Composable
private fun PartyQrDialog(link: String?, title: String, instructions: String, dismiss: String, close: () -> Unit) {
    val safeFocus = remember { FocusRequester() }
    Dialog(onDismissRequest = close,
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn, usePlatformDefaultWidth = false)) {
        Surface(color = VortXTheme.colors.canvas, shape = MaterialTheme.shapes.large,
            modifier = Modifier.padding(16.dp).widthIn(max = 580.dp).fillMaxWidth()) {
            BoxWithConstraints(Modifier.padding(16.dp)) {
                val details: @Composable () -> Unit = {
                    Text(title, style = MaterialTheme.typography.titleLarge)
                    Text(if (link == null) "Preparing a private code…" else instructions)
                    GlassButton(onClick = close, modifier = Modifier.focusRequester(safeFocus)) { Text(dismiss) }
                    LaunchedEffect(safeFocus) { safeFocus.requestFocus() }
                }
                if (maxHeight < 450.dp && maxWidth >= 380.dp) {
                    val size = minOf(maxWidth * 0.45f, maxHeight, 256.dp)
                    Row(horizontalArrangement = Arrangement.spacedBy(16.dp), verticalAlignment = Alignment.CenterVertically) {
                        if (link != null) PartyQr(link, title, size)
                        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()),
                            verticalArrangement = Arrangement.spacedBy(8.dp)) { details() }
                    }
                } else {
                    val size = minOf(maxWidth, maxHeight * 0.55f, 256.dp)
                    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        if (link != null) PartyQr(link, title, size)
                        details()
                    }
                }
            }
        }
    }
}

@Composable
private fun PartyQr(link: String, label: String, size: Dp) {
    val bitmap by produceState<Result<Bitmap>?>(null, link) {
        value = withContext(Dispatchers.Default) {
            runCatching {
                val matrix = MultiFormatWriter().encode(link, BarcodeFormat.QR_CODE, 256, 256,
                    mapOf(EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M, EncodeHintType.MARGIN to 4))
                val pixels = IntArray(256 * 256) { offset -> if (matrix[offset % 256, offset / 256]) 0xff000000.toInt() else 0xffffffff.toInt() }
                Bitmap.createBitmap(pixels, 256, 256, Bitmap.Config.ARGB_8888)
            }
        }
    }
    val result = bitmap ?: return
    result.getOrNull()?.let {
        Image(it.asImageBitmap(), contentDescription = label, modifier = Modifier.size(size), filterQuality = FilterQuality.None)
    } ?: Text("Couldn’t show the QR code. Close this window and try again.")
}
