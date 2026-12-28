package com.vortx.android.ui.tv

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.BuildConfig
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.profile.ProfileCopyGroup
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfilePreferenceCopy
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.profile.ProfileSelectionRequest
import com.vortx.android.profile.captureProfileSelection
import com.vortx.android.profile.UserProfile
import com.vortx.android.ui.screens.profiles.profileCopyOptions
import com.vortx.android.ui.components.SingleLineFormField
import com.vortx.android.ui.screens.profiles.normalizeCustomAvatar
import com.vortx.android.ui.theme.VortXAccents
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.screens.profileFieldColors
import com.vortx.android.ui.theme.dialogControl
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.glassFill
import com.vortx.android.ui.theme.vortxControlLift
import com.vortx.android.ui.viewmodel.NativeStreamingAccountViewModel
import kotlinx.coroutines.CancellationException

/** Presentation adapter only: all durable roster, overlay and tombstone operations stay in ProfileStore. */
internal interface TvProfileGateway {
    data class Snapshot(val profiles: List<UserProfile>, val activeID: String?, val selectionPending: Boolean = false)
    class Admission internal constructor(
        val copyPreview: ProfilePreferenceCopy? = null,
        internal val commit: (() -> Unit) -> Boolean,
    )
    fun read(): Snapshot
    fun capture(profile: UserProfile, adding: Boolean = false, selection: Boolean = false): Admission?
    fun select(profile: UserProfile, admission: Admission): Result<ProfileSelectionRequest>
    fun save(profile: UserProfile, adding: Boolean, admission: Admission): Boolean
    fun saveCopy(profile: UserProfile, groups: Set<ProfileCopyGroup>, admission: Admission): Boolean = false
    fun remove(profile: UserProfile, admission: Admission): Boolean
}

/** Ordinary admission failures are actionable UI results; coroutine cancellation stays cancellation. */
private inline fun <T> tvProfileResult(block: () -> T): Result<T> = try {
    Result.success(block())
} catch (cancel: CancellationException) {
    throw cancel
} catch (error: Exception) {
    Result.failure(error)
}

internal fun legacyTvProfileAdmission(commit: (() -> Unit) -> Unit): TvProfileGateway.Admission =
    TvProfileGateway.Admission { action -> tvProfileResult { commit(action); true }.getOrDefault(false) }

/** Shared by the store adapter and its synthetic admission tests; retains the exact typed request. */
internal fun selectTvProfile(
    admission: TvProfileGateway.Admission,
    selection: () -> ProfileSelectionRequest,
): Result<ProfileSelectionRequest> = tvProfileResult {
    var request: ProfileSelectionRequest? = null
    check(admission.commit { request = selection() }) { "The profile changed. Open it again before switching." }
    checkNotNull(request)
}

internal class StoreTvProfileGateway(
    private val store: ProfileStore,
    private val native: NativeStreamingAccountViewModel?,
    private val admittedRoster: AdmittedPickerRoster? = null,
) : TvProfileGateway {
    override fun read(): TvProfileGateway.Snapshot {
        val state = native?.state?.value
        return TvProfileGateway.Snapshot(state?.profiles.orEmpty(), state?.activeID, store.selectionPending)
    }

    override fun capture(profile: UserProfile, adding: Boolean, selection: Boolean): TvProfileGateway.Admission? {
        val model = native ?: return null
        val editor = if (selection) model.captureSelection(profile) else model.captureEditor(profile, adding)
        val captured = editor ?: return null
        val expected = admittedRoster
        if (expected != null && (captured.target.runtime !== expected.mount || captured.account != expected.account)) return null
        return TvProfileGateway.Admission(captured.copyPreview) { action ->
            model.commitEditor(captured) {
                check(expected == null || store.pickerRoster.value === expected)
                action()
            }
        }
    }

    override fun select(profile: UserProfile, admission: TvProfileGateway.Admission): Result<ProfileSelectionRequest> =
        selectTvProfile(admission) {
            val outcome = store.select(profile)
            val after = checkNotNull(native?.captureSelection(checkNotNull(store.active)))
            check(admittedRoster == null ||
                (after.target.runtime === admittedRoster.mount && after.account == admittedRoster.account))
            captureProfileSelection(store, profile, outcome,
                nativeAdmission = { action -> checkNotNull(native).commitEditor(after, action) })
        }

    override fun save(profile: UserProfile, adding: Boolean, admission: TvProfileGateway.Admission): Boolean = admission.commit {
        if (adding) store.add(profile) else store.update(profile)
        val saved = checkNotNull(store.profiles.singleOrNull { it.id == profile.id })
        check(saved.name == profile.name && saved.avatar == profile.avatar && saved.accentID == profile.accentID &&
            saved.oled == profile.oled && saved.isKids == profile.isKids && saved.pin == profile.pin) {
            "Saved profile changes could not be read back"
        }
    }

    override fun saveCopy(profile: UserProfile, groups: Set<ProfileCopyGroup>, admission: TvProfileGateway.Admission) =
        admission.commit { store.addWithPreferences(profile, checkNotNull(admission.copyPreview), groups) }

    override fun remove(profile: UserProfile, admission: TvProfileGateway.Admission): Boolean = admission.commit {
        check(!profile.isOwner && store.profiles.size > 1) { "The main or last profile cannot be deleted" }
        store.remove(profile)
        check(store.profiles.none { it.id == profile.id })
    }
}

