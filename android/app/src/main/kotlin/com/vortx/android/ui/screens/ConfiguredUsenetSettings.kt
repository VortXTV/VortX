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
        testIndexer = { draft, typedKey, scope ->
            // A blank key on a saved indexer tests the stored key: it goes to the request only, never into
            // Compose state, and only for the account and profile the editor was opened under.
            val key = typedKey.trim().ifEmpty {
                scope?.let { withContext(Dispatchers.IO) { store.keyFor(draft.id, it) } }.orEmpty()
            }
            tester.run(draft.endpoint, key)
        },
    )
}

@Composable
internal fun ConfiguredUsenetServersSettingsScreen(onBack: () -> Unit, modifier: Modifier = Modifier) {
    val context = LocalContext.current.applicationContext
    val keys = remember(context) { DebridKeys(context) }
    val store = remember(keys) { UsenetProviderStore(context, keys::readDownloadOwner, keys::mutateCurrentUsenetOwner) }
    UsenetServersSettingsScreen(store = store, onBack = onBack, modifier = modifier)
}
