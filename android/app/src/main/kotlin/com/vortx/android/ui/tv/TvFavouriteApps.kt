package com.vortx.android.ui.tv

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.focusGroup
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.core.graphics.drawable.toBitmap
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.tv.material3.Border
import androidx.tv.material3.ClickableSurfaceDefaults
import androidx.tv.material3.ExperimentalTvMaterial3Api
import androidx.tv.material3.Surface
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.home.HomeLayout
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import java.io.File
import kotlinx.coroutines.*

private class TvApp(val id: String, val label: String?, val icon: ImageBitmap? = null)

private fun leanback() = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LEANBACK_LAUNCHER)

private class FavouriteApps(val app: Context, val pins: TvAppPins, val scope: CoroutineScope) {
    var saved by mutableStateOf<List<TvApp>?>(null)
    var message by mutableIntStateOf(0)
    var busy by mutableStateOf(false)
    private val pm get() = app.packageManager

    // The unscoped Leanback query belongs exclusively to the open Add dialog.
    @Suppress("DEPRECATION")
    private fun activities(pkg: String?): List<ActivityInfo> {
        if (!pins.current()) return emptyList()
        return pm.queryIntentActivities(leanback().setPackage(pkg), 0).mapNotNull { match ->
            val info = match.activityInfo ?: return@mapNotNull null
            val owner = info.applicationInfo ?: return@mapNotNull null
            info.takeIf { TvAppPins.offered(info.id(), app.packageName, info.enabled && owner.enabled, info.exported,
                (owner.flags and ApplicationInfo.FLAG_SUSPENDED) != 0, info.permission) }
        }.distinctBy { it.id() }
    }

    private fun ActivityInfo.id() = ComponentName(packageName, name).flattenToString()

    private fun ActivityInfo.tile(): TvApp {
        val name = runCatching { loadLabel(pm).toString().trim().take(100).displayLabel(allowed = HomeLayout::validDisplayName) }.getOrNull()
        val icon = runCatching { loadIcon(pm).toBitmap(80, 80).asImageBitmap() }.getOrNull()
        return TvApp(id(), name?.takeIf { it.isNotBlank() } ?: packageName, icon)
    }

    private fun resolve(id: String) = runCatching {
        activities(id.substringBefore('/')).singleOrNull { it.id() == id }
    }.getOrNull()

    suspend fun choices(open: () -> Boolean): List<TvApp>? = withContext(Dispatchers.IO) {
        val existing = saved.orEmpty().map { it.id }
        if (!open()) return@withContext null
        val options = try { activities(null) } catch (_: Exception) { return@withContext null }
        options.filter { it.id() !in existing }.map {
            ensureActive()
            if (!pins.current() || !open()) return@withContext null
            it.tile()
        }.sortedBy { it.label?.lowercase() }
    }

    suspend fun reload() {
        val result = withContext(Dispatchers.IO) {
            pins.read()?.map {
                ensureActive()
                if (!pins.current()) return@withContext null
                resolve(it)?.tile() ?: TvApp(it, null)
            }
        }
        if (pins.current()) {
            saved = result
            if (result == null) message = R.string.tv_apps_failure
        }
    }

    fun edit(id: String, action: TvAppEdit) {
        val before = saved?.map { it.id } ?: return
        if (busy || !pins.current()) return
        busy = true
        scope.launch {
            val changed = withContext(Dispatchers.IO) { pins.edit(before, id, action) { resolve(it) != null } }
            message = if (changed) R.string.tv_apps_updated else R.string.tv_apps_failure
            reload()
            busy = false
        }
    }

    fun open(id: String, focus: TvAppReturn) {
        if (busy || !pins.current()) return
        busy = true
        scope.launch {
            val allowed = withContext(Dispatchers.IO) { pins.admits(id) { resolve(it) != null } }
            val launched = allowed && pins.current() && runCatching {
                app.startActivity(leanback().setComponent(checkNotNull(ComponentName.unflattenFromString(id)))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED))
            }.isSuccess
            if (launched) focus.launched(id) else if (pins.current()) {
                message = R.string.tv_apps_cannot_open
                reload()
            }
            busy = false
        }
    }
}