internal data class TvProfileGatewayPresentation(val gateway: TvProfileGateway?, val loading: Boolean)

/** Same native capture/commit admission as the phone editor. A missing mount never borrows a legacy roster. */
@Composable
internal fun rememberTvProfileGateway(admittedRoster: AdmittedPickerRoster? = null): TvProfileGatewayPresentation {
    val store = ProfileStore.sharedOrNull()
    val native: NativeStreamingAccountViewModel? = run {
        val app = LocalContext.current.applicationContext as? VortXApplication
        val accounts = remember(app) { runCatching { app?.nativeStreamingAccounts() }.getOrNull() }
        if (accounts == null) null else viewModel(key = "tv-profile-management", factory = NativeStreamingAccountViewModel.Creator(accounts))
    }
    DisposableEffect(native) { onDispose { native?.close() } }
    val state = native?.state?.collectAsState()?.value
    // Observe active edits as well as selection; native roster updates are observed above.
    store?.activeProfile?.collectAsState()?.value
    if (store == null || state?.mounted != true) return TvProfileGatewayPresentation(null, state?.loading == true)
    val gateway = remember(store, native, state, admittedRoster) { StoreTvProfileGateway(store, native, admittedRoster) }
    return TvProfileGatewayPresentation(gateway, false)
}

@Composable
fun TvProfilesScreen(onBack: () -> Unit, onSelected: (ProfileSelectionRequest) -> Unit, modifier: Modifier = Modifier) {
    val (gateway, loading) = rememberTvProfileGateway()
    if (gateway == null) {
        Column(modifier.fillMaxSize().background(VortXTheme.colors.canvas).verticalScroll(rememberScrollState()).padding(TvDimens.edge), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            Text(if (loading) "Opening profiles…" else "Profiles are unavailable. Open account setup, then try again.",
                style = VortXTheme.type.body)
            TvProfileButton("Back", idleAlpha = VortXGlass.navigationFillAlpha, dialog = true, onClick = onBack)
        }
        BackHandler(onBack = onBack)
        return
    }
    TvProfileManagement(gateway, onBack = onBack, onSelected = onSelected, modifier = modifier)
}

