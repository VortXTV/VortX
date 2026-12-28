package com.vortx.android.ui.screens

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.DragHandle
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.toMutableStateList
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.zIndex
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import com.vortx.android.R
import com.vortx.android.data.AddonAccountReadiness
import com.vortx.android.engine.AddonHealth
import com.vortx.android.engine.AddonHealthStore
import com.vortx.android.model.InstalledAddon
import com.vortx.android.party.WatchPartyToolbarIcon
import com.vortx.android.party.WatchPartyRoom
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.EmptyState
import com.vortx.android.ui.components.ErrorState
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.safeAddonHost
import com.vortx.android.ui.safeAddonName
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXAccents
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.AddonsViewModel
import com.vortx.android.ui.viewmodel.ADDON_ACCOUNT_SETUP_MESSAGE
import kotlin.math.roundToInt

/// Add-on management (DESIGN-SYSTEM.md §4 "Add-ons"): title + a short debrid explainer ->
/// install-by-URL form -> installed list as surface-card rows. Mirrors Apple `AddonsView`'s core
/// loop, plus two ported affordances: the per-profile on/off eye toggle per row (Apple
/// `AddonsView.swift:424` -> `toggleAddon`) and drag-reorder priority mode (Apple
/// `AddonsView.swift:476 .onMove` / `AddonReorderView`). QR pairing and the add-on catalog/store
/// browser remain separate parity work.
@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun AddonsScreen(
    viewModel: AddonsViewModel,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    onDiscover: () -> Unit = {},
    onInstallByQr: (Any) -> Unit = {},
    onOpenAccount: (() -> Unit)? = null,
    watchPartyRoom: WatchPartyRoom? = null,
) {
    val observed by viewModel.state.collectAsStateWithLifecycle()
    val viewer = viewModel.viewer.collectAsStateWithLifecycle().value
    val management by viewModel.routeManagement.collectAsStateWithLifecycle()
    val accountReadiness by viewModel.accountReadiness.collectAsStateWithLifecycle()
    val canManageAddons = accountReadiness == AddonAccountReadiness.Ready
    val current = viewModel.retains(viewer)
    val canEdit = canManageAddons && viewer?.canEdit == true && current
    val locks = com.vortx.android.ui.components.rememberLiveSourceLocks(viewer)
    val protectedSources = remember(management, locks) {
        management?.addons.orEmpty().filterTo(mutableSetOf(), locks::protectsSource)
    }
    val state = if (observed is UiState.Success) {
        management?.takeIf { current && it.viewerToken === viewer?.token }?.let { UiState.Success(it.addons) }
            ?: UiState.Loading
    } else observed
    val urlInput by viewModel.urlInput.collectAsStateWithLifecycle()
    val installing by viewModel.installing.collectAsStateWithLifecycle()
    val installMessage by viewModel.installMessage.collectAsStateWithLifecycle()
    val health by viewModel.health.collectAsStateWithLifecycle()
    val pendingUpdate by viewModel.pendingUpdate.collectAsStateWithLifecycle()
    val loadingManagement by viewModel.loadingManagement.collectAsStateWithLifecycle()
    val changingVisibility by viewModel.changingVisibility.collectAsStateWithLifecycle()
    val savingOrder by viewModel.savingOrder.collectAsStateWithLifecycle()
    val orderFailed by viewModel.orderFailed.collectAsStateWithLifecycle()
    val visibilityMessages by viewModel.visibilityMessages.collectAsStateWithLifecycle()
    val colors = VortXTheme.colors
    val context = LocalContext.current

    LaunchedEffect(viewModel) {
        viewModel.onScreenEntry()
    }

    // Change-URL sheet state (Apple `EditAddonURLView`): the add-on being edited, or null when closed.
    var changeUrlAddon by remember(viewer) { mutableStateOf<InstalledAddon?>(null) }
    if (canEdit) changeUrlAddon?.takeUnless { it in protectedSources }?.let { addon ->
        ChangeAddonUrlDialog(
            addon = addon,
            viewModel = viewModel,
            viewer = viewer,
            onDismiss = { changeUrlAddon = null },
        )
    }

    // Update-if-installed confirm (SRC-8, Apple `AddonsView` confirmationDialog): pasting a URL that is
    // already installed pops this instead of silently re-installing, so an accidental re-paste is a
    // deliberate refresh, and the success line reads "Updated." rather than "Installed.".
    if (canEdit && pendingUpdate != null) {
        AlertDialog(
            onDismissRequest = viewModel::cancelUpdate,
            title = { Text(stringResource(R.string.addon_update_confirm_title), style = VortXTheme.type.cardTitle) },
            text = { Text(stringResource(R.string.addon_update_confirm_message), style = VortXTheme.type.body) },
            confirmButton = {
                TextButton(onClick = { viewModel.confirmUpdate(viewer) }) {
                    Text(stringResource(R.string.addon_update_confirm_button), color = colors.accent)
                }
            },
            dismissButton = {
                TextButton(onClick = viewModel::cancelUpdate) {
                    Text(stringResource(R.string.addon_update_confirm_cancel), color = colors.textSecondary)
                }
            },
            containerColor = colors.control,
        )
    }

    // Reorder mode (the Android twin of Apple's separate `AddonReorderView` screen, kept in-place as
    // a mode toggle): the normal management list swaps for a drag list of the same add-ons.
    var reorderMode by remember(viewer) { mutableStateOf(false) }
    val installed = (state as? UiState.Success)?.data.orEmpty()
    LaunchedEffect(canManageAddons) {
        if (!canManageAddons) {
            changeUrlAddon = null
            reorderMode = false
            viewModel.cancelUpdate()
        }
    }

    Column(modifier = modifier.fillMaxSize()) {
        TopAppBar(
            title = {
                Text(stringResource(if (reorderMode) R.string.addon_reorder_title else R.string.addons_title), style = VortXTheme.type.screenTitle,
                    modifier = Modifier.semantics { heading() },
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
            },
            navigationIcon = {
                IconButton(onClick = { if (reorderMode) reorderMode = false else onBack() }) {
                    NavigationBackIcon(contentDescription = stringResource(R.string.addon_back))
                }
            },
            actions = {
                WatchPartyToolbarIcon(watchPartyRoom)
                // Reorder needs at least two add-ons to mean anything (same practical gate as
                // Apple's Reorder entry point). Each drop applies immediately, so "Done" just exits.
                if (canManageAddons && protectedSources.isEmpty() && installed.size > 1) {
                    TextButton(onClick = { reorderMode = !reorderMode }) {
                        Text(stringResource(if (reorderMode) R.string.addon_action_done else R.string.addon_reorder), color = colors.accent, style = VortXTheme.type.label)
                    }
                }
            },
        )
        if (current && orderFailed) {
            Text(stringResource(R.string.addon_order_failed), color = colors.textPrimary, style = VortXTheme.type.body)
        }
        val rendered = management
        if (canManageAddons && protectedSources.isEmpty() && current && reorderMode && rendered != null && state is UiState.Success) {
            // A registry refresh retires any gesture still holding the previous order.
            key(rendered) {
                AddonReorderList(
                    addons = installed,
                    enabled = !savingOrder && changingVisibility == null,
                    onApply = { viewModel.applyOrder(it, viewer, rendered) },
                    modifier = Modifier.fillMaxSize(),
                )
            }
            return@Column
        }
        LazyColumn(
            contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            modifier = Modifier.fillMaxSize(),
        ) {
            if (!canManageAddons) {
                item {
                    if (accountReadiness == AddonAccountReadiness.Checking) {
                        EmptyState("Checking your VortX account…")
                    } else {
                        SurfaceCard(modifier = Modifier.fillMaxWidth()) {
                            Column(
                                modifier = Modifier.padding(VortXTheme.spacing.md),
                                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                            ) {
                                Text(ADDON_ACCOUNT_SETUP_MESSAGE, style = VortXTheme.type.body)
                                onOpenAccount?.let {
                                    Chip(label = "Open VortX Account", selected = true, onClick = it)
                                }
                            }
                        }
                    }
                }
                item { CommunityJsProviderCard() }
                return@LazyColumn
            }
            if (current && !canEdit) item {
                Text(stringResource(R.string.addon_shared_profile), style = VortXTheme.type.body)
            }
            if (canEdit) item {
                Text(
                    text = "Add-ons provide catalogs and sources: direct HTTPS links play instantly, " +
                        "while a debrid add-on unlocks cached torrents through your own debrid account " +
                        "(its key lives in the add-on's own configured manifest URL, not in VortX).",
                    style = VortXTheme.type.body.copy(color = colors.textSecondary),
                )
            }
            if (canEdit) item {
                SurfaceCard(modifier = Modifier.fillMaxWidth()) {
                    Column(
                        modifier = Modifier.padding(VortXTheme.spacing.md),
                        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                    ) {
                        Text("Install an add-on", style = VortXTheme.type.cardTitle, modifier = Modifier.semantics { heading() })
                        OutlinedTextField(
                            value = urlInput,
                            onValueChange = { viewModel.onUrlChange(it, viewer) },
                            visualTransformation = PasswordVisualTransformation(),
                            label = { Text(stringResource(R.string.addon_manifest_label)) },
                            placeholder = { Text("https://…/manifest.json", style = VortXTheme.type.body) },
                            singleLine = true,
                            colors = OutlinedTextFieldDefaults.colors(
                                focusedBorderColor = colors.accent,
                                unfocusedBorderColor = colors.hairline,
                                cursorColor = colors.accent,
                            ),
                            modifier = Modifier.fillMaxWidth(),
                        )
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                            Chip(
                                label = stringResource(if (installing) R.string.addon_installing else R.string.addon_install),
                                selected = true,
                                enabled = !installing && urlInput.isNotBlank(),
                                onClick = { viewModel.install(viewer) },
                            )
                            // Install by QR: pair a phone once, then paste as many add-on URLs there as you
                            // like and install each here. Handy without a keyboard, offered on every platform
                            // (Apple `AddonsView` "Install by QR").
                            val qrToken = viewer?.token
                            if (qrToken != null) Chip(
                                label = stringResource(R.string.addon_install_by_qr),
                                selected = false,
                                leadingIcon = VortXIcons.qrCode,
                                onClick = { if (viewModel.retains(viewer)) onInstallByQr(qrToken) },
                            )
                        }
                        installMessage?.let { (message, failed) ->
                            Text(
                                text = message,
                                style = VortXTheme.type.label.copy(color = if (failed) colors.danger else colors.textSecondary),
                            )
                        }
                    }
                }
            }
            item {
                // Discover add-ons: browse the community collection and install with one tap (Apple
                // `AddonsView.discoverLink` -> `AddonStoreView`).
                SurfaceCard(modifier = Modifier.fillMaxWidth()) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable(onClick = onDiscover)
                            .padding(VortXTheme.spacing.md),
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(VortXIcons.discover, contentDescription = null, tint = colors.accent)
                        Text("Discover add-ons", style = VortXTheme.type.cardTitle, modifier = Modifier.weight(1f))
                        Icon(VortXIcons.chevronRight, contentDescription = null, tint = colors.textTertiary)
                    }
                }
            }
            item { CommunityJsProviderCard() }
            if (installed.isNotEmpty()) {
                item {
                    Row(modifier = Modifier.fillMaxWidth()) {
                        Chip(
                            label = stringResource(R.string.addon_health_recheck),
                            selected = false,
                            onClick = viewModel::recheckHealth,
                            modifier = Modifier.focusable(),
                        )
                    }
                }
            }
            when (val s = state) {
                is UiState.Loading -> item { EmptyState("Loading your add-ons…") }
                is UiState.Error -> item { ErrorState(s.message, onRetry = { viewModel.load() }) }
                is UiState.Success -> {
                    if (s.data.isEmpty()) {
                        item { EmptyState(if (canEdit) "No add-ons yet. Paste a manifest URL above to install one."
                            else stringResource(R.string.addon_health_empty)) }
                    } else {
                        items(s.data, key = { it.presentationKey }) { addon ->
                            if (addon in protectedSources) {
                                Text(stringResource(R.string.live_lock_source_hidden), style = VortXTheme.type.body)
                                return@items
                            }
                            AddonRow(
                                addon = addon,
                                health = health[AddonHealthStore.normalizeUrl(addon.transportUrl)] ?: AddonHealth.Unknown,
                                canEdit = canEdit,
                                onToggle = { viewModel.toggleAddon(addon, viewer) },
                                onRemove = { viewModel.remove(addon, viewer) },
                                onConfigure = {
                                    viewer != null && viewModel.retains(viewer) && viewer.canEdit &&
                                        viewModel.accountReadiness.value == AddonAccountReadiness.Ready &&
                                        viewModel.state.value is UiState.Success &&
                                        viewModel.routeManagement.value === rendered &&
                                        locks.withConfiguration(rendered, addon) {
                                            addon.configureUrl?.let { openAddonPage(context, it) } == true
                                        }
                                },
                                onChangeUrl = { if (viewModel.retains(viewer)) changeUrlAddon = addon },
                                visibilityBusy = loadingManagement || changingVisibility != null,
                                visibilityChanging = changingVisibility == addon.transportUrl,
                                visibilityMessage = visibilityMessages[addon.transportUrl],
                            )
                            if (canManageAddons) AddonSearchAction(viewModel, addon, tv = false)
                            if (canManageAddons) AddonUsenetRouteAction(viewModel, addon, tv = false)
                        }
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun AddonRow(
    addon: InstalledAddon,
    health: AddonHealth,
    canEdit: Boolean,
    onToggle: () -> Unit,
    onRemove: () -> Unit,
    onConfigure: () -> Boolean,
    onChangeUrl: () -> Unit,
    visibilityBusy: Boolean,
    visibilityChanging: Boolean,
    visibilityMessage: String?,
) {
    val colors = VortXTheme.colors
    val name = safeAddonName(addon.name, addon.transportUrl) ?: stringResource(R.string.addon_unnamed)
    var openFailed by remember(addon, canEdit) { mutableStateOf(false) }
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        // Info row + a separate actions row (mirrors Apple `AddonsView.addonRow`): the fixed-size action
        // chips never steal width from the name/detail column, so a narrow phone wraps them instead of
        // clipping Remove off the edge.
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
                // Info block dims when the add-on is turned OFF for this profile, so the state reads at
                // a glance even before the eye icon does.
                Box(
                    modifier = Modifier
                        .size(48.dp)
                        .alpha(if (addon.isDisabled) 0.45f else 1f),
                    contentAlignment = Alignment.Center,
                ) {
                    if (addon.logo.isNullOrBlank()) {
                        Icon(VortXIcons.addon, contentDescription = null, tint = colors.accent)
                    } else {
                        AsyncImage(
                            model = addon.logo,
                            contentDescription = null,
                            modifier = Modifier.fillMaxSize(),
                        )
                    }
                }
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Text(name, style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Text(
                        text = listOfNotNull(
                            if (addon.isDisabled) stringResource(R.string.addon_state_off) else null,
                            addon.capabilities,
                            safeAddonHost(addon.transportUrl),
                        ).joinToString(" · "),
                        style = VortXTheme.type.label.copy(color = colors.textSecondary),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    AddonHealthIndicator(health)
                }
            }
            // Actions wrap (Apple `addonActionChips`): Configure shows for any configurable add-on; the
            // Change-URL / eye / Remove trio is gated on !isProtected (protected defaults are not editable),
            // except that a protected add-on switched off elsewhere always keeps its eye to come back on.
            FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                if (canEdit && addon.isConfigurable) {
                    val action = stringResource(R.string.addon_configure)
                    val description = stringResource(R.string.addon_action_named, action, name)
                    Chip(
                        label = action,
                        modifier = Modifier.semantics { contentDescription = description },
                        selected = false,
                        leadingIcon = VortXIcons.sources,
                        onClick = { openFailed = !onConfigure() },
                    )
                }
                if (canEdit && !addon.isProtected && !addon.isOfficial) {
                    val action = stringResource(R.string.addon_change_url)
                    val description = stringResource(R.string.addon_action_named, action, name)
                    Chip(
                        label = action,
                        modifier = Modifier.semantics { contentDescription = description },
                        selected = false,
                        leadingIcon = VortXIcons.link,
                        onClick = onChangeUrl,
                    )
                }
                // Per-profile on/off (local overlay). Distinct from Remove, which uninstalls account-wide;
                // the same eye / eye-slash pair as Apple `AddonsView.visibilityToggle`.
                if (!addon.isProtected || addon.isDisabled) {
                    IconButton(onClick = onToggle, enabled = !visibilityBusy) {
                        if (visibilityChanging) CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                        else Icon(
                            imageVector = if (addon.isDisabled) Icons.Filled.VisibilityOff else Icons.Filled.Visibility,
                            contentDescription = stringResource(if (addon.isDisabled) R.string.addon_turn_on_label
                                else R.string.addon_turn_off_label, name),
                            tint = if (addon.isDisabled) colors.textTertiary else colors.accent,
                        )
                    }
                }
                if (canEdit && !addon.isProtected) {
                    IconButton(onClick = onRemove) {
                        Icon(VortXIcons.delete, contentDescription = stringResource(R.string.addon_remove_label, name), tint = colors.danger)
                    }
                }
            }
            if (openFailed) Text(
                stringResource(R.string.addon_configure_failed),
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                style = VortXTheme.type.label.copy(color = colors.textPrimary),
            )
            visibilityMessage?.let {
                Text(it, style = VortXTheme.type.label.copy(color = colors.danger))
            }
        }
    }
}

/// The Change-URL sheet (Apple `EditAddonURLView`): replace an installed add-on's manifest URL, for
/// example after reconfiguring it. The ViewModel installs the new URL first, then drops the old without
/// tombstoning; on success this dismisses, on failure it shows the error inline.
@Composable
private fun ChangeAddonUrlDialog(
    addon: InstalledAddon,
    viewModel: AddonsViewModel,
    viewer: com.vortx.android.data.AddonViewer?,
    onDismiss: () -> Unit,
) {
    val colors = VortXTheme.colors
    val changing by viewModel.changingUrl.collectAsStateWithLifecycle()
    val message by viewModel.changeUrlMessage.collectAsStateWithLifecycle()
    val doneToken by viewModel.changeUrlDone.collectAsStateWithLifecycle()
    var url by remember { mutableStateOf(addon.transportUrl) }
    var submittedToken by remember { mutableStateOf(doneToken) }

    LaunchedEffect(addon.presentationKey) { viewModel.onChangeUrlOpen() }
    // A successful swap bumps changeUrlDone; close the sheet once when that happens.
    LaunchedEffect(doneToken) {
        if (doneToken != submittedToken) {
            submittedToken = doneToken
            onDismiss()
        }
    }

    AlertDialog(
        onDismissRequest = { if (!changing) onDismiss() },
        title = { Text("Update add-on", style = VortXTheme.type.cardTitle) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Text(safeAddonName(addon.name, addon.transportUrl) ?: stringResource(R.string.addon_unnamed),
                    style = VortXTheme.type.label.copy(color = colors.textSecondary))
                Text(
                    "Keep the current URL to refresh this add-on's latest manifest, or paste a new URL " +
                        "after reconfiguring it. Your existing add-on stays until the update confirms.",
                    style = VortXTheme.type.label.copy(color = colors.textSecondary),
                )
                OutlinedTextField(
                    value = url,
                    onValueChange = { url = it },
                    label = { Text(stringResource(R.string.addon_manifest_label)) },
                    visualTransformation = PasswordVisualTransformation(),
                    placeholder = { Text("https://…/manifest.json", style = VortXTheme.type.body) },
                    singleLine = true,
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedBorderColor = colors.accent,
                        unfocusedBorderColor = colors.hairline,
                        cursorColor = colors.accent,
                    ),
                    modifier = Modifier.fillMaxWidth(),
                )
                message?.let { (text, failed) ->
                    if (failed) Text(text, style = VortXTheme.type.label.copy(color = colors.danger))
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = { viewModel.changeAddonUrl(addon, url, viewer) },
                enabled = !changing && url.isNotBlank(),
            ) {
                Text(if (changing) "Updating…" else if (url.trim() == addon.transportUrl) "Refresh manifest" else "Update URL", color = colors.accent)
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, enabled = !changing) {
                Text("Cancel", color = colors.textSecondary)
            }
        },
        containerColor = colors.control,
    )
}