@Composable
private fun rememberFavouriteApps(): FavouriteApps? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    if ((LocalConfiguration.current.uiMode and Configuration.UI_MODE_TYPE_MASK) != Configuration.UI_MODE_TYPE_TELEVISION &&
        !app.packageManager.hasSystemFeature(PackageManager.FEATURE_LEANBACK)) return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    if (lifecycle.currentStateFlow.collectAsState().value != Lifecycle.State.RESUMED) return null
    val manager = app.syncManager ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val session = manager.sessionUiState.collectAsStateWithLifecycle().value
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, session) ?: return null
    val visit = profiles.preparedPlaybackChanges.collectAsStateWithLifecycle().value
    val profile = profiles.activeProfile.collectAsStateWithLifecycle().value ?: return null
    if (roster.account.id.isBlank() || profile.id.isBlank() || !profile.usesEngineHistory) return null
    return key(roster, visit, profile, lifecycle) {
        val scope = rememberCoroutineScope()
        val state = remember {
            val pins = TvAppPins({
                val owner = TvPinPrompt.digest(roster.account.id, profile.id)
                File(app.noBackupFilesDir, "tv-apps-$owner")
            }) {
                scope.isActive && lifecycle.currentStateFlow.value == Lifecycle.State.RESUMED &&
                    profiles.preparedPlaybackAccess === visit && profiles.active == profile &&
                    profiles.isUnrestrictedAdult(roster) && app.isPickerRosterCurrent(manager, roster)
            }
            FavouriteApps(app, pins, scope)
        }
        if (state.pins.current()) {
            LaunchedEffect(state) { state.reload() }
            state
        } else null
    }
}

