package com.vortx.android.ui.screens

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.components.qrBitmap
import com.vortx.android.ui.isPairingPage
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvAddonActionButton
import com.vortx.android.ui.viewmodel.AddonPairingViewModel

/// Install by QR (Apple `AddonPairingView`, TV/keyboardless flow): this device shows a QR of the relay
/// page URL; a phone opens that page and pastes add-on manifest URLs; this device installs each through the
/// hardened install path and shows its progress. Shared by phone + TV entry points.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AddonPairingScreen(viewModel: AddonPairingViewModel, viewerToken: Any, onBack: () -> Unit, modifier: Modifier = Modifier) {
    Column(modifier = modifier.fillMaxSize()) {
        TopAppBar(
            title = { Text(stringResource(R.string.addon_install_by_qr), style = VortXTheme.type.screenTitle,
                modifier = Modifier.semantics { heading() }) },
            navigationIcon = {
                IconButton(onClick = onBack) { NavigationBackIcon(contentDescription = stringResource(R.string.addon_back)) }
            },
        )
        AddonPairingSession(viewModel, viewerToken, Modifier.fillMaxSize())
    }
}

/** Only a visible, explicitly requested pairing for the original viewer may own a relay session. */
@Composable
internal fun AddonPairingSession(viewModel: AddonPairingViewModel, viewerToken: Any?, modifier: Modifier, tv: Boolean = false) {
    val viewer = viewModel.viewer.collectAsStateWithLifecycle().value
    if (viewer?.canEdit != true || viewerToken == null || viewer.token !== viewerToken || !viewer.isCurrent()) {
        Text(stringResource(R.string.addon_pairing_owner))
        return
    }
    DisposableEffect(viewModel, viewer) {
        viewModel.start(viewer)
        onDispose { viewModel.stop(viewer) }
    }
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    AddonPairingContent(state = state, onRetry = { viewModel.start(viewer) }, modifier = modifier, tv = tv,
        onOpenPage = { page ->
            viewer.token === viewerToken && viewModel.ownsPage(viewer, page) && openAddonPage(context, page)
        })
}

/// The pairing body, without app-bar chrome, so a TV host can drop it into its own focus scaffold.
@Composable
fun AddonPairingContent(
    state: AddonPairingViewModel.UiState,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier,
    tv: Boolean = false,
    onOpenPage: (String) -> Boolean,
) {
    val colors = VortXTheme.colors
    LazyColumn(
        modifier = modifier,
        contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.md),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        when (state) {
            AddonPairingViewModel.UiState.Starting -> item {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                    modifier = Modifier.fillMaxWidth().padding(top = VortXTheme.spacing.xl),
                ) {
                    CircularProgressIndicator(color = colors.accent)
                    Text(stringResource(R.string.addon_pairing_start), style = VortXTheme.type.body.copy(color = colors.textSecondary))
                }
            }

            is AddonPairingViewModel.UiState.Failed -> item {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                    modifier = Modifier.fillMaxWidth().padding(top = VortXTheme.spacing.xl),
                ) {
                    Text(
                        stringResource(state.message),
                        style = VortXTheme.type.body.copy(color = colors.danger),
                        textAlign = TextAlign.Center,
                    )
                    if (state.canRetry) {
                        PairingRetry(tv, onRetry)
                    }
                }
            }

            is AddonPairingViewModel.UiState.Active -> {
                if (!isPairingPage(state.pageUrl)) {
                    item { Text(stringResource(R.string.addon_pairing_invalid), style = VortXTheme.type.body) }
                    item { PairingRetry(tv, onRetry) }
                    return@LazyColumn
                }
                item { QrBlock(state.pageUrl) }
                item {
                    AddonBrowserButton(stringResource(R.string.addon_open_pairing), tv) { onOpenPage(state.pageUrl) }
                }
                item {
                    Text(
                        stringResource(R.string.addon_pairing_help),
                        style = VortXTheme.type.body.copy(color = colors.textSecondary),
                        textAlign = TextAlign.Center,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                if (state.items.isNotEmpty()) {
                    items(state.items, key = { it.deliveryId }) { item -> PairingItemRow(item) }
                }
            }

            is AddonPairingViewModel.UiState.Ended -> {
                item {
                    Text(
                        stringResource(R.string.addon_pairing_ended),
                        style = VortXTheme.type.cardTitle,
                        modifier = Modifier.fillMaxWidth().padding(top = VortXTheme.spacing.lg),
                        textAlign = TextAlign.Center,
                    )
                }
                if (state.items.isNotEmpty()) {
                    items(state.items, key = { it.deliveryId }) { item -> PairingItemRow(item) }
                }
                item { PairingRetry(tv, onRetry) }
            }
        }
    }
}

@Composable
private fun PairingRetry(tv: Boolean, onRetry: () -> Unit) {
    val label = stringResource(R.string.catalog_layout_retry)
    if (tv) TvAddonActionButton(label, onRetry) else Chip(label, selected = true, onClick = onRetry)
}

@Composable
private fun QrBlock(pageUrl: String) {
    val bitmap = remember(pageUrl) { qrBitmap(pageUrl) }
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        if (bitmap != null) {
            Box(
                modifier = Modifier
                    .clip(RoundedCornerShape(16.dp))
                    .background(Color.White)
                    .padding(VortXTheme.spacing.md),
            ) {
                Image(
                    bitmap = bitmap.asImageBitmap(),
                    contentDescription = stringResource(R.string.addon_pairing_qr),
                    modifier = Modifier.widthIn(max = 240.dp).aspectRatio(1f),
                )
            }
        }
        else Text(stringResource(R.string.addon_qr_unavailable), style = VortXTheme.type.body)
    }
}

@Composable
private fun PairingItemRow(item: AddonPairingViewModel.PairingItem) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(VortXTheme.spacing.md)
                .semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite },
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(item.host ?: stringResource(R.string.addon_unnamed),
                    style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            when (item.status) {
                AddonPairingViewModel.PairingItemStatus.INSTALLING ->
                    CircularProgressIndicator(color = colors.accent, modifier = Modifier.size(18.dp))
                AddonPairingViewModel.PairingItemStatus.INSTALLED -> StatusDot(stringResource(R.string.addon_pairing_installed), colors.accentBright)
                AddonPairingViewModel.PairingItemStatus.FAILED -> StatusDot(stringResource(R.string.addon_pairing_failed), colors.danger)
            }
        }
    }
}

@Composable
private fun StatusDot(label: String, color: Color) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        Box(modifier = Modifier.size(8.dp).clip(CircleShape).background(color))
        Text(label, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textPrimary))
    }
}
