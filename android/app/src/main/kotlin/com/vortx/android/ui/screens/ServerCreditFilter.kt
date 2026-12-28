package com.vortx.android.ui.screens

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.mediaserver.ServerCreditChoice
import com.vortx.android.mediaserver.ServerCreditIndex
import com.vortx.android.mediaserver.ServerCreditScope
import com.vortx.android.mediaserver.serverText
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun rememberServerCreditChoices(): List<ServerCreditChoice> {
    val store = ProfileStore.sharedOrNull() ?: return emptyList()
    val roster by store.pickerRoster.collectAsStateWithLifecycle()
    val profile by store.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val boundary by MediaServerRepository.configurationBoundary.collectAsStateWithLifecycle()
    val owner = MediaServerRepository.viewer() ?: return emptyList()
    val pattern = stringResource(R.string.server_browse_credit_server)
    return remember(owner, profile, roster, boundary, pattern) {
        val viewer = ServerCreditScope.current() ?: return@remember emptyList()
        val snapshot = MediaServerRepository.catalogSnapshot()
        snapshot.configs.map { config ->
            val server = config.id
            val name = config.displayName.serverText(config.apiKey)?.takeUnless { it.contains(config.apiKey, true) }
            val label = if (name == null || name == config.kind.label) config.kind.label
                else pattern.format(name, config.kind.label)
            val ids = ServerCreditIndex.shared.known(viewer, server)
            ServerCreditChoice(label, ids) {
                viewer.matches(ServerCreditScope.current()) &&
                    MediaServerRepository.catalogSnapshot().configs.count { it.id == server } == 1
            }
        }.filter { it.current() }
    }
}

@Composable
internal fun ServerCreditFilter(
    servers: List<ServerCreditChoice>,
    selected: ServerCreditChoice?,
    onSelect: (ServerCreditChoice?) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Text(stringResource(R.string.server_browse_credits), style = VortXTheme.type.cardTitle,
            modifier = Modifier.semantics { heading() })
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            ServerBrowseChip(stringResource(R.string.server_browse_credit_all), selected == null) { onSelect(null) }
            servers.forEachIndexed { index, server ->
                val label = if (servers.count { it.label == server.label } == 1) server.label
                    else stringResource(R.string.server_browse_credit_number, server.label, index + 1)
                ServerBrowseChip(label, selected === server) { if (server.current()) onSelect(server) }
            }
        }
        if (selected != null) {
            Text(stringResource(R.string.server_browse_credit_note),
                style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
        }
    }
}
