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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.communityjs.CommunityJsProviderStore
import com.vortx.android.communityjs.CommunityJsUrlPolicy
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Single pending download for the current settings page. Cancel it when the page or viewer changes. */
internal class CommunityJsManifestEditor(val store: CommunityJsProviderStore, private val scope: CoroutineScope) {
    data class Choice(val id: String, val name: String, val enabled: Boolean)
    data class Settings(
        val revision: Long, val providers: List<Choice>, val blocked: Boolean, val allowed: Boolean,
        val status: String, val missing: Boolean, val savedUrl: String,
    )

    private var savedUrl by mutableStateOf("")
    private var notice by mutableStateOf<Pair<Long, String>?>(null)
    private var inputUrl by mutableStateOf("")
    var manifest: String
        get() = inputUrl
        set(value) {
            if (inputUrl != value) notice = null
            inputUrl = value
        }
    val message get() = notice?.takeIf { store.canEdit(it.first) }?.second
    private var download by mutableStateOf<Job?>(null)
    private var edit by mutableStateOf<Job?>(null)
    val saving get() = edit != null
    val busy get() = download != null || saving
    val label get() = if (download != null) "Cancel download" else store.installLabel(manifest, savedUrl)

    // Keep the verified scripts off the composition thread. Only retain their display fields.
    suspend fun load(revision: Long): Settings? {
        val snapshot = withContext(Dispatchers.IO) {
            if (!store.canEdit(revision)) return@withContext null
            val installed = store.installedProviders()
            val blocked = store.needsRemoval
            Settings(revision, installed.map { Choice(it.id, it.name, it.enabled) }, blocked,
                store.userEnabled, store.managementStatus(installed),
                !blocked && store.hasMissingExclusions(installed), store.manifestUrl)
        } ?: return null
        if (!store.canEdit(revision)) return null
        if (manifest == savedUrl || (savedUrl.isNotEmpty() && snapshot.savedUrl.isEmpty())) manifest = snapshot.savedUrl
        savedUrl = snapshot.savedUrl
        return snapshot
    }

    fun action(revision: Long): () -> Unit {
        val shown = download
        val input = manifest
        return {
            if (!saving && shown === download && input == manifest) {
                if (shown != null) cancel() else if (store.canEdit(revision)) submit(input, revision)
            }
        }
    }

    private fun submit(input: String, revision: Long) {
        notice = null
        val job = scope.launch(start = CoroutineStart.LAZY) {
            try {
                val result = withContext(Dispatchers.IO) { store.install(input, revision) }
                val completed = result.revision ?: return@launch
                if (download === coroutineContext.job && store.canEdit(completed)) {
                    if (!result.failed) {
                        savedUrl = CommunityJsUrlPolicy.manifestUrl(input).orEmpty()
                        manifest = savedUrl
                    }
                    notice = completed to result.message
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
        edit?.cancel()
        notice = null
    }

    fun setAllowed(revision: Long, allowed: Boolean) = change(revision, allowed)

    fun select(revision: Long, id: String, selected: Boolean) = change(revision, selected, id)

    fun remove(revision: Long) = change(revision, null)

    private fun change(revision: Long, enabled: Boolean?, provider: String? = null) {
        if (saving || !scope.isActive || !store.canEdit(revision)) return
        cancel()
        scope.launch(start = CoroutineStart.UNDISPATCHED) {
            edit = coroutineContext.job
            try {
                store.edit(revision, enabled, provider)
            } finally {
                edit = null
            }
        }
    }

    @Composable
    fun settings(): Settings? {
        val revision = store.changes.collectAsState().value
        var snapshot by remember(this, revision) { mutableStateOf<Settings?>(null) }
        LaunchedEffect(this, revision) { snapshot = load(revision) }
        return snapshot?.takeUnless { saving }
    }
}

@Composable
internal fun rememberCommunityJsEditor(): CommunityJsManifestEditor {
    val context = LocalContext.current.applicationContext
    val profiles = ProfileStore.sharedOrNull()
    val roster = profiles?.pickerRoster?.collectAsState()?.value
    val access = profiles?.preparedPlaybackChanges?.collectAsState()?.value
    val scope = rememberCoroutineScope()
    val editor = remember(context, roster, access, scope) {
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
    // Capture the revision as a value. A delegated read inside a delayed tap would see a newer one.
    val settings = editor.settings()
    if (settings == null) {
        Text(if (editor.saving) "Saving provider settings…" else "Loading providers…", style = VortXTheme.type.label)
        return
    }
    val (revision, providers, blocked, allowed, status, missing) = settings
    var removePending by remember(store, revision) { mutableStateOf(false) }
    val confirming = removePending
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
            Text(status, style = VortXTheme.type.label.copy(color = colors.textSecondary))
            if (missing) {
                Text("Some excluded providers changed or disappeared. Remove and reinstall the manifest to reset those choices.", style = VortXTheme.type.label)
            }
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
                    onClick = editor.action(revision),
                )
                Chip(
                    label = if (allowed) "Turn off" else "Allow",
                    selected = allowed,
                    enabled = allowed || (!blocked && !editor.busy && providers.isNotEmpty()),
                    onClick = {
                        editor.setAllowed(revision, !allowed)
                    },
                )
            }
            if (blocked || settings.savedUrl.isNotEmpty()) {
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    Chip(label = if (removePending) "Confirm removal" else "Remove manifest", selected = false, onClick = {
                        if (confirming) editor.remove(revision)
                        removePending = !confirming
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
                            editor.select(revision, provider.id, !provider.enabled)
                        },
                    )
                }
            }
        }
    }
}
