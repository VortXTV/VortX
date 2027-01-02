package com.vortx.android.debrid

import com.vortx.android.diagnostics.DeviceServiceHealth
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.diagnostics.HealthStatus
import com.vortx.android.diagnostics.healthExchangeResult
import com.vortx.android.diagnostics.healthReply
import com.vortx.android.diagnostics.healthTransportFailure
import com.vortx.android.engine.SourceDecisions
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import com.vortx.android.player.warm.NextVideoBuffer
import com.vortx.android.player.warm.episodeDeliveryLabels
import com.vortx.android.player.warm.episodeExtra
import com.vortx.android.player.warm.episodeFileClaim
import com.vortx.android.player.warm.episodeLinkAgrees
import com.vortx.android.player.warm.episodePathLabels
import com.vortx.android.player.warm.mediaExtensions
import com.vortx.android.player.warm.namedFileFields
import com.vortx.android.player.warm.seasonHeading
import com.vortx.android.player.warm.withoutMemberCredit
import com.vortx.android.usenet.AddonUsenetSelection
import com.vortx.android.usenet.UsenetFallbackCreates
import kotlin.coroutines.EmptyCoroutineContext
import android.util.Log
import com.vortx.android.integrations.ProviderSubmissionReceipt
import com.vortx.android.integrations.NativeProviderAccess
import com.vortx.android.player.PlaybackOwnerEpoch
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URLEncoder
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.coroutineContext
import com.vortx.android.usenet.UsenetFilePattern

/** Shared by every child of one deliberate Play. A timeout or failure never refunds a dispatched write. */
private class ProviderPlay(val current: () -> Boolean, val spent: AtomicBoolean = AtomicBoolean(),
                           val profile: String? = null) :
    AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<ProviderPlay>
}

/** Capture at the gesture, before source loading or a pending player switch can change accounts. */
internal fun captureProviderGesture(): () -> Boolean {
    val epoch = PlaybackOwnerEpoch.capture()
    val credentials = NativeProviderAccess.readDelivery(emptySet())
    return {
        epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) && credentials != null &&
            NativeProviderAccess.readDelivery(emptySet(), credentials.owner) == credentials
    }
}

internal suspend fun <T> withProviderPlay(isCurrent: () -> Boolean, action: suspend () -> T): T {
    val existing = currentCoroutineContext()[ProviderPlay]
    val grant = if (existing == null) ProviderPlay(isCurrent)
        else ProviderPlay({ existing.current() && isCurrent() }, existing.spent, existing.profile)
    return withContext(grant) { action() }
}

/** In-memory proof carried by the accepted playable, never by a URL or a search result. */
class ProviderRenewal internal constructor(
    internal val owner: DebridOwnerToken, internal val revision: Long, internal val profile: String,
    internal val usenet: Boolean, internal val hash: String, internal val episode: DebridResolver.Episode?,
    internal val index: Int?, internal val pattern: String?, internal val transfer: Int,
    internal val file: DebridResolver.DebridFile,
    internal val addonSelection: AddonUsenetSelection? = null,
    internal val soleArticleVideo: Boolean = false,
    internal val tappedArticle: Boolean = false,
) : AbstractCoroutineContextElement(Key) {
    internal companion object Key : CoroutineContext.Key<ProviderRenewal>
}

/** In-memory provenance only. Keep the service URL and account reference out of public diagnostics. */
class TorrentPlayback internal constructor(
    internal val ref: DebridCoordinator.DebridPlaybackRef,
    internal val existing: ExistingTorrent? = null,
)

internal class ExistingTorrentRequest(val source: StreamSource, val route: TorrentRoutePreference) :
    AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<ExistingTorrentRequest>

    // Install the request and its route together so a general list preference cannot split them.
    suspend fun <T> resolve(block: suspend () -> T): T = withContext(this + route) { block() }
}

/** One saved ordinal on one listed source. This is never a submission credential. */
internal class CountedTorrentResume(
    val source: StreamSource, val service: DebridService, val episode: DebridResolver.Episode,
    val transfer: Int?, val fileId: Int?,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<CountedTorrentResume>
}

/** Read-only Continue Watching evidence. Never infer a provider ID from a torrent index. */
internal class IndexedTorBoxResume(
    val source: StreamSource, val transfer: Int, val fileId: Int, val episode: DebridResolver.Episode,
    val acceptsName: (String) -> Boolean,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<IndexedTorBoxResume> {
        fun coversSeason(label: String, season: Int) = seasonHeading.findAll(label).all {
            val first = it.groupValues[1].toInt()
            season in first..(it.groups[2]?.value?.toInt() ?: first)
        }

        fun unnamed(row: StreamSource, episode: DebridResolver.Episode): Boolean {
            if (row.filename != null || row.fileIdx == null || row.indexedTorrentEvidence != row.fileIdx) return false
            val lines = listOfNotNull(row.title, row.description, row.quality).flatMap { it.lines() }.map { it.trim() }
            if (lines.any { !coversSeason(it, episode.season) }) return false
            return lines.none { it.substringAfterLast('.', "").lowercase() in mediaExtensions ||
                episodeFileClaim(it, episode) == false || episodeExtra.containsMatchIn(it) } &&
                lines.any { episodeFileClaim(it, episode) == true || seasonHeading.containsMatchIn(it) }
        }
    }
}

/** Only the selected member of one live episode switch can carry this gesture. */
internal class ChosenEpisodeTorrent(
    val source: StreamSource, val target: com.vortx.android.model.Episode, private val current: () -> Boolean,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<ChosenEpisodeTorrent>
    private val used = AtomicBoolean()

    suspend fun <T> resolve(block: suspend () -> Result<T>): Result<T> {
        val held = currentCoroutineContext()[ExistingTorrentRequest]
        if (held?.source !== source || !current() || !used.compareAndSet(false, true))
            return Result.failure(DebridResolver.DebridException.OwnerChanged)
        return withProviderPlay(current) { withContext(this@ChosenEpisodeTorrent) { block() } }
    }
}

/** Metadata only. This never authorizes submission or changes the selected provider. */
internal class EpisodeArticleListing(
    val source: StreamSource, val target: com.vortx.android.model.Episode, val premiere: Int?,
    val tapped: Boolean = false,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<EpisodeArticleListing>
}

/** One episode press can submit one named NZB through its existing cloud-only route.
 * TorBox submits the whole NZB. Multi-file selectors may only read existing jobs. */
internal class ChosenEpisodeUsenet private constructor(
    val source: StreamSource, private val target: com.vortx.android.model.Episode, private val profile: String,
    val name: String, private val article: String, private val policy: AddonUsenetSelection,
    private val current: () -> Boolean,
) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<ChosenEpisodeUsenet> {
        private val episodeTitle = Regex("""(?i).+[ ._-]s[0-9]{1,4}e[0-9]{1,4}[ ._-]+(?:2160|1080|720|480)p""")

        private val bareEpisodeTitle = Regex("""(?i).+[ ._-]s[0-9]{1,4}e[0-9]{1,4}""")

        internal fun articleName(row: StreamSource, expected: DebridResolver.Episode, tapped: Boolean = false): String? {
            fun complete(name: String) = name.substringAfterLast('.', "").lowercase() in mediaExtensions ||
                WatchedRelease.completeEpisodeRelease(name, expected) ||
                tapped && (episodeTitle.matches(name) || bareEpisodeTitle.matches(name))
            val lines = listOfNotNull(row.title, row.description, row.quality)
                .asSequence().flatMap { it.lineSequence() }.map(String::trim)
            // Only the selected listing can supply the name. Never guess from an NZB address.
            val name = row.filename?.let { it.takeIf(::complete) ?: return null } ?: lines
                .filter { complete(it) || episodeTitle.matches(it) }.distinctBy { it.lowercase() }.singleOrNull()
                ?: return null
            val named = if (row.filename == null) row.copy(filename = name) else row
            for (line in lines) {
                val claim = episodeFileClaim(line, expected)
                if (claim == false && !WatchedRelease.coversEpisodeRange(line, name, expected) ||
                    claim == null && !IndexedTorBoxResume.coversSeason(line, expected.season)) return null
                if (line.substringAfterLast('.', "").lowercase() in mediaExtensions && !line.endsWith(name, true) &&
                    (claim != true || episodeExtra.containsMatchIn(line) ||
                        !WatchedRelease.sameSeriesName(named, named.copy(filename = line)))) return null
            }
            return name
        }

        fun forPress(
            row: StreamSource, target: com.vortx.android.model.Episode, profile: String, current: () -> Boolean,
        ): ChosenEpisodeUsenet? {
            val installation = row.sourceInstallation ?: return null
            val policy = installation.serviceRoutes ?: return null
            val expected = DebridResolver.Episode(target.season, target.episode)
            val name = articleName(row, expected) ?: return null
            val plain = name.withoutMemberCredit() ?: return null
            val article = row.usenetUrls.singleOrNull() ?: return null
            val link = runCatching { URI(article) }.getOrNull() ?: return null
            val service = WatchedRelease.aliasService(row) ?: return null
            val extension = name.substringAfterLast('.', "").lowercase()
            if (profile.isBlank() || target.id.isBlank() || !target.hasExplicitSeason || !target.hasExplicitEpisode ||
                target.season < 0 || target.episode <= 0 || !row.isUsenet || row.isTorrent || row.infoHash != null ||
                service.isNotEmpty() && !service.replace("_", "").equals(DebridService.TOR_BOX.id, true) ||
                !row.isFeatureCandidate || row.liveEvidence || row.isMediaServer || row.communityJsTransport ||
                row.vortxProvider != null || row.ytId != null || row.externalUrl != null ||
                row.requestHeaders.isNotEmpty() || row.nativePlaybackToken.isNullOrBlank() || row.addon.isBlank() ||
                row.fileIdx != null || row.fileMustInclude != null || row.videoSize?.let { it <= 0 } == true ||
                !link.scheme.equals("https", true) || link.host.isNullOrBlank() || link.rawUserInfo != null ||
                link.rawFragment != null || row.usenetKnownHash?.matches(Regex("[a-fA-F0-9]{32}")) == false ||
                name.isBlank() || name != name.trim() || name != name.mediaLeaf() || name.any(Char::isISOControl) ||
                extension == "m3u8" || extension == "mpd" ||
                episodeExtra.containsMatchIn(plain) || episodeFileClaim(name, expected) != true ||
                policy.slot != installation.usenetRouteSlot || !policy.admitsCloud() || !current()) return null
            return ChosenEpisodeUsenet(row, target, profile, name, article, policy, current)
        }
    }

    private val used = AtomicBoolean()

    suspend fun <T> resolve(row: StreamSource, selected: com.vortx.android.model.Episode, block: suspend () -> Result<T>): Result<T> {
        val context = currentCoroutineContext()
        if (row !== source || target != selected || !used.compareAndSet(false, true) || !current() ||
            !policy.admitsCloud() || context[ProviderRenewal] != null || context[ProviderPlay] != null ||
            context[ExistingTorrentRequest] != null) return Result.failure(DebridResolver.DebridException.OwnerChanged)
        return withProviderPlay({ current() && policy.admitsCloud() }) {
            withContext(this@ChosenEpisodeUsenet) { block() }
        }
    }

    fun isSupplement(member: String) = WatchedRelease.supplement(source.copy(filename = member), target.title)

    fun matches(url: String, knownHash: String?, episode: DebridResolver.Episode?, viewer: String?,
                selection: AddonUsenetSelection?) =
        viewer == profile && article == url && source.usenetKnownHash == knownHash &&
            episode == DebridResolver.Episode(target.season, target.episode) &&
            selection != null && selection.slot == policy.slot && selection.routes == policy.routes && selection.admitsCloud() &&
            policy.admitsCloud() && current()
}

internal class ProviderSource(val profile: String?, val current: () -> Boolean) : AbstractCoroutineContextElement(Key) {
    @Volatile var torrentFile: TorrentPlayback? = null
    companion object Key : CoroutineContext.Key<ProviderSource>
    @Volatile var renewal: ProviderRenewal? = null
    @Volatile var admission: (() -> Boolean)? = null
}

/** A repository binding narrows an existing gesture, but never creates authority for a background caller. */
internal suspend fun <T> withProviderSource(isCurrent: () -> Boolean, profile: String?, action: suspend () -> T): T {
    val source = ProviderSource(profile, isCurrent)
    val play = currentCoroutineContext()[ProviderPlay] ?: return withContext(source) { action() }
    val scoped = ProviderPlay({ play.current() && isCurrent() && (play.profile == null || play.profile == profile) },
        play.spent, profile)
    return withContext(scoped + source) { action() }
}

internal suspend fun providerPlayIsCurrent(): Boolean =
    currentCoroutineContext()[ProviderPlay]?.let { !it.spent.get() && it.current() } == true

/** Recheck the original gesture after its single dispatch. This cannot authorize a second write. */
internal suspend fun claimedProviderPlayCurrent(): () -> Boolean =
    currentCoroutineContext()[ProviderPlay]?.takeIf { it.spent.get() }?.current ?: { false }

internal suspend fun claimProviderPlay(): Boolean {
    currentCoroutineContext().ensureActive()
    val play = currentCoroutineContext()[ProviderPlay] ?: return false
    return play.current() && play.spent.compareAndSet(false, true)
}

/** Cache checks have no submission credential. Hold one anonymous lifetime across all chunks. */
private class CacheService(service: DebridService) : AbstractCoroutineContextElement(Key) {
    val health = DeviceServiceHealth.debrid(service)
    companion object Key : CoroutineContext.Key<CacheService>
}

private class ProviderCredential(val service: DebridService, val snapshot: DebridCredentialSnapshot) :
    AbstractCoroutineContextElement(Key) {
    val health = DeviceServiceHealth.debrid(service)
    companion object Key : CoroutineContext.Key<ProviderCredential>
}

private fun String.mediaLeaf(): String = substring(maxOf(lastIndexOf('/'), lastIndexOf('\\')) + 1)

// The add-on may round its size hint by up to 2% of the provider's byte count.
private fun DebridResolver.DebridFile.matchesExistingMember(leaf: String?, hint: Long?): Boolean =
    name.mediaLeaf().equals(leaf, true) && shortName.equals(leaf, true) && size > 0 &&
        (hint == null || hint > 0 && kotlin.math.abs(size - hint) <= size / 50)

/** One live opening of an already finished transfer. Never persist this or use it as a renewal ID. */
internal class ExistingTorrent(
    internal val url: String, internal val service: DebridService, internal val owner: DebridOwnerToken,
    internal val revision: Long, internal val profile: String, internal val hash: String, internal val index: Int?,
    internal val episode: DebridResolver.Episode?, internal val file: DebridResolver.DebridFile,
    private val installation: SourceInstallation, private val token: String, private val group: String?,
    private val indexedSource: StreamSource?, private val listedName: String?, private val countedSource: StreamSource?,
    private val current: () -> Boolean,
) {
    internal fun identifies(row: StreamSource, expected: DebridResolver.Episode?, profileId: String, address: String) =
        expected == episode && profileId == profile && address == url && row.sourceInstallation === installation &&
            row.nativePlaybackToken == token && row.bingeGroup == group && row.existingHash(service) == hash &&
            row.fileIdx == index && (if (indexedSource == null) listedName != null &&
                listedName.equals(row.existingMemberName(), true) && file.matchesExistingMember(file.shortName, row.videoSize)
                else row === indexedSource && index != null && row.indexedTorrentEvidence == index &&
                    service == DebridService.TOR_BOX && file.matchesExistingMember(file.shortName, row.videoSize)) &&
            (countedSource == null || countedSource === row) &&
            validExistingLink(address, file.shortName, expected, counted = countedSource != null) &&
            runCatching(current).getOrDefault(false)
}

// Some add-ons print the name in the description of an indexed file only.
// Demand one exact name, then verify it against the actual provider member.
// Never treat a torrent index as a provider file id or filtered list offset.
private fun StreamSource.existingMemberName(): String? {
    filename?.let { return it }
    if (fileIdx == null || indexedTorrentEvidence != fileIdx) return null
    return listOfNotNull(title, description, quality).asSequence().flatMap { it.lineSequence() }
        .map(String::trim).filter { it.substringAfterLast('.', "").lowercase() in mediaExtensions }
        .distinctBy { it.lowercase() }.singleOrNull()
}

private fun StreamSource.existingHash(service: DebridService): String? {
    val hash = torrentRouteHash() ?: return null
    if (!isFeatureCandidate || liveEvidence || communityJsTransport || vortxProvider != null || ytId != null ||
        addon.isBlank() || requestHeaders.isNotEmpty() || fileMustInclude != null || usenetKnownHash != null ||
        usenetServers.isNotEmpty() || StreamRanking.reportsCacheMiss(this)) return null
    val claim = WatchedRelease.aliasService(this) ?: return null
    if (claim.isNotEmpty() && !claim.replace("_", "").equals(service.id, true)) return null
    val suffix = bingeGroup?.substringAfterLast('|', "")
    if (suffix != null && suffix.matches(Regex("[a-fA-F0-9]{40}")) && !suffix.equals(hash, true)) return null
    return hash
}

private fun validExistingLink(address: String, name: String, episode: DebridResolver.Episode?,
                              singleArticle: Boolean = false, counted: Boolean = false): Boolean {
    val link = WatchedRelease.episodeDelivery(address) ?: return false
    val uri = runCatching { URI(address) }.getOrNull() ?: return false
    val projected = when {
        singleArticle && episode != null -> WatchedRelease.articleDeliveryLabels(link, episode, name)
        // The provider confirmed this exact ordinal. Keep checking every folder and selector.
        counted && link.pathSegments.last() == name && name.substringBeforeLast('.').all(Char::isDigit) ->
            link.newBuilder().setPathSegment(link.pathSegments.lastIndex, "file.mkv").build()
        else -> link.episodeDeliveryLabels()
    }
    if (uri.rawUserInfo != null || !uri.host.equals(link.host, true) || link.pathSegments.last().isEmpty() ||
        link.pathSegments.any { part -> part.any { it.isISOControl() || it == '\\' || it == '/' } } ||
        projected.episodePathLabels().any { episodeFileClaim(it, episode ?: DebridResolver.Episode(-1, -1)) == false } ||
        NextVideoBuffer.expiresAt(link)?.let { it <= System.currentTimeMillis() } == true ||
        !projected.episodeLinkAgrees(episode?.season, episode?.episode)) return false
    fun agrees(value: String): Boolean = when (value.substringAfterLast('.', "").lowercase()) {
        in mediaExtensions, "wmv", "flv" -> value.mediaLeaf().equals(name, true)
        "rar", "zip", "7z", "exe", "html", "iso", "torrent", "nzb" -> false
        else -> !episodeExtra.containsMatchIn(value.mediaLeaf())
    }
    return agrees(link.pathSegments.last()) && (0 until link.querySize).all { i ->
        val key = link.queryParameterName(i).lowercase()
        val value = link.queryParameterValue(i).orEmpty()
        key !in setOf("url", "uri", "redirect", "target", "link", "src") && "://" !in value &&
            (key !in namedFileFields || value.mediaLeaf().equals(name, true))
    }
}

/** Charge every row before filtering. An independent alias also costs bytes, a derived basename does not. */
private class ProviderInventory(initialBytes: Int = 0) {
    private var nodes = 0
    var pathBytes = initialBytes
        private set

    fun rows(count: Int) {
        if (count > MAX_NODES - nodes) throw DebridResolver.DebridException.NoMatchingFile
        nodes += count
    }

    fun path(name: String, alias: String = "") {
        charge(name)
        if (alias.isNotEmpty() && alias != name && alias != name.mediaLeaf()) charge(alias)
    }

    // Check the complete inventory before selecting a transfer or a recorded file ID.
    fun files(files: JSONArray?, key: String, alias: String? = null) {
        if (files == null) return
        rows(files.length())
        for (i in 0 until files.length()) {
            val file = files.optJSONObject(i) ?: continue
            path(file.optString(key, "").orEmpty(), alias?.let { file.optString(it, "") }.orEmpty())
        }
    }

    fun transfers(items: JSONArray, list: String, key: String, alias: String? = null) {
        if (items.length() > MAX_NODES) throw DebridResolver.DebridException.NoMatchingFile
        for (i in 0 until items.length()) files(items.optJSONObject(i)?.optJSONArray(list), key, alias)
    }

