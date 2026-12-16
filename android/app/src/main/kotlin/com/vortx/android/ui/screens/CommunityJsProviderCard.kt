package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.communityjs.CommunityJsProviderStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.launch

@Composable
internal fun rememberCommunityJsSettingsStore(): CommunityJsProviderStore {
    val context = LocalContext.current.applicationContext
    val roster = ProfileStore.sharedOrNull()?.pickerRoster?.collectAsState()?.value
    return remember(context, roster) { CommunityJsProviderStore(context).forSettings() }
}

/** Phone management surface for user-installed community JavaScript providers. */
@Composable
internal fun CommunityJsProviderCard(modifier: Modifier = Modifier) {
    val store = rememberCommunityJsSettingsStore()
    if (!store.canManage) return
    val scope = rememberCoroutineScope()
    var manifest by remember(store) { mutableStateOf(store.manifestUrl) }
    var message by remember(store) { mutableStateOf<String?>(null) }
    var busy by remember(store) { mutableStateOf(false) }
    val revision by store.changes.collectAsState()
    var removePending by remember(store, revision) { mutableStateOf(false) }
    val providers = remember(store, revision) { store.installedProviders() }
    val colors = VortXTheme.colors

    SurfaceCard(modifier = modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Text("Community JavaScript providers", style = VortXTheme.type.cardTitle)
            Text(
                "Use a trusted HTTPS manifest with SHA-256 digests. Providers stay off until enabled for this profile.",
                style = VortXTheme.type.body.copy(color = colors.textSecondary),
            )
            OutlinedTextField(
                value = manifest,
                onValueChange = { manifest = it },
                label = { Text("HTTPS manifest URL") },
                singleLine = true,
                colors = OutlinedTextFieldDefaults.colors(
                    focusedBorderColor = colors.accent,
                    unfocusedBorderColor = colors.hairline,
                    cursorColor = colors.accent,
                ),
                modifier = Modifier.fillMaxWidth(),
            )
            Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Chip(
                    label = if (busy) "Working…" else if (providers.isEmpty()) "Install" else "Refresh",
                    selected = true,
                    enabled = !busy && manifest.isNotBlank(),
                    onClick = {
                        busy = true
                        scope.launch {
                            val result = store.install(manifest)
                            message = result.message
                            manifest = store.manifestUrl
                            busy = false
                        }
                    },
                )
                Chip(
                    label = if (store.userEnabled) "Turn off" else "Turn on",
                    selected = store.userEnabled,
                    enabled = !busy || store.userEnabled,
                    onClick = {
                        store.userEnabled = !store.userEnabled
                    },
                )
            }
            if (store.manifestUrl.isNotEmpty()) {
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    Chip(label = if (removePending) "Confirm removal" else "Remove manifest", selected = false, onClick = {
                        if (removePending) {
                            store.clear()
                            manifest = ""
                            message = null
                        }
                        removePending = !removePending
                    })
                    if (removePending) Chip(label = "Cancel", selected = false, onClick = { removePending = false })
                }
            }
            if (store.userEnabled && !store.featureEnabled) {
                Text("Unavailable until enabled by the app configuration.", style = VortXTheme.type.label.copy(color = colors.textTertiary))
            }
            message?.let { Text(it, style = VortXTheme.type.label.copy(color = colors.textSecondary)) }
            providers.forEach { provider ->
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    Text(provider.name, style = VortXTheme.type.body, modifier = Modifier.weight(1f))
                    Chip(
                        label = if (provider.enabled) "On" else "Off",
                        selected = provider.enabled,
                        onClick = {
                            store.setProviderEnabled(provider.id, !provider.enabled)
                        },
                    )
                }
            }
        }
    }
}
