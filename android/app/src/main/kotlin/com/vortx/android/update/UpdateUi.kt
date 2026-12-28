package com.vortx.android.update

import android.content.SharedPreferences
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.BuildConfig
import com.vortx.android.R
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun installedUpdateVersion(): String = stringResource(
    R.string.update_notices_installed,
    BuildConfig.VERSION_NAME,
    BuildConfig.VERSION_CODE,
    BuildConfig.FLAVOR.replaceFirstChar { it.uppercase() },
)

@Composable
private fun Modifier.noticeFocus(): Modifier {
    var focused by remember { mutableStateOf(false) }
    return onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.card) else Modifier)
}

/** One focus target for touch, keyboard, TalkBack and the TV remote. */
@Composable
internal fun UpdateNoticeSetting() {
    val store = ProfileStore.sharedOrNull() ?: return
    val active by store.activeProfile.collectAsStateWithLifecycle()
    if (active?.isKids != false || store.needsPicker) return
    val context = LocalContext.current
    val settings = remember(context) { UpdateChecker.noticeSettings(context) }
    var include by remember(settings) { mutableStateOf(UpdateChecker.includeBetaNotices(settings)) }
    DisposableEffect(settings) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { prefs, _ ->
            include = UpdateChecker.includeBetaNotices(prefs)
        }
        settings.registerOnSharedPreferenceChangeListener(listener)
        onDispose { settings.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val colors = VortXTheme.colors
    Row(
        modifier = Modifier.fillMaxWidth()
            .clip(VortXShapes.card)
            .background(colors.control)
            .noticeFocus()
            .toggleable(include, role = Role.Switch) { next ->
                if (!store.needsPicker && store.active?.isKids == false) {
                    UpdateChecker.setIncludeBetaNotices(settings, next)
                }
            }
            .padding(VortXTheme.spacing.md),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            Text(stringResource(R.string.update_notices_include_beta), style = VortXTheme.type.cardTitle)
            Text(
                stringResource(if (include) R.string.update_notices_with_beta else R.string.update_notices_stable_only),
                style = VortXTheme.type.label.copy(color = colors.textSecondary),
            )
        }
        Switch(checked = include, onCheckedChange = null)
    }
}

@Composable
private fun updateTitle(release: UpdateChecker.Release) = stringResource(
    if (release.isPrerelease) R.string.update_notices_beta_available else R.string.update_notices_available,
)

/**
 * The passive "update available" banner, shared by the phone Settings screen and the TV About section. Reads
 * [UpdateChecker.available] and renders nothing when up to date (or when the user dismissed this build), so a
 * caller places it unconditionally.
 *
 * Review opens the existing notes. Only an explicit action inside [UpdatePromptDialog] can download an APK.
 */
@Composable
fun UpdateAvailableBanner(modifier: Modifier = Modifier) {
    val release by UpdateChecker.available.collectAsStateWithLifecycle()
    val current = release ?: return
    val colors = VortXTheme.colors
    Row(
        modifier = modifier
            .fillMaxWidth()
            .clip(VortXShapes.card)
            .background(colors.control)
            .noticeFocus()
            .clickable(role = Role.Button) { UpdateChecker.review(current) }
            .padding(horizontal = VortXTheme.spacing.md, vertical = VortXTheme.spacing.sm),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(VortXIcons.download, contentDescription = null, tint = colors.accent)
        Column(modifier = Modifier.weight(1f)) {
            Text(
                updateTitle(current),
                style = VortXTheme.type.cardTitle.copy(color = colors.textPrimary),
            )
            Text(
                versionLine(current),
                style = VortXTheme.type.label.copy(color = colors.textSecondary),
            )
        }
        Text(
            stringResource(R.string.update_notices_review),
            style = VortXTheme.type.label.copy(
                color = colors.accent,
                fontWeight = FontWeight.SemiBold,
            ),
        )
    }
}

/**
 * Collects [UpdateChecker.prompt] and presents [UpdatePromptDialog] when a newer eligible build has not yet
 * been surfaced this launch. Placed once at the app root so the popup floats above whatever screen is
 * showing. Mirrors Apple's `.sheet(item: UpdateChecker.shared.prompt)`.
 */
@Composable
fun UpdatePromptHost() {
    val prompt by UpdateChecker.prompt.collectAsStateWithLifecycle()
    prompt?.let { release ->
        key(release.key) { UpdatePromptDialog(release = release) }
    }
}

/** Return unconsumed keys to the dialog so a remote can reach the actions at either edge. */
internal fun scrollUpdateNotes(key: Key, viewport: Int, scroll: (Float) -> Float): Boolean {
    val direction = when (key) {
        Key.DirectionUp, Key.PageUp -> -1
        Key.DirectionDown, Key.PageDown -> 1
        else -> return false
    }
    return viewport > 0 && scroll(direction * viewport * 0.65f) != 0f
}

