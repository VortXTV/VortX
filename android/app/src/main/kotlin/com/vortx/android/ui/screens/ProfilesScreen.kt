package com.vortx.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextFieldColors
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import com.vortx.android.BuildConfig
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.profile.ProfileCopyGroup
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.profile.ProfileSelectionRequest
import com.vortx.android.profile.ProfilePreferenceCopy
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.profile.captureProfileSelection
import com.vortx.android.ui.screens.profiles.profileCopyOptions
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.screens.profiles.ProfileAccentSection
import com.vortx.android.ui.screens.profiles.ProfileBackgroundSection
import com.vortx.android.ui.screens.profiles.ProfileCustomAvatarField
import com.vortx.android.ui.theme.VortXAccents
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.dialogControl
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.vortxGlass
import com.vortx.android.ui.viewmodel.NativeStreamingAccountViewModel
import kotlinx.coroutines.CancellationException

/// Settings > Profiles: the "Who's watching?" switcher plus create / rename / delete, the Android port of
/// the Apple `ProfilePickerView` + `ProfileEditorView` (`app/SourcesShared/ProfilesView.swift`).
///
/// WHY THIS SCREEN EXISTS: the whole multi-profile subsystem ([ProfileStore], the per-profile watch overlay,
/// the Kids source guard, per-profile source ranking) was wired end to end but UNREACHABLE — nothing in
/// `ui/` could switch the active profile, so it was permanently stuck on the owner. This is the missing entry
/// point and only that: it calls [ProfileStore.select] / [ProfileStore.add] / [ProfileStore.update] /
/// [ProfileStore.remove] and holds NO profile logic of its own. Every guarantee (owner singleton, union-merge,
/// tombstones, the never-poison overlay split) stays in the store.
///
/// NEVER-POISON: switching to a non-owner profile only moves the active selection + swaps in that profile's
/// private overlay ([ProfileStore.select] -> `overlay.activate`); it never reads or writes the account
/// library. The picker just changes who is active; the engine/library/Home refresh themselves off the switch listener + `onRebuildBoard` seam the
/// store already fires.
///
/// STORE OBSERVABILITY: [ProfileStore] mirrors Apple's `@Published` fields with plain main-thread fields (no
/// Flow), so this screen bumps a local [refresh] counter after every mutation to re-read `profiles` /
/// `activeID` — the same "wrap a non-observable singleton" pattern the rest of `ui/` uses for such stores.
///
/// SCOPE, honestly: a new profile is created as a SHARED profile (its own private watch history, synced
/// through the account). Binding a profile to its OWN separate VortX/Stremio account remains an account-layer
/// concern: a successful switch is emitted as a typed [ProfileSelectionRequest] so the host can complete its
/// exact `SwitchAccount` / `NeedsSignIn` handoff, while this settings surface never fabricates a session or
/// silently half-switches the account.
private data class ProfilesPinRequest(
    val profile: UserProfile,
    val nativeEditor: NativeStreamingAccountViewModel.Editor?,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ProfilesScreen(
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    onSelected: (ProfileSelectionRequest) -> Unit = {},
) {
    val nativeModel: NativeStreamingAccountViewModel? = run {
        val app = LocalContext.current.applicationContext as? VortXApplication
        val accounts = remember(app) { runCatching { app?.nativeStreamingAccounts() }.getOrNull() }
        if (accounts == null) null else viewModel(factory = NativeStreamingAccountViewModel.Creator(accounts))
    }
    DisposableEffect(nativeModel) { onDispose { nativeModel?.close() } }
    val nativeState = nativeModel?.state?.collectAsState()?.value
    if (nativeModel == null || nativeState == null) { ProfilesUnavailable(onBack, modifier); return }
    if (nativeState.loading) { ProfilesUnavailable(onBack, modifier, "Opening profiles…"); return }
    nativeState.formProfile?.let { profile ->
        NativeStreamingAccountForm(profile, nativeState, nativeModel::submit, nativeModel::close, modifier)
        return
    }
    if (!nativeState.mounted) {
        NativeStreamingSetup(nativeState, nativeModel::prepare, nativeModel::openPrepared, nativeModel::retryMigration, nativeModel::close, onBack, modifier)
        return
    }
    val store = ProfileStore.sharedOrNull()
    if (store == null) {
        // Fail-soft: before ProfileStore.init (or if it failed) there is no roster to manage. Mirror the
        // fail-soft boundary the rest of the app uses rather than crash the Settings surface.
        ProfilesUnavailable(onBack, modifier)
        return
    }

    // Bumped after any store mutation to force a fresh read of the plain (non-observable) store fields.
    var refresh by remember { mutableStateOf(0) }
    // Native setup/unavailable states return above; a missing native projection must never borrow the
    // device-local roster.
    val roster = nativeState.profiles
    val activeId = nativeState.activeID

    // The editor overlay (null = closed). Carries the profile being edited and whether it is brand-new; a new
    // draft is minted here so Save can route to add() vs update().
    var editorProfile by remember { mutableStateOf<UserProfile?>(null) }
    var editorIsNew by remember { mutableStateOf(false) }
    var nativeEditor by remember { mutableStateOf<NativeStreamingAccountViewModel.Editor?>(null) }
    // The PIN gate for switching INTO a locked profile (Apple `ProfilePickerView.pick` -> PinGateOverlay).
    var pinTarget by remember { mutableStateOf<ProfilesPinRequest?>(null) }
    // The last account-switch note, shown inline (see the SCOPE note in the header doc).
    var status by remember { mutableStateOf<String?>(null) }

    fun openEditor(profile: UserProfile, adding: Boolean) {
        val capture = nativeModel.captureEditor(profile, adding) ?: return
        nativeEditor = capture
        editorProfile = profile
        editorIsNew = adding
    }

    fun commitSwitch(
        profile: UserProfile,
        captured: NativeStreamingAccountViewModel.Editor?,
    ) {
        status = null
        if (captured == null) {
            status = "The profile changed. Unlock it again before switching."
            nativeModel.refresh(); refresh++
            return
        }
        var selectedOutcome: ProfileStore.SwitchOutcome? = null
        val committed = nativeModel.commitEditor(captured) {
            selectedOutcome = store.select(profile)
        } == true
        val outcome = selectedOutcome
        if (!committed || outcome == null) {
            status = "The profile changed. Unlock it again before switching."
            nativeModel.refresh(); refresh++
            return
        }
        try {
            val selected = checkNotNull(store.active?.takeIf { it.id == profile.id }) {
                "Choose the profile again."
            }
            val after = checkNotNull(nativeModel.captureSelection(selected)) {
                "Choose the profile again."
            }
            val nativeAdmission: (() -> Unit) -> Boolean = { action -> nativeModel.commitEditor(after, action) }
            onSelected(captureProfileSelection(store, profile, outcome, nativeAdmission = nativeAdmission))
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            status = "The profile changed. Unlock it again before switching."
        }
        nativeModel.refresh(); refresh++
    }

    val editing = editorProfile
    if (editing != null) {
        ProfileEditor(
            store = store,
            original = editing,
            isNew = editorIsNew,
            copyPreview = nativeEditor?.copyPreview,
            nativeCommit = nativeEditor?.let { editor -> { action -> nativeModel.commitEditor(editor, action) } },
            onDone = { editorProfile = null; refresh++; nativeModel.refresh() },
            onCancel = { editorProfile = null },
            modifier = modifier,
        )
        return
    }

    val rosterScroll = rememberScrollState()
    Box(modifier = modifier.fillMaxSize().background(VortXTheme.colors.canvas)) {
        if (pinTarget == null) Scaffold(
            containerColor = VortXTheme.colors.canvas,
            topBar = {
                TopAppBar(
                    colors = profileBarColors(),
                    title = { Text("Profiles", style = VortXTheme.type.cardTitle) },
                    navigationIcon = {
                        IconButton(onClick = onBack) { NavigationBackIcon(contentDescription = "Back") }
                    },
                )
            },
        ) { padding ->
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
                    .padding(VortXTheme.spacing.edge)
                    .verticalScroll(rosterScroll),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                SettingsSection(
                    title = "Who's watching",
                    footer = "Each profile keeps its own Continue Watching, library, and source ranking. A " +
                        "Kids profile hides adult and fake sources. Set a PIN to gate switching into a profile.",
                ) {
                    roster.forEach { profile ->
                        ProfileRow(
                            profile = profile,
                            isActive = profile.id == activeId,
                            onClick = {
                                if (profile.id == activeId) {
                                    // Editing is only allowed from within the profile itself (Apple's
                                    // isLocked guardrail); the active row therefore opens its own editor.
                                    openEditor(profile, false)
                                } else {
                                    val captured = nativeModel.captureSelection(profile)
                                    if (captured != null) {
                                        if (profile.hasPin) {
                                            pinTarget = ProfilesPinRequest(profile, captured)
                                        } else {
                                            commitSwitch(profile, captured)
                                        }
                                    }
                                }
                            },
                        )
                    }
                    AddProfileRow(onClick = {
                        val draft = ProfilePreferenceCopy.newDraft()
                        openEditor(draft, true)
                    })
                }

                nativeState.migration?.let {
                    SettingsSection(title = "Preserved account data", footer = if (it.watchlistPending > 0)
                        "Some Watchlist data has an unknown profile or invalid format and remains preserved without being assigned to Main. Correct the original backup before retrying. Your current native library remains usable."
                        else "Original history is preserved while exact episode inventories are unavailable. Your current native library remains usable.") {
                        EditorButton(if (nativeState.busy) "Retrying original sources…" else "Retry preserved data", !nativeState.busy, false,
                            onClick = { nativeModel.retryMigration() })
                        if (nativeState.busy) EditorButton("Cancel retry", true, false, onClick = { nativeModel.close() })
                    }
                }
                nativeState.streaming?.filter { it.profile.id == activeId }?.forEach { entry ->
                    SettingsSection(title = "This profile's streaming account", footer =
                        "Sign-in verifies this profile's Stremio identity and imports its independent library and add-ons. The VortX owner account is unchanged.") {
                        EditorButton("Sign in or change streaming account", true, false, onClick = { nativeModel.open(entry.profile.id) })
                        if (entry.pendingOverlay) Text(
                            "Historical profile data is preserved but still needs source attribution. Linking another account does not assign that history to it.",
                            style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary), modifier = Modifier.padding(VortXTheme.spacing.sm))
                    }
                }
                nativeState.message?.let { Text(it, style = VortXTheme.type.label) }

                status?.let { message ->
                    Text(
                        message,
                        style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.xs),
                    )
                }
            }
        }

        pinTarget?.let { target ->
            PinGateOverlay(
                profile = target.profile,
                onUnlock = {
                    pinTarget = null
                    commitSwitch(target.profile, target.nativeEditor)
                },
                onCancel = { pinTarget = null },
            )
        }
    }
}

