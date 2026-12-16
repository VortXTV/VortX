package com.vortx.android.ui.tv

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.home.CollectionsHubBrowseState
import com.vortx.android.tv.PublicTVList
import com.vortx.android.tv.TvListManager
import com.vortx.android.ui.theme.VortXTheme

/** The OS may automatically display a first channel. Always ask here before creating anything. */
@Composable
internal fun TvListAction(state: CollectionsHubBrowseState) {
    val host = LocalTvListHost.current ?: return
    val lists = (host.application as? VortXApplication)?.tvLists ?: return
    val source = PublicTVList.from(state) ?: return
    val pinned by lists.pinned.collectAsStateWithLifecycle()
    var access by remember(state) { mutableStateOf<TvListManager.Access?>(null) }
    LaunchedEffect(state) { access = lists.browse(state) }
    val viewer = access?.takeIf { it.current() } ?: return
    var confirming by remember(viewer, pinned) { mutableStateOf(false) }
    val selected = pinned == source
    TvPlayButton(if (selected) "Unpin from TV" else "Pin to TV", enabled = true, onClick = {
        if (selected) lists.unpin() else confirming = true
    })
    if (!confirming) return

    val cancel = remember { FocusRequester() }
    val name = stringResource(source.list.titleResource)
    val section = stringResource(requireNotNull(state.selectedCategory).titleResource)
    Dialog(onDismissRequest = { confirming = false }) {
        val theme = VortXTheme.colors
        Column(
            modifier = Modifier.background(theme.control, RoundedCornerShape(20.dp)).padding(VortXTheme.spacing.xl),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text("Pin $name · $section to Android TV?", style = VortXTheme.type.screenTitle, color = theme.textPrimary)
            Text(
                "Everyone using this TV can see up to 10 public titles and posters, even before opening VortX. " +
                    "This replaces any pinned VortX list and refreshes when you revisit this page. " +
                    "You can remove it here or in Settings.",
                style = VortXTheme.type.body, color = theme.textPrimary,
            )
            Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
                TvPlayButton("Cancel", true, { confirming = false }, focusRequester = cancel)
                TvPlayButton("Pin this list", true, {
                    confirming = false
                    if (viewer.current()) lists.approve(viewer, state, host::listResult)
                })
            }
        }
        LaunchedEffect(Unit) { runCatching { cancel.requestFocus() } }
    }
}
