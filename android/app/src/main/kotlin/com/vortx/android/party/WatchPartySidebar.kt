package com.vortx.android.party

import android.view.WindowManager
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.border
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ChatBubbleOutline
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.TextButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusProperties
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.player.findActivity
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassButtonColors
import com.vortx.android.ui.theme.vortxGlass

internal fun partySidebarAllowed(
    view: WatchPartyChat.View?, connected: Boolean, owner: Boolean, current: Boolean, phone: WatchPartyPhone.Phase?,
): Boolean = view?.mode == WatchPartyChat.Mode.ON && connected && owner && current &&
    (phone == null || phone == WatchPartyPhone.Phase.AVAILABLE || phone == WatchPartyPhone.Phase.LINKED)

internal fun WatchPartyChat.View.sidebarExpanded(hiddenTicket: Any?) = ticket !== hiddenTicket

internal class WatchPartySidebar(
    val view: WatchPartyChat.View,
    val tv: Boolean,
    val expanded: Boolean,
    val onExpanded: (Boolean) -> Unit,
    val onMute: () -> Unit,
    val composer: @Composable () -> Unit,
)

@Composable
internal fun watchPartySidebar(room: WatchPartyRoom?, television: Boolean, playerReady: () -> Boolean): WatchPartySidebar? {
    if (room == null) return null
    val session = room.session
    // Observe erasure even on pause. Never retain messages or editable text in the room.
    val view = session.chat.collectAsState().value?.takeIf { it.mode == WatchPartyChat.Mode.ON } ?: return null
    val companion = session.phone.collectAsState().value?.phase
    val status by session.state.collectAsState()
    fun current() = partySidebarAllowed(
        view, session.activeRoom(), room.eligible() && !room.showing && playerReady(),
        session.chatVisible(view), session.phone.value?.phase,
    )
    if (status.phase != WatchPartyClientSession.UiState.Phase.CONNECTED ||
        companion != session.phone.value?.phase || !current()) return null
    val tv = television || room.television || view.device == WatchPartyChat.Device.TV
    return WatchPartySidebar(view, tv, view.sidebarExpanded(room.hiddenChatTicket),
        onExpanded = { expanded ->
            if (current()) room.hiddenChatTicket = if (expanded) null else view.ticket
        },
        onMute = { if (current()) session.setChat(view.ticket, false) },
        composer = { if (!tv) PartyChatComposer(session, view, room.nicknames, compact = true) },
    )
}

// Keep the video at one composition site. Chat does not sit inside player shortcuts, gestures or seek handlers.
@Composable
internal fun PartyPlayerFrame(
    modifier: Modifier, videoModifier: Modifier, chat: WatchPartySidebar?,
    toggleFocus: FocusRequester, returnFocus: FocusRequester?, onFocusChange: (Boolean) -> Unit,
    content: @Composable BoxScope.() -> Unit,
) {
    val expanded = chat?.expanded == true
    val tv = chat?.tv == true
    val keyboard = if (expanded && !tv) Modifier.imePadding() else Modifier
    BoxWithConstraints(modifier.fillMaxSize().then(keyboard)) {
        val narrow = !tv && (maxWidth < 480.dp || maxWidth < 600.dp && maxWidth < maxHeight)
        val end = when {
            !expanded || narrow -> 0.dp
            tv -> (maxWidth * .29f).coerceIn(220.dp, 340.dp)
            else -> (maxWidth * .34f).coerceIn(196.dp, 320.dp)
        }
        val bottom = if (expanded && narrow) {
            (maxHeight * .40f).coerceIn(168.dp, 288.dp).coerceAtMost(maxHeight * .65f)
        } else 0.dp
        Box(Modifier.padding(end = end, bottom = bottom).fillMaxSize().then(videoModifier), content = content)
        if (chat != null) key(chat.view.ticket) {
            val slot = when {
                !expanded -> Modifier.align(Alignment.CenterEnd).padding(end = 8.dp)
                narrow -> Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(bottom)
                else -> Modifier.align(Alignment.CenterEnd).fillMaxHeight().width(end)
            }
            CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
                PartyChatSidebar(chat, slot, toggleFocus, returnFocus, onFocusChange)
            }
        }
    }
}

