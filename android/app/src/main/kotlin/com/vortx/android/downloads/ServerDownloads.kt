package com.vortx.android.downloads

import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerOriginal
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.ServerOriginalReference
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.usenet.RecoveryFiles
import java.security.MessageDigest
import java.util.UUID
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import org.json.JSONObject

/** Count a fractional millisecond against the budget. Conflicting clocks cannot prove a duration. */
internal fun serverTripRuntime(ticks: Long?, durationMs: Long?): Long? {
    val fromTicks = ticks?.let {
        if (it !in 1L..864_000_000_000L) return null
        1 + (it - 1) / 10_000
    }
    if (fromTicks != null && durationMs != null && fromTicks != durationMs) return null
    return (fromTicks ?: durationMs)?.takeIf { it in 1L..86_400_000L }
}

/** Only an original selected in the foreground can issue a single worker grant. */
internal object ServerDownloads {
    const val MARKER = "vortx-offline:original-v1"
    const val RECOVERED = "vortx-offline:recovered-v1"
    private const val UNBOUND = "vortx-offline:unverified"
    const val RESELECT = "Select the same original in Sources to resume or restart."
    const val UNAVAILABLE = "Offline saving needs separate download permission for one original file with a verified size and version."
    private val digestPattern = Regex("[a-f0-9]{64}")
    private val tag = Regex("\"[!#-~]{1,256}\"")

    fun digest(vararg fields: String): String {
        val input = fields.joinToString("") { "${it.length}:$it" }
        return MessageDigest.getInstance("SHA-256").digest(input.toByteArray()).joinToString("") { "%02x".format(it) }
    }

    fun owner(account: String, profile: String) = digest("viewer", account, profile)

    fun viewer(): String? {
        val token = MediaServerRepository.viewer() ?: return null
        val store = ProfileStore.sharedOrNull() ?: return null
        val roster = store.pickerRoster.value ?: return null
        return owner(roster.account.id, roster.activeID).takeIf {
            roster.account.id.isNotBlank() && roster.activeID.isNotBlank() && store.pickerRoster.value === roster &&
                MediaServerRepository.viewer() === token
        }
    }

    fun visible(row: DownloadRecord, viewer: String?): Boolean {
        if (row.remoteURL == OfflineSource.MARKER) return OfflineSource.visible(row, OfflineOwner.currentKey())
        val ref = row.serverOriginal ?: return !scoped(row)
        return (row.remoteURL == MARKER || recovered(row)) && ref.owner == viewer && row.headers == null
    }

    fun scoped(row: DownloadRecord) = row.serverOriginal != null || row.remoteURL == UNBOUND ||
        row.remoteURL == MARKER || row.remoteURL == RECOVERED || row.remoteURL == OfflineSource.MARKER

    /** A recovered copy uses only the viewer and opaque edition fields of the local index.
     * It can never be used as a server grant, a playback locator or a resumable job. */
    fun recovered(row: DownloadRecord) = row.remoteURL == RECOVERED && row.serverOriginal != null &&
        row.state == DownloadState.COMPLETED && row.bytesDone == row.bytesTotal && row.bytesTotal in 1L..RecoveryFiles.MAX_VIDEO &&
        row.headers == null && row.transferGeneration == null && row.debridOwnerIdentity == null &&
        row.debridOwnerGeneration == null && row.representationETag == null && !row.isTorrent &&
        digestPattern.matches(row.serverOriginal.owner) && digestPattern.matches(row.serverOriginal.edition)

    fun requiresConsent(source: StreamSource): Boolean = source.isMediaServer ||
        source.vortxProvider?.let { runCatching { UUID.fromString(it).toString().equals(it, true) }.getOrDefault(false) } == true

    fun visible(row: DownloadRecord) = !scoped(row) ||
        visible(row, if (row.remoteURL == OfflineSource.MARKER) null else viewer())

    fun visibleRows(rows: List<DownloadRecord>): List<DownloadRecord> {
        if (rows.none(::scoped)) return rows
        val viewer = viewer()
        return rows.filter { visible(it, viewer) }
    }

