package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.paneTitle
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

/** A separate focus scope keeps transport shortcuts and Back from also reaching the finished player. */
@Composable
internal fun PostPlayStrip(
    picks: List<PostPlayPick>, tv: Boolean, opening: Boolean,
    onOpen: (MetaItem) -> Unit, onDismiss: () -> Unit,
) {
    if (picks.isEmpty()) return
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val colors = VortXTheme.colors
        val heading = stringResource(if (opening) R.string.post_play_opening else R.string.post_play_heading)
        val first = remember { FocusRequester() }
        var closing by remember { mutableStateOf(false) }
        Column(
            Modifier.padding(if (tv) 32.dp else 12.dp).widthIn(max = 960.dp).fillMaxWidth()
                .background(colors.surface1, VortXShapes.card).semantics { paneTitle = heading }
                .onPreviewKeyEvent {
                    if (it.key != Key.Escape) false else {
                        if (it.type == KeyEventType.KeyUp) onDismiss()
                        true
                    }
                }
                .verticalScroll(rememberScrollState()).padding(vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                Text(heading, Modifier.weight(1f).semantics { heading() }, style = VortXTheme.type.sectionTitle)
                TextButton(onClick = onDismiss, modifier = Modifier.heightIn(min = 48.dp)
                    .onFocusChanged { closing = it.isFocused }
                    .then(if (closing) Modifier.border(2.dp, colors.textPrimary, VortXShapes.pill) else Modifier)) {
                    Text(stringResource(R.string.post_play_dismiss), color = colors.textPrimary)
                }
            }
            // These are already-loaded titles. Rendering the rail must not fetch remote artwork.
            Row(Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                picks.forEachIndexed { index, pick ->
                    val item = pick.item
                    var focused by remember(item) { mutableStateOf(false) }
                    val label = stringResource(R.string.post_play_open, item.name)
                    Column(
                        Modifier.width(if (tv) 232.dp else 176.dp).heightIn(min = if (tv) 112.dp else 96.dp)
                            .clip(VortXShapes.control).background(if (focused) colors.surface3 else colors.surface2)
                            .border(if (focused) 3.dp else 1.dp,
                                if (focused) colors.textPrimary else colors.hairline, VortXShapes.control)
                            .then(if (index == 0) Modifier.focusRequester(first) else Modifier)
                            .onFocusChanged { focused = it.isFocused }
                            .clickable(role = Role.Button, onClickLabel = label) { if (!opening) onOpen(item) }
                            .padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(stringResource(if (pick.inOrder) R.string.post_play_order else R.string.post_play_related),
                            style = VortXTheme.type.label, color = colors.textSecondary,
                            fontSize = if (tv) 15.sp else 13.sp)
                        Text(item.name, style = VortXTheme.type.cardTitle, color = colors.textPrimary,
                            fontSize = if (tv) 20.sp else 16.sp, maxLines = 2, overflow = TextOverflow.Ellipsis)
                        item.year?.take(4)?.toIntOrNull()?.let { year ->
                            Text(year.toString(), style = VortXTheme.type.label, color = colors.textSecondary)
                        }
                    }
                }
            }
        }
        LaunchedEffect(first) { first.requestFocus() }
    }
}
