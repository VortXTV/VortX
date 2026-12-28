package com.vortx.android.ui.components

import androidx.compose.foundation.gestures.ScrollableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.ContentScale
import coil3.compose.AsyncImage
import coil3.compose.LocalPlatformContext
import coil3.compose.rememberConstraintsSizeResolver
import coil3.request.ImageRequest
import coil3.request.crossfade
import coil3.request.maxBitmapSize
import coil3.size.Dimension
import coil3.size.Size
import coil3.size.SizeResolver
import com.vortx.android.ui.prefs.LocalVisualEffects
import com.vortx.android.ui.prefs.artworkDecodeSize
import kotlinx.coroutines.flow.first

private val LocalBrowseMovement = compositionLocalOf<(() -> Boolean)?> { null }

/** A nested rail may be moving in either axis. Read scroll state only when a new image needs a size. */
@Composable
internal fun BrowseMotion(state: ScrollableState, content: @Composable () -> Unit) {
    val outer = LocalBrowseMovement.current
    val moving = remember(state, outer) { { state.isScrollInProgress || outer?.invoke() == true } }
    CompositionLocalProvider(LocalBrowseMovement provides moving, content = content)
}

internal class BrowsingArtworkSize(
    private val measured: SizeResolver,
    private val limit: Int,
    private val moving: (() -> Boolean)?,
) : SizeResolver {
    override suspend fun size(): Size {
        // The requested cell can change dimensions while entering a rail. Sample it only at rest.
        if (moving != null) snapshotFlow { moving() }.first { !it }
        val bounds = measured.size()
        val edge = artworkDecodeSize(
            (bounds.width as? Dimension.Pixels)?.px ?: 0,
            (bounds.height as? Dimension.Pixels)?.px ?: 0,
            limit,
        )
        return Size(edge, edge)
    }
}

internal fun artworkCandidates(urls: List<String?>): List<String> =
    urls.mapNotNull { it?.trim()?.takeIf(String::isNotEmpty) }.distinct()

internal fun nextArtworkCandidate(current: Int, failed: Int, count: Int): Int =
    if (current == failed && current < count) current + 1 else current

internal fun preferredArtworkCandidates(urls: List<String?>, fallbackUrl: String?): List<String> =
    artworkCandidates(urls).filterNot { it == fallbackUrl?.trim() }

/** Try each metadata URL once. A new title/URL list owns fresh state; old errors cannot advance it. */
@Composable
internal fun FallbackArtwork(
    urls: List<String?>,
    contentDescription: String?,
    modifier: Modifier = Modifier,
    placeholder: @Composable () -> Unit = {},
    /** Caps the decoded size (longest edge, px) below the on-screen size; null decodes at the view size. */
    maxDecodePx: Int? = null,
    /** Keep existing Crop/FILL requests by default; scoped callers can bound the decode with FIT. */
    decodeScale: coil3.size.Scale = coil3.size.Scale.FILL,
    contentScale: ContentScale = ContentScale.Crop,
    /** Keep the shared ImageLoader default when null; startup covers explicitly pass false. */
    crossfade: Boolean? = null,
    onLoaded: (() -> Unit)? = null,
) {
    val candidates = artworkCandidates(urls)
    key(candidates) {
        var index by remember { mutableIntStateOf(0) }
        val requestIndex = index
        Box(modifier = modifier) {
            placeholder()
            candidates.getOrNull(requestIndex)?.let { url ->
                val context = LocalPlatformContext.current
                // A fixed startup or picker request must match the dimensions already preloaded.
                val effects = if (maxDecodePx == null) LocalVisualEffects.current else null
                val limit = effects?.artworkLimitPx
                val moving = if (effects?.lightweight == true) LocalBrowseMovement.current else null
                val measured = if (limit != null) rememberConstraintsSizeResolver() else null
                val fade = if (effects?.lightweight == true) false else crossfade
                val model = remember(context, url, measured, limit, moving, maxDecodePx, decodeScale, fade) {
                    if (limit == null && maxDecodePx == null && fade == null) url
                    else ImageRequest.Builder(context).data(url).apply {
                        if (limit != null && measured != null) {
                            size(BrowsingArtworkSize(measured, limit, moving))
                            scale(coil3.size.Scale.FIT).precision(coil3.size.Precision.EXACT)
                            maxBitmapSize(Size(limit, limit))
                        } else if (maxDecodePx != null) {
                            size(maxDecodePx).scale(decodeScale).precision(coil3.size.Precision.INEXACT)
                        }
                        fade?.let { requested -> crossfade(requested) }
                    }.build()
                }
                AsyncImage(
                    model = model,
                    contentDescription = contentDescription,
                    contentScale = contentScale,
                    modifier = Modifier.fillMaxSize().then(measured ?: Modifier),
                    onSuccess = { if (index == requestIndex) onLoaded?.invoke() },
                    onError = { index = nextArtworkCandidate(index, requestIndex, candidates.size) },
                )
            }
        }
    }
}

/** Draw the poster immediately and keep it until a preferred wide image has actually decoded. */
@Composable
internal fun ArtworkOverFallback(
    preferred: List<String?>,
    contentDescription: String?,
    fallback: @Composable BoxScope.() -> Unit,
    preferredOverlay: @Composable BoxScope.() -> Unit = {},
) {
    val candidates = artworkCandidates(preferred)
    key(candidates) {
        var preferredLoaded by remember { mutableStateOf(false) }
        Box(Modifier.fillMaxSize()) {
            if (!preferredLoaded) fallback()
            FallbackArtwork(
                urls = candidates,
                contentDescription = contentDescription,
                modifier = Modifier.fillMaxSize(),
                // A crossfade after removing the poster would briefly reveal a blank card.
                crossfade = false,
                onLoaded = { preferredLoaded = true },
            )
            if (preferredLoaded) preferredOverlay()
        }
    }
}