    /** A title or episode button carries no edition choice. Let the viewer pick from Downloads. */
    fun implicitCopies(rows: List<DownloadRecord>, sameTitle: Boolean = false): List<DownloadRecord> {
        if (rows.none(::scoped)) return rows
        // Detail has already resolved the original route and recovered ID to one title.
        fun coordinate(row: DownloadRecord) = Triple(if (sameTitle) row.type else row.contentId, row.season, row.episode)
        val ambiguous = rows.filter { it.state == DownloadState.COMPLETED }.groupBy(::coordinate)
            .filterValues { it.size > 1 && it.any(::scoped) }.keys
        return rows.filterNot { coordinate(it) in ambiguous }
    }

    // Never store a server-controlled raw ETag. Validate a suffix's strong tag against
    // this digest before touching the old prefix.
    fun validator(raw: String?): String? = raw?.takeIf(tag::matches)?.let { digest("etag", it) }

    fun reserved(url: String, headers: Map<String, String>?): Boolean {
        if (url.startsWith("vortx-server:", true) || url.startsWith("vortx-offline:", true)) return true
        if (headers.orEmpty().any { (key, value) ->
                key.equals("X-Plex-Token", true) || key.equals("X-Emby-Token", true) ||
                    key.equals("Authorization", true) && value.trimStart().startsWith("MediaBrowser ", true)
            }) return true
        val parsed = url.toHttpUrlOrNull() ?: return false
        if (parsed.queryParameterNames.any { it.equals("X-Plex-Token", true) }) return true
        val path = parsed.pathSegments.map { it.lowercase() }
        if (path.size >= 5 && path[path.size - 5] == "library" && path[path.size - 4] == "parts" &&
            parsed.queryParameterNames.any { it.equals("download", true) }) return true
        return path.size >= 3 && ((path[path.size - 3] == "videos" && path.last().substringBefore('.') == "stream") ||
            (path[path.size - 3] == "items" && path.last() == "download")) &&
            parsed.queryParameterNames.any { it.equals("api_key", true) || it.equals("ApiKey", true) }
    }

    fun readReference(value: JSONObject?): ServerOriginalReference? {
        if (value == null) return null
        val owner = value.opt("owner") as? String ?: return null
        val edition = value.opt("edition") as? String ?: return null
        val duration = when (val raw = value.opt("playerDurationMs")) {
            null -> null
            is Int -> raw.toLong()
            is Long -> raw
            else -> return null
        }
        val witness = value.opt("playerFileWitness")?.let { (it as? String)?.takeIf(digestPattern::matches) ?: return null }
        if ((duration == null) != (witness == null)) return null
        return ServerOriginalReference(owner, edition, duration, witness)
            .takeIf { digestPattern.matches(owner) && digestPattern.matches(edition) }
    }

    /** Old streaming records have no proven owner. Keep files and identity, strip reusable transport. */
    fun sanitize(row: DownloadRecord, declared: Boolean = false): DownloadRecord {
        if (OfflineSource.duration(row) != null) return row
        if (recovered(row)) return row.copy(poster = null, sourceName = "Recovered copy", qualityText = null,
            taskIdentifier = null, retryNote = null, errorText = null)
        if (row.remoteURL == MARKER && row.serverOriginal != null && row.headers == null &&
            digestPattern.matches(row.serverOriginal.owner) && digestPattern.matches(row.serverOriginal.edition)) {
            return row.copy(representationETag = row.representationETag?.takeIf(digestPattern::matches), poster = null)
        }
        // Classify protected originals before dropping request evidence. A plain completed row
        // needs a nonblank marker for the canonical index, never a usable transport or validator.
        if (!declared && row.serverOriginal == null && !reserved(row.remoteURL, row.headers)) {
            if (row.state != DownloadState.COMPLETED) return row
            val marker = if (row.remoteURL == PeerDownload.MARKER) PeerDownload.MARKER else "vortx-local:completed"
            if (row.remoteURL == marker && row.headers == null && row.representationETag == null) return row
            return row.copy(remoteURL = marker, headers = null, representationETag = null)
        }
        return row.copy(remoteURL = UNBOUND, headers = null, poster = null, sourceName = null, qualityText = null,
            serverOriginal = null, debridOwnerIdentity = null, debridOwnerGeneration = null,
            transferGeneration = null, representationETag = null, taskIdentifier = null, retryNote = null,
            errorText = null, state = if (row.state == DownloadState.COMPLETED) row.state else DownloadState.PAUSED)
    }

