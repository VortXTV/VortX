package com.vortx.android.ui.screens

import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.ui.res.stringResource
import com.vortx.android.R
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.TextButton
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import com.vortx.android.sync.ProviderRetryOutbox.Provider
import com.vortx.android.ui.components.personalViewer
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.vortx.android.data.CatalogRepository
import com.vortx.android.integrations.CredentialConnectionState
import com.vortx.android.integrations.SIMKLAuth
import com.vortx.android.integrations.SIMKLException
import com.vortx.android.integrations.ScrobbleService
import com.vortx.android.integrations.TraktAuth
import com.vortx.android.integrations.TraktAuthException
import com.vortx.android.model.MirrorSettings
import com.vortx.android.ui.components.PrimaryButton
import com.vortx.android.ui.components.SurfaceCard
import com.vortx.android.ui.components.TraktListsAction
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/// Settings > Integrations: connect Trakt (device-code flow: show the user code + verification URL, poll to
/// connected) and SIMKL (PIN flow), with a per-provider scrobble toggle and Disconnect when connected.
/// Mirrors the Apple `ExternalServicesSettingsView`. Self-contained: it drives [TraktAuth] / [SIMKLAuth]
/// directly on a composition-scoped coroutine (a connect the user navigates away from is simply cancelled;
/// once authorized, the token is already stored, so reopening shows Connected).
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun IntegrationsScreen(repo: CatalogRepository, onBack: () -> Unit, modifier: Modifier = Modifier) {
    // Sub-navigation kept LOCAL to this screen (like the auth flows below): the import surfaces are reached
    // from the cards at the top of this screen, so a system Back from a sub-route returns here rather than
    // closing Integrations entirely. Mirrors the Apple Integrations screen, which pushes ListImportView /
    // NuvioImportView / StremioImportView from its cards.
    var route by remember { mutableStateOf(ImportRoute.None) }
    BackHandler(enabled = route != ImportRoute.None) { route = ImportRoute.None }
    when (route) {
        ImportRoute.Stremio -> {
            StremioImportScreen(repo = repo, onBack = { route = ImportRoute.None }, modifier = modifier)
            return
        }
        ImportRoute.Nuvio -> {
            NuvioImportScreen(repo = repo, onBack = { route = ImportRoute.None }, modifier = modifier)
            return
        }
        ImportRoute.List -> {
            ListImportScreen(onBack = { route = ImportRoute.None }, modifier = modifier)
            return
        }
        ImportRoute.MdbList -> {
            MdbListListsScreen(onBack = { route = ImportRoute.None }, modifier = modifier)
            return
        }
        ImportRoute.None -> Unit
    }

    val appContext = LocalContext.current.applicationContext
    val uriHandler = LocalUriHandler.current
    val scope = rememberCoroutineScope()

    var traktState by remember { mutableStateOf<ConnectUi>(ConnectUi.Idle) }
    var simklState by remember { mutableStateOf<ConnectUi>(ConnectUi.Idle) }
    var traktScrobble by remember { mutableStateOf(true) }
    var simklScrobble by remember { mutableStateOf(true) }

    // Reflect the persisted connection + toggle state on open (both are synchronous reads).
    LaunchedEffect(appContext) {
        ScrobbleService.init(appContext)
        if (SIMKLAuth.isConfigured) {
            SIMKLAuth.sessionBoundary.collect {
                simklState = reconcileTraktConnection(simklState, SIMKLAuth.connectionState,
                    SIMKLException.SecureStorage.message ?: "Secure storage is unavailable.")
            }
        }
    }
    LaunchedEffect(Unit) {
        ScrobbleService.init(appContext)
        traktScrobble = ScrobbleService.isTraktScrobbleEnabled()
        simklScrobble = ScrobbleService.isSimklScrobbleEnabled()
        if (TraktAuth.isConfigured) {
            TraktAuth.sessionBoundary.collect {
                traktState = reconcileTraktConnection(traktState, TraktAuth.connectionState)
            }
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Integrations", style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        NavigationBackIcon(contentDescription = "Back")
                    }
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
            Text(
                "Optional imports and services that enrich VortX. Connect what you already use; VortX keeps " +
                    "its own account, add-ons, and library either way.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            )

            // Imports: bring in add-ons or lists from Stremio / Nuvio / a public list link. Each opens a
            // sub-screen in-place (see [ImportRoute] above). On-device and separate from your VortX account.
            NavCard(
                title = "Import from Stremio",
                description = "Sign in with your Stremio account, or paste your add-on links to bring them in.",
                onClick = { route = ImportRoute.Stremio },
            )
            NavCard(
                title = "Import from Nuvio",
                description = "Paste the Stremio-compatible add-on you use in Nuvio to bring it into VortX.",
                onClick = { route = ImportRoute.Nuvio },
            )
            NavCard(
                title = "Import a list",
                description = "Paste a public Letterboxd, MDBList, or Trakt list link and browse it as a Home row.",
                onClick = { route = ImportRoute.List },
            )
            NavCard(
                title = stringResource(R.string.mdblist_lists_card_title),
                description = stringResource(R.string.mdblist_lists_card_body),
                onClick = { route = ImportRoute.MdbList },
            )

            // Stremio mirror: per-category control of whether VortX tracks a connected Stremio account. Default
            // OFF for all three = VortX owns its own add-ons / library / Continue Watching. Mirrors the Apple
            // "Stremio mirror" toggles (iOSSettingsView.stremioMirrorSection), on the SAME MirrorSettings keys.
            StremioMirrorCard(context = appContext)

            Text(
                "Connect with a code on your phone. Turn on scrobbling to send playback to Trakt or SIMKL. " +
                    "Trakt can also show read-only watched badges on Home.",
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            )

            ProviderCard(
                name = "Trakt",
                service = Provider.TRAKT,
                description = "Scrobble movies and episodes as you watch, and record what you finish.",
                configured = TraktAuth.isConfigured,
                state = traktState,
                scrobbleEnabled = traktScrobble,
                onScrobbleChange = {
                    traktScrobble = it
                    ScrobbleService.setTraktScrobbleEnabled(it)
                },
                syncToggles = traktSyncToggles,
                onOpenUrl = { url ->
                    // A TV may not have a browser. The code and address remain visible for a phone.
                    try { uriHandler.openUri(url) } catch (_: IllegalArgumentException) { }
                },
                onConnect = {
                    runConnect(
                        scope = scope,
                        onState = { next ->
                            traktState = reconcileTraktConnection(next, TraktAuth.connectionState)
                        },
                        requestCode = {
                            val login = TraktAuth.requestLogin()
                            ConnectStep(login.code.userCode, login.code.verificationUrl, login.awaitAuthorized)
                        },
                    )
                },
                onDisconnect = { viewer ->
                    traktState = disconnectProvider {
                        TraktAuth.disconnect(viewer.account, viewer.epoch, viewer.current)
                    }
                },
                onRetryStorage = {
                    traktState = retryStorageUnavailable(
                        connectionState = { TraktAuth.connectionState },
                        storageUnavailableMessage =
                            TraktAuthException.SecureStorage.message ?: "Secure storage is unavailable.",
                    )
                },
            )

            if (TraktAuth.isConfigured && traktState is ConnectUi.Connected) TraktListsAction()

            ProviderCard(
                name = "SIMKL",
                service = Provider.SIMKL,
                description = "Record movies and episodes you finish to your SIMKL history.",
                configured = SIMKLAuth.isConfigured,
                state = simklState,
                scrobbleEnabled = simklScrobble,
                onScrobbleChange = {
                    simklScrobble = it
                    ScrobbleService.setSimklScrobbleEnabled(it)
                },
                syncToggles = simklSyncToggles,
                onOpenUrl = { try { uriHandler.openUri(it) } catch (_: IllegalArgumentException) { } },
                onConnect = {
                    runConnect(
                        scope = scope,
                        onState = { next ->
                            simklState = reconcileTraktConnection(next, SIMKLAuth.connectionState,
                                SIMKLException.SecureStorage.message ?: "Secure storage is unavailable.")
                        },
                        requestCode = {
                            val pin = SIMKLAuth.requestPin()
                            ConnectStep(
                                userCode = pin.userCode,
                                verificationUrl = pin.verificationUrl,
                                awaitAuthorized = {
                                    SIMKLAuth.pollForToken(pin.userCode, pin.interval, pin.expiresIn)
                                },
                            )
                        },
                    )
                },
                onDisconnect = { viewer ->
                    simklState = disconnectProvider {
                        SIMKLAuth.disconnect(viewer.account, viewer.epoch, viewer.current)
                    }
                },
                onRetryStorage = {
                    simklState = retryStorageUnavailable(
                        connectionState = { SIMKLAuth.connectionState },
                        storageUnavailableMessage =
                            SIMKLException.SecureStorage.message ?: "Secure storage is unavailable.",
                    )
                },
            )
        }
    }
}

