package com.vortx.android.ui.screens

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.engine.ServerEditionHistory
import com.vortx.android.engine.ServerEditionTrial
import com.vortx.android.mediaserver.serverProfileEligible
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.mediaserver.MediaServerAuthException
import com.vortx.android.mediaserver.serverSignInMessage
import com.vortx.android.mediaserver.MediaServerAuthResult
import com.vortx.android.mediaserver.MediaServerAddResult
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.MediaServerHttp
import com.vortx.android.mediaserver.MediaServerRecord
import com.vortx.android.mediaserver.MediaServerRemovalResult
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.mediaserver.MediaServerResolve
import com.vortx.android.mediaserver.ServerLibrary
import com.vortx.android.mediaserver.ServerSettingsViewer
import com.vortx.android.profile.ProfileStore
import com.vortx.android.mediaserver.PlexClient
import com.vortx.android.mediaserver.PlexServerCandidate
import com.vortx.android.mediaserver.JellyfinClient
import com.vortx.android.mediaserver.EmbyClient
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassRow
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.withContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.lang.ref.WeakReference
import java.util.UUID

/// Settings > Media servers: connect and manage the user's own Plex, Jellyfin, and Emby servers so a title
/// they already own plays straight from their box, ranked with every other source. Kotlin/Compose port of the
/// Apple `MediaServersSettingsView`; it drives the [MediaServerRepository] singleton directly (the same way
/// [IntegrationsScreen] drives the Trakt/SIMKL auth singletons), so it needs no ViewModel. A connect the user
/// navigates away from is simply cancelled with the composition scope; once a token is stored, reopening shows
/// the server connected.
///
/// Browsing is on demand. Only a connected server can open a library.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MediaServersScreen(onBack: () -> Unit, modifier: Modifier = Modifier) {
    val appContext = LocalContext.current.applicationContext
    LaunchedEffect(Unit) { MediaServerRepository.init(appContext) }

    val store = ProfileStore.sharedOrNull()
    val roster = store?.pickerRoster?.collectAsState()?.value
    val boundary by MediaServerRepository.configurationBoundary.collectAsState()
    val profile = store?.preparedPlaybackAccess
    val current = roster?.let { MediaServerRepository.viewer() }
    val viewer = remember(current, profile) {
        if (current != null && profile != null) ServerSettingsViewer(current, profile) else null
    }
    // A temporary picker or access change can retire the grant between two roster emissions.
    var expired by remember(viewer) { mutableStateOf(false) }
    LaunchedEffect(viewer) {
        if (viewer == null) return@LaunchedEffect
        while (viewer.current()) delay(100L)
        expired = true
    }
    key(viewer, expired) {
        MediaServersContent(viewer?.takeUnless { expired }, boundary, onBack, modifier)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun MediaServersContent(viewer: ServerSettingsViewer?, boundary: Long, onBack: () -> Unit, modifier: Modifier) {
    val appContext = LocalContext.current.applicationContext
    val current = viewer?.owner
    val refused by MediaServerRepository.refused.collectAsState()
    var servers by remember(current, boundary) { mutableStateOf(MediaServerRepository.servers(current)) }
    var browsing by remember(current, boundary) { mutableStateOf<Pair<String, ServerLibrary>?>(null) }
    var adding by remember(current) { mutableStateOf<MediaServerKind?>(null) }
    var mutationError by remember { mutableStateOf<String?>(null) }
    fun refresh() { servers = MediaServerRepository.servers(current) }

    val selected = browsing
    if (selected != null && current != null && selected.second.current()) {
        ServerLibraryScreen(selected.first, selected.second, onBack = { browsing = null }, modifier = modifier)
        return
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Media servers", style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) { NavigationBackIcon(contentDescription = "Back") }
                },
            )
        },
    ) { padding ->
        Column(
            modifier = modifier
                .fillMaxSize()
                .padding(padding)
                .padding(VortXTheme.spacing.edge)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            if (viewer == null || !viewer.current()) {
                Text("Media server connections are available to the owner and shared adult profiles.")
                return@Column
            }
            Text(
                "Connect your own Plex, Jellyfin, or Emby server to play what you already own straight from " +
                    "your box. Your logins stay on this device (encrypted) and playback streams directly from " +
                    "the server to this device. Your servers rank against your other sources.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            )
            if (MediaServerRepository.hasUnboundServers) {
                Text("Older server connections have no verified account. Sign in to each server again to link it to this account.",
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
            }
            mutationError?.let {
                Text(it, style = VortXTheme.type.label.copy(color = VortXTheme.colors.danger))
            }

            if (adding == null) {
                val hasServer = servers.any { !it.needsReauth && it.id !in refused }
                val posters by MediaServerRepository.homePosters.collectAsState()
                ServerEditionRow(
                    title = "Look up server posters on Home",
                    detail = "Use Cinemeta for posters by IMDb ID. Turn this off to keep server titles without poster lookups.",
                    checked = posters.enabled,
                    enabled = hasServer,
                ) { MediaServerRepository.setHomePosters(viewer, boundary, it) }
                ServerEditionSwitch(viewer, boundary, hasServer)
            }

            servers.forEach { record ->
                ServerCard(
                    record = record,
                    refusal = refused[record.id],
                    watchSetting = {
                        if (record.kind == MediaServerKind.JELLYFIN && !record.needsReauth &&
                            record.id !in refused && adding == null) {
                            ServerWatchSwitch(viewer, boundary, record)
                        }
                    },
                    onBrowse = if (adding != null || record.needsReauth || record.id in refused) null else ({
                        val native = (appContext as? com.vortx.android.VortXApplication)?.catalogRepository as?
                            com.vortx.android.engine.NativeCatalogRepository
                        val library = ServerLibrary.open(record.id, viewer, boundary, native)
                        if (library == null) mutationError = "This library changed. Reopen Media servers."
                        else {
                            mutationError = null
                            browsing = record.name to library
                        }
                    }),
                    onRemove = {
                        if (!viewer.current()) return@ServerCard false
                        mutationError = null
                        val result = MediaServerRepository.remove(record.id, viewer)
                        refresh()
                        when (result) {
                            MediaServerRemovalResult.REMOVED -> true
                            MediaServerRemovalResult.UNCHANGED -> {
                                mutationError =
                                    "Could not securely remove this server. It is still connected. Try again."
                                false
                            }
                            MediaServerRemovalResult.CLEANUP_PENDING -> {
                                mutationError =
                                    "The server is disconnected. Secure cleanup will retry after restart."
                                true
                            }
                        }
                    },
                )
            }

            val kind = adding
            if (kind != null) {
                AddServerFlow(
                    viewer = viewer,
                    kind = kind,
                    onDone = { refresh(); adding = null },
                    onCancel = { adding = null },
                )
            } else {
                AddSection(hasServers = servers.isNotEmpty(), onPick = { adding = it })
            }
        }
    }
}

// Retain no screen, server record, credential or native session. The resolver can run under its
// own monitor, so check only published state there. The settings click also checks viewer.current().
private fun serverEditionPermission(
    app: VortXApplication, viewer: ServerSettingsViewer, boundary: Long, mount: WeakReference<Any>,
): (String?) -> Boolean = proof@{ requested ->
    val store = ProfileStore.sharedOrNull() ?: return@proof false
    val roster = store.pickerRoster.value ?: return@proof false
    val active = store.active ?: return@proof false
    (requested == null || requested == active.id) &&
        serverProfileEligible(active, store.needsPicker || roster.needsSelection) &&
        store.profiles === roster.profiles && active.id == roster.activeID && roster.mount === mount.get() &&
        app.nativeStreamingAccounts().isPickerMountCurrent(roster.mount, roster.account) &&
        app.syncManager?.sessionOwnerPresentation?.value == roster.account &&
        MediaServerRepository.configurationBoundary.value == boundary &&
        viewer.matches(PlaybackOwnerEpoch.capture(), store.preparedPlaybackAccess) && store.pickerRoster.value === roster
}

@Composable
private fun ServerEditionSwitch(viewer: ServerSettingsViewer, boundary: Long, hasServer: Boolean) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val roster = ProfileStore.sharedOrNull()?.pickerRoster?.value ?: return
    val mount = roster.mount
    val permission = remember(viewer, boundary, mount) {
        serverEditionPermission(app, viewer, boundary, WeakReference(mount))
    }
    val trial = ServerEditionTrial.local
    // Capture the rendered identity. A queued click must not read a newer choice from the delegate.
    val expected = trial.state.collectAsState().value
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    fun current() = scope.isActive && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) &&
        viewer.current() && permission(roster.activeID) && trial.state.value === expected
    val history = MediaServerRepository.editionHistory
    val account = remember(roster) { runCatching { "account.${UUID.fromString(roster.account.id)}" }.getOrNull() }
    var busy by remember(permission, roster) { mutableStateOf(history != null && account != null) }
    var grant by remember(permission, roster) { mutableStateOf<ServerEditionHistory.Grant?>(null) }
    var failed by remember(permission, roster) { mutableStateOf(false) }
    if (history != null && account != null) {
        LaunchedEffect(permission, roster) {
            grant = withContext(Dispatchers.IO) { history.grant(account, roster.activeID) }
            busy = false
        }
        val rendered = grant
        if (!hasServer && rendered == null) return
        ServerEditionRow(
            "Remember server versions on this device",
            if (failed) "Couldn’t update this setting. Try again."
            else "Save this profile’s chosen file and resume point across app restarts. Turning this off clears them.",
            checked = rendered != null,
            enabled = !busy && (expected.available || rendered != null) && permission(roster.activeID),
        ) { next ->
            if (!busy && current() && (expected.available || !next)) {
                busy = true
                scope.launch {
                    failed = !withContext(Dispatchers.IO) {
                        history.change(account, roster.activeID, rendered, next) {
                            scope.isActive && permission(roster.activeID) && trial.state.value === expected
                        }
                    }
                    if (!failed && next) trial.change(expected, null)
                    grant = withContext(Dispatchers.IO) { history.grant(account, roster.activeID) }
                    busy = false
                }
            }
        }
    }
    if (grant == null && hasServer) {
        ServerEditionRow(
            stringResource(R.string.server_edition_resume_title),
            stringResource(if (expected.available) R.string.server_edition_resume_detail
                else R.string.server_edition_resume_unavailable),
            checked = trial.checked(expected), enabled = !busy && expected.available && permission(null),
        ) { next ->
            if (!busy && current()) trial.change(expected, if (next) permission else null)
        }
    }
}

