package com.vortx.android.ui.screens

import android.content.ContentResolver
import android.net.Uri
import androidx.activity.compose.LocalActivityResultRegistryOwner
import androidx.activity.result.ActivityResultRegistry
import androidx.activity.result.contract.ActivityResultContract
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.unit.dp
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import com.vortx.android.VortXApplication
import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.library.LibraryTransfer
import com.vortx.android.model.LibraryPortability
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.CheckedCreateDocument
import com.vortx.android.ui.CheckedOpenDocument
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.theme.NavigationBackIcon
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/// Settings > Library: export the active profile's saved titles + watch progress to a file, and import one
/// back. The Android port of the Apple settings library-transfer controls (`iOSSettingsView.swift:222-256`,
/// the `.fileExporter`/`.fileImporter` pair, and `:1437-1452` `exportActiveLibrary`).
///
/// WHY THIS SCREEN EXISTS: [LibraryPortability] (the wire format) and [LibraryTransfer] (the read/write half
/// over the engine + overlay) were both finished, reviewed and compiling with ZERO callers. The engine could
/// already produce portable items and merge them back; nothing in `ui/` could reach either, so the whole
/// feature was dead. This file is the missing piece and only that piece: the file picker that binds them. No
/// transfer logic lives here.
///
/// ORDERING, mirroring Apple exactly: Export SERIALIZES FIRST and only then presents the picker, so an empty
/// library reports "nothing to export" instead of writing an empty file that would look like a valid backup
/// and silently restore nothing later. Cancelling the picker is not a failure and says nothing.
///
/// PER-PROFILE INVARIANT: not re-derived here. [LibraryTransfer] owns the engine-vs-overlay routing on both
/// sides, and this screen only reports what it returns, including the one branch it cannot do yet (importing
/// into a guest profile), which is surfaced as its own message rather than folded into the generic skipped
/// copy, whose stated reason ("only standard catalog titles…") would be untrue for it.
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun LibraryTransferScreen(
    repo: CatalogRepository,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val app = context.applicationContext as? VortXApplication
    val registry = LocalActivityResultRegistryOwner.current?.activityResultRegistry
    val scope = rememberCoroutineScope()
    var status by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    var historyBusy by remember { mutableStateOf(false) }

    fun transfer(exporting: Boolean) {
        if (busy || historyBusy) return
        val profiles = ProfileStore.sharedOrNull()
        val roster = profiles?.pickerRoster?.value
        val profile = profiles?.active
        val access = profiles?.preparedPlaybackAccess
        val manager = app?.syncManager
        val admit = manager?.captureLocalLibraryMutationAdmission()
        if (app == null || manager == null || admit == null || profiles == null || profile == null ||
            access == null || roster == null || roster.needsSelection || roster.activeID != profile.id ||
            profile.isKids || repo !is NativeCatalogRepository) {
            status = "Library files require an active, unrestricted profile."
            return
        }
        // Capture the selected profile and account before any dispatcher hop. Returning to the
        // same profile after a switch must not revive an outstanding picker or provider write.
        fun selected() = profiles.preparedPlaybackAccess === access && profiles.active === profile &&
            app.isPickerRosterCurrent(manager, roster) && admit { true }
        busy = true
        status = null
        scope.launch {
            val changed = "The profile changed. Reopen Library to start again."
            val caller = currentCoroutineContext()
            fun current() = caller.isActive && selected()
            try {
                val authority = withContext(Dispatchers.IO) {
                    check(current())
                    try { repo.libraryTransferOwner().takeIf { it.current() } } catch (_: IllegalStateException) { null }
                }
                if (authority == null || authority.identity.profileId != profile.id || !current()) {
                    status = if (current()) "Library files require an active, unrestricted profile." else changed
                    return@launch
                }
                fun ownerCurrent() = current() && authority.current()
                // Prepare before CREATE_DOCUMENT. Never leave a misleading empty export.
                val payload = if (exporting) withContext(Dispatchers.IO) {
                    check(ownerCurrent())
                    val items = LibraryTransfer.exportActiveLibraryItems(repo, profiles, authority.identity)
                    check(ownerCurrent())
                    if (items.isEmpty()) null
                    else LibraryTransfer.encodeExport(items, profile.name).also { check(ownerCurrent()) }
                } else null
                if (!current()) {
                    status = changed
                    return@launch
                }
                if (exporting && payload == null) {
                    status = "Nothing to export. This profile has no saved titles yet."
                    return@launch
                }
                val filename = if (exporting) LibraryPortability.defaultFilename(profile.name) + ".json" else null
                val uri = try {
                    chooseLibraryDocument(registry, filename, ::current)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: RuntimeException) {
                    status = if (current()) "No compatible file picker is available. " +
                        "Enable a file manager or use another device." else changed
                    return@launch
                } ?: return@launch // Cancelled or retired. Never resolve a successor's URI.
                if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
                    status = "Choose a file with the system document picker."
                    return@launch
                }
                val message = withContext(Dispatchers.IO) {
                    check(ownerCurrent())
                    if (payload != null) {
                        LibraryTransfer.writeExport(payload, ::ownerCurrent) {
                            // Truncate an existing longer export and recheck after a slow open.
                            context.contentResolver.openOutputStream(uri, "wt")
                        }
                        "Library exported. Import it on another device or profile to bring these titles across."
                    } else {
                        val items = checkNotNull(context.contentResolver.openInputStream(uri)).use {
                            LibraryTransfer.readImport(it, ::ownerCurrent)
                        }
                        check(ownerCurrent())
                        val result = LibraryTransfer.importLibraryItems(repo, profiles, items, authority, ::current)
                        importMessage(result, profile.name)
                    }
                }
                status = if (current()) message else changed
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: LibraryTransfer.FileLimit) {
                status = if (current()) "Library files cannot exceed 16 MiB." else changed
            } catch (_: LibraryPortability.NotALibraryException) {
                status = if (current()) "This file is not a VortX library export." else changed
            } catch (_: Exception) {
                status = when {
                    !current() -> changed
                    exporting -> "Could not export the library. Check the profile and destination."
                    else -> "Could not import the library. Check the profile and file."
                }
            } finally {
                busy = false
            }
        }
    }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Library", style = VortXTheme.type.cardTitle) },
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
            WatchHistoryTransfer(repo, blocked = busy, onBusy = { historyBusy = it })

            SettingsSection(
                title = "Transfer",
                footer = "Export saves this profile's titles and progress in a file up to 16 MiB. " +
                    "Import adds supported titles without replacing your watch progress. " +
                    "No tracking service needed.",
            ) {
                LibraryActionRow(
                    label = "Export library",
                    detail = "Save this profile's titles and progress to a file.",
                    enabled = !busy && !historyBusy,
                    onClick = { transfer(exporting = true) },
                )
                LibraryActionRow(
                    label = "Import library",
                    detail = "Merge a library file from another device or profile.",
                    enabled = !busy && !historyBusy,
                    onClick = { transfer(exporting = false) },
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

/** A fresh registration per tap. A recreated screen cannot inherit an old URI or payload. */
internal suspend fun chooseLibraryDocument(
    registry: ActivityResultRegistry?,
    filename: String?,
    current: () -> Boolean,
): Uri? {
    suspend fun <I> pick(contract: ActivityResultContract<I, Uri?>, input: I): Uri? {
        val answer = CompletableDeferred<Uri?>()
        val launcher = checkNotNull(registry).register("library-" + UUID.randomUUID(), contract) {
            answer.complete(it)
        }
        try {
            if (!current()) return null
            launcher.launch(input)
            return answer.await()?.takeIf { current() }
        } finally {
            launcher.unregister()
            answer.cancel()
        }
    }
    return if (filename != null) pick(CheckedCreateDocument("application/json"), filename)
    else pick(CheckedOpenDocument(), arrayOf("application/json", "application/octet-stream", "text/plain"))
}

@Composable
internal fun LibraryActionRow(
    label: String,
    detail: String?,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    val colors = VortXTheme.colors
    var focused by remember { mutableStateOf(false) }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .onFocusChanged { focused = it.isFocused }
            .border(2.dp, if (enabled && focused) colors.accent else Color.Transparent,
                androidx.compose.foundation.shape.RoundedCornerShape(10.dp))
            // The whole row is one button (role + enabled on the row itself), so a screen reader announces
            // one target and the disabled state is real rather than a colour that still accepts taps.
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            VortXIcons.library,
            contentDescription = null,   // the label beside it already names the action
            tint = if (enabled) colors.accent else colors.textTertiary,
        )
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

/// The import outcome as one viewer-facing sentence. Mirrors the Apple message at `iOSSettingsView.swift:
/// 243-250`, including its singular/plural switch, plus the overlay branch Apple has no equivalent of.
private fun importMessage(result: LibraryTransfer.ImportResult, target: String): String {
    // Reported on its own terms: applied is 0 and skipped is everything, so the generic copy below would
    // blame the file's ids, which is not why they were skipped.
    if (result.overlayUnsupported) {
        return "Importing into a guest profile is not supported yet. Switch to the main profile to import."
    }
    val added = if (result.applied == 1) "1 title" else "${result.applied} titles"
    var message = "$added added to $target."
    if (result.skipped > 0) {
        val skipped = if (result.skipped == 1) "1 title was" else "${result.skipped} titles were"
        message += " $skipped skipped: only standard catalog titles can be added to the account library."
    }
    return message
}
