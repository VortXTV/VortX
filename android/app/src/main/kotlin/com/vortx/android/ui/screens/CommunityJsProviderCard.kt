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
import androidx.compose.runtime.DisposableEffect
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
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.job
import kotlinx.coroutines.launch

/** Single pending download for the current settings page. Cancel it when the page or viewer changes. */
internal class CommunityJsManifestEditor(val store: CommunityJsProviderStore, private val scope: CoroutineScope) {
    var manifest by mutableStateOf(store.manifestUrl)
    var message by mutableStateOf<String?>(null)
        private set
    private var download by mutableStateOf<Job?>(null)
    val busy get() = download != null
    val label get() = if (busy) "Cancel download" else store.installLabel(manifest)

    fun submitOrCancel() {
        if (busy) return cancel()
        val input = manifest
        message = null
        val job = scope.launch(start = CoroutineStart.LAZY) {
            try {
                val result = store.install(input)
                if (download === coroutineContext.job && store.canManage) {
                    message = result.message
                    if (!result.failed) manifest = store.manifestUrl
                }
            } finally {
                if (download === coroutineContext.job) download = null
            }
        }
        download = job
        job.start()
    }

    fun cancel() {
        download?.cancel()
        download = null
    }

    fun remove() {
        cancel()
        store.clear()
        manifest = store.manifestUrl
        message = null
    }
}

@Composable
internal fun rememberCommunityJsEditor(): CommunityJsManifestEditor {
    val context = LocalContext.current.applicationContext
    val roster = ProfileStore.sharedOrNull()?.pickerRoster?.collectAsState()?.value
    val scope = rememberCoroutineScope()
    val editor = remember(context, roster, scope) {
        CommunityJsManifestEditor(CommunityJsProviderStore(context).forSettings(), scope)
    }
    DisposableEffect(editor) { onDispose { editor.cancel() } }
    return editor
}

/** Phone management surface for user-installed community JavaScript providers. */
@Composable
internal fun CommunityJsProviderCard(modifier: Modifier = Modifier) {
    val editor = rememberCommunityJsEditor()
    val store = editor.store
    if (!store.canManage) return
    val revision by store.changes.collectAsState()
    var removePending by remember(store, revision) { mutableStateOf(false) }
    val providers = remember(store, revision) { store.installedProviders() }
    val blocked = remember(store, revision) { store.needsRemoval }
    val colors = VortXTheme.colors

    SurfaceCard(modifier = modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.md),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Text("Community JavaScript providers", style = VortXTheme.type.cardTitle)
            Text(
                "Only install providers from a publisher you trust. SHA-256 checks the files. It cannot verify the publisher. Replacing the manifest turns providers off.",
                style = VortXTheme.type.body.copy(color = colors.textSecondary),
            )
            Text(store.managementStatus(providers), style = VortXTheme.type.label.copy(color = colors.textSecondary))
            OutlinedTextField(
                value = editor.manifest,
                onValueChange = { editor.manifest = it },
                enabled = !editor.busy && !blocked,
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
                    label = editor.label,
                    selected = true,
                    enabled = editor.busy || (!blocked && editor.manifest.isNotBlank()),
                    onClick = editor::submitOrCancel,
                )
                Chip(
                    label = if (store.userEnabled) "Turn off" else "Allow",
                    selected = store.userEnabled,
                    enabled = store.userEnabled || (!blocked && !editor.busy && providers.isNotEmpty()),
                    onClick = {
                        store.userEnabled = !store.userEnabled
                    },
                )
            }
            if (blocked || store.manifestUrl.isNotEmpty()) {
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    Chip(label = if (removePending) "Confirm removal" else "Remove manifest", selected = false, onClick = {
                        if (removePending) editor.remove()
                        removePending = !removePending
                    })
                    if (removePending) Chip(label = "Cancel", selected = false, onClick = { removePending = false })
                }
            }
            editor.message?.let { Text(it, style = VortXTheme.type.label.copy(color = colors.textSecondary)) }
            if (!blocked) providers.forEach { provider ->
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    Text(provider.name, style = VortXTheme.type.body, modifier = Modifier.weight(1f))
                    Chip(
                        label = if (provider.enabled) "Selected" else "Excluded",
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
