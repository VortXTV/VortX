package com.vortx.android.ui.tv

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.R
import com.vortx.android.data.AddonAccountReadiness
import com.vortx.android.engine.AddonHealth
import com.vortx.android.engine.AddonHealthStore
import com.vortx.android.model.InstalledAddon
import com.vortx.android.ui.UiState
import com.vortx.android.ui.safeAddonHost
import com.vortx.android.ui.safeAddonName
import com.vortx.android.ui.screens.AddonHealthIndicator
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassFill
import com.vortx.android.ui.theme.vortxControlLift
import com.vortx.android.ui.viewmodel.AddonsViewModel
import com.vortx.android.ui.viewmodel.ADDON_ACCOUNT_SETUP_MESSAGE

internal enum class TvAddonsFocusEvent {
    SCREEN_ENTRY,
    BACK_TO_SETTINGS,
}

internal enum class TvAddonsFocusTarget {
    BACK,
    SETTINGS_ADDONS,
}

internal fun tvAddonsFocusTarget(event: TvAddonsFocusEvent): TvAddonsFocusTarget = when (event) {
    TvAddonsFocusEvent.SCREEN_ENTRY -> TvAddonsFocusTarget.BACK
    TvAddonsFocusEvent.BACK_TO_SETTINGS -> TvAddonsFocusTarget.SETTINGS_ADDONS
}

internal enum class TvAddonMoveDirection(val delta: Int) { UP(-1), DOWN(1) }

internal data class TvAddonMoveResult(
    val order: List<String>,
    val focusDirection: TvAddonMoveDirection,
)

/** Pure one-step priority move. Keys are transport URLs so identity survives list movement. */
internal fun tvAddonMove(
    currentUrls: List<String>,
    transportUrl: String,
    direction: TvAddonMoveDirection,
): TvAddonMoveResult? {
    val from = currentUrls.indexOf(transportUrl)
    val to = from + direction.delta
    if (from < 0 || to !in currentUrls.indices) return null
    val next = currentUrls.toMutableList().apply { add(to, removeAt(from)) }
    val focusDirection = when {
        direction == TvAddonMoveDirection.UP && to == 0 -> TvAddonMoveDirection.DOWN
        direction == TvAddonMoveDirection.DOWN && to == next.lastIndex -> TvAddonMoveDirection.UP
        else -> direction
    }
    return TvAddonMoveResult(next, focusDirection)
}

