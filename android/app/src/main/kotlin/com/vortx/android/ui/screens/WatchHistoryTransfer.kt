package com.vortx.android.ui.screens

import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.VortXApplication
import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.engine.NativeHistoryTransfer
import com.vortx.android.engine.WatchHistoryFile
import com.vortx.android.engine.WatchHistoryFile.Format
import com.vortx.android.ui.CheckedCreateDocument
import com.vortx.android.ui.CheckedOpenDocument
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun WatchHistoryTransferScreen(repo: CatalogRepository, modifier: Modifier) {
    Column(modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(VortXTheme.spacing.edge)) {
        WatchHistoryTransfer(repo)
    }
}

// A picker and its payload belong to a single composition. Reopening Settings cannot consume an
// old result or silently move somebody else's history across profiles. Never save file data in a Bundle.
private sealed interface HistoryResult
private sealed interface HistoryPicker : HistoryResult {
    class Import(val trakt: Boolean = false) : HistoryPicker
    class Export(val format: Format, val file: NativeHistoryTransfer.Export) : HistoryPicker
}
private class HistoryReview(val batch: NativeHistoryTransfer.Preview) : HistoryResult
private class HistoryDone(val message: String) : HistoryResult

@Composable
internal fun WatchHistoryTransfer(repo: CatalogRepository, blocked: Boolean = false, onBusy: (Boolean) -> Unit = {}) {
    key(repo) { HistoryControls(repo, blocked, onBusy) }
}

