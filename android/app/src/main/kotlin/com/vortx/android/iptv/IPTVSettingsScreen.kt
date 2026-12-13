package com.vortx.android.iptv

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.key
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.data.AddonViewer
import com.vortx.android.data.addonViewers
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.vortx.android.data.CatalogRepository
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/// Settings > Live TV (IPTV): add an M3U playlist or an Xtream Codes login (with an optional XMLTV EPG URL),
/// list the installed playlists, and remove them. Kotlin/Compose port of the Apple `IPTVSettingsView`.
///
/// Adding registers the source with the hosted `iptv.vortx.tv` converter, which returns a slug; the app then
/// installs `https://iptv.vortx.tv/c/<slug>/manifest.json` through the EXISTING add-on pipeline
/// ([CatalogRepository.installAddon]), so the channels appear as normal add-on catalogs with NO bespoke Live
/// playback code, exactly as on Apple (the converter output is a normal add-on). Removing uninstalls the
/// add-on ([CatalogRepository.removeAddon]) and revokes the slug server-side. Credentials stay in the
/// encrypted store (via [IPTVPlaylists] / [IPTVPlaylistStore]); only the non-secret metadata is kept locally.
///
/// It takes [repo] directly (like `LibraryTransferScreen`) because installing / uninstalling is an engine
/// action; the playlist record itself is driven through the [IPTVPlaylists] singleton, the same self-contained
/// way `MediaServersScreen` drives `MediaServerRepository`.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IPTVSettingsScreen(repo: CatalogRepository, onBack: () -> Unit, modifier: Modifier = Modifier) {
    val viewer = remember(repo) { repo.addonViewers() }.collectAsStateWithLifecycle(initialValue = null).value
    key(viewer) { PlaylistSettings(viewer, onBack, modifier) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PlaylistSettings(viewer: AddonViewer?, onBack: () -> Unit, modifier: Modifier) {
    val canEdit = viewer?.mainOwnerDigest != null && viewer.canEdit && viewer.isCurrent()
    val appContext = LocalContext.current.applicationContext

    val scope = rememberCoroutineScope()
    var playlists by remember { mutableStateOf(runCatching { IPTVPlaylists.playlists() }.getOrDefault(emptyList())) }
    var pendingCleanups by remember {
        mutableStateOf(
            runCatching { IPTVPlaylists.pendingCleanupState().cleanupRows() }.getOrDefault(emptyList()),
        )
    }
    var cleanupJournalUnavailable by remember { mutableStateOf(false) }
    fun refresh() {
        playlists = IPTVPlaylists.playlists()
        val cleanupState = IPTVPlaylists.pendingCleanupState()
        pendingCleanups = cleanupState.cleanupRows()
        cleanupJournalUnavailable = cleanupState == IPTVPendingCleanupRead.UnavailableOrCorrupt
    }

    var kind by remember { mutableStateOf(IPTVKind.M3U) }
    var name by remember { mutableStateOf("") }
    var m3uUrl by remember { mutableStateOf("") }
    var xtreamHost by remember { mutableStateOf("") }
    var xtreamUser by remember { mutableStateOf("") }
    var xtreamPass by remember { mutableStateOf("") }
    var xmltvUrl by remember { mutableStateOf("") }

    var isWorking by remember { mutableStateOf(false) }
    var errorMessage by remember { mutableStateOf<String?>(null) }
    var removingSlug by remember { mutableStateOf<String?>(null) }

    fun cleanupActions() = iptvCleanupActions(requireNotNull(viewer))

    fun cleanupCoordinator() = IPTVCleanupCoordinator(IPTVPlaylists.cleanupStore(), cleanupActions())

    LaunchedEffect(viewer) {
        IPTVPlaylists.init(appContext)
        // A retained route can be rebound to a different viewer. Opening it is never a retry.
        refresh()
        if (cleanupJournalUnavailable) {
            errorMessage = "Playlist cleanup data could not be read. Nothing was changed."
        }
    }

    fun clearForm() {
        name = ""; m3uUrl = ""; xtreamHost = ""; xtreamUser = ""; xtreamPass = ""; xmltvUrl = ""
        errorMessage = null
    }

    val canSubmit = when (kind) {
        IPTVKind.M3U -> m3uUrl.trim().isNotEmpty()
        IPTVKind.XTREAM ->
            xtreamHost.trim().isNotEmpty() && xtreamUser.trim().isNotEmpty() && xtreamPass.isNotEmpty()
    }

    fun submit() {
        if (!canEdit || viewer == null || !viewer.isCurrent()) return
        errorMessage = null
        isWorking = true
        val chosen = kind
        val trimmedName = name.trim()
        val trimmedEpg = xmltvUrl.trim().ifEmpty { null }
        scope.launch {
            try {
                if (!viewer.isCurrent()) return@launch
                val result: Result<IPTVRegistration>
                val credentials: IPTVCredentials
                when (chosen) {
                    IPTVKind.M3U -> {
                        val url = m3uUrl.trim()
                        result = IPTVConverterClient.registerM3U(url, trimmedEpg, trimmedName.ifEmpty { null })
                        credentials = IPTVCredentials(m3uUrl = url, xmltvUrl = trimmedEpg)
                    }
                    IPTVKind.XTREAM -> {
                        val host = xtreamHost.trim()
                        val user = xtreamUser.trim()
                        result = IPTVConverterClient.registerXtream(
                            host,
                            user,
                            xtreamPass,
                            trimmedEpg,
                            trimmedName.ifEmpty { null },
                        )
                        credentials = IPTVCredentials(
                            xtreamHost = host,
                            xtreamUser = user,
                            xtreamPass = xtreamPass,
                            xmltvUrl = trimmedEpg,
                        )
                    }
                }
                val registration = result.getOrElse {
                    errorMessage = it.message ?: "Could not add this playlist."
                    return@launch
                }
                val displayName = trimmedName.ifEmpty { defaultName(chosen) }
                when (
                    val outcome = IPTVAddCoordinator(
                        store = IPTVPlaylists.cleanupStore(),
                        installAddon = viewer.repo::installAddon,
                        cleanupActions = cleanupActions(),
                    ).complete(
                        registration = registration,
                        playlist = IPTVPlaylist(
                            id = registration.slug,
                            name = displayName,
                            kind = chosen,
                            transportUrl = registration.manifestUrl,
                            createdAtMillis = System.currentTimeMillis(),
                        ),
                        credentials = credentials,
                    )
                ) {
                    is IPTVAddOutcome.Added -> {
                        clearForm()
                        refresh()
                    }
                    is IPTVAddOutcome.Failed -> {
                        errorMessage = when (outcome.cleanupState) {
                            IPTVCleanupFailureState.NONE -> outcome.message
                            IPTVCleanupFailureState.JOURNALED ->
                                "${outcome.message} Cleanup is pending; retry below."
                            IPTVCleanupFailureState.UNCONFIRMED ->
                                "${outcome.message} Contact support before retrying this source."
                        }
                        refresh()
                    }
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                errorMessage = "Could not add this playlist."
            } finally {
                isWorking = false
            }
        }
    }

    fun remove(playlist: IPTVPlaylist) {
        if (!canEdit || viewer == null || !viewer.isCurrent()) return
        removingSlug = playlist.id
        scope.launch {
            try {
                if (!viewer.isCurrent()) return@launch
                errorMessage = null
                val installed = viewer.repo.installedAddons().getOrNull()
                    ?.singleOrNull { it.transportUrl == playlist.transportUrl }
                if (!viewer.isCurrent()) return@launch
                if (installed == null || installed.isProtected) {
                    errorMessage = "This playlist could not be matched to an installed add-on on Main. Nothing changed."
                    return@launch
                }
                val pending = IPTVPendingCleanup(
                    slug = playlist.id,
                    transportUrl = playlist.transportUrl,
                    origin = IPTVCleanupOrigin.REMOVE,
                    ownerDigest = viewer.mainOwnerDigest,
                )
                if (!IPTVPlaylists.beginCleanup(pending)) {
                    errorMessage = "Could not safely stage this removal. It is still installed. Try again."
                    return@launch
                }
                if (!cleanupCoordinator().resume(playlist.id)) {
                    errorMessage = "Could not finish removing this playlist. Retry cleanup below."
                }
                refresh()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                errorMessage = "Could not remove this playlist. Try again."
            } finally {
                removingSlug = null
            }
        }
    }

    fun retryCleanup(cleanup: IPTVPendingCleanup) {
        if (!canEdit || viewer == null || cleanup.ownerDigest != viewer.mainOwnerDigest || !viewer.isCurrent()) return
        removingSlug = cleanup.slug
        scope.launch {
            try {
                if (!viewer.isCurrent()) return@launch
                errorMessage = null
                if (!cleanupCoordinator().resume(cleanup.slug)) {
                    errorMessage = "Could not finish playlist cleanup. Try again."
                }
                refresh()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                errorMessage = "Could not finish playlist cleanup. Try again."
            } finally {
                removingSlug = null
            }
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Live TV", style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) { Icon(VortXIcons.back, contentDescription = "Back") }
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
            if (!canEdit) {
                Text(if (viewer == null) "Open Add-ons to check your account." else stringResource(R.string.iptv_main_profile))
                if (viewer != null && playlists.isNotEmpty()) InstalledSection(playlists, null, false, null)
                return@Column
            }
            Text(
                "Add an M3U playlist or an Xtream Codes login and its channels appear in your catalogs. Your " +
                    "details stay on this device and go only to VortX's converter over an encrypted connection. " +
                    "An optional XMLTV URL adds the now / next guide.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            )

            if (playlists.isNotEmpty()) {
                InstalledSection(
                    playlists = playlists,
                    removingSlug = removingSlug,
                    isWorking = isWorking,
                    onRemove = ::remove,
                )
            }

            val ownedCleanups = pendingCleanups.filter { it.ownerDigest != null && it.ownerDigest == viewer?.mainOwnerDigest }
            if (pendingCleanups.any { it.ownerDigest == null }) {
                Text(stringResource(R.string.iptv_cleanup_unverified), style = VortXTheme.type.body)
            }
            if (ownedCleanups.isNotEmpty()) {
                PendingCleanupSection(
                    cleanups = ownedCleanups,
                    removingSlug = removingSlug,
                    onRetry = ::retryCleanup,
                )
            }

            AddSection(
                kind = kind,
                onKindChange = { kind = it; errorMessage = null },
                name = name,
                onNameChange = { name = it },
                m3uUrl = m3uUrl,
                onM3uUrlChange = { m3uUrl = it },
                xtreamHost = xtreamHost,
                onXtreamHostChange = { xtreamHost = it },
                xtreamUser = xtreamUser,
                onXtreamUserChange = { xtreamUser = it },
                xtreamPass = xtreamPass,
                onXtreamPassChange = { xtreamPass = it },
                xmltvUrl = xmltvUrl,
                onXmltvUrlChange = { xmltvUrl = it },
                errorMessage = errorMessage,
                isWorking = isWorking,
                canSubmit = canSubmit,
                onSubmit = ::submit,
            )
        }
    }
}

private fun IPTVPendingCleanupRead.cleanupRows(): List<IPTVPendingCleanup> =
    (this as? IPTVPendingCleanupRead.Available)?.cleanups.orEmpty()

/// The default display name when the user leaves the name blank (Apple `defaultName(for:)`).
private fun defaultName(kind: IPTVKind): String = when (kind) {
    IPTVKind.M3U -> "M3U playlist"
    IPTVKind.XTREAM -> "Xtream playlist"
}

@Composable
private fun InstalledSection(
    playlists: List<IPTVPlaylist>,
    removingSlug: String?,
    isWorking: Boolean,
    onRemove: ((IPTVPlaylist) -> Unit)?,
) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Text("Your playlists", style = VortXTheme.type.cardTitle)
            playlists.forEach { playlist ->
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Column(modifier = Modifier.fillMaxWidth(0.72f)) {
                        Text(playlist.name, style = VortXTheme.type.body.copy(color = colors.textPrimary))
                        Text(playlist.kind.label, style = VortXTheme.type.label.copy(color = colors.textTertiary))
                    }
                    if (removingSlug == playlist.id) {
                        CircularProgressIndicator(modifier = Modifier.size(20.dp), color = colors.accent)
                    } else if (onRemove != null) {
                        IconButton(onClick = { onRemove(playlist) }, enabled = !isWorking) {
                            Icon(VortXIcons.delete, contentDescription = "Remove ${playlist.name}", tint = colors.accent)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PendingCleanupSection(
    cleanups: List<IPTVPendingCleanup>,
    removingSlug: String?,
    onRetry: (IPTVPendingCleanup) -> Unit,
) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        ) {
            Text("Playlist cleanup", style = VortXTheme.type.cardTitle)
            Text(
                "Retry unfinished cleanup. Saved playlists stay installed; interrupted adds and removals are " +
                    "uninstalled and revoked.",
                style = VortXTheme.type.label.copy(color = colors.textSecondary),
            )
            cleanups.forEach { cleanup ->
                if (removingSlug == cleanup.slug) {
                    CircularProgressIndicator(modifier = Modifier.size(20.dp), color = colors.accent)
                } else {
                    Chip(
                        label = if (cleanup.disposition == IPTVCleanupDisposition.COMMITTED) {
                            "Finish saved playlist"
                        } else {
                            "Retry cleanup"
                        },
                        selected = false,
                        onClick = { onRetry(cleanup) },
                    )
                }
            }
        }
    }
}

@Composable
private fun AddSection(
    kind: IPTVKind,
    onKindChange: (IPTVKind) -> Unit,
    name: String,
    onNameChange: (String) -> Unit,
    m3uUrl: String,
    onM3uUrlChange: (String) -> Unit,
    xtreamHost: String,
    onXtreamHostChange: (String) -> Unit,
    xtreamUser: String,
    onXtreamUserChange: (String) -> Unit,
    xtreamPass: String,
    onXtreamPassChange: (String) -> Unit,
    xmltvUrl: String,
    onXmltvUrlChange: (String) -> Unit,
    errorMessage: String?,
    isWorking: Boolean,
    canSubmit: Boolean,
    onSubmit: () -> Unit,
) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text("Add a playlist", style = VortXTheme.type.cardTitle)

            // Type toggle: two chips, the same shape MediaServersScreen uses to pick a server kind.
            Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
                Chip(label = "M3U URL", selected = kind == IPTVKind.M3U, onClick = { onKindChange(IPTVKind.M3U) })
                Chip(label = "Xtream login", selected = kind == IPTVKind.XTREAM, onClick = { onKindChange(IPTVKind.XTREAM) })
            }

            IPTVField("Name (optional)", name, onNameChange, placeholder = "My IPTV", isUrl = false)

            if (kind == IPTVKind.M3U) {
                IPTVField("M3U URL", m3uUrl, onM3uUrlChange, placeholder = "https://provider.example/playlist.m3u", isUrl = true)
            } else {
                IPTVField("Server URL", xtreamHost, onXtreamHostChange, placeholder = "http://panel.example.com:8080", isUrl = true)
                IPTVField("Username", xtreamUser, onXtreamUserChange, placeholder = "username", isUrl = false)
                IPTVField("Password", xtreamPass, onXtreamPassChange, placeholder = "password", isUrl = false, secure = true)
            }
            IPTVField("XMLTV EPG URL (optional)", xmltvUrl, onXmltvUrlChange, placeholder = "https://provider.example/xmltv.php", isUrl = true)

            if (errorMessage != null) {
                Text(errorMessage, style = VortXTheme.type.label.copy(color = colors.danger))
            }

            PrimaryButton(
                text = if (isWorking) "Adding..." else "Add playlist",
                onClick = onSubmit,
                modifier = Modifier.fillMaxWidth(),
                enabled = !isWorking && canSubmit,
                loading = isWorking,
                leadingIcon = VortXIcons.add,
            )
        }
    }
}

/// One labelled text field for the add form. Mirrors the Apple `field(...)` helper: monospace-friendly value,
/// no autocapitalise / autocorrect (URLs and credentials must not be silently rewritten), a URL keyboard for
/// URL fields, and a password mask + visual transformation for the secret field.
@Composable
private fun IPTVField(
    label: String,
    value: String,
    onValueChange: (String) -> Unit,
    placeholder: String,
    isUrl: Boolean,
    secure: Boolean = false,
) {
    val colors = VortXTheme.colors
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Text(label, style = VortXTheme.type.label.copy(color = colors.textSecondary))
        OutlinedTextField(
            value = value,
            onValueChange = onValueChange,
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            placeholder = { Text(placeholder, style = VortXTheme.type.label.copy(color = colors.textTertiary)) },
            visualTransformation = if (secure) PasswordVisualTransformation() else androidx.compose.ui.text.input.VisualTransformation.None,
            keyboardOptions = KeyboardOptions(
                capitalization = KeyboardCapitalization.None,
                autoCorrectEnabled = false,
                keyboardType = when {
                    secure -> KeyboardType.Password
                    isUrl -> KeyboardType.Uri
                    else -> KeyboardType.Text
                },
                imeAction = ImeAction.Done,
            ),
        )
    }
}