/// One connect flow's two async steps, kept together so [runConnect] can drive request -> await -> connected
/// uniformly for both providers (Trakt device code, SIMKL PIN).
internal class ConnectStep(
    val userCode: String,
    val verificationUrl: String,
    val awaitAuthorized: suspend () -> Any?,
)

/// Drive a provider's connect flow, pushing [ConnectUi] transitions through [onState]. Rethrows
/// [CancellationException] (never swallow it) so navigating away cleanly cancels the poll; any other failure
/// surfaces as [ConnectUi.Error].
private fun runConnect(
    scope: CoroutineScope,
    onState: (ConnectUi) -> Unit,
    requestCode: suspend () -> ConnectStep,
) {
    scope.launch {
        driveConnect(onState, requestCode)
    }
}

internal suspend fun driveConnect(
    onState: (ConnectUi) -> Unit,
    requestCode: suspend () -> ConnectStep,
) {
    onState(ConnectUi.Requesting)
    try {
        val step = requestCode()
        onState(ConnectUi.Awaiting(step.userCode, step.verificationUrl))
        step.awaitAuthorized()
        onState(ConnectUi.Connected())
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        onState(ConnectUi.Error(e.message ?: "Could not connect. Please try again."))
    }
}

internal fun disconnectProvider(signOut: () -> Unit): ConnectUi = try {
    signOut()
    ConnectUi.Idle
} catch (error: Exception) {
    ConnectUi.Connected(error.message ?: "Could not disconnect. Please try again.")
}