@Composable
private fun HistoryControls(repo: CatalogRepository, blocked: Boolean, onBusy: (Boolean) -> Unit) {
    val scope = rememberCoroutineScope()
    DisposableEffect(repo) { onDispose { onBusy(false) } }
    val app = LocalContext.current.applicationContext as? VortXApplication
    val resolver = LocalContext.current.contentResolver
    var transfer by remember(repo) { mutableStateOf<NativeHistoryTransfer?>(null) }
    var status by remember(repo) { mutableStateOf<String?>(null) }
    var busy by remember(repo) { mutableStateOf(false) }
    var picker by remember(repo) { mutableStateOf<HistoryPicker?>(null) }
    var preview by remember(repo) { mutableStateOf<NativeHistoryTransfer.Preview?>(null) }
    val stale = "This profile changed. Reopen Settings to start again."
    val unavailable = "History files require an active, unrestricted profile."

    fun settle(message: String?) {
        picker = null
        preview = null
        busy = false
        onBusy(false)
        status = message
    }

    LaunchedEffect(repo) {
        val target = withContext(Dispatchers.IO) {
            runCatching {
                val accounts = checkNotNull(app).nativeStreamingAccounts()
                (repo as NativeCatalogRepository).watchHistoryTransfer(accounts::saveWatchHistory)
            }.getOrNull()
        }
        if (target == null) {
            status = unavailable
            return@LaunchedEffect
        }
        transfer = target
        target.updates.collect {
            if (!withContext(Dispatchers.IO) { target.current() }) {
                transfer = null
                settle(stale)
            }
        }
    }

    fun perform(failure: String, task: suspend (NativeHistoryTransfer) -> HistoryResult) {
        val target = transfer ?: return
        busy = true
        onBusy(true)
        status = null
        scope.launch {
            val result = try {
                withContext(Dispatchers.IO) {
                    check(target.current())
                    task(target).also { check(target.current()) }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: WatchHistoryFile.Limit) {
                HistoryDone("Choose a history file with at most 50,000 entries and 16 MiB.")
            } catch (error: Exception) {
                HistoryDone(when {
                    !withContext(Dispatchers.IO) { target.current() } -> stale
                    error.message == "Complete account exceeds encrypted budget" ->
                        "This import would exceed the account sync limit. Choose fewer entries."
                    else -> failure
                })
            }
            // Account retirement may already have dismissed this operation while the provider
            // was blocked. Never reopen its picker or publish its preview in the new profile.
            if (transfer !== target) return@launch
            when (result) {
                is HistoryPicker -> picker = result
                is HistoryReview -> preview = result.batch
                is HistoryDone -> settle(result.message)
            }
        }
    }

    fun startExport(format: Format) {
        perform("Could not prepare history for export.") { target ->
            val file = target.prepareExport(format)
            if (file.count == 0) HistoryDone(if (file.skipped == 0) "This profile has no history to export."
                else "No supported history to export. Skipped " + file.skipped + " entries.")
            else HistoryPicker.Export(format, file)
        }
    }

    val enabled = transfer != null && !busy && !blocked
    SettingsSection(
        title = "Watch history",
        footer = "Transfer this profile's watched titles and progress without linking a service. " +
            "Files are readable by anyone you share them with. Imported history reaches other devices only if this profile uploads changes.",
    ) {
        LibraryActionRow("Export CSV", "Open in a spreadsheet.", enabled) { startExport(Format.CSV) }
        LibraryActionRow("Export JSON", "Save a VortX history file.", enabled) { startExport(Format.JSON) }
        LibraryActionRow("Import watch history", "Review a VortX CSV or JSON file before merging.", enabled) {
            perform("Could not start import.") { HistoryPicker.Import() }
        }
        LibraryActionRow("Import Trakt history", "Choose downloaded JSON with completed movies and episodes. " +
            "Matches use IMDb IDs. No tracker connection is needed.", enabled) {
            perform("Could not start import.") { HistoryPicker.Import(trakt = true) }
        }
        if (busy && picker == null && preview == null) Text("Preparing history…", modifier = Modifier.padding(VortXTheme.spacing.sm))
        status?.let { Text(it, style = VortXTheme.type.body, modifier = Modifier.padding(VortXTheme.spacing.sm)) }
    }

    picker?.let { request ->
        key(request) {
            HistoryFilePicker(request, onUnavailable = {
                if (picker === request) {
                    settle("No file picker is available. Try a compatible file manager or import on another device that uploads changes for this profile.")
                }
            }) { uri ->
                if (picker !== request) return@HistoryFilePicker
                picker = null
                if (uri == null) settle(null)
                else if (uri.scheme != ContentResolver.SCHEME_CONTENT) settle("Choose a file with the system document picker.")
                else if (request is HistoryPicker.Export) {
                    perform("Could not save the file. Check the destination and try again.") { target ->
                        val caller = currentCoroutineContext()
                        check(caller.isActive && target.current())
                        checkNotNull(resolver.openOutputStream(uri, "wt")).use { out ->
                            request.file.writeTo(out) { caller.isActive }
                        }
                        HistoryDone("Exported " + request.file.count + " entries. Skipped " + request.file.skipped + ".")
                    }
                } else if (request is HistoryPicker.Import) {
                    val failure = if (request.trakt) "Could not read this file. Choose a Trakt history JSON array."
                        else "Could not read this history. Choose a valid VortX CSV or JSON file."
                    perform(failure) { target ->
                        val reviewed = checkNotNull(resolver.openInputStream(uri)).use { target.prepareImport(it, request.trakt) }
                        if (reviewed.count == 0 && !request.trakt) HistoryDone("No new history. Skipped " + reviewed.skipped + " entries.")
                        else HistoryReview(reviewed)
                    }
                }
            }
        }
    }

    preview?.let { batch ->
        AlertDialog(
            title = { Text(if (batch.trakt) "Review Trakt history" else "Import watch history?") },
            text = {
                if (batch.trakt) {
                    Text(batch.count.toString() + " eligible movies or episodes" +
                        "\n" + batch.entries.sumOf { it.timesWatched } + " completed plays" +
                        "\n" + batch.duplicates + " duplicate plays" +
                        "\n" + batch.unavailable + " unavailable records" +
                        "\n" + batch.unchanged + " with the same or newer progress" +
                        "\n\nYour saved library stays unchanged.", modifier = Modifier.verticalScroll(rememberScrollState()))
                } else {
                    Text("Add " + batch.completed + " completed and " + (batch.count - batch.completed) +
                        " in progress to this profile. Skip " + batch.skipped +
                        " duplicate or older entries. Your saved library stays unchanged.")
                }
            },
            onDismissRequest = { settle(null) },
            dismissButton = { TextButton(onClick = { settle(null) }) { Text("Cancel") } },
            confirmButton = {
                if (batch.count > 0) TextButton(onClick = {
                    if (preview !== batch) return@TextButton
                    preview = null
                    perform("History could not be saved. Review the file again before retrying.") { target ->
                        val caller = currentCoroutineContext()
                        target.commit(batch) { caller.isActive }
                        HistoryDone("Imported " + batch.count + " entries. Skipped " + batch.skipped + ".")
                    }
                }) { Text("Import") }
            },
        )
    }
}

// Android's Downloads provider can label a .csv differently from the app that wrote it.
internal fun watchHistoryImportTypes() = arrayOf(
    Format.JSON.mime, Format.CSV.mime, "text/comma-separated-values", "application/csv",
    "text/plain", "application/octet-stream", "application/vnd.ms-excel",
)

@Composable
private fun HistoryFilePicker(request: HistoryPicker, onUnavailable: () -> Unit, onResult: (Uri?) -> Unit) {
    val launch = if (request is HistoryPicker.Export) {
        val format = request.format
        val saver = rememberLauncherForActivityResult(CheckedCreateDocument(format.mime), onResult)
        val action: () -> Unit = { saver.launch("VortX-history." + format.extension) }
        action
    } else {
        val opener = rememberLauncherForActivityResult(CheckedOpenDocument(), onResult)
        val action: () -> Unit = {
            opener.launch(if (request is HistoryPicker.Import && request.trakt)
                arrayOf(Format.JSON.mime, "text/plain", "application/octet-stream") else watchHistoryImportTypes())
        }
        action
    }
    LaunchedEffect(request) {
        try {
            launch()
        } catch (_: ActivityNotFoundException) {
            onUnavailable()
        } catch (_: SecurityException) {
            onUnavailable()
        }
    }
}
