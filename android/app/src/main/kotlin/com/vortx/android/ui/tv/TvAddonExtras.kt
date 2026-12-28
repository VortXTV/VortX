package com.vortx.android.ui.tv

import android.graphics.Bitmap
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.R
import com.vortx.android.engine.AddonHealth
import com.vortx.android.engine.AddonHealthStore
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.StoreAddon
import com.vortx.android.ui.components.qrBitmap
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.isAddonWebPage
import com.vortx.android.ui.safeAddonName
import com.vortx.android.ui.screens.AddonBrowserButton
import com.vortx.android.ui.screens.AddonHealthIndicator
import com.vortx.android.ui.screens.AddonPairingSession
import com.vortx.android.ui.screens.openAddonPage
import com.vortx.android.ui.storeRowKey
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassFill
import com.vortx.android.ui.theme.vortxControlLift
import com.vortx.android.ui.viewmodel.AddonPairingViewModel
import com.vortx.android.ui.viewmodel.AddonStoreViewModel

/// Install-by-QR on TV (Apple `AddonPairingView` tvOS flow): a Back action above the shared pairing body,
/// which shows the QR of the relay page URL and the install progress. The phone opens that page and pastes
/// manifest URLs; this TV installs each.
@Composable
internal fun TvAddonPairingScreen(
    viewModel: AddonPairingViewModel,
    viewerToken: Any?,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val back = remember { FocusRequester() }
    LaunchedEffect(Unit) { back.requestFocus() }
    Column(modifier = modifier.fillMaxSize().padding(TvDimens.edge)) {
        TvAddonActionButton(label = stringResource(R.string.addon_back), onClick = onBack, modifier = Modifier.focusRequester(back).width(180.dp))
        Spacer(Modifier.size(VortXTheme.spacing.md))
        AddonPairingSession(
            viewModel = viewModel,
            viewerToken = viewerToken,
            tv = true,
            modifier = Modifier.fillMaxWidth().weight(1f),
        )
    }
}