internal fun initialProviderState(
    connectionState: CredentialConnectionState,
    storageUnavailableMessage: String,
): ConnectUi = when (connectionState) {
    CredentialConnectionState.CONNECTED -> ConnectUi.Connected()
    CredentialConnectionState.DISCONNECTED -> ConnectUi.Idle
    CredentialConnectionState.STORAGE_UNAVAILABLE ->
        ConnectUi.StorageUnavailable(storageUnavailableMessage)
}

/** Provider revisions are shared across integrations. An unrelated change must not erase
 * a live code or an actionable error while Trakt itself remains disconnected. */
internal fun reconcileTraktConnection(
    current: ConnectUi, state: CredentialConnectionState,
    storageError: String = TraktAuthException.SecureStorage.message ?: "Secure storage is unavailable.",
): ConnectUi =
    when (state) {
        CredentialConnectionState.CONNECTED -> current as? ConnectUi.Connected ?: ConnectUi.Connected()
        CredentialConnectionState.DISCONNECTED -> when (current) {
            is ConnectUi.Connected, is ConnectUi.StorageUnavailable -> ConnectUi.Idle
            else -> current
        }
        CredentialConnectionState.STORAGE_UNAVAILABLE ->
            ConnectUi.StorageUnavailable(storageError)
    }

internal fun retryStorageUnavailable(
    connectionState: () -> CredentialConnectionState,
    storageUnavailableMessage: String,
): ConnectUi = initialProviderState(connectionState(), storageUnavailableMessage)

