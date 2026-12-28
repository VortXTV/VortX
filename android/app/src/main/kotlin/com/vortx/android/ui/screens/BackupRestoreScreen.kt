package com.vortx.android.ui.screens

import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Context
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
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
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import com.vortx.android.VortXApplication
import com.vortx.android.backup.SettingsBackup
import com.vortx.android.backup.SettingsRestorePreview
import com.vortx.android.backup.SettingsRestoreRequest
import com.vortx.android.backup.makeLocalSettingsBackup
import com.vortx.android.backup.readSettingsDocument
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.ui.CheckedCreateDocument
import com.vortx.android.ui.CheckedOpenDocument
import com.vortx.android.ui.badges.rememberBadgeSession
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// Local files contain portable settings only. Account restore owns profiles and watch history.
private class PendingExport(val bytes: ByteArray, val isCurrent: () -> Boolean)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BackupRestoreScreen(onBack: () -> Unit, modifier: Modifier = Modifier) {
    val context = LocalContext.current
    val appContext = context.applicationContext
    val app = appContext as? VortXApplication
    val scope = rememberCoroutineScope()
    val prefs = remember(appContext) {
        appContext.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
    }

    // The last outcome, shown inline (the settings surface has no snackbar; an inline line says the same
    // and, for import, keeps the result readable rather than dismissing it).
    var status by remember { mutableStateOf<String?>(null) }
    val badges = rememberBadgeSession()
    var pending by remember(badges.keys) { mutableStateOf<PendingExport?>(null) }
    // A recreated activity must never adopt a result for a chooser it did not open.
    var choosing by remember { mutableStateOf<SettingsRestoreRequest?>(null) }
    var preview by remember { mutableStateOf<SettingsRestorePreview?>(null) }
    var busy by remember { mutableStateOf(false) }

    val exportLauncher = rememberLauncherForActivityResult(
        CheckedCreateDocument("application/json"),
    ) { uri ->
        val payload = pending
        pending = null
        // A null uri is the viewer backing out of the picker: deliberately silent, they know they cancelled.
        if (uri == null || payload == null) {
            busy = false
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            status = runCatching {
                withContext(Dispatchers.IO) {
                    // "wt" (truncate) so re-exporting over an older, longer file leaves no trailing bytes past
                    // the new JSON (which would make a later import fail to parse).
                    check(uri.scheme == ContentResolver.SCHEME_CONTENT && payload.isCurrent())
                    context.contentResolver.openOutputStream(uri, "wt")?.use {
                        ensureActive()
                        check(payload.isCurrent())
                        it.write(payload.bytes)
                    } ?: error("Document unavailable")
                }
                "Settings backed up. Use your VortX account to restore profiles and watch history."
            }.getOrElse {
                if (it is CancellationException) throw it
                "Could not save the backup. Check your profile and try again."
            }
            busy = false
        }
    }

    val importLauncher = rememberLauncherForActivityResult(
        CheckedOpenDocument(),
    ) { uri ->
        val request = choosing ?: return@rememberLauncherForActivityResult
        choosing = null
        if (uri == null || uri.scheme != ContentResolver.SCHEME_CONTENT) {
            if (uri != null) status = "Choose a file from a document provider."
            busy = false
            return@rememberLauncherForActivityResult
        }
        scope.launch {
            try {
                val review = withContext(Dispatchers.IO) {
                    request.review {
                        context.contentResolver.openInputStream(uri)?.use { document ->
                            document.readSettingsDocument { ensureActive() }
                        } ?: error("Document unavailable")
                    }
                }
                if (review != null && review.isCurrent()) preview = review
                else status = "Choose a supported VortX settings backup for the current profile."
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: IllegalArgumentException) {
                status = "Choose a settings-only file. Restore profiles and watch history through your VortX account."
            } catch (_: Exception) {
                status = "Could not read that settings backup."
            } finally {
                busy = false
            }
        }
    }