@Composable
private fun ServerEditionRow(title: String, detail: String, checked: Boolean, enabled: Boolean,
                             onCheckedChange: (Boolean) -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .onFocusChanged { focused = it.isFocused }
            .vortxGlassRow(focused = focused)
            .then(if (focused) Modifier.border(2.dp, colors.accent, VortXShapes.card) else Modifier)
            .toggleable(value = checked, enabled = enabled, role = Role.Switch, onValueChange = onCheckedChange)
            .padding(VortXTheme.spacing.md),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, style = VortXTheme.type.cardTitle)
            Text(detail, style = VortXTheme.type.label.copy(color = colors.textSecondary))
        }
        Switch(checked = checked, onCheckedChange = null, enabled = enabled)
    }
}

@Composable
private fun AddSection(hasServers: Boolean, onPick: (MediaServerKind) -> Unit) {
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text(if (hasServers) "Add another server" else "Add a server", style = VortXTheme.type.cardTitle)
            Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Chip(label = "Plex", selected = false, onClick = { onPick(MediaServerKind.PLEX) })
                Chip(label = "Jellyfin", selected = false, onClick = { onPick(MediaServerKind.JELLYFIN) })
                Chip(label = "Emby", selected = false, onClick = { onPick(MediaServerKind.EMBY) })
            }
        }
    }
}