/// One granular sync leg's persisted preference (SET-4): a switch keyed on Apple's EXACT
/// `vortx.<provider>.*` string with Apple's default. See [SYNC_TOGGLES_FOOTER] for the Android status.
internal data class SyncToggle(
    val label: String,
    val detail: String,
    val key: String,
    val default: Boolean,
)

/// Trakt granular toggles, Apple keys + defaults (ExternalScrobbleProvider.swift:100-143).
internal val traktSyncToggles: List<SyncToggle> = listOf(
    SyncToggle("Show watched badges", "Show Trakt badges on the owner profile’s Home posters. Local history stays unchanged.", ScrobbleService.KEY_TRAKT_IMPORT_WATCHED, false),
    SyncToggle("Trakt ratings", "Check, set or remove your rating on a title’s details page.", ScrobbleService.KEY_TRAKT_RATINGS, true),
    SyncToggle("Sync watchlist", "Mirror your Library to your Trakt watchlist.", ScrobbleService.KEY_TRAKT_WATCHLIST, true),
    SyncToggle("Check-in action", "Offer manual check-in on Trakt. Trakt can mark the title watched when its running time ends.", ScrobbleService.KEY_TRAKT_CHECKIN, false),
)

/// SIMKL granular toggles, Apple keys + defaults.
internal val simklSyncToggles: List<SyncToggle> = listOf(
    SyncToggle("Watched history on other devices", "Save this preference for supported devices. SIMKL watched badges are unavailable on Android.", ScrobbleService.KEY_SIMKL_IMPORT_WATCHED, false),
    SyncToggle("Ratings on other devices", "Save this preference for devices that support SIMKL ratings.", ScrobbleService.KEY_SIMKL_RATINGS, true),
    SyncToggle("Sync watchlist", "Mirror your Library to your SIMKL plan-to-watch.", ScrobbleService.KEY_SIMKL_WATCHLIST, true),
)

/// The granular sync options persist on Apple's exact keys and sync across devices; each leg takes effect
/// on a device once that sync path runs there.
internal const val SYNC_TOGGLES_FOOTER =
    "These options sync to your other devices and take effect wherever each sync runs."