@Composable
internal fun TvFavouriteAppsRow() {
    val visit = ProfileStore.sharedOrNull()?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value ?: return
    val focus = remember(visit) { TvAppReturn() }
    val state = rememberFavouriteApps() ?: return
    val apps = state.saved?.filter { it.label != null } ?: return
    var target by remember(state) { mutableStateOf(focus.consume(apps.map { it.id })) }
    if (state.message == R.string.tv_apps_cannot_open) AppMessage(state.message)
    if (apps.isEmpty()) return
    val scroll = rememberLazyListState(initialFirstVisibleItemIndex = apps.indexOfFirst { it.id == target } + 1)
    LazyRow(state = scroll, contentPadding = PaddingValues(horizontal = TvDimens.edge, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        item { AppHeading() }
        items(apps) { app ->
            val request = remember { FocusRequester() }
            if (app.id == target) LaunchedEffect(state) {
                withFrameNanos { }
                if (state.pins.current()) request.requestFocus()
                target = null
            }
            AppButton(app, R.string.tv_apps_open, Modifier.focusRequester(request)) { state.open(app.id, focus) }
        }
    }
}

@Composable
private fun AppHeading() {
    Text(stringResource(R.string.tv_apps_title), style = VortXTheme.type.cardTitle,
        modifier = Modifier.semantics { heading() })
}

@Composable
private fun AppMessage(message: Int) {
    Text(stringResource(message), style = VortXTheme.type.label,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

@OptIn(ExperimentalTvMaterial3Api::class)
@Composable
private fun AppButton(app: TvApp, action: Int, modifier: Modifier = Modifier, onClick: () -> Unit) {
    val label = app.label ?: return
    val description = stringResource(action, label)
    val colors = VortXTheme.colors
    Surface(onClick = onClick, modifier = modifier.widthIn(max = 240.dp).semantics {
        contentDescription = description
        role = Role.Button
    }, shape = ClickableSurfaceDefaults.shape(shape = VortXShapes.control),
        colors = ClickableSurfaceDefaults.colors(containerColor = colors.control, contentColor = colors.textPrimary,
            focusedContainerColor = colors.surface3, focusedContentColor = colors.textPrimary),
        scale = ClickableSurfaceDefaults.scale(focusedScale = if (VortXTheme.reducedMotion) 1f else 1.04f),
        border = ClickableSurfaceDefaults.border(focusedBorder = Border(
            BorderStroke(TvDimens.focusBorder, colors.accentBright), shape = VortXShapes.control))) {
        Row(Modifier.padding(horizontal = 14.dp, vertical = 8.dp).heightIn(min = 32.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            app.icon?.let { Image(it, null, Modifier.size(32.dp)) }
            Text(label, style = VortXTheme.type.label, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

@Composable
internal fun TvFavouriteAppsEditor() {
    val state = rememberFavouriteApps() ?: return
    val saved = state.saved
    var choosing by remember(state) { mutableStateOf(false) }
    val anchor = remember(state) { FocusRequester() }
    var restore by remember(state) { mutableStateOf(false) }
    fun close() {
        choosing = false
        restore = true
    }
    LaunchedEffect(restore, state.busy) {
        if (restore && !state.busy) {
            withFrameNanos { }
            if (state.pins.current() && state.saved != null) anchor.requestFocus()
            restore = false
        }
    }
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm)) {
        AppHeading()
        Text(stringResource(R.string.tv_apps_detail), style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary))
        if (state.message != 0) AppMessage(state.message)
        if (saved == null) return@Column
        val full = saved.size >= TvAppPins.LIMIT
        if (full) AppMessage(R.string.tv_apps_full)
        TvHomeEditorAction(stringResource(R.string.tv_apps_add), enabled = !full,
            modifier = Modifier.focusRequester(anchor)) { if (!state.busy && state.pins.current()) choosing = true }
        saved.forEachIndexed { index, app ->
            key(app.id) {
                val title = app.label ?: stringResource(R.string.tv_apps_missing, index + 1)
                Row(Modifier.fillMaxWidth().focusGroup(), verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(title, modifier = Modifier.weight(1f), style = VortXTheme.type.label,
                        maxLines = 2, overflow = TextOverflow.Ellipsis)
                    TvHomeEditorAction(stringResource(R.string.catalog_layout_move_up), index > 0,
                        description = stringResource(R.string.catalog_layout_move_up_description, title)) { state.edit(app.id, TvAppEdit.UP) }
                    TvHomeEditorAction(stringResource(R.string.catalog_layout_move_down), index < saved.lastIndex,
                        description = stringResource(R.string.catalog_layout_move_down_description, title)) { state.edit(app.id, TvAppEdit.DOWN) }
                    TvHomeEditorAction(stringResource(R.string.tv_apps_remove), true,
                        description = stringResource(R.string.tv_apps_unpin, title)) {
                        restore = true
                        state.edit(app.id, TvAppEdit.REMOVE)
                    }
                }
            }
        }
    }
    if (choosing) Dialog(onDismissRequest = ::close) {
        var options by remember { mutableStateOf<List<TvApp>?>(null) }
        var failed by remember { mutableStateOf(false) }
        val back = remember { FocusRequester() }
        LaunchedEffect(Unit) {
            back.requestFocus()
            options = state.choices { choosing }
            failed = options == null
        }
        Column(Modifier.fillMaxWidth().background(VortXTheme.colors.surface1, VortXShapes.control).padding(24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            AppHeading()
            TvHomeEditorAction(stringResource(android.R.string.cancel), true,
                modifier = Modifier.focusRequester(back), onClick = ::close)
            if (options.isNullOrEmpty()) AppMessage(when {
                failed -> R.string.tv_apps_failure
                options == null -> R.string.tv_apps_loading
                else -> R.string.tv_apps_empty
            })
            LazyColumn(contentPadding = PaddingValues(8.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                items(options.orEmpty()) { app ->
                    AppButton(app, R.string.tv_apps_pin) {
                        if (choosing) {
                            close()
                            state.edit(app.id, TvAppEdit.ADD)
                        }
                    }
                }
            }
        }
    }
}
