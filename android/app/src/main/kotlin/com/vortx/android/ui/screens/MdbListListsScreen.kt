package com.vortx.android.ui.screens

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.outlined.Circle
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.imports.MdbListFailure
import com.vortx.android.imports.MdbListMyListsModel
import com.vortx.android.imports.MdbListMyListsState
import com.vortx.android.imports.MdbListUserList
import com.vortx.android.imports.MdbListUserLists
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassRow

/**
 * My MDBList lists (phone and TV): pick which of your own MDBList lists show as rows on Home. Reads with the
 * MDBList key saved for ratings, no sign in. Read only by construction: a choice keeps the list id on this device
 * and paints a live row; hiding drops the row. Nothing here can change a list on MDBList. Android twin of Apple
 * `MDBListMyListsView`. Reached from [IntegrationsScreen], which both the phone and TV settings push.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun MdbListListsScreen(onBack: () -> Unit, modifier: Modifier = Modifier) {
    val context = LocalContext.current.applicationContext
    val model = remember { MdbListMyListsModel.shared(context) }
    val state by model.state.collectAsState()
    val colors = VortXTheme.colors

    LaunchedEffect(Unit) {
        model.start(com.vortx.android.metadata.MetadataProviderKeys.credentialRevision)
        model.loadForPicker()
    }
    // While the picker is on screen a new key reads the lists again; once it closes, only chosen lists do.
    DisposableEffect(model) {
        onDispose { model.pickerClosed() }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.mdblist_lists_title), style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        NavigationBackIcon(contentDescription = "Back")
                    }
                },
            )
        },
    ) { padding ->
        Column(
            modifier = modifier
                .fillMaxSize()
                .padding(padding)
                .padding(VortXTheme.spacing.edge)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text(
                stringResource(R.string.mdblist_lists_intro),
                style = VortXTheme.type.body.copy(color = colors.textSecondary),
            )
            state.quota?.let { quota ->
                Text(
                    MdbListUserLists.quotaText(quota),
                    style = VortXTheme.type.label.copy(color = if (quota.remaining == 0) colors.danger else colors.textSecondary),
                )
            }
            ListsContent(state = state, model = model)
            Text(
                stringResource(R.string.mdblist_lists_footer, MdbListUserLists.MAX_SHOWN_LISTS, MdbListUserLists.ITEM_CAP),
                style = VortXTheme.type.label.copy(color = colors.textTertiary),
            )
        }
    }
}

@Composable
private fun ListsContent(state: MdbListMyListsState, model: MdbListMyListsModel) {
    val phase = state.phase
    when {
        phase is MdbListMyListsState.Phase.Kids -> Notice(MdbListUserLists.KIDS_MESSAGE)
        phase is MdbListMyListsState.Phase.Failed && state.lists.isEmpty() -> {
            Notice(phase.failure.message, isWarning = phase.failure != MdbListFailure.MISSING_KEY)
            if (phase.failure != MdbListFailure.MISSING_KEY) RefreshButton(state, model)
        }
        phase is MdbListMyListsState.Phase.Idle ||
            (phase is MdbListMyListsState.Phase.Loading && state.lists.isEmpty()) -> {
            val loading = stringResource(R.string.mdblist_lists_loading)
            Row(
                modifier = Modifier.clearAndSetSemantics { contentDescription = loading },
                horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp, color = VortXTheme.colors.accent)
                Text(loading, style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary))
            }
        }
        else -> {
            if (phase is MdbListMyListsState.Phase.Failed) Notice(phase.failure.message, isWarning = true)
            state.rowFailure?.let { Notice(it.message, isWarning = true) }
            if (state.lists.isEmpty()) {
                Notice(MdbListUserLists.NO_LISTS_MESSAGE)
            } else {
                state.lists.forEach { list -> ListRow(list, state, model) }
            }
            RefreshButton(state, model)
        }
    }
}

/** One list: a single focusable toggle (D-pad and touch), with its state read out by TalkBack. */
@Composable
private fun ListRow(list: MdbListUserList, state: MdbListMyListsState, model: MdbListMyListsModel) {
    val colors = VortXTheme.colors
    val shown = list.id in state.shownIds
    val busy = list.id in state.loadingRows
    val full = !shown && state.remainingSlots == 0
    var focused by remember { mutableStateOf(false) }
    val countText = MdbListUserLists.itemCountText(list.itemCount)
    val privateText = stringResource(R.string.mdblist_lists_private)
    val status = when {
        busy -> stringResource(R.string.mdblist_lists_loading_titles)
        shown -> stringResource(R.string.mdblist_lists_shown)
        full -> stringResource(R.string.mdblist_lists_full, MdbListUserLists.MAX_SHOWN_LISTS)
        else -> stringResource(R.string.mdblist_lists_not_shown)
    }
    val stateText = stringResource(if (shown) R.string.mdblist_lists_state_shown else R.string.mdblist_lists_state_not_shown)
    val description = buildString {
        append(list.name).append(", ").append(countText)
        if (list.isPrivate) append(", ").append(privateText.lowercase())
        if (full) append(". ").append(status)
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .onFocusChanged { focused = it.isFocused }
            .vortxGlassRow(focused = focused)
            .then(if (focused) Modifier.border(2.dp, colors.accent, VortXShapes.card) else Modifier)
            .toggleable(value = shown, enabled = !full, role = Role.Switch) { model.setShown(list.id, it) }
            // The toggle owns role, state and enabled; the row reads as one sentence instead of three texts.
            .clearAndSetSemantics {
                contentDescription = description
                stateDescription = stateText
            }
            .padding(VortXTheme.spacing.md),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            if (shown) Icons.Filled.CheckCircle else Icons.Outlined.Circle,
            contentDescription = null,
            tint = if (shown) colors.accent else colors.textTertiary,
        )
        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            Text(list.name, style = VortXTheme.type.cardTitle, maxLines = 2)
            Text(
                if (list.isPrivate) "$countText  ·  $privateText" else countText,
                style = VortXTheme.type.label.copy(color = colors.textTertiary),
            )
            Text(status, style = VortXTheme.type.label.copy(color = colors.textTertiary))
        }
        if (busy) CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp, color = colors.accent)
    }
}

@Composable
private fun RefreshButton(state: MdbListMyListsState, model: MdbListMyListsModel) {
    PrimaryButton(
        text = stringResource(R.string.mdblist_lists_refresh),
        onClick = { model.refreshNow() },
        modifier = Modifier.fillMaxWidth(),
        enabled = state.phase !is MdbListMyListsState.Phase.Loading,
        loading = state.phase is MdbListMyListsState.Phase.Loading,
    )
}

@Composable
private fun Notice(text: String, isWarning: Boolean = false) {
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Text(
            text,
            modifier = Modifier.padding(VortXTheme.spacing.md),
            style = VortXTheme.type.body.copy(color = if (isWarning) VortXTheme.colors.danger else VortXTheme.colors.textSecondary),
        )
    }
}