    private fun charge(path: String) {
        if (path.length > MAX_PATH_BYTES) throw DebridResolver.DebridException.NoMatchingFile
        val size = path.toByteArray(Charsets.UTF_8).size
        if (size > MAX_PATH_BYTES || size > MAX_TOTAL_BYTES - pathBytes)
            throw DebridResolver.DebridException.NoMatchingFile
        pathBytes += size
    }

    companion object {
        const val MAX_NODES = 16_384
        private const val MAX_PATH_BYTES = 4096
        private const val MAX_TOTAL_BYTES = 8 * 1024 * 1024
        // Allow JSON framing in addition to the decoded path budget.
        private const val MAX_RESPONSE_BYTES = 16 * 1024 * 1024

        fun body(declared: Long, open: () -> InputStream): String {
            if (declared > MAX_RESPONSE_BYTES) throw DebridResolver.DebridException.NoMatchingFile
            val output = ByteArrayOutputStream(8192)
            val block = ByteArray(8192)
            open().use { input ->
                while (true) {
                    val remaining = MAX_RESPONSE_BYTES - output.size()
                    val count = input.read(block, 0, minOf(block.size, remaining + 1))
                    if (count < 0) break
                    if (count == 0 || count > remaining) throw DebridResolver.DebridException.NoMatchingFile
                    output.write(block, 0, count)
                }
            }
            return output.toString("UTF-8")
        }
    }
}

/** A raw torrent index is never an offset into a provider's inventory. */
internal object DebridFileSelection {
    @Suppress("UNUSED_PARAMETER")
    fun pick(
        files: List<DebridResolver.DebridFile>,
        episode: DebridResolver.Episode?,
        providerFileIdx: Int?,
        requireEpisodeMatch: Boolean = false,
    ): DebridResolver.DebridFile? {
        val inventory = ProviderInventory()
        try {
            inventory.rows(files.size)
            for (file in files) inventory.path(file.name, file.shortName)
        } catch (_: DebridResolver.DebridException.NoMatchingFile) {
            return null
        }
        val videos = files.filter { it.isVideo }
        if (episode == null) return videos.maxByOrNull { it.size }
        // Preserve the legacy opaque single-file hint only outside playback. It cannot prove an episode.
        if (!requireEpisodeMatch && videos.isEmpty()) return files.singleOrNull()?.takeIf {
            it.name.isNotBlank() && it.name == it.shortName && it.name == it.name.mediaLeaf() &&
                '.' !in it.name && !it.isSample && episodeClaim(it.name, episode) == null
        }
        if (episode.season < 0 || episode.episode <= 0) return null
        return videos.singleOrNull { consistentEpisode(it, episode) }
    }

    // A matching directory alone does not identify the episode. Check every token in both names,
    // and require one on a basename. A multi-episode continuation cannot prove a single episode.
    private val episodeTokens = listOf(
        Regex("""(?i)(?<![0-9])s([0-9]+)e([0-9]+)"""),
        Regex("""(?i)(?<![0-9])([0-9]{1,2})x([0-9]{1,3})(?![0-9])"""),
        Regex("""(?i)(?<![0-9])season[ ._-]+([0-9]+)[ ._-]+episode[ ._-]+([0-9]+)"""),
    )
    private val continuation = Regex("""(?i)^(?:[ ._\p{Pd}]*(?:s[0-9]+e|episode|ep?|x|and|to)[ ._\p{Pd}]*|[ ._]*[\p{Pd}+&][ ._]*)[0-9]{1,4}(?:v[0-9]{1,2})?(?![a-z0-9])""")
    private val folderRange = Regex("""(?i)^[ ._]*\p{Pd}[ ._]*e([0-9]+)(?![a-z0-9])""")
    private val versionTag = Regex("""(?i)^v[0-9]{1,2}(?![a-z0-9])""")
    private val codecTag = Regex("""(?i)^[ ._]+x26[45](?![a-z0-9])""")

    /** True for an explicit basename match, false for a contradiction, null for no basename evidence. */
    fun episodeClaim(name: String, target: DebridResolver.Episode): Boolean? {
        val basename = maxOf(name.lastIndexOf('/'), name.lastIndexOf('\\')) + 1
        var matched = false
        for (format in episodeTokens) for (token in format.findAll(name)) {
            if (token.groupValues[1].toIntOrNull() != target.season) return false
            val first = token.groupValues[2].toIntOrNull() ?: return false
            val rest = name.substring(token.range.last + 1)
            // A season pack can contain this episode. Only a file can identify it.
            val range = if (token.range.first < basename && format == episodeTokens.first()) folderRange.find(rest) else null
            if (range != null) {
                val last = range.groupValues[1].toIntOrNull() ?: return false
                if (target.episode !in first..last) return false
            } else if (first != target.episode) return false
            val suffix = rest.drop(range?.value?.length ?: 0).replaceFirst(versionTag, "").replaceFirst(codecTag, "")
            if (suffix.firstOrNull()?.isLetterOrDigit() == true || continuation.containsMatchIn(suffix)) return false
            if (token.range.first >= basename) matched = true
        }
        return true.takeIf { matched }
    }

    private fun consistentEpisode(file: DebridResolver.DebridFile, target: DebridResolver.Episode): Boolean {
        val claims = listOf(file.name, file.shortName).distinct().map { episodeClaim(it, target) }
        return true in claims && false !in claims
    }
}

