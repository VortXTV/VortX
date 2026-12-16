package com.vortx.android.mediaserver

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import java.util.UUID
import org.json.JSONArray
import okhttp3.Call
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

internal val serverItemGuid = Regex("[0-9a-fA-F]{32}|[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")

/** Process-only evidence for rechecking the original against the current server and its download policy. */
internal class MediaServerOriginal(
    val config: MediaServerConfig,
    val hit: MediaServerHit,
    val rowId: String,
    val plex: PlexDownloadPart?,
    val current: () -> Boolean,
    val refusal: (Int) -> Unit,
) {
    override fun toString() = "MediaServerOriginal(<private>)"
}

/** Lives only in the original foreground native binding. Rows contain no transport authority. */
internal class MediaServerSelection(
    private val config: MediaServerConfig,
    private val hit: MediaServerHit,
    val current: () -> Boolean,
    private val refusal: (Int) -> Unit,
    private val calls: Call.Factory = MediaServerHttp.client,
    private val conversionOwner: () -> Boolean = { false },
) {
    val row = MediaServerRepository.synthetic(hit)
    @Volatile internal var onlyVersion = true
    val requiresEditionResume get() = hit.hasAlternateCuts || !onlyVersion

    /** Row identity alone cannot prove an unchanged timeline after a file replacement or user change. */
    internal val editionDigest: String? by lazy {
        hit.plexStack?.let { return@lazy if (it.matches(config, hit)) it.digest else null }
        if (config.id != hit.serverId || config.kind != hit.kind || config.baseUrl.isBlank() || config.apiKey.isBlank() ||
            (hit.kind != MediaServerKind.PLEX && config.userId.isBlank()) ||
            hit.itemId.isBlank() || hit.editionId.isNullOrBlank() || hit.partId.isNullOrBlank() ||
            hit.partCount != 1 || (hit.sizeBytes ?: 0L) <= 0L || (hit.durationMs ?: 0L) <= 0L ||
            (hit.kind != MediaServerKind.PLEX && (hit.mediaSourceId != hit.editionId || hit.partId != hit.editionId))) {
            null
        } else {
            val identity = JSONArray(listOf("server-edition-v2", config.id.toString(), config.kind.wire,
                config.baseUrl, JSONArray(config.urls), config.userId, hit.streamUrl.substringBefore('?'),
                hit.type, hit.itemId, hit.editionId, hit.partId, hit.sizeBytes, hit.durationMs, hit.durationTicks,
                hit.itemVersion, hit.container, serverFileLabel(hit.fileName)))
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(config.apiKey.toByteArray(Charsets.UTF_8), "HmacSHA256"))
            mac.doFinal(identity.toString().toByteArray(Charsets.UTF_8))
                .joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        }
    }

    internal fun accepts(source: StreamSource, mounted: () -> Boolean): Boolean =
        !source.nativePlaybackToken.isNullOrBlank() && source == row.copy(nativePlaybackToken = source.nativePlaybackToken) &&
            config.id == hit.serverId && config.kind == hit.kind &&
            (hit.plexStack?.matches(config, hit) ?: (hit.partCount == 1)) && current() && mounted()

    fun originalDownload(source: StreamSource, mounted: () -> Boolean): MediaServerOriginal? {
        if (!accepts(source, mounted) || (hit.sizeBytes ?: 0) <= 0 || !validServerField(config.apiKey)) return null
        val plex = if (config.kind == MediaServerKind.PLEX) {
            PlexDownloadPart.selected(config, hit) ?: return null
        } else {
            val selected = hit.mediaSourceId ?: return null
            val count = hit.mediaSourceCount ?: return null
            if (hit.canDownload != true || hit.itemVersion.isNullOrBlank() || count !in 1..32 ||
                selected != hit.editionId || selected != hit.partId ||
                hit.streamUrl != JellyfinProvider(config).streamUrl(hit.itemId, selected, hit.container)) return null
            if (count == 1 && hit.itemId != selected) return null
            // Jellyfin versions have their own item IDs. Emby only documents an item-level download.
            if (count > 1 && (config.kind != MediaServerKind.JELLYFIN || (hit.durationTicks ?: 0) <= 0 ||
                    !serverItemGuid.matches(hit.itemId) || !serverItemGuid.matches(selected))) return null
            null
        }
        return MediaServerOriginal(config, hit, row.id, plex, { current() && mounted() }, refusal)
    }

    fun resolve(source: StreamSource, mounted: () -> Boolean): Playable {
        check(accepts(source, mounted)) { "Server source changed. Reload sources." }
        val active = { current() && mounted() }
        val stack = hit.plexStack?.mount().orEmpty()
        val target = if (stack.isNotEmpty()) "" else when (config.kind) {
            MediaServerKind.JELLYFIN, MediaServerKind.EMBY -> {
                check(hit.editionId == hit.mediaSourceId && hit.partId == hit.mediaSourceId) {
                    "Server version changed. Reload sources."
                }
                JellyfinProvider(config).streamUrl(hit.itemId, hit.mediaSourceId, hit.container)
            }
            MediaServerKind.PLEX -> {
                val bases = config.urls.ifEmpty { listOf(config.baseUrl) }.mapNotNull(MediaServerResolve::normalizedBase)
                val parsed = hit.streamUrl.toHttpUrlOrNull()
                hit.streamUrl.takeIf { value ->
                    parsed != null && parsed.querySize == 1 && parsed.fragment == null &&
                        parsed.queryParameterValues("X-Plex-Token") == listOf(config.apiKey) &&
                        bases.any { base ->
                            value.startsWith("$base/") && when {
                                hit.editionId == null && hit.partId == null -> true
                                hit.editionId == null || hit.partId == null -> false
                                else -> validPlexPart(value.removePrefix(base).substringBefore('?'), hit.partId)
                            }
                        }
                }
            }
        }
        check(target != null && target == hit.streamUrl) { "Server file changed. Reload sources." }
        val auth = if (config.kind == MediaServerKind.JELLYFIN) config.accessHeaders().getValue("Authorization") else null
        val lease = MediaServerPlayback("vortx-server://media/${UUID.randomUUID()}", target, auth, active, refusal, calls,
            kind = config.kind, editionHandle = editionDigest, periods = stack,
            segmentReader = if (onlyVersion) ServerSegmentReader.forSelection(config, hit, calls) else null,
            progressTarget = if (onlyVersion) JellyfinProgressTarget.forSelection(config, hit) else null,
            plexPartId = hit.partId.takeIf { config.kind == MediaServerKind.PLEX && hit.editionId != null },
            textTarget = JellyfinTextTarget.forSelection(config, hit),
            videoTarget = JellyfinVideoTarget.forSelection(config, hit) { current() && conversionOwner() })
        return Playable(lease.handle, source.title,
            isDolbyVision = StreamRanking.isDolbyVision(source), isAtmos = StreamRanking.isAtmos(source),
            playbackLease = lease, providerAdmission = lease::active)
    }
}
