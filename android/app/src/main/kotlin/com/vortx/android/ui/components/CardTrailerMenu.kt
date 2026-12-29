package com.vortx.android.ui.components

import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.config.RemoteConfigDefaults
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.continueWatchingOwnerIsKnown
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.trailer.TrailerCoordinator
import com.vortx.android.trailer.cardTrailerTarget
import com.vortx.android.trailer.catalogueTrailerId
import com.vortx.android.trailer.resolveCardTrailer
import com.vortx.android.trailer.supportsCardTrailer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withTimeoutOrNull

/** A visible title may still belong to a previous account, list revision or Discover query. */
internal val LocalCardTrailerAdmission = compositionLocalOf<((MetaItem, ContinueWatchingOwner) -> Boolean)?> { null }
internal val LocalCardTrailerPlayer = compositionLocalOf<((Playable) -> Unit)?> { null }

@Composable
internal fun canOfferCardTrailer(item: MetaItem) = LocalCardTrailerPlayer.current != null &&
    item.supportsCardTrailer() && RemoteConfig.isFeatureOn("trailers", RemoteConfigDefaults.FEATURE_TRAILERS)

/** The request belongs to this card, outside the short-lived dropdown. Leaving the card cancels it. */
@Composable
internal fun CardTrailerMenu(
    item: MetaItem,
    expanded: Boolean,
    onDismiss: () -> Unit,
    onlyTrailer: Boolean = false,
    content: @Composable ColumnScope.() -> Unit,
) {
    var selected by remember(item) { mutableStateOf(false) }
    if (!expanded && !selected) return

    val app = LocalContext.current.applicationContext as? VortXApplication
    val player by rememberUpdatedState(LocalCardTrailerPlayer.current)
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val release = LocalHomeReleaseDay.current
    val watch = LocalHomeWatch.current
    val edits = LocalHomeRecommendations.current
    val admission = LocalCardTrailerAdmission.current
    val original = remember(item) { admission }
    val epoch = remember(item) { PlaybackOwnerEpoch.capture() }
    val repo = app?.catalogRepository as? NativeCatalogRepository
    val owner = remember(item, epoch) { repo?.continueWatchingOwner() }
    val profiles = ProfileStore.sharedOrNull()
    fun admitted(): Boolean {
        val profile = profiles?.active ?: return false
        return !profile.isKids && !profiles.needsPicker && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
            player != null && epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) &&
            owner != null && continueWatchingOwnerIsKnown(owner, profile.id) && repo?.continueWatchingOwner() == owner &&
            original?.invoke(item, owner) != false && item.continueWatchingAdmission?.isCurrent() != false &&
            release?.accepts(item) != false &&
            watch?.current?.invoke() != false && edits?.current() != false &&
            RemoteConfig.isFeatureOn("trailers", RemoteConfigDefaults.FEATURE_TRAILERS)
    }

    val available = canOfferCardTrailer(item) && admitted()
    if (!available && (onlyTrailer || selected)) {
        LaunchedEffect(item) {
            selected = false
            onDismiss()
        }
        return
    }
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        if (available) DropdownMenuItem(
            text = { Text(stringResource(R.string.card_play_trailer)) },
            onClick = {
                if (admitted()) selected = true
                onDismiss()
            },
        )
        content()
    }
    if (!selected || app == null || repo == null || owner == null || epoch == null) return
    var failed by remember { mutableStateOf(false) }
    DisposableEffect(lifecycle) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) selected = false
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    AlertDialog(
        onDismissRequest = { selected = false },
        text = { Text(stringResource(if (failed) R.string.card_trailer_unavailable else R.string.card_trailer_loading)) },
        confirmButton = {
            TextButton(onClick = { selected = false }) {
                Text(stringResource(if (failed) android.R.string.ok else android.R.string.cancel))
            }
        },
    )
    LaunchedEffect(item) {
        fun current() = selected && admitted()
        val playable = try {
            withTimeoutOrNull(20_000L) {
                val languages = TrackPreferencesStore(app).trailerAudioLanguages
                val target = item.cardTrailerTarget(::current) { id, type ->
                    withTimeoutOrNull(6_000L) {
                        val request = currentCoroutineContext()
                        TMDBPersonClient.recommendationSeed(id, type) {
                            request.isActive && PlaybackOwnerEpoch.isCurrent(epoch)
                        }
                    }
                } ?: return@withTimeoutOrNull null
                resolveCardTrailer(target, languages, ::current, metadata = { title ->
                    // Cached Details omit live and private flags. Check the selected response itself.
                    repo.cardTrailerMetadata(title, owner, epoch)
                }, youtube = { key ->
                    TrailerCoordinator.trailerPlayable(
                        app, key, target.name, target.id.takeIf { it.startsWith("tt") },
                        target.year?.take(4), target.type.id, forcedAudioLanguage = languages.firstOrNull(),
                    )
                }, discover = { title ->
                    catalogueTrailerId(title, languages.firstOrNull() ?: "en", ::current)
                })
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
        when {
            !current() -> selected = false
            playable == null -> failed = true
            else -> {
                selected = false
                player?.invoke(playable)
            }
        }
    }
}
