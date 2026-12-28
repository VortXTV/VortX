package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.IconButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import coil3.compose.AsyncImage
import com.vortx.android.R
import com.vortx.android.engine.AddonHealth
import com.vortx.android.engine.AddonHealthStore
import com.vortx.android.model.StoreAddon
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.EmptyState
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.safeAddonName
import com.vortx.android.ui.storeRowKey
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.AddonStoreViewModel

/// Discover add-ons: a browsable, searchable store over the official community collection (Apple
/// `AddonStoreView`). One-tap Install goes through the engine, so an installed add-on syncs to the account
/// and the official apps exactly like a pasted manifest URL; each row carries a live reachability badge.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AddonStoreScreen(viewModel: AddonStoreViewModel, onBack: () -> Unit, modifier: Modifier = Modifier) {
    val viewer = viewModel.viewer.collectAsStateWithLifecycle().value
    val state by viewModel.state.collectAsStateWithLifecycle()
    val query by viewModel.query.collectAsStateWithLifecycle()
    val filtered by viewModel.filtered.collectAsStateWithLifecycle()
    val installed by viewModel.installed.collectAsStateWithLifecycle()
    val installing by viewModel.installing.collectAsStateWithLifecycle()
    val health by viewModel.health.collectAsStateWithLifecycle()
    val colors = VortXTheme.colors

    Column(modifier = modifier.fillMaxSize()) {
        TopAppBar(
            title = { Text(stringResource(R.string.addon_discover), style = VortXTheme.type.screenTitle,
                modifier = Modifier.semantics { heading() }, maxLines = 2, overflow = TextOverflow.Ellipsis) },
            navigationIcon = {
                IconButton(onClick = onBack) { NavigationBackIcon(contentDescription = stringResource(R.string.addon_back)) }
            },
        )
        LazyColumn(
            contentPadding = PaddingValues(horizontal = VortXTheme.spacing.edge, vertical = VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            modifier = Modifier.fillMaxSize(),
        ) {
            item {
                Text(
                    text = if (viewer?.canEdit != true) "Browse community add-ons and their current status."
                    else "Browse the community add-on collection and install with one tap. Each shows " +
                        "whether it is reachable right now. Installed add-ons sync to your account and the " +
                        "official apps.",
                    style = VortXTheme.type.body.copy(color = colors.textSecondary),
                )
            }
            item {
                OutlinedTextField(
                    value = query,
                    onValueChange = viewModel::onQueryChange,
                    label = { Text(stringResource(R.string.addon_search_label), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    leadingIcon = { Icon(VortXIcons.search, contentDescription = null, tint = colors.textTertiary) },
                    singleLine = true,
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedBorderColor = colors.accent,
                        unfocusedBorderColor = colors.hairline,
                        cursorColor = colors.accent,
                    ),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            when (val s = state) {
                AddonStoreViewModel.StoreState.Loading -> item { EmptyState("Loading the add-on catalog…") }
                AddonStoreViewModel.StoreState.Failed -> item {
                    EmptyState(
                        hint = "Couldn't load the add-on catalog. Check your connection and try again.",
                        actionLabel = "Try again",
                        onAction = viewModel::load,
                    )
                }
                is AddonStoreViewModel.StoreState.Content -> {
                    if (filtered.isEmpty()) {
                        item { EmptyState("No add-ons match \"$query\".") }
                    } else {
                        items(filtered, key = { storeRowKey(it.transportUrl) }) { addon ->
                            StoreRow(
                                addon = addon,
                                health = health[AddonHealthStore.normalizeUrl(addon.transportUrl)] ?: AddonHealth.Unknown,
                                // Read the observed `installed` set so a row flips to Installed the instant
                                // its install confirms (isInstalled reads the same underlying state).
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
}

@Composable
private fun StoreRow(
    addon: StoreAddon,
    health: AddonHealth,
    isInstalled: Boolean,
    isInstalling: Boolean,
    onInstall: (() -> Unit)?,
) {
    val colors = VortXTheme.colors
    val name = safeAddonName(addon.name, addon.transportUrl) ?: stringResource(R.string.addon_unnamed)
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
                Box(
                    modifier = Modifier
                        .size(52.dp)
                        .clip(RoundedCornerShape(12.dp)),
                    contentAlignment = Alignment.Center,
                ) {
                    if (addon.logo.isNullOrBlank()) {
                        Icon(VortXIcons.addon, contentDescription = null, tint = colors.textTertiary)
                    } else {
                        AsyncImage(model = addon.logo, contentDescription = null, modifier = Modifier.fillMaxSize())
                    }
                }
                Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(name, modifier = Modifier.semantics { heading() }, style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    if (addon.summary.isNotBlank()) {
                        Text(
                            addon.summary.displayLabel(multiline = true),
                            style = VortXTheme.type.label.copy(color = colors.textSecondary),
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    if (addon.types.isNotEmpty()) {
                        Text(
                            addon.types.take(4).joinToString(" · ") { it.displayLabel().replaceFirstChar(Char::uppercase) },
                            style = VortXTheme.type.label.copy(color = colors.textSecondary),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                    AddonHealthIndicator(health)
                }
            }
            Row(modifier = Modifier.fillMaxWidth()) {
                Spacer(Modifier.weight(1f))
                if (isInstalled) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        Icon(VortXIcons.checkmarkCircle, contentDescription = null, tint = colors.accentBright, modifier = Modifier.size(18.dp))
                        Text(stringResource(R.string.addon_pairing_installed), style = VortXTheme.type.label.copy(color = colors.accentBright))
                    }
                } else if (onInstall != null) {
                    val action = stringResource(if (isInstalling) R.string.addon_installing else R.string.addon_install)
                    val description = stringResource(R.string.addon_action_named, action, name)
                    Chip(
                        label = action,
                        modifier = Modifier.semantics { contentDescription = description },
                        selected = true,
                        enabled = !isInstalling,
                        leadingIcon = VortXIcons.add,
                        onClick = onInstall,
                    )
                }
            }
        }
    }
}
