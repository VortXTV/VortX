package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.model.StreamGroup
import com.vortx.android.sources.AnimeReleaseAccess
import com.vortx.android.sources.AnimeReleaseList
import com.vortx.android.sources.AnimeReleaseMatches
import com.vortx.android.sources.AnimeReleaseStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal class AnimeReleasePicker(val access: AnimeReleaseAccess, val matches: AnimeReleaseMatches?, val open: () -> Unit)

/** A late disk read or match must not move a row under an open menu. Marks stay live. */
@Composable
internal fun rememberAnimeOrder(picker: AnimeReleasePicker?, menuOpen: Boolean): AnimeReleaseMatches? {
    if (picker == null) return null
    var displayed by remember(picker.access.viewer, picker.access.request) { mutableStateOf<AnimeReleaseMatches?>(null) }
    if (menuOpen) return displayed
    SideEffect { displayed = picker.matches }
    return picker.matches
}

/** Shared by phone and TV. Drafts and previews are scoped to the displayed viewer and request. */
@Composable
internal fun rememberAnimeReleasePicker(
    access: AnimeReleaseAccess?,
    groups: List<StreamGroup>,
): AnimeReleasePicker? {
    if (access == null || !access.current()) return null
    return key(access.viewer, access.request, access.target) {
        val context = LocalContext.current.applicationContext
        val current by rememberUpdatedState(access)
        var saved by remember { mutableStateOf<AnimeReleaseList?>(null) }
        var loaded by remember { mutableStateOf(false) }
        var open by remember { mutableStateOf(false) }
        var matches by remember(saved, groups) { mutableStateOf<AnimeReleaseMatches?>(null) }
        LaunchedEffect(groups) {
            val list = withContext(Dispatchers.IO) { AnimeReleaseStore.read(context, access) }
            if (access.current()) {
                saved = list
                loaded = true
            }
        }
        val list = saved
        LaunchedEffect(list, groups) {
            if (list?.enabled == true) {
                val result = withContext(Dispatchers.Default) { list.matches(access.target, groups) }
                if (access.current()) matches = result
            }
        }
        LaunchedEffect(open, list?.enabled) {
            if (open || list?.enabled == true) {
                while (current.current()) delay(350)
                open = false
                matches = null
                saved = null
            }
        }

        if (open) {
            val scope = rememberCoroutineScope()
            var draft by remember { mutableStateOf("") }
            var oversized by remember { mutableStateOf(false) }
            var preview by remember { mutableStateOf<AnimeReleaseList?>(null) }
            var message by remember { mutableStateOf("") }
            var busy by remember { mutableStateOf(false) }
            fun change(next: AnimeReleaseList) {
                if (busy || list == null || !access.current()) return
                busy = true
                scope.launch {
                    val success = withContext(Dispatchers.IO) { AnimeReleaseStore.replace(context, access, list, next) }
                    if (!access.current()) open = false
                    else if (success) {
                        saved = next
                        open = false
                    } else {
                        message = "Could not save this list. Reopen Sources and try again."
                        busy = false
                    }
                }
            }
            val candidate = preview
            val canEdit = !busy && list != null && access.current()
            AlertDialog(
                onDismissRequest = { if (!busy) open = false },
                title = { Text("Anime release list") },
                text = {
                    Column(Modifier.verticalScroll(rememberScrollState())) {
                        Text("Best moves matches ahead of other indexed torrents in their group. A pin or Use add-on order keeps the marks without moving rows. This never changes automatic playback or confirms availability.")
                        Text("Only this profile on this device. Checks the first ${AnimeReleaseList.MAX_ROWS} rows.")
                        when {
                            !loaded -> Text("Reading list…")
                            list == null -> Text("The saved list could not be read.")
                            candidate == AnimeReleaseList.EMPTY -> {
                                Text("Remove ${list.source} from this profile on this device?")
                            }
                            candidate != null -> {
                                Text("${candidate.source} · ${candidate.entries.size} exact files")
                                Text("Use this list to replace the current list and enable the preference?")
                                TextButton(enabled = !busy, onClick = { preview = null }) { Text("Edit list") }
                            }
                            else -> {
                                if (list.entries.isNotEmpty()) {
                                    Text("${list.source} · ${list.entries.size} files · " +
                                        if (list.enabled) "${matches?.count ?: 0} matching rows" else "Off")
                                    TextButton(enabled = canEdit, onClick = { change(list.copy(enabled = !list.enabled)) }) {
                                        Text(if (list.enabled) "Turn off" else "Turn on")
                                    }
                                    TextButton(enabled = canEdit, onClick = { preview = AnimeReleaseList.EMPTY }) { Text("Remove list") }
                                }
                                Text("Paste a trusted list. Start the curator or list name with a letter (2–32 English letters, digits, spaces or hyphens). Add up to 100 lines like this, with one space between fields.")
                                Text("${access.target} <40-digit hex torrent hash> <file index>")
                                Text("Use the exact movie or episode ID. File indexes start at zero. Leave out links, paths and account details.")
                                OutlinedTextField(
                                    value = draft,
                                    onValueChange = {
                                        oversized = it.length > AnimeReleaseList.MAX_CHARS
                                        draft = if (oversized) "" else it
                                        message = ""
                                    },
                                    enabled = canEdit,
                                    label = { Text("Local list") },
                                    maxLines = 5,
                                )
                                if (oversized) Text("List too long. Paste a smaller list.")
                            }
                        }
                        if (message.isNotEmpty()) Text(message)
                    }
                },
                confirmButton = {
                    if (candidate != null) TextButton(enabled = canEdit, onClick = { change(candidate) }) {
                        Text(if (candidate == AnimeReleaseList.EMPTY) "Remove" else "Use list")
                    }
                    else TextButton(enabled = canEdit && draft.isNotBlank(), onClick = {
                        if (access.current()) {
                            preview = AnimeReleaseList.parse(draft)
                            message = if (preview == null) "Check the name, IDs, file indexes and duplicate lines. Nothing changed." else ""
                        }
                    }) { Text("Preview") }
                },
                dismissButton = { TextButton(enabled = !busy, onClick = { open = false }) { Text("Close") } },
            )
        }
        AnimeReleasePicker(access, matches) { if (access.current()) open = true }
    }
}
