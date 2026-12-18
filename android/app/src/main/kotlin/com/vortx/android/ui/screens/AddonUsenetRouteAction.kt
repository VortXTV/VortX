package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.debrid.DebridService
import com.vortx.android.model.InstalledAddon
import com.vortx.android.ui.tv.TvAddonActionButton
import com.vortx.android.ui.viewmodel.AddonsViewModel
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.AddonUsenetSelection
import com.vortx.android.usenet.AddonUsenetStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A configuration may return NZBs in a stream response or in embedded metadata. */
@Composable
internal fun AddonUsenetRouteAction(viewModel: AddonsViewModel, addon: InstalledAddon, tv: Boolean) {
    if (!addon.providesStreams && !addon.providesMeta) return
    val management by viewModel.routeManagement.collectAsStateWithLifecycle()
    val snapshot = management ?: return
    val store = AddonUsenetStore.instance(LocalContext.current)
    val scope = rememberCoroutineScope()
    var original by remember(snapshot) { mutableStateOf<AddonUsenetSelection?>(null) }
    var draft by remember(snapshot) { mutableStateOf(AddonUsenetRoutes()) }
    var saving by remember(snapshot) { mutableStateOf(false) }
    var error by remember(snapshot) { mutableStateOf(false) }
    val open: () -> Unit = {
        if (!saving) {
            saving = true
            scope.launch {
                val read = withContext(Dispatchers.IO) {
                    var captured: AddonUsenetSelection? = null
                    val accepted = viewModel.withUsenetRouteSlot(snapshot, addon) { key ->
                        captured = store.edit(key)
                        captured != null
                    }
                    captured.takeIf { accepted }
                }
                saving = false
                if (read == null || !read.current()) error = true else {
                    original = read
                    draft = read.routes
                }
            }
        }
    }
    if (tv) TvAddonActionButton("Playback services", open, Modifier.padding(top = 6.dp))
    else TextButton(onClick = open) { Text("Playback services") }
    if (error) {
        AlertDialog(
            onDismissRequest = { error = false },
            title = { Text("Playback services unavailable") },
            text = { Text("Check device storage and reopen this add-on. If saving failed, all routes stay off for this session until you retry.") },
            confirmButton = { TextButton(onClick = { error = false }) { Text("Close") } },
        )
        return
    }
    val selected = original ?: return
    AlertDialog(
        onDismissRequest = { if (!saving) original = null },
        title = { Text("Playback services") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text("Choose which debrid accounts VortX can use for this add-on on this device and profile. Reopen the title after changing these settings.")
                Text("Links resolved by the add-on itself use its own settings.")
                if (selected.replacingDamagedRecord) {
                    Text("The saved settings are damaged. All routes are off. Save to replace these settings or cancel to leave them unchanged.")
                }
                DebridService.entries.forEach { service ->
                    RouteToggle(service.displayName, service in draft.services, !saving) { enabled ->
                        draft = draft.copy(services = if (enabled) draft.services + service else draft.services - service)
                    }
                }
                Text("Usenet routes")
                RouteToggle("Add-on servers", draft.addon, !saving) { draft = draft.copy(addon = it) }
                RouteToggle("My saved servers and backups", draft.saved, !saving) { draft = draft.copy(saved = it) }
                RouteToggle("TorBox for NZBs", draft.torBox, !saving && DebridService.TOR_BOX in draft.services) { draft = draft.copy(torBox = it) }
                if (DebridService.TOR_BOX !in draft.services) Text("TorBox is off for all sources, including NZBs.")
                Text(if (!draft.addon && !draft.saved && !draft.permitsCloudNzb) "NZB playback will be off for this add-on."
                    else "Existing sign-in and download permissions still apply.")
            }
        },
        confirmButton = {
            TextButton(enabled = !saving, onClick = {
                if (!saving) {
                    saving = true
                    val next = draft
                    scope.launch {
                        val accepted = withContext(Dispatchers.IO) {
                            viewModel.withUsenetRouteSlot(snapshot, addon) { key ->
                                key == selected.slot && store.save(selected, next)
                            }
                        }
                        original = null
                        saving = false
                        error = !accepted
                    }
                }
            }) { Text("Save") }
        },
        dismissButton = { TextButton(enabled = !saving, onClick = { original = null }) { Text("Cancel") } },
    )
}

@Composable
private fun RouteToggle(label: String, checked: Boolean, enabled: Boolean, update: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().toggleable(checked, enabled, Role.Checkbox, onValueChange = update),
        verticalAlignment = Alignment.CenterVertically) {
        Checkbox(checked = checked, onCheckedChange = null, enabled = enabled, modifier = Modifier.padding(12.dp))
        Text(label)
    }
}
