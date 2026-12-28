package com.vortx.android.iptv

import androidx.compose.foundation.layout.Arrangement
import com.vortx.android.ui.components.LiveSettingsGate
import com.vortx.android.ui.components.LiveSettingsProtection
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
import com.vortx.android.data.ContinueWatchingOwner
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
import com.vortx.android.ui.components.GuideSettingsEntry
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private fun AddonViewer?.canManagePlaylists(): Boolean =
    this != null && mainOwnerDigest != null && canEdit && isCurrent()

// This editor owns a viewer token. Installing or removing its own add-on advances the
// catalogue revision, but must still finish the pending journal for that same viewer.
internal fun AddonViewer.ownsPlaylistEdit(opened: ContinueWatchingOwner, now: ContinueWatchingOwner): Boolean =
    opened.usesEngineHistory && mainOwnerDigest == opened.accountSlot &&
        opened.copy(revision = now.revision) == now && canManagePlaylists()

// Local records span accounts. Show only links this Main can independently match for removal.
internal suspend fun AddonViewer?.readMainPlaylists(read: () -> List<IPTVPlaylist>): List<IPTVPlaylist> {
    if (this == null || !canManagePlaylists()) return emptyList()
    val installed = try {
        repo.installedAddons().getOrThrow()
    } catch (error: CancellationException) {
        throw error
    } catch (_: Exception) {
        return emptyList()
    }
    if (!canManagePlaylists() || installed.isEmpty()) return emptyList()
    val byLink = installed.groupBy { it.transportUrl }
    return read().filter { playlist ->
        IPTVConverterClient.matchesRegistration(playlist.id, playlist.transportUrl) &&
            byLink[playlist.transportUrl]?.singleOrNull()?.isProtected == false
    }.takeIf { canManagePlaylists() }.orEmpty()
}

// Capture only the selected source at the tap. Registration and storage must agree even after a suspension.
internal class IPTVSubmission(
    private val kind: IPTVKind,
    name: String,
    m3uUrl: String,
    xtreamHost: String,
    xtreamUser: String,
    xtreamPass: String,
    xmltvUrl: String,
) {
    private val label = name.trim().ifEmpty { null }
    private val credentials: IPTVCredentials

    init {
        val guide = xmltvUrl.trim().ifEmpty { null }
        credentials = when (kind) {
            IPTVKind.M3U -> IPTVCredentials(m3uUrl = m3uUrl.trim(), xmltvUrl = guide)
            IPTVKind.XTREAM -> IPTVCredentials(
                xtreamHost = xtreamHost.trim(), xtreamUser = xtreamUser.trim(), xtreamPass = xtreamPass, xmltvUrl = guide,
            )
        }
    }

    suspend fun add(
        coordinator: IPTVAddCoordinator,
        register: suspend (IPTVCredentials, String?) -> Result<IPTVRegistration> = ::registerPlaylist,
    ): IPTVAddOutcome {
        // A blocking POST can succeed after Back. Keep its reply across the IO dispatcher hop.
        // This outer context stays on the caller's dispatcher, so complete() can synchronously
        // journal the reply before checking cancellation. Installation stays in the caller's job.
        val caller = currentCoroutineContext()
        val registration = withContext(NonCancellable) {
            caller.ensureActive()
            if (!coordinator.canRegister()) throw CancellationException("Playlist viewer changed")
            register(credentials, label)
        }.getOrElse {
            caller.ensureActive()
            return IPTVAddOutcome.Failed(
                (it as? IPTVConverterClient.ClientError)?.message ?: "Could not add this playlist.",
                IPTVCleanupFailureState.NONE,
            )
        }
        return coordinator.complete(
            registration = registration,
            playlist = IPTVPlaylist(
                id = registration.slug,
                name = label ?: defaultName(kind),
                kind = kind,
                transportUrl = registration.manifestUrl,
                createdAtMillis = System.currentTimeMillis(),
            ),
            credentials = credentials,
        )
    }
}

private suspend fun registerPlaylist(source: IPTVCredentials, name: String?): Result<IPTVRegistration> {
    source.m3uUrl?.let { return IPTVConverterClient.registerM3U(it, source.xmltvUrl, name) }
    return IPTVConverterClient.registerXtream(
        requireNotNull(source.xtreamHost), requireNotNull(source.xtreamUser), requireNotNull(source.xtreamPass),
        source.xmltvUrl, name,
    )
}