/** The actual TV route is injectable for synthetic gateway / Compose remote tests without an account. */
@Composable
internal fun TvProfileManagement(
    gateway: TvProfileGateway,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    onSelected: (ProfileSelectionRequest) -> Unit = {},
    startAdding: Boolean = false,
    startEditing: Boolean = false,
    returnAfterEditor: Boolean = false,
) {
    var refresh by remember { mutableStateOf(0) }
    val snapshot = gateway.read()
    var editing by remember { mutableStateOf<UserProfile?>(null) }
    var adding by remember { mutableStateOf(false) }
    var admission by remember { mutableStateOf<TvProfileGateway.Admission?>(null) }
    var pending by remember { mutableStateOf<Pair<UserProfile, TvProfileGateway.Admission>?>(null) }
    var message by remember { mutableStateOf<String?>(null) }
    var restoreKey by remember { mutableStateOf<String?>(null) }
    val listState = rememberLazyListState()
    val focus = remember { mutableMapOf<String, FocusRequester>() }
    fun requester(key: String) = focus.getOrPut(key) { FocusRequester() }

    fun edit(profile: UserProfile, isNew: Boolean) {
        val captured = gateway.capture(profile, adding = isNew)
        if (captured == null) { message = "The profile changed. Open it again before editing."; return }
        editing = profile; adding = isNew; admission = captured
        restoreKey = if (isNew) "add" else profile.id
    }
    fun add() = edit(ProfilePreferenceCopy.newDraft(), true)
    fun finishEditor() {
        editing = null; admission = null; refresh++
        if (returnAfterEditor) onBack()
        else if (restoreKey != "add" && gateway.read().profiles.none { it.id == restoreKey }) restoreKey = gateway.read().activeID ?: "add"
    }
    fun select(profile: UserProfile, captured: TvProfileGateway.Admission) {
        gateway.select(profile, captured).fold(onSuccess = onSelected, onFailure = {
            message = "The profile changed. Open it again before switching."
        })
        pending = null; restoreKey = profile.id; refresh++
    }

    LaunchedEffect(Unit) {
        when {
            startAdding -> add()
            startEditing -> snapshot.profiles.find { it.id == snapshot.activeID }?.let { edit(it, false) }
            else -> restoreKey = snapshot.activeID ?: "add"
        }
    }
    val original = editing
    if (original != null) {
        TvProfileEditor(gateway, original, adding, checkNotNull(admission), onDone = ::finishEditor, onBack = ::finishEditor, modifier = modifier)
        return
    }
    BackHandler(onBack = onBack)
    Box(modifier.fillMaxSize().background(VortXTheme.colors.canvas)) {
        if (pending == null) LazyColumn(state = listState, modifier = Modifier.fillMaxSize().padding(TvDimens.edge).testTag("tv-profile-list"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item { Text("Profiles", style = VortXTheme.type.sectionTitle) }
            item { Text("Select a profile to switch. Select the active profile to edit it.", style = VortXTheme.type.label) }
            items(snapshot.profiles, key = { it.id }) { profile ->
                TvProfileButton(
                    label = "${profile.avatar}  ${profile.name.ifBlank { "Profile" }}",
                    detail = listOfNotNull(if (profile.id == snapshot.activeID) "Active · Edit" else "Switch profile", if (profile.isKids) "Kids" else null, if (profile.hasPin) "PIN set" else null).joinToString(" · "),
                    modifier = Modifier.focusRequester(requester(profile.id)).testTag("tv-profile-${profile.id}"),
                    selectedTint = VortXTheme.colors.accent.takeIf { profile.id == snapshot.activeID },
                    dialog = true,
                    onClick = {
                        if (profile.id == snapshot.activeID) edit(profile, false) else {
                            val captured = gateway.capture(profile, selection = true)
                            if (captured == null) message = "The profile changed. Open it again before switching."
                            else if (profile.hasPin) { restoreKey = profile.id; pending = profile to captured }
                            else select(profile, captured)
                        }
                    },
                )
            }
            item { TvProfileButton("Add profile", modifier = Modifier.focusRequester(requester("add")).testTag("tv-profile-add"), dialog = true, onClick = ::add) }
            message?.let { item { Text(it, style = VortXTheme.type.label.copy(color = VortXTheme.colors.danger)) } }
            item { TvProfileButton("Back", idleAlpha = VortXGlass.navigationFillAlpha, dialog = true, onClick = onBack) }
        }
        pending?.let { (profile, captured) ->
            TvWhosWatchingPinGate(profile, onUnlock = { select(profile, captured) }, onCancel = { pending = null; refresh++ })
        }
    }
    LaunchedEffect(restoreKey, refresh, pending) {
        if (pending != null) return@LaunchedEffect
        val key = restoreKey ?: return@LaunchedEffect
        val index = snapshot.profiles.indexOfFirst { it.id == key }
        listState.scrollToItem(if (key == "add") snapshot.profiles.size + 2 else (index.coerceAtLeast(0) + 2))
        withFrameNanos { }
        runCatching { requester(key).requestFocus() }
        restoreKey = null
    }
}

@Composable
private fun TvProfileEditor(
    gateway: TvProfileGateway,
    original: UserProfile,
    adding: Boolean,
    admission: TvProfileGateway.Admission,
    onDone: () -> Unit,
    onBack: () -> Unit,
    modifier: Modifier,
) {
    val name = remember(original.id) { TextFieldState(original.name) }
    val avatar = remember(original.id) { TextFieldState(original.avatar) }
    var manualAccent by remember(original.id) { mutableStateOf<String?>(null) }
    var oled by remember(original.id) { mutableStateOf(original.oled) }
    var kids by remember(original.id) { mutableStateOf(original.isKids) }
    var pin by remember(original.id) { mutableStateOf("") }
    var removePin by remember(original.id) { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var confirming by remember { mutableStateOf(false) }
    val nameFocus = remember { FocusRequester() }
    val deleteFocus = remember { FocusRequester() }
    val cancelFocus = remember { FocusRequester() }
    var restoreDeleteFocus by remember { mutableStateOf(false) }
    val list = rememberLazyListState()
    val copyRestricted = kids || pin.isNotEmpty()
    val options = if (adding) profileCopyOptions(admission.copyPreview, copyRestricted) else null
    val inherit = adding && !copyRestricted && manualAccent == null && admission.copyPreview?.inheritedAccent != null
    val accent = manualAccent ?: options?.inheritedAccent ?: original.accentID
    var groups by remember(original.id, copyRestricted) { mutableStateOf(emptySet<ProfileCopyGroup>()) }
    val copyFailure = stringResource(R.string.profile_copy_failed)
    val canDelete = !adding && !original.isOwner && gateway.read().profiles.size > 1
    fun save() {
        var draft = original.copy(name = name.text.toString().trim(), avatar = avatar.text.toString().ifEmpty { original.avatar },
            accentID = accent, oled = oled, isKids = !original.isOwner && kids)
        draft = when {
            removePin -> draft.copy(pin = null)
            pin.length == 4 -> draft.copy(pin = UserProfile.pinHash(pin, original.id))
            else -> draft
        }
        val copying = adding && (groups.isNotEmpty() || inherit)
        val confirmed = if (copying) gateway.saveCopy(draft, groups, admission) else gateway.save(draft, adding, admission)
        if (confirmed) onDone()
        else error = if (copying) copyFailure else "Changes could not be confirmed. Reopen this profile before trying again."
    }
    BackHandler { if (confirming) { confirming = false; restoreDeleteFocus = true } else onBack() }
    Box(modifier.fillMaxSize().background(VortXTheme.colors.canvas)) {
        if (!confirming) LazyColumn(state = list, modifier = Modifier.fillMaxSize().padding(TvDimens.edge).testTag("tv-profile-editor-list"), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item { Text(if (adding) "New profile" else "Edit profile", style = VortXTheme.type.sectionTitle) }
            item {
                SingleLineFormField(name, "Name", tv = true,
                    modifier = Modifier.focusRequester(nameFocus).testTag("tv-profile-name"), colors = profileFieldColors())
            }
            item {
                SingleLineFormField(avatar, "Avatar · emoji or letter", tv = true,
                    modifier = Modifier.testTag("tv-profile-avatar").onFocusChanged {
                        // A new visit replaces the single glyph, including after the first edit.
                        if (it.isFocused) avatar.edit { selection = TextRange(0, length) }
                    },
                    colors = profileFieldColors(), input = InputTransformation {
                        val text = asCharSequence().toString()
                        val glyph = normalizeCustomAvatar(text)
                        if (glyph != null && glyph != text) replace(0, length, glyph)
                    })
            }
            if (options != null) {
                item { Text(stringResource(R.string.profile_copy_title), style = VortXTheme.type.cardTitle) }
                item { Text(options.message, style = VortXTheme.type.label) }
                items(options.rows, key = { "copy-${it.group}" }) { option ->
                    val selected = option.group in groups
                    TvProfileButton(option.label,
                        stringResource(if (selected) R.string.profile_copy_selected else R.string.profile_copy_off, option.detail),
                        modifier = Modifier.testTag("tv-profile-copy-${option.group}"),
                        selectedTint = VortXTheme.colors.accent.takeIf { selected }, dialog = true,
                        onClick = { groups = if (selected) groups - option.group else groups + option.group })
                }
            }
            if (ProfileCopyGroup.APPEARANCE !in groups) {
                item { Text("Accent", style = VortXTheme.type.cardTitle) }
                items(VortXAccents.curated, key = { it.id }) { option ->
                    TvProfileButton(option.label, if (accent == option.id) "Selected" else null,
                        selectedTint = option.base.takeIf { accent == option.id }, dialog = true, onClick = { manualAccent = option.id })
                }
                item { TvProfileButton("Background", if (oled) "OLED Black" else "Warm", dialog = true, onClick = { oled = !oled }) }
            }
            if (!original.isOwner) item(key = "profile-kids") {
                TvProfileButton("Kids profile", if (kids) "On · hides adult and CAM/fake sources" else "Off", dialog = true, onClick = { kids = !kids })
            }
            item(key = "profile-pin") {
                TvProfileButton("Profile PIN", when { removePin -> "Removed on Save"; pin.isNotEmpty() -> "New PIN: ${"•".repeat(pin.length)}"; original.hasPin -> "Set · select digits below to replace"; else -> "No PIN · select four digits below" }, dialog = true, onClick = { pin = ""; removePin = false })
            }
            // Numeric TV buttons keep PIN entry independent of soft-keyboard availability.
            items(listOf("123", "456", "789", "0"), key = { "pin-$it" }) { digits ->
                Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    digits.forEach { digit -> TvProfileButton(digit.toString(), modifier = Modifier.weight(1f), dialog = true, onClick = { if (pin.length < 4) { pin += digit; removePin = false } }) }
                }
            }
            item(key = "profile-pin-delete") { TvProfileButton("Delete PIN digit", dialog = true, onClick = { pin = pin.dropLast(1) }) }
            if (original.hasPin) item { TvProfileButton("Remove PIN", dialog = true, onClick = { removePin = true; pin = "" }) }
            item { Text("A new profile shares this account and keeps its own history. This editor keeps existing account bindings.", style = VortXTheme.type.label) }
            error?.let { item { Text(it, style = VortXTheme.type.label.copy(color = VortXTheme.colors.danger),
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }) } }
            item(key = "profile-save") { TvProfileButton("Save", enabled = name.text.isNotBlank() && (pin.isEmpty() || pin.length == 4), modifier = Modifier.testTag("tv-profile-save"), dialog = true, onClick = ::save) }
            if (canDelete) item {
                TvProfileButton("Delete profile", modifier = Modifier.focusRequester(deleteFocus).testTag("tv-profile-delete"), dialog = true, onClick = { confirming = true })
            } else if (!adding) item { Text("The main or last profile cannot be deleted.", style = VortXTheme.type.label) }
            item { TvProfileButton("Cancel", modifier = Modifier.testTag("tv-profile-cancel"), onClick = onBack) }
        }
        if (confirming) {
            Box(Modifier.fillMaxSize().background(VortXTheme.colors.canvas), contentAlignment = Alignment.Center) {
                Column(Modifier.widthIn(max = 560.dp).verticalScroll(rememberScrollState()).padding(24.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                    Text("Delete ${original.name}?", style = VortXTheme.type.cardTitle, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Text("This removes this profile and its saved profile data. Your other profiles stay available.", style = VortXTheme.type.body)
                    TvProfileButton("Keep profile", modifier = Modifier.focusRequester(cancelFocus), dialog = true, onClick = { confirming = false; restoreDeleteFocus = true })
                    TvProfileButton("Confirm delete", modifier = Modifier.testTag("tv-profile-confirm-delete"), dialog = true, onClick = {
                        if (gateway.remove(original, admission)) onDone()
                        else { confirming = false; error = "Deletion could not be confirmed. Reopen this profile before trying again."; restoreDeleteFocus = true }
                    })
                }
            }
        }
    }
    LaunchedEffect(Unit) { withFrameNanos { }; runCatching { nameFocus.requestFocus() } }
    LaunchedEffect(confirming, restoreDeleteFocus) {
        withFrameNanos { }
        if (confirming) runCatching { cancelFocus.requestFocus() }
        else if (restoreDeleteFocus) { runCatching { deleteFocus.requestFocus() }; restoreDeleteFocus = false }
    }
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
internal fun TvProfileButton(
    label: String,
    detail: String? = null,
    enabled: Boolean = true,
    modifier: Modifier = Modifier,
    idleAlpha: Float = VortXGlass.pillFillAlpha,
    selectedTint: Color? = null,
    dialog: Boolean = false,
    onClick: () -> Unit,
) {
    val colors = VortXTheme.colors
    val selection = if (enabled && selectedTint != null) colors.glassAction(VortXGlass.chipSelectedAlpha, selectedTint, backdrop = if (dialog) colors.canvas else null) else null
    val action = selection ?: if (dialog) colors.dialogControl() else null
    val fill = action?.fill ?: colors.glassFill(idleAlpha)
    val ink = action?.ink ?: colors.textPrimary
    Surface(onClick = onClick, enabled = enabled, modifier = modifier.fillMaxWidth().vortxControlLift(VortXShapes.control),
        shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(containerColor = fill, contentColor = ink,
            focusedContainerColor = fill, focusedContentColor = ink, disabledContainerColor = if (dialog) fill else colors.control),
        scale = ClickableSurfaceDefaults.scale(focusedScale = 1.02f),
        border = ClickableSurfaceDefaults.border(focusedBorder = Border(BorderStroke(if (dialog) 3.dp else 2.dp, action?.ink ?: colors.accentBright), shape = VortXShapes.control))) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp)) {
            Text(label, style = VortXTheme.type.body.copy(color = ink, shadow = VortXGlass.shadowForInk(ink)), maxLines = if (dialog) 2 else 1, overflow = TextOverflow.Ellipsis)
            detail?.let { Text(it, style = VortXTheme.type.label.copy(color = action?.ink ?: colors.textSecondary, shadow = VortXGlass.shadowForInk(ink)), maxLines = 2, overflow = TextOverflow.Ellipsis) }
        }
    }
}