    preview?.let { review ->
        fun dismiss() {
            review.discard()
            if (preview === review) preview = null
        }
        if (!review.isCurrent()) {
            LaunchedEffect(review) {
                dismiss()
                status = "Your profile changed. Choose the backup again."
            }
        } else AlertDialog(
            onDismissRequest = ::dismiss,
            title = { Text("Review settings backup") },
            text = { Text(review.summary, modifier = Modifier.verticalScroll(rememberScrollState())) },
            dismissButton = { TextButton(onClick = ::dismiss) { Text("Cancel") } },
            confirmButton = {
                if (review.accepted > 0) TextButton(onClick = {
                    if (preview === review && !busy) {
                        preview = null
                        busy = true
                        scope.launch {
                            try {
                                val restored = withContext(Dispatchers.IO) {
                                    review.confirm { values ->
                                        NativeSettingsFence.tryFlatSettingsMutation {
                                            ensureActive()
                                            applyRestore(prefs, values)
                                            true
                                        } == true
                                    }
                                }
                                status = if (restored) {
                                    "Settings restored. Other settings were left unchanged."
                                } else {
                                    "Restore unavailable. Check your profile and try again after account restore finishes."
                                }
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (_: Exception) {
                                status = "Could not restore settings."
                            } finally {
                                busy = false
                            }
                        }
                    }
                }) { Text("Restore settings") }
            },
        )
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Backup", style = VortXTheme.type.cardTitle) },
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
            SettingsSection(
                title = "Settings backup",
                footer = "Use your VortX account to restore profiles and watch history. " +
                    "Here you can import files that contain settings only.",
            ) {
                ActionRow(
                    icon = VortXIcons.download,
                    label = "Back up settings",
                    detail = "Save supported settings to a file. Restore profiles through your VortX account.",
                    enabled = !busy && preview == null,
                    onClick = {
                        if (busy || preview != null) return@ActionRow
                        busy = true
                        status = null
                        scope.launch {
                            try {
                                val bytes = withContext(Dispatchers.IO) {
                                    check(badges.isCurrent())
                                    makeLocalSettingsBackup(prefs.all, bundleId = appContext.packageName,
                                        badgeKeys = badges.backupKeys)
                                }
                                if (bytes == null || !badges.isCurrent()) {
                                    status = "No portable settings available for this profile."
                                    busy = false
                                    return@launch
                                }
                                pending = PendingExport(bytes, badges.isCurrent)
                                exportLauncher.launch(backupFileName())
                            } catch (_: ActivityNotFoundException) {
                                pending = null
                                busy = false
                                status = "No file picker is available. Install a compatible file manager or use another device."
                            } catch (cancelled: CancellationException) {
                                throw cancelled
                            } catch (_: Exception) {
                                pending = null
                                busy = false
                                status = "Could not prepare a backup for this profile."
                            }
                        }
                    },
                )
                ActionRow(
                    icon = VortXIcons.library,
                    label = "Restore from a backup",
                    detail = "Review the settings in a backup file before restoring.",
                    enabled = !busy && preview == null,
                    // "*/*", not "application/json": many file providers do not tag a user-saved .json as
                    // application/json, so restricting the picker to that type hides the very file we wrote.
                    onClick = {
                        if (busy || preview != null) return@ActionRow
                        val manager = app?.syncManager
                        val admission = manager?.captureLocalLibraryMutationAdmission()
                        if (admission == null || !badges.isCurrent() || badges.kids) {
                            status = "Restore is unavailable for this profile."
                            return@ActionRow
                        }
                        val request = SettingsRestoreRequest(
                            badgeKeys = badges.backupKeys,
                            admitAccount = admission,
                            viewerCurrent = { app.syncManager === manager && badges.isCurrent() },
                        )
                        choosing = request
                        busy = true
                        status = null
                        try {
                            importLauncher.launch(arrayOf("*/*"))
                        } catch (_: Exception) {
                            choosing = null
                            busy = false
                            status = "Could not open the file picker. Install a compatible file manager or use another device."
                        }
                    },
                )
            }

            status?.let { message ->
                Text(
                    message,
                    style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary),
                    modifier = Modifier.padding(horizontal = VortXTheme.spacing.xs),
                )
            }
        }
    }
}

/// Set-only merge into SharedPreferences, each value written back under its exact original type (the type
/// codes [SettingsBackup] recorded), so a later typed getter never hits a ClassCastException. Never clears.
private fun applyRestore(
    prefs: android.content.SharedPreferences,
    values: Map<String, SettingsBackup.BackupValue>,
) {
    val editor = prefs.edit()
    for ((key, value) in values) {
        when (value) {
            is SettingsBackup.BackupValue.Bool -> editor.putBoolean(key, value.value)
            is SettingsBackup.BackupValue.IntValue -> editor.putInt(key, value.value)
            is SettingsBackup.BackupValue.LongValue -> editor.putLong(key, value.value)
            is SettingsBackup.BackupValue.FloatValue -> editor.putFloat(key, value.value)
            is SettingsBackup.BackupValue.Str -> editor.putString(key, value.value)
            is SettingsBackup.BackupValue.StrSet -> editor.putStringSet(key, value.value)
        }
    }
    editor.apply()
}

private fun backupFileName(): String =
    "VortX-Backup-${SimpleDateFormat("yyyy-MM-dd", Locale.US).format(Date())}.json"

/// One tappable settings action: an icon, a label, and a detail line, the whole row a single button so a
/// screen reader announces one target and the disabled state is real rather than a colour that still taps.
@Composable
private fun ActionRow(
    icon: ImageVector,
    label: String,
    detail: String?,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    val colors = VortXTheme.colors
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(icon, contentDescription = null, tint = if (enabled) colors.accent else colors.textTertiary)
        Column(modifier = Modifier.fillMaxWidth()) {
            Text(
                label,
                style = VortXTheme.type.body.copy(
                    color = if (enabled) colors.textPrimary else colors.textTertiary,
                    fontWeight = FontWeight.SemiBold,
                ),
            )
            if (detail != null) {
                Text(detail, style = VortXTheme.type.label.copy(color = colors.textTertiary))
            }
        }
    }
}
