package com.vortx.android.debrid

import android.content.Context
import android.util.Log
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.AddonUsenetStore
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.AddonUsenetSelection
import com.vortx.android.usenet.UsenetLocalResolver
import com.vortx.android.usenet.NzbResult
import com.vortx.android.usenet.UsenetProviderCredentials
import com.vortx.android.usenet.UsenetProviderFallbackPolicy
import com.vortx.android.usenet.UsenetProviderRead
import com.vortx.android.usenet.UsenetProviderStore
import com.vortx.android.usenet.UsenetPlaybackProviders
import com.vortx.android.usenet.NativeNzbInputs
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.usenet.ProtectedNzbRuntime
import com.vortx.android.usenet.ProtectedNzbCommands
import com.vortx.android.usenet.NativeNzbRouting
import com.vortx.android.usenet.NativeNzbTransport
import com.vortx.android.usenet.NzbPlaybackLifetime
import com.vortx.android.usenet.UsenetFallbackCreates
import com.vortx.android.usenet.UsenetLoginBlock
import com.vortx.android.usenet.UsenetReleaseMemory
import com.vortx.android.engine.VortxServer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.withTimeoutOrNull

internal fun torrentResolveService(
    confirmedCachedService: DebridService?,
    configuredServices: List<DebridService>,
): DebridService? =
    if (confirmedCachedService != null) {
        confirmedCachedService.takeIf { it in configuredServices }
    } else {
        configuredServices.firstOrNull()
    }