@Composable
internal fun AddonHealthIndicator(health: AddonHealth) {
    val colors = VortXTheme.colors
    val label = when (health) {
        AddonHealth.Unknown -> stringResource(R.string.addon_health_not_checked)
        AddonHealth.Checking -> stringResource(R.string.addon_health_checking)
        is AddonHealth.Online -> stringResource(R.string.addon_health_online_ms, health.latencyMillis)
        is AddonHealth.Slow -> stringResource(R.string.addon_health_slow_ms, health.latencyMillis)
        AddonHealth.Unreachable -> stringResource(R.string.addon_health_unreachable)
    }
    val color = when (health) {
        AddonHealth.Unknown, AddonHealth.Checking -> colors.textTertiary
        is AddonHealth.Online -> VortXAccents.forest.base
        is AddonHealth.Slow -> VortXAccents.gold.base
        AddonHealth.Unreachable -> colors.danger
    }
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Box(modifier = Modifier.size(8.dp).background(color, CircleShape))
        Text(label, style = VortXTheme.type.label.copy(color = colors.textSecondary))
    }
}

/// The drag-reorder list (Apple `AddonReorderView`, AddonsView.swift:449-501): fixed-height rows,
/// drag by the trailing handle; crossing half a row height swaps, and releasing applies the order
/// immediately (each drop persists, like Apple's `.onMove` writing `applyInAppAddonOrder` per drop).
/// Fixed-height rows keep the swap math exact with no per-row measurement bookkeeping; add-on lists
/// are small (tens of rows), so a plain scrollable Column beats lazy-list drag complexity.
@Composable
private fun AddonReorderList(
    addons: List<InstalledAddon>,
    enabled: Boolean,
    onApply: (List<String>) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = VortXTheme.colors
    // Local working order, re-seeded whenever the applied list itself changes shape/order (the
    // post-apply reload echoes back the order just dropped, so the re-seed is visually a no-op).
    val order = remember(addons.map { it.presentationKey }) { addons.toMutableStateList() }
    var draggingUrl by remember { mutableStateOf<String?>(null) }
    var dragOffset by remember { mutableStateOf(0f) }
    val height = REORDER_ROW_HEIGHT_DP.dp * LocalDensity.current.fontScale.coerceAtLeast(1f)
    val rowHeightPx = with(LocalDensity.current) { (height + REORDER_ROW_GAP_DP.dp).toPx() }
    val up = stringResource(R.string.addon_move_up)
    val down = stringResource(R.string.addon_move_down)

    Column(
        modifier = modifier
            .verticalScroll(rememberScrollState())
            .padding(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.md),
        verticalArrangement = Arrangement.spacedBy(REORDER_ROW_GAP_DP.dp),
    ) {
        Text(
            text = "Drag to set your add-on priority: the first add-on's catalogs and sources come first.",
            style = VortXTheme.type.body.copy(color = colors.textSecondary),
            modifier = Modifier.padding(bottom = VortXTheme.spacing.sm),
        )
        order.forEach { addon ->
            key(addon.presentationKey) {
                val name = safeAddonName(addon.name, addon.transportUrl) ?: stringResource(R.string.addon_unnamed)
                val dragging = draggingUrl == addon.transportUrl
                fun move(delta: Int): Boolean {
                    val from = order.indexOf(addon)
                    val to = from + delta
                    if (!enabled || draggingUrl != null || from < 0 || to !in order.indices) return false
                    order.add(to, order.removeAt(from))
                    onApply(order.map { it.transportUrl })
                    return true
                }
                SurfaceCard(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(height)
                        .semantics(mergeDescendants = true) {
                            if (enabled) customActions = buildList {
                                if (addon != order.first()) add(CustomAccessibilityAction(up) { move(-1) })
                                if (addon != order.last()) add(CustomAccessibilityAction(down) { move(1) })
                            }
                        }
                        .zIndex(if (dragging) 1f else 0f)
                        .graphicsLayer { translationY = if (dragging) dragOffset else 0f },
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(horizontal = VortXTheme.spacing.md),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                    ) {
                        Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(name, style = VortXTheme.type.cardTitle, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(
                                text = safeAddonHost(addon.transportUrl).orEmpty(),
                                style = VortXTheme.type.label.copy(color = colors.textTertiary),
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        Icon(
                            imageVector = Icons.Filled.DragHandle,
                            contentDescription = stringResource(R.string.addon_reorder_label, name),
                            tint = colors.textTertiary,
                            // The HANDLE owns the drag (immediate, no long-press), so the rest of the
                            // row stays free for the Column's scroll gesture.
                            modifier = Modifier.pointerInput(addon.presentationKey, enabled) {
                                if (!enabled) return@pointerInput
                                detectDragGestures(
                                    onDragStart = {
                                        draggingUrl = addon.transportUrl
                                        dragOffset = 0f
                                    },
                                    onDrag = { change, amount ->
                                        change.consume()
                                        dragOffset += amount.y
                                        // Row identity by URL, not captured index: swaps move this
                                        // composable, so the live index must be re-derived per event.
                                        val from = order.indexOfFirst { it.transportUrl == addon.transportUrl }
                                        if (from < 0) return@detectDragGestures
                                        val target = (from + (dragOffset / rowHeightPx).roundToInt())
                                            .coerceIn(0, order.lastIndex)
                                        if (target != from) {
                                            order.add(target, order.removeAt(from))
                                            // Keep the dragged row visually under the finger after
                                            // the list shifted beneath it.
                                            dragOffset -= (target - from) * rowHeightPx
                                        }
                                    },
                                    onDragEnd = {
                                        draggingUrl = null
                                        dragOffset = 0f
                                        onApply(order.map { it.transportUrl })
                                    },
                                    onDragCancel = {
                                        draggingUrl = null
                                        dragOffset = 0f
                                    },
                                )
                            },
                        )
                    }
                }
            }
        }
    }
}

/// Reorder row geometry (fixed so the drag's swap threshold is exact).
private const val REORDER_ROW_HEIGHT_DP = 64
private const val REORDER_ROW_GAP_DP = 10