@Composable
private fun ServerWatchSwitch(viewer: ServerSettingsViewer, boundary: Long, record: MediaServerRecord) {
    val preference = remember(viewer, boundary, record) {
        MediaServerRepository.watchPreference(record.id, viewer, boundary)
    } ?: return
    var grant by remember(preference) { mutableStateOf(preference.grant()) }
    val shown = grant
    val scope = rememberCoroutineScope()
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var focused by remember { mutableStateOf(false) }
    Row(
        modifier = Modifier.fillMaxWidth().onFocusChanged { focused = it.isFocused }
            .vortxGlassRow(focused = focused)
            .toggleable(value = shown != null, role = Role.Switch) { enabled ->
                if (scope.isActive && lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && viewer.current()) {
                    grant = preference.change(shown, enabled)
                }
            }.padding(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text("Sync watched status", style = VortXTheme.type.cardTitle)
            Text("While you play a matching file, sync watched and unwatched changes both ways for this profile on this device. Resume positions stay separate.",
                style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
        }
        Switch(checked = shown != null, onCheckedChange = null)
    }
}

@Composable
private fun ServerCard(record: MediaServerRecord, refusal: Int?, watchSetting: @Composable () -> Unit,
                       onBrowse: (() -> Unit)?, onRemove: () -> Boolean) {
    val colors = VortXTheme.colors
    var confirmRemove by remember { mutableStateOf(false) }
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(record.name, style = VortXTheme.type.cardTitle, modifier = Modifier.fillMaxWidth(0.7f))
                Text(
                    record.kind.label,
                    style = VortXTheme.type.label.copy(color = colors.textTertiary),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            record.urls.firstOrNull()?.let {
                Text(it, style = VortXTheme.type.label.copy(color = colors.textTertiary))
            }
            if (refusal == 403) {
                Text("Access denied. Check your permissions on this server.", style = VortXTheme.type.label.copy(color = colors.danger))
            } else if (record.needsReauth || refusal == 401) {
                Text("Sign in again to use this server.", style = VortXTheme.type.label.copy(color = colors.danger))
            }
            watchSetting()
            if (confirmRemove) {
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    Chip(
                        label = "Remove server",
                        selected = false,
                        onClick = {
                            if (onRemove()) confirmRemove = false
                        },
                        accent = colors.danger,
                        accentText = colors.danger,
                    )
                    Chip(label = "Keep", selected = false, onClick = { confirmRemove = false })
                }
            } else {
                Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                    if (onBrowse != null) Chip(label = "Browse library", selected = false, onClick = onBrowse)
                    Chip(label = "Remove", selected = false, onClick = { confirmRemove = true })
                }
            }
        }
    }
}

