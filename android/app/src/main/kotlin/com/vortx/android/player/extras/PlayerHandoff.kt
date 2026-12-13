package com.vortx.android.player.extras

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import com.vortx.android.model.Playable

/**
 * Sending the current stream OUT of the player: the system share sheet and a hand-off to a user-chosen
 * external player. The Android analogue of Apple's `ShareSheet` + `ExternalPlayer`, adapted to Android's
 * Intent model: instead of Apple's curated per-app URL schemes we fire `ACTION_VIEW` / `ACTION_SEND` through
 * the system chooser, so EVERY installed video player is offered and Android remembers the viewer's "always"
 * choice itself (no per-app default to persist, and nothing platform-specific to sync).
 */
object PlayerHandoff {

    /**
     * Whether this stream can meaningfully leave the app. A loopback torrent stream (served by the in-process
     * streaming server on 127.0.0.1) is not reachable by another app or device, and a trailer is not a stream
     * a viewer shares, so both are excluded. Mirrors Apple's `canRouteExternally` gate (non-torrent, real
     * remote URL).
     */
    fun canRouteExternally(playable: Playable): Boolean {
        if (playable.isTorrent || playable.isTrailer) return false
        val url = playable.url
        val isRemote = url.startsWith("http://", ignoreCase = true) || url.startsWith("https://", ignoreCase = true)
        val isLoopback = url.contains("127.0.0.1") || url.contains("://localhost")
        return isRemote && !isLoopback
    }