@Composable
private fun ProviderCard(
    name: String,
    service: Provider,
    description: String,
    configured: Boolean,
    state: ConnectUi,
    scrobbleEnabled: Boolean,
    onScrobbleChange: (Boolean) -> Unit,
    syncToggles: List<SyncToggle>,
    onOpenUrl: (String) -> Unit,
    onConnect: () -> Unit,
    onDisconnect: (com.vortx.android.ui.components.PersonalViewer) -> Unit,
    onRetryStorage: () -> Unit,
) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text(name, style = VortXTheme.type.cardTitle)
            Text(description, style = VortXTheme.type.body.copy(color = colors.textSecondary))

            when {
                !configured -> Text(
                    "This build cannot connect to $name. Use a VortX build with $name enabled.",
                    style = VortXTheme.type.label.copy(color = colors.textTertiary),
                )

                state is ConnectUi.Connected -> {
                    val viewer = personalViewer(ratings = false, service = service, tracking = true, requireValid = false)
                    if (viewer == null) {
                        Text(stringResource(R.string.tracker_counts_unavailable), style = VortXTheme.type.body)
                        return@Column
                    }
                    TrackerActionStatus(viewer, name, scrobbleEnabled)
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(VortXIcons.checkmarkCircle, contentDescription = null, tint = colors.accent)
                        Text("Connected", style = VortXTheme.type.cardTitle, modifier = Modifier.fillMaxWidth(0.6f))
                    }
                    state.status?.let {
                        Text(it, style = VortXTheme.type.body.copy(color = colors.danger))
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            stringResource(R.string.tracker_scrobble, name),
                            style = VortXTheme.type.body,
                            modifier = Modifier.fillMaxWidth(0.7f),
                        )
                        Switch(checked = scrobbleEnabled, onCheckedChange = { if (viewer.admitted()) onScrobbleChange(it) })
                    }
                    // Granular sync legs (SET-4), each on Apple's exact key + default.
                    syncToggles.forEach { toggle ->
                        SyncToggleRow(toggle, viewer::admitted)
                    }
                    if (syncToggles.isNotEmpty()) {
                        Text(
                            SYNC_TOGGLES_FOOTER,
                            style = VortXTheme.type.label.copy(color = colors.textTertiary),
                        )
                    }
                    var confirm by remember(viewer) { mutableStateOf(false) }
                    val label = stringResource(R.string.tracker_disconnect, name)
                    PrimaryButton(text = label, onClick = { if (viewer.admitted()) confirm = true },
                        modifier = Modifier.fillMaxWidth())
                    if (confirm) {
                        LifecycleEventEffect(Lifecycle.Event.ON_STOP) { confirm = false }
                        AlertDialog(
                            properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
                            onDismissRequest = { confirm = false },
                            title = { Text(label) },
                            text = { Text(stringResource(R.string.tracker_disconnect_confirm, name)) },
                            confirmButton = {
                                TextButton(onClick = {
                                    if (confirm && viewer.admitted()) {
                                        confirm = false
                                        onDisconnect(viewer)
                                    }
                                }) { Text(label) }
                            },
                            dismissButton = {
                                TextButton(onClick = { confirm = false }) { Text(stringResource(R.string.tracker_cancel)) }
                            },
                        )
                    }
                }

                state is ConnectUi.Awaiting -> {
                    Text(
                        "On your phone, open ${state.verificationUrl} and enter this code. Keep this screen open until $name connects.",
                        style = VortXTheme.type.label.copy(color = colors.textSecondary),
                    )
                    Text(
                        state.userCode,
                        style = VortXTheme.type.screenTitle.copy(color = colors.accent, textAlign = TextAlign.Center),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        CircularProgressIndicator(color = colors.accent, modifier = Modifier.size(20.dp))
                        Text(
                            "Waiting for you to authorize…",
                            style = VortXTheme.type.body.copy(color = colors.textSecondary),
                        )
                    }
                    PrimaryButton(
                        text = "Open $name",
                        onClick = { onOpenUrl(state.verificationUrl) },
                        modifier = Modifier.fillMaxWidth(),
                    )
                }

                state is ConnectUi.Requesting -> Row(
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    CircularProgressIndicator(color = colors.accent, modifier = Modifier.size(20.dp))
                    Text("Requesting a code…", style = VortXTheme.type.body.copy(color = colors.textSecondary))
                }

                state is ConnectUi.StorageUnavailable -> {
                    Text(
                        state.message,
                        style = VortXTheme.type.body.copy(color = colors.danger),
                    )
                    PrimaryButton(
                        text = "Retry secure storage",
                        onClick = onRetryStorage,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }

                else -> {
                    (state as? ConnectUi.Error)?.let {
                        Text(it.message, style = VortXTheme.type.body.copy(color = colors.danger))
                    }
                    PrimaryButton(text = "Connect $name", onClick = onConnect, modifier = Modifier.fillMaxWidth())
                }
            }
        }
    }
}

/// One granular sync switch, seeded from [ScrobbleService.isToggleOn] and written back on change.
@Composable
private fun SyncToggleRow(toggle: SyncToggle, current: () -> Boolean) {
    val colors = VortXTheme.colors
    var checked by remember(toggle.key) { mutableStateOf(ScrobbleService.isToggleOn(toggle.key, toggle.default)) }
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(modifier = Modifier.fillMaxWidth(0.7f)) {
            Text(toggle.label, style = VortXTheme.type.body)
            Text(toggle.detail, style = VortXTheme.type.label.copy(color = colors.textTertiary))
        }
        Switch(
            checked = checked,
            onCheckedChange = {
                if (current()) {
                    checked = it
                    ScrobbleService.setToggle(toggle.key, it)
                }
            },
        )
    }
}

