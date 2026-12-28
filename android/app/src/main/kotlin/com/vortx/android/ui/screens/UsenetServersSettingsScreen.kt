package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.config.RemoteConfig
import com.vortx.android.engine.VortxServer
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.usenet.NativeNzbInputs
import com.vortx.android.usenet.RecoveryInput
import com.vortx.android.usenet.RepairOptIn
import com.vortx.android.usenet.UsenetAutomaticUse
import com.vortx.android.usenet.UsenetLoginResult
import com.vortx.android.usenet.UsenetProviderLoginCheck
import com.vortx.android.usenet.UsenetProviderRead
import com.vortx.android.usenet.UsenetProviderServer
import com.vortx.android.usenet.UsenetProviderStore
import com.vortx.android.usenet.UsenetReleaseMemory
import com.vortx.android.usenet.editedForTls
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.withContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

private val UsenetAutomaticUse.label: Int get() = when (this) {
    UsenetAutomaticUse.UNMETERED -> R.string.usenet_usage_unmetered
    UsenetAutomaticUse.METERED -> R.string.usenet_usage_metered
    UsenetAutomaticUse.BLOCKED -> R.string.usenet_usage_excluded
    UsenetAutomaticUse.BACKUP -> R.string.usenet_usage_backup
}

internal fun savedServerRestrictionNote(servers: List<UsenetProviderServer>, canRequestLimits: Boolean): Int? = when {
    servers.none { it.automaticUse != UsenetAutomaticUse.UNMETERED } -> null
    canRequestLimits -> R.string.usenet_usage_limits_check
    servers.any { it.restricted } -> R.string.usenet_usage_restricted_active
    else -> R.string.usenet_usage_restricted_hint
}

