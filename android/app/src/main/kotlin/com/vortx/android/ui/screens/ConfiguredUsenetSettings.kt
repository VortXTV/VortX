package com.vortx.android.ui.screens

import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.nzb.NzbIndexerConnectionTest
import com.vortx.android.nzb.NzbIndexerStore
import com.vortx.android.nzb.NzbIndexerTestReport
import com.vortx.android.nzb.NzbTestStart
import com.vortx.android.nzb.nzbReadMatchesRevision
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.usenet.UsenetProviderStore

/** Shared phone/TV route adapters use the same credential owner as actual playback resolution. */
@Composable
internal fun ConfiguredNzbIndexerSettingsScreen(onBack: () -> Unit, modifier: Modifier = Modifier) {
    val context = LocalContext.current.applicationContext
    val keys = remember(context) { DebridKeys(context) }
    val store = remember(keys) {
        NzbIndexerStore(context, keys::ownerToken,
            { ProfileStore.sharedOrNull()?.activeProfileId ?: UserProfile.OWNER_ID }, keys::mutateCurrentOwner)
    }
    val tester = remember { NzbIndexerConnectionTest() }
    NzbIndexerSettingsScreen(
        store = store,
        onBack = onBack,
        modifier = modifier,
        testIndexer = { draft, typedKey, scope, revision ->
            // The shared rule picks the key (as on Apple). A saved key goes to the request only, never into Compose
            // state, and only for the saved indexer's own site and the account and profile this page was opened under.
            val start = withContext(Dispatchers.IO) {
                val snapshot = scope?.let(store::read) ?: NzbIndexerStore.Read.Stale
                val current = scope != null && store.isCurrent(scope) && nzbReadMatchesRevision(snapshot, revision)
                val savedEndpoint = (snapshot as? NzbIndexerStore.Read.Ready)?.document?.indexers?.firstOrNull { it.id == draft.id }?.endpoint
                NzbIndexerConnectionTest.start(current, draft.endpoint, typedKey, savedEndpoint) {
                    if (scope != null && revision != null) store.keyFor(draft.id, scope, revision) else null
                }
            }
            when (start) {
                is NzbTestStart.Send -> tester.run(draft.endpoint, start.apiKey) {
                    withContext(Dispatchers.IO) {
                        scope != null && nzbReadMatchesRevision(store.read(scope), revision) && store.isCurrent(scope)
                    }
                }
                is NzbTestStart.Settle -> NzbIndexerTestReport(start.outcome, null, emptyList())
            }
        },
    )
}

@Composable
internal fun ConfiguredUsenetServersSettingsScreen(
    onBack: () -> Unit, modifier: Modifier = Modifier, showDownloadRepair: Boolean = false,
) {
    val context = LocalContext.current.applicationContext
    val keys = remember(context) { DebridKeys(context) }
    val store = remember(keys) { UsenetProviderStore(context, keys::readDownloadOwner, keys::mutateCurrentUsenetOwner) }
    UsenetServersSettingsScreen(store = store, onBack = onBack, modifier = modifier,
        showDownloadRepair = showDownloadRepair && remember(context) { localRecoveryPicker(context) })
}