// MARK: - Add-server flows

@Composable
private fun AddServerFlow(viewer: ServerSettingsViewer, kind: MediaServerKind, onDone: () -> Unit, onCancel: () -> Unit) {
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            when (kind) {
                MediaServerKind.PLEX -> PlexAddFlow(viewer, onDone)
                MediaServerKind.JELLYFIN -> JellyfinAddFlow(viewer, onDone)
                MediaServerKind.EMBY -> EmbyAddFlow(viewer, onDone)
            }
            Chip(label = "Cancel", selected = false, onClick = onCancel)
        }
    }
}

@Composable
private fun PlexAddFlow(viewer: ServerSettingsViewer, onDone: () -> Unit) {
    val colors = VortXTheme.colors
    val scope = rememberCoroutineScope()
    val uriHandler = LocalUriHandler.current
    var code by remember { mutableStateOf<String?>(null) }
    var candidates by remember { mutableStateOf<List<PlexServerCandidate>>(emptyList()) }
    var accountToken by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    val retryIdentities = remember { MediaServerRetryIdentities() }

    fun connect(candidate: PlexServerCandidate) {
        if (!scope.isActive || !viewer.current()) return
        val retryKey = candidate.machineId.ifEmpty { candidate.urls.joinToString(separator = "|") }
        val result = MediaServerRepository.add(
            expectedViewer = viewer,
            record = MediaServerRecord(
                id = retryIdentities.idFor(retryKey),
                name = candidate.name,
                kind = MediaServerKind.PLEX,
                urls = candidate.urls,
                userId = "",
                machineId = candidate.machineId,
                addedAtMillis = System.currentTimeMillis(),
                needsReauth = false,
            ),
            token = candidate.accessToken,
            plexAccountToken = accountToken,
        )
        when (result) {
            MediaServerAddResult.CONNECTED -> {
                retryIdentities.forget(retryKey)
                error = null
                onDone()
            }
            MediaServerAddResult.NOT_CONNECTED -> {
                error = "Could not connect this server. It is not connected. Try again."
            }
            MediaServerAddResult.RECOVERY_PENDING -> {
                error =
                    "Could not confirm the server connection. Secure recovery will finish after restart. " +
                        "Do not retry it yet."
            }
        }
    }

    Text("Plex", style = VortXTheme.type.cardTitle)
    when {
        candidates.isNotEmpty() -> {
            Text("Choose a server to connect.", style = VortXTheme.type.body.copy(color = colors.textSecondary))
            candidates.forEach { c -> Chip(label = c.name, selected = false, onClick = { connect(c) }) }
        }

        code != null -> PairingPanel(
            code = code!!,
            instruction = "On plex.tv/link, enter this code to connect your Plex account.",
            openLabel = "Open plex.tv/link",
            onOpen = { uriHandler.openUri("https://plex.tv/link") },
            status = "Checking Plex sign-in…",
        )

        else -> {
            Text(
                "Link your Plex account, then pick a server. This device shows up as a signed-in device on plex.tv.",
                style = VortXTheme.type.body.copy(color = colors.textSecondary),
            )
            PrimaryButton(
                text = "Connect Plex",
                loading = busy,
                onClick = {
                    if (busy || !viewer.current() || code != null || candidates.isNotEmpty()) return@PrimaryButton
                    busy = true
                    scope.launch {
                        error = null
                        try {
                            if (!viewer.current()) return@launch
                            val clientId = MediaServerRepository.plexClientId
                            val pin = PlexClient.requestPin(clientId, viewer::current)
                            if (!viewer.current()) return@launch
                            code = pin.code
                            val token = PlexClient.pollForToken(pin, clientId, current = viewer::current)
                            if (!viewer.current()) return@launch
                            accountToken = token
                            val found = PlexClient.discoverServers(token, clientId, viewer::current)
                            if (!isActive || !viewer.current()) return@launch
                            code = null
                            when {
                                found.size == 1 -> connect(found.first())
                                found.isEmpty() -> error = "Could not verify a Plex Media Server. Check that it is online and try again."
                                else -> candidates = found
                            }
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            if (!viewer.current()) return@launch
                            code = null
                            accountToken = null
                            error = serverSignInMessage(e)
                        } finally {
                            busy = false
                        }
                    }
                },
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
    error?.let { Text(it, style = VortXTheme.type.label.copy(color = colors.danger)) }
}

@Composable
private fun JellyfinAddFlow(viewer: ServerSettingsViewer, onDone: () -> Unit) {
    val colors = VortXTheme.colors
    val scope = rememberCoroutineScope()
    val quickConnectLifecycle = remember(scope) { JellyfinQuickConnectLifecycle(scope) }
    DisposableEffect(quickConnectLifecycle) {
        onDispose { quickConnectLifecycle.cancel() }
    }
    var phase by remember { mutableStateOf(Phase.URL) }
    var base by remember { mutableStateOf("") }
    var username by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var qcCode by remember { mutableStateOf<String?>(null) }
    var checkingApproval by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var pendingResult by remember { mutableStateOf<MediaServerAuthResult?>(null) }
    val retryIdentities = remember { MediaServerRetryIdentities() }
    val client = remember(viewer) { JellyfinClient(MediaServerHttp(signInCurrent = viewer::current)) }

    fun isCurrent(server: String) = viewer.current() && server == base

    fun finish(result: MediaServerAuthResult) {
        val root = MediaServerResolve.normalizedBase(base)
        if (root == null || result.authenticatedBase != root) { error = MediaServerAuthException.BadUrl.message; return }
        if (!viewer.current()) return
        val retryKey = "jellyfin|$root|${result.serverId}|${result.userId}"
        val addResult = MediaServerRepository.add(
            expectedViewer = viewer,
            record = MediaServerRecord(
                id = retryIdentities.idFor(retryKey),
                name = result.serverName ?: hostOf(root) ?: "Jellyfin",
                kind = MediaServerKind.JELLYFIN,
                urls = listOf(root),
                userId = result.userId,
                machineId = result.serverId,
                addedAtMillis = System.currentTimeMillis(),
                needsReauth = false,
            ),
            token = result.accessToken,
        )
        when (addResult) {
            MediaServerAddResult.CONNECTED -> {
                retryIdentities.forget(retryKey)
                pendingResult = null
                error = null
                onDone()
            }
            MediaServerAddResult.NOT_CONNECTED -> {
                pendingResult = result
                error = "Could not connect this server. It is not connected. Try again."
            }
            MediaServerAddResult.RECOVERY_PENDING -> {
                pendingResult = null
                error =
                    "Could not confirm the server connection. Secure recovery will finish after restart. " +
                        "Do not retry it yet."
            }
        }
    }

    Text("Jellyfin", style = VortXTheme.type.cardTitle)
    when (phase) {
        Phase.URL -> {
            ServerUrlField(base) { if (!busy) base = it }
            PrimaryButton(
                text = "Continue",
                enabled = MediaServerResolve.normalizedBase(base) != null && !busy,
                loading = busy,
                onClick = {
                    val server = base
                    if (busy || !isCurrent(server)) return@PrimaryButton
                    quickConnectLifecycle.cancel()
                    busy = true
                    scope.launch {
                        error = null
                        try {
                            if (!isCurrent(server)) return@launch
                            val deviceId = MediaServerRepository.deviceId
                            val enabled = client.quickConnectEnabled(server, deviceId)
                            if (!isCurrent(server)) return@launch
                            if (!enabled) {
                                phase = Phase.PASSWORD
                            } else {
                                val init = client.initiateQuickConnect(server, deviceId)
                                if (!isCurrent(server)) return@launch
                                checkingApproval = true
                                qcCode = init.code
                                phase = Phase.QUICK_CONNECT
                                quickConnectLifecycle.start(
                                    await = {
                                        client.awaitQuickConnect(server, init.secret, deviceId, init.code,
                                            current = { isCurrent(server) },
                                            onPending = { checkingApproval = false })
                                    },
                                    onSuccess = {
                                        if (!isCurrent(server)) return@start
                                        qcCode = null
                                        phase = Phase.PASSWORD
                                        finish(it)
                                    },
                                    onFailure = {
                                        if (isCurrent(server)) {
                                            qcCode = null
                                            phase = Phase.PASSWORD
                                            error = serverSignInMessage(it)
                                        }
                                    },
                                )
                            }
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            if (isCurrent(server)) {
                                phase = Phase.PASSWORD
                                error = serverSignInMessage(e)
                            }
                        } finally {
                            busy = false
                        }
                    }
                },
                modifier = Modifier.fillMaxWidth(),
            )
        }

        Phase.QUICK_CONNECT -> {
            qcCode?.let {
                PairingPanel(
                    code = it,
                    instruction = "In your Jellyfin app or on the web, open Quick Connect and enter this code.",
                    openLabel = null,
                    onOpen = {},
                    status = if (checkingApproval) "Checking Quick Connect…" else "Waiting for approval in Jellyfin…",
                )
            }
            Chip(
                label = "Use username & password instead",
                selected = false,
                onClick = {
                    quickConnectLifecycle.cancel()
                    qcCode = null
                    error = null
                    busy = false
                    phase = Phase.PASSWORD
                },
            )
        }

        Phase.PASSWORD -> {
            CredentialFields(username, password, { if (!busy) { username = it; pendingResult = null } },
                { if (!busy) { password = it; pendingResult = null } })
            PrimaryButton(
                text = "Sign in",
                enabled = username.isNotEmpty() && password.isNotEmpty() && !busy,
                loading = busy,
                onClick = {
                    val server = base
                    if (busy || !isCurrent(server)) return@PrimaryButton
                    val login = username
                    val pass = password
                    busy = true
                    pendingResult = null
                    scope.launch {
                        error = null
                        try {
                            if (!isCurrent(server)) return@launch
                            finish(client.authByPassword(server, login, pass, MediaServerRepository.deviceId))
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            if (isCurrent(server)) error = serverSignInMessage(e, password = true)
                        } finally {
                            busy = false
                        }
                    }
                },
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
    pendingResult?.let { result ->
        PrimaryButton(
            text = "Retry saving server",
            onClick = { if (!busy && pendingResult === result) finish(result) },
            modifier = Modifier.fillMaxWidth(),
        )
    }
    error?.let { Text(it, style = VortXTheme.type.label.copy(color = colors.danger)) }
}

@Composable
private fun EmbyAddFlow(viewer: ServerSettingsViewer, onDone: () -> Unit) {
    val colors = VortXTheme.colors
    val scope = rememberCoroutineScope()
    var base by remember { mutableStateOf("") }
    var username by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var pendingResult by remember { mutableStateOf<MediaServerAuthResult?>(null) }
    val retryIdentities = remember { MediaServerRetryIdentities() }

    fun finish(result: MediaServerAuthResult) {
        val root = MediaServerResolve.normalizedBase(base)
        if (root == null || result.authenticatedBase != root) { error = MediaServerAuthException.BadUrl.message; return }
        if (!viewer.current()) return
        val retryKey = "emby|$root|${result.serverId}|${result.userId}"
        val addResult = MediaServerRepository.add(
            expectedViewer = viewer,
            record = MediaServerRecord(
                id = retryIdentities.idFor(retryKey),
                name = result.serverName ?: hostOf(root) ?: "Emby",
                kind = MediaServerKind.EMBY,
                urls = listOf(root),
                userId = result.userId,
                machineId = result.serverId,
                addedAtMillis = System.currentTimeMillis(),
                needsReauth = false,
            ),
            token = result.accessToken,
        )
        when (addResult) {
            MediaServerAddResult.CONNECTED -> {
                retryIdentities.forget(retryKey)
                pendingResult = null
                error = null
                onDone()
            }
            MediaServerAddResult.NOT_CONNECTED -> {
                pendingResult = result
                error = "Could not connect this server. It is not connected. Try again."
            }
            MediaServerAddResult.RECOVERY_PENDING -> {
                pendingResult = null
                error =
                    "Could not confirm the server connection. Secure recovery will finish after restart. " +
                        "Do not retry it yet."
            }
        }
    }

    Text("Emby", style = VortXTheme.type.cardTitle)
    ServerUrlField(base) { if (!busy) { base = it; pendingResult = null } }
    CredentialFields(username, password, { if (!busy) { username = it; pendingResult = null } },
        { if (!busy) { password = it; pendingResult = null } })
    PrimaryButton(
        text = "Sign in",
        enabled = MediaServerResolve.normalizedBase(base) != null && username.isNotEmpty() && !busy,
        loading = busy,
        onClick = {
            if (busy || !viewer.current()) return@PrimaryButton
            val server = base
            val login = username
            val pass = password
            busy = true
            pendingResult = null
            scope.launch {
                error = null
                try {
                    finish(EmbyClient.authByPassword(server, login, pass, MediaServerRepository.deviceId, viewer::current))
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (viewer.current()) error = serverSignInMessage(e, password = true)
                } finally {
                    busy = false
                }
            }
        },
        modifier = Modifier.fillMaxWidth(),
    )
    pendingResult?.let { result ->
        PrimaryButton(
            text = "Retry saving server",
            onClick = { if (!busy && pendingResult === result) finish(result) },
            modifier = Modifier.fillMaxWidth(),
        )
    }
    error?.let { Text(it, style = VortXTheme.type.label.copy(color = colors.danger)) }
}

// MARK: - Shared pieces

private enum class Phase { URL, QUICK_CONNECT, PASSWORD }

internal class MediaServerRetryIdentities(
    private val generate: () -> UUID = UUID::randomUUID,
) {
    private val ids = mutableMapOf<String, UUID>()

    fun idFor(key: String): UUID = ids.getOrPut(key, generate)

    fun forget(key: String) {
        ids.remove(key)
    }
}

/**
 * Owns one Jellyfin Quick Connect poll and invalidates all of its callbacks when the user falls back to
 * password sign-in or leaves the add flow. Cancellation alone is not enough here: the poll's blocking
 * HTTP call may take a moment to return, so [generation] also prevents a stale success from adding a
 * server after the user has explicitly abandoned Quick Connect.
 */
internal class JellyfinQuickConnectLifecycle(private val scope: CoroutineScope) {
    private var generation = 0L
    private var pollJob: Job? = null

    internal val isPolling: Boolean
        get() = pollJob?.isActive == true

    internal fun <T> start(
        await: suspend () -> T,
        onSuccess: (T) -> Unit,
        onFailure: (Exception) -> Unit,
    ) {
        cancel()
        val token = generation
        val launched = scope.launch(start = CoroutineStart.LAZY) {
            try {
                val result = await()
                if (token == generation) onSuccess(result)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (token == generation) onFailure(e)
            } finally {
                if (token == generation) pollJob = null
            }
        }
        pollJob = launched
        launched.start()
    }

    internal fun cancel() {
        generation += 1
        pollJob?.cancel()
        pollJob = null
    }
}

@Composable
private fun PairingPanel(code: String, instruction: String, openLabel: String?, onOpen: () -> Unit,
                         status: String = "Waiting for you to authorize…") {
    val colors = VortXTheme.colors
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        Text(
            code,
            style = VortXTheme.type.screenTitle.copy(color = colors.accent, textAlign = TextAlign.Center),
            modifier = Modifier.fillMaxWidth(),
        )
        Text(instruction, style = VortXTheme.type.label.copy(color = colors.textSecondary))
        Row(
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            CircularProgressIndicator(color = colors.accent, modifier = Modifier.size(20.dp))
            Text(status, style = VortXTheme.type.body.copy(color = colors.textSecondary))
        }
        if (openLabel != null) {
            PrimaryButton(text = openLabel, onClick = onOpen, modifier = Modifier.fillMaxWidth())
        }
    }
}

@Composable
private fun ServerUrlField(value: String, onChange: (String) -> Unit) {
    OutlinedTextField(
        value = value,
        onValueChange = onChange,
        label = { Text("Server address") },
        placeholder = { Text("http://192.168.1.10:8096") },
        singleLine = true,
        keyboardOptions = KeyboardOptions(
            capitalization = KeyboardCapitalization.None,
            keyboardType = KeyboardType.Uri,
            imeAction = ImeAction.Next,
        ),
        modifier = Modifier.fillMaxWidth(),
    )
}

@Composable
private fun CredentialFields(
    username: String,
    password: String,
    onUsername: (String) -> Unit,
    onPassword: (String) -> Unit,
) {
    OutlinedTextField(
        value = username,
        onValueChange = onUsername,
        label = { Text("Username") },
        singleLine = true,
        keyboardOptions = KeyboardOptions(
            capitalization = KeyboardCapitalization.None,
            imeAction = ImeAction.Next,
        ),
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = password,
        onValueChange = onPassword,
        label = { Text("Password") },
        singleLine = true,
        visualTransformation = PasswordVisualTransformation(),
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Done),
        modifier = Modifier.fillMaxWidth(),
    )
}

private fun hostOf(url: String): String? =
    url.substringAfter("://", "").substringBefore('/').substringBefore(':').takeIf { it.isNotEmpty() }
