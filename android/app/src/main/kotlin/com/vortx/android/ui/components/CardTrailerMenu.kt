package com.vortx.android.ui.components

import android.content.res.Configuration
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
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.platform.LocalConfiguration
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
import com.vortx.android.trailer.ManualTrailerOffer
import com.vortx.android.trailer.TrailerCoordinator
import com.vortx.android.trailer.cardTrailerTarget
import com.vortx.android.trailer.catalogueTrailerId
import com.vortx.android.trailer.bindTrailerOffer
import com.vortx.android.trailer.resolveCardTrailer
import com.vortx.android.trailer.trailerViewerAllowed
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
    trigger: FocusRequester? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    var visit by remember(item) { mutableStateOf<Any?>(null) }
    var returning by remember(item) { mutableStateOf(false) }
    if (!expanded && visit == null && !returning) return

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
    fun mountedViewerCurrent(): Boolean {
        val profile = profiles?.active ?: return false
        return trailerViewerAllowed(profile.isKids, profiles.needsPicker) && epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) &&
            owner != null && continueWatchingOwnerIsKnown(owner, profile.id) && repo?.continueWatchingOwner() == owner &&
            RemoteConfig.isFeatureOn("trailers", RemoteConfigDefaults.FEATURE_TRAILERS)
    }

    // Keep the exact row and list admission through launch. Once playing, the shell owns the visit.
    fun admitted() = player != null && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
        mountedViewerCurrent() && owner != null && original?.invoke(item, owner) != false &&
        item.continueWatchingAdmission?.isCurrent() != false && release?.accepts(item) != false &&
        watch?.current?.invoke() != false && edits?.current() != false

    if (returning && visit == null && !expanded) {
        RestoreTrailerFocus(trigger, { visit == null && admitted() }) { returning = false }
        return
    }
    val available = canOfferCardTrailer(item) && admitted()
    val attempted = visit
    if (!available && (onlyTrailer || attempted != null)) {
        LaunchedEffect(item, attempted) {
            if (visit === attempted) {
                visit = null
                onDismiss()
            }
        }
        return
    }
    DropdownMenu(expanded = expanded, onDismissRequest = onDismiss) {
        if (available) DropdownMenuItem(
            text = { Text(stringResource(R.string.card_play_trailer)) },
            onClick = {
                if (admitted()) {
                    returning = false
                    visit = Any()
                }
                onDismiss()
            },
        )
        content()
    }
    val tap = attempted ?: return
    if (app == null || repo == null || owner == null || epoch == null) return
    var failed by remember(tap) { mutableStateOf(false) }
    var offer by remember(tap) { mutableStateOf<ManualTrailerOffer?>(null) }
    fun close() {
        if (visit !== tap) return
        offer?.dismiss()
        visit = null
        returning = trigger != null
    }
    DisposableEffect(lifecycle, tap) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE) close()
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer) }
    }
    val choice = offer
    if (choice != null) {
        val tv = (LocalConfiguration.current.uiMode and Configuration.UI_MODE_TYPE_MASK) == Configuration.UI_MODE_TYPE_TELEVISION
        TrailerOfferDialog(choice, tv, { visit === tap && admitted() }, ::close)
        return
    }
    AlertDialog(
        onDismissRequest = ::close,
        text = { Text(stringResource(if (failed) R.string.card_trailer_unavailable else R.string.card_trailer_loading)) },
        confirmButton = {
            TextButton(onClick = ::close) {
                Text(stringResource(if (failed) android.R.string.ok else android.R.string.cancel))
            }
        },
    )
    LaunchedEffect(tap) {
        val preferences = TrackPreferencesStore(app)
        val languages = preferences.trailerAudioLanguages
        val languageSetting = preferences.trailerLanguage
        fun sameLanguages() = preferences.trailerLanguage == languageSetting && preferences.trailerAudioLanguages == languages
        fun current() = visit === tap && admitted() && sameLanguages()
        var refused: String? = null
        val playable = try {
            withTimeoutOrNull(20_000L) {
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
                        target.year?.take(4), target.type.id,
                        onIncomplete = { refused = it },
                    )?.bindTrailerOffer(key, ::mountedViewerCurrent)
                }, discover = { title ->
                    catalogueTrailerId(title, languages.firstOrNull() ?: "en", ::current)
                }, explicitLanguage = languageSetting.isNotBlank(), refusedKey = { refused })
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
        when {
            !current() -> if (visit === tap) visit = null
            playable == null -> {
                offer = refused?.let { key -> ManualTrailerOffer(key, ::current) }
                failed = offer == null
            }
            else -> {
                visit = null
                player?.invoke(playable)
            }
        }
    }
}