    fun select(original: MediaServerOriginal, episode: Episode?, contentId: String, name: String): ServerDownloadOffer? {
        val token = MediaServerRepository.viewer() ?: return null
        val viewer = viewer() ?: return null
        val hit = original.hit
        val config = original.config
        val snapshot = MediaServerRepository.catalogSnapshot()
        if (config !in snapshot.configs) return null
        val file = ServerOriginalFile.selected(original, episode?.season, episode?.episode) ?: return null
        val ref = file.reference(viewer, config)
        val videoId = episode?.id ?: contentId
        val existing = DownloadStore.records.value.filter { it.remoteURL == MARKER && it.serverOriginal == ref }
        val previous = existing.singleOrNull()
        if (existing.size > 1 || previous != null && (previous.contentId != contentId || previous.videoId != videoId ||
                previous.type != (if (episode == null) "movie" else "series") ||
                previous.season != file.season || previous.episode != file.episode || previous.bytesTotal != file.bytes ||
                previous.localFilename != "${previous.id}.${file.container}")) return null
        val id = previous?.id ?: UUID.randomUUID().toString()
        val version = hit.editionLabel?.substringBefore(" · ")?.takeIf { it.matches(Regex("Version [1-9][0-9]{0,3}")) }
        val quality = listOfNotNull(version, hit.resolution?.let { "${it}p" }, file.container.uppercase()).joinToString(" · ")
        val row = previous?.retainingRelease(episode?.automaticReleaseAtMs) ?: DownloadRecord(
            id = id, contentId = contentId, videoId = videoId,
            type = if (episode == null) "movie" else "series", season = file.season, episode = file.episode,
            episodeReleaseAtMs = episode?.automaticReleaseAtMs,
            name = name, sourceName = "Server original", qualityText = quality, remoteURL = MARKER, serverOriginal = ref,
            tripRuntimeMs = serverTripRuntime(file.ticks, file.plex?.durationMs),
            localFilename = "$id.${file.container}", bytesTotal = file.bytes)
        val grant = ServerDownloadGrant(file, ref, token, snapshot.generation, config.id)
        return ServerDownloadOffer(row, previous, grant).takeIf { grant.config() != null && original.current() }
    }
}

internal class ServerDownloadOffer(val row: DownloadRecord, val previous: DownloadRecord?, val grant: ServerDownloadGrant)

/** The generation and token are process-only. A new process can recover a file, never a pending open. */
internal class ServerDownloadGrant(
    val file: ServerOriginalFile,
    val ref: ServerOriginalReference,
    private val token: PlaybackOwnerToken,
    private val generation: Long,
    private val server: UUID,
) {
    private val boundary = MediaServerRepository.configurationBoundary.value
    private val profile = ProfileStore.sharedOrNull()?.preparedPlaybackAccess

    /** Non-blocking final check inside file/index critical sections. */
    fun live() = token.isActive && boundary == MediaServerRepository.configurationBoundary.value &&
        server !in MediaServerRepository.refused.value && profile != null &&
        ProfileStore.sharedOrNull()?.preparedPlaybackAccess === profile

    fun config(): MediaServerConfig? {
        if (!live() || MediaServerRepository.viewer() !== token || ServerDownloads.viewer() != ref.owner) return null
        val snapshot = MediaServerRepository.catalogSnapshot()
        if (snapshot.generation != generation) return null
        return snapshot.configs.singleOrNull { it.id == server && file.supported(it) &&
            file.reference(ref.owner, it) == ref && live() }
    }

    fun reportExpiredLogin() {
        if (live()) MediaServerRepository.refused(server, generation, token, 401)
    }

    suspend fun verifiedConfig(current: () -> Boolean): MediaServerConfig {
        val config = checkNotNull(config())
        check(DownloadDiscovery.run("server:$server", isCurrent = current) {
            file.verify(config, current)
            true
        } == true)
        check(current() && this.config() == config)
        return config
    }
}

internal class ServerDownloadPermit(val grant: ServerDownloadGrant, val offset: Long, val observedBytes: Long)