/**
 * The modal "an update is available" popup, shared verbatim by the phone shell and the TV shell.
 *
 * Button semantics (SEC-07):
 *  - the PRIMARY button starts the secure download/verify pipeline and flips to "Install now" only once the
 *    artifact is fully verified; it hands off to the system installer via FileProvider, never to a browser;
 *  - "Later" dismisses for THIS PROCESS ONLY (the reminder returns next launch);
 *  - "Skip this version" durably suppresses exactly this build until a newer one ships.
 */
@Composable
fun UpdatePromptDialog(release: UpdateChecker.Release) {
    val colors = VortXTheme.colors
    val context = LocalContext.current.applicationContext
    val phase by UpdateChecker.installPhase.collectAsStateWithLifecycle()
    Dialog(onDismissRequest = { UpdateChecker.later() }) {
        Column(
            modifier = Modifier
                .clip(VortXShapes.card)
                .background(colors.control)
                .verticalScroll(rememberScrollState())
                .padding(VortXTheme.spacing.lg),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Icon(
                VortXIcons.download,
                contentDescription = null,
                tint = colors.accent,
                modifier = Modifier.padding(bottom = VortXTheme.spacing.xs),
            )
            Text(
                updateTitle(release),
                style = VortXTheme.type.sectionTitle.copy(color = colors.textPrimary),
            )
            Text(
                if (release.name.isBlank()) versionLine(release) else "${release.name}  ·  ${versionLine(release)}",
                style = VortXTheme.type.label.copy(color = colors.textSecondary),
            )
            if (release.notes.isNotBlank()) {
                val scroll = rememberScrollState()
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 220.dp)
                        .clip(VortXShapes.card)
                        .background(colors.control)
                        .noticeFocus()
                        .onPreviewKeyEvent { event ->
                            event.type == KeyEventType.KeyDown &&
                                scrollUpdateNotes(event.key, scroll.viewportSize, scroll::dispatchRawDelta)
                        }
                        .focusable()
                        .verticalScroll(scroll)
                        .padding(VortXTheme.spacing.sm),
                ) {
                    Text(release.notes, style = VortXTheme.type.body.copy(color = colors.textSecondary))
                }
            }
            when (val state = phase) {
                is UpdateChecker.InstallPhase.Failed -> Text(
                    state.reason,
                    style = VortXTheme.type.label.copy(color = colors.textSecondary),
                )
                is UpdateChecker.InstallPhase.Downloading -> Text(
                    "Downloading update… ${statePercent(state)}%",
                    style = VortXTheme.type.label.copy(color = colors.textSecondary),
                )
                else -> Unit
            }
            val ready = release.isReady(phase)
            Button(
                onClick = {
                    when {
                        ready -> UpdateChecker.launchInstall(context)
                        phase !is UpdateChecker.InstallPhase.Downloading -> UpdateChecker.prepareInstall(context)
                        else -> Unit // a download is already in flight; wait for its terminal phase
                    }
                },
                modifier = Modifier.fillMaxWidth(),
                enabled = phase !is UpdateChecker.InstallPhase.Downloading || ready,
                border = BorderStroke(1.dp, colors.accentBright),
                colors = ButtonDefaults.buttonColors(
                    containerColor = colors.control,
                    disabledContainerColor = colors.control,
                    contentColor = colors.textPrimary,
                ),
            ) {
                Text(
                    when {
                        ready -> "Install now"
                        phase is UpdateChecker.InstallPhase.Downloading -> "Downloading…"
                        else -> "Get the update"
                    },
                    style = VortXTheme.type.cardTitle,
                )
            }
            TextButton(onClick = { UpdateChecker.later() }, modifier = Modifier.fillMaxWidth()) {
                Text("Later", style = VortXTheme.type.label.copy(color = colors.textPrimary))
            }
            TextButton(onClick = { UpdateChecker.skipVersion(context) }, modifier = Modifier.fillMaxWidth()) {
                Text("Skip this version", style = VortXTheme.type.label.copy(color = colors.textSecondary))
            }
        }
    }
}

private fun versionLine(release: UpdateChecker.Release): String {
    val version = if (release.version.isBlank()) "" else "Version ${release.version}"
    val build = "build ${release.build}"
    return if (version.isBlank()) build else "$version ($build)"
}

private fun statePercent(state: UpdateChecker.InstallPhase.Downloading): Int =
    if (state.total > 0) ((state.received * 100) / state.total).toInt().coerceIn(0, 100) else 0