/** TV add-on status surface. Network ownership stays in the shared [AddonsViewModel]. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun TvAddonsScreen(
    viewModel: AddonsViewModel,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    onDiscover: () -> Unit = {},
    onInstallByQr: (Any) -> Unit = {},
    onOpenAccount: (() -> Unit)? = null,
) {
    val observed by viewModel.state.collectAsStateWithLifecycle()
    val viewer = viewModel.viewer.collectAsStateWithLifecycle().value
    val management by viewModel.routeManagement.collectAsStateWithLifecycle()
    val accountReadiness by viewModel.accountReadiness.collectAsStateWithLifecycle()
    val canManageAddons = accountReadiness == AddonAccountReadiness.Ready
    val viewerCurrent = viewModel.retains(viewer)
    val canEdit = canManageAddons && viewer?.canEdit == true && viewerCurrent
    val locks = com.vortx.android.ui.components.rememberLiveSourceLocks(viewer)
    val protectedSources = remember(management, locks) {
        management?.addons.orEmpty().filterTo(mutableSetOf(), locks::protectsSource)
    }
    val state = if (observed is UiState.Success) {
        management?.takeIf { viewerCurrent && it.viewerToken === viewer?.token }?.let { UiState.Success(it.addons) }
            ?: UiState.Loading
    } else observed
    val health by viewModel.health.collectAsStateWithLifecycle()
    val installed = (state as? UiState.Success)?.data.orEmpty()
    val latestInstalled by rememberUpdatedState(installed)
    val latestManagement by rememberUpdatedState(management)
    val savingOrder by viewModel.savingOrder.collectAsStateWithLifecycle()
    val orderFailed by viewModel.orderFailed.collectAsStateWithLifecycle()
    val changingVisibility by viewModel.changingVisibility.collectAsStateWithLifecycle()
    val backFocus = remember { FocusRequester() }
    var moveFocus by remember(viewer) { mutableStateOf<TvAddonMoveFocus?>(null) }
    var moveFocusSequence by remember { mutableStateOf(0) }
    var pendingMove by remember(viewer) { mutableStateOf<Pair<List<String>, TvAddonMoveFocus>?>(null) }

    LaunchedEffect(management, savingOrder, orderFailed, pendingMove) {
        val (target, focus) = pendingMove ?: return@LaunchedEffect
        if (savingOrder || management == null) return@LaunchedEffect
        pendingMove = null
        if (!orderFailed && viewerCurrent && installed.map(InstalledAddon::presentationKey) == target) {
            moveFocusSequence += 1
            moveFocus = focus
        }
    }

    fun moveAddon(addon: InstalledAddon, direction: TvAddonMoveDirection) {
        val transportUrl = addon.transportUrl
        // Re-read the latest observed set on every press: a stale row callback must not resurrect an
        // add-on removed since composition, and newly installed rows participate in the move order.
        val latestUrls = latestInstalled.map(InstalledAddon::transportUrl)
        val result = tvAddonMove(latestUrls, transportUrl, direction) ?: return
        val keys = latestInstalled.associate { it.transportUrl to it.presentationKey }
        val target = result.order.map { keys[it] ?: return }
        if (viewModel.applyOrder(result.order, viewer, latestManagement)) {
            moveFocus = null
            pendingMove = target to TvAddonMoveFocus(addon.presentationKey, result.focusDirection)
        }
    }

    // Keep configuration available by QR on televisions without a browser.
    val rendered = management
    var configureAddon by remember(viewer, rendered, locks) { mutableStateOf<InstalledAddon?>(null) }
    fun configure(addon: InstalledAddon, action: () -> Boolean) =
        viewer != null && viewModel.retains(viewer) && viewer.canEdit &&
            viewModel.accountReadiness.value == AddonAccountReadiness.Ready &&
            viewModel.state.value is UiState.Success &&
            viewModel.routeManagement.value === rendered &&
            locks.withConfiguration(rendered, addon, action)
    if (canEdit) configureAddon?.takeIf { configure(it) { true } }?.let { addon ->
        TvAddonConfigureDialog(addon = addon, onDismiss = { configureAddon = null }) { open ->
            configureAddon === addon && configure(addon, open)
        }
    }
    var showCommunityProviders by remember { mutableStateOf(false) }
    if (showCommunityProviders) {
        TvCommunityJsDialog(onDismiss = { showCommunityProviders = false })
    }

    LaunchedEffect(viewModel) {
        viewModel.onScreenEntry()
    }
    LaunchedEffect(canManageAddons) {
        if (!canManageAddons) {
            configureAddon = null
            moveFocus = null
        }
    }

    LazyColumn(
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(TvDimens.edge),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
    ) {
        item {
            TvAddonAction(
                label = stringResource(R.string.addon_back),
                onClick = onBack,
                focusRequester = backFocus,
                modifier = Modifier.width(180.dp),
            )
        }
        item {
            Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                Text(stringResource(R.string.addons_title), style = VortXTheme.type.screenTitle, modifier = Modifier.semantics { heading() })
                Text(
                    stringResource(R.string.addon_health_tv_description),
                    style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                )
            }
        }
        if (!canManageAddons) {
            item {
                Text(
                    if (accountReadiness == AddonAccountReadiness.Checking) "Checking your VortX account…"
                    else ADDON_ACCOUNT_SETUP_MESSAGE,
                    style = VortXTheme.type.body,
                )
            }
            if (accountReadiness == AddonAccountReadiness.SetupRequired && onOpenAccount != null) {
                item { TvAddonAction(label = "Open VortX Account", onClick = onOpenAccount) }
            }
        }
        if (viewerCurrent && orderFailed) item {
            Text(stringResource(R.string.addon_order_failed), style = VortXTheme.type.body)
        }
        if (canManageAddons && viewerCurrent && !canEdit) item {
            Text(stringResource(R.string.addon_shared_profile), style = VortXTheme.type.body)
        }
        item {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                val qrToken = viewer?.token
                if (canEdit && qrToken != null) {
                    TvAddonAction(
                        label = stringResource(R.string.addon_install_by_qr),
                        onClick = { if (viewModel.retains(viewer)) onInstallByQr(qrToken) },
                        modifier = Modifier.width(260.dp),
                    )
                }
                if (canManageAddons) {
                    TvAddonAction(
                        label = stringResource(R.string.addon_discover),
                        onClick = onDiscover,
                        modifier = Modifier.width(260.dp),
                    )
                }
                TvAddonAction(
                    label = "Community JS providers",
                    onClick = { showCommunityProviders = true },
                    modifier = Modifier.width(260.dp),
                )
            }
        }
        if (!canManageAddons) return@LazyColumn
        if (installed.isNotEmpty()) {
            item {
                TvAddonAction(
                    label = stringResource(R.string.addon_health_recheck),
                    onClick = viewModel::recheckHealth,
                    modifier = Modifier.width(240.dp),
                )
            }
        }
        when (val current = state) {
            UiState.Loading -> item {
                Text(stringResource(R.string.addon_health_loading), style = VortXTheme.type.body)
            }
            is UiState.Error -> item {
                TvAddonAction(
                    label = stringResource(R.string.addon_health_try_again, current.message),
                    onClick = viewModel::load,
                )
            }
            is UiState.Success -> {
                if (current.data.isEmpty()) {
                    item { Text(stringResource(R.string.addon_health_empty), style = VortXTheme.type.body) }
                } else {
                    items(current.data, key = InstalledAddon::presentationKey) { addon ->
                        if (addon in protectedSources) {
                            Text(stringResource(R.string.live_lock_source_hidden), style = VortXTheme.type.body)
                            return@items
                        }
                        TvAddonRow(
                            addon = addon,
                            health = health[AddonHealthStore.normalizeUrl(addon.transportUrl)]
                                ?: AddonHealth.Unknown,
                            // A protected add-on switched off elsewhere can always be switched back on.
                            onClick = { if (!addon.isProtected || addon.isDisabled) viewModel.toggleAddon(addon, viewer) },
                            onConfigure = if (canEdit && addon.isConfigurable) {
                                { configure(addon) { configureAddon = addon; true } }
                            } else {
                                null
                            },
                            onMoveUp = { moveAddon(addon, TvAddonMoveDirection.UP) },
                            onMoveDown = { moveAddon(addon, TvAddonMoveDirection.DOWN) },
                            canMoveUp = protectedSources.isEmpty() && !savingOrder && changingVisibility == null && current.data.indexOfFirst { it.transportUrl == addon.transportUrl } > 0,
                            canMoveDown = protectedSources.isEmpty() && !savingOrder && changingVisibility == null && current.data.indexOfFirst { it.transportUrl == addon.transportUrl } < current.data.lastIndex,
                            moveFocus = moveFocus,
                            moveFocusSequence = moveFocusSequence,
                        )
                        if (canManageAddons) com.vortx.android.ui.screens.AddonSearchAction(viewModel, addon, tv = true)
                        if (canManageAddons) com.vortx.android.ui.screens.AddonUsenetRouteAction(viewModel, addon, tv = true)
                    }
                }
            }
        }
    }

    LaunchedEffect(Unit) {
        if (tvAddonsFocusTarget(TvAddonsFocusEvent.SCREEN_ENTRY) == TvAddonsFocusTarget.BACK) {
            var focused = false
            repeat(3) {
                if (!focused) {
                    focused = runCatching { backFocus.requestFocus() }.getOrDefault(false)
                    if (!focused) withFrameNanos { }
                }
            }
        }
    }
}

private data class TvAddonMoveFocus(
    val presentationKey: String,
    val direction: TvAddonMoveDirection,
)

@OptIn(ExperimentalTvMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
private fun TvAddonRow(
    addon: InstalledAddon,
    health: AddonHealth,
    onClick: () -> Unit,
    onConfigure: (() -> Unit)? = null,
    onMoveUp: () -> Unit,
    onMoveDown: () -> Unit,
    canMoveUp: Boolean,
    canMoveDown: Boolean,
    moveFocus: TvAddonMoveFocus?,
    moveFocusSequence: Int,
) {
    val colors = VortXTheme.colors
    val fill = colors.glassFill(VortXGlass.sourceFillAlpha)
    val name = safeAddonName(addon.name, addon.transportUrl) ?: stringResource(R.string.addon_unnamed)
    val upFocus = remember(addon.presentationKey) { FocusRequester() }
    val downFocus = remember(addon.presentationKey) { FocusRequester() }
    LaunchedEffect(moveFocusSequence, moveFocus) {
        if (moveFocus?.presentationKey == addon.presentationKey) {
            withFrameNanos { }
            runCatching {
                when (moveFocus.direction) {
                    TvAddonMoveDirection.UP -> upFocus.requestFocus()
                    TvAddonMoveDirection.DOWN -> downFocus.requestFocus()
                }
            }
        }
    }
    Column(
        modifier = Modifier.fillMaxWidth().focusGroup(),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        Surface(
            onClick = onClick,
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
                focusedBorder = Border(
                    border = BorderStroke(2.dp, colors.accentBright),
                    shape = VortXShapes.control,
                ),
            ),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 16.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                ) {
                    Text(
                        name,
                        style = VortXTheme.type.cardTitle,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        listOfNotNull(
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
                Spacer(Modifier.width(VortXTheme.spacing.md))
                Text(
                    when {
                        addon.isProtected -> stringResource(R.string.addon_health_managed)
                        addon.isDisabled -> stringResource(R.string.addon_health_turn_on)
                        else -> stringResource(R.string.addon_health_turn_off)
                    },
                    modifier = Modifier.weight(.55f, fill = false),
                    style = VortXTheme.type.label.copy(
                        color = colors.textSecondary,
                        fontWeight = FontWeight.Medium,
                    ),
                )
            }
        }
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            if (onConfigure != null) {
                TvAddonAction(
                    label = stringResource(R.string.addon_configure),
                    onClick = onConfigure,
                    subject = name,
                )
            }
            TvAddonAction(
                label = stringResource(R.string.addon_move_up),
                onClick = onMoveUp,
                subject = name,
                focusRequester = upFocus,
                enabled = canMoveUp,
            )
            TvAddonAction(
                label = stringResource(R.string.addon_move_down),
                onClick = onMoveDown,
                subject = name,
                focusRequester = downFocus,
                enabled = canMoveDown,
            )
        }
    }
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun TvAddonAction(
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    focusRequester: FocusRequester? = null,
    enabled: Boolean = true,
    subject: String? = null,
) {
    val description = subject?.let { stringResource(R.string.addon_action_named, label, it) }
    val colors = VortXTheme.colors
    val fill = colors.glassFill(VortXGlass.sourceFillAlpha)
    Surface(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.then(if (description != null) Modifier.semantics { contentDescription = description } else Modifier)
            .vortxControlLift(VortXShapes.control).then(
            if (focusRequester == null) Modifier else Modifier.focusRequester(focusRequester),
        ),
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(
            containerColor = fill,
            contentColor = if (enabled) colors.textPrimary else colors.textTertiary,
            focusedContainerColor = fill,
            focusedContentColor = colors.textPrimary,
            disabledContainerColor = colors.control,
            disabledContentColor = colors.textTertiary,
        ),
        scale = ClickableSurfaceDefaults.scale(focusedScale = if (VortXTheme.reducedMotion) 1f else 1.03f),
        border = ClickableSurfaceDefaults.border(
            border = Border(BorderStroke(1.dp, VortXGlass.highlightBrush(.28f)), shape = VortXShapes.control),
            focusedBorder = Border(
                border = BorderStroke(2.dp, colors.accentBright),
                shape = VortXShapes.control,
            ),
        ),
    ) {
        Text(
            label,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 14.dp),
            style = VortXTheme.type.body.copy(fontWeight = FontWeight.SemiBold),
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
