package com.vortx.android.ui.tv

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import com.vortx.android.ui.screens.rememberCommunityJsEditor
import com.vortx.android.ui.theme.VortXTheme

/** TV-friendly paste, refresh, and enable surface for community JavaScript providers. */
@Composable
internal fun TvCommunityJsDialog(onDismiss: () -> Unit) {
    val editor = rememberCommunityJsEditor()
    val store = editor.store
    if (!store.canManage) {
        Dialog(onDismissRequest = onDismiss) {
            TvAddonActionButton(label = "Select an adult profile to manage providers", onClick = onDismiss)
        }
        return
    }
    val revision by store.changes.collectAsState()
    var removePending by remember(store, revision) { mutableStateOf(false) }
    val providers = remember(store, revision) { store.installedProviders() }
    val blocked = remember(store, revision) { store.needsRemoval }

    Dialog(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text("Community JavaScript providers", style = VortXTheme.type.screenTitle)
            Text("Only install providers from a publisher you trust. SHA-256 checks the files. It cannot verify the publisher. Replacing the manifest turns providers off.", style = VortXTheme.type.body)
            Text(store.managementStatus(providers), style = VortXTheme.type.label)
            OutlinedTextField(
                value = editor.manifest,
                onValueChange = { editor.manifest = it },
                enabled = !editor.busy && !blocked,
                label = { Text("HTTPS manifest URL") },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
            if (editor.busy || (!blocked && editor.manifest.isNotBlank())) {
                TvAddonActionButton(label = editor.label, onClick = editor::submitOrCancel)
            }
            if (store.userEnabled || (!blocked && !editor.busy && providers.isNotEmpty())) {
                TvAddonActionButton(label = if (store.userEnabled) "Turn off" else "Allow for this profile", onClick = {
                    store.userEnabled = !store.userEnabled
                })
            }
            if (blocked || store.manifestUrl.isNotEmpty()) {
                TvAddonActionButton(label = if (removePending) "Confirm removal" else "Remove manifest", onClick = {
                    if (removePending) editor.remove()
                    removePending = !removePending
                })
                if (removePending) TvAddonActionButton(label = "Cancel", onClick = { removePending = false })
            }
            editor.message?.let { Text(it, style = VortXTheme.type.label) }
            if (!blocked) providers.forEach { provider ->
                TvAddonActionButton(label = "${provider.name} · ${if (provider.enabled) "Selected" else "Excluded"}", onClick = {
                    store.setProviderEnabled(provider.id, !provider.enabled)
                })
            }
            TvAddonActionButton(label = "Back", onClick = onDismiss)
        }
    }
}