/**
 * Reuses the Settings profile editor and its native admission boundary from the launch picker. The picker
 * supplies the exact profile snapshot and owns the return/roster refresh; this route owns only the temporary
 * native editor capture needed by [ProfileEditor].
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ProfilePickerEditorRoute(
    store: ProfileStore,
    original: UserProfile,
    isNew: Boolean,
    onDone: () -> Unit,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val nativeModel: NativeStreamingAccountViewModel? = run {
        val app = LocalContext.current.applicationContext as? VortXApplication
        val accounts = remember(app) { runCatching { app?.nativeStreamingAccounts() }.getOrNull() }
        if (accounts == null) null else viewModel(
            key = "profile-picker-editor",
            factory = NativeStreamingAccountViewModel.Creator(accounts),
        )
    }
    DisposableEffect(nativeModel) { onDispose { nativeModel?.close() } }
    val nativeState = nativeModel?.state?.collectAsState()?.value
    if (nativeState?.loading == true) {
        ProfilesUnavailable(onCancel, modifier, "Opening profile editor…")
        return
    }
    if (nativeModel == null || nativeState == null || !nativeState.mounted) {
        ProfilesUnavailable(onCancel, modifier)
        return
    }

    var captureAttempted by remember(nativeModel, original.id, isNew) {
        mutableStateOf(false)
    }
    var nativeEditor by remember(nativeModel, original.id, isNew) {
        mutableStateOf<NativeStreamingAccountViewModel.Editor?>(null)
    }
    LaunchedEffect(nativeModel, original.id, isNew) {
        nativeEditor = nativeModel.captureEditor(original, isNew)
        captureAttempted = true
    }
    if (!captureAttempted) {
        Box(modifier.fillMaxSize().background(VortXTheme.colors.canvas), contentAlignment = Alignment.Center) {
            Text("Opening profile editor…", style = VortXTheme.type.body)
        }
        return
    }
    if (nativeEditor == null) {
        ProfilesUnavailable(onCancel, modifier)
        return
    }

    ProfileEditor(
        store = store,
        original = original,
        isNew = isNew,
        copyPreview = nativeEditor?.copyPreview,
        nativeCommit = nativeEditor?.let { editor ->
            { action -> nativeModel.commitEditor(editor, action) }
        },
        onDone = { nativeModel.refresh(); onDone() },
        onCancel = onCancel,
        modifier = modifier,
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NativeStreamingSetup(state: NativeStreamingAccountViewModel.State, prepare: (String) -> NativeStreamingAccountViewModel.Prepared?,
                                 open: (NativeStreamingAccountViewModel.Prepared) -> Unit,
                                 retry: () -> Unit, cancel: () -> Unit,
                                 onBack: () -> Unit, modifier: Modifier) {
    var pinTarget by remember { mutableStateOf<NativeStreamingAccountViewModel.Prepared?>(null) }
    val setupScroll = rememberScrollState()
    Box(modifier.fillMaxSize().background(VortXTheme.colors.canvas)) {
        if (pinTarget == null) Scaffold(containerColor = VortXTheme.colors.canvas, topBar = { TopAppBar(colors = profileBarColors(), title = { Text("Set up profile accounts") },
            navigationIcon = { IconButton(onClick = onBack) { NavigationBackIcon("Back") } }) }) { padding ->
            Column(Modifier.fillMaxSize().padding(padding).padding(VortXTheme.spacing.edge).verticalScroll(setupScroll),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
                Text(if (state.migration != null) "Authenticated setup is preserved securely. Episode metadata, profile sign-ins, or Watchlist attribution may need attention; no blank replacement is created."
                    else if (state.streaming.isEmpty()) "Sign into your VortX account to load its authenticated profiles. No device-local roster will be imported automatically."
                    else "These profiles use independent streaming accounts. Verify each account before opening the native library; no blank replacement is created.",
                    style = VortXTheme.type.body)
                state.migration?.let {
                    EditorButton(if (state.busy) "Retrying original sources…" else "Retry preserved data", !state.busy, false, onClick = retry)
                    if (state.busy) EditorButton("Cancel retry", true, false, onClick = cancel)
                }
                state.streaming.filter { it.pendingImport }.forEach { entry ->
                    SettingsSection(title = entry.profile.name, footer = "Historical data stays preserved and pending until its original source can be verified.") {
                        EditorButton("Sign in to this profile", true, false, onClick = {
                            prepare(entry.profile.id)?.let { captured ->
                                if (captured.profile.hasPin) pinTarget = captured else open(captured)
                            }
                        })
                    }
                }
                state.message?.let { Text(it, style = VortXTheme.type.label) }
            }
        }
        pinTarget?.let { captured -> PinGateOverlay(captured.profile, onUnlock = { pinTarget = null; open(captured) }, onCancel = { pinTarget = null }) }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NativeStreamingAccountForm(profile: UserProfile, state: NativeStreamingAccountViewModel.State,
                                       submit: (String, String) -> Unit, close: () -> Unit, modifier: Modifier) {
    // Deliberately not rememberSaveable: passwords are never placed in Bundle/saved state.
    var email by remember(profile.id) { mutableStateOf("") }
    var password by remember(profile.id) { mutableStateOf("") }
    Scaffold(modifier, containerColor = VortXTheme.colors.canvas, topBar = { TopAppBar(colors = profileBarColors(), title = { Text("Sign in for ${profile.name}") },
        navigationIcon = { IconButton(onClick = { password = ""; close() }) { Icon(VortXIcons.close, "Cancel") } }) }) { padding ->
        Column(Modifier.fillMaxSize().padding(padding).imePadding().padding(VortXTheme.spacing.edge).verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md)) {
            Text("Use this profile's Stremio account. Its identity is verified before any library is imported. This does not sign the VortX owner into a different account.", style = VortXTheme.type.body)
            OutlinedTextField(email, { email = it }, label = { Text("Email") }, singleLine = true,
                enabled = !state.busy, colors = profileFieldColors(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email), modifier = Modifier.fillMaxWidth())
            OutlinedTextField(password, { password = it }, label = { Text("Password") }, singleLine = true,
                enabled = !state.busy, colors = profileFieldColors(), visualTransformation = PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), modifier = Modifier.fillMaxWidth())
            state.message?.let { Text(it, style = VortXTheme.type.label.copy(color = VortXTheme.colors.danger)) }
            EditorButton(if (state.busy) "Verifying account…" else "Verify and link account",
                !state.busy && email.isNotBlank() && password.isNotEmpty(), true, onClick = {
                    val submitted = password
                    password = ""
                    submit(email, submitted)
                })
        }
    }
}

/// One profile in the switcher: an accent disc with the avatar (lock badge when PIN-gated), the name with a
/// Kids badge, and a status line. The active profile carries a check and opens its editor on tap; every other
/// profile switches on tap (through the PIN gate when locked).
@Composable
private fun ProfileRow(profile: UserProfile, isActive: Boolean, onClick: () -> Unit) {
    val colors = VortXTheme.colors
    val action = if (isActive) colors.glassAction(VortXGlass.chipSelectedAlpha, backdrop = colors.canvas)
        else colors.dialogControl()
    val marks = buildList {
        if (isActive) add("Active")
        if (profile.isKids) add("Kids")
        if (profile.hasPin) add("Locked")
    }
    val subtitle = (marks + (if (isActive) "tap to edit" else "tap to switch")).joinToString("  ·  ")
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .profileControl(action, enabled = true, onClick = onClick)
            .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        ProfileDisc(profile)
        Column(modifier = Modifier.weight(1f)) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
                Text(
                    profile.name.ifBlank { "Profile" },
                    style = VortXTheme.type.cardTitle.copy(color = action.ink, shadow = VortXGlass.shadowForInk(action.ink), fontWeight = FontWeight.SemiBold),
                )
                if (profile.isKids) KidsBadge()
            }
            Text(subtitle, style = VortXTheme.type.label.copy(color = action.ink, shadow = VortXGlass.shadowForInk(action.ink)))
        }
        when {
            isActive -> Icon(VortXIcons.checkmarkCircle, contentDescription = "Active profile", tint = action.ink)
            profile.hasPin -> Icon(VortXIcons.lock, contentDescription = "Locked", tint = action.ink)
        }
    }
}

/// The accent-tinted avatar disc. The color is the profile's OWN accent ([UserProfile.accentID]) resolved
/// through the shared [VortXAccents] table, so the picker reads the same per-profile color the Apple picker
/// paints. A PIN-gated profile carries a small lock badge at the corner.
@Composable
private fun ProfileDisc(profile: UserProfile) {
    val accent = VortXAccents.byId(profile.accentID).base
    Box(contentAlignment = Alignment.Center) {
        Box(
            modifier = Modifier
                .size(52.dp)
                .clip(CircleShape)
                .background(accent.copy(alpha = 0.26f)),
            contentAlignment = Alignment.Center,
        ) {
            Text(profile.avatar, style = VortXTheme.type.sectionTitle)
        }
        if (profile.hasPin) {
            Box(
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .size(20.dp)
                    .clip(CircleShape)
                    .background(VortXTheme.colors.surface3),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    VortXIcons.lock,
                    contentDescription = null,
                    tint = VortXTheme.colors.textSecondary,
                    modifier = Modifier.size(12.dp),
                )
            }
        }
    }
}

/// A small "Kids" pill beside a Kids profile's name (the explicit badge the picker calls for).
@Composable
private fun KidsBadge() {
    val action = VortXTheme.colors.glassAction()
    Box(
        modifier = Modifier
            .clip(CircleShape)
            .background(action.fill)
            .padding(horizontal = VortXTheme.spacing.xs, vertical = 2.dp),
    ) {
        Text("Kids", style = VortXTheme.type.eyebrow.copy(color = action.ink, shadow = VortXGlass.shadowForInk(action.ink)))
    }
}

/// The "Add profile" row at the foot of the roster (Apple `AddProfileCard`).
@Composable
private fun AddProfileRow(onClick: () -> Unit) {
    val action = VortXTheme.colors.dialogControl()
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .profileControl(action, enabled = true, onClick = onClick)
            .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.sm),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .size(52.dp)
                .clip(CircleShape)
                .background(VortXTheme.colors.canvas),
            contentAlignment = Alignment.Center,
        ) {
            Icon(VortXIcons.add, contentDescription = null, tint = VortXTheme.colors.textPrimary)
        }
        Text("Add profile", style = VortXTheme.type.cardTitle.copy(color = action.ink, shadow = VortXGlass.shadowForInk(action.ink)))
    }
}

/// Create or rename a profile: name, avatar, an optional Kids flag (non-owner only), and an optional 4-digit
/// PIN. Works on a local draft; nothing persists until Save routes to [ProfileStore.add] (new) or
/// [ProfileStore.update] (existing). Delete (existing, non-owner, more than one profile) calls
/// [ProfileStore.remove]. Mirrors Apple `ProfileEditorView.save` / its Delete confirmation.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ProfileEditor(
    store: ProfileStore,
    original: UserProfile,
    isNew: Boolean,
    copyPreview: ProfilePreferenceCopy?,
    nativeCommit: (((() -> Unit)) -> Boolean)? = null,
    onDone: () -> Unit,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var name by remember { mutableStateOf(original.name) }
    var avatar by remember { mutableStateOf(original.avatar) }
    // "Type your own" avatar text is hoisted so tapping a grid emoji clears it (Apple sets customAvatar = "").
    var customAvatar by remember { mutableStateOf("") }
    // Per-profile appearance (Apple `ProfileAccentPicker` / `ProfileBackgroundPicker`). Written back into the
    // same `accentID` / `oled` roster fields Apple + web carry, so the color/background follows the profile
    // across devices; for the active profile the shells repaint live off `ProfileStore.activeProfile`.
    var manualAccent by remember { mutableStateOf<String?>(null) }
    var oled by remember { mutableStateOf(original.oled) }
    var isKids by remember { mutableStateOf(original.isKids) }
    var usesOwnAccount by remember { mutableStateOf(original.usesOwnAccount) }
    var saveError by remember { mutableStateOf<String?>(null) }
    // The PIN field only ever takes a NEW pin (stored pins are salted hashes, never shown). Empty + no
    // explicit remove = keep the existing pin, exactly like Apple's editor.
    var pinText by remember { mutableStateOf("") }
    var removePin by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }

    val copyRestricted = isKids || pinText.isNotEmpty() || usesOwnAccount
    val options = if (isNew) profileCopyOptions(copyPreview, copyRestricted) else null
    val inherit = isNew && !copyRestricted && manualAccent == null && copyPreview?.inheritedAccent != null
    val accentId = manualAccent ?: options?.inheritedAccent ?: original.accentID
    var groups by remember(original.id, copyRestricted) { mutableStateOf(emptySet<ProfileCopyGroup>()) }
    val copyFailure = stringResource(R.string.profile_copy_failed)
    val canSave = name.trim().isNotEmpty() && (pinText.isEmpty() || pinText.length == 4)
    val canDelete = !isNew && !original.isOwner && store.profiles.size > 1

    fun save() {
        val trimmed = name.trim()
        var draft = original.copy(
            name = trimmed,
            avatar = avatar,
            accentID = accentId,
            oled = oled,
            // The owner is the account's main profile; it can never be a Kids profile (guarded here as well
            // as by hiding the row below).
            isKids = if (original.isOwner) false else isKids,
            usesOwnAccount = if (!original.isOwner) usesOwnAccount else original.usesOwnAccount,
        )
        draft = when {
            removePin -> draft.copy(pin = null)
            pinText.isNotEmpty() -> draft.copy(pin = UserProfile.pinHash(pinText, draft.id))
            else -> draft
        }
        if (nativeCommit?.invoke {
                when {
                    !isNew -> store.update(draft)
                    groups.isEmpty() && !inherit -> store.add(draft)
                    else -> store.addWithPreferences(draft, checkNotNull(copyPreview), groups)
                }
            } != true) {
            saveError = if (groups.isNotEmpty() || inherit) copyFailure
                else "Profile changes could not be confirmed. Reopen the account before trying again."
            return
        }
        onDone()
    }

    val editorScroll = rememberScrollState()
    BackHandler(onBack = onCancel)
    if (confirmDelete && canDelete) {
        BackHandler { confirmDelete = false }
        Box(modifier.fillMaxSize().background(VortXTheme.colors.canvas), contentAlignment = Alignment.Center) {
            Column(
                modifier = Modifier.widthIn(max = 480.dp).verticalScroll(rememberScrollState()).padding(VortXTheme.spacing.edge),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                Text("Delete " + original.name + "?", style = VortXTheme.type.sectionTitle)
                Text("This removes the settings and watch history for this profile.", style = VortXTheme.type.body)
                EditorButton("Keep", enabled = true, prominent = false, onClick = { confirmDelete = false })
                EditorButton("Delete", enabled = true, prominent = false, destructive = true, onClick = {
                    if (nativeCommit?.invoke { store.remove(original) } == true) onDone()
                    else {
                        confirmDelete = false
                        saveError = "The profile changed. Reopen its editor before deleting."
                    }
                })
            }
        }
        return
    }
    Scaffold(
        modifier = modifier,
        containerColor = VortXTheme.colors.canvas,
        topBar = {
            TopAppBar(
                colors = profileBarColors(),
                title = {
                    Text(if (isNew) "New profile" else "Edit ${original.name}", style = VortXTheme.type.cardTitle)
                },
                navigationIcon = {
                    IconButton(onClick = onCancel) { Icon(VortXIcons.close, contentDescription = "Cancel") }
                },
            )
        },
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .imePadding()
                .padding(VortXTheme.spacing.edge)
                .verticalScroll(editorScroll),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        ) {
            SettingsSection(title = "Name", footer = null) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    singleLine = true,
                    placeholder = { Text("Name", style = VortXTheme.type.body) },
                    colors = profileFieldColors(),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
                )
            }

            SettingsSection(title = "Avatar", footer = null) {
                FlowRow(
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
                    horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                    verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
                ) {
                    AVATARS.forEach { emoji ->
                        Chip(dialog = true, label = emoji, selected = emoji == avatar, onClick = { avatar = emoji; customAvatar = "" })
                    }
                }
                ProfileCustomAvatarField(
                    text = customAvatar,
                    currentAvatar = avatar,
                    onTextChange = { customAvatar = it },
                    onAvatarPicked = { avatar = it },
                )
            }

            if (options != null) {
                if (options.rows.isEmpty()) {
                    Text(options.message, style = VortXTheme.type.label,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                } else SettingsSection(title = stringResource(R.string.profile_copy_title), footer = options.message) {
                    options.rows.forEach { option ->
                        ToggleRow(option.label, option.detail, option.group in groups) { selected ->
                            groups = if (selected) groups + option.group else groups - option.group
                        }
                    }
                }
            }
            if (ProfileCopyGroup.APPEARANCE !in groups) {
                ProfileAccentSection(selectedId = accentId, onSelect = { manualAccent = it })
                ProfileBackgroundSection(oled = oled, onOled = { oled = it })
            }

            if (!original.isOwner) {
                SettingsSection(
                    title = "Kids",
                    footer = if (isKids) {
                        "Hides adult and CAM/fake sources from this profile. For a full lock, set a PIN on " +
                            "your own profile so it can't be opened from here."
                    } else {
                        null
                    },
                ) {
                    ToggleRow(
                        label = "Kids profile",
                        detail = "Parental content guard for this profile.",
                        checked = isKids,
                        onCheckedChange = { isKids = it },
                    )
                }
            } else {
                Text(
                    "The main profile. It uses your account's own watch history, like before profiles existed.",
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.xs),
                )
            }

            SettingsSection(
                title = "PIN",
                footer = "A parental gate, not a password. It is needed to switch INTO this profile.",
            ) {
                OutlinedTextField(
                    value = pinText,
                    onValueChange = {
                        pinText = it.filter(Char::isDigit).take(4)
                        removePin = false
                    },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.NumberPassword),
                    visualTransformation = PasswordVisualTransformation(),
                    placeholder = {
                        Text(
                            if (original.hasPin) "PIN set. Enter a new one to change it" else "4 digits, empty for none",
                            style = VortXTheme.type.body,
                        )
                    },
                    colors = profileFieldColors(),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
                )
                if (original.hasPin && !removePin) {
                    Row(modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs)) {
                        Chip(dialog = true, label = "Remove PIN", selected = false, onClick = { removePin = true; pinText = "" })
                    }
                } else if (removePin) {
                    Text(
                        "PIN will be removed on Save.",
                        style = VortXTheme.type.label.copy(color = VortXTheme.colors.textTertiary),
                        modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
                    )
                }
            }

            if (!original.isOwner) {
                SettingsSection(title = "Streaming library", footer = "Own account creates a separate, pending sign-in. Shared keeps this profile's separate watch history with the owner's add-ons. Existing account slots are retained when switching.") {
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
                        modifier = Modifier.padding(VortXTheme.spacing.sm),
                    ) {
                        Chip(dialog = true, label = "Shared", selected = !usesOwnAccount, onClick = { usesOwnAccount = false })
                        Chip(dialog = true, label = "Own account", selected = usesOwnAccount, onClick = { usesOwnAccount = true })
                    }
                }
            }
            saveError?.let { Text(it, style = VortXTheme.type.label.copy(color = VortXTheme.colors.danger),
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) }
            EditorButton(label = "Save", enabled = canSave, prominent = true, onClick = { save() })
            if (canDelete) {
                EditorButton(
                    label = "Delete profile",
                    enabled = true,
                    prominent = false,
                    destructive = true,
                    onClick = { confirmDelete = true },
                )
            }
        }
    }
}

@Composable
private fun Modifier.profileControl(
    action: VortXGlass.Action,
    enabled: Boolean,
    destructive: Boolean = false,
    onClick: () -> Unit,
): Modifier {
    var focused by remember { mutableStateOf(false) }
    return heightIn(min = 48.dp)
        .vortxGlass(
            shape = VortXShapes.control,
            fill = action.fill,
            activeFill = when {
                focused -> action.ink
                destructive -> VortXTheme.colors.danger
                else -> null
            },
            shadow = VortXGlass.Shadow.disc,
        )
        .onFocusChanged { focused = it.isFocused }
        .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
}

@Composable
internal fun EditorButton(
    label: String,
    enabled: Boolean,
    prominent: Boolean,
    modifier: Modifier = Modifier,
    destructive: Boolean = false,
    onClick: () -> Unit,
) {
    val colors = VortXTheme.colors
    val action = if (prominent && enabled) colors.glassAction(backdrop = colors.canvas) else colors.dialogControl()
    Box(
        modifier = modifier
            .fillMaxWidth()
            .profileControl(action, enabled, destructive, onClick)
            .padding(horizontal = VortXTheme.spacing.md, vertical = VortXTheme.spacing.sm),
        contentAlignment = Alignment.Center,
    ) {
        Text(label, style = VortXTheme.type.body.copy(color = action.ink, shadow = VortXGlass.shadowForInk(action.ink), fontWeight = FontWeight.SemiBold))
    }
}

@Composable
private fun PinGateOverlay(profile: UserProfile, onUnlock: () -> Unit, onCancel: () -> Unit) {
    BackHandler(onBack = onCancel)
    PinGate(profile, onUnlock, onCancel)
}

/// Fallback when the store is not up: the Profiles surface stays reachable but reports honestly, matching the
/// fail-soft boundary the rest of the app uses (an engine/store problem degrades, never crashes).
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ProfilesUnavailable(onBack: () -> Unit, modifier: Modifier,
                                message: String = "Profiles are not available right now.") {
    Scaffold(
        modifier = modifier,
        containerColor = VortXTheme.colors.canvas,
        topBar = {
            TopAppBar(
                colors = profileBarColors(),
                title = { Text("Profiles", style = VortXTheme.type.cardTitle) },
                navigationIcon = {
                    IconButton(onClick = onBack) { NavigationBackIcon(contentDescription = "Back") }
                },
            )
        },
    ) { padding ->
        Column(modifier = Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(VortXTheme.spacing.edge)) {
            Text(
                message,
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun profileBarColors() = TopAppBarDefaults.topAppBarColors(
    containerColor = VortXTheme.colors.canvas,
    scrolledContainerColor = VortXTheme.colors.canvas,
)

@Composable
internal fun profileFieldColors(): TextFieldColors {
    val action = VortXTheme.colors.dialogControl()
    return OutlinedTextFieldDefaults.colors(
        focusedContainerColor = action.fill,
        unfocusedContainerColor = action.fill,
        focusedBorderColor = action.ink,
        unfocusedBorderColor = action.ink.copy(alpha = 0.5f),
        focusedTextColor = action.ink,
        unfocusedTextColor = action.ink,
        focusedLabelColor = action.ink,
        unfocusedLabelColor = action.ink,
        cursorColor = action.ink,
    )
}

/// The avatar palette, byte-for-byte with Apple `ProfileEditorView.avatars` so a profile's emoji reads the
/// same on every surface.
private val AVATARS = listOf(
    "🍿", "🎬", "👑", "🦊", "🐼", "🚀", "🌊", "🔥",
    "🎮", "🐉", "👻", "🤖", "🎧", "🌸", "🦁", "⚡️",
)
