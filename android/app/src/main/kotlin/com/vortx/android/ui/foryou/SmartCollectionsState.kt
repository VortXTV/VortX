package com.vortx.android.ui.foryou

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.foryou.ForYouState
import com.vortx.android.foryou.ForYouStore
import com.vortx.android.foryou.ForYouTmdb
import com.vortx.android.foryou.SmartCollectionRules
import com.vortx.android.home.continueWatchingOwnerIsKnown
import com.vortx.android.model.Catalog
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.VortXSyncManager
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import java.time.LocalDate
import java.time.ZoneOffset
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.withContext

/** Exclude mutable collection registers. Saving the preview under a new id must reuse its results. */
private data class CollectionViewer(val profile: String, val epoch: Long, val authority: Any,
                                    val access: Any?, val playback: Any)

private fun collectionViewer(app: VortXApplication?, state: ForYouState): CollectionViewer? {
    val playback = PlaybackOwnerEpoch.capture() ?: return null
    val manager = app?.syncManager ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val profile = state.profileId ?: return null
    val origin = state.origin ?: return null
    if (!state.ready || profiles.activeProfileId != profile || profiles.needsPicker || profiles.active?.isKids == true) return null
    val owner = origin.owner
    if (owner == null) {
        if (manager.sessionUiState.value != VortXSyncManager.SessionUiState.SignedOut) return null
        return CollectionViewer(profile, origin.epoch, origin.localAuthority?.identity ?: return null, null, playback)
    }
    val roster = profiles.pickerRoster.value ?: return null
    if (owner.profileId != profile || !app.isPickerRosterCurrent(manager, roster)) return null
    val access = roster.comparisonAccess(profiles.profiles, profiles.active, profiles.needsPicker, profile) ?: return null
    return CollectionViewer(profile, origin.epoch, owner.scopeIdentity, access, playback)
}

internal class SmartCollectionsScreenState(
    val store: ForYouState,
    val viewer: Any?,
    private val catalogue: SmartCollectionCatalogue,
    private val data: SmartCollectionCatalogue.Data,
) {
    fun isCurrent() = catalogue.current()
    fun query(rules: SmartCollectionRules) = catalogue.query(rules)
    fun row(rules: SmartCollectionRules) = catalogue.row(rules, data)
    suspend fun requestPreview(rules: SmartCollectionRules, requested: () -> Boolean) =
        catalogue.load(rules, retryFailed = true, requested = requested)
}

@Composable
internal fun rememberSmartCollectionsState(): SmartCollectionsScreenState {
    val context = LocalContext.current
    val app = context.applicationContext as? VortXApplication
    val source = ForYouStore.shared(context)
    val store by source.state.collectAsStateWithLifecycle()
    // The picker and account can retire before a replacement For You snapshot is available.
    val profiles = ProfileStore.sharedOrNull()
    profiles?.pickerRoster?.collectAsStateWithLifecycle()?.value
    profiles?.activeProfile?.collectAsStateWithLifecycle()?.value
    app?.syncManager?.sessionUiState?.collectAsStateWithLifecycle()?.value
    val viewer = if (store == source.state.value) collectionViewer(app, store) else null
    val day = LocalDate.now(ZoneOffset.UTC)
    val catalogue = remember(viewer, day) {
        val current = { viewer != null && viewer == collectionViewer(app, source.state.value) }
        SmartCollectionCatalogue(day, current) { movie, tv ->
            val repository = checkNotNull(app).catalogRepository
            val owner = if (viewer?.access != null) withContext(Dispatchers.IO) {
                repository.continueWatchingOwner().also { check(continueWatchingOwnerIsKnown(it, viewer.profile)) }
            } else null
            check(current())
            val pool = ForYouTmdb.ruleTitles(movie, tv)
            if (owner == null) pool else withContext(Dispatchers.IO) {
                val visible = repository.admitClientHomeRows(listOf(Catalog("smartCollection", "", pool.items, readOnly = true)), owner)
                    .getOrThrow().single().items
                pool.copy(items = visible)
            }
        }
    }
    // A replacement flow must never start with the last frame of another profile.
    val data = key(catalogue) { catalogue.data.collectAsStateWithLifecycle().value }
    val admitted = if (catalogue.current()) store else ForYouState()
    // A rename or another collection changing must not cancel and reissue a pending query.
    val saved = remember(catalogue, admitted.collections) { catalogue.savedQueries(admitted.collections) }
    for ((query, collection) in saved) key(catalogue, query) {
        LaunchedEffect(Unit) { catalogue.load(collection.rules) }
    }
    LaunchedEffect(catalogue) {
        if (viewer?.access == null || app == null) return@LaunchedEffect
        val repository = app.catalogRepository
        repository.ctxUpdates().flowOn(Dispatchers.IO).collectLatest {
            if (!catalogue.current()) return@collectLatest
            val (owner, snapshot) = withContext(Dispatchers.IO) {
                val owner = repository.continueWatchingOwner()
                val history = if (continueWatchingOwnerIsKnown(owner, viewer.profile)) {
                    repository.playbackHistorySnapshot(owner).getOrNull()?.takeIf { repository.continueWatchingOwner() == owner }
                } else null
                owner to history
            }
            catalogue.history(owner, snapshot)
        }
    }
    return SmartCollectionsScreenState(admitted, viewer, catalogue, data)
}
