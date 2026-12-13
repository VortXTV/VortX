package com.vortx.android.mediaserver

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import java.util.UUID
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Lives only in the original foreground native binding. Rows contain no transport authority. */
internal class MediaServerSelection(
    private val config: MediaServerConfig,
    private val hit: MediaServerHit,
    val current: () -> Boolean,
    private val refusal: (Int) -> Unit,
) {
    val row = MediaServerRepository.synthetic(hit)
    fun resolve(source: StreamSource, mounted: () -> Boolean): Playable {
        check(source.nativePlaybackToken != null && source == row.copy(nativePlaybackToken = source.nativePlaybackToken) &&
            config.id == hit.serverId && config.kind == hit.kind && current() && mounted()) {
            "Server source changed. Reload sources."
        }
        val active = { current() && mounted() }
        val target = when (config.kind) {
            MediaServerKind.JELLYFIN, MediaServerKind.EMBY ->
                JellyfinProvider(config).streamUrl(hit.itemId, hit.mediaSourceId, hit.container)
            MediaServerKind.PLEX -> {
                val bases = config.urls.ifEmpty { listOf(config.baseUrl) }.mapNotNull(MediaServerResolve::normalizedBase)
                val parsed = hit.streamUrl.toHttpUrlOrNull()
                hit.streamUrl.takeIf { value ->
                    bases.any { value.startsWith("$it/") } && parsed != null &&
                        parsed.queryParameterValues("X-Plex-Token") == listOf(config.apiKey)
                }
            }
        }
        check(target != null && target == hit.streamUrl) { "Server file changed. Reload sources." }
        val auth = if (config.kind == MediaServerKind.JELLYFIN) config.accessHeaders().getValue("Authorization") else null
        val lease = MediaServerPlayback("vortx-server://media/${UUID.randomUUID()}", target, auth, active, refusal, kind = config.kind)
        return Playable(lease.handle, source.title,
            isDolbyVision = StreamRanking.isDolbyVision(source), isAtmos = StreamRanking.isAtmos(source),
            playbackLease = lease, providerAdmission = lease::active)
    }
}