/// Drives cache-check + playback resolution across the user's configured debrid providers. This is the
/// Kotlin port of the Apple `DebridCoordinator` (app/SourcesShared/DebridResolver.swift): the per-provider
/// resolve/cache-check legs live in [DebridResolver] (which dispatches by service); this layer adds the
/// cross-provider orchestration the parity map flagged as missing:
///
///  - cache-check FAN-OUT: query every configured provider CONCURRENTLY, then merge deterministically so
///    the ranker/assembly can prefer account-confirmed-cached sources ([cacheCheck]).
///  - MULTI-CANDIDATE FAILOVER: race the top cached candidates and return the first that mints a real link,
///    so a dead/false-cached pick never blocks a genuinely-cached one ([resolveFirstPlayable]).
///  - CWResume / reresolve: refresh an expired debrid link for a Continue-Watching resume within a 20-min
///    fresh window, re-resolving the SAME source rather than re-running source selection ([resumePlaybackURL]).
///  - usenet: the TorBox usenet resolve + cache-check path ([resolveUsenet] / [usenetCacheCheck]).
///
/// CONCURRENCY MODEL (this is the part that gets reviewed): every fan-out uses structured concurrency under a
/// [supervisorScope], so a failing leg NEVER cancels its siblings; every leg additionally catches its own
/// failure and yields a soft null/empty; and all provider IO runs on [Dispatchers.IO]. A provider error only
/// ever HIDES that provider (no confirmations / no link), it never crashes the caller. The whole layer is
/// fail-soft by construction, matching the Apple actor's async semantics.
///
/// STATELESS: unlike the Apple actor (which caches per-service resolver actors + hops to the main actor for a
/// key snapshot), this holds a single [DebridResolver] that dispatches by service and reads [DebridKeys]
/// synchronously (EncryptedSharedPreferences reads are cheap and thread-safe), so no warm/reload dance and no
/// actor isolation are needed. Callers (the source-list assembly wave, the CW resume path) construct one and
/// invoke its suspend methods from any dispatcher.
internal class DebridCoordinator(
    private val resolver: DebridResolver,
    private val keys: DebridKeys,
    private val appContext: android.content.Context? = null,
    private val usenetProviderStore: UsenetPlaybackProviders? = null,
    private val nativeUsenetEnabled: Boolean = true,
    nzbTransport: NativeNzbTransport? = null,
    private val protectedRuntime: ProtectedNzbRuntime? = VortxServer.protectedRuntime,
    private val usenetNowNanos: () -> Long = System::nanoTime,
    private val addonRoutes: AddonUsenetStore? = appContext?.let { AddonUsenetStore.instance(it) },
) {
    private val nativeNzbTransport by lazy { nzbTransport ?: NativeNzbTransport(serverBase = {
        val context = appContext ?: throw NativeNzbTransport.Unavailable()
        VortxServer.awaitStartIfNeeded(context)
    }, diskAllowance = { appContext?.let(com.vortx.android.usenet.UsenetDiskAllowance::current) }) }
    /// Convenience: build the resolver + key store from the app context (the assembly/play layer already
    /// owns a [DebridResolver]; prefer sharing that via the primary constructor when possible).
    constructor(context: Context) : this(
        DebridKeys(context.applicationContext).let { k -> DebridResolver(k) to k },
        context.applicationContext,
    )

    private constructor(
        pair: Pair<DebridResolver, DebridKeys>,
        context: Context?,
    ) : this(
        pair.first,
        pair.second,
        context,
        context?.let {
            UsenetProviderStore(it, pair.second::readDownloadOwner, pair.second::mutateCurrentUsenetOwner)
        },
    )

    private fun nativeResolver(credentials: UsenetProviderCredentials): UsenetLocalResolver {
        val context = appContext ?: throw IllegalStateException("usenet native resolve requires an app context")
        return UsenetLocalResolver(context, credentials)
    }

    /** A native result is admitted only after its authoritative loopback resource has successfully bound. */
    private data class ReadyNativeUsenet(val native: NzbResult, val url: String)

    // ------------------------------------------------------------------------------------------------
    // Value types
    // ------------------------------------------------------------------------------------------------

    /// The provenance of a natively-resolved debrid link: enough to regenerate a FRESH link straight from the
    /// provider (skipping the add step) when the minted URL has expired. Carried from the resolve site to the
    /// play-record so a Continue-Watching resume can [reresolve] the SAME source. [torrentId]/[fileId] are the
    /// provider ids checked against [infoHash] during renewal. A missing id cannot authorize a new job. A usenet ref carries an empty [infoHash] (no reresolve id: the url alone plays). Mirrors the
    /// Apple `DebridPlaybackRef`.
    data class DebridPlaybackRef(
        val url: String,
        val service: DebridService,
        val owner: DebridOwnerToken,
        val infoHash: String,
        val torrentId: Int?,
        val fileId: Int?,
        val fileIdx: Int?,
        val episode: DebridResolver.Episode? = null,
        /// True when [url] is a LOCAL file produced by the native NNTP provider (not a debrid HTTPS link).
        /// The player opens it directly as a local file; it carries no provider reresolve id.
        val isNativeFile: Boolean = false,
        /** Live native NNTP producer. This is intentionally non-persisted and must be closed on stale/drop. */
        val progressiveSession: AutoCloseable? = null,
        val credentialRevision: Long? = null,
        @Transient val localAdmission: (() -> Boolean)? = null,
    )

    /// A resolvable source the failover race operates on. The source-list assembly wave maps each ranked
    /// `CoreStream` into one of these (it owns `CoreStream`/ranking; this layer stays decoupled from them).
    /// A raw torrent carries [infoHash] (+ optional [magnet]/[trackers]); a usenet stream carries [nzbUrl]
    /// (+ optional [usenetKnownHash]/[fileMustInclude]); [hasDirectUrl] marks a stream that already has a
    /// direct/debrid link (skipped: nothing to resolve). Mirrors the `CoreStream` fields the Apple
    /// `resolveFirstPlayable` reads.
    ///
    /// [source] is the [StreamSource] this candidate was mapped from, carried so the label-authoritative gate
    /// in [resolveFirstPlayable] can rank a race winner's resolution via [StreamRanking.resolutionRank] and the
    /// caller can preserve the exact winner. [confirmedCachedService] binds a torrent candidate to the provider
    /// whose cache check proved its hash cached; it is null for unprobed torrents and TorBox-only usenet.
    data class DebridCandidate(
        val infoHash: String? = null,
        val magnet: String? = null,
        val trackers: List<String> = emptyList(),
        val nzbUrl: String? = null,
        val usenetKnownHash: String? = null,
        val fileMustInclude: String? = null,
        val fileIdx: Int? = null,
        val hasDirectUrl: Boolean = false,
        val source: StreamSource? = null,
        val confirmedCachedService: DebridService? = null,
        val nzbUrls: List<String> = emptyList(),
        val usenetServers: List<String> = emptyList(),
    ) {
        val usenetUrls: List<String> get() = (listOfNotNull(nzbUrl) + nzbUrls + source?.usenetUrls.orEmpty()).distinct()
        val orderedUsenetServers: List<String> get() = if (usenetServers.isNotEmpty()) usenetServers else source?.usenetServers.orEmpty()
        override fun toString(): String = "DebridCandidate(<transient source>)"
    }

    /// A cache-check hit: which provider has the hash cached, plus the cached file list. Mirrors the Apple
    /// `cacheCheck` return `(service, files)`.
    data class CacheHit(
        val service: DebridService,
        val files: List<DebridResolver.DebridFile>,
        val confirmed: Set<DebridService> = setOf(service),
    )

    /// The winning ([ref]) of a failover race PAIRED with the [candidate] it resolved from, so the caller can
    /// wire the engine / headers off the exact winning source. Mirrors the Apple `(ref, stream)`.
    data class PlayableWinner(val ref: DebridPlaybackRef, val candidate: DebridCandidate)

    /// The outcome of a Continue-Watching resume resolve: the [url] to hand the player, and whether it is
    /// AUTHORITATIVE ([refreshed] = a freshly minted link, OR a stored link still inside the fresh window) or
    /// a possibly-stale fallback ([refreshed] = false, so the caller keeps its stale-link failover priming).
    /// Mirrors the Apple `CWResume.resolvedURL` `(url, refreshed)`.
    data class ResumeResolution(val url: String, val refreshed: Boolean)

    // ------------------------------------------------------------------------------------------------
    // Gates
    // ------------------------------------------------------------------------------------------------

    /// True when any debrid provider is configured (a torrent resolve is possible). With no key every torrent
    /// path returns immediately with no network, byte-identical to pre-feature behaviour.
    val hasAnyResolver: Boolean get() = keys.hasAnyKey()

    /// True when a usenet resolve is possible: a TorBox key OR the user's own NNTP provider is configured.
    /// With neither, every usenet path is inert (fail-soft), mirroring Apple's availability gate.
    val hasUsenetResolver: Boolean
        get() {
            val owner = keys.ownerToken() ?: return false
            return keys.isConfigured(DebridService.TOR_BOX, owner) || usenetProviderStore?.isConfigured(owner) == true
        }

    // ------------------------------------------------------------------------------------------------
    // Cache-check (concurrent fan-out)
    // ------------------------------------------------------------------------------------------------

    /// Which provider has each of [hashes] cached (the first configured provider that reports it), with the
    /// files. Queries every configured provider CONCURRENTLY, then merges in a deterministic
    /// [DebridService.entries] priority order so the chosen provider for a hash is stable.
    ///
    /// Fail-soft: each per-provider probe already never throws (see [DebridResolver.checkCache]); the leg is
    /// additionally wrapped so even an unexpected throw hides only that provider and never cancels its
    /// siblings ([supervisorScope]). Real-Debrid contributes nothing (it removed its instant cache-check).
    /// Empty with no key. Mirrors the Apple `DebridCoordinator.cacheCheck` `withTaskGroup` + priority merge.
    internal suspend fun cacheCheck(
        hashes: TorrentProbeBatch,
        expectedOwner: DebridOwnerToken? = keys.ownerToken(),
    ): Map<String, CacheHit> {
        val owner = expectedOwner ?: return emptyMap()
        if (!keys.isCurrent(owner)) return emptyMap()
        val services = keys.configuredServices(owner)
        if (services.isEmpty() || hashes.isEmpty()) return emptyMap()

        val maps: Map<DebridService, Map<String, List<DebridResolver.DebridFile>>> = supervisorScope {
            val deferreds = services.map { service ->
                service to async(Dispatchers.IO) {
                    try {
                        val requested = hashes.hashes(service)
                        if (requested.isEmpty()) emptyMap() else withProviderSource(hashes::current, null) {
                            val permitted = requested.toHashSet()
                            resolver.checkCache(service, requested, owner).filterKeys { it in permitted }
                        }
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (error: Exception) {
                        emptyMap<String, List<DebridResolver.DebridFile>>()
                    }
                }
            }
            // await() is a suspend call, so collect in a plain loop (the supervisorScope block IS a suspend
            // context); a non-inline mapValues/associate lambda would not compile here.
            val collected = LinkedHashMap<DebridService, Map<String, List<DebridResolver.DebridFile>>>()
            for ((service, deferred) in deferreds) collected[service] = deferred.await()
            collected
        }

        val hits = mergeTorrentCacheHits(hashes.requested, maps)
        return hits.takeIf { keys.isCurrent(owner) && hashes.current() }.orEmpty()
    }

    /// Which of [nzbMd5s] the user's TorBox usenet account has cached (drives the usenet cache badge). The
    /// keys are the lowercased md5 identifiers, matching [DebridResolver.usenetIdentifier]. Empty with no
    /// TorBox key. Mirrors the Apple `usenetCacheCheck`.
    suspend fun usenetCacheCheck(nzbMd5s: List<String>): Set<String> {
        val owner = keys.ownerToken() ?: return emptySet()
        if (!keys.isConfigured(DebridService.TOR_BOX, owner) || nzbMd5s.isEmpty()) return emptySet()
        val map = resolver.usenetCheckCache(nzbMd5s, owner)
        return map.filterValues { it.isNotEmpty() }.keys
            .takeIf { keys.isCurrent(owner) }
            .orEmpty()
    }

    // ------------------------------------------------------------------------------------------------
    // Single-source resolve (throwing surface for the assembly/play layer)
    // ------------------------------------------------------------------------------------------------

    /// Resolve a torrent through the given (or first configured) provider, surfacing the provider ids for a
    /// later [reresolve]. Throws [DebridResolver.DebridException.NoKey] when nothing is configured, and any
    /// other [DebridResolver.DebridException] on a resolve failure. Mirrors the Apple `resolveWithIds`.
    suspend fun resolveWithIds(
        service: DebridService? = null,
        infoHash: String,
        magnet: String? = null,
        fileIdx: Int? = null,
        episode: DebridResolver.Episode? = null,
        trackers: List<String> = emptyList(),
    ): Pair<DebridResolver.ResolvedLink, DebridService> {
        val owner = keys.ownerToken() ?: throw DebridResolver.DebridException.NoKey
        val chosen = service ?: keys.configuredServices(owner).firstOrNull()
            ?: throw DebridResolver.DebridException.NoKey
        val link = resolver.resolveWithIds(
            chosen,
            infoHash,
            magnet,
            fileIdx,
            episode,
            trackers,
            owner,
        )
        if (!keys.isCurrent(owner)) throw DebridResolver.DebridException.OwnerChanged
        return link to chosen
    }

    /// Regenerate a fresh direct link for a previously-resolved file through the SAME provider, skipping the
    /// add step where the provider supports it. Used by [resumePlaybackURL]. Mirrors the Apple `reresolve`.
    suspend fun reresolve(
        service: DebridService,
        infoHash: String,
        torrentId: Int?,
        fileId: Int?,
        fileIdx: Int?,
        episode: DebridResolver.Episode?,
        expectedOwner: DebridOwnerToken,
        expectedCredentialRevision: Long?,
    ): String {
        val owner = expectedOwner
        if (!keys.isCurrent(owner)) throw DebridResolver.DebridException.OwnerChanged
        if (!keys.isConfigured(service, owner)) throw DebridResolver.DebridException.NoKey
        return resolver.reresolveLink(
            service,
            infoHash,
            torrentId,
            fileId,
            fileIdx,
            episode,
            owner,
            expectedCredentialRevision,
        )
            .also {
                if (!keys.isCurrent(owner)) throw DebridResolver.DebridException.OwnerChanged
            }
    }

    /// Resolve a usenet stream (nzb link) to a direct HTTPS URL via the TorBox usenet backend. Throws
    /// [DebridResolver.DebridException.NoKey] when no TorBox key is configured. Mirrors the Apple
    /// `resolveUsenet`.
    suspend fun resolveUsenet(
        nzbUrl: String,
        knownHash: String? = null,
        fileMustInclude: String? = null,
        fileIdx: Int? = null,
        episode: DebridResolver.Episode? = null,
    ): String {
        val owner = keys.ownerToken() ?: throw DebridResolver.DebridException.NoKey
        if (!keys.isConfigured(DebridService.TOR_BOX, owner)) {
            throw DebridResolver.DebridException.NoKey
        }
        val read = usenetProviderStore?.snapshot(owner)
        val current = { keys.isCurrent(owner) && (read == null || usenetProviderStore.isCurrent(owner, read.revision)) }
        return NativeNzbRouting.cloud(NativeNzbInputs.cloudOnly(read, emptyList()), current) { allowCreate ->
            resolver.resolveUsenet(nzbUrl, knownHash, fileMustInclude, fileIdx, episode, owner, allowCreate = allowCreate)
        }
            .also {
                if (!current()) {
                    throw DebridResolver.DebridException.OwnerChanged
                }
            }
    }

    // ------------------------------------------------------------------------------------------------
    // Bounded, fail-soft single-candidate resolve
    // ------------------------------------------------------------------------------------------------

    /// The single bridge from a raw torrent / usenet [candidate] to a debrid DIRECT link for playback,
    /// returning the full [DebridPlaybackRef] (url + provider + reresolve ids) so the play-record can persist
    /// enough to later refresh an expired link. FAIL-SOFT by construction: every non-success (no key, not a
    /// resolvable candidate, any provider error, a throw, or the [RESOLVE_TIMEOUT_MS] budget) returns null so
    /// the caller falls back to today's path.
    ///
    /// NO-KEY / CACHE GATE: with no resolver this returns null immediately (no network). When [confirmedCachedHashes]
    /// (or [confirmedUsenetURLs]) is non-null, a not-confirmed pick returns null with ZERO network so the
    /// caller falls straight through to the embedded path. A confirmed torrent must also carry the provider
    /// that supplied the hit, preventing a different first-configured provider from receiving the resolve.
    /// A null set keeps the pre-gate behaviour. Mirrors the Apple `resolvedPlaybackRef`.
    ///
    /// [permitsUsenetFallbackCreate] is true only for a source the viewer tapped. With their own providers
    /// saved, it alone lets the TorBox leg start its one download per account and NZB after those providers
    /// failed; automatic picks, the cached races below and next-episode preparation reuse an existing job.
    suspend fun resolvePlaybackRef(
        candidate: DebridCandidate,
        episode: DebridResolver.Episode? = null,
        confirmedCachedHashes: Set<String>? = null,
        confirmedUsenetURLs: Set<String>? = null,
        expectedOwner: DebridOwnerToken? = null,
        playbackIsCurrent: () -> Boolean = { true },
        playbackLifetimeIsCurrent: () -> Boolean = { true },
        /** A viewer waiting on TorBox for this tapped NZB, with live progress (TorBoxUsenetWaitBoard.begin). */
        usenetWait: TorBoxUsenetWait? = null,
        permitsUsenetFallbackCreate: Boolean = false,
    ): DebridPlaybackRef? = try {
        resolvePlaybackRefOnce(candidate, episode, confirmedCachedHashes, confirmedUsenetURLs, expectedOwner,
            playbackIsCurrent, playbackLifetimeIsCurrent, usenetWait, permitsUsenetFallbackCreate)
    } finally {
        // Every way out ends the wait, so no row keeps showing it: the viewer's own providers played it, TorBox was
        // never asked, the account changed or the play was cancelled. The board keeps a final word TorBox already gave.
        usenetWait?.onUpdate(TorBoxUsenetWait.Update.Ended)
    }

    private suspend fun resolvePlaybackRefOnce(
        candidate: DebridCandidate,
        episode: DebridResolver.Episode?,
        confirmedCachedHashes: Set<String>?,
        confirmedUsenetURLs: Set<String>?,
        expectedOwner: DebridOwnerToken?,
        playbackIsCurrent: () -> Boolean,
        playbackLifetimeIsCurrent: () -> Boolean,
        usenetWait: TorBoxUsenetWait?,
        permitsUsenetFallbackCreate: Boolean,
    ): DebridPlaybackRef? {
        val epoch = if (protectedRuntime != null) PlaybackOwnerEpoch.capture() else null
        val owner = expectedOwner ?: keys.ownerToken() ?: return null
        if (!keys.isCurrent(owner)) return null
        val slot = candidate.source?.takeIf { it.isUsenet }?.sourceInstallation?.usenetRouteSlot
        val selection = slot?.let { key ->
            kotlinx.coroutines.withContext(Dispatchers.IO) { addonRoutes?.capture(key) }
                ?: throw IllegalStateException("Could not read this add-on’s Usenet routes. Check Add-ons.")
        }
        val tapped = kotlinx.coroutines.currentCoroutineContext()[AddonUsenetSelection]
        if (tapped != null && (selection == null || tapped.slot != selection.slot ||
                !tapped.current() || tapped.routes != selection.routes)) {
            throw IllegalStateException("Usenet routes changed. Select the source again.")
        }
        val routes = selection?.routes ?: AddonUsenetRoutes()
        if (!routes.addon && !routes.saved && !routes.permitsCloudNzb)
            throw IllegalStateException("Usenet routes are off for this add-on. Change them in Add-ons.")
        if ((nativeUsenetEnabled || protectedRuntime != null) && !candidate.hasDirectUrl && candidate.usenetUrls.isNotEmpty()) {
            // This branch is exclusive: native mode never falls through to Kotlin NntpClient/ProgressiveSession.
            // Bind both cache reads and the optional fallback to the account selected before local work.
            val torBoxRevision = if (routes.permitsCloudNzb) keys.credentialSnapshot(DebridService.TOR_BOX)
                .takeIf { it.owner == owner && it.key.isNotBlank() && it.revision >= 0 }?.revision else null
            val providerRead = usenetProviderStore?.snapshot(owner)
            val providerRevision = when (providerRead) {
                is UsenetProviderRead.Available -> providerRead.revision
                is UsenetProviderRead.Missing -> providerRead.revision
                is UsenetProviderRead.UnavailableOrCorrupt -> providerRead.revision
                null -> null
            }
            val credentialsCurrent = {
                selection?.current?.invoke() != false && keys.isCurrent(owner) &&
                    (providerRevision == null || usenetProviderStore?.isCurrent(owner, providerRevision) == true)
            }
            val pinned = java.util.concurrent.atomic.AtomicReference<ProtectedNzbRuntime.Session?>()
            val current = { playbackIsCurrent() && playbackLifetimeIsCurrent() && credentialsCurrent() &&
                (protectedRuntime == null || (epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) &&
                    pinned.get()?.valid() != false)) }
            val retained = (playbackLifetimeIsCurrent as? NzbPlaybackLifetime)?.retained
            val playbackCurrent = NzbPlaybackLifetime({ playbackLifetimeIsCurrent() && credentialsCurrent() }) {
                retained?.invoke() == true && credentialsCurrent()
            }
            // What each own-provider attempt heard about the release, for this device's release memory.
            val releaseMemory = UsenetReleaseMemory.installed()
            val memoryGeneration = releaseMemory?.engineGeneration
            val releaseAttempts = UsenetReleaseMemory.Attempts()
            // Filter whole routes before any provider gets a request, including pattern retries and
            // the saved array's backup servers. A skipped array cannot imply cloud-only authority.
            val addon = if (routes.addon) candidate.orderedUsenetServers else emptyList()
            val rows = if (routes.saved) (providerRead as? UsenetProviderRead.Available)?.servers?.servers.orEmpty()
                else emptyList()
            val allLocalRoutes = (routes.addon || candidate.orderedUsenetServers.isEmpty()) &&
                (routes.saved || (providerRead != null && NativeNzbInputs.cloudOnly(providerRead, emptyList())))
            val restricted = protectedRuntime?.let { NativeNzbInputs.RestrictedSaved.from(rows) }
            val saved = restricted?.servers ?: NativeNzbInputs.saved(rows)
            val loginBlock = if (routes.saved) NativeNzbInputs.savedLoginBlock(providerRead) else null
            val fullSet = allLocalRoutes && loginBlock == null && NativeNzbInputs.eligibleServers(addon) == addon &&
                NativeNzbInputs.eligibleServers(saved) == saved &&
                candidate.source?.usenetServers.orEmpty().let { it.isEmpty() || it == addon }
            val hearRelease: (NativeNzbTransport.ReleaseReport) -> Unit = { report ->
                if (protectedRuntime == null || current()) releaseAttempts.heard(report)
            }
            fun remember(opened: Boolean) {
                if (releaseMemory == null || memoryGeneration == null || !current()) return
                if (!opened && (!fullSet || releaseAttempts.reports.size != listOf(addon, saved).count { it.isNotEmpty() })) return
                if (protectedRuntime == null) releaseMemory.rememberCurrent(
                    UsenetReleaseMemory.ownerOf((owner.scope as? DebridOwnerScope.Account)?.id), memoryGeneration,
                    candidate.usenetUrls, releaseAttempts.reports, opened)
                else pinned.get()?.takeIf { current() && it.admitted() }?.let {
                    releaseMemory.rememberProtected(it, memoryGeneration, candidate.usenetUrls, releaseAttempts.reports, opened)
                }
            }
            var fallbackClaim: UsenetFallbackCreates.Claim? = null
            val routed = try {
                NativeNzbRouting.resolve(
                    mirrors = candidate.usenetUrls,
                    addonServers = addon,
                    savedServers = saved,
                    savedLoginBlock = loginBlock,
                    confirmedCached = confirmedUsenetURLs,
                    torBoxConfigured = torBoxRevision != null,
                    allLocalRoutes = allLocalRoutes,
                    timeoutMs = usenetRouteTimeoutMs(usenetWait),
                    isCurrent = current,
                    protectedLocal = protectedRuntime != null,
                    local = { urls, providers ->
                        val budget = NativeNzbRouting.LocalBudget(nowNanos = usenetNowNanos)
                        releaseAttempts.begin()
                        val route = this
                        val strict = NativeNzbTransport.Selection(candidate.fileIdx, candidate.fileMustInclude, episode?.season, episode?.episode)
                        budget.select(strict, protectedRuntime != null, hearRelease) { file, remaining, report ->
                            if (protectedRuntime == null) return@select nativeNzbTransport.create(urls, providers,
                                timeoutMs = remaining, selection = file, playbackIsCurrent = playbackCurrent,
                                onRelease = report, isCurrent = current)
                            val session = pinned.get() ?: withTimeoutOrNull(remaining) { protectedRuntime.await() }
                                ?: throw NativeNzbRouting.ControlUnavailable()
                            val proof = session.authority
                            if (proof.epoch !== epoch || proof.account != owner ||
                                (providerRevision != null && providerRevision != proof.revision) || !current())
                                throw NativeNzbRouting.ControlUnavailable()
                            pinned.set(session)
                            session.create(route, urls, providers, file, playbackCurrent, report, current,
                                timeoutMs = budget.remainingMs(), budget = budget,
                                restricted = restricted.takeIf { route == ProtectedNzbCommands.Route.SAVED }, completeSet = fullSet)
                        }
                    },
                    torBox = { url, allowCreate ->
                        try {
                            resolver.resolveUsenet(url, candidate.usenetKnownHash, candidate.fileMustInclude, candidate.fileIdx,
                                episode, owner, allowCreate = allowCreate, wait = usenetWait, addonSelection = selection,
                                expectedRevision = torBoxRevision, fallbackClaim = fallbackClaim)
                        } catch (notCached: DebridResolver.DebridException.NotCached) {
                            // No TorBox job and none may start: the route reports the own providers' failure instead.
                            if (allowCreate) throw notCached else null
                        }
                    },
                    claimFallbackCreate = { url ->
                        if (fullSet && permitsUsenetFallbackCreate) {
                            val credential = keys.credentialSnapshot(DebridService.TOR_BOX)
                            if (credential.owner != owner || credential.revision != torBoxRevision || !current())
                                throw DebridResolver.DebridException.OwnerChanged
                            fallbackClaim = UsenetFallbackCreates.claim(credential, candidate.usenetKnownHash?.lowercase() ?: url)
                        }
                        fallbackClaim != null
                    },
                    releaseFallbackCreate = { fallbackClaim?.release() },
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (failure: Exception) {
                remember(opened = false)
                throw failure
            }
            try {
                remember(opened = routed?.isLocal == true)
                val result = routed ?: return null
                if (!current()) throw CancellationException("Usenet playback owner changed")
                kotlinx.coroutines.currentCoroutineContext().ensureActive()
                // The strict create keeps its index. A pattern-only retry or cloud route cannot prove it.
                if (result.isLocal && result.selectedFileIdx != null && memoryGeneration != null &&
                    result.localAdmission?.invoke() != false) {
                    releaseMemory?.admitFirstFrame(result.url, candidate.usenetUrls, result.selectedFileIdx, memoryGeneration)
                }
                return DebridPlaybackRef(result.url, DebridService.TOR_BOX, owner, "", null, null,
                    candidate.fileIdx, episode, isNativeFile = result.isLocal, progressiveSession = result.lease,
                    localAdmission = if (selection == null) result.localAdmission else {
                        { selection.current() && result.localAdmission?.invoke() != false }
                    })
            } catch (failure: Throwable) {
                routed?.lease?.close()
                throw failure
            }
        }
        // USENET first: saved native NNTP accounts are attempted in their explicit priority order, and only
        // after each has proven a usable progressive prefix do we return a local URL. TorBox cloud remains a
        // final fallback; a bare configured account never becomes a fake cache hit or a blank local URL.
        if (!candidate.hasDirectUrl && !candidate.nzbUrl.isNullOrBlank()) {
            var nativeFailure: Throwable? = null
            val providerStore = usenetProviderStore
            val providerRead = providerStore?.snapshot(owner)
            val current = {
                selection?.current?.invoke() != false && playbackIsCurrent() && playbackLifetimeIsCurrent() && keys.isCurrent(owner) &&
                    (providerRead == null || providerStore.isCurrent(owner, providerRead.revision))
            }
            val loginBlock = (if (routes.saved) NativeNzbInputs.savedLoginBlock(providerRead) else null)
                ?: UsenetLoginBlock.TLS_REQUIRED.takeIf {
                    routes.addon && NativeNzbInputs.hasPlainLogin(candidate.orderedUsenetServers)
                }
            val cloudAllowed = routes.permitsCloudNzb && (confirmedUsenetURLs == null || candidate.nzbUrl in confirmedUsenetURLs)
            if (routes.saved && providerStore != null && providerRead is UsenetProviderRead.Available) {
                try {
                    val result = UsenetProviderFallbackPolicy.firstReady(
                        servers = providerRead.servers.servers,
                        stillCurrent = current,
                        discard = { ready -> ready.native.cancel() },
                    ) { server ->
                        val native = nativeResolver(server.credentials).resolve(
                            nzbUrl = candidate.nzbUrl,
                            fileMustInclude = candidate.fileMustInclude,
                            fileIdx = candidate.fileIdx,
                            episode = episode,
                        )
                        try {
                            // Register while this provider attempt still owns the producer. A bind failure must
                            // close it and let firstReady advance to the next saved NNTP server.
                            val url = native.url
                            if (!current()) {
                                throw CancellationException("Usenet owner or configuration changed")
                            }
                            ReadyNativeUsenet(native, url)
                        } catch (error: Throwable) {
                            native.cancel()
                            throw error
                        }
                    }
                    if (!current()) {
                        result.native.cancel()
                        throw CancellationException("Usenet owner or configuration changed")
                    }
                    return DebridPlaybackRef(
                        url = result.url,
                        service = DebridService.TOR_BOX,
                        owner = owner,
                        infoHash = "",
                        torrentId = null,
                        fileId = null,
                        fileIdx = candidate.fileIdx,
                        episode = episode,
                        isNativeFile = true,
                        progressiveSession = result.native.progressiveSession,
                        localAdmission = selection?.current,
                    )
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (error: Throwable) {
                    nativeFailure = error
                }
            }

            // TorBox links are expected to mint quickly. It is intentionally last: every enabled saved NNTP
            // account got the same NZB/file/episode selection first, and failed sessions have been closed.
            var torBoxFailure: Throwable? = null
            if (cloudAllowed && keys.isConfigured(DebridService.TOR_BOX, owner)) {
                val torBoxResult = try {
                    withTimeoutOrNull(RESOLVE_TIMEOUT_MS) {
                        val cloudOnly = NativeNzbInputs.cloudOnly(providerRead, candidate.orderedUsenetServers)
                        val url = NativeNzbRouting.cloud(cloudOnly, current) { allowCreate ->
                            resolver.resolveUsenet(candidate.nzbUrl, candidate.usenetKnownHash, candidate.fileMustInclude,
                                candidate.fileIdx, episode, owner, allowCreate = allowCreate, addonSelection = selection)
                        }
                        if (!current()) return@withTimeoutOrNull null
                        DebridPlaybackRef(
                            url = url, service = DebridService.TOR_BOX, owner = owner, infoHash = "",
                            torrentId = null, fileId = null, fileIdx = candidate.fileIdx, episode = episode,
                            localAdmission = selection?.current,
                        )
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (error: Exception) {
                    torBoxFailure = error
                    null
                }
                if (torBoxResult != null) return torBoxResult
                if (torBoxFailure == null) torBoxFailure = DebridResolver.DebridException.NotReady
            }
            if (loginBlock != null && (torBoxFailure == null || torBoxFailure === DebridResolver.DebridException.NotCached)) {
                throw NativeNzbTransport.Unavailable(loginBlock.reason)
            }
            if (nativeFailure != null && torBoxFailure == null && (!routes.permitsCloudNzb || !keys.isConfigured(DebridService.TOR_BOX, owner))) {
                throw nativeFailure
            }
            torBoxFailure?.let { throw it }
            return null
        }

        // Raw torrent only: a candidate WITH a direct url is already playable; one with neither url nor
        // infoHash isn't ours to resolve. Branch out before any provider work.
        if (candidate.hasDirectUrl) return null
        val hash = candidate.infoHash?.trim()?.lowercase()?.takeIf { it.isNotEmpty() } ?: return null
        if (confirmedCachedHashes != null && hash !in confirmedCachedHashes) return null
        if (confirmedCachedHashes != null && candidate.confirmedCachedService == null) return null
        val service = torrentResolveService(
            candidate.confirmedCachedService,
            keys.configuredServices(owner).filter { candidate.source?.permitsDebrid(it) != false },
        ) ?: return null
        val magnet = candidate.magnet?.takeIf { it.isNotBlank() } ?: resolver.magnet(hash, candidate.trackers)

        return withTimeoutOrNull(RESOLVE_TIMEOUT_MS) {
            try {
                val link = withTorrentInstallation(candidate.source) {
                    resolver.resolveWithIds(
                        service,
                        hash,
                        magnet,
                        candidate.fileIdx,
                        episode,
                        candidate.trackers,
                        owner,
                    )
                }
                if (!keys.isCurrent(owner)) return@withTimeoutOrNull null
                DebridPlaybackRef(
                    url = link.url,
                    service = service,
                    owner = owner,
                    infoHash = hash,
                    torrentId = link.torrentId,
                    fileId = link.fileId,
                    credentialRevision = link.credentialRevision,
                    fileIdx = candidate.fileIdx,
                    episode = episode,
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                null
            }
        }
    }

    // ------------------------------------------------------------------------------------------------
    // Multi-candidate failover (parallel cached-source race)
    // ------------------------------------------------------------------------------------------------

    /// PARALLEL cached-source race: resolve up to [max] account-confirmed-cached [candidates] CONCURRENTLY (in
    /// the caller's rank order) and return the FIRST that mints a real link, cancelling the losers. This is the
    /// multi-candidate failover: the best source is tried, but a dead / false-cached / evicted pick simply
    /// yields null and a sibling wins instead of the user tapping dead rows one by one.
    ///
    /// A candidate is raced when it is a raw torrent whose lowercased infoHash is in [cachedHashes], OR a
    /// usenet stream whose nzb link is in [cachedUsenetURLs] (the same account-confirmed sets the source list
    /// badges); a candidate already carrying a direct url is skipped. Nothing not confirmed cached is raced,
    /// so we never kick off an uncached add-then-download.
    ///
    /// CONCURRENCY: each leg runs on [Dispatchers.IO] under a [supervisorScope], so a leg that FAILS (returns
    /// null, or even throws) NEVER cancels its siblings; each leg additionally catches its own failure and
    /// yields null. Results arrive on an unbounded [Channel] and are drained in COMPLETION order; the first
    /// non-null winner wins and the remaining in-flight legs are cancelled (their poll loops honor
    /// cancellation and stop promptly). FAIL-SOFT: returns null when nothing is confirmed-cached to race or
    /// every leg fails, so the caller falls back to today's single-resolve / local-engine path (byte-identical
    /// with no key: this returns before any await). Mirrors the Apple `resolveFirstPlayable`.
    ///
    /// LABEL-AUTHORITATIVE GATE ([labeledBest]): the "Watch Now" button label is composed from the labeled
    /// best source, so the played source must not be a LOWER resolution than that promise. We can only hold
    /// the promise when the labeled best is itself guaranteed to resolve, i.e. it is confirmed-cached (a raw
    /// torrent whose hash is in [cachedHashes], a usenet nzb in [cachedUsenetURLs], or a url-bearing
    /// direct/debrid row). In that case we REFUSE any race winner whose resolution ([StreamRanking.resolutionRank]
    /// of the candidate's [DebridCandidate.source]) is below the label, and return null so the caller
    /// single-resolves the labeled best instead. When the labeled best is NOT confirmed-cached (a false add-on
    /// cached tag that would time out serially), the gate is inert and the completion-order race stays exactly
    /// as before so the user still reaches a real cached source fast. With no [labeledBest] (or a candidate
    /// carrying no [DebridCandidate.source]) the gate accepts anything. Mirrors the Apple
    /// `resolveFirstPlayable` gate (app/SourcesShared/DebridResolver.swift ~1360-1419).
    suspend fun resolveFirstPlayable(
        candidates: List<DebridCandidate>,
        episode: DebridResolver.Episode? = null,
        cachedHashes: Set<String>,
        cachedUsenetURLs: Set<String> = emptySet(),
        max: Int = 4,
        labeledBest: StreamSource? = null,
        expectedOwner: DebridOwnerToken? = keys.ownerToken(),
    ): PlayableWinner? {
        val owner = expectedOwner ?: return null
        if (!keys.isCurrent(owner)) return null
        // No-key / nothing-to-race guarantee: return before any provider contact so the caller's fallback runs.
        if (keys.configuredServices(owner).isEmpty()) return null
        if (cachedHashes.isEmpty() && cachedUsenetURLs.isEmpty()) return null

        // Keep only the confirmed-cached, resolvable candidates, in the caller's rank order.
        val cached = candidates.filter { c ->
            if (c.hasDirectUrl) return@filter false
            val h = c.infoHash?.trim()?.lowercase()
            if (!h.isNullOrEmpty() && h in cachedHashes) return@filter true
            if (c.usenetUrls.any { it in cachedUsenetURLs }) return@filter true
            false
        }
        if (cached.isEmpty()) return null

        // Bound concurrency to [1, 4] so a group never hammers the provider; losers are cancelled on the first win.
        val cap = max.coerceIn(1, 4)
        val racing = cached.take(cap)

        // LABEL-AUTHORITATIVE GATE. The label's resolution rank, and whether the label is a source we can
        // actually deliver (confirmed-cached) so a lower-quality substitute would break the promise. A winner
        // is acceptable unless the label is a confirmed-cached HIGHER resolution than it. Equal-or-higher
        // winners always pass, so a same-tier faster leg still wins the race.
        val bestRank: Int? = labeledBest?.let { StreamRanking.resolutionRank(it) }
        val bestConfirmedCached: Boolean = labeledBest?.let { best ->
            if (best.url != null) return@let true // direct / debrid link resolves without an add-then-download
            val h = best.infoHash?.trim()?.lowercase()
            if (!h.isNullOrEmpty() && h in cachedHashes) return@let true
            if (best.usenetUrls.any { it in cachedUsenetURLs }) return@let true
            false
        } ?: false
        fun acceptable(candidate: DebridCandidate): Boolean {
            if (!bestConfirmedCached || bestRank == null) return true
            val src = candidate.source ?: return true // no source to rank: never refuse
            return StreamRanking.resolutionRank(src) >= bestRank
        }
        fun discard(ref: DebridPlaybackRef?) { runCatching { ref?.progressiveSession?.close() } }

        // A single confirmed-cached candidate is just the existing single resolve (no group overhead). Still
        // honour the gate: a lone winner below a confirmed-cached label is refused so the caller resolves the
        // labeled best instead.
        if (racing.size == 1) {
            if (!acceptable(racing[0])) return null
            val ref = resolvePlaybackRef(
                racing[0],
                episode,
                cachedHashes,
                cachedUsenetURLs,
                owner,
            ) ?: return null
            return if (keys.isCurrent(owner)) PlayableWinner(ref, racing[0]) else null.also { discard(ref) }
        }

        return supervisorScope {
            // Unbounded so a leg's send never suspends and a losing leg is never blocked; results are drained
            // in completion order below.
            val results = Channel<PlayableWinner?>(Channel.UNLIMITED)
            val legs = racing.map { candidate ->
                launch(Dispatchers.IO) {
                    var result: PlayableWinner? = null
                    try {
                        result = resolvePlaybackRef(
                            candidate,
                            episode,
                            cachedHashes,
                            cachedUsenetURLs,
                            owner,
                        )
                            ?.let { PlayableWinner(it, candidate) }
                    } catch (cancel: CancellationException) {
                        throw cancel   // real cancellation: propagate (the finally still emits its sentinel)
                    } catch (error: Exception) {
                        // provider failure already collapses to null inside resolvePlaybackRef; belt-and-suspenders
                    } finally {
                        // EXACTLY ONE emit per leg on EVERY exit path (success, Exception, a bare Error, or
                        // cancellation), so the fixed-count drain below can never block on a leg that died
                        // without reporting. trySend is non-suspending and safe during cancellation.
                        if (results.trySend(result).isFailure) discard(result?.ref)
                    }
                }
            }

            try {
            // First leg to produce a real ref that PASSES the label-authoritative gate wins; a leg that
            // fails/fast-fails sends null, and a leg that resolves but is a lower resolution than a
            // confirmed-cached label is skipped (never a silent lower-quality substitute). We keep draining
            // until an acceptable ref appears or every leg has reported. When every resolved leg is below a
            // confirmed-cached label the winner stays null and the caller single-resolves the labeled best.
            var winner: PlayableWinner? = null
            for (i in racing.indices) {
                val result = results.receive()
                if (result != null && acceptable(result.candidate)) {
                    winner = result
                    break
                }
                discard(result?.ref)
            }
            if (!keys.isCurrent(owner)) { discard(winner?.ref); null } else winner
            } finally {
                // This also runs when the caller cancels while suspended in receive(). Close first so a
                // child finally cannot enqueue a detached ref, then cancel and drain every already-buffered ref.
                results.close()
                legs.forEach { it.cancel() }
                while (!results.isEmpty) discard(results.tryReceive().getOrNull()?.ref)
            }
        }
    }

    // ------------------------------------------------------------------------------------------------
    // Continue-Watching exact-source resume (CWResume)
    // ------------------------------------------------------------------------------------------------

    /// Resolve the EXACT stored source of a Continue-Watching item to a playable URL, mirroring the Apple
    /// `CWResume.resolvedURL`. Owner requirement: resume plays THAT source (the one the user chose), not a
    /// re-run of source selection across all add-ons.
    ///
    ///  - No debrid provenance ([ref] null or its [DebridPlaybackRef.infoHash] empty, i.e. a plain-direct /
    ///    torrent / usenet entry with no reresolve id): return [storedUrl] unchanged, `refreshed = false`.
    ///  - INSTANT RESUME: a debrid link minted within [FRESH_LINK_WINDOW_MS] is almost certainly still valid,
    ///    so hand [storedUrl] straight back with `refreshed = true` (no reresolve round-trip). This keeps the
    ///    "quick pause then resume" case instant.
    ///  - Older than the window (or no mint timestamp): mint a FRESH link for the SAME file through the SAME
    ///    provider via [reresolve] only when the current account and transfer can verify its identity.
    ///  - If it cannot be verified, return no link. Renewal never authorizes a new transfer.
    ///
    /// [linkSavedAtMillis] is the epoch-millis the stored link was minted (null when unknown). Never throws
    /// (except on real cancellation).
    suspend fun resumePlaybackURL(
        ref: DebridPlaybackRef?,
        storedUrl: String?,
        linkSavedAtMillis: Long?,
    ): ResumeResolution {
        // No debrid provenance: the stored link is all we have. (Usenet refs carry an empty infoHash, so they
        // also take this path: usenet has no reresolve id, exactly as on Apple.)
        if (ref == null) {
            return ResumeResolution(storedUrl.orEmpty(), refreshed = false)
        }
        // A direct link minted for a different account generation is never replayed, even inside the fresh
        // window. This catches A -> signed out -> A as well as A -> B because generation is mutation-based.
        if (!keys.isCurrent(ref.owner) || (ref.credentialRevision != null &&
                keys.currentCredentialRevision() != ref.credentialRevision)) {
            return ResumeResolution("", refreshed = false)
        }
        if (ref.infoHash.isEmpty()) {
            return if (keys.isCurrent(ref.owner) && ref.localAdmission?.invoke() != false) {
                ResumeResolution(storedUrl.orEmpty(), refreshed = false)
            } else {
                ResumeResolution("", refreshed = false)
            }
        }
        // INSTANT RESUME: still inside the fresh window -> replay the stored link directly (fresh-window check
        // is independent of whether the key is still configured, matching Apple's ordering).
        if (!storedUrl.isNullOrEmpty() && linkSavedAtMillis != null) {
            val age = System.currentTimeMillis() - linkSavedAtMillis
            if (age in 0 until FRESH_LINK_WINDOW_MS) {
                return if (keys.isCurrent(ref.owner)) {
                    ResumeResolution(storedUrl, refreshed = true)
                } else {
                    ResumeResolution("", refreshed = false)
                }
            }
        }
        if (!keys.isConfigured(ref.service, ref.owner) || ref.credentialRevision == null) {
            return ResumeResolution("", refreshed = false)
        }
        // Older than the window (or no mint timestamp): mint a FRESH link for the SAME file, SAME provider.
        val fresh = try {
            reresolve(
                ref.service,
                ref.infoHash,
                ref.torrentId,
                ref.fileId,
                ref.fileIdx,
                ref.episode,
                ref.owner,
                ref.credentialRevision,
            )
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (error: Exception) {
            Log.d(TAG, "CW resume reresolve failed for ${ref.service.displayName}: ${error.message}")
            null
        }
        if (!keys.isCurrent(ref.owner) || keys.currentCredentialRevision() != ref.credentialRevision)
            return ResumeResolution("", refreshed = false)
        return ResumeResolution(fresh.orEmpty(), refreshed = fresh != null)
    }

    // ------------------------------------------------------------------------------------------------
    // Browsable debrid cloud library (aggregate)
    // ------------------------------------------------------------------------------------------------

    /// Every configured provider's cloud library, keyed by service, queried CONCURRENTLY (the resolver legs
    /// run on [Dispatchers.IO] under a [supervisorScope]). FAIL-SOFT: with no key the map is empty; a provider
    /// that errors or is empty simply does not appear (its per-provider catch collapses to no entry), so the
    /// browse UI hides that section rather than erroring. Mirrors the Apple `DebridCoordinator.cloudLibrary`.
    suspend fun cloudLibrary(
        expectedOwner: DebridOwnerToken? = keys.ownerToken(),
    ): Map<DebridService, List<DebridResolver.DebridLibraryItem>> {
        val owner = expectedOwner ?: return emptyMap()
        if (!keys.isCurrent(owner)) return emptyMap()
        val services = keys.configuredServices(owner)
        if (services.isEmpty()) return emptyMap()
        val collected: Map<DebridService, List<DebridResolver.DebridLibraryItem>> = supervisorScope {
            val deferreds = services.map { service ->
                service to async(Dispatchers.IO) {
                    try {
                        resolver.listCloudLibrary(service, owner)
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (error: Exception) {
                        emptyList()
                    }
                }
            }
            // await() is a suspend call, so collect in a plain loop (the supervisorScope block IS a suspend
            // context), matching the [cacheCheck] fan-out above; keep only providers that returned items.
            val out = LinkedHashMap<DebridService, List<DebridResolver.DebridLibraryItem>>()
            for ((service, deferred) in deferreds) {
                val items = deferred.await()
                if (items.isNotEmpty()) out[service] = items
            }
            out
        }
        return collected.takeIf { keys.isCurrent(owner) }.orEmpty()
    }

    /// Resolve a chosen library item to a direct, streamable URL through its own provider's resolve leg.
    /// Throws [DebridResolver.DebridException.NoKey] when that provider is no longer configured; other
    /// [DebridResolver.DebridException]s when the file is gone. Mirrors the Apple `resolveLibraryItem`.
    suspend fun resolveLibraryItem(
        item: DebridResolver.DebridLibraryItem,
        expectedOwner: DebridOwnerToken? = null,
    ): String {
        val owner = expectedOwner ?: keys.ownerToken() ?: throw DebridResolver.DebridException.NoKey
        if (!keys.isCurrent(owner)) throw DebridResolver.DebridException.OwnerChanged
        if (!keys.isConfigured(item.service, owner)) throw DebridResolver.DebridException.NoKey
        return resolver.resolveLibraryItem(item, owner).also {
            // Revalidate after returning from IO, before a caller can mount the direct URL.
            val current = keys.credentialSnapshot(item.service)
            if (current.owner != owner || current.revision != item.credentialRevision || current.key.isEmpty())
                throw DebridResolver.DebridException.OwnerChanged
        }
    }

    private companion object {
        const val TAG = "DebridCoordinator"

        /// Streaming-settle ceiling for one in-line resolve. A confirmed-cached source resolves in ~1 round
        /// trip, so 5s covers it while bounding a stall (flaky provider, hung network) so the play action
        /// never hangs. On timeout the resolve is cancelled and the caller falls soft. Mirrors the Apple
        /// `DebridCoordinator.resolveTimeout` (5s).
        const val RESOLVE_TIMEOUT_MS = 5_000L

        /// How recently a stored debrid link must have been minted for a resume to replay it instantly without
        /// a reresolve round-trip. Debrid direct links live for hours; a conservative 20 minutes keeps the
        /// "quick pause then resume" case instant while anything older takes the reliable reresolve path.
        /// Mirrors the Apple `CWResume.freshLinkWindow` (20 * 60 s).
        const val FRESH_LINK_WINDOW_MS = 20L * 60L * 1_000L
    }
}

/**
 * The usenet route's whole budget: own providers and TorBox's bounded check, plus a viewer's TorBox wait when one
 * was passed, so the route never cuts a wait short of its own limit.
 */
internal fun usenetRouteTimeoutMs(wait: TorBoxUsenetWait?): Long =
    NativeNzbRouting.DEFAULT_TIMEOUT_MS + (wait?.limitMs ?: 0L)
