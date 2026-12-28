package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.nzb.NzbIndexerActivity
import com.vortx.android.nzb.NzbIndexerConfig
import com.vortx.android.nzb.NzbIndexerEndpointPolicy
import com.vortx.android.nzb.NzbIndexerStore
import com.vortx.android.nzb.NzbIndexerTestReport
import com.vortx.android.nzb.NzbSearchMode
import com.vortx.android.nzb.NzbSearchPlan
import com.vortx.android.nzb.NzbSearchSupport
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassButtonColors
import kotlinx.coroutines.launch
import kotlinx.coroutines.Job
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/**
 * Reusable phone/TV-ready Newznab editor. Hosts own navigation and construct the owner-scoped [store].
 * Stored API keys never populate Compose state; a blank key in Edit deliberately retains the saved value.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun NzbIndexerSettingsScreen(
    store: NzbIndexerStore,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    /**
     * Optional because a host may deliberately offer no network test. It receives the draft, the typed key text
     * (blank means "test the saved key") and the scope this page read, so a host resolves a saved key only for
     * the account and profile on screen. Stored keys never enter Compose state.
     */
    testIndexer: (suspend (draft: NzbIndexerConfig, typedKey: String, scope: NzbIndexerStore.Scope?, revision: Long?) -> NzbIndexerTestReport)? = null,
) {
    var revision by remember { mutableStateOf(0) }
    var editing by remember { mutableStateOf<NzbIndexerConfig?>(null) }
    var deleting by remember { mutableStateOf<NzbIndexerConfig?>(null) }
    var message by remember { mutableStateOf<String?>(null) }
    // A screen may survive a profile/account switch. Every action below uses this exact read receipt,
    // never whatever scope happens to be current at click time.
    val readScope = remember(revision) { store.captureScope() }
    val snapshot = remember(revision, readScope) { readScope?.let(store::read) ?: NzbIndexerStore.Read.Stale }
    val document = (snapshot as? NzbIndexerStore.Read.Ready)?.document
    val readRevision = document?.revision
    var activity by remember(readScope, readRevision) { mutableStateOf(emptyMap<String, NzbIndexerActivity.Snapshot>()) }
    LaunchedEffect(store, readScope, document) {
        if (readScope == null || document == null || document.indexers.isEmpty()) return@LaunchedEffect
        val epoch = PlaybackOwnerEpoch.capture() ?: return@LaunchedEffect
        fun viewerCurrent() = PlaybackOwnerEpoch.isCurrent(epoch) && ProfileStore.sharedOrNull()?.let { profiles ->
            !profiles.needsPicker && profiles.active?.id == readScope.profileId && !profiles.activeIsKids
        } == true
        while (viewerCurrent()) {
            val counts = document.indexers.mapNotNull { row ->
                NzbIndexerActivity.session.snapshot(readScope, document.revision, row.id)?.let { row.id to it }
            }.toMap()
            if (counts.isNotEmpty()) {
                val saved = withContext(Dispatchers.IO) { store.read(readScope) }
                if ((saved as? NzbIndexerStore.Read.Ready)?.document != document) break
            }
            if (!viewerCurrent()) break
            activity = counts
            delay(1_000)
        }
        activity = emptyMap()
    }
    fun staleAction() { message = "Account, profile or indexer settings changed. Reopen this page." }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("NZB indexers", style = VortXTheme.type.cardTitle) },
                navigationIcon = { IconButton(onClick = onBack) { Icon(VortXIcons.back, contentDescription = "Back") } },
            )
        },
    ) { padding ->
        Column(
            modifier = modifier.fillMaxSize().padding(padding).padding(VortXTheme.spacing.edge).verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text("Connect your own Newznab-compatible indexer. Its API key is encrypted on this device and is never shown here.")
            when (snapshot) {
                NzbIndexerStore.Read.Corrupt -> Text("Saved indexer settings could not be read. They have not been changed.", color = VortXTheme.colors.danger)
                NzbIndexerStore.Read.Unavailable -> Text("Secure storage is unavailable. Existing indexers have not been changed.", color = VortXTheme.colors.danger)
                NzbIndexerStore.Read.Stale -> Text("Your account or profile changed. Reopen this page.", color = VortXTheme.colors.danger)
                else -> Unit
            }
            message?.let { Text(it, color = VortXTheme.colors.danger) }
            document?.indexers?.forEach { config ->
                SurfaceCard(modifier = Modifier.fillMaxWidth()) {
                    Column(Modifier.padding(VortXTheme.spacing.md), verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                        Text(config.name, style = VortXTheme.type.cardTitle)
                        Text(NzbIndexerEndpointPolicy.hostOnly(config.endpoint) ?: "Invalid endpoint")
                        activity[config.id]?.let { counts ->
                            Text(stringResource(R.string.nzb_search_totals, counts.completed, counts.results, counts.refused))
                            if (counts.paused) Text(stringResource(R.string.nzb_search_paused))
                        }
                        NzbQuotaText(activity[config.id]?.quota)
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(checked = config.enabled, onCheckedChange = { enabled ->
                                val saved = readScope?.let { scope ->
                                    store.saveFromRead(config.copy(enabled = enabled), "", scope, readRevision)
                                } == true
                                if (saved) revision++ else staleAction()
                            })
                            Text(if (config.enabled) "Enabled" else "Disabled")
                            TextButton(onClick = { editing = config; message = null }) { Text("Edit") }
                            TextButton(onClick = { deleting = config }) { Text("Delete") }
                        }
                    }
                }
            }
            if (document?.indexers?.isNotEmpty() == true) {
                Text(stringResource(R.string.nzb_quota_advice), color = VortXTheme.colors.textSecondary)
            }
            NzbPreviewCard()
            PrimaryButton(text = "Add indexer", onClick = { editing = NzbIndexerConfig(name = "", endpoint = "") }, modifier = Modifier.fillMaxWidth())
        }
    }
    editing?.let { initial ->
        NzbIndexerEditor(
            initial = initial,
            isNew = document?.indexers?.none { it.id == initial.id } != false,
            testIndexer = testIndexer,
            testScope = readScope,
            testRevision = readRevision,
            onDismiss = { editing = null },
            onSave = { config, key ->
                val saved = readScope?.let { scope -> store.saveFromRead(config, key, scope, readRevision) } == true
                if (saved) { editing = null; message = null; revision++ } else staleAction()
            },
        )
    }
    deleting?.let { config ->
        AlertDialog(
            onDismissRequest = { deleting = null },
            title = { Text("Delete ${config.name}?") },
            text = { Text("This removes the encrypted API key for this indexer from the current account and profile.") },
            confirmButton = { TextButton(onClick = {
                val removed = readScope?.let { scope -> store.removeFromRead(config.id, scope, readRevision) } == true
                if (removed) {
                    deleting = null
                    revision++
                } else {
                    staleAction()
                }
            }) { Text("Delete") } },
            dismissButton = { TextButton(onClick = { deleting = null }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun NzbIndexerEditor(
    initial: NzbIndexerConfig,
    isNew: Boolean,
    testIndexer: (suspend (NzbIndexerConfig, String, NzbIndexerStore.Scope?, Long?) -> NzbIndexerTestReport)?,
    testScope: NzbIndexerStore.Scope?,
    testRevision: Long?,
    onDismiss: () -> Unit,
    onSave: (NzbIndexerConfig, String) -> Unit,
) {
    // Leaves composition with the dialog, so closing the editor cancels a test still waiting on the indexer.
    val scope = rememberCoroutineScope()
    var name by remember(initial.id) { mutableStateOf(initial.name) }
    var endpoint by remember(initial.id) { mutableStateOf(initial.endpoint) }
    var key by remember(initial.id) { mutableStateOf("") }
    var enabled by remember(initial.id) { mutableStateOf(initial.enabled) }
    var mode by remember(initial.id) { mutableStateOf(initial.searchPlan?.mode ?: NzbSearchMode.AUTO) }
    var testing by remember { mutableStateOf(false) }
    var report by remember { mutableStateOf<NzbIndexerTestReport?>(null) }
    // Even an edit back to the previous value retires a pending test. No key or key hash in its receipt.
    var draftRevision by remember(initial.id) { mutableStateOf(0) }
    var pendingTest by remember(initial.id) { mutableStateOf<Job?>(null) }
    fun changed() { pendingTest?.cancel(); testing = false; draftRevision++; report = null }
    val support = when {
        testing -> NzbSearchSupport()
        report != null -> report?.outcome?.takeIf { it.isSuccess }?.capabilities?.support ?: NzbSearchSupport()
        draftRevision == 0 -> initial.searchPlan?.support ?: NzbSearchSupport()
        else -> NzbSearchSupport()
    }
    val resultAnchor = remember { BringIntoViewRequester() }
    val draft = NzbIndexerConfig(id = initial.id, name = name, endpoint = endpoint, enabled = enabled,
        searchPlan = if (mode == NzbSearchMode.AUTO) null else NzbSearchPlan(mode, support))
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (isNew) "Add Newznab indexer" else "Edit Newznab indexer") },
        text = {
            // The dialog gives its body a bounded box and never scrolls it; on a 960x540 TV screen the fields, the
            // Test button and its result are taller than that, so the body scrolls itself.
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                OutlinedTextField(name, { name = it }, label = { Text("Name") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedTextField(endpoint, { if (endpoint != it) changed(); endpoint = it }, label = { Text("HTTPS API endpoint") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedTextField(
                    key, { if (key != it) changed(); key = it }, label = { Text(if (isNew) "API key" else "New API key (leave blank to keep current)") },
                    singleLine = true, modifier = Modifier.fillMaxWidth(), visualTransformation = PasswordVisualTransformation(),
                )
                Row(verticalAlignment = Alignment.CenterVertically) { Checkbox(enabled, { enabled = it }); Text("Enabled") }
                testIndexer?.let { test ->
                    val buttonText = stringResource(if (testing) R.string.usenet_test_running else R.string.usenet_test_button)
                    val hint = stringResource(R.string.usenet_test_hint)
                    // Never disabled while running, so Android TV focus stays on it; a second press is ignored.
                    OutlinedButton(
                        onClick = {
                            if (testing) return@OutlinedButton
                            testing = true
                            report = null
                            val measured = draftRevision
                            val viewer = PlaybackOwnerEpoch.capture()
                            val typedKey = key
                            pendingTest = scope.launch {
                                try {
                                    val result = test(draft, typedKey, testScope, testRevision)
                                    if (measured == draftRevision && viewer != null && PlaybackOwnerEpoch.isCurrent(viewer)) {
                                        report = result
                                        if (!isNew && testScope != null && testRevision != null)
                                            NzbIndexerActivity.session.recordTest(testScope, testRevision, initial, draft,
                                                typedKey.isNotBlank(), result.quota)
                                    }
                                } finally {
                                    if (measured == draftRevision) testing = false
                                }
                            }
                        },
                        modifier = Modifier.fillMaxWidth().semantics { contentDescription = if (testing) buttonText else "$buttonText. $hint" }, colors = glassButtonColors()) {
                        if (testing) {
                            CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                            Spacer(Modifier.width(VortXTheme.spacing.xs))
                        }
                        Text(buttonText)
                    }
                    // Directly under the button, where the viewer is looking, and scrolled into view as it arrives
                    // in case the button sat at the bottom edge of the dialog.
                    report?.let { shown ->
                        NzbIndexerTestResult(shown, Modifier.bringIntoViewRequester(resultAnchor))
                        LaunchedEffect(shown) {
                            withFrameNanos { }
                            resultAnchor.bringIntoView()
                        }
                    }
                    Text(stringResource(R.string.usenet_test_note), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
                }
                IndexerSearchMode(mode, support) { mode = it }
            }
        },
        confirmButton = {
            TextButton(enabled = support.permits(mode), onClick = { onSave(draft, key) }) { Text("Save") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("Cancel") } },
    )
}

@Composable
private fun IndexerSearchMode(mode: NzbSearchMode, support: NzbSearchSupport, choose: (NzbSearchMode) -> Unit) {
    Text(stringResource(R.string.usenet_mode_heading), style = VortXTheme.type.cardTitle)
    Column(Modifier.selectableGroup()) {
        NzbSearchMode.entries.forEach { choice ->
            val allowed = support.permits(choice)
            val label = when (choice) {
                NzbSearchMode.AUTO -> R.string.usenet_mode_auto
                NzbSearchMode.ID -> R.string.usenet_mode_id
                NzbSearchMode.TITLE -> R.string.usenet_mode_title
                NzbSearchMode.BOTH -> R.string.usenet_mode_both
            }
            Row(
                Modifier.fillMaxWidth().selectable(
                    selected = choice == mode, enabled = allowed, role = Role.RadioButton, onClick = { choose(choice) },
                ).padding(vertical = VortXTheme.spacing.sm),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                RadioButton(selected = choice == mode, onClick = null, enabled = allowed)
                Spacer(Modifier.width(VortXTheme.spacing.sm))
                Text(stringResource(label), color = if (allowed) VortXTheme.colors.textPrimary else VortXTheme.colors.textSecondary)
            }
        }
    }
    val hint = when {
        !support.permits(mode) || support == NzbSearchSupport() -> R.string.usenet_mode_test
        mode == NzbSearchMode.ID -> R.string.usenet_mode_id_hint
        mode == NzbSearchMode.TITLE -> R.string.usenet_mode_title_hint
        mode == NzbSearchMode.BOTH -> R.string.usenet_mode_both_hint
        else -> R.string.usenet_mode_auto_hint
    }
    Text(stringResource(hint), style = VortXTheme.type.label)
    if (support.permits(mode) && (mode == NzbSearchMode.ID || mode == NzbSearchMode.BOTH) && support.movieId != support.episodeId) {
        Text(stringResource(if (support.movieId) R.string.usenet_mode_movies else R.string.usenet_mode_episodes),
            style = VortXTheme.type.label)
    }
}
