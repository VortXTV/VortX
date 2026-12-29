package com.vortx.android.trailer

import android.content.Context
import com.vortx.android.model.Playable
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.model.TrailerRequest
import com.vortx.android.net.VortXEdgeAuth
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.time.TimeSource

/// Turns a YouTube trailer id into a directly-playable [Playable], the ONE place the client resolver, the
/// loopback range-proxy, and the worker fallback are wired together (the Android analogue of the trailer play
/// path the Apple `MPVMetalViewController` / `iOSDetailView` assemble). Detail/hero UI calls [trailerPlayable]
/// and hands the result to the existing player pipeline; it never talks to [YouTubeDirectResolver] or
/// [VXTrailerProxy] directly.
///
/// A verified provider playlist plays directly. Progressive files and selected dub pairs
/// keep their existing transport. A resolver miss can still use the configured worker.
object TrailerCoordinator {

    data class AudioLanguages(val selected: String?, val available: List<String>)

    private val forcedLanguageLock = Any()
    private val forcedLanguages = HashMap<String, String>()

    /** Queue a one-play language override so Detail can keep using DetailViewModel.playTrailer unchanged. */
    fun forceNextAudioLanguage(youTubeId: String, language: String) {
        val id = youTubeId.trim()
        val code = language.trim().lowercase()
        if (id.isEmpty() || code.isEmpty()) return
        synchronized(forcedLanguageLock) { forcedLanguages[id] = code }
    }

    private fun consumeForcedAudioLanguage(youTubeId: String): String? =
        synchronized(forcedLanguageLock) { forcedLanguages.remove(youTubeId) }

    /// Bound the entire client resolve (config scrape + the 4-client ladder). On timeout, fall to the worker.
    private const val RESOLVE_BUDGET_MS = 8_000L
    private val media = TrailerMedia()

    /// WHY audit 04.2: enumerate the current trailer's adaptive dubs through the same bounded resolver used
    /// for playback. A cached resolve makes the later chip tap immediate; worker-only trailers expose no list.
    suspend fun audioLanguages(context: Context, youTubeId: String): AudioLanguages? {
        if (!TrailerFlags.clientResolverEnabled(context)) return null
        val id = youTubeId.trim()
        if (id.isEmpty()) return null
        val preferred = TrackPreferencesStore(context.applicationContext).trailerAudioLanguages
        val resolved = withTimeoutOrNull(RESOLVE_BUDGET_MS) {
            YouTubeDirectResolver.resolve(id, preferred)
        } ?: return null
        return AudioLanguages(resolved.selectedAudioLanguage, resolved.availableAudioLanguages)
            .takeIf { it.available.size > 1 }
    }

    /// Build the [Playable] for [youTubeId]. [title] labels the player; [imdbId]/[year]/[mediaType] feed the
    /// worker fallback's `/clip` matching (mirrors [TrailerRequest]).
    suspend fun trailerPlayable(
        context: Context,
        youTubeId: String,
        title: String,
        imdbId: String? = null,
        year: String? = null,
        mediaType: String = "movie",
        forcedAudioLanguage: String? = null,
        autoplay: Boolean = false,
    ): Playable? {
        val id = youTubeId.trim()
        if (id.isEmpty()) return null
        val storedLanguages = TrackPreferencesStore(context.applicationContext).trailerAudioLanguages
        val requestedLanguage = forcedAudioLanguage?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
            ?: if (autoplay) null else consumeForcedAudioLanguage(id)
        // WHY audit 04.2: a tapped dub wins this resolve only; it never mutates the viewer's stored order.
        val prefLangs = buildList {
            requestedLanguage?.let(::add)
            addAll(storedLanguages.filterNot { it.equals(requestedLanguage, ignoreCase = true) })
        }

        val started = TimeSource.Monotonic.markNow()
        val resolved = if (TrailerFlags.clientResolverEnabled(context)) {
            withTimeoutOrNull(RESOLVE_BUDGET_MS) { YouTubeDirectResolver.resolve(id, prefLangs) }
        } else null
        return selectPlayback(resolved, title, RESOLVE_BUDGET_MS - started.elapsedNow().inWholeMilliseconds) {
            val request = TrailerRequest(title = title, youTubeID = id, year = year, mediaType = mediaType, imdbID = imdbId)
            val workerUrl = request.nativeFullTrailerURL(languageCode = prefLangs.firstOrNull()) ?: return@selectPlayback null
            Playable(url = VortXEdgeAuth.signedUrl(workerUrl), title = title, isTrailer = true)
        }
    }

    internal suspend fun selectPlayback(
        resolved: YouTubeDirectResolver.Resolved?,
        title: String,
        remainingMs: Long,
        playback: TrailerMedia = media,
        worker: () -> Playable?,
    ): Playable? {
        val selection = resolved?.let { playback.select(it, title, remainingMs) } ?: TrailerMedia.Selection.Miss
        currentCoroutineContext().ensureActive()
        if (resolved != null) YouTubeDirectResolver.finishManifest(resolved, remember = selection != TrailerMedia.Selection.Miss)
        return when (selection) {
            is TrailerMedia.Selection.Ready -> selection.playable
            TrailerMedia.Selection.Refused -> null
            TrailerMedia.Selection.Miss -> worker()
        }
    }
}