// A player is not a secure dialog. Protect its actual window before composing any private text.
// Never remove a secure flag owned by another surface.
@Composable
private fun protectedChatWindow(): Boolean {
    val window = LocalContext.current.findActivity()?.window ?: return false
    val flag = WindowManager.LayoutParams.FLAG_SECURE
    var secured by remember(window) { mutableStateOf(false) }
    DisposableEffect(window) {
        val already = (window.attributes.flags and flag) != 0
        if (!already) window.addFlags(flag)
        secured = (window.attributes.flags and flag) != 0
        onDispose { if (!already) window.clearFlags(flag) }
    }
    return secured
}

@Composable
private fun PartyChatSidebar(
    chat: WatchPartySidebar, modifier: Modifier, toggleFocus: FocusRequester,
    returnFocus: FocusRequester?, onFocusChange: (Boolean) -> Unit,
) {
    var active by remember { mutableStateOf(false) }
    fun returnToVideo() { runCatching { returnFocus?.requestFocus() } }
    fun toggle() {
        if (chat.tv) runCatching { toggleFocus.requestFocus() }
        chat.onExpanded(!chat.expanded)
    }
    BackHandler(enabled = active) { if (chat.expanded) toggle() else returnToVideo() }
    Surface(
        modifier = modifier.onFocusChanged {
            active = it.hasFocus
            onFocusChange(it.hasFocus)
        }.focusGroup().vortxGlass(
            shape = MaterialTheme.shapes.medium,
            fillAlpha = VortXGlass.sidebarAlpha(chat.expanded),
            shadow = VortXGlass.Shadow.panel,
        ),
        color = Color.Transparent,
        contentColor = MaterialTheme.colorScheme.onSurface,
        shape = MaterialTheme.shapes.medium,
    ) {
        PartyChatContent(expanded = chat.expanded) {
            Column {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    val entry = Modifier.focusRequester(toggleFocus).focusProperties {
                        if (chat.tv && returnFocus != null) left = returnFocus
                    }
                    ChatAction(if (chat.expanded) Icons.Filled.Close else Icons.Filled.ChatBubbleOutline,
                        if (chat.expanded) "Hide party chat" else "Show party chat", chat.expanded, entry, ::toggle)
                    if (chat.expanded) {
                        Text("Chat", Modifier.weight(1f), style = MaterialTheme.typography.titleSmall)
                        var focused by remember { mutableStateOf(false) }
                        TextButton(
                            onClick = { returnToVideo(); chat.onMute() },
                            colors = glassButtonColors(),
                            modifier = Modifier.onFocusChanged { focused = it.isFocused }
                                .border(2.dp, if (focused) VortXTheme.colors.textPrimary else Color.Transparent, MaterialTheme.shapes.medium)
                                .semantics { contentDescription = "Mute and clear chat" },
                            contentPadding = PaddingValues(horizontal = 6.dp),
                        ) {
                            Text("Mute and clear", style = MaterialTheme.typography.labelMedium,
                                color = VortXTheme.colors.textPrimary)
                        }
                    }
                }
                if (chat.expanded && protectedChatWindow()) {
                    Column(Modifier.fillMaxWidth().weight(1f).focusGroup().verticalScroll(rememberScrollState())
                        .padding(horizontal = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        PartyChatLines(chat.view.lines, tv = chat.tv)
                    }
                    if (chat.tv) {
                        Text("Send from your paired phone.", Modifier.padding(12.dp), style = MaterialTheme.typography.bodySmall)
                    } else Column(Modifier.padding(horizontal = 6.dp, vertical = 4.dp)) { chat.composer() }
                }
            }
        }
    }
}

@Composable
private fun ChatAction(icon: ImageVector, label: String, expanded: Boolean, modifier: Modifier, onClick: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val ink = if (expanded) VortXTheme.colors.textPrimary else MaterialTheme.colorScheme.onSurface
    IconButton(
        onClick, modifier.size(48.dp).onFocusChanged { focused = it.isFocused }
            .border(2.dp, if (focused) ink else Color.Transparent, MaterialTheme.shapes.medium),
        colors = if (expanded) chatIconColors() else IconButtonDefaults.iconButtonColors(),
    ) {
        Icon(icon, contentDescription = label, tint = ink)
    }
}