/// Discover add-ons on TV (Apple `AddonStoreView` tvOS): browse the community collection and install with a
/// click. No text search here (TV text entry is painful); the full catalog is listed with a live health
/// badge per row and an Installed state.
@Composable
internal fun TvAddonStoreScreen(
    viewModel: AddonStoreViewModel,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val viewer = viewModel.viewer.collectAsStateWithLifecycle().value
    val filtered by viewModel.filtered.collectAsStateWithLifecycle()
    val installed by viewModel.installed.collectAsStateWithLifecycle()
    val installing by viewModel.installing.collectAsStateWithLifecycle()
    val health by viewModel.health.collectAsStateWithLifecycle()

    val back = remember { FocusRequester() }
    val stateList = rememberLazyListState()
    LaunchedEffect(Unit) {
        if (stateList.firstVisibleItemIndex == 0) runCatching { back.requestFocus() }
    }
    LazyColumn(
        state = stateList,
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(TvDimens.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        item { TvAddonActionButton(label = stringResource(R.string.addon_back), onClick = onBack, modifier = Modifier.focusRequester(back).width(180.dp)) }
        item {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                Text(stringResource(R.string.addon_discover), style = VortXTheme.type.screenTitle, modifier = Modifier.semantics { heading() })
                Text(
                    if (viewer?.canEdit != true) "Browse community add-ons and their current status."
                    else "Browse the community add-on collection and install with one click. Each shows whether it " +
                        "is reachable right now.",
                    style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                )
            }
        }
        when (val s = state) {
            AddonStoreViewModel.StoreState.Loading -> item {
                Text("Loading the add-on catalog…", style = VortXTheme.type.body)
            }
            AddonStoreViewModel.StoreState.Failed -> item {
                TvAddonActionButton(label = "Try again", onClick = viewModel::load, modifier = Modifier.width(240.dp))
            }
            is AddonStoreViewModel.StoreState.Content -> {
                if (filtered.isEmpty()) {
                    item { Text("No add-ons available.", style = VortXTheme.type.body) }
                } else {
                    items(filtered, key = { storeRowKey(it.transportUrl) }) { addon ->
                        TvStoreRow(
                            addon = addon,
                            health = health[AddonHealthStore.normalizeUrl(addon.transportUrl)] ?: AddonHealth.Unknown,
                            // Read the observed `installed` set so a row recomposes to Installed the moment
                            // its install confirms (isInstalled itself reads the same underlying state).
                            isInstalled = installed.let { viewModel.isInstalled(addon) },
                            isInstalling = addon.transportUrl in installing,
                            onInstall = if (viewer?.canEdit == true && viewer.isCurrent()) {
                                { viewModel.install(addon, viewer) }
                            } else null,
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvStoreRow(
    addon: StoreAddon,
    health: AddonHealth,
    isInstalled: Boolean,
    isInstalling: Boolean,
    onInstall: (() -> Unit)?,
) {
    val colors = VortXTheme.colors
    val fill = colors.glassFill(VortXGlass.sourceFillAlpha)
    val name = safeAddonName(addon.name, addon.transportUrl) ?: stringResource(R.string.addon_unnamed)
    Surface(
        enabled = onInstall != null && !isInstalled && !isInstalling,
        onClick = { if (!isInstalled && !isInstalling) onInstall?.invoke() },
        modifier = Modifier.fillMaxWidth().vortxControlLift(VortXShapes.control),
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = fill,
            contentColor = colors.textPrimary,
            focusedContainerColor = fill,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = if (VortXTheme.reducedMotion) 1f else 1.02f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, VortXGlass.highlightBrush(.28f)), shape = VortXShapes.control),
            focusedBorder = Border(border = BorderStroke(2.dp, colors.accentBright), shape = VortXShapes.control),
        ),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 16.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                Text(name, style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (addon.summary.isNotBlank()) {
                    Text(
                        addon.summary.displayLabel(multiline = true),
                        style = VortXTheme.type.label.copy(color = colors.textSecondary),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                AddonHealthIndicator(health)
            }
            Spacer(Modifier.width(VortXTheme.spacing.md))
            Text(
                when {
                    isInstalled -> stringResource(R.string.addon_pairing_installed)
                    onInstall == null -> ""
                    isInstalling -> stringResource(R.string.addon_installing)
                    else -> stringResource(R.string.addon_install)
                },
                style = VortXTheme.type.label.copy(color = colors.textPrimary),
            )
        }
    }
}

/// Configure an add-on on TV (Apple `ConfigureAddonView` tvOS): a full-screen QR of the add-on's
/// configuration page to finish on a phone, then paste the configured link back into Install by URL.
@Composable
internal fun TvAddonConfigureDialog(
    addon: InstalledAddon, onDismiss: () -> Unit, withConfiguration: (() -> Boolean) -> Boolean,
) {
    val colors = VortXTheme.colors
    val context = LocalContext.current
    val url = addon.configureUrl?.takeIf(::isAddonWebPage)
    val name = safeAddonName(addon.name, addon.transportUrl) ?: stringResource(R.string.addon_unnamed)
    val bitmap: Bitmap? = remember(url) { url?.let { qrBitmap(it) } }
    Dialog(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .clip(RoundedCornerShape(20.dp))
                .background(colors.control)
                .verticalScroll(rememberScrollState())
                .padding(VortXTheme.spacing.lg),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text(stringResource(R.string.addon_configure), style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
            Text(name, style = VortXTheme.type.body.copy(color = colors.textSecondary), maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (bitmap != null) {
                Box(
                    modifier = Modifier
                        .clip(RoundedCornerShape(16.dp))
                        .background(Color.White)
                        .padding(VortXTheme.spacing.md),
                ) {
                    Image(
                        bitmap = bitmap.asImageBitmap(),
                        contentDescription = stringResource(R.string.addon_configuration_qr),
                        modifier = Modifier.widthIn(max = 220.dp).aspectRatio(1f),
                    )
                }
            } else Text(stringResource(R.string.addon_qr_unavailable), style = VortXTheme.type.body)
            if (url != null) {
                AddonBrowserButton(stringResource(R.string.addon_open_configuration), tv = true) {
                    withConfiguration { openAddonPage(context, url) }
                }
                Text(
                    stringResource(R.string.addon_configuration_help),
                    style = VortXTheme.type.label.copy(color = colors.textSecondary),
                    textAlign = TextAlign.Center,
                    modifier = Modifier.width(360.dp),
                )
            }
            TvAddonActionButton(label = stringResource(R.string.addon_action_done), onClick = onDismiss, modifier = Modifier.width(200.dp))
        }
    }
}

/// A focusable TV action button local to this file (the one in TvAddonsScreen.kt is private there).
@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
internal fun TvAddonActionButton(label: String, onClick: () -> Unit, modifier: Modifier = Modifier) {
    val colors = VortXTheme.colors
    val fill = colors.glassFill(VortXGlass.sourceFillAlpha)
    Surface(
        onClick = onClick,
        modifier = modifier.vortxControlLift(VortXShapes.control),
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = fill,
            contentColor = colors.textPrimary,
            focusedContainerColor = fill,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = if (VortXTheme.reducedMotion) 1f else 1.03f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, VortXGlass.highlightBrush(.28f)), shape = VortXShapes.control),
            focusedBorder = Border(border = BorderStroke(2.dp, colors.accentBright), shape = VortXShapes.control),
        ),
    ) {
        Text(
            label,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 14.dp),
            style = VortXTheme.type.body,
            maxLines = 3,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