/// Native in-client debrid resolution for Android: turn a torrent (infoHash / magnet) into a DIRECT,
/// streamable HTTPS URL through the user's own debrid account, so cached torrents play instantly without
/// a debrid add-on. This is the Kotlin port of the Apple `DebridResolver.swift` (RealDebrid + TorBox
/// torrent flows), wired into [com.vortx.android.engine.NativeCatalogRepository.resolve].
///
/// Keys live in [DebridKeys] (EncryptedSharedPreferences), the Android analogue of the Apple Keychain.
/// HTTP is Android's [HttpURLConnection] and JSON is `org.json` (both ship with the platform, no added
/// dependency), matching the existing engine JSON layer (EngineState/EngineActions).
///
/// A provider failure stays terminal for this request. Network work runs on [Dispatchers.IO] and
/// polling honors cancellation; a timed-out submission never authorizes another provider.
/** [usenetBase] is TorBox's usenet API; tests point it at a 127.0.0.1 fixture. */
internal class DebridResolver(
    private val keys: DebridKeys,
    private val usenetBase: String = USENET_BASE,
    private val connection: ((String) -> HttpURLConnection)? = null,
) {

    /// Which errors a resolve can surface. Mirrors the Apple `DebridError`.
    sealed class DebridException(message: String, cause: Throwable? = null) : Exception(message, cause) {
        object NoKey : DebridException("no debrid key configured")
        object OwnerChanged : DebridException("debrid account changed during resolve")
        object InvalidKey : DebridException("debrid key rejected (401/403)")
        object NotCached : DebridException("torrent not cached on this account")
        object NoMatchingFile : DebridException("no playable file in the torrent")
        object NotReady : DebridException("torrent added but not ready in time")
        /** The viewer stopped waiting for TorBox (Back). The TorBox job carries on in the account. */
        object WaitStopped : DebridException("stopped waiting for TorBox; the job carries on")
        /** The viewer stopped waiting before the wait reached TorBox, so nothing is said about a TorBox job. */
        object WaitStoppedBeforeJob : DebridException("stopped waiting before TorBox was asked")
        class Provider(val detail: String, cause: Throwable? = null, val retryAfterMs: Long? = null) :
            DebridException("provider error: $detail", cause)
    }

    /// One file inside a debrid torrent. [id] is the provider's file id used to request the stream link.
    /// Public because the [DebridCoordinator] surfaces the cached-file lists from [checkCache] to the
    /// ranker/assembly layer. Mirrors the Apple `DebridFile` (adds the optional `mimetype` TorBox returns).
    data class DebridFile(
        val id: Int,
        val name: String,
        val shortName: String,
        val size: Long,
        val mimetype: String? = null,
    ) {
        val isSample: Boolean
            get() = SAMPLE.containsMatchIn(name.mediaLeaf()) ||
                (shortName != name && SAMPLE.containsMatchIn(shortName.mediaLeaf()))

        val isVideo: Boolean
            get() {
                if (isSample || ARCHIVE.containsMatchIn(name) || ARCHIVE.containsMatchIn(shortName)) return false
                mimetype?.lowercase()?.let { if (it.startsWith("video/")) return true }
                val candidate = shortName.ifEmpty { name }
                val ext = candidate.substringAfterLast('.', "").lowercase()
                return ext in VIDEO_EXTENSIONS
            }
    }

    /// The url of a resolved debrid link PLUS the provider ids needed to LATER regenerate a fresh link
    /// without a full re-add ([reresolveLink]). TorBox carries stable `torrentId`/`fileId`; the other three
    /// leave them null and require a new deliberate Play instead of re-adding during refresh.
    data class ResolvedLink(val url: String, val torrentId: Int?, val fileId: Int?, val credentialRevision: Long? = null)

    /// A series episode target, for picking the right file in a season pack. Null for movies.
    data class Episode(val season: Int, val episode: Int)

    /// One item ALREADY in the user's debrid cloud (a finished torrent / stored file), surfaced by the
    /// browsable-library feature so it can be listed and played straight from the account (no add-on, no
    /// re-download). The resolution fields are opaque to the UI and interpreted ONLY by the owning provider's
    /// resolve leg ([resolveLibraryItem]): each provider stores what its own leg needs (a torrent+file id, a
    /// link to unlock, or an already-direct link). Mirrors the Apple `DebridLibraryItem`.
    data class DebridLibraryItem(
        /// Stable, provider-scoped id for the list UI: "<service.id>:<providerId>".
        val id: String,
        val service: DebridService,
        val name: String,
        /// Total bytes, or 0 when the provider omitted a size.
        val size: Long,
        /// Epoch millis when it was added to the cloud, or null when the provider omitted / an unparseable
        /// timestamp (Apple's `added: Date?`).
        val addedEpochMillis: Long?,
        /// The provider's own item id (torrent / magnet / file id) in string form, for the resolve leg.
        val providerId: String,
        /// A chosen file id inside the item, when the list step already picked one (TorBox).
        val fileId: Int?,
        /// A restricted link the provider must unlock/unrestrict to a direct URL (AllDebrid).
        val restrictedLink: String?,
        /// An already-direct, immediately playable link (Premiumize stream link).
        val directLink: String?,
        val torrentHash: String? = null,
        val credentialRevision: Long? = null,
        val listedOwner: DebridOwnerToken? = null,
        val listedFile: DebridFile? = null,
    )

    data class CloudFolder(val id: String, val name: String)

    sealed interface CloudStep {
        data object Start : CloudStep
        data object More : CloudStep
        data object Parent : CloudStep
        data class Enter(val folder: CloudFolder) : CloudStep
    }

    enum class CloudIssue { INTERRUPTED, SIGN_IN, INCOMPLETE }

    /** A cursor belongs to one account and key revision, including when all reported jobs are unfinished. */
    data class CloudPage(
        val service: DebridService,
        val owner: DebridOwnerToken,
        val revision: Long,
        val items: List<DebridLibraryItem> = emptyList(),
        val rawCount: Int = 0,
        val more: Boolean = false,
        val path: List<CloudFolder> = emptyList(),
        val folders: List<CloudFolder> = emptyList(),
        val root: String? = null,
        val transfers: Set<String> = emptySet(),
        val pathBytes: Int = 0,
        val issue: CloudIssue? = null,
        val retry: CloudStep? = null,
    ) {
        fun destination(step: CloudStep): List<CloudFolder>? = when (step) {
            CloudStep.Start -> emptyList<CloudFolder>().takeIf { rawCount == 0 && path.isEmpty() }
            CloudStep.More -> emptyList<CloudFolder>().takeIf { service == DebridService.REAL_DEBRID && more }
            CloudStep.Parent -> if (path.isEmpty()) null else path.dropLast(1)
            is CloudStep.Enter -> if (service == DebridService.PREMIUMIZE && step.folder in folders)
                path + step.folder else null
        }
    }

    private data class CloudBatch(
        val items: List<DebridLibraryItem>,
        val rawCount: Int,
        val more: Boolean = false,
        val transfers: Set<String> = emptySet(),
        val pathBytes: Int = 0,
        val folders: List<CloudFolder> = emptyList(),
        val folderId: String? = null,
    )

    /// Only an unconfigured provider permits the ordinary peer route. A failed or uncertain attempt
    /// remains terminal so the same action cannot create a second transfer elsewhere.
    suspend fun resolve(
        infoHash: String,
        magnet: String? = null,
        service: DebridService? = null,
        trackers: List<String> = emptyList(),
        episode: Episode? = null,
        fileIdx: Int? = null,
    ): String? {
        val owner = keys.ownerToken() ?: throw DebridException.OwnerChanged
        val preference = if (service == null) currentCoroutineContext()[TorrentRoutePreference] else null
        if (preference != null) {
            val play = currentCoroutineContext()[ProviderPlay] ?: throw DebridException.OwnerChanged
            fun admitted() = play.current() && preference.accepts(owner, keys.currentCredentialRevision(), play.profile, infoHash)
            if (play.spent.get() || !admitted()) throw DebridException.OwnerChanged
            // Narrow the original gesture, sharing its one-use claim. A stale winner cannot fall
            // through to another service or to a peer download.
            return withContext(ProviderPlay(::admitted, play.spent, play.profile)) {
                resolveWithIds(preference.service, infoHash, magnet, fileIdx, episode, trackers, owner).url
            }
        }
        val selection = currentCoroutineContext()[TorrentInstallation]
        val configured = keys.configuredServices(owner)
        val chosen = service ?: configured.firstOrNull { selection?.permits(it) != false }
            ?: if (configured.isEmpty()) return null else throw DebridException.OwnerChanged
        return resolveWithIds(chosen, infoHash, magnet, fileIdx, episode, trackers, owner).url
    }

    // ------------------------------------------------------------------------------------------------
    // Coordinator-facing throwing entry points (used by [DebridCoordinator]). Unlike [resolve] above,
    // these THROW [DebridException] so the coordinator can implement per-candidate catch, bounded
    // timeouts, and multi-candidate failover itself. Each hops to [Dispatchers.IO] at its boundary so the
    // caller need not (a nested `withContext(IO)` when already on IO is a cheap no-op). Mirrors the Apple
    // `DebridResolving.resolveWithIds` / `reresolveLink` protocol requirements.
    // ------------------------------------------------------------------------------------------------

    /// Resolve a torrent through [service], surfacing the provider ids for a later [reresolveLink]. The
    /// [magnet] is built from [infoHash] (+ [trackers]) when null. Throws on any failure. Runs on IO.
    suspend fun resolveWithIds(
        service: DebridService,
        infoHash: String,
        magnet: String? = null,
        fileIdx: Int? = null,
        episode: Episode? = null,
        trackers: List<String> = emptyList(),
        expectedOwner: DebridOwnerToken? = null,
    ): ResolvedLink {
        if (currentCoroutineContext()[TorrentInstallation]?.permits(service) == false) throw DebridException.OwnerChanged
        val owner = expectedOwner ?: keys.ownerToken() ?: throw DebridException.NoKey
        val hash = infoHash.trim().lowercase()
        require(hash.matches(Regex("[0-9a-f]{40}"))) { "Invalid torrent identity" }
        val mag = magnet?.takeIf { it.isNotBlank() } ?: buildMagnet(hash, trackers)
        val credential = credential(service, owner)
        return withContext(Dispatchers.IO + ProviderCredential(service, credential)) {
            withBreaker(service.id, hash, ProviderCircuitBreaker.Phase.RESOLVE,
                isHealthyWork = { it === DebridException.NotCached || it === DebridException.NotReady }) {
                resolveWithIdsInternal(service, hash, mag, fileIdx, episode, owner)
                    .also {
                        requireCurrentRequest(owner)
                        retainAdmission(owner, credential.revision)
                        currentCoroutineContext()[ProviderSource]?.torrentFile = TorrentPlayback(
                            DebridCoordinator.DebridPlaybackRef(it.url, service, owner, hash, it.torrentId,
                                it.fileId, fileIdx, episode, credentialRevision = credential.revision))
                    }.copy(credentialRevision = credential.revision)
            }
        }
    }

    /** Preserve only the owner and revision at handoff. Neither the key nor the resolver job escapes. */
    private suspend fun retainAdmission(owner: DebridOwnerToken, revision: Long) {
        val source = currentCoroutineContext()[ProviderSource] ?: return
        val store = keys
        val routes = currentCoroutineContext()[AddonUsenetSelection]
        val torrent = currentCoroutineContext()[TorrentInstallation]
        val service = currentCoroutineContext()[ProviderCredential]?.service ?: DebridService.TOR_BOX
        source.admission = { routes?.admitsCloud() != false && torrent?.permits(service) != false &&
            store.isCurrent(owner) && store.currentCredentialRevision() == revision }
    }

    private suspend fun rememberPlaying(owner: DebridOwnerToken, usenet: Boolean, hash: String,
                                        episode: Episode?, index: Int?, pattern: String?, id: Int, file: DebridFile,
                                        soleArticleVideo: Boolean = false, tappedArticle: Boolean = false) {
        val context = currentCoroutineContext()
        val source = context[ProviderSource] ?: return
        val profile = source.profile ?: return
        val revision = context[ProviderCredential]?.snapshot?.revision ?: return
        if (usenet) retainAdmission(owner, revision)
        source.renewal = ProviderRenewal(owner, revision, profile, usenet, hash, episode, index, pattern, id, file,
            if (usenet) context[AddonUsenetSelection] else context[TorrentInstallation]?.selection, soleArticleVideo, tappedArticle)
    }

    /** Active playback only. The caller owns the live viewer, online and playback-control checks.
     * This path cannot select, submit or delete a transfer and never returns a peer fallback. */
    internal suspend fun resolveExistingTorrent(
        source: StreamSource, service: DebridService, episode: Episode?, expectedOwner: DebridOwnerToken,
        expectedCredentialRevision: Long, expectedProfile: String, playbackIsCurrent: () -> Boolean,
    ): ExistingTorrent = resolveTorrentMember(source, service, episode, expectedOwner,
        expectedCredentialRevision, expectedProfile, playbackIsCurrent, chosen = false)

    internal suspend fun resolveChosenEpisode(
        request: ExistingTorrentRequest, episode: Episode, playbackIsCurrent: () -> Boolean,
    ): ExistingTorrent {
        val context = currentCoroutineContext()
        val choice = context[ChosenEpisodeTorrent] ?: throw DebridException.OwnerChanged
        val route = request.route
        if (context[ExistingTorrentRequest] !== request || context[TorrentRoutePreference] !== route ||
            context[ProviderPlay]?.profile != route.profile || !providerPlayIsCurrent() ||
            choice.source !== request.source || choice.target.id.isBlank() ||
            !choice.target.hasExplicitSeason || !choice.target.hasExplicitEpisode ||
            episode != Episode(choice.target.season, choice.target.episode)) throw DebridException.OwnerChanged
        return resolveTorrentMember(request.source, route.service, episode, route.owner, route.revision,
            route.profile, playbackIsCurrent, chosen = true)
    }

    private suspend fun resolveTorrentMember(
        source: StreamSource, service: DebridService, episode: Episode?, expectedOwner: DebridOwnerToken,
        expectedCredentialRevision: Long, expectedProfile: String, playbackIsCurrent: () -> Boolean, chosen: Boolean,
    ): ExistingTorrent = withTorrentInstallation(source) {
        val context = currentCoroutineContext()
        val parent = context[ProviderSource] ?: throw DebridException.OwnerChanged
        val epoch = PlaybackOwnerEpoch.capture() ?: throw DebridException.OwnerChanged
        val installation = source.sourceInstallation ?: throw DebridException.OwnerChanged
        val token = source.nativePlaybackToken?.takeIf { it.isNotBlank() } ?: throw DebridException.OwnerChanged
        val hash = source.existingHash(service) ?: throw DebridException.NoMatchingFile
        val preference = context[TorrentRoutePreference]
        val indexed = context[IndexedTorBoxResume]
        val counted = context[CountedTorrentResume]
        val name = source.existingMemberName()
        if (counted != null) {
            val held = context[ExistingTorrentRequest] ?: throw DebridException.OwnerChanged
            if (chosen || indexed != null || context[ProviderPlay] != null || context[ChosenEpisodeTorrent] != null ||
                held.route !== preference || held.source !== source || counted.service != service ||
                counted.source !== source || episode != counted.episode || name == null || source.filename != name ||
                episodeFileClaim(name, counted.episode) != null) throw DebridException.NoMatchingFile
        }
        if (indexed != null) {
            val held = context[ExistingTorrentRequest] ?: throw DebridException.OwnerChanged
            if (chosen || context[ProviderPlay] != null || context[ChosenEpisodeTorrent] != null ||
                held.route !== preference || held.source !== source || service != DebridService.TOR_BOX ||
                indexed.source !== source || name != null || episode != indexed.episode ||
                !IndexedTorBoxResume.unnamed(source, indexed.episode)) throw DebridException.NoMatchingFile
        } else {
            val member = name?.withoutMemberCredit() ?: throw DebridException.NoMatchingFile
            val claim = episodeFileClaim(name, episode ?: Episode(-1, -1))
            if (!chosen && service == DebridService.PREMIUMIZE || name != name.mediaLeaf() || name.any(Char::isISOControl) ||
                name.substringAfterLast('.', "").lowercase() !in VIDEO_EXTENSIONS &&
                    !WatchedRelease.completeEpisodeRelease(name, episode) || episodeExtra.containsMatchIn(member) ||
                claim == false || episode != null && claim != true && counted == null) throw DebridException.NoMatchingFile
        }
        if (source.videoSize?.let { it <= 0 } == true || episode != null && (episode.season < 0 || episode.episode < 1))
            throw DebridException.NoMatchingFile
        val live = ProviderSource(expectedProfile) {
            PlaybackOwnerEpoch.isCurrent(epoch) && parent.current() && playbackIsCurrent() &&
                (preference == null || preference.service == service &&
                    preference.accepts(expectedOwner, expectedCredentialRevision, expectedProfile, hash))
        }
        context.ensureActive()
        if (context[ProviderRenewal] != null || parent.profile != expectedProfile || expectedProfile.isBlank() ||
            !source.permitsDebrid(service) || !live.current()) throw DebridException.OwnerChanged
        val snapshot = credential(service, expectedOwner)
        if (snapshot.revision != expectedCredentialRevision) throw DebridException.OwnerChanged
        val opened = withContext(Dispatchers.IO + ProviderCredential(service, snapshot) + live) {
            requireCurrentRequest(expectedOwner)
            withBreaker(service.id, hash, ProviderCircuitBreaker.Phase.DOWNLOAD,
                isHealthyWork = { it === DebridException.NotCached || it === DebridException.NoMatchingFile ||
                    it === DebridException.NotReady }) {
                val (file, url) = when {
                    indexed != null -> heldTorBoxMember(expectedOwner, snapshot.key, hash, episode, source.fileIdx, indexed.transfer) {
                        selectIndexedMember(it, indexed)
                    }
                    chosen -> chosenMember(service, expectedOwner, snapshot.key, hash, checkNotNull(name),
                        source.videoSize, checkNotNull(episode), source.fileIdx)
                    else -> existingMember(service, expectedOwner, snapshot.key, hash, checkNotNull(name),
                        source.videoSize, episode, source.fileIdx, counted)
                }
                requireCurrentRequest(expectedOwner)
                if (!validExistingLink(url, file.shortName, episode, counted = counted != null))
                    throw DebridException.NoMatchingFile
                retainAdmission(expectedOwner, snapshot.revision)
                val permitted = checkNotNull(live.admission)
                ExistingTorrent(url, service, expectedOwner, snapshot.revision, expectedProfile, hash, source.fileIdx,
                    episode, file, installation, token, source.bingeGroup, indexed?.source, name, counted?.source) {
                    PlaybackOwnerEpoch.isCurrent(epoch) && permitted()
                }
            }
        }
        context.ensureActive()
        if (context[ProviderPlay]?.current?.invoke() == false || !live.current() ||
            !opened.identifies(source, episode, expectedProfile, opened.url)) throw DebridException.OwnerChanged
        parent.admission = live.admission
        parent.renewal = live.renewal
        parent.torrentFile = TorrentPlayback(DebridCoordinator.DebridPlaybackRef(opened.url, service,
            expectedOwner, hash, live.renewal?.transfer, opened.file.id, source.fileIdx, episode,
            credentialRevision = expectedCredentialRevision), opened)
        opened
    }

    // Unknown sizes are not evidence of a sidecar. Name and alias uniqueness
    // are always checked against the original inventory, including small files.
    private fun mainVideos(files: List<DebridFile>): List<DebridFile> {
        val videos = files.filter { it.isVideo }
        val largest = videos.maxOfOrNull { it.size } ?: return emptyList()
        return videos.filter { it.size <= 0 || it.size > (largest - 1) / 4 }
    }

    private fun selectExistingMember(
        files: List<DebridFile>, name: String, bytes: Long?, episode: Episode?,
    ): DebridFile {
        // A raw torrent index never indexes a filtered provider array. Count aliases
        // before inspecting size, so a second same-name file cannot be hidden by filtering.
        val release = WatchedRelease.completeEpisodeRelease(name, episode)
        fun matches(leaf: String) = leaf.equals(name, true) || release &&
            leaf.substringAfterLast('.', "").lowercase() in VIDEO_EXTENSIONS &&
            leaf.substringBeforeLast('.').equals(name, true)
        val file = files.singleOrNull {
            matches(it.name.mediaLeaf()) || matches(it.shortName.mediaLeaf())
        } ?: throw DebridException.NoMatchingFile
        val mime = file.mimetype?.lowercase().orEmpty()
        if (!file.isVideo || !file.matchesExistingMember(if (release) file.shortName else name, bytes) ||
            release && file.shortName.substringAfterLast('.', "").lowercase() !in VIDEO_EXTENSIONS ||
            mime.isNotBlank() && mime != "application/octet-stream" && !mime.startsWith("video/") ||
            episodeFileClaim(file.name, episode ?: Episode(-1, -1)) == false) throw DebridException.NoMatchingFile
        return file
    }

    private suspend fun existingMember(
        service: DebridService, owner: DebridOwnerToken, key: String, hash: String, name: String,
        bytes: Long?, episode: Episode?, index: Int?, counted: CountedTorrentResume? = null,
    ): Pair<DebridFile, String> {
        fun select(files: List<DebridFile>): DebridFile {
            val file = selectExistingMember(files, name, bytes, episode)
            if (counted != null && (file.shortName != name || file.name.mediaLeaf() != name ||
                    counted.fileId != null && counted.fileId != file.id || file !in mainVideos(files) ||
                    !IndexedTorBoxResume.coversSeason(file.name, counted.episode.season) ||
                    episodeExtra.containsMatchIn(file.name))) throw DebridException.NoMatchingFile
            return file
        }
        fun listed(rows: JSONArray): JSONObject {
            val ids = mutableSetOf<String>()
            var match: JSONObject? = null
            for (i in 0 until rows.length()) {
                val item = rows.optJSONObject(i) ?: throw DebridException.NotReady
                if (!ids.add(item.cloudId("id") ?: throw DebridException.NotReady)) throw DebridException.NotReady
                val observed = item.opt("hash") as? String ?: throw DebridException.NotReady
                if (!observed.equals(hash, true)) continue
                if (match != null) throw DebridException.NoMatchingFile
                match = item
            }
            if (counted?.transfer != null && match?.positiveId("id") != counted.transfer)
                throw DebridException.NoMatchingFile
            return match ?: throw DebridException.NotCached
        }
        fun unlocked(file: DebridFile, restricted: String, data: JSONObject, field: String): Pair<DebridFile, String> {
            val url = data.opt(field) as? String ?: throw DebridException.NotReady
            if (WatchedRelease.episodeDelivery(url) == WatchedRelease.episodeDelivery(restricted) ||
                !data.isNull("filename") && !file.shortName.equals(data.opt("filename") as? String, true) ||
                listOf("filesize", "size").any { !data.isNull(it) && data.opt(it).toString().toLongOrNull() != file.size })
                throw DebridException.NoMatchingFile
            return file to url
        }
        return when (service) {
            DebridService.REAL_DEBRID -> {
                // A partial page cannot prove a unique transfer. Do not walk a large account during Next.
                val (rows, total) = requestForOwner(owner) { getJsonArray("$RD_BASE/torrents?limit=200&offset=0", key) }
                if (rows.length() > 200 || total == null && rows.length() == 200 || total != null && total != rows.length())
                    throw DebridException.NotReady
                ProviderInventory().files(rows, "filename")
                val row = listed(rows)
                val id = (row.opt("id") as? String)?.takeIf { it.matches(Regex("[a-zA-Z0-9_-]{1,256}")) }
                    ?: throw DebridException.NotReady
                if (row.opt("status") != "downloaded") throw DebridException.NotReady
                val info = requestForOwner(owner) { getJson("$RD_BASE/torrents/info/$id", key) }
                if (info.opt("id") != id || info.opt("status") != "downloaded" ||
                    !(info.opt("hash") as? String).equals(hash, true)) throw DebridException.NotReady
                val file = select(rdFiles(info))
                val restricted = rdSelectedLinks(info).singleOrNull { it.first == file }?.second
                    ?.takeIf { validExistingLink(it, file.shortName, episode, counted = counted != null) }
                    ?: throw DebridException.NoMatchingFile
                val data = requestForOwner(owner) { postForm("$RD_BASE/unrestrict/link", key, mapOf("link" to restricted)) }
                unlocked(file, restricted, data, "download")
            }
            DebridService.ALL_DEBRID -> {
                suspend fun status(vararg query: Pair<String, String>): Any {
                    val env = requestForOwner(owner) { getJsonQueryAuth(adUrl(AD_BASE, "/magnet/status", key, *query)) }
                    if (env.opt("status") != "success") throw DebridException.NotReady
                    return env.optJSONObject("data")?.opt("magnets") ?: throw DebridException.NotReady
                }
                val rows = status() as? JSONArray ?: throw DebridException.NotReady
                ProviderInventory().transfers(rows, "links", "filename")
                val row = listed(rows)
                val id = row.positiveId("id") ?: throw DebridException.NotReady
                if (row.opt("statusCode") != 4) throw DebridException.NotReady
                val item = status("id" to id.toString()) as? JSONObject ?: throw DebridException.NotReady
                if (item.positiveId("id") != id || item.opt("statusCode") != 4 ||
                    !(item.opt("hash") as? String).equals(hash, true)) throw DebridException.NotReady
                ProviderInventory().files(item.optJSONArray("links"), "filename")
                val links = adLinks(item) ?: throw DebridException.NoMatchingFile
                val file = select(links.mapIndexed { i, link ->
                    DebridFile(i, link.filename, link.filename.mediaLeaf(), link.size)
                })
                val entry = item.getJSONArray("links").getJSONObject(file.id)
                if (entry.opt("filename") != file.name || entry.opt("size").toString().toLongOrNull() != file.size)
                    throw DebridException.NoMatchingFile
                val restricted = links[file.id].link
                if (!validExistingLink(restricted, file.shortName, episode, counted = counted != null))
                    throw DebridException.NoMatchingFile
                val env = requestForOwner(owner) { issueOnce(adUrl(AD_BASE, "/link/unlock", key, "link" to restricted)) }
                if (env.opt("status") != "success") throw DebridException.NotReady
                unlocked(file, restricted, env.optJSONObject("data") ?: throw DebridException.NotReady, "link")
            }
            DebridService.TOR_BOX -> heldTorBoxMember(owner, key, hash, episode, index,
                expectedTransfer = counted?.transfer, select = ::select)
            DebridService.PREMIUMIZE -> throw DebridException.NotCached
        }
    }

    private suspend fun heldTorBoxMember(
        owner: DebridOwnerToken, key: String, hash: String, episode: Episode?, index: Int?,
        expectedTransfer: Int? = null,
        select: (List<DebridFile>) -> DebridFile,
    ): Pair<DebridFile, String> {
        val row = torBoxExisting(TORBOX_BASE, key, hash, owner) ?: throw DebridException.NotCached
        val id = row.positiveId("id") ?: throw DebridException.NotReady
        if (!torBoxReady(row) || expectedTransfer != null && expectedTransfer != id) throw DebridException.NotReady
        val item = requestForOwner(owner) { torBoxItem(TORBOX_BASE, key, id) }
        if (item.positiveId("id") != id || !torBoxReady(item) ||
            !(item.opt("hash") as? String).equals(hash, true)) throw DebridException.NotReady
        val files = torBoxCachedFiles(item.optJSONArray("files"))
        if (expectedTransfer != null) {
            val raw = item.optJSONArray("files") ?: throw DebridException.NoMatchingFile
            if (files.isEmpty() || raw.length() != files.size ||
                files.indices.any { raw.optJSONObject(it)?.opt("name") != files[it].name || files[it].name.isBlank() ||
                    files[it].shortName != files[it].name.mediaLeaf() } ||
                row.has("files") && torBoxCachedFiles(row.optJSONArray("files")) != files)
                throw DebridException.NoMatchingFile
        }
        val file = select(files)
        val url = requestForOwner(owner) { torBoxRequestDl(TORBOX_BASE, key, id, file.id) }
        rememberPlaying(owner, false, hash, episode, index, null, id, file)
        return file to url
    }

    private fun selectIndexedMember(files: List<DebridFile>, saved: IndexedTorBoxResume): DebridFile {
        // torBoxCachedFiles rejects a malformed list as a whole. Index before any
        // filtering, then require the provider ID independently saved at playback.
        val index = saved.source.fileIdx ?: throw DebridException.NoMatchingFile
        val file = files.getOrNull(index) ?: throw DebridException.NoMatchingFile
        val leaf = file.shortName
        val plain = leaf.withoutMemberCredit() ?: throw DebridException.NoMatchingFile
        if (file.id != saved.fileId || leaf.isBlank() || leaf != leaf.trim() || leaf != file.name.mediaLeaf() ||
            file.name.any { it.isISOControl() || it in "\\?#%" } || file.name.split('/').any { it == ".." || it == "." } ||
            leaf.substringAfterLast('.', "").lowercase() !in VIDEO_EXTENSIONS || episodeExtra.containsMatchIn(plain) ||
            !IndexedTorBoxResume.coversSeason(file.name, saved.episode.season) ||
            file.name.split('/').dropLast(1).any { part ->
                part.takeIf { it.startsWith("E", true) }?.drop(1)?.toIntOrNull()?.let { it != saved.episode.episode } == true
            } || episodeFileClaim(leaf, saved.episode) != true || episodeFileClaim(file.name, saved.episode) != true ||
            files.count { it.isVideo && (episodeFileClaim(it.shortName, saved.episode) == true ||
                episodeFileClaim(it.name, saved.episode) == true) } != 1 ||
            !saved.acceptsName(leaf)) throw DebridException.NoMatchingFile
        return selectExistingMember(files, leaf, saved.source.videoSize, saved.episode)
    }

    private inner class ChosenMember(val name: String, val bytes: Long?, val episode: Episode) {
        private var selected: String? = null

        fun select(files: List<DebridFile>, single: Boolean = false): DebridFile {
            if (single && files.size != 1) throw DebridException.NoMatchingFile
            val file = selectExistingMember(files, name, bytes, episode)
            // Cache and transfer replies must agree on the actual container.
            if (selected?.equals(file.shortName, true) == false) throw DebridException.NoMatchingFile
            selected = file.shortName
            return file
        }

        // A whole-magnet submission requires the same unique named video
        // in the cache and the finished transfer. Neither order supplies its ID.
        fun selectMagnet(files: List<DebridFile>): DebridFile {
            val file = select(files)
            if (file !in mainVideos(files) || !IndexedTorBoxResume.coversSeason(file.name, episode.season))
                throw DebridException.NoMatchingFile
            return file
        }

        fun checkLink(link: String, file: DebridFile) {
            if (!validExistingLink(link, file.shortName, episode)) throw DebridException.NoMatchingFile
        }

        fun checkUnlock(file: DebridFile, restricted: String, reply: JSONObject, url: String) {
            if (WatchedRelease.episodeDelivery(url) == WatchedRelease.episodeDelivery(restricted) ||
                !reply.isNull("filename") && !file.shortName.equals(reply.opt("filename") as? String, true) ||
                listOf("filesize", "size").any { !reply.isNull(it) && reply.opt(it).toString().toLongOrNull() != file.size })
                throw DebridException.NoMatchingFile
        }
    }

    private suspend fun chosenMember(
        service: DebridService, owner: DebridOwnerToken, key: String, hash: String, name: String,
        bytes: Long?, episode: Episode, index: Int?,
    ): Pair<DebridFile, String> {
        val wanted = ChosenMember(name, bytes, episode)
        val magnet = buildMagnet(hash, emptyList())
        // TorBox already lists this account before submission. A bad download link
        // also reports NotCached, so never interpret that exception as absence there.
        if (service == DebridService.TOR_BOX) {
            val link = resolveTorBox(hash, magnet, episode, index, owner, wanted)
            val receipt = currentCoroutineContext()[ProviderSource]?.renewal ?: throw DebridException.NoMatchingFile
            return receipt.file to link.url
        }
        // Only these two readers signal NotCached exclusively for a missing hash in
        // a complete listing. Busy, ambiguous and mismatched transfers stay terminal.
        if (service == DebridService.REAL_DEBRID || service == DebridService.ALL_DEBRID) {
            try {
                return existingMember(service, owner, key, hash, name, bytes, episode, index)
            } catch (_: DebridException.NotCached) {
                requireCurrentRequest(owner)
            }
        }
        // The general cache reader tolerates incomplete trees. A press needs a
        // complete inventory before it can submit the magnet.
        if (service == DebridService.ALL_DEBRID) {
            val reply = requestForOwner(owner) {
                getJsonQueryAuth(adUrl(AD_BASE, "/magnet/instant", key, "magnets[]" to hash))
            }
            val rows = reply.optJSONObject("data")?.optJSONArray("magnets")
            val row = rows?.takeIf { it.length() == 1 }?.optJSONObject(0) ?: throw DebridException.NotReady
            if (reply.opt("status") != "success" || !(row.opt("hash") as? String).equals(hash, true) ||
                row.opt("instant") != true) throw DebridException.NotReady
            wanted.selectMagnet(adInstantFiles(row.optJSONArray("files") ?: throw DebridException.NoMatchingFile))
        }
        // Premiumize has no hash-addressable account reader. Only its direct-link
        // operation is used, and only for an exact named cache hit.
        if (service == DebridService.PREMIUMIZE)
            wanted.select(premiumizeCheckCache(listOf(hash), owner)[hash].orEmpty(), single = true)
        requireCurrentRequest(owner)
        reserveCreate("torrent", hash, episode, index)
        return when (service) {
            DebridService.REAL_DEBRID -> resolveRealDebrid(hash, magnet, episode, index, owner, wanted)
            DebridService.ALL_DEBRID -> resolveAllDebrid(hash, magnet, episode, index, owner, wanted)
            DebridService.PREMIUMIZE -> resolvePremiumize(magnet, episode, index, owner, wanted)
            DebridService.TOR_BOX -> throw DebridException.OwnerChanged
        }
    }

    /** A player retry cannot adopt a replacement transfer simply because its release hash also matches. */
    suspend fun renewPlaying(proof: ProviderRenewal, usenet: Boolean, hashes: List<String>,
                             episode: Episode?, index: Int?, pattern: String?, addonSlot: String? = null): String {
        val source = currentCoroutineContext()[ProviderSource] ?: throw DebridException.OwnerChanged
        val routes = proof.addonSelection
        if (routes?.slot != addonSlot) throw DebridException.OwnerChanged
        if (usenet) {
            if (routes?.admitsCloud() == false) throw DebridException.OwnerChanged
        } else {
            val torrent = currentCoroutineContext()[TorrentInstallation]
            if (routes !== torrent?.selection || torrent?.permits(DebridService.TOR_BOX) == false)
                throw DebridException.OwnerChanged
        }
        if (!source.current() || source.profile != proof.profile || proof.usenet != usenet ||
            hashes.none { it.equals(proof.hash, true) } || episode != proof.episode ||
            index != proof.index || pattern != proof.pattern) throw DebridException.OwnerChanged
        val snapshot = credential(DebridService.TOR_BOX, proof.owner)
        if (snapshot.revision != proof.revision) throw DebridException.OwnerChanged
        if (!usenet) {
            retainAdmission(proof.owner, proof.revision)
            return reresolveLink(DebridService.TOR_BOX, proof.hash, proof.transfer, proof.file.id,
                index, episode, proof.owner, proof.revision, proof.file)
        }
        return withContext(Dispatchers.IO + ProviderCredential(DebridService.TOR_BOX, snapshot) +
            (routes ?: EmptyCoroutineContext)) {
            if (SourceDecisions.repairEnabled && !SourceDecisions.renew(source.current(), proof.transfer, proof.file.id,
                    sameSource = hashes.any { it.equals(proof.hash, true) })) throw DebridException.NotCached
            retainAdmission(proof.owner, proof.revision)
            val item = requestForOwner(proof.owner) { usenetItem(usenetBase, snapshot.key, proof.transfer, proof.hash) }
            val files = usenetLook(item, null).files ?: throw DebridException.NotReady
            if (pickUsenetFile(files.filter { it.id == proof.file.id }, pattern, index, episode) != proof.file) throw DebridException.NoMatchingFile
            requestForOwner(proof.owner) { usenetRequestDl(usenetBase, snapshot.key, proof.transfer, proof.file.id) }
        }
    }

    /** A renewal may read one recorded transfer and mint its exact file link. It may never add. */
    suspend fun reresolveLink(
        service: DebridService,
        infoHash: String,
        torrentId: Int?,
        fileId: Int?,
        fileIdx: Int?,
        episode: Episode?,
        expectedOwner: DebridOwnerToken,
        expectedCredentialRevision: Long?,
        expectedFile: DebridFile? = null,
    ): String {
        val hash = infoHash.trim().lowercase()
        if (service != DebridService.TOR_BOX || torrentId == null || torrentId <= 0 ||
            fileId == null || fileId < 0 || !hash.matches(Regex("[0-9a-f]{40}"))) throw DebridException.NotCached
        val credential = credential(service, expectedOwner)
        if (credential.revision != expectedCredentialRevision) throw DebridException.OwnerChanged
        return withContext(Dispatchers.IO + ProviderCredential(service, credential)) {
            if (SourceDecisions.repairEnabled && !SourceDecisions.renew(keys.isCurrent(expectedOwner), torrentId, fileId,
                    sameSource = expectedFile == null || expectedFile.id == fileId)) throw DebridException.NotCached
            withBreaker(service.id, hash, ProviderCircuitBreaker.Phase.DOWNLOAD) {
                val item = requestForOwner(expectedOwner) { torBoxItem(TORBOX_BASE, credential.key, torrentId) }
                val selected = torBoxSelection(item, hash, torrentId, episode, fileIdx, expectedFile?.id)
                if (selected.id != fileId || (expectedFile != null && selected != expectedFile)) throw DebridException.NoMatchingFile
                requestForOwner(expectedOwner) { torBoxRequestDl(TORBOX_BASE, credential.key, torrentId, fileId) }
            }
        }
    }

    /// Build a minimal magnet from an [infoHash] (+ optional [trackers]) for the coordinator's failover
    /// legs, when a candidate carried no pre-built magnet. Mirrors the Apple `DebridResolve.magnet`.
    fun magnet(infoHash: String, trackers: List<String> = emptyList()): String =
        buildMagnet(infoHash.trim().lowercase(), trackers)

    private suspend fun reserveCreate(kind: String, hash: String?, episode: Episode?, fileIdx: Int?, pattern: String? = null) {
        if (kind != "usenet" && currentCoroutineContext()[ChosenEpisodeUsenet] != null)
            throw DebridException.OwnerChanged
        val explicit = claimProviderPlay()
        if (!explicit) throw DebridException.NotCached
        val context = currentCoroutineContext()
        val credential = context[ProviderCredential] ?: throw DebridException.OwnerChanged
        // Existing jobs never enter this path. A positive answer still has to claim the
        // exact request atomically in the vault, which is authoritative for pending work.
        if (SourceDecisions.creationEnabled && !SourceDecisions.create(
                current = context[ProviderPlay]?.current?.invoke() == true,
                explicit = explicit, pending = false, owned = false)) throw DebridException.NotCached
        // Only the opaque release digest reaches the submission ledger.
        val release = ProviderSubmissionReceipt.digest(kind, hash, episode?.season, episode?.episode, fileIdx, pattern)
        if (!keys.reserveSubmission(credential.service, credential.snapshot, context[ProviderPlay]?.profile, release))
            throw DebridException.NotCached
        context.ensureActive()
    }

    /// The single service dispatch shared by [resolve] and [resolveWithIds]. Throws [DebridException] on
    /// failure. Only TorBox carries stable transfer and file ids for renewal.
    private suspend fun resolveWithIdsInternal(
        service: DebridService,
        hash: String,
        magnet: String,
        fileIdx: Int?,
        episode: Episode?,
        owner: DebridOwnerToken,
    ): ResolvedLink {
        if (service != DebridService.TOR_BOX) reserveCreate("torrent", hash, episode, fileIdx)
        return when (service) {
            DebridService.TOR_BOX -> resolveTorBox(hash, magnet, episode, fileIdx, owner)
            DebridService.REAL_DEBRID -> ResolvedLink(resolveRealDebrid(hash, magnet, episode, fileIdx, owner).second, null, null)
            DebridService.ALL_DEBRID -> ResolvedLink(resolveAllDebrid(hash, magnet, episode, fileIdx, owner).second, null, null)
            DebridService.PREMIUMIZE -> ResolvedLink(resolvePremiumize(magnet, episode, fileIdx, owner).second, null, null)
        }
    }

    // ------------------------------------------------------------------------------------------------
    // Batch cache-availability (the coordinator's cache-check fan-out calls one service at a time). Returns
    // infoHash -> cached files for the hashes the account has cached; an absent/empty entry means not
    // cached. Real-Debrid returns empty (it removed its instant cache-check upstream), so a "cached" badge
    // on an RD row is an add-on claim, confirmed only by the add-then-poll resolve. Fail-soft: a provider
    // error yields no confirmations (the resolve path still works). Mirrors the Apple per-actor `checkCache`.
    // ------------------------------------------------------------------------------------------------

    /// Which of [hashes] [service] has cached, hash -> files. Runs on IO. Never throws (fail-soft): a
    /// provider/network error simply yields no confirmations for that batch.
    suspend fun checkCache(
        service: DebridService,
        hashes: List<String>,
        expectedOwner: DebridOwnerToken? = null,
    ): Map<String, List<DebridFile>> {
        val cacheService = CacheService(service)
        val owner = expectedOwner ?: keys.ownerToken() ?: return emptyMap()
        if (!keys.isCurrent(owner)) return emptyMap()
        if (hashes.isEmpty() || !keys.isConfigured(service, owner)) return emptyMap()
        val normalized = hashes.map { it.trim().lowercase() }.filter { it.isNotEmpty() }
        if (normalized.isEmpty()) return emptyMap()
        return try {
            withContext(Dispatchers.IO + cacheService) {
                when (service) {
                    DebridService.TOR_BOX -> torBoxCheckCache(normalized, owner)
                    DebridService.REAL_DEBRID -> emptyMap()   // removed upstream
                    DebridService.ALL_DEBRID -> allDebridCheckCache(normalized, owner)
                    DebridService.PREMIUMIZE -> premiumizeCheckCache(normalized, owner)
                }.takeIf { keys.isCurrent(owner) }.orEmpty()
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (error: Exception) {
            Log.d(TAG, "debrid cache-check error for ${service.displayName}", error)
            emptyMap()
        }
    }

    // ------------------------------------------------------------------------------------------------
    // TorBox (torrents). Base https://api.torbox.app/v1/api/torrents, Bearer auth. Flow (cached):
    // Read the current account first. Only the deliberate winner can submit a missing transfer.
    // ------------------------------------------------------------------------------------------------

    private suspend fun resolveTorBox(
        hash: String,
        magnet: String,
        episode: Episode?,
        fileIdx: Int?,
        owner: DebridOwnerToken,
        wanted: ChosenMember? = null,
    ): ResolvedLink {
        val apiKey = keys.key(DebridService.TOR_BOX, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val base = TORBOX_BASE

        // A listing error or an ambiguous existing transfer is not evidence of absence.
        val existing = torBoxExisting(base, apiKey, hash, owner)
        val item = if (existing != null) {
            if (wanted == null) existing else {
                val id = existing.positiveId("id") ?: throw DebridException.NotReady
                if (!torBoxReady(existing)) throw DebridException.NotReady
                requestForOwner(owner) { torBoxItem(base, apiKey, id) }.also {
                    if (it.positiveId("id") != id) throw DebridException.NotReady
                }
            }
        } else {
            if (wanted != null) wanted.selectMagnet(torBoxCheckCache(listOf(hash), owner)[hash].orEmpty())
            reserveCreate("torrent", hash, episode, fileIdx)
            val created = requestForOwner(owner) {
                postMultipart("$base/createtorrent", apiKey, mapOf("magnet" to magnet))
            }
            if (created.opt("success") != true) throw DebridException.NotReady
            val data = created.optJSONObject("data") ?: throw DebridException.NotReady
            val id = data.positiveId("torrent_id")
            if (id == null && data.positiveId("queued_id") == null) throw DebridException.NotReady
            // A queued id is not a torrent id. Only a unique hash match can promote it.
            torBoxPoll(base, apiKey, hash, id, owner)
        }
        val id = item.positiveId("id") ?: throw DebridException.NotReady
        val pick = if (wanted == null) torBoxSelection(item, hash, id, episode, fileIdx) else {
            if (!torBoxReady(item) || !(item.opt("hash") as? String).equals(hash, true)) throw DebridException.NotReady
            val files = torBoxCachedFiles(item.optJSONArray("files"))
            if (existing == null) wanted.selectMagnet(files) else wanted.select(files)
        }
        val url = requestForOwner(owner) { torBoxRequestDl(base, apiKey, id, pick.id) }
        rememberPlaying(owner, false, hash, episode, fileIdx, null, id, pick)
        return ResolvedLink(url, id, pick.id)
    }

    /// TorBox torrent cache-check: `/checkcached?hash=<comma-list>&format=list&list_files=true`, Bearer auth.
    /// TorBox is the only one of the four that kept an instant cache-check. Up to 100 hashes per call.
    private suspend fun torBoxCheckCache(
        hashes: List<String>,
        owner: DebridOwnerToken,
    ): Map<String, List<DebridFile>> {
        val out = HashMap<String, List<DebridFile>>()
        val apiKey = keys.key(DebridService.TOR_BOX, owner)
        if (apiKey.isEmpty()) return emptyMap()
        for (chunk in hashes.chunked(100)) {
            coroutineContext.ensureActive()
            val joined = chunk.joinToString(",")
            val env = requestForOwner(owner) {
                getJson("$TORBOX_BASE/checkcached?hash=${enc(joined)}&format=list&list_files=true", apiKey)
            }
            mergeTorBoxCache(env, chunk, out)
        }
        return out
    }

    private fun mergeTorBoxCache(
        env: JSONObject, chunk: List<String>, out: MutableMap<String, List<DebridFile>>,
    ) {
        if (env.opt("success") != true) throw DebridException.NotReady
        val data = env.optJSONArray("data") ?: throw DebridException.NotReady
        ProviderInventory().transfers(data, "files", "name", "short_name")
        val requested = chunk.toHashSet()
        for (i in 0 until data.length()) {
            val row = data.optJSONObject(i) ?: throw DebridException.NotReady
            val hash = (row.opt("hash") as? String)?.lowercase() ?: throw DebridException.NotReady
            if (hash !in requested) continue
            // Keep duplicates unconfirmed even if a third record looks valid.
            out[hash] = if (hash in out) emptyList() else torBoxCachedFiles(row.optJSONArray("files"))
        }
    }

    private fun torBoxCachedFiles(arr: JSONArray?): List<DebridFile> {
        if (arr == null) return emptyList()
        val out = ArrayList<DebridFile>(arr.length())
        val ids = HashSet<Int>()
        for (i in 0 until arr.length()) {
            val f = arr.optJSONObject(i) ?: return emptyList()
            val id = f.opt("id") as? Int ?: return emptyList()
            val size = if (f.isNull("size")) 0L else when (val bytes = f.opt("size")) {
                is Long -> bytes
                is Int -> bytes.toLong()
                else -> return emptyList()
            }
            if (id < 0 || !ids.add(id) || size < 0 ||
                (!f.isNull("name") && f.opt("name") !is String) ||
                (!f.isNull("short_name") && f.opt("short_name") !is String) ||
                (!f.isNull("mimetype") && f.opt("mimetype") !is String)) return emptyList()
            val name = f.optStringOrNull("name").orEmpty()
            val shortName = f.optStringOrNull("short_name").orEmpty()
            out += DebridFile(
                id = id,
                name = name.ifEmpty { shortName },
                shortName = shortName.ifEmpty { name.mediaLeaf() },
                size = size,
                mimetype = f.optStringOrNull("mimetype"),
            )
        }
        return out
    }

    /// The requestdl leg: mint a direct stream URL for a known torrent_id+file_id. A missing/evicted
    /// file surfaces as [DebridException.NotCached].
    private suspend fun torBoxRequestDl(base: String, apiKey: String, torrentId: Int, fileId: Int): String {
        val url = "$base/requestdl?token=${enc(apiKey)}&torrent_id=$torrentId&file_id=$fileId&redirect=false"
        val env = getJson(url, apiKey)
        return torBoxLink(env)
    }

    private fun torBoxLink(env: JSONObject): String {
        val link = env.opt("data") as? String ?: throw DebridException.NotCached
        val location = runCatching { URI(link) }.getOrNull()
        if (env.opt("success") != true || location == null || !location.scheme.equals("https", true) ||
            location.host.isNullOrBlank() || location.rawUserInfo != null) throw DebridException.NotCached
        return link
    }

    private suspend fun torBoxItem(base: String, apiKey: String, id: Int): JSONObject {
        val env = getJson("$base/mylist?id=$id&bypass_cache=true", apiKey)
        if (env.opt("success") != true) throw DebridException.NotReady
        val item = env.optJSONObject("data") ?: throw DebridException.NotReady
        ProviderInventory().files(item.optJSONArray("files"), "name", "short_name")
        return item
    }

    private fun JSONObject.positiveId(key: String): Int? = (opt(key) as? Int)?.takeIf { it > 0 }

    private suspend fun torBoxExisting(base: String, apiKey: String, hash: String, owner: DebridOwnerToken): JSONObject? {
        val env = requestForOwner(owner) { getJson("$base/mylist?bypass_cache=true", apiKey) }
        if (env.opt("success") != true) throw DebridException.NotReady
        val list = env.optJSONArray("data") ?: throw DebridException.NotReady
        ProviderInventory().transfers(list, "files", "name", "short_name")
        var existing: JSONObject? = null
        for (i in 0 until list.length()) {
            val item = list.optJSONObject(i) ?: throw DebridException.NotReady
            val observed = item.opt("hash") as? String ?: throw DebridException.NotReady
            if (!observed.equals(hash, ignoreCase = true)) continue
            if (existing != null) throw DebridException.NotReady
            existing = item
        }
        return existing
    }

    private suspend fun torBoxPoll(base: String, apiKey: String, hash: String, id: Int?, owner: DebridOwnerToken): JSONObject {
        for (attempt in 0 until POLL_ATTEMPTS) {
            if (attempt > 0) delayForOwner(owner, POLL_INTERVAL_MS)
            val item = if (id == null) torBoxExisting(base, apiKey, hash, owner) ?: continue
                else requestForOwner(owner) { torBoxItem(base, apiKey, id) }
            if ((id != null && item.positiveId("id") != id) || !item.optString("hash").equals(hash, true))
                throw DebridException.NotReady
            if (torBoxReady(item)) return item
        }
        throw DebridException.NotReady
    }

    private fun torBoxReady(item: JSONObject, usenet: Boolean = false): Boolean {
        if (item.opt("download_finished") != true || item.opt("download_present") != true) return false
        if (item.isNull("download_state")) return true
        return when ((item.opt("download_state") as? String)?.lowercase()) {
            "cached", "completed", "finished", "downloaded" -> true
            "seeding", "uploading" -> !usenet
            else -> false
        }
    }

    private fun torBoxSelection(item: JSONObject, hash: String, id: Int, episode: Episode?, fileIdx: Int?,
                                recordedFile: Int? = null): DebridFile {
        if (!torBoxReady(item) || item.positiveId("id") != id || !item.optString("hash").equals(hash, true))
            throw DebridException.NotReady
        val files = torBoxFiles(item).filter { recordedFile == null || it.id == recordedFile }
        return DebridFileSelection.pick(files, episode, fileIdx, requireEpisodeMatch = true)
            ?.takeIf { it.isVideo } ?: throw DebridException.NoMatchingFile
    }

    private fun torBoxFiles(item: JSONObject): List<DebridFile> {
        val arr = item.optJSONArray("files") ?: return emptyList()
        val out = ArrayList<DebridFile>(arr.length())
        val seen = HashSet<Int>()
        for (i in 0 until arr.length()) {
            val f = arr.optJSONObject(i) ?: return emptyList()
            val id = f.opt("id") as? Int ?: return emptyList()
            if (id < 0 || !seen.add(id)) return emptyList()
            val name = f.optStringOrNull("name").orEmpty()
            val shortName = f.optStringOrNull("short_name").orEmpty()
            out += DebridFile(
                id = id,
                name = name.ifEmpty { shortName },
                shortName = shortName.ifEmpty { name.mediaLeaf() },
                size = f.optLong("size", 0L),
                mimetype = f.optStringOrNull("mimetype"),
            )
        }
        return out
    }

    // ------------------------------------------------------------------------------------------------
    // Real-Debrid (torrents). Base https://api.real-debrid.com/rest/1.0, Bearer auth. RD REMOVED its
    // instant cache-check, so the ONLY path is add-then-poll:
    //   addMagnet -> wait for the file list -> select ONLY the wanted file -> poll info until
    //   `downloaded` (with the active-download FAST-FAIL) -> unrestrict its link.
    // Selecting the ONE wanted file BEFORE download is the verified-against-live-API path: a multi-file
    // selection packs into a single unstreamable RAR, and selectFiles is a no-op once downloaded.
    // ------------------------------------------------------------------------------------------------

    private suspend fun resolveRealDebrid(
        hash: String,
        magnet: String,
        episode: Episode?,
        fileIdx: Int?,
        owner: DebridOwnerToken,
        wanted: ChosenMember? = null,
    ): Pair<DebridFile, String> {
        val apiKey = keys.key(DebridService.REAL_DEBRID, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val base = RD_BASE

        // 1. Add the magnet -> torrent id.
        val add = requestForOwner(owner) {
            postForm("$base/torrents/addMagnet", apiKey, mapOf("magnet" to magnet))
        }
        val id = (add.opt("id") as? String)?.takeIf { it.matches(Regex("[A-Za-z0-9_-]+")) }
            ?: throw DebridException.Provider("no torrent id")

        // 2. Wait for RD to parse the magnet into its file list.
        var fileList = emptyList<DebridFile>()
        var sawActive = false
        for (attempt in 0 until RD_ATTEMPTS) {
            coroutineContext.ensureActive()
            if (attempt > 0) delayForOwner(owner, RD_INTERVAL_MS)
            val info = requestForOwner(owner) {
                getJson("$base/torrents/info/$id", apiKey)
            }
            if (info.opt("id") != id || !hash.equals(info.optString("hash"), true)) throw DebridException.NotReady
            rdGuardStatus(info)
            // Conversion can expose plausible names and provisional sizes. Only select settled files.
            val status = info.optString("status")
            if (status != "waiting_files_selection" && status != "downloaded") {
                ProviderInventory().files(info.optJSONArray("files"), "path")
                if (status == "magnet_conversion") continue
                if (status !in RD_ACTIVE_STATUSES || sawActive) throw DebridException.NotReady
                sawActive = true
                continue
            }
            val files = rdFiles(info)
            if (files.isNotEmpty()) { fileList = files; break }
        }
        if (fileList.isEmpty()) throw DebridException.NotReady

        // 3. Pick the ONE target file, then select ONLY it.
        val pick = wanted?.select(fileList) ?: DebridFileSelection.pick(fileList, episode, fileIdx, requireEpisodeMatch = true)
            ?.takeIf { it.isVideo && it.size > 0 } ?: throw DebridException.NoMatchingFile
        requestForOwner(owner) {
            postFormNoBody("$base/torrents/selectFiles/$id", apiKey, mapOf("files" to pick.id.toString()))
        }

        // 4. Poll info until `downloaded`, with the NOT-CACHED FAST-FAIL: RD retired the instant
        //    cache-check, so a "cached" badge on an RD row is the add-on's claim, not a check against
        //    THIS account. A genuinely cached torrent reports `downloaded` within a poll or two; an
        //    active-download status means RD is pulling from peers now = it was NOT cached and will not
        //    finish inside the play budget. Bail after one grace poll so the user reaches a truly-cached
        //    source in ~2s instead of hanging the resolve timeout.
        var link: String? = null
        for (attempt in 0 until RD_ATTEMPTS) {
            coroutineContext.ensureActive()
            if (attempt > 0) delayForOwner(owner, RD_INTERVAL_MS)
            val info = requestForOwner(owner) {
                getJson("$base/torrents/info/$id", apiKey)
            }
            if (info.opt("id") != id || !hash.equals(info.optString("hash"), true)) throw DebridException.NotReady
            rdGuardStatus(info)
            val status = info.optString("status")
            if (status == "downloaded") {
                // A pre-existing transfer may have ignored selectFiles. Require only our exact file.
                link = rdSelectedLinks(info).singleOrNull()?.takeIf { (file, _) -> file == pick }
                    ?.second ?: throw DebridException.NoMatchingFile
                break
            }
            if (attempt >= 1 && status in RD_ACTIVE_STATUSES) throw DebridException.NotReady
        }
        val restricted = link ?: throw DebridException.NotReady

        // 5. Unrestrict the restricted link into a direct, playable URL.
        wanted?.checkLink(restricted, pick)
        val un = requestForOwner(owner) {
            postForm("$base/unrestrict/link", apiKey, mapOf("link" to restricted))
        }
        val url = un.optStringOrNull("download") ?: throw DebridException.Provider("no download url")
        wanted?.checkUnlock(pick, restricted, un, url)
        return pick to url
    }

    private fun rdGuardStatus(info: JSONObject) {
        if (info.optString("status") in RD_DEAD_STATUSES) {
            throw DebridException.Provider("status ${info.optString("status")}")
        }
    }

    /** Equal cardinality alone is insufficient: two files can point at a single archive. */
    private fun distinctLink(raw: Any?, seen: MutableSet<String>): String? =
        (raw as? String)?.takeIf { it.isNotBlank() && it == it.trim() && seen.add(it.substringBefore('#')) }

    private fun rdSelectedLinks(info: JSONObject, historical: Boolean = false): List<Pair<DebridFile, String>> {
        val rows = info.optJSONArray("files") ?: throw DebridException.NoMatchingFile
        val selected = rdFiles(info, historical).filterIndexed { index, _ ->
            when (rows.getJSONObject(index).opt("selected")) {
                0 -> false
                1 -> true
                else -> throw DebridException.NoMatchingFile
            }
        }
        val links = info.optJSONArray("links") ?: throw DebridException.NotReady
        if (selected.isEmpty() || selected.size != links.length()) throw DebridException.NoMatchingFile
        val seen = mutableSetOf<String>()
        return selected.mapIndexed { index, file ->
            file to (distinctLink(links.opt(index), seen) ?: throw DebridException.NoMatchingFile)
        }
    }

    private fun rdFiles(info: JSONObject, historical: Boolean = false): List<DebridFile> {
        val arr = info.optJSONArray("files") ?: return emptyList()
        ProviderInventory().files(arr, "path")
        val out = ArrayList<DebridFile>(arr.length())
        val seen = HashSet<Int>()
        for (i in 0 until arr.length()) {
            val f = arr.optJSONObject(i) ?: throw DebridException.NoMatchingFile
            val id = f.positiveId("id") ?: throw DebridException.NoMatchingFile
            if (!seen.add(id)) throw DebridException.NoMatchingFile
            val path = f.opt("path") as? String ?: throw DebridException.NoMatchingFile
            out += DebridFile(
                id = id,
                name = path,
                shortName = path.mediaLeaf(),
                size = when (val bytes = f.opt("bytes")) {
                    is Long -> bytes
                    is Int -> bytes.toLong()
                    // Older library listings can represent integral byte counts as decimal text.
                    is String -> if (historical && bytes.all { it in '0'..'9' }) bytes.toLongOrNull() ?: 0L else 0L
                    else -> 0L
                },
            )
        }
        return out
    }

    // ------------------------------------------------------------------------------------------------
    // AllDebrid (torrents). Base https://api.alldebrid.com/v4, auth via `agent` + `apikey` QUERY params
    // (no Authorization header). Flow: /magnet/upload -> poll /magnet/status until statusCode 4 (Ready)
    // -> pick the file from the link list -> /link/unlock for the direct URL. Mirrors the Apple
    // AllDebridResolver.resolve. Fail-soft: any failure throws a DebridException the resolve() catch maps
    // to null, exactly like the RD/TorBox paths.
    // ------------------------------------------------------------------------------------------------

    private data class AllDebridLink(val link: String, val filename: String, val size: Long)

    // fileIdx is accepted for a uniform dispatch signature but ignored by the picker: AD's link list can
    // differ from the torrent's file order/count. Semantic filename/size selection keeps links[pick.id]
    // aligned. Matches the Apple AllDebridResolver.resolve.
    private suspend fun resolveAllDebrid(
        hash: String,
        magnet: String,
        episode: Episode?,
        fileIdx: Int?,
        owner: DebridOwnerToken,
        wanted: ChosenMember? = null,
    ): Pair<DebridFile, String> {
        val apiKey = keys.key(DebridService.ALL_DEBRID, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val base = AD_BASE

        // 1. Upload the magnet -> magnet id. `data.magnets` is an ARRAY here (upload can carry several).
        val upEnv = requestForOwner(owner) {
            issueOnce(adUrl(base, "/magnet/upload", apiKey, "magnets[]" to magnet))
        }
        val id = upEnv.takeIf { it.opt("status") == "success" }?.optJSONObject("data")
            ?.optJSONArray("magnets")?.takeIf { it.length() == 1 }
            ?.optJSONObject(0)?.takeUnless { it.has("error") }
            ?.positiveId("id")
            ?: throw DebridException.Provider("upload")

        // 2. Poll /magnet/status until Ready (statusCode 4) with links present; 5+ is an error/expired
        //    magnet. `data.magnets` is a SINGLE object when queried by id (matches the Apple StatusMagnet?).
        var links = emptyList<AllDebridLink>()
        for (attempt in 0 until AD_ATTEMPTS) {
            coroutineContext.ensureActive()
            if (attempt > 0) delayForOwner(owner, AD_INTERVAL_MS)
            val st = requestForOwner(owner) {
                getJsonQueryAuth(adUrl(base, "/magnet/status", apiKey, "id" to id.toString()))
            }
            val m = st.optJSONObject("data")?.optJSONObject("magnets") ?: throw DebridException.NotReady
            if (st.opt("status") != "success" || m.positiveId("id") != id ||
                !(m.opt("hash") as? String).equals(hash, true)) throw DebridException.NotReady
            val statusCode = m.opt("statusCode") as? Int ?: throw DebridException.NotReady
            if (statusCode == 4) {
                ProviderInventory().files(m.optJSONArray("links"), "filename")
                links = adLinks(m) ?: throw DebridException.NoMatchingFile
                if (wanted != null) {
                    val raw = m.getJSONArray("links")
                    for (i in links.indices) {
                        val entry = raw.getJSONObject(i)
                        if (entry.opt("filename") != links[i].filename ||
                            entry.opt("size").toString().toLongOrNull() != links[i].size)
                            throw DebridException.NoMatchingFile
                    }
                }
                break
            }
            if (statusCode >= 5) throw DebridException.Provider("status $statusCode")
        }
        if (links.isEmpty()) throw DebridException.NotReady

        // 3. Pick the file. fileIdx is torrent-wide; AD's link list may differ in order/count, so pick by
        //    the filename/size heuristic (which keeps links[pick.id] aligned), not the raw torrent index.
        val files = links.mapIndexed { idx, l ->
            DebridFile(id = idx, name = l.filename, shortName = l.filename.mediaLeaf(), size = l.size)
        }
        val pick = wanted?.selectMagnet(files) ?:
            DebridFileSelection.pick(files, episode, providerFileIdx = fileIdx, requireEpisodeMatch = true)
            ?.takeIf { it.isVideo && it.id in links.indices }
            ?: throw DebridException.NoMatchingFile

        // 4. Unlock the chosen link into a direct, playable URL.
        wanted?.checkLink(links[pick.id].link, pick)
        val un = requestForOwner(owner) {
            issueOnce(adUrl(base, "/link/unlock", apiKey, "link" to links[pick.id].link))
        }
        val data = un.optJSONObject("data") ?: throw DebridException.Provider("unlock")
        val url = data.optStringOrNull("link") ?: throw DebridException.Provider("unlock")
        if (wanted != null) {
            if (un.opt("status") != "success") throw DebridException.NotReady
            wanted.checkUnlock(pick, links[pick.id].link, data, url)
        }
        return pick to url
    }

    private fun adInstantFiles(entries: JSONArray): List<DebridFile> {
        val inventory = ProviderInventory()
        val files = mutableListOf<DebridFile>()
        fun read(rows: JSONArray, prefix: String, depth: Int) {
            if (rows.length() == 0 || depth > 8) throw DebridException.NoMatchingFile
            inventory.rows(rows.length())
            for (i in 0 until rows.length()) {
                val row = rows.optJSONObject(i) ?: throw DebridException.NoMatchingFile
                val name = row.opt("n") as? String ?: throw DebridException.NoMatchingFile
                val path = prefix + name
                inventory.path(path)
                if (name.isBlank() || name.any(Char::isISOControl) || row.has("files") ||
                    name.split('/', '\\').any { it == ".." || it == "." }) throw DebridException.NoMatchingFile
                if (row.has("e")) {
                    val children = row.optJSONArray("e") ?: throw DebridException.NoMatchingFile
                    read(children, "$path/", depth + 1)
                } else {
                    val size = row.opt("s").toString().toLongOrNull() ?: throw DebridException.NoMatchingFile
                    if (size < 0) throw DebridException.NoMatchingFile
                    files += DebridFile(files.size, path, path.mediaLeaf(), size)
                }
            }
        }
        read(entries, "", 0)
        return files
    }

    private fun adLinks(magnet: JSONObject): List<AllDebridLink>? {
        val arr = magnet.optJSONArray("links") ?: return null
        val out = ArrayList<AllDebridLink>(arr.length())
        val seen = mutableSetOf<String>()
        for (i in 0 until arr.length()) {
            val l = arr.optJSONObject(i) ?: return null
            val link = distinctLink(l.opt("link"), seen) ?: return null
            out += AllDebridLink(
                link = link,
                filename = l.optStringOrNull("filename").orEmpty(),
                size = l.optLong("size", 0L),
            )
        }
        return out
    }

    /// Build an AllDebrid authed URL: `?agent=vortx&apikey=<key>` + the extra query pairs. Matches the
    /// Apple `authed(_:_:)`. Names are appended literally (e.g. `magnets[]`), values are percent-encoded.
    private fun adUrl(base: String, path: String, apiKey: String, vararg extra: Pair<String, String>): String {
        val sb = StringBuilder(base).append(path)
            .append("?agent=").append(enc(AD_AGENT))
            .append("&apikey=").append(enc(apiKey))
        for ((name, value) in extra) sb.append('&').append(name).append('=').append(enc(value))
        return sb.toString()
    }

    /// AllDebrid cache-check: `GET /magnet/instant`, repeated `magnets[]` = infohashes, query auth. AllDebrid
    /// still ships this (only RD removed its cache-check), but it is known flaky, so a failed/empty chunk
    /// simply yields no confirmations for those hashes (resolve still works). Batch ~40. Mirrors Apple.
    private suspend fun allDebridCheckCache(
        hashes: List<String>,
        owner: DebridOwnerToken,
    ): Map<String, List<DebridFile>> {
        val out = HashMap<String, List<DebridFile>>()
        val apiKey = keys.key(DebridService.ALL_DEBRID, owner)
        if (apiKey.isEmpty()) return emptyMap()
        for (chunk in hashes.chunked(40)) {
            coroutineContext.ensureActive()
            val pairs = chunk.map { "magnets[]" to it }.toTypedArray()
            val env = try {
                requestForOwner(owner) {
                    getJsonQueryAuth(adUrl(AD_BASE, "/magnet/instant", apiKey, *pairs))
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                if (error === DebridException.OwnerChanged) throw error
                continue
            }
            if (env.optString("status") != "success") continue
            val magnets = env.optJSONObject("data")?.optJSONArray("magnets") ?: continue
            ProviderInventory().transfers(magnets, "files", "n")
            for (i in 0 until magnets.length()) {
                val m = magnets.optJSONObject(i) ?: continue
                if (!m.optBoolean("instant", false)) continue
                val h = m.optString("hash").lowercase()
                if (h.isEmpty()) continue
                val files = ArrayList<DebridFile>()
                m.optJSONArray("files")?.let { arr ->
                    for (j in 0 until arr.length()) {
                        val f = arr.optJSONObject(j) ?: continue
                        val n = f.optStringOrNull("n") ?: continue
                        files += DebridFile(0, n, n.mediaLeaf(), f.optLong("s", 0L))
                    }
                }
                // A cached hash MUST map to a non-empty file list to count as confirmed; if the instant tree
                // was omitted, a placeholder keeps the hash confirmed (resolve picks the file).
                out[h] = files.ifEmpty { listOf(DebridFile(0, h, h, 0L)) }
            }
        }
        return out
    }

    // ------------------------------------------------------------------------------------------------
    // Premiumize (torrents). Base https://www.premiumize.me/api, auth via `apikey` QUERY param (no
    // Authorization header). ONE call: POST /transfer/directdl with the magnet returns the file list WITH
    // direct links (instant for cached, so no separate unrestrict step). Mirrors the Apple
    // PremiumizeResolver.resolve. Same fail-soft (throw -> null) shape as the RD/TorBox paths.
    // ------------------------------------------------------------------------------------------------

    private data class PremiumizeItem(val path: String, val size: Long, val direct: String)

    private fun premiumizeLink(item: JSONObject, seen: MutableSet<String>): String? {
        val handles = listOf("stream_link", "link").filterNot(item::isNull).map { item.opt(it) }.distinct()
        // A malformed field cannot erase a valid link shared with another file.
        val links = handles.map { distinctLink(it, seen) }
        return if (null in links) null else links.firstOrNull()
    }

    // fileIdx is accepted for a uniform dispatch signature but ignored by the picker: PM's directdl content
    // order can differ from the torrent's. Semantic filename/size selection keeps items[pick.id] aligned.
    // Matches the Apple PremiumizeResolver.resolve.
    private suspend fun resolvePremiumize(
        magnet: String,
        episode: Episode?,
        fileIdx: Int?,
        owner: DebridOwnerToken,
        wanted: ChosenMember? = null,
    ): Pair<DebridFile, String> {
        val apiKey = keys.key(DebridService.PREMIUMIZE, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val url = "$PM_BASE/transfer/directdl?apikey=${enc(apiKey)}"
        val dl = requestForOwner(owner) {
            postFormQueryAuth(url, mapOf("src" to magnet))
        }
        if (dl.optString("status") != "success") {
            throw DebridException.Provider("directdl ${dl.optString("status")}")
        }
        val content = dl.optJSONArray("content") ?: throw DebridException.NotReady
        ProviderInventory().files(content, "path")
        val items = ArrayList<PremiumizeItem>(content.length())
        val seen = mutableSetOf<String>()
        for (i in 0 until content.length()) {
            val c = content.optJSONObject(i) ?: throw DebridException.NoMatchingFile
            if (wanted != null && (c.opt("path") !is String || c.opt("size").toString().toLongOrNull() == null))
                throw DebridException.NoMatchingFile
            val path = c.optStringOrNull("path").orEmpty()
            items += PremiumizeItem(
                path = path,
                size = c.optLong("size", 0L),
                direct = premiumizeLink(c, seen) ?: throw DebridException.NoMatchingFile,
            )
        }
        if (items.isEmpty()) throw DebridException.NotReady

        // fileIdx is torrent-wide; PM's directdl content order may differ, so pick by the filename/size
        // heuristic (which keeps items[pick.id] aligned), not by the raw torrent index.
        val files = items.mapIndexed { idx, c ->
            DebridFile(id = idx, name = c.path, shortName = c.path.mediaLeaf(), size = c.size)
        }
        val pick = wanted?.select(files, single = true) ?:
            DebridFileSelection.pick(files, episode, providerFileIdx = fileIdx, requireEpisodeMatch = true)
            ?.takeIf { it.isVideo && it.id in items.indices }
            ?: throw DebridException.NoMatchingFile
        return pick to items[pick.id].direct
    }

    /// Premiumize cache-check: `POST /cache/check` with repeated `items[]` = bare infohashes (apikey in the
    /// query). The `response` array is positionally aligned with `items[]`; a `true` means directdl will hit
    /// instantly. Premiumize still ships this (only RD removed its cache-check). Fail-soft per chunk; batch
    /// ~80. Mirrors the Apple PremiumizeResolver.checkCache.
    private suspend fun premiumizeCheckCache(
        hashes: List<String>,
        owner: DebridOwnerToken,
    ): Map<String, List<DebridFile>> {
        val out = HashMap<String, List<DebridFile>>()
        val apiKey = keys.key(DebridService.PREMIUMIZE, owner)
        if (apiKey.isEmpty()) return emptyMap()
        for (chunk in hashes.chunked(80)) {
            coroutineContext.ensureActive()
            val url = "$PM_BASE/cache/check?apikey=${enc(apiKey)}"
            val r = try {
                requestForOwner(owner) {
                    postFormPairsQueryAuth(url, chunk.map { "items[]" to it })
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                if (error === DebridException.OwnerChanged) throw error
                continue
            }
            if (r.optString("status") != "success") continue
            val flags = r.optJSONArray("response") ?: continue
            val filenames = r.optJSONArray("filename")
            val filesizes = r.optJSONArray("filesize")
            val inventory = ProviderInventory()
            inventory.rows(maxOf(flags.length(), filenames?.length() ?: 0, filesizes?.length() ?: 0))
            for ((i, hash) in chunk.withIndex()) {
                if (i >= flags.length() || !flags.optBoolean(i, false)) continue
                val name = filenames?.optStringOrNull(i) ?: hash
                inventory.path(name)
                out[hash.lowercase()] = listOf(DebridFile(0, name, name.mediaLeaf(), pmSize(filesizes, i)))
            }
        }
        return out
    }

    /// Premiumize returns `filesize` as a base-10 STRING on a hit and the integer `0` on a miss; decode both.
    private fun pmSize(arr: JSONArray?, index: Int): Long {
        if (arr == null || index >= arr.length() || arr.isNull(index)) return 0L
        return when (val v = arr.opt(index)) {
            is Number -> v.toLong()
            is String -> v.toLongOrNull() ?: 0L
            else -> 0L
        }
    }

    // ------------------------------------------------------------------------------------------------
    // TorBox usenet. A DROP-IN TWIN of the TorBox torrent path pointed at the `/usenet/*` backend (base
    // https://api.torbox.app/v1/api/usenet, same Bearer auth). A usenet stream carries an .nzb LINK instead
    // of an infohash; the resolver adds the nzb, waits until TorBox has it present, picks the video file, and
    // mints a direct HTTPS URL. The identifier is the md5 of the nzb link (TorBox's usenet cache key). Usenet
    // is a TorBox-only backend among the four services. Mirrors the Apple TorBoxUsenetResolver.
    // ------------------------------------------------------------------------------------------------

    /// The md5 (hex) of an nzb link: TorBox's usenet cache identifier (the usenet twin of the torrent
    /// infohash). Mirrors the Apple `TorBoxUsenetResolver.identifier(forNzbURL:)`.
    fun usenetIdentifier(nzbUrl: String): String = TorBoxUsenetWait.key(nzbUrl, null)

    // Preserve the provider hash when available. Otherwise distinguish postings
    // without including account paths, credentials, signatures or expiry parameters.
    private fun articleReceipt(url: String, knownHash: String?): String? {
        knownHash?.lowercase()?.takeIf { it.matches(Regex("[0-9a-f]{32}")) }?.let { return it }
        val address = url.toHttpUrlOrNull() ?: return null
        val ids = listOf("id", "guid", "nzbid").map { address.queryParameter(it) }
        val leaf = address.pathSegments.lastOrNull { it.isNotBlank() }
        return ProviderSubmissionReceipt.digest(address.host, address.port, leaf, *ids.toTypedArray())
    }

    /// Which nzb md5s the user's TorBox usenet account has cached, md5 -> files. Empty (no-op) with no TorBox
    /// key. Never throws (fail-soft). Runs on IO. Mirrors the Apple usenet checkCache.
    suspend fun usenetCheckCache(
        nzbMd5s: List<String>,
        expectedOwner: DebridOwnerToken? = null,
    ): Map<String, List<DebridFile>> {
        val cacheService = CacheService(DebridService.TOR_BOX)
        val owner = expectedOwner ?: keys.ownerToken() ?: return emptyMap()
        if (!keys.isCurrent(owner)) return emptyMap()
        if (nzbMd5s.isEmpty() || !keys.isConfigured(DebridService.TOR_BOX, owner)) {
            return emptyMap()
        }
        val normalized = nzbMd5s.map { it.trim().lowercase() }.filter { it.isNotEmpty() }
        if (normalized.isEmpty()) return emptyMap()
        return try {
            withContext(Dispatchers.IO + cacheService) {
                val out = HashMap<String, List<DebridFile>>()
                val apiKey = keys.key(DebridService.TOR_BOX, owner)
                if (apiKey.isEmpty()) return@withContext emptyMap()
                for (chunk in normalized.chunked(100)) {
                    coroutineContext.ensureActive()
                    val env = requestForOwner(owner) {
                        getJson(
                            "$usenetBase/checkcached?hash=${enc(chunk.joinToString(","))}&format=list&list_files=true",
                            apiKey,
                        )
                    }
                    mergeTorBoxCache(env, chunk, out)
                }
                out.takeIf { keys.isCurrent(owner) }.orEmpty()
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (error: Exception) {
            Log.d(TAG, "usenet cache-check error", error)
            emptyMap()
        }
    }

    /// Resolve one usenet stream (nzb link) to a direct HTTPS URL: createusenetdownload -> poll mylist until
    /// present -> pick the file (fileMustInclude regex first, then the shared heuristic) -> requestdl. Throws
    /// on failure. [knownHash] is the stream's authoritative NZB md5 when its emitter carried one (else the
    /// md5-of-the-link fallback). Runs on IO. Mirrors the Apple TorBoxUsenetResolver.resolve.
    suspend fun resolveUsenet(
        nzbUrl: String,
        knownHash: String? = null,
        fileMustInclude: String? = null,
        fileIdx: Int? = null,
        episode: Episode? = null,
        expectedOwner: DebridOwnerToken? = null,
        /** False when the user has their own NNTP providers: reuse an existing TorBox job, never start one. */
        allowCreate: Boolean = true,
        /**
         * A viewer waiting for an uncached NZB (an explicit play only): the resolve then follows the job up to the
         * wait's limit with live progress instead of the bounded check. Its token stops the wait (Back) and keeps
         * the job, so the next play of the same release continues it.
         */
        wait: TorBoxUsenetWait? = null,
        addonSelection: AddonUsenetSelection? = null,
        /** Acknowledgement is separate from the one-use limit spent before submission. */
        onCreateAcknowledged: () -> Unit = {},
        expectedRevision: Long? = null,
        fallbackClaim: UsenetFallbackCreates.Claim? = null,
    ): String = withContext(Dispatchers.IO + ProviderCredential(DebridService.TOR_BOX,
        keys.credentialSnapshot(DebridService.TOR_BOX)) + (addonSelection ?: EmptyCoroutineContext)) {
        val pressed = currentCoroutineContext()[ChosenEpisodeUsenet]
        if (pressed != null && (wait != null || fallbackClaim != null || fileIdx != null || fileMustInclude != null ||
                !pressed.matches(nzbUrl, knownHash, episode, currentCoroutineContext()[ProviderSource]?.profile,
                    addonSelection) || !providerPlayIsCurrent())) throw DebridException.OwnerChanged
        if (addonSelection?.admitsCloud() == false) throw DebridException.OwnerChanged
        if (wait?.token?.isStopped == true) throw DebridException.WaitStoppedBeforeJob
        val owner = expectedOwner ?: keys.ownerToken() ?: throw DebridException.NoKey
        if (!keys.isCurrent(owner)) throw DebridException.OwnerChanged
        val credential = currentCoroutineContext()[ProviderCredential]?.snapshot ?: throw DebridException.OwnerChanged
        if (credential.owner != owner || (expectedRevision != null && credential.revision != expectedRevision) ||
            fallbackClaim?.matches(credential, knownHash?.lowercase() ?: nzbUrl) == false)
            throw DebridException.OwnerChanged
        val apiKey = credential.key
        if (apiKey.isEmpty()) throw DebridException.NoKey
        val base = usenetBase
        val hash = knownHash?.lowercase() ?: usenetIdentifier(nzbUrl)
        try {
            // The breaker source is the stream's stable usenet identity (the authoritative NZB md5 when its
            // emitter carried one, else the nzb link), matching the Apple `breakerSource = knownHash ?? nzbUrl`.
            // A job still preparing, or a viewer who stopped waiting, is healthy TorBox work (as on Apple).
            withBreaker(
                DebridService.TOR_BOX.id,
                knownHash ?: nzbUrl,
                ProviderCircuitBreaker.Phase.RESOLVE,
                isHealthyWork = { it === DebridException.NotReady || it === DebridException.NotCached ||
                    it === DebridException.WaitStopped || it === DebridException.NoMatchingFile },
            ) {
                val existing = torBoxExisting(base, apiKey, hash, owner)
                val (id, files) = if (existing != null) {
                    val existingId = existing.positiveId("id") ?: throw DebridException.NotCached
                    val look = usenetLook(existing, wait)
                    when {
                        look.files != null -> existingId to look.files
                        wait != null -> usenetWaitForJob(base, apiKey, existingId, hash, owner, wait, seen = look.progress)
                        else -> throw DebridException.NotReady
                    }
                } else {
                    if (!allowCreate) throw DebridException.NotCached
                    if (wait?.token?.isStopped == true) throw DebridException.WaitStoppedBeforeJob
                    reserveCreate("usenet", articleReceipt(nzbUrl, knownHash),
                        episode, fileIdx, fileMustInclude)
                    val created = requestForOwner(owner) {
                        issueOnce(
                            "$base/createusenetdownload",
                            apiKey,
                            JSONObject().put("link", nzbUrl).put("post_processing", -1).toString(),
                            type = "application/json",
                        ) {
                            if (wait?.token?.isStopped == true) throw DebridException.WaitStoppedBeforeJob
                            if (fallbackClaim?.spend() == false) throw DebridException.OwnerChanged
                        }
                    }
                    // A refused create is an error, never a job still preparing.
                    if (created.opt("success") != true) throw DebridException.Provider(CREATE_REFUSED)
                    onCreateAcknowledged()
                    val accepted = created.optJSONObject("data") ?: throw DebridException.NotReady
                    val usenetId = accepted.positiveId("usenetdownload_id")
                    if (usenetId == null && accepted.positiveId("queued_id") == null) throw DebridException.NotReady

                    // 2. One look at once (a cached NZB is ready here), then the wait or the bounded check.
                    val immediate = usenetId?.let { id -> optionalRequestForOwner(owner) { usenetItem(base, apiKey, id, hash) } }
                    val look = immediate?.let { usenetLook(it, wait) }
                    val ready = look?.files
                    when {
                        ready != null -> usenetId to ready
                        wait != null -> usenetWaitForJob(base, apiKey, usenetId, hash, owner, wait, seen = look?.progress)
                        else -> usenetPollByHash(base, apiKey, usenetId, hash, owner)
                            .let { (polledId, polled) -> (polledId ?: throw DebridException.NotReady) to polled }
                    }
                }

                // 3. A named pack member can distinguish two encodes of the same episode.
                val main = mainVideos(files)
                val single = main.size == 1
                val listing = currentCoroutineContext()[EpisodeArticleListing]?.takeIf {
                    episode == Episode(it.target.season, it.target.episode) && fileIdx == null && fileMustInclude == null &&
                        it.source.fileIdx == null && it.source.fileMustInclude == null && nzbUrl in it.source.usenetUrls &&
                        it.source.usenetKnownHash == knownHash && (pressed == null || pressed.source === it.source)
                }
                val named = pressed?.name ?: if (single && listing != null && episode != null)
                    ChosenEpisodeUsenet.articleName(listing.source, episode, listing.tapped) else null
                // A source-list tap is distinct from the grant to submit a card's posting.
                val tapped = pressed == null && named != null && listing?.tapped == true
                val pick = if (pressed != null && !single) {
                    selectExistingMember(files, pressed.name, null, episode).takeIf { it in main }
                        ?: throw DebridException.NoMatchingFile
                } else if (named != null) {
                    DebridFileSelection.pick(main, episode = null, providerFileIdx = null)
                        ?: throw DebridException.NoMatchingFile
                } else {
                    pickUsenetFile(files, fileMustInclude, fileIdx, episode)
                        ?.takeIf { it.isVideo } ?: throw DebridException.NoMatchingFile
                }
                if (named != null) {
                    val posted = pressed?.source ?: requireNotNull(listing).source
                    if (episode == null || !WatchedRelease.matchesArticleVideo(named, pick, episode, single,
                            listing?.premiere, listing?.target?.title, posted.videoSize, tapped = tapped) ||
                        pressed?.isSupplement(pick.shortName) == true ||
                        single && selectExistingMember(files, pick.shortName, null, episode) != pick)
                        throw DebridException.NoMatchingFile
                }

                // 4. Request the direct stream URL. The ready callback runs once the link exists.
                requestForOwner(owner) { usenetRequestDl(base, apiKey, id, pick.id) }
                    .also {
                        if (named != null && !validExistingLink(it, pick.shortName, episode, single)) throw DebridException.NoMatchingFile
                        rememberPlaying(owner, true, hash, episode, fileIdx, fileMustInclude, id, pick,
                            main.singleOrNull() == pick, tappedArticle = tapped)
                        wait?.onUpdate(TorBoxUsenetWait.Update.Ready)
                    }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (error: Exception) {
            // Still preparing has had its word, and Back is the board's own. Failed is TorBox's verdict only: an
            // owner change, a dropped connection, a busy TorBox or no matching file just ends the wait.
            if (wait != null && error !== DebridException.NotReady && error !== DebridException.WaitStopped) {
                val ending = if (isTorBoxVerdict(error)) TorBoxUsenetWait.Update.Failed else TorBoxUsenetWait.Update.Ended
                wait.onUpdate(ending)
            }
            throw error
        }
    }

    /** What one look at a TorBox usenet job found: its progress, and its files once it is ready to play. */
    private class UsenetLook(val progress: TorBoxUsenetProgress, val files: List<DebridFile>?)

    /** One look at a job: retires a failed one and tells a waiting viewer what TorBox reports. */
    private fun usenetLook(item: JSONObject, wait: TorBoxUsenetWait?): UsenetLook {
        val files = torBoxFiles(item)
        val ready = torBoxReady(item, usenet = true) && files.isNotEmpty()
        val progress = usenetProgress(item, ready)
        if (progress.stage == TorBoxUsenetProgress.Stage.FAILED) throw DebridException.Provider(JOB_FAILED)
        wait?.onUpdate(TorBoxUsenetWait.Update.Progress(progress))
        return UsenetLook(progress, files.takeIf { ready })
    }

    private fun usenetProgress(item: JSONObject, ready: Boolean): TorBoxUsenetProgress = TorBoxUsenetProgress.observe(
        item.optStringOrNull("download_state"),
        item.optDouble("progress", Double.NaN).takeUnless { it.isNaN() },
        item.optDouble("eta", Double.NaN).takeUnless { it.isNaN() },
        ready,
    )

    /**
     * Follows the job while a viewer waits, stopping at once on Back: the looks run in a child that the wait's token
     * cancels, so even a request in flight or a pause between looks ends straight away. The TorBox job is kept.
     * [seen] is what a look just before found, if there was one.
     */
    private suspend fun usenetWaitForJob(
        base: String,
        apiKey: String,
        startId: Int?,
        hash: String,
        owner: DebridOwnerToken,
        wait: TorBoxUsenetWait,
        seen: TorBoxUsenetProgress?,
    ): Pair<Int, List<DebridFile>> = coroutineScope {
        val following = async { usenetFollowJob(base, apiKey, startId, hash, owner, wait, seen) }
        val handler = wait.token.onStop { following.cancel(CancellationException("stopped waiting for TorBox")) }
        try {
            following.await()
        } catch (cancel: CancellationException) {
            currentCoroutineContext().ensureActive()
            if (wait.token.isStopped) throw DebridException.WaitStopped
            throw cancel
        } finally {
            wait.token.removeHandler(handler)
        }
    }

    private suspend fun usenetFollowJob(
        base: String,
        apiKey: String,
        startId: Int?,
        hash: String,
        owner: DebridOwnerToken,
        wait: TorBoxUsenetWait,
        seen: TorBoxUsenetProgress?,
    ): Pair<Int, List<DebridFile>> {
        val deadline = System.nanoTime() + wait.limitMs * 1_000_000
        var id = startId
        var looks = if (seen != null) 1 else 0
        var missing = 0
        var offlineSince: Long? = null
        var last = seen
        while (true) {
            if (looks > 0) {
                val remainingMs = (deadline - System.nanoTime()) / 1_000_000
                if (remainingMs <= 0) break
                delayForOwner(owner, minOf(wait.schedule.pauseAfter(looks), remainingMs))
            }
            val item = try {
                usenetJob(base, apiKey, id, hash, owner).also { offlineSince = null }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                looks++
                // A provider-specified pause applies even while we are waiting on an existing job.
                // Let the owner record it without discarding the job or polling through the pause.
                if ((error as? DebridException.Provider)?.retryAfterMs != null || !isBlip(error)) throw error
                // However many looks go unanswered, the wait rides them out for its offline grace, then stops looking
                // and keeps the job: the next play continues it.
                val since = offlineSince ?: System.nanoTime().also { offlineSince = it }
                val offlineMs = (System.nanoTime() - since) / 1_000_000
                Log.d(TAG, "usenet wait look $looks unanswered for ${offlineMs}ms")
                if (offlineMs >= wait.schedule.offlineGraceMs) {
                    Log.d(TAG, "usenet wait unanswered past its grace after $looks looks; job kept")
                    wait.onUpdate(TorBoxUsenetWait.Update.StillPreparing(last))
                    throw DebridException.NotReady
                }
                continue
            }
            looks++
            if (item == null) {
                // TorBox lists a new job within seconds, so a longer absence means it was removed.
                if (++missing >= MISSING_LOOKS_BEFORE_GIVING_UP) throw DebridException.Provider(JOB_MISSING)
                continue
            }
            missing = 0
            val readyId = item.positiveId("id") ?: throw DebridException.NotReady
            id = readyId
            val look = usenetLook(item, wait)
            if (look.files != null) return readyId to look.files
            last = look.progress
            if (System.nanoTime() >= deadline) break
        }
        Log.d(TAG, "usenet wait reached its limit after $looks looks; job kept")
        wait.onUpdate(TorBoxUsenetWait.Update.StillPreparing(last))
        throw DebridException.NotReady
    }

    /** The job by its id, else by hash in the list. Null when TorBox does not list it. */
    private suspend fun usenetJob(base: String, apiKey: String, id: Int?, hash: String, owner: DebridOwnerToken): JSONObject? {
        return if (id != null) requestForOwner(owner) { usenetItem(base, apiKey, id, hash) }
            else torBoxExisting(base, apiKey, hash, owner)
    }

    /**
     * A busy TorBox (429), a TorBox server error, or a dropped connection: worth another look during a wait. A refused
     * key, a failed job or an owner change never is.
     */
    private fun isBlip(error: Exception): Boolean = when (error) {
        is IOException -> true
        is DebridException.Provider -> error.cause is IOException ||
            httpStatus(error)?.let { it == 429 || it in 500..599 } == true
        else -> false
    }

    /**
     * TorBox's own verdict on this play: it refused the key or the request, or the job failed or vanished. Anything
     * else (never asked, no connection, a busy or failing TorBox, an owner change, no matching file) is not TorBox
     * saying no, so a viewer is never told it failed. Mirrors the Apple `isTorBoxVerdict`.
     */
    private fun isTorBoxVerdict(error: Exception): Boolean = when (error) {
        DebridException.InvalidKey -> true
        is DebridException.Provider -> error.detail == JOB_FAILED || error.detail == JOB_MISSING ||
            error.detail == CREATE_REFUSED || httpStatus(error)?.let { it in 400..499 && it != 429 } == true
        else -> false
    }

    /// File pick with the usenet-specific [mustInclude] regex applied FIRST (when present + it matches a
    /// video), then the shared provider-array policy. The raw [fileIdx] is provenance only and is never used
    /// as an offset into [files].
    private fun pickUsenetFile(files: List<DebridFile>, mustInclude: String?, fileIdx: Int?, episode: Episode?): DebridFile? {
        if (!mustInclude.isNullOrEmpty()) {
            val re = UsenetFilePattern.compile(mustInclude)
            if (re != null) {
                val matched = files.filter { f ->
                    if (!f.isVideo) return@filter false
                    re.containsMatchIn(f.name) || re.containsMatchIn(f.shortName)
                }
                if (matched.size > 1 && episode != null)
                    return DebridFileSelection.pick(matched, episode, providerFileIdx = null, requireEpisodeMatch = true)
                // Our episode numbers found nothing among the add-on's matches: when its pattern names exactly
                // one video, that is its own episode mapping (anime packs are numbered differently from the
                // catalogue), the Stremio contract for fileMustInclude.
                if (matched.size == 1) return matched.single()
            }
            return null
        }
        return DebridFileSelection.pick(files, episode, providerFileIdx = fileIdx, requireEpisodeMatch = true)
    }

    /// The usenet `requestdl` leg: mint a direct stream URL for a known usenet_id+file_id. Auth rides the
    /// Bearer header (the key is not repeated in the query). A missing file surfaces as [NotCached].
    private suspend fun usenetRequestDl(base: String, apiKey: String, usenetId: Int, fileId: Int): String {
        val env = getJson("$base/requestdl?usenet_id=$usenetId&file_id=$fileId&redirect=false", apiKey)
        return torBoxLink(env)
    }

    /// Fetch one usenet download by numeric id (its mylist item shares the torrent item shape).
    private suspend fun usenetItem(base: String, apiKey: String, id: Int, hash: String): JSONObject {
        val item = torBoxItem(base, apiKey, id)
        if (item.positiveId("id") != id || !item.optString("hash").equals(hash, true)) throw DebridException.NotReady
        return item
    }

    /// Poll the usenet list until the download is ready: by id when we have one (fetch that item), else scan
    /// mylist for the matching nzb md5, promoting the resolved id out. Uncached surfaces as [NotReady].
    /// Honors cancellation so a raced/bounded resolve stops promptly. Mirrors the Apple pollById.
    private suspend fun usenetPollByHash(
        base: String,
        apiKey: String,
        startId: Int?,
        hash: String,
        owner: DebridOwnerToken,
    ): Pair<Int?, List<DebridFile>> {
        var id = startId
        for (attempt in 0 until POLL_ATTEMPTS) {
            if (attempt > 0) delayForOwner(owner, POLL_INTERVAL_MS)
            val item = usenetJob(base, apiKey, id, hash, owner) ?: continue
            id = item.positiveId("id") ?: throw DebridException.NotReady
            if (TorBoxUsenetProgress.isTerminalFailure(item.optStringOrNull("download_state")))
                throw DebridException.Provider(JOB_FAILED)
            if (torBoxReady(item, usenet = true)) {
                val files = torBoxFiles(item)
                if (files.isNotEmpty()) return id to files
            }
        }
        throw DebridException.NotReady
    }

    // ------------------------------------------------------------------------------------------------
    // Browsable debrid cloud library. Lists what is ALREADY in the user's configured debrid accounts (finished
    // torrents / stored files) and resolves a chosen item to a direct URL on demand, with no add-on and no
    // re-download. Mirrors the Apple per-provider `listCloudLibrary` / `resolveLibraryItem`. Both throw a
    // [DebridException] on failure; the [DebridCoordinator] aggregate catches per-provider so one dead provider
    // simply hides its section rather than erroring the whole browse.
    // ------------------------------------------------------------------------------------------------

    /** Explicit list comparison only. Never unlock, create, poll or consult another service. */
    internal suspend fun compareTorBoxLibrary(
        owner: DebridOwnerToken, revision: Long, profile: String, episode: Episode?,
        requested: Set<CloudLibraryFile>, current: () -> Boolean,
    ): Set<CloudLibraryFile> {
        val service = DebridService.TOR_BOX
        val snapshot = credential(service, owner)
        if (!current() || snapshot.revision != revision) throw DebridException.OwnerChanged
        return withProviderSource(current, profile) {
            withContext(Dispatchers.IO + ProviderCredential(service, snapshot)) {
                CloudLibraryComparison.compare(requested, episode, { torBoxReady(it) }) { id ->
                    requestForOwner(owner) {
                        val query = if (id == null) "bypass_cache=true" else "id=$id&bypass_cache=true"
                        val conn = open("$TORBOX_BASE/mylist?$query")
                        conn.useCaches = false
                        conn.requestMethod = "GET"
                        conn.setRequestProperty("Cache-Control", "no-cache, no-store")
                        conn.setRequestProperty("Authorization", "Bearer ${snapshot.key}")
                        sendCancellable(conn) {
                            try {
                                if (received(conn.responseCodeSafe()) != 200 ||
                                    conn.getHeaderField("Age")?.trim()?.let { it != "0" } == true)
                                    throw DebridException.NotReady
                                conn.inputStream.use(CloudLibraryComparison::envelope)
                            } finally { conn.disconnect() }
                        }
                    }
                }
            }
        }
    }

    /// List what is already in [service]'s cloud (finished torrents / stored files), each carrying enough to
    /// resolve to a direct URL on demand. Empty with no key. Throws on a provider/network error. Runs on IO.
    suspend fun listCloudLibrary(
        service: DebridService,
        expectedOwner: DebridOwnerToken? = null,
    ): List<DebridLibraryItem> {
        val owner = expectedOwner ?: keys.ownerToken() ?: return emptyList()
        if (!keys.isCurrent(owner) || !keys.isConfigured(service, owner)) return emptyList()
        val root = CloudPage(service, owner, keys.currentCredentialRevision())
        return listCloudLibrary(root, CloudStep.Start)?.items.orEmpty()
    }

    suspend fun listCloudLibrary(page: CloudPage, step: CloudStep): CloudPage? {
        val path = page.destination(step) ?: return null
        val owner = page.owner
        if (!keys.isCurrent(owner)) return null
        val snapshot = credential(page.service, owner)
        if (snapshot.revision != page.revision) return null
        return withContext(Dispatchers.IO + ProviderCredential(page.service, snapshot)) {
            requireCurrentRequest(owner)
            val append = step == CloudStep.More
            val offset = if (append) page.rawCount else 0
            val batch = when (page.service) {
                DebridService.TOR_BOX -> torBoxLibrary(owner, snapshot)
                DebridService.REAL_DEBRID -> realDebridLibrary(owner, offset, page.pathBytes)
                DebridService.ALL_DEBRID -> allDebridLibrary(owner)
                DebridService.PREMIUMIZE -> premiumizeLibrary(owner, path.lastOrNull()?.id)
            }
            requireCurrentRequest(owner)
            // Advance by all transfers, including queued ones. A provider ignoring the offset must stop here.
            if ((batch.more && batch.rawCount == 0) ||
                (append && batch.rawCount > 0 && page.transfers.containsAll(batch.transfers))) {
                return@withContext page.copy(more = false, issue = CloudIssue.INCOMPLETE, retry = null)
            }
            val count = offset + batch.rawCount
            val more = batch.more && count < ProviderInventory.MAX_NODES
            val root = if (path.isEmpty()) batch.folderId else page.root
            val folders = batch.folders.filter { folder ->
                path.size < 32 && folder.id != root && path.none { it.id == folder.id }
            }
            val items = batch.items.map { it.copy(credentialRevision = snapshot.revision, listedOwner = owner) }
            val merged = if (append) page.items + items else items
            CloudPage(
                page.service, owner, snapshot.revision, merged.distinctBy { it.id }, count, more, path, folders, root,
                transfers = if (append) page.transfers + batch.transfers else batch.transfers,
                pathBytes = batch.pathBytes,
                issue = if (batch.more != more || folders.size != batch.folders.size) CloudIssue.INCOMPLETE else null,
            ).also { requireCurrentRequest(owner) }
        }
    }

    /// Resolve one previously-listed [DebridLibraryItem] to a direct, streamable URL through its own provider.
    /// Throws [DebridException.NoKey] when that provider is no longer configured; other [DebridException]s when
    /// the file is gone. Runs on IO. Mirrors the Apple `resolveLibraryItem`.
    suspend fun resolveLibraryItem(
        item: DebridLibraryItem,
        expectedOwner: DebridOwnerToken? = null,
    ): String {
        val owner = expectedOwner ?: keys.ownerToken() ?: throw DebridException.NoKey
        if (!keys.isCurrent(owner)) throw DebridException.OwnerChanged
        val snapshot = credential(item.service, owner)
        if (item.listedOwner != owner || item.credentialRevision != snapshot.revision) throw DebridException.OwnerChanged
        return withContext(Dispatchers.IO + ProviderCredential(item.service, snapshot)) {
            when (item.service) {
                DebridService.TOR_BOX -> reresolveLink(item.service, item.torrentHash.orEmpty(),
                    item.providerId.toIntOrNull(), item.fileId, null, null, owner, item.credentialRevision,
                    expectedFile = item.listedFile ?: throw DebridException.NoMatchingFile)
                DebridService.REAL_DEBRID -> realDebridResolveLibrary(item, owner)
                DebridService.ALL_DEBRID -> allDebridResolveLibrary(item, owner)
                DebridService.PREMIUMIZE -> premiumizeResolveLibrary(item)
            }.also { requireCurrentRequest(owner) }
        }
    }

    /// Real-Debrid cloud: `GET /torrents?limit=200` is a top-level JSON array; `status == "downloaded"` means
    /// finished + playable. Mirrors the Apple RealDebridResolver.listCloudLibrary.
    private suspend fun realDebridLibrary(owner: DebridOwnerToken, offset: Int, pathBytes: Int): CloudBatch {
        val apiKey = keys.key(DebridService.REAL_DEBRID, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val limit = minOf(200, ProviderInventory.MAX_NODES - offset)
        if (limit <= 0) throw DebridException.NoMatchingFile
        val (rows, total) = requestForOwner(owner) {
            getJsonArray("$RD_BASE/torrents?limit=$limit&offset=$offset", apiKey)
        }
        if (rows.length() > limit) throw DebridException.NoMatchingFile
        val budget = ProviderInventory(pathBytes)
        budget.files(rows, "filename")
        val transfers = mutableSetOf<String>()
        val out = ArrayList<DebridLibraryItem>()
        for (i in 0 until rows.length()) {
            val r = rows.optJSONObject(i) ?: throw DebridException.NoMatchingFile
            val id = r.opt("id") as? String ?: throw DebridException.NoMatchingFile
            if (id.length !in 1..256 || !id.all {
                it in '0'..'9' || it in 'a'..'z' || it in 'A'..'Z' || it == '-' || it == '_'
            }) throw DebridException.NoMatchingFile
            transfers.add(id)
            if (r.optString("status") != "downloaded") continue
            out += DebridLibraryItem(
                id = "${DebridService.REAL_DEBRID.id}:$id",
                service = DebridService.REAL_DEBRID,
                name = r.optStringOrNull("filename") ?: "Untitled",
                size = r.optLong("bytes", 0L),
                addedEpochMillis = parseIsoMillis(r.optStringOrNull("added")),
                providerId = id,
                fileId = null,
                restrictedLink = null,
                directLink = null,
            )
        }
        val more = total?.let { offset + rows.length() < it } ?: (rows.length() == limit)
        return CloudBatch(out, rows.length(), more, transfers, budget.pathBytes)
    }

    /// RD resolve: `/torrents/info/{id}` `links` align 1:1 with the SELECTED files, in file order, so pick the
    /// largest video among the selected files and unrestrict its aligned link. Mirrors the Apple RD
    /// resolveLibraryItem.
    private suspend fun realDebridResolveLibrary(item: DebridLibraryItem, owner: DebridOwnerToken): String {
        val apiKey = keys.key(DebridService.REAL_DEBRID, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val info = requestForOwner(owner) { getJson("$RD_BASE/torrents/info/${item.providerId}", apiKey) }
        if (info.opt("id") != item.providerId || info.opt("status") != "downloaded") throw DebridException.NotReady
        val videos = rdSelectedLinks(info, historical = true).filter { it.first.isVideo }
        if (videos.size > 1 && videos.any { it.first.size <= 0 }) throw DebridException.NoMatchingFile
        val restricted = videos.maxByOrNull { it.first.size }?.second ?: throw DebridException.NoMatchingFile
        val un = requestForOwner(owner) {
            postForm("$RD_BASE/unrestrict/link", apiKey, mapOf("link" to restricted))
        }
        return un.optStringOrNull("download") ?: throw DebridException.Provider("no download url")
    }

    private fun librarySize(files: List<DebridFile>): Long {
        var total = 0L
        for (file in files) {
            if (file.size < 0 || Long.MAX_VALUE - total < file.size) return 0L
            total += file.size
        }
        return total
    }

    /// TorBox cloud: `GET /mylist?bypass_cache=true` -> `data` array; a row is playable when [torBoxReady].
    /// Picks the file that would stream (largest video; no episode target for a bare browse). Mirrors the Apple
    /// TorBoxResolver.listCloudLibrary.
    private suspend fun torBoxLibrary(owner: DebridOwnerToken, snapshot: DebridCredentialSnapshot): CloudBatch {
        val apiKey = snapshot.key
        val env = requestForOwner(owner) { getJson("$TORBOX_BASE/mylist?bypass_cache=true", apiKey) }
        if (env.opt("success") != true) throw DebridException.NotReady
        val data = env.optJSONArray("data") ?: throw DebridException.NotReady
        ProviderInventory().transfers(data, "files", "name", "short_name")
        val counts = (0 until data.length()).mapNotNull { data.optJSONObject(it)?.positiveId("id") }
            .groupingBy { it }.eachCount()
        val out = ArrayList<DebridLibraryItem>()
        for (i in 0 until data.length()) {
            val row = data.optJSONObject(i) ?: continue
            if (!torBoxReady(row)) continue
            val files = torBoxFiles(row)
            val pick = DebridFileSelection.pick(files, episode = null, providerFileIdx = null) ?: continue
            if (!pick.isVideo || pick.size <= 0L) continue
            val rowId = row.positiveId("id") ?: continue
            if (counts[rowId] != 1) continue
            val hash = row.optString("hash").takeIf { it.matches(Regex("[0-9a-fA-F]{40}")) } ?: continue
            val name = (row.optStringOrNull("name") ?: pick.shortName).ifEmpty { "Untitled" }
            val declared = row.optLong("size", 0L)
            out += DebridLibraryItem(
                id = "${DebridService.TOR_BOX.id}:$rowId",
                service = DebridService.TOR_BOX,
                name = name,
                size = if (declared > 0) declared else librarySize(files),
                addedEpochMillis = parseIsoMillis(row.optStringOrNull("created_at")),
                providerId = rowId.toString(),
                torrentHash = hash,
                credentialRevision = snapshot.revision,
                fileId = pick.id,
                listedFile = pick,
                restrictedLink = null,
                directLink = null,
            )
        }
        return CloudBatch(out, data.length())
    }

    /// AllDebrid cloud: the list form of `/magnet/status` returns `data.magnets` as an ARRAY; `statusCode == 4`
    /// is Ready. Picks the file from the link list and carries its restricted link for the on-demand unlock.
    /// Mirrors the Apple AllDebridResolver.listCloudLibrary.
    private suspend fun allDebridLibrary(owner: DebridOwnerToken): CloudBatch {
        val apiKey = keys.key(DebridService.ALL_DEBRID, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val env = requestForOwner(owner) { getJsonQueryAuth(adUrl(AD_BASE, "/magnet/status", apiKey)) }
        if (env.optString("status") != "success") throw DebridException.NotReady
        val magnets = env.optJSONObject("data")?.optJSONArray("magnets") ?: throw DebridException.NotReady
        ProviderInventory().transfers(magnets, "links", "filename")
        val out = ArrayList<DebridLibraryItem>()
        for (i in 0 until magnets.length()) {
            val m = magnets.optJSONObject(i) ?: continue
            if (m.optIntOrNull("statusCode") != 4) continue   // 4 = Ready
            val links = adLinks(m) ?: continue
            if (links.isEmpty()) continue
            val files = links.mapIndexed { idx, l ->
                DebridFile(id = idx, name = l.filename, shortName = l.filename.mediaLeaf(), size = l.size)
            }
            val pick = DebridFileSelection.pick(files, episode = null, providerFileIdx = null)
                ?.takeIf { it.isVideo && it.id in links.indices } ?: continue
            val mid = m.positiveId("id") ?: continue
            val name = (m.optStringOrNull("filename") ?: pick.shortName).ifEmpty { "Untitled" }
            val declared = m.optLong("size", 0L)
            out += DebridLibraryItem(
                id = "${DebridService.ALL_DEBRID.id}:$mid",
                service = DebridService.ALL_DEBRID,
                name = name,
                size = if (declared > 0) declared else librarySize(files),
                addedEpochMillis = m.optIntOrNull("uploadDate")?.let { it.toLong() * 1000L },
                providerId = mid.toString(),
                fileId = null,
                restrictedLink = links[pick.id].link,
                directLink = null,
            )
        }
        return CloudBatch(out, magnets.length())
    }

    /// AD resolve: unlock the item's stored restricted link into a direct URL. Mirrors the Apple AllDebrid
    /// resolveLibraryItem.
    private suspend fun allDebridResolveLibrary(item: DebridLibraryItem, owner: DebridOwnerToken): String {
        val apiKey = keys.key(DebridService.ALL_DEBRID, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val restricted = item.restrictedLink ?: throw DebridException.NoMatchingFile
        val un = requestForOwner(owner) {
            issueOnce(adUrl(AD_BASE, "/link/unlock", apiKey, "link" to restricted))
        }
        return un.optJSONObject("data")?.optStringOrNull("link") ?: throw DebridException.Provider("unlock")
    }

    // Some account exports mix integer ids with their string representation. Compare the
    // same identity in folders, file rows and duplicate detection, never JSON arrays or objects.
    private fun JSONObject.cloudId(key: String): String? = when (val value = opt(key)) {
        is String -> value.takeIf { it.isNotBlank() }
        is Int, is Long -> value.toString()
        else -> if (isNull(key)) null else throw DebridException.NoMatchingFile
    }

    /// One directory per explicit selection. Never retrieve child directories during the parent request.
    private suspend fun premiumizeLibrary(owner: DebridOwnerToken, folder: String?): CloudBatch {
        val apiKey = keys.key(DebridService.PREMIUMIZE, owner)
        if (apiKey.isEmpty()) throw DebridException.OwnerChanged
        val query = folder?.let { "&id=" + enc(it) }.orEmpty()
        val env = requestForOwner(owner) { getJsonQueryAuth("$PM_BASE/folder/list?apikey=${enc(apiKey)}$query") }
        if (env.optString("status") != "success") throw DebridException.NotReady
        val content = env.optJSONArray("content") ?: throw DebridException.NoMatchingFile
        val folderId = env.cloudId("folder_id")
        if (folder != null && folderId != folder) throw DebridException.NoMatchingFile
        ProviderInventory().files(content, "name", "id")
        val folders = mutableListOf<CloudFolder>()
        val ids = mutableSetOf<String>()
        val duplicateIds = mutableSetOf<String>()
        val out = ArrayList<DebridLibraryItem>()
        val duplicates = mutableSetOf<String>()
        val seen = mutableSetOf<String>()
        val aliases = mutableListOf<Set<String>>()
        for (i in 0 until content.length()) {
            val e = content.optJSONObject(i) ?: continue
            val entryId = e.cloudId("id")
            if (entryId != null && !ids.add(entryId)) duplicateIds += entryId
            if (e.opt("type") == "folder" && entryId != null) {
                folders += CloudFolder(entryId, e.optStringOrNull("name") ?: "Untitled")
                continue
            }
            if (e.opt("type") != "file") continue
            // Both delivery fields identify the file. A shared fallback can be another row's preferred link.
            val handles = mutableSetOf<String>()
            val direct = premiumizeLink(e, handles)
            for (handle in handles) if (!seen.add(handle)) duplicates.add(handle)
            if (direct == null) continue
            val name = e.optStringOrNull("name") ?: "Untitled"
            // Video files only: reuse DebridFile.isVideo (extension / mimetype heuristic).
            val file = DebridFile(0, name, name.mediaLeaf(), 0L)
            if (file.isSample || (!file.isVideo && e.isNull("stream_link"))) continue
            val identity = entryId?.let { "file:$it" } ?: run {
                val digest = java.security.MessageDigest.getInstance("SHA-256").digest(direct.toByteArray())
                "link:" + java.util.Base64.getEncoder().encodeToString(digest)
            }
            aliases += handles
            out += DebridLibraryItem(
                id = "${DebridService.PREMIUMIZE.id}:$identity",
                service = DebridService.PREMIUMIZE,
                name = name,
                size = e.optLong("size", 0L),
                addedEpochMillis = e.optIntOrNull("created_at")?.let { it.toLong() * 1000L },
                providerId = entryId.orEmpty(),
                fileId = null,
                restrictedLink = null,
                directLink = direct,
            )
        }
        val videos = out.filterIndexed { index, file ->
            file.providerId !in duplicateIds && aliases[index].none { it in duplicates }
        }
        return CloudBatch(videos, content.length(), folders = folders.filterNot { it.id in duplicateIds }, folderId = folderId)
    }

    /// PM resolve: Premiumize folder files are already direct, so no extra unrestrict round trip. Mirrors the
    /// Apple PremiumizeResolver.resolveLibraryItem.
    private fun premiumizeResolveLibrary(item: DebridLibraryItem): String =
        item.directLink ?: throw DebridException.Provider("no link")

    /// Cross-provider timestamp parse for the browsable library: RD/TorBox emit ISO-8601 strings (with or
    /// without fractional seconds); AllDebrid/Premiumize emit Unix seconds (handled at their call sites). Any
    /// unparseable value yields null so the row simply omits the "added" line. Mirrors the Apple `DebridDate`.
    private fun parseIsoMillis(iso: String?): Long? {
        if (iso.isNullOrEmpty()) return null
        return runCatching { java.time.OffsetDateTime.parse(iso).toInstant().toEpochMilli() }.getOrNull()
            ?: runCatching { java.time.Instant.parse(iso).toEpochMilli() }.getOrNull()
    }

    // ------------------------------------------------------------------------------------------------
    // Shared file-pick policy lives in DebridFileSelection so its fail-closed episode behavior is covered by
    // pure JVM tests. Provider-local arrays are never indexed with raw stream fileIdx provenance.
    // ------------------------------------------------------------------------------------------------

    private fun buildMagnet(hash: String, trackers: List<String>): String {
        val sb = StringBuilder("magnet:?xt=urn:btih:").append(hash)
        for (tr in trackers) sb.append("&tr=").append(enc(tr))
        return sb.toString()
    }

    private fun credential(service: DebridService, owner: DebridOwnerToken): DebridCredentialSnapshot {
        val credential = keys.credentialSnapshot(service)
        if (credential.owner != owner) throw DebridException.OwnerChanged
        if (credential.key.isBlank() || credential.revision < 0) throw DebridException.NoKey
        return credential
    }

    private suspend fun requireCurrentRequest(owner: DebridOwnerToken) {
        val context = currentCoroutineContext()
        context.ensureActive()
        requireCurrentOwner(owner)
        val credential = context[ProviderCredential]
        if (credential != null && keys.credentialSnapshot(credential.service) != credential.snapshot)
            throw DebridException.OwnerChanged
        if (context[ProviderPlay]?.current?.invoke() == false ||
            context[TorrentInstallation]?.let { credential == null || !it.permits(credential.service) } == true ||
            context[AddonUsenetSelection]?.admitsCloud() == false ||
            context[ProviderSource]?.current?.invoke() == false) throw DebridException.OwnerChanged
    }

    private fun requireCurrentOwner(owner: DebridOwnerToken) {
        if (!keys.isCurrent(owner)) throw DebridException.OwnerChanged
    }

    /**
     * Fence every provider await with the owner generation captured by the initiating action. An in-flight
     * request may finish while sign-out is happening, but no response can trigger another provider request or
     * publish a result after ownership changes.
     */
    private suspend fun <T> requestForOwner(
        owner: DebridOwnerToken,
        request: suspend () -> T,
    ): T {
        requireCurrentRequest(owner)
        return request().also { requireCurrentRequest(owner) }
    }

    private suspend fun delayForOwner(owner: DebridOwnerToken, millis: Long) {
        requireCurrentOwner(owner)
        delay(millis)
        requireCurrentOwner(owner)
    }

    private suspend fun <T> optionalRequestForOwner(
        owner: DebridOwnerToken,
        request: suspend () -> T,
    ): T? = try {
        requestForOwner(owner, request)
    } catch (cancel: CancellationException) {
        throw cancel
    } catch (error: Exception) {
        if (error === DebridException.OwnerChanged || error === DebridException.NoMatchingFile) throw error
        null
    }

    // ------------------------------------------------------------------------------------------------
    // Provider circuit breaker (shared, process-lifetime). Guards EVERY resolve/download entry point here (the
    // single choke all callers funnel through: the DebridCoordinator's failover race + CW resume AND the
    // engine's direct play-time resolve in the engine repository), so a provider/source pair that has been
    // failing has a shared, cross-screen memory of that and a leg fails fast with NO network instead of
    // re-hammering a provider some OTHER caller already learned is down for this hash. Mirrors the Apple
    // DebridCoordinator breaker guards (app/SourcesShared/DebridResolver.swift ~1289-1418); on Android the
    // resolver is the shared choke, so the guard lives here rather than in the coordinator.
    // ------------------------------------------------------------------------------------------------

    /// Consult the shared breaker for (provider, sourceId); on an OPEN circuit throw [DebridException.Provider]
    /// with NO network, so a fail-soft caller falls through. Record the outcome around [block]: a success
    /// resets the circuit, a real provider failure trips it. A cancellation (a raced / timed-out leg) or an
    /// owner/session change ([DebridException.OwnerChanged]) is an app-side race, not the provider's fault, so
    /// neither is recorded.
    private suspend fun <T> withBreaker(
        provider: String,
        sourceId: String,
        phase: ProviderCircuitBreaker.Phase,
        /** Outcomes that are healthy provider work rather than a failure, such as a TorBox job still preparing. */
        isHealthyWork: (Exception) -> Boolean = { false },
        block: suspend () -> T,
    ): T {
        if (!ProviderCircuitBreaker.shared.shouldAttempt(provider, sourceId)) {
            throw DebridException.Provider("circuit open, backing off $provider")
        }
        val result = try {
            block()
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (error: Exception) {
            if (error !== DebridException.OwnerChanged && !isHealthyWork(error)) {
                ProviderCircuitBreaker.shared.recordFailure(
                    provider, sourceId, phase, breakerReason(error),
                    retryAfterMs = (error as? DebridException.Provider)?.retryAfterMs,
                )
            }
            throw error
        }
        ProviderCircuitBreaker.shared.recordSuccess(provider, sourceId)
        return result
    }

    /// Best-effort classification of a thrown provider error into a breaker reason. The HTTP layer throws
    /// `DebridException.Provider("HTTP <code>")` (rendered "provider error: HTTP <code>") on a non-2xx, so a
    /// numeric suffix is parsed back into a status code; anything else (a transport failure, invalid key,
    /// not-ready, no-file, decode failure, ...) falls to a best-effort text bucket. Pure + total: never
    /// throws, always returns SOME reason. Mirrors the Apple `breakerReason(for:)`.
    private fun breakerReason(error: Exception): ProviderCircuitBreaker.FailureReason =
        httpStatus(error)?.let(ProviderCircuitBreaker.FailureReason::HttpStatus)
            ?: ProviderCircuitBreaker.FailureReason.Other(error::class.simpleName ?: "error")

    /** The status a non-2xx reply carried, parsed back out of `Provider("HTTP <code>")`. */
    private fun httpStatus(error: Exception): Int? {
        val message = error.message.orEmpty()
        val marker = message.indexOf("HTTP ")
        if (marker < 0) return null
        return message.substring(marker + "HTTP ".length).takeWhile { it.isDigit() }.toIntOrNull()
    }

    // ------------------------------------------------------------------------------------------------
    // HTTP (HttpURLConnection). Maps 401/403 -> InvalidKey, other non-2xx -> Provider, decode failure
    // -> Provider, matching the Apple send() contract. All calls run on Dispatchers.IO (the resolve
    // entry point already switched context), and each connection sets finite connect/read timeouts.
    // ------------------------------------------------------------------------------------------------

    // Classify the received code before 401 and 403 collapse into the same playback error.
    private class ReceivedStatus {
        var health: HealthStatus? = null
        fun received(code: Int): Int {
            health = healthReply(code)
            return code
        }
    }

    /// Run a blocking request on [conn] such that a coroutine cancellation (a raced / timed-out resolve leg)
    /// DISCONNECTS the socket, so an in-flight connect/write/read is unblocked promptly instead of parking its
    /// IO thread until the finite connect/read timeout. [HttpURLConnection] reads are NOT interruptible by
    /// coroutine cancellation or Thread.interrupt(); only closing the socket (`disconnect()`) unblocks them,
    /// which is what makes the coordinator's 5s resolve budget real rather than soft. Also releases the
    /// connection if [block] throws BEFORE [execute]'s own finally-disconnect runs (e.g. the output write
    /// fails), so no connection is leaked. `disconnect()` is idempotent, so the cancel-path, throw-path, and
    /// execute()'s finally disconnects safely overlap. Mirrors the Apple URLSession task cancel tearing down
    /// the socket. Credential-bound calls are enqueued under the revision lock. No blocking I/O
    /// runs under that lock, and a retired action is checked again before the worker touches the socket.
    private suspend fun <T> sendCancellable(conn: HttpURLConnection, block: ReceivedStatus.() -> T): T =
        sendCancellable(conn::disconnect, null, block)

    private suspend fun <T> sendCancellable(disconnect: () -> Unit, beforeDispatch: (() -> Unit)?, block: ReceivedStatus.() -> T): T =
        suspendCancellableCoroutine { cont ->
            cont.invokeOnCancellation { runCatching { disconnect() } }
            val credential = cont.context[ProviderCredential]
            val permit = if (credential != null) credential.health else cont.context[CacheService]?.health
            val request = Runnable {
                if (!cont.isActive) return@Runnable
                val observation = permit?.begin()
                val reply = ReceivedStatus()
                var dispatched = false
                val outcome = runCatching {
                    if (cont.context[ProviderPlay]?.current?.invoke() == false ||
                        cont.context[TorrentInstallation]?.let { credential == null || !it.permits(credential.service) } == true ||
                        cont.context[AddonUsenetSelection]?.admitsCloud() == false ||
                        cont.context[ProviderSource]?.current?.invoke() == false ||
                        (credential != null && keys.credentialSnapshot(credential.service) != credential.snapshot))
                        throw DebridException.OwnerChanged
                    // A denied or cancelled worker must leave the one-use fallback available.
                    if (!cont.isActive) return@Runnable
                    beforeDispatch?.invoke()
                    dispatched = true
                    reply.block()
                }
                if (outcome.isFailure) runCatching { disconnect() }
                if (cont.isActive) observation?.finish(healthExchangeResult(dispatched, outcome.exceptionOrNull(), reply.health))
                cont.resumeWith(outcome)
            }
            if (credential == null) request.run()
            else if (!keys.authorizeAndIssue(credential.service, credential.snapshot.key, credential.snapshot.revision) {
                    Dispatchers.IO.dispatch(cont.context, request)
                }) {
                runCatching { disconnect() }
                cont.resumeWith(Result.failure(DebridException.OwnerChanged))
            }
        }

    private suspend fun getJson(urlString: String, bearer: String): JSONObject {
        val conn = open(urlString)
        conn.requestMethod = "GET"
        conn.setRequestProperty("Authorization", "Bearer $bearer")
        return sendCancellable(conn) { execute(conn) }
    }

    /** Provider mutations include AllDebrid's GET upload. Count network exchanges as well as calls:
     * redirects, route retries and HTTP follow-ups must never replay an ambiguous submission. */
    private suspend fun issueOnce(url: String, bearer: String? = null, payload: String? = null,
                                  type: String = "application/x-www-form-urlencoded", empty: Boolean = false,
                                  beforeDispatch: (() -> Unit)? = null): JSONObject {
        if (connection != null) {
            // Injected provider fixture. It is never part of the production transport.
            val conn = open(url)
            conn.requestMethod = if (payload == null) "GET" else "POST"
            if (bearer != null) conn.setRequestProperty("Authorization", "Bearer $bearer")
            val bytes = payload?.toByteArray()
            if (bytes != null) {
                conn.setRequestProperty("Content-Type", type)
                conn.doOutput = true
                conn.setFixedLengthStreamingMode(bytes.size)
            }
            return sendCancellable(conn::disconnect, beforeDispatch) {
                if (bytes != null) conn.outputStream.use { it.write(bytes) }
                if (!empty) execute(conn) else try {
                    requireSuccess(received(conn.responseCodeSafe())) { conn.getHeaderField("Retry-After") }
                    JSONObject()
                } finally { conn.disconnect() }
            }
        }
        val request = Request.Builder().url(url).tag(AtomicBoolean::class.java, AtomicBoolean())
        if (bearer != null) request.header("Authorization", "Bearer $bearer")
        if (payload != null) request.post(payload.toRequestBody(type.toMediaType()))
        val call = mutationClient.newCall(request.build())
        return sendCancellable(call::cancel, beforeDispatch) {
            try {
                call.execute().use { response ->
                    requireSuccess(received(response.code)) { response.header("Retry-After") }
                    if (empty) JSONObject() else JSONObject(
                        ProviderInventory.body(response.body.contentLength()) { response.body.byteStream() })
                }
            } catch (error: DebridException) {
                throw error
            } catch (error: Exception) {
                healthTransportFailure(error)?.let { health = it }
                throw DebridException.Provider("unconfirmed response")
            }
        }
    }

    private inline fun requireSuccess(code: Int, retryAfter: () -> String?) {
        if (code == 401 || code == 403) throw DebridException.InvalidKey
        if (code !in 200..299) {
            val delay = if (code == 429 || code == 503) ProviderCircuitBreaker.retryAfterMillis(retryAfter()) else null
            throw DebridException.Provider("HTTP $code", retryAfterMs = delay)
        }
    }

    private suspend fun postForm(urlString: String, bearer: String, fields: Map<String, String>) =
        issueOnce(urlString, bearer, formBody(fields))

    private suspend fun postFormNoBody(urlString: String, bearer: String, fields: Map<String, String>) =
        issueOnce(urlString, bearer, formBody(fields), empty = true)

    private suspend fun postMultipart(urlString: String, bearer: String, fields: Map<String, String>): JSONObject {
        val boundary = "vortx-${UUID.randomUUID()}"
        val body = StringBuilder()
        for ((k, v) in fields) {
            body.append("--").append(boundary).append("\r\n")
                .append("Content-Disposition: form-data; name=\"").append(k).append("\"\r\n\r\n")
                .append(v).append("\r\n")
        }
        body.append("--").append(boundary).append("--\r\n")
        return issueOnce(urlString, bearer, body.toString(), "multipart/form-data; boundary=$boundary")
    }

    private suspend fun getJsonQueryAuth(urlString: String): JSONObject {
        val conn = open(urlString)
        conn.requestMethod = "GET"
        return sendCancellable(conn) { execute(conn) }
    }

    private suspend fun postFormQueryAuth(urlString: String, fields: Map<String, String>) =
        issueOnce(urlString, payload = formBody(fields))

    /// Like [postFormQueryAuth] but with REPEATED form keys preserved (Premiumize `/cache/check` needs many
    /// `items[]=...`, which a `Map` would collapse). `apikey` rides the query. Mirrors the Apple `formItems`.
    private suspend fun postFormPairsQueryAuth(urlString: String, pairs: List<Pair<String, String>>): JSONObject {
        val conn = open(urlString)
        conn.requestMethod = "POST"
        conn.setRequestProperty("Content-Type", "application/x-www-form-urlencoded")
        conn.doOutput = true
        val body = pairs.joinToString("&") { "${enc(it.first)}=${enc(it.second)}" }
        return sendCancellable(conn) {
            conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            execute(conn)
        }
    }

    /// Decode only a bounded success response. The finally block closes failed connections too.
    private fun ReceivedStatus.execute(conn: HttpURLConnection): JSONObject {
        try {
            requireSuccess(received(conn.responseCodeSafe())) { conn.getHeaderField("Retry-After") }
            val text = ProviderInventory.body(conn.contentLengthLong) { conn.inputStream }
            return runCatching { JSONObject(text) }.getOrElse {
                throw DebridException.Provider("decode: ${it.message}")
            }
        } finally {
            conn.disconnect()
        }
    }

    /// A Bearer-auth GET whose 2xx body is a TOP-LEVEL JSON ARRAY (Real-Debrid `/torrents`), not an object.
    /// Same status-code mapping as [getJson]/[execute].
    private suspend fun getJsonArray(urlString: String, bearer: String): Pair<JSONArray, Int?> {
        val conn = open(urlString)
        conn.requestMethod = "GET"
        conn.setRequestProperty("Authorization", "Bearer $bearer")
        return sendCancellable(conn) { executeArray(conn) }
    }

    /// The array twin of [execute] uses the same response limit.
    private fun ReceivedStatus.executeArray(conn: HttpURLConnection): Pair<JSONArray, Int?> {
        try {
            val code = received(conn.responseCodeSafe())
            requireSuccess(code) { conn.getHeaderField("Retry-After") }
            val total = conn.getHeaderField("X-Total-Count")?.trim()?.toIntOrNull()
            if (code == 204) return JSONArray() to total
            val text = ProviderInventory.body(conn.contentLengthLong) { conn.inputStream }
            val rows = runCatching { JSONArray(text) }.getOrElse {
                throw DebridException.Provider("Invalid transfer list")
            }
            return rows to total
        } finally {
            conn.disconnect()
        }
    }

    private fun open(urlString: String): HttpURLConnection {
        val conn = connection?.invoke(urlString) ?: URI(urlString).toURL().openConnection() as HttpURLConnection
        conn.connectTimeout = CONNECT_TIMEOUT_MS
        conn.readTimeout = READ_TIMEOUT_MS
        conn.instanceFollowRedirects = false
        return conn
    }

    private fun HttpURLConnection.responseCodeSafe(): Int =
        try { responseCode } catch (io: IOException) { throw DebridException.Provider(io.message ?: "io", io) }

    private fun formBody(fields: Map<String, String>): String =
        fields.entries.joinToString("&") { "${enc(it.key)}=${enc(it.value)}" }

    private fun enc(value: String): String = URLEncoder.encode(value, "UTF-8")

    // ---- org.json null-safety helpers (org.json returns the string "null" from optString) ----

    private fun JSONObject.optStringOrNull(key: String): String? {
        if (!has(key) || isNull(key)) return null
        return optString(key).ifBlank { null }
    }

    private fun JSONObject.optIntOrNull(key: String): Int? =
        if (has(key) && !isNull(key)) optInt(key) else null

    private fun org.json.JSONArray.optStringOrNull(index: Int): String? {
        if (isNull(index)) return null
        return optString(index).ifBlank { null }
    }

    private companion object {
        val SAMPLE = Regex("""(?i)(?:(?<!\p{L})|(?<=[0-9][ipk]))sample(?:s|clip)?(?:[0-9]+[ipk]?)?(?:(?![\p{L}\p{N}])|(?=s[0-9]+e[0-9]))""")
        val ARCHIVE = Regex("""(?i)[.](?:zip|rar|7z|r[0-9]{2}|tar|gz|bz2|xz|tgz|iso)(?:[.][0-9]+)?$""")
        val mutationClient by lazy {
            OkHttpClient.Builder()
                .followRedirects(false)
                .followSslRedirects(false)
                .retryOnConnectionFailure(false)
                .connectTimeout(CONNECT_TIMEOUT_MS.toLong(), TimeUnit.MILLISECONDS)
                .readTimeout(READ_TIMEOUT_MS.toLong(), TimeUnit.MILLISECONDS)
                .callTimeout((CONNECT_TIMEOUT_MS + READ_TIMEOUT_MS).toLong(), TimeUnit.MILLISECONDS)
                .addNetworkInterceptor { chain ->
                    if (chain.request().tag(AtomicBoolean::class.java)?.compareAndSet(false, true) != true)
                        throw IOException("Provider request already issued")
                    chain.proceed(chain.request())
                }.build()
        }
        const val TAG = "DebridResolver"
        const val TORBOX_BASE = "https://api.torbox.app/v1/api/torrents"
        const val USENET_BASE = "https://api.torbox.app/v1/api/usenet"
        const val RD_BASE = "https://api.real-debrid.com/rest/1.0"
        const val AD_BASE = "https://api.alldebrid.com/v4"
        const val AD_AGENT = "vortx"
        const val PM_BASE = "https://www.premiumize.me/api"

        const val CONNECT_TIMEOUT_MS = 15_000
        const val READ_TIMEOUT_MS = 20_000

        // TorBox poll: up to 10 attempts, 3s apart (~30s streaming budget), matching the Apple resolver.
        const val POLL_ATTEMPTS = 10
        const val POLL_INTERVAL_MS = 3_000L

        // A viewer's TorBox usenet wait (TorBoxUsenetWait): looks a job may be missing from the list before the wait
        // gives up on it (about half a minute at the quick pace). Unanswered looks are ridden out by time instead
        // (TorBoxUsenetWait.Schedule.offlineGraceMs).
        const val MISSING_LOOKS_BEFORE_GIVING_UP = 10
        const val CREATE_REFUSED = "TorBox rejected the Usenet create request"
        const val JOB_FAILED = "TorBox Usenet job failed"
        const val JOB_MISSING = "TorBox Usenet job missing"

        // Real-Debrid poll: up to 12 attempts, 2s apart, matching the Apple resolver.
        const val RD_ATTEMPTS = 12
        const val RD_INTERVAL_MS = 2_000L

        // AllDebrid /magnet/status poll: up to 12 attempts, 3s apart, matching the Apple resolver.
        const val AD_ATTEMPTS = 12
        const val AD_INTERVAL_MS = 3_000L

        val RD_DEAD_STATUSES = setOf("magnet_error", "error", "virus", "dead")
        // Active-download statuses that trigger the not-cached fast-fail after one grace poll.
        val RD_ACTIVE_STATUSES = setOf("downloading", "queued", "compressing", "uploading")

        val VIDEO_EXTENSIONS = setOf(
            "mkv", "mp4", "avi", "mov", "ts", "m2ts", "webm", "wmv", "flv", "m4v",
        )
    }
}

internal suspend fun <T> ownerFencedRequest(
    ownerIsCurrent: () -> Boolean,
    request: suspend () -> T,
): T {
    if (!ownerIsCurrent()) throw DebridResolver.DebridException.OwnerChanged
    val result = request()
    if (!ownerIsCurrent()) throw DebridResolver.DebridException.OwnerChanged
    return result
}