/// The per-provider connect UI state. Kept local to this screen (the auth objects hold the real token
/// truth); mirrors the Apple settings view's connect/awaiting/connected states.
internal sealed interface ConnectUi {
    data object Idle : ConnectUi
    data object Requesting : ConnectUi
    data class Awaiting(val userCode: String, val verificationUrl: String) : ConnectUi
    data class Connected(val status: String? = null) : ConnectUi
    data class StorageUnavailable(val message: String) : ConnectUi
    data class Error(val message: String) : ConnectUi
}

/// The in-place import sub-routes reached from the cards at the top of the Integrations screen.
private enum class ImportRoute { None, Stremio, Nuvio, List, MdbList }

/// A tappable settings card that opens a sub-screen (title + description + trailing chevron), matching the
/// Apple Integrations cards (Nuvio / List import) that push a NavigationLink destination.
@Composable
private fun NavCard(title: String, description: String, onClick: () -> Unit) {
    val colors = VortXTheme.colors
    SurfaceCard(modifier = Modifier.fillMaxWidth().clickable(onClick = onClick)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(VortXTheme.spacing.lg),
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(
                modifier = Modifier.fillMaxWidth(0.9f),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            ) {
                Text(title, style = VortXTheme.type.cardTitle)
                Text(description, style = VortXTheme.type.body.copy(color = colors.textSecondary))
            }
            Icon(
                Icons.AutoMirrored.Filled.KeyboardArrowRight,
                contentDescription = null,
                tint = colors.textTertiary,
            )
        }
    }
}

/// The "Stremio mirror" card: the three per-category mirror toggles (add-ons / library / Continue Watching),
/// each seeded from and written back to [MirrorSettings] on the SAME `stremiox.sync.mirror.*` keys Apple uses.
/// DEFAULT OFF for all three = VortX owns the category; a Stremio removal never removes it from VortX (the
/// mirror DIRECTION + removal propagation live in the sync layer, a separate lane; this is only the flags UI).
@Composable
private fun StremioMirrorCard(context: Context) {
    val colors = VortXTheme.colors
    val settings = remember { MirrorSettings(context) }
    var mirrorAddons by remember { mutableStateOf(settings.mirrorAddons) }
    var mirrorLibrary by remember { mutableStateOf(settings.mirrorLibrary) }
    var mirrorContinueWatching by remember { mutableStateOf(settings.mirrorContinueWatching) }

    SurfaceCard(modifier = Modifier.fillMaxWidth()) {
        Column(
            modifier = Modifier.padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            Text("Stremio mirror", style = VortXTheme.type.cardTitle)
            MirrorToggleRow(
                label = "Two-way sync add-ons with Stremio",
                checked = mirrorAddons,
                onCheckedChange = { mirrorAddons = it; settings.mirrorAddons = it },
            )
            MirrorToggleRow(
                label = "Mirror library from Stremio",
                checked = mirrorLibrary,
                onCheckedChange = { mirrorLibrary = it; settings.mirrorLibrary = it },
            )
            MirrorToggleRow(
                label = "Mirror Continue Watching from Stremio",
                checked = mirrorContinueWatching,
                onCheckedChange = { mirrorContinueWatching = it; settings.mirrorContinueWatching = it },
            )
            Text(
                "Off (recommended) is one-way: VortX pulls your Stremio add-ons, library, and Continue Watching " +
                    "in, but never lets Stremio take them back out. On makes VortX track Stremio for that " +
                    "category, so a removal or a rewind there applies here too. Your add-ons, library, and " +
                    "Continue Watching always stay even when you are signed out of Stremio.",
                style = VortXTheme.type.label.copy(color = colors.textTertiary),
            )
        }
    }
}

/// One mirror toggle row: label plus a Switch, matching the Trakt/SIMKL scrobble toggle rows above.
@Composable
private fun MirrorToggleRow(label: String, checked: Boolean, onCheckedChange: (Boolean) -> Unit) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, style = VortXTheme.type.body, modifier = Modifier.fillMaxWidth(0.75f))
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}