    /** Share the current stream link through the system share sheet (title as subject, URL as the text). */
    fun shareStream(context: Context, playable: Playable) {
        val send = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_SUBJECT, playable.title)
            putExtra(Intent.EXTRA_TEXT, playable.url)
        }
        launch(context, Intent.createChooser(send, "Share stream"), "No app can share this link")
    }

    /**
     * Hand the current stream to another installed player via `ACTION_VIEW` with a video MIME, through the
     * system chooser so the viewer picks (and Android remembers). Passes the title and, best-effort, the
     * per-stream HTTP headers in the array form MX Player / VLC read, so an add-on stream that needs a Referer
     * or User-Agent still plays. Mirrors Apple's deep-link hand-off, in Android's Intent idiom.
     */
    fun openInExternalPlayer(context: Context, playable: Playable, subtitle: HandoffSubtitle? = null) {
        launch(context, Intent.createChooser(externalPlayerIntent(playable, positionMs = 0L, subtitle), "Open in another player"),
            "No external player is installed")
    }

    /**
     * The same hand-off, started for a result so the viewer comes back to where they stopped (Apple's
     * Infuse `position` + `x-success` round trip): the other player starts at [positionMs] and, through the
     * MX Player result API that MX, Just Player and mpv-android share (VLC answers with its own keys),
     * reports its stopping point to [launch]'s result. Read it back with [returnedPositionMs]. The viewer's
     * chosen [subtitle] goes with the video in the extras those players document (see [subtitleExtras]).
     */
    fun openInExternalPlayerForResult(
        context: Context,
        playable: Playable,
        positionMs: Long,
        subtitle: HandoffSubtitle? = null,
        launch: (Intent) -> Unit,
    ) {
        val chooser = Intent.createChooser(externalPlayerIntent(playable, positionMs, subtitle), "Open in another player")
        runCatching { launch(chooser) }
            .onFailure { Toast.makeText(context.applicationContext, "No external player is installed", Toast.LENGTH_SHORT).show() }
    }

    private fun externalPlayerIntent(playable: Playable, positionMs: Long, subtitle: HandoffSubtitle?) =
        Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(Uri.parse(playable.url), "video/*")
            putExtra("title", playable.title)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (playable.headers.isNotEmpty()) {
                // MX Player / VLC convention: a flat [name, value, name, value, ...] string array.
                val flat = playable.headers.flatMap { (name, value) -> listOf(name, value) }.toTypedArray()
                putExtra("headers", flat)
            }
            startPositionMs(positionMs)?.let { putExtra("position", it) }
            putExtra("return_result", true)
            subtitleExtras(subtitle)?.let { extras ->
                if (extras.subs.isNotEmpty()) {
                    val uris = extras.subs.map(Uri::parse).toTypedArray()
                    putExtra(EXTRA_SUBS, uris)
                    putExtra(EXTRA_SUBS_ENABLE, uris)
                    // MX Player pairs each name with the subtitle at the same place, so a partial list is left out.
                    if (extras.names.size == extras.subs.size) putExtra(EXTRA_SUBS_NAME, extras.names.toTypedArray())
                }
                extras.localPath?.let { putExtra(EXTRA_SUBTITLES_LOCATION, it) }
            }
        }

    /**
     * The subtitle extras for [subtitle], or null when there is nothing another app could read. Only the extras
     * the players' own documentation names are used: MX Player's `subs` (Uri[]) loads a subtitle, `subs.name`
     * (String[]) names it and `subs.enable` (Uri[]) turns it on; mpv-android reads `subs` and `subs.enable`; VLC's
     * `subtitles_location` takes a local file path only. A web address goes to the first three; a local file path
     * goes only to VLC's. Anything on this device's loopback, a content or data address, an app-private file
     * address and a relative path are never handed over, because the other app cannot reach them.
     */
    internal fun subtitleExtras(subtitle: HandoffSubtitle?): SubtitleExtras? {
        val location = subtitle?.location?.trim().orEmpty()
        if (location.startsWith("/")) {
            // A file in this app's own storage cannot be read by another app.
            return if (location.startsWith("/data/")) null else SubtitleExtras(localPath = location)
        }
        val host = webHost(location) ?: return null
        if (isLoopback(host)) return null
        val name = subtitle?.name?.trim().orEmpty()
        return SubtitleExtras(subs = listOf(location), names = if (name.isEmpty()) emptyList() else listOf(name))
    }

    /** The lower-case host of an http or https address, without brackets, user or port; null for anything else. */
    private fun webHost(location: String): String? {
        val scheme = location.substringBefore("://", missingDelimiterValue = "").lowercase()
        if (scheme != "http" && scheme != "https") return null
        val authority = location.substringAfter("://").substringBefore('/').substringBefore('?').substringBefore('#')
        val hostAndPort = authority.substringAfterLast('@')
        val host = if (hostAndPort.startsWith("[")) hostAndPort.substringAfter('[').substringBefore(']')
        else hostAndPort.substringBefore(':')
        return host.lowercase().takeIf { it.isNotEmpty() }
    }

    private fun isLoopback(host: String): Boolean =
        host == "localhost" || host.endsWith(".localhost") || host == "::1" || host == "0.0.0.0" || host.startsWith("127.")

    private const val EXTRA_SUBS = "subs"
    private const val EXTRA_SUBS_NAME = "subs.name"
    private const val EXTRA_SUBS_ENABLE = "subs.enable"
    private const val EXTRA_SUBTITLES_LOCATION = "subtitles_location"

    /** The start the MX Player API accepts (whole milliseconds as an Int), or null to start at the beginning. */
    fun startPositionMs(positionMs: Long): Int? =
        positionMs.takeIf { it >= MIN_START_MS && it <= Int.MAX_VALUE }?.toInt()

    /**
     * Where the viewer stopped in the external player, or null when nothing usable came back. Reads the MX
     * Player result API (`position` / `duration` Int ms, `end_by`) and VLC's (`extra_position` /
     * `extra_duration` Long ms) through [extra]. A finished playback lands on the end; a position under five
     * seconds is ignored so opening and immediately closing the other player never wipes a resume point.
     */
    fun returnedPositionMs(ok: Boolean, extra: (String) -> Any?, knownDurationMs: Long): Long? {
        if (!ok) return null
        val duration = ((extra("duration") ?: extra("extra_duration")) as? Number)?.toLong()?.takeIf { it > 0 }
            ?: knownDurationMs.takeIf { it > 0 }
        val position = if (extra("end_by") == "playback_completion") duration
        else ((extra("position") ?: extra("extra_position")) as? Number)?.toLong()
        val usable = position?.takeIf { it >= MIN_START_MS } ?: return null
        return duration?.let { minOf(usable, it) } ?: usable
    }

    private const val MIN_START_MS = 5_000L

    /** Start an activity fail-soft: an unresolved chooser (nothing installed) shows a toast, never crashes. */
    private fun launch(context: Context, intent: Intent, emptyMessage: String) {
        // A non-activity context needs NEW_TASK; harmless when the context is already an activity.
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        runCatching { context.startActivity(intent) }
            .onFailure { Toast.makeText(context.applicationContext, emptyMessage, Toast.LENGTH_SHORT).show() }
    }
}

/** The subtitle the viewer chose, handed to another player with the video: where it is, and the name to show. */
data class HandoffSubtitle(val location: String, val name: String? = null)

/** Which documented subtitle extras a hand-off carries; see [PlayerHandoff.subtitleExtras]. */
internal data class SubtitleExtras(
    val subs: List<String> = emptyList(),
    val names: List<String> = emptyList(),
    val localPath: String? = null,
)