/**
 * Reusable phone settings content for encrypted saved NNTP servers. It deliberately takes a constructed
 * [UsenetProviderStore] and an [onBack] callback: navigation remains owned by the app settings roots.
 * Only the redacted endpoint summary is rendered. Saved logins stay bound to the server being edited.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun UsenetServersSettingsScreen(
    store: UsenetProviderStore,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    showDownloadRepair: Boolean = false,
) {
    var read by remember { mutableStateOf<UsenetProviderRead>(UsenetProviderRead.UnavailableOrCorrupt(null, 0)) }
    val renderedRead = read
    val renderedOwner = renderedRead.owner.takeUnless { renderedRead is UsenetProviderRead.UnavailableOrCorrupt }
    val renderedServers = (renderedRead as? UsenetProviderRead.Available)?.servers?.servers.orEmpty()
    val protectedEnabled = RemoteConfig.isFeatureOn("protectedUsenetControl", true)
    val limits = remember(renderedServers, protectedEnabled) {
        if (protectedEnabled) NativeNzbInputs.RestrictedSaved.from(renderedServers) else null
    }
    var message by remember { mutableStateOf<String?>(null) }
    var editingId by remember { mutableStateOf<String?>(null) }
    var name by remember { mutableStateOf("") }
    var host by remember { mutableStateOf("") }
    var port by remember { mutableStateOf("563") }
    var username by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var connections by remember { mutableStateOf("4") }
    var automaticUse by remember { mutableStateOf(UsenetAutomaticUse.UNMETERED) }
    val editing = renderedServers.firstOrNull { it.id == editingId }
    val needsLogin = stringResource(R.string.usenet_tls_reenter)
    val loginCheck = remember(store) { UsenetProviderLoginCheck(store) }
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val foreground = lifecycle.currentStateFlow
    val screenOpen = remember(lifecycle) { AtomicBoolean(true) }
    var viewerEpoch by remember { mutableStateOf(PlaybackOwnerEpoch.capture()) }
    val shownEpoch = viewerEpoch
    val shownViewer = ProfileStore.sharedOrNull()?.takeUnless { it.needsPicker }?.active?.takeUnless { it.isKids }?.id
    var checking by remember { mutableStateOf<String?>(null) }
    var repairCheck by remember { mutableStateOf<Job?>(null) }
    var loginJob by remember { mutableStateOf<Job?>(null) }
    var result by remember { mutableStateOf<Pair<String, UsenetLoginResult>?>(null) }

    fun cancelLogin() {
        repairCheck?.cancel()
        repairCheck = null
        loginJob?.cancel()
        loginJob = null
        checking = null
        result = null
    }
    fun leave() {
        screenOpen.set(false)
        cancelLogin()
        onBack()
    }
    BackHandler(onBack = ::leave)
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE || event == Lifecycle.Event.ON_DESTROY) cancelLogin()
        }
        lifecycle.addObserver(observer)
        onDispose {
            screenOpen.set(false)
            lifecycle.removeObserver(observer)
            cancelLogin()
        }
    }

    fun clearEditor() {
        editingId = null; name = ""; host = ""; port = "563"; username = ""; password = ""; connections = "4"
        automaticUse = UsenetAutomaticUse.UNMETERED
    }

    fun refresh(clearMessage: Boolean = true) {
        val epoch = PlaybackOwnerEpoch.capture()
        val current = store.snapshot()
        if (viewerEpoch !== epoch || read != current) cancelLogin()
        viewerEpoch = epoch
        if (read != current) {
            clearEditor()
            if (read.owner != current.owner) message = null
            read = current
        }
        if (clearMessage) message = null
        if (current is UsenetProviderRead.UnavailableOrCorrupt)
            message = "Saved Usenet settings could not be read. Nothing was changed."
    }
    // Polling can replace the read before Compose replaces a queued button or keyboard callback.
    fun isRenderedCurrent(): Boolean = renderedOwner != null && read === renderedRead

    fun testLogin(server: UsenetProviderServer) {
        val saved = renderedRead as? UsenetProviderRead.Available ?: return
        val epoch = shownEpoch ?: return
        val profiles = ProfileStore.sharedOrNull() ?: return
        val viewer = shownViewer ?: return
        fun current() = screenOpen.get() && foreground.value.isAtLeast(Lifecycle.State.RESUMED) &&
            PlaybackOwnerEpoch.isCurrent(epoch) && profiles === ProfileStore.sharedOrNull() &&
            !profiles.needsPicker && profiles.active?.id == viewer && !profiles.activeIsKids
        if (!isRenderedCurrent() || !current() || checking != null || !server.useSSL) return
        checking = server.id
        result = null
        loginJob = scope.launch {
            try {
                val outcome = loginCheck.run(saved, server, ::current) ?: return@launch
                if (isActive && current() && isRenderedCurrent() && store.isCurrent(saved.owner, saved.revision))
                    result = server.id to outcome
            } finally {
                if (isActive) checking = null
            }
        }
    }

    fun persist(next: List<UsenetProviderServer>) {
        val owner = renderedOwner ?: return
        if (!isRenderedCurrent()) return
        cancelLogin()
        if (store.saveServers(next, renderedRead.revision, owner)) {
            clearEditor(); refresh()
        } else {
            message = "Could not safely save Usenet servers. Refresh and try again."
            refresh(clearMessage = false)
        }
    }
    fun edit(server: UsenetProviderServer) {
        if (!isRenderedCurrent()) return
        cancelLogin()
        editingId = server.id
        automaticUse = server.automaticUse
        name = server.name; host = server.host; port = server.port.toString(); connections = server.maxConnections.toString()
        // Never load a saved login into either input field.
        username = ""; password = ""
        message = null
    }
    fun saveEditor() {
        if (!isRenderedCurrent()) return
        val existing = editing
        if (existing?.id != editingId) return
        val candidate = existing.editedForTls(
            name, host, port.toIntOrNull() ?: 0, username, password, connections.toIntOrNull() ?: 0,
        ).copy(automaticUse = automaticUse)
        if (!candidate.isValid) {
            message = if (existing == null && (username.isBlank() || password.isBlank())) {
                "A new server needs a username and password."
            } else if (candidate.username.isEmpty() || candidate.password.isEmpty()) {
                needsLogin
            } else {
                "Enter a name, a valid host, port, and 1–100 connections. TLS is required."
            }
            return
        }
        persist(if (existing == null) renderedServers + candidate else renderedServers.map { if (it.id == existing.id) candidate else it })
    }

    LaunchedEffect(store) {
        refresh()
        // Account ownership is not a Compose StateFlow at this boundary. Polling is lifecycle-owned by this
        // composition and clears the in-memory credentials immediately after a profile/account transition.
        while (isActive) {
            delay(1_000)
            refresh(clearMessage = false)
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Usenet servers") },
                navigationIcon = { TextButton(onClick = ::leave) { Text("Back") } },
            )
        },
    ) { padding ->
        Column(
            modifier = modifier.fillMaxSize().padding(padding).padding(16.dp).verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(stringResource(R.string.usenet_usage_intro))
            val grant = RepairOptIn.local.state.collectAsState().value
            val viewer = com.vortx.android.downloads.ServerDownloads.viewer()
            val epoch = shownEpoch
            var features by remember { mutableStateOf(0) }
            LaunchedEffect(limits, showDownloadRepair) {
                if (limits != null || showDownloadRepair) {
                    features = withContext(Dispatchers.IO) { VortxServer.protectedFeatures }
                }
            }
            val canRequestLimits = VortxServer.protectedTrial && VortxServer.protectedRuntime != null &&
                limits != null && VortxServer.permitsLimits(viewer, limits)
            val choice = VortxServer.nextLaunch
            if (choice != null && limits != null && viewer != null && renderedOwner != null &&
                (features and limits.requiredFlags) == limits.requiredFlags &&
                RepairOptIn.viewerCurrent(renderedOwner, epoch, viewer)) {
                var queued by remember(renderedRead, viewer, epoch) { mutableStateOf<Boolean?>(null) }
                var updating by remember(renderedRead, viewer, epoch) { mutableStateOf(false) }
                LaunchedEffect(renderedRead, viewer, epoch) {
                    queued = withContext(Dispatchers.IO) { choice.queued(viewer, limits) }
                }
                val label = "Use saved server limits on next launch"
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(label)
                        Text("Restart within 12 hours. Only this profile and list can use backups for that launch. " +
                            "Metered and blocked servers stay off. Unsupported lists stay paused.")
                    }
                    Switch(checked = queued == true, enabled = queued != null && !updating,
                        modifier = Modifier.semantics { contentDescription = label }, onCheckedChange = { checked ->
                            fun current() = screenOpen.get() && foreground.value.isAtLeast(Lifecycle.State.RESUMED) &&
                                RemoteConfig.isFeatureOn("protectedUsenetControl", true) &&
                                RepairOptIn.viewerCurrent(renderedOwner, epoch, viewer) &&
                                store.isCurrent(renderedOwner, renderedRead.revision)
                            if (!updating && isRenderedCurrent() && current()) {
                                updating = true
                                scope.launch {
                                    try {
                                        val saved = withContext(Dispatchers.IO) {
                                            if (checked) choice.request(viewer, limits, ::current)
                                            else current() && choice.cancel(viewer, limits)
                                        }
                                        if (isRenderedCurrent() && current()) {
                                            if (saved) queued = checked
                                            else message = "Could not change the next launch. Check the servers and try again."
                                        }
                                    } finally { updating = false }
                                }
                            }
                        })
                }
            }
            if (showDownloadRepair && renderedOwner != null && (features and 4) != 0 && epoch != null && viewer != null &&
                VortxServer.protectedTrial && RepairOptIn.enabled(RemoteConfig.current()) &&
                RepairOptIn.viewerCurrent(renderedOwner, epoch, viewer)) {
                Text(RepairOptIn.PROTECTED_NOTE)
            }
            if (showDownloadRepair && renderedOwner != null && (features and 4) != 0 && epoch != null && viewer != null &&
                RepairOptIn.eligible(renderedOwner, epoch, viewer)) {
                val ready = remember(renderedServers) { NativeNzbInputs.lookupServers(renderedServers).isNotEmpty() }
                val enabled = RepairOptIn.local.current(grant)
                val label = "Allow download repair for this session"
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(label)
                        Text("Choose Repair from a source menu. Leaving the app cancels an active repair. " +
                            "Permission ends on restart or when you change viewer.")
                        Text(RecoveryInput.requirements)
                        Text(RecoveryInput.limits(if (enabled) grant?.recoveryVersion else null))
                        if (enabled && grant?.allowsVolumes == true) Text(RepairOptIn.VOLUME_NOTE)
                        if (!ready) Text("Use only unmetered, encrypted servers to enable repair.")
                    }
                    Switch(checked = enabled, enabled = enabled || (ready && repairCheck == null),
                        modifier = Modifier.semantics { contentDescription = label }, onCheckedChange = { checked ->
                        fun current() = screenOpen.get() && foreground.value.isAtLeast(Lifecycle.State.RESUMED) &&
                            RepairOptIn.eligible(renderedOwner, epoch, viewer) &&
                            store.isCurrent(renderedOwner, renderedRead.revision)
                        if (isRenderedCurrent() && current()) {
                            if (!checked) RepairOptIn.local.change(grant, null)
                            else if (ready && repairCheck == null) {
                                val revision = RepairOptIn.local.revision()
                                repairCheck = scope.launch {
                                    try {
                                        val supported = withContext(Dispatchers.IO) {
                                            com.vortx.android.usenet.DownloadRecoveryRuntime.local.support(::current)
                                        }
                                        if (isActive && current() && isRenderedCurrent()) {
                                            if (supported != null) RepairOptIn.local.change(grant,
                                                RepairOptIn.Grant(renderedOwner, epoch, viewer,
                                                    supported.version, supported.volumeLimit), revision)
                                            else message = "Download repair is unavailable on this device."
                                        }
                                    } finally {
                                        if (isActive) repairCheck = null
                                    }
                                }
                            }
                        }
                    })
                }
            }
            val restriction = savedServerRestrictionNote(renderedServers, canRequestLimits)
            if (restriction != null) {
                Text(stringResource(restriction), color = MaterialTheme.colorScheme.error,
                    modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
            if (canRequestLimits && remember(renderedServers) { NativeNzbInputs.needsBackupPrimary(renderedServers) }) {
                Text(stringResource(R.string.usenet_usage_backup_primary), color = MaterialTheme.colorScheme.error)
            }
            message?.let { Text(it) }
            if (shownViewer != null && renderedServers.any { it.useSSL }) Text(stringResource(R.string.usenet_login_hint))
            renderedServers.forEachIndexed { index, server ->
                if (!server.useSSL) Text(stringResource(R.string.usenet_tls_blocked))
                if (server.automaticUse != UsenetAutomaticUse.UNMETERED) {
                    Text(stringResource(R.string.usenet_usage_saved, server.name, stringResource(server.automaticUse.label)))
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Column(Modifier.weight(1f)) {
                        Text(server.redactedSummary)
                        Text("Priority ${index + 1}")
                        Text(stringResource(R.string.nzb_connections_saved, server.maxConnections))
                    }
                    Switch(checked = server.enabled, enabled = server.useSSL || server.enabled, onCheckedChange = { enabled ->
                        persist(renderedServers.map { if (it.id == server.id) it.copy(enabled = enabled) else it })
                    })
                    TextButton(onClick = { edit(server) }) { Text("Edit") }
                    TextButton(enabled = index > 0, onClick = {
                        persist(renderedServers.toMutableList().also { list -> val moved = list.removeAt(index); list.add(index - 1, moved) })
                    }) { Text("Up") }
                    TextButton(enabled = index < renderedServers.lastIndex, onClick = {
                        persist(renderedServers.toMutableList().also { list -> val moved = list.removeAt(index); list.add(index + 1, moved) })
                    }) { Text("Down") }
                    TextButton(onClick = { persist(renderedServers.filterNot { it.id == server.id }) }) { Text("Delete") }
                }
                if (shownViewer != null && server.useSSL) {
                    val running = checking == server.id
                    TextButton(enabled = running || checking == null && shownEpoch != null,
                        onClick = {
                            if (running) {
                                if (checking == server.id && isRenderedCurrent()) cancelLogin()
                            } else testLogin(server)
                        }) {
                        Text(stringResource(if (running) R.string.usenet_login_cancel else R.string.usenet_login_test, server.name))
                    }
                    result?.takeIf { it.first == server.id }?.let { (_, outcome) ->
                        Text(stringResource(outcome.message), modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                        if ((outcome == UsenetLoginResult.SIGNED_IN || outcome == UsenetLoginResult.USER_ACCEPTED) &&
                            !NativeNzbInputs.permittedHost(server.host)) Text(stringResource(R.string.usenet_login_local))
                    }
                }
            }
            Text(if (editingId == null) "Add server" else "Edit server")
            if (editing?.useSSL == false) {
                Text(stringResource(R.string.usenet_tls_repair))
                if (editing.port == 119 && port == "119") {
                    TextButton(onClick = {
                        if (isRenderedCurrent() && editingId == editing.id) port = "563"
                    }) { Text(stringResource(R.string.usenet_tls_use_563)) }
                }
            }
            if (editing != null) Text(stringResource(R.string.usenet_tls_edit_hint))
            OutlinedTextField(name, { if (isRenderedCurrent()) name = it }, label = { Text("Name") }, modifier = Modifier.fillMaxWidth(), enabled = renderedOwner != null)
            OutlinedTextField(host, { if (isRenderedCurrent()) host = it }, label = { Text("Host") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri), modifier = Modifier.fillMaxWidth(), enabled = renderedOwner != null)
            OutlinedTextField(port, { if (isRenderedCurrent()) port = it }, label = { Text("Port") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), modifier = Modifier.fillMaxWidth(), enabled = renderedOwner != null)
            OutlinedTextField(username, { if (isRenderedCurrent()) username = it }, label = { Text("Username") }, modifier = Modifier.fillMaxWidth(), enabled = renderedOwner != null)
            OutlinedTextField(password, { if (isRenderedCurrent()) password = it }, label = { Text("Password") }, visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), modifier = Modifier.fillMaxWidth(), enabled = renderedOwner != null)
            OutlinedTextField(connections, { if (isRenderedCurrent()) connections = it }, label = { Text("Connections") }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number), modifier = Modifier.fillMaxWidth(), enabled = renderedOwner != null)
            Text(stringResource(R.string.nzb_connections_advice))
            Text(stringResource(R.string.usenet_usage_title))
            Column(Modifier.selectableGroup()) {
                UsenetAutomaticUse.entries.forEach { choice ->
                    val selected = automaticUse == choice
                    Row(Modifier.fillMaxWidth().selectable(
                        selected = selected, enabled = renderedOwner != null, role = Role.RadioButton,
                        onClick = { if (isRenderedCurrent() && editingId == editing?.id) automaticUse = choice },
                    ).padding(vertical = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(selected = selected, onClick = null, enabled = renderedOwner != null)
                        Text(stringResource(choice.label), Modifier.padding(start = 12.dp))
                    }
                }
            }
            if (automaticUse != UsenetAutomaticUse.UNMETERED) {
                if (canRequestLimits) {
                    Text(stringResource(R.string.usenet_usage_limits_check))
                    Text(stringResource(R.string.usenet_usage_hint))
                } else {
                    Text(stringResource(R.string.usenet_usage_restricted_hint), color = MaterialTheme.colorScheme.error)
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                GlassButton(onClick = ::saveEditor, enabled = renderedOwner != null) {
                    Text(when {
                        editing == null -> "Add server"
                        !editing.useSSL -> stringResource(R.string.usenet_tls_save)
                        else -> "Save changes"
                    })
                }
                if (editingId != null) TextButton(onClick = { if (isRenderedCurrent()) clearEditor() }) { Text("Cancel") }
            }
            UsenetReleaseMemory.installed()?.let { memory ->
                RememberedReleasesSection(memory, renderedOwner, renderedRead.revision, {
                    isRenderedCurrent() && renderedOwner != null && store.isCurrent(renderedOwner, renderedRead.revision)
                }) {
                    message = if (com.vortx.android.engine.VortxServer.protectedRuntime != null)
                        "Local release list cleared." else "Remembered releases forgotten."
                }
            }
        }
    }
}

private val UsenetLoginResult.message: Int get() = when (this) {
    UsenetLoginResult.SIGNED_IN -> R.string.usenet_login_success
    UsenetLoginResult.USER_ACCEPTED -> R.string.usenet_login_user_only
    UsenetLoginResult.REFUSED -> R.string.usenet_login_refused
    UsenetLoginResult.TLS_REQUIRED -> R.string.usenet_tls_blocked
    UsenetLoginResult.INVALID -> R.string.usenet_login_invalid
    UsenetLoginResult.TLS_FAILED -> R.string.usenet_login_tls
    UsenetLoginResult.TIMEOUT -> R.string.usenet_login_timeout
    UsenetLoginResult.UNAVAILABLE -> R.string.usenet_login_unavailable
    UsenetLoginResult.UNEXPECTED -> R.string.usenet_login_unexpected
}

/** What this device remembers about usenet releases, and the one way to forget it. */
@Composable
private fun RememberedReleasesSection(memory: UsenetReleaseMemory,
    owner: com.vortx.android.debrid.DebridOwnerToken?, providerRevision: Long,
    current: () -> Boolean, onForgotten: () -> Unit) {
    val revision by memory.changesFlow.collectAsState()
    val remembered = remember(revision) { memory.recordCount }
    // The local engine keeps its own book, which this screen cannot count, so the control stays available
    // while one runs.
    val lookups = com.vortx.android.usenet.UsenetOutcomeLookups.installed()
    val forget = lookups?.captureForget(owner, providerRevision)
    val engineMayRemember = remember(revision) { lookups?.engineMayRemember == true }
    val scope = androidx.compose.runtime.rememberCoroutineScope()
    Text("Remembered releases")
    // Missing releases are promised only once the local engine said it marks them.
    Text(UsenetReleaseMemory.rememberedReleasesNote(marksMissing = memory.engineMarksMissing))
    TextButton(enabled = remembered > 0 || engineMayRemember, onClick = {
        if (com.vortx.android.engine.VortxServer.protectedRuntime != null) {
            if (current() && forget?.invoke(scope) != null) onForgotten()
        } else {
            memory.forgetAll()
            lookups?.forgetOnEngine(scope)
            onForgotten()
        }
    }) {
        Text("Forget remembered releases")
    }
}