/// Settings > Live TV (IPTV): add an M3U playlist or an Xtream Codes login (with an optional XMLTV EPG URL),
/// list the installed playlists, and remove them. Kotlin/Compose port of the Apple `IPTVSettingsView`.
///
/// Adding registers the source with the hosted `iptv.vortx.tv` converter, which returns a slug; the app then
/// installs `https://iptv.vortx.tv/c/<slug>/manifest.json` through the EXISTING add-on pipeline
/// ([CatalogRepository.installAddon]), so the channels appear as normal add-on catalogs with NO bespoke Live
/// playback code, exactly as on Apple (the converter output is a normal add-on). Removing uninstalls the
/// add-on ([CatalogRepository.removeAddon]) and asks the converter to revoke the link.
///
/// It takes [repo] directly (like `LibraryTransferScreen`) because installing / uninstalling is an engine
/// action; the playlist record itself is driven through the [IPTVPlaylists] singleton, the same self-contained
/// way `MediaServersScreen` drives `MediaServerRepository`.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IPTVSettingsScreen(repo: CatalogRepository, onBack: () -> Unit, modifier: Modifier = Modifier, tv: Boolean = false) {
    val viewer = remember(repo) { repo.addonViewers() }.collectAsStateWithLifecycle(initialValue = null).value
    key(viewer) {
        if (viewer == null || !viewer.canManagePlaylists()) {
            PlaylistSettings(viewer, onBack, modifier)
        } else {
            val owner = remember(viewer) { repo.continueWatchingOwner() }
            val current = { viewer.ownsPlaylistEdit(owner, repo.continueWatchingOwner()) }
            var protection by remember { mutableStateOf(false) }
            if (!current()) {
                PlaylistSettings(null, onBack, modifier)
            } else if (protection) {
                val active = remember { repo.continueWatchingOwner() }
                LiveSettingsProtection(active, tv, modifier, current) { protection = false }
            } else {
                LiveSettingsGate(owner, tv, modifier, current, onBack, sources = true) { allowed ->
                    val scoped = remember(allowed) {
                        (repo as? com.vortx.android.engine.NativeCatalogRepository)?.playlistEditor(viewer, allowed)
                            ?: AddonViewer(viewer.canEdit, viewer.repo, viewer.token, viewer.mainOwnerDigest, allowed)
                    }
                    PlaylistSettings(scoped, onBack, modifier) { if (allowed()) protection = true }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PlaylistSettings(
    viewer: AddonViewer?, onBack: () -> Unit, modifier: Modifier, protection: (() -> Unit)? = null,
) {
    val canEdit = viewer.canManagePlaylists()
    val appContext = LocalContext.current.applicationContext

    val scope = rememberCoroutineScope()
    var playlists by remember { mutableStateOf(emptyList<IPTVPlaylist>()) }
    var pendingCleanups by remember { mutableStateOf(emptyList<IPTVPendingCleanup>()) }
    var cleanupJournalUnavailable by remember { mutableStateOf(false) }
    var refreshRevision by remember { mutableStateOf(0) }
    suspend fun refresh() {
        val revision = ++refreshRevision
        playlists = emptyList()
        if (!viewer.canManagePlaylists()) return
        val cleanupState = IPTVPlaylists.pendingCleanupState()
        pendingCleanups = cleanupState.cleanupRows()
        cleanupJournalUnavailable = cleanupState == IPTVPendingCleanupRead.UnavailableOrCorrupt
        val rows = viewer.readMainPlaylists(IPTVPlaylists::playlists)
        if (revision == refreshRevision) playlists = rows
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

    LaunchedEffect(viewer, canEdit) {
        if (!viewer.canManagePlaylists()) return@LaunchedEffect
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
        if (isWorking || !canSubmit || !canEdit || viewer == null || !viewer.isCurrent()) return
        val submission = IPTVSubmission(kind, name, m3uUrl, xtreamHost, xtreamUser, xtreamPass, xmltvUrl)
        errorMessage = null
        isWorking = true
        scope.launch {
            try {
                if (!viewer.isCurrent()) return@launch
                val coordinator = IPTVAddCoordinator(
                    store = IPTVPlaylists.cleanupStore(),
                    installAddon = viewer.repo::installAddon,
                    cleanupActions = cleanupActions(),
                )
                when (val outcome = submission.add(coordinator)) {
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
            if (viewer == null || !canEdit || !viewer.canManagePlaylists()) {
                Text(if (viewer == null) "Open Add-ons to check your account." else stringResource(R.string.iptv_main_profile))
                return@Column
            }
            if (protection != null) Chip(stringResource(R.string.live_lock_settings), selected = false,
                enabled = !isWorking && removingSlug == null, onClick = protection)
            Text(
                "VortX’s converter keeps your M3U link or Xtream login and optional XMLTV guide link to provide channels. " +
                    "This device also saves a copy.\n\nProfiles and devices that share your add-ons can use the playlist link. " +
                    "An encrypted account restore may include login details. Signing out does not revoke the link. " +
                    "Remove the playlist here in Main to request revocation.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            )

            GuideSettingsEntry(viewer)

            if (playlists.isNotEmpty()) {
                InstalledSection(
                    playlists = playlists,
                    removingSlug = removingSlug,
                    isWorking = isWorking,
                    onRemove = ::remove,
                )
            }

            val ownedCleanups = pendingCleanups.filter { it.ownerDigest != null && it.ownerDigest == viewer.mainOwnerDigest }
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
    onRemove: (IPTVPlaylist) -> Unit,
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
                    } else {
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
                Chip(label = "M3U URL", selected = kind == IPTVKind.M3U, enabled = !isWorking, onClick = { onKindChange(IPTVKind.M3U) })
                Chip(label = "Xtream login", selected = kind == IPTVKind.XTREAM, enabled = !isWorking, onClick = { onKindChange(IPTVKind.XTREAM) })
            }

            IPTVField("Name (optional)", name, onNameChange, enabled = !isWorking, placeholder = "My IPTV", isUrl = false)

            if (kind == IPTVKind.M3U) {
                IPTVField("M3U URL", m3uUrl, onM3uUrlChange, enabled = !isWorking, placeholder = "https://provider.example/playlist.m3u", isUrl = true)
            } else {
                IPTVField("Server URL", xtreamHost, onXtreamHostChange, enabled = !isWorking, placeholder = "http://panel.example.com:8080", isUrl = true)
                IPTVField("Username", xtreamUser, onXtreamUserChange, enabled = !isWorking, placeholder = "username", isUrl = false)
                IPTVField("Password", xtreamPass, onXtreamPassChange, enabled = !isWorking, placeholder = "password", isUrl = false, secure = true)
            }
            IPTVField("XMLTV EPG URL (optional)", xmltvUrl, onXmltvUrlChange, enabled = !isWorking, placeholder = "https://provider.example/xmltv.php", isUrl = true)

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
    enabled: Boolean,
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
            enabled = enabled,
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
