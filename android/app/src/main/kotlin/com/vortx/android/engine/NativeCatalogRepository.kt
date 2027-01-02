package com.vortx.android.engine

import com.vortx.android.iptv.liveAliases
import com.vortx.android.iptv.liveEvidence
import com.vortx.android.iptv.liveTitleEvidence
import com.vortx.android.home.HomeWatchHistory
import com.vortx.android.home.HomeWatchOptions
import com.vortx.android.home.HomeCatalogueSource
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.iptv.LiveGroupPublication
import com.vortx.android.iptv.LivePublicationAccess
import com.vortx.android.iptv.LiveLockRules
import com.vortx.android.iptv.LiveLockStore
import com.vortx.android.iptv.LiveStationSelection
import com.vortx.android.iptv.acceptsVodDetail
import com.vortx.android.iptv.acceptsVodMetadata
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveGuidePolicy
import com.vortx.android.iptv.LiveGuideProgramme
import com.vortx.android.iptv.LiveProgrammeAccess
import com.vortx.android.iptv.LiveRecordRights
import com.vortx.android.mediaserver.JellyfinProgress
import com.vortx.android.mediaserver.JellyfinWatchMark
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.mediaserver.MediaServerOriginal
import com.vortx.android.mediaserver.MediaServerSelection
import com.vortx.android.mediaserver.MediaServerLookup
import com.vortx.android.mediaserver.MediaServerRepository

import com.vortx.android.party.partyMatch
import com.vortx.android.model.SourceInstallation
import com.vortx.android.usenet.AddonUsenetStore

import com.vortx.android.downloads.playableDownloadResumeMs
import com.vortx.android.downloads.DownloadedPlaybackPolicy
import com.vortx.android.downloads.DownloadedPolicyWitness
import com.vortx.android.downloads.DownloadReplacement
import com.vortx.android.model.PlaybackContext
import com.vortx.android.notifications.episodeReminderSeries
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.trailer.supportsCardTrailer
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.search.MAX_SEARCH_SUGGESTIONS
import com.vortx.android.search.normalizeForSuggestion
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.data.*
import com.vortx.android.model.*
import com.vortx.android.xperience.XperienceAddonBinding
import java.net.URI
import java.util.concurrent.atomic.AtomicLong
import kotlin.time.TimeSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.consumeAsFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.flow.onCompletion
import kotlinx.coroutines.flow.produceIn
import kotlinx.coroutines.flow.transformLatest
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import org.json.JSONArray
import com.vortx.android.sources.CanonicalContentIdentity
import com.vortx.android.sources.SourcePinOrigin
import org.json.JSONObject

private fun StreamSource.manualMovieLink() = isFeatureCandidate && !nativePlaybackToken.isNullOrBlank() &&
    sourceInstallation != null && !isMediaServer && vortxProvider == null && SourceWarmer.canStageLocally(this)

/** A new receipt cancels the previous deadline delivery. A hung rival must not extend
 * the original metadata watchdog or turn an expired owner into a Watch decision. */
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
internal fun Flow<StreamLoadUpdate>.untilMovieChoice(
    remainingMs: () -> Long,
    current: suspend () -> Boolean,
): Flow<StreamLoadUpdate> = transformLatest { update ->
    if (!update.manualMovieRowsOnly) {
        emit(update)
    } else {
        if (remainingMs() > 0L) {
            // No early cache checks, account routes or write gestures for a mixed provider reply.
            val direct = update.groups.mapNotNull { group ->
                val rows = group.streams.filter { it.manualMovieLink() }
                if (rows.isEmpty()) null else if (rows.size == group.streams.size) group else group.copy(streams = rows)
            }
            if (direct.isNotEmpty()) emit(update.copy(groups = direct))
            delay(remainingMs())
        }
        if (current()) emit(update.copy(manualMovieRowsOnly = false))
    }
}.buffer(0)

/** Server lookups use title + coordinates. Opaque video IDs are fine, but an explicit tuple must
 * agree, and two possible videos for the same slot cannot safely identify one server episode. */
internal fun MetaDetail.serverEpisode(target: String?): Episode? {
    if (type != MediaType.SERIES || hasEpisodeChoices || id.isBlank() || target.isNullOrBlank() ||
        target == id || target.trim() != target) return null
    val row = videos.singleOrNull { it.id == target } ?: return null
    // The display model also uses zero for an absent season. Only an explicit
    // special with a matching canonical video identity can leave this device.
    if (!row.hasExplicitSeason || !row.hasExplicitEpisode || row.season < 0 || row.episode <= 0 ||
        (row.season == 0 && target != "$id:0:${row.episode}") ||
        videos.singleOrNull { it.season == row.season && it.episode == row.episode } !== row) return null
    val head = target.substringBeforeLast(':', "")
    val parent = head.substringBeforeLast(':', "")
    val season = head.substringAfterLast(':')
    val number = target.substringAfterLast(':')
    if (target.startsWith("$id:") || (':' in head && season.all(Char::isDigit) && number.all(Char::isDigit))) {
        if (parent != id || season.toIntOrNull() != row.season || number.toIntOrNull() != row.episode) return null
    }
    return row
}

/** Exact ProfilePlayback projection, including a clocked rewind at zero; never synthesizes an episode. */
internal fun nativeContinueWatchingItem(item: JSONObject, saved: List<MetaItem>): MetaItem {
    val id = item.getString("metaId")
    val matches = saved.filter { it.id == id }
    check(matches.size <= 1) { "Ambiguous native watch media identity" }
    val type = item.optStringOrNull("type")?.let(MediaType::fromId) ?: matches.singleOrNull()?.type
        ?: if (item.optStringOrNull("videoId")?.let { it != id } == true) MediaType.SERIES else MediaType.MOVIE
    val offset = item.getLong("offsetMs"); val duration = item.getLong("durationMs")
    return MetaItem(id, type, item.getString("name"), poster = item.optStringOrNull("poster") ?: matches.singleOrNull()?.poster,
        liveEvidence = item.liveTitleEvidence() || matches.singleOrNull()?.liveEvidence == true,
        liveAliases = item.liveAliases() + matches.singleOrNull()?.liveAliases.orEmpty(),
        progress = if (duration > 0) (offset.toFloat() / duration).coerceIn(0f, 1f) else 0f, resumeSeconds = offset / 1000.0,
        preferredEpisode = continueWatchingEpisodeFromVideoIdentity(type, item.optStringOrNull("videoId"))
            // A finished latest episode keeps its series here with no offset, flagged watched: up next.
            ?.let { if (item.optBoolean("watched") && offset == 0L) it.copy(upNext = true) else it },
        continueWatchingActivityAtMillis = ContinueTiming.activityMillis(item.opt("updatedAt")))
        .let { it.copy(continueTiming = ContinueTiming.from(it, item)) }
}

/** Immutable installed projection bound to one original owner/bucket. Neither candidates nor
 * rejected identities grant fetch/write authority. The private pairings keep the exact original
 * configured addon with its Candidate object; filtering never creates an index-based fallback. */
internal class XperienceInstalledCatalogSnapshot private constructor(
    val owner: VortxNativeOwner,
    val installedAddonProfileID: String,
    pairings: List<Pair<XperienceAddonBinding.Candidate, VortxResourceAddon>>,
    rejectedIDs: Set<String>,
    rejectedConfiguredIdentities: Map<String, Set<String>>,
    options: Map<XperienceAddonBinding.Catalog, Set<String>>,
) {
    // Two installations can have equal coordinates and different definitions.
    private val genreOptions = java.util.IdentityHashMap(options)
    private val pairings = pairings.toList()
    val candidates: List<XperienceAddonBinding.Candidate> = java.util.Collections.unmodifiableList(this.pairings.map { it.first })
    // Strings have already passed scalar admission. Java String equality is exact UTF16;
    // no NFC/casefold/name/URL normalization is used to identify a rejected manifest.
    private val rejectedIDs = rejectedIDs.toSet()
    private val rejectedConfiguredIdentities = rejectedConfiguredIdentities.mapValues { it.value.toSet() }

    fun resolve(source: com.vortx.android.xperience.XperienceCollections.Source,
                mapping: XperienceAddonBinding.Mapping? = null): XperienceAddonBinding.Resolution {
        val result = XperienceAddonBinding.resolve(source, candidates, mapping)
        if (mapping == null && source.isAddon && (source.addonId?.let { it in rejectedIDs } == true)) {
            return XperienceAddonBinding.Resolution.InvalidRegistry
        }
        if (result is XperienceAddonBinding.Resolution.Resolved &&
            result.candidate.transportFingerprint in rejectedConfiguredIdentities[result.candidate.manifestID].orEmpty()) {
            return XperienceAddonBinding.Resolution.InvalidRegistry
        }
        val genre = source.genre
        if (genre != null && result is XperienceAddonBinding.Resolution.Resolved) {
            val catalog = result.candidate.catalogs.single { it.type == source.type && it.id == source.catalogId }
            if (genreOptions[catalog]?.contains(genre) == false)
                return XperienceAddonBinding.Resolution.UnsupportedGenreConfiguration
        }
        return result
    }
    /** Only the same captured Candidate OBJECT selects its original immutable configured addon.
     * This is pairing evidence, not a reusable load/owner capability. */
    fun pairedAddon(candidate: XperienceAddonBinding.Candidate): VortxResourceAddon =
        pairings.singleOrNull { it.first === candidate }?.second
            ?: throw IllegalArgumentException("Installed addon snapshot changed")

    companion object {
        internal fun capture(owner: VortxNativeOwner, bucket: String,
            pairings: List<Pair<XperienceAddonBinding.Candidate, VortxResourceAddon>>,
            rejectedIDs: Set<String>, rejectedConfiguredIdentities: Map<String, Set<String>>,
            options: Map<XperienceAddonBinding.Catalog, Set<String>> = emptyMap(),
        ) = XperienceInstalledCatalogSnapshot(owner, bucket, pairings, rejectedIDs, rejectedConfiguredIdentities, options)
    }
}

/** A live guarded request result. A resolved candidate is paired only for this result; it does not
 * create a reusable install, fetch, or profile-write capability. */
internal sealed interface XperienceCatalogRequestOutcome {
    data class Loaded(
        val candidate: XperienceAddonBinding.Candidate,
        val response: VortxResourceSnapshot,
        val items: List<MetaItem>,
        val rawItemCount: Int,
        val supportsSkip: Boolean,
    ) : XperienceCatalogRequestOutcome

    data class Unresolved(val resolution: XperienceAddonBinding.Resolution) : XperienceCatalogRequestOutcome
}

/** Opaque fixed-size identity for one long-lived catalog consumer. Reuse it across refreshes;
 * distinct consumers must allocate distinct IDs. It contains no URL or source authority. */
@JvmInline
internal value class XperienceCatalogConsumerID private constructor(val slotToken: String) {
    companion object {
        fun create(): XperienceCatalogConsumerID =
            XperienceCatalogConsumerID(java.util.UUID.randomUUID().toString())
    }
}

/**
 * Original native mutation lifetime carried into the provider mirror. Admission is for a short
 * local claim only. A transport must separately bind its original provider credential and call.
 */
internal class NativeLibraryMirrorOrigin(
    private val session: VortxNativeSession,
    private val owner: VortxNativeOwner,
    val expectedAccount: SessionOwnerSnapshot.Account,
    private val account: (() -> Boolean) -> Boolean,
    private val mount: (() -> Boolean) -> Boolean,
    private val acquireCall: () -> com.vortx.android.sync.SessionOperationCoordinator.OutboundCallPermit? = { null },
) {
    /** Session stays outermost when a worker subsequently enters credential and owner admission. */
    fun withOriginalNativeOwner(action: () -> Boolean): Boolean = synchronized(session) {
        runCatching { session.accepts(owner) }.getOrDefault(false) && action()
    }

    fun admitAccountMount(action: () -> Boolean): Boolean = account { mount(action) }

    fun admit(action: () -> Boolean): Boolean = withOriginalNativeOwner { admitAccountMount(action) }

    fun acquireCallPermit(): com.vortx.android.sync.SessionOperationCoordinator.OutboundCallPermit? {
        var result: com.vortx.android.sync.SessionOperationCoordinator.OutboundCallPermit? = null
        admit { acquireCall().also { result = it } != null }
        return result
    }

}

/** Actual UI repository for the explicit native compile gate. Never constructs the legacy engine.
 * The authenticated host provides the session; absence/unavailable/migration required is an error.
 * VortX authentication and complete legacy bootstrap are admitted only by the captured account host.
 */
internal class NativeCatalogRepository(
    private val playbackResolver: NativePlaybackResolver = NativePlaybackResolver { source, _ ->
        requireNotNull(nativeDirectPlayable(source)) { "Native platform resolver unavailable" }
    },
    private val sessionChanges: Flow<Unit> = flowOf(Unit),
    private val signOutAccount: (suspend () -> Unit)? = null,
    private val captureReclaimAdmission: ((VortxNativeSession, VortxNativeOwner) -> ((() -> Boolean) -> Boolean)?)? = null,
    private val withReclaimLifecycle: ((() -> Boolean) -> Boolean) = { action -> action() },
    private val nzbSourceAggregator: NzbSourceAggregator? = null,
    private val sourceIndexSource: NativeSourceIndexSource? = null,
    /** Capture before the native checkpoint. This runs on the original Session's IO lane. */
    private val captureLibraryMirrorOrigin: (VortxNativeSession, VortxNativeOwner) -> NativeLibraryMirrorOrigin? = { _, _ -> null },
    /** Enroll committed mirrors in checkpoint order under the original Session. Only schedule work here. */
    private val mirrorLibrary: (NativeLibraryMirrorOrigin, Boolean, MediaType, String) -> Unit = { _, _, _, _ -> },
    /** Capture on the IO read lane; publication later enters only authenticated/lifecycle metadata
     * admission, never sessionProvider/native serialization on Main. Null rejects a retired mount. */
    private val captureAddonPublication: ((VortxNativeSession, Long) -> ((() -> Unit) -> Boolean)?)? = null,
    private val addonVisibilityDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val editionResume: ServerEditionResume = ServerEditionResume(),
    private val addonRoutes: AddonUsenetStore? = null,
    private val awaitPreferredPoolDeadline: suspend () -> Unit = {
        delay((StreamRanking.WANTED_SOURCE_DEADLINE_SECONDS * 1_000).toLong())
    },
    private val filmOrders: () -> com.vortx.android.catalog.FilmWatchOrders? = { null },
    private val addonSearch: AddonSearchStore? = null,
    private val captureSearchViewer: (() -> SearchAdmission)? = null,
    internal val liveLocks: LiveLockStore? = null,
    private val lastStreams: com.vortx.android.profile.LastStreamStore? = null,
    private val sessionProvider: () -> VortxNativeSession,
) : CatalogRepository, AuthRepository, PagedCatalogSearch {
    private val unlocked = LiveLockRules()
    @Volatile private var liveGroups: LiveGroupPublication? = null

    private fun livePolicy(read: VortxNativeRead) = livePolicy(owner(read.owner))

    internal fun livePolicy(viewer: ContinueWatchingOwner): LiveLockRules {
        val store = liveLocks ?: return unlocked
        val rules = store.read(viewer.accountSlot).rules
        if (!rules.protected) return rules
        val publication = liveGroups ?: return rules.pending
        val mounted = runCatching { sessionProvider() }.getOrNull() ?: return rules.pending
        val update = mounted.updates.value
        val policy = publication.policy(rules, mounted, viewer, update)
        val latest = store.read(viewer.accountSlot).rules
        return if (rules === latest && publication === liveGroups && update == mounted.updates.value) policy else latest.pending
    }

    internal fun generalTitleAllowed(type: MediaType, id: String): Boolean {
        if (liveLocks == null) return true
        val viewer = continueWatchingOwner()
        return livePolicy(viewer).allowsGeneral(type, id) && continueWatchingOwner() == viewer
    }

    private fun discoverable(read: VortxNativeRead): List<CatalogSpec> {
        val specs = catalogs(read)
        val policy = livePolicy(read)
        return if (policy.protected) specs.filter { !LiveTypes.contains(it.type) && policy.allowsSource(it.addon.id) } else specs
    }

    private data class CatalogSpec(val addon: VortxResourceAddon, val catalog: JSONObject) {
        val type: String get() = catalog.getString("type")
        val id: String get() = catalog.getString("id")
        val title: String get() = catalog.optString("name", id)
        val key: String get() = com.vortx.android.home.CatalogLayoutKey.of(addon.transportUrl, type, id)
        val drawEvidence by lazy { com.vortx.android.home.GroupPreview.from(catalog) }
        val drawRow: String? get() = if (com.vortx.android.home.GroupPool.ordinaryCatalogue(key, title, type) &&
            !drawEvidence.sensitive) com.vortx.android.home.HomeLayout.rowKey(key) else null
        val extras: List<JSONObject> get() = catalog.optJSONArray("extra").objects()
        fun accepts(name: String, value: String): Boolean {
            val declared = extras.firstOrNull { it.getString("name") == name }
                ?: return catalog.optJSONArray("extraSupported")?.strings()?.contains(name) == true ||
                    (name == "search" && catalog.optJSONArray("extraRequired")?.strings()?.contains(name) == true)
            val options = declared.optJSONArray("options") ?: return true
            return (0 until options.length()).any { options.opt(it) == value }
        }
        fun request(extra: List<Pair<String, String>> = emptyList()) = VortxResourceRequest(VortxResourceRequest.Resource.CATALOG, type, id, extra)
        fun wire(extra: List<Pair<String, String>> = emptyList()) = JSONObject().put("addon", addon.id).put("request", request(extra).json()).toString()
    }
    /** Private to one mounted session and one selection. Count all provider entries, including
     * overlaps and policy-hidden titles. The UI only receives an opaque generation and a Boolean. */
    private class CatalogCursor(
        session: VortxNativeSession, spec: CatalogSpec, page: VortxResourceSnapshot, previous: CatalogCursor? = null,
        search: Boolean = false,
    ) {
        val mount = java.lang.ref.WeakReference(session)
        val generation = java.util.UUID.randomUUID()
        val offset: Int
        val more: Boolean
        private val seen: Set<Pair<String, String>>
        var loading = false // guarded by the repository monitor

        init {
            val ids = previous?.seen?.toMutableSet() ?: mutableSetOf()
            val before = ids.size
            var count = previous?.offset ?: 0
            page.groups.forEach { group ->
                val items = group.items(page.request.resource)
                count = Math.addExact(count, items.size)
                items.forEach {
                    val identity = if (search) SearchTitleFacts.identity(it) else it.getString("id")
                    ids.add(it.getString("type") to identity)
                }
            }
            offset = count
            more = ids.size > before && spec.accepts("skip", offset.toString())
            seen = if (more) ids else emptySet()
        }
    }

    private data class DiscoverPage(val owner: VortxNativeOwner, val spec: CatalogSpec, val extra: List<Pair<String, String>>,
                                    val items: List<MetaItem>, val cursor: CatalogCursor)
    private class Playing(val token: PlaybackSessionToken, val owner: VortxNativeOwner, val context: PlaybackContext) {
        var importedWatch = false
    }
    private var discoverPage: DiscoverPage? = null
    private var discoverSelection = java.util.UUID.randomUUID()
    // Home, Live and Browse observe the same board. A cold observer must not retire
    // the cursor of a visible row. A replacement session never waits for the old one.
    private class HomeLoad(session: VortxNativeSession, val owner: VortxNativeOwner, val restricted: Boolean) {
        val mount = java.lang.ref.WeakReference(session)
        val update = session.updates.value
        val gate = Mutex()
        var ready = false
        fun matches(session: VortxNativeSession, owner: VortxNativeOwner) =
            mount.get() === session && this.owner == owner && update == session.updates.value
    }
    private var homeSelection: HomeLoad? = null
    // A link still needs a fresh, enabled installation and current service routes.
    private var installationOwner: VortxNativeOwner? = null
    private val installations = mutableMapOf<String, NativeInstalledSource>()
    private var indexerAdmission: NzbSearchAdmission? = null
    private val indexerInstallations = mutableMapOf<String, SourceInstallation>()

    // Called under the repository lock, only for the indexer's own result or retry.
    // Two episodes share an identity, never a playback token or permission to submit.
    private fun indexerInstallation(result: NzbSourceAggregation, base: String): SourceInstallation? {
        val receipt = result.admission ?: return null
        if (result.order.count { it == base } != 1) return null
        if (receipt != indexerAdmission) {
            indexerInstallations.clear()
            indexerAdmission = receipt
        }
        return indexerInstallations.getOrPut(base) { SourceInstallation() }
    }

    private fun manifestID(addon: VortxResourceAddon) = addon.manifestJson?.let {
        runCatching { JSONObject(it).opt("id") as? String }.getOrNull()
    }
    private fun remember(addon: VortxResourceAddon, installation: SourceInstallation, owner: VortxNativeOwner) {
        installations[addon.id] = NativeInstalledSource(installation, owner.installationRevision, manifestID(addon))
    }
    private data class HomePage(val owner: VortxNativeOwner, val spec: CatalogSpec, val catalog: Catalog, val cursor: CatalogCursor)
    private val homePages = linkedMapOf<String, HomePage>()
    private val homePageChanges = MutableSharedFlow<Unit>(extraBufferCapacity = 1)

    /** Called under the existing board commit fence. A partial or superseded board never
     * certifies a provider. Reuse the publication across every card and playback check. */
    private fun publishGroups(session: VortxNativeSession, selection: HomeLoad) {
        val store = liveLocks ?: return
        val viewer = owner(selection.owner)
        val rules = store.read(viewer.accountSlot).rules
        val previous = liveGroups?.policy(rules, session, viewer, selection.update) ?: rules.pending
        val rows = homePages.values.map { page ->
            // Restriction can remove individual listings before display. Such a subset
            // cannot prove that the remaining station IDs are the entire group.
            if (selection.restricted && page.cursor.offset > page.catalog.items.size)
                page.catalog.copy(pageLoading = true) else page.catalog
        }
        val next = LiveGroupPublication(session, viewer, selection.update, rows, previous)
        liveGroups = next
        if (rules.protected && next.policy(rules, session, viewer, selection.update) != previous) store.membershipChanged()
    }

    private val detailCache = mutableMapOf<Pair<MediaType, String>, Pair<VortxNativeOwner, MetaDetail>>()
    private var admittedResources: Pair<VortxNativeOwner, Set<Pair<String, String>>>? = null
    @Volatile private var playing: Playing? = null
    private data class DurableWatchProof(val owner: VortxNativeOwner, val token: PlaybackSessionToken, val watchedAt: Long,
                                        val admit: (() -> Boolean) -> Boolean)
    private val durableWatchReceipts = java.util.IdentityHashMap<DurableWatchedPlaybackReceipt, DurableWatchProof>()
    private class SourceBinding(val owner: VortxNativeOwner, @Volatile var context: PlaybackContext,
        val pooled: NativeSourceIndexBinding? = null, val server: MediaServerSelection? = null,
        val usenet: StreamSource? = null, val torrent: StreamSource? = null) {
        @Volatile var liveGuide: LivePublication? = null
    }
    private class LivePublication(
        val schedule: List<LiveGuideProgramme>, private val installation: SourceInstallation,
        val recordable: Boolean,
        private val url: String, private val headers: Map<String, String>,
    ) {
        fun accepts(row: StreamSource) = row.sourceInstallation === installation &&
            row.url == url && row.requestHeaders == headers
    }
    private sealed interface StreamEvent {
        data class Providers(val update: NativeProviderUpdate, val ticket: java.util.UUID,
            val accepted: CompletableDeferred<Unit>) : StreamEvent
        data class Indexer(val result: Result<NzbSourceAggregation>) : StreamEvent
        data class Servers(val batch: MediaServerLookup.Batch) : StreamEvent
        data class Pool(val result: NativeSourceIndexResult?) : StreamEvent
        data object PoolRevoked : StreamEvent
        data object PoolPreferenceElapsed : StreamEvent
        data object ProvidersFinished : StreamEvent
    }
    // A foreground replacement (including adoption/rollback) retires pending downloads.
    // Independent download lookups never advance the player's latest-wins sequence.
    private val downloadSourceRevision = AtomicLong()
    private var foregroundSources: SourceContext? = null
        set(value) {
            field = value
            downloadSourceRevision.incrementAndGet()
        }
    private val sourcePublications = mutableMapOf<String, java.lang.ref.WeakReference<SourceContext>>()
    private data class SourceInvalidation(val sequence: Long, val publicationId: String)
    private var sourceInvalidationSequence = 0L
    private val sourceInvalidations = MutableStateFlow<SourceInvalidation?>(null)
    override fun sourceInvalidations(): Flow<String> = sourceInvalidations.filterNotNull().map { it.publicationId }
    override fun isSourcePoolPublicationCurrent(sourcePublicationId: String): Boolean = synchronized(this) {
        val context = sourcePublications[sourcePublicationId]?.get()
        if (context == null) { sourcePublications.remove(sourcePublicationId); false }
        else !context.isPoolRetired()
    }

    private fun revokePool(context: SourceContext) {
        val retired = synchronized(this) {
            val jobs = listOfNotNull(context.poolJob, context.hoardJob)
            context.poolJob = null
            context.hoardJob = null
            context.poolResult = null
            sourcePublications.remove(context.sourcePublicationId)
            context.poolTokens.forEach(context.bindings::remove)
            context.poolTokens.clear()
            context.latestGroups = context.latestGroups.filterNot { it.base == com.vortx.android.singularity.SourceIndexClient.GROUP_ID }
            val notification = if (foregroundSources === context)
                SourceInvalidation(++sourceInvalidationSequence, context.sourcePublicationId) else null
            Triple(jobs, context.poolRevoked, notification)
        }
        // Job cancellation can invoke a blocking transport disconnect; never do it under repository/host locks.
        retired.first.forEach { it.cancel() }
        retired.second?.invoke()
        retired.third?.let { notification -> sourceInvalidations.update { previous ->
            if (previous == null || previous.sequence < notification.sequence) notification else previous
        } }
    }

    /** Loading, bindings and resolver authority are private to one source consumer. */
    private inner class SourceContext(
        val session: VortxNativeSession,
        val read: VortxNativeRead,
        val type: MediaType,
        val id: String,
        val episodeId: String?,
        val episode: Episode?,
        val slot: String,
        val prepared: Boolean,
        val downloadOnly: Boolean,
        val partyLookup: Boolean = false,
        val station: LiveStationSelection? = null,
        focus: FocusedMovieLookup? = null,
        val advanceInstallation: SourceInstallation? = null,
    ) : SourcePreparation {
        val addons: List<VortxResourceAddon>
        val pinOrigins: Map<String, SourcePinOrigin>
        val focusedDescription: FocusedMovieLookup?
        private val lockSnapshot = liveLocks?.read(read.owner.scope.digest)
        @Volatile private var admission = livePolicy(read)
        private val unbound = admission.allowsGeneral(type, id) && (episodeId == null || admission.allowsGeneral(type, episodeId))
        init {
            if (station != null) check(station.current(owner(read.owner), type, id)) { "Station unavailable" }
            val descriptors = addonDescriptors(session, read)
            val preparedList = focus?.restore(session, read, id, descriptors)
            focusedDescription = focus?.takeIf { preparedList != null && it.hasDescriptionRead }
            val enabled = preparedList?.addons ?: registry(read, descriptors)
            addons = station?.providers(enabled, owner(read.owner), type, id) { it.transportUrl }
                ?: admission.generalProviders(enabled, type, id, episodeId) { it.id }
            check(addons.isNotEmpty() || station == null && enabled.isEmpty() && unbound) { "Station unavailable" }
            check(stationCurrent()) { "Station changed" }
            pinOrigins = preparedList?.pins ?: SourcePinOrigin.installed(read.owner.profileID, descriptors)
            if (preparedList != null) DiagnosticsLog.probe("sources") { "movie focus reused=installed" }
        }
        fun stationCurrent(): Boolean {
            val latest = lockSnapshot?.let { liveLocks?.read(it.slot) }
            if (station != null) return latest === lockSnapshot && station.current(owner(read.owner), type, id) &&
                (!station.onDemand || livePolicy(read).generalProviders(addons, type, id, episodeId) { it.id }.size == 1)
            if (latest == null) return true
            val policy = livePolicy(read)
            if (policy === admission) return true
            if (unbound && (!policy.allowsGeneral(type, id) || episodeId != null && !policy.allowsGeneral(type, episodeId))) return false
            if (policy.generalProviders(addons, type, id, episodeId) { it.id }.size != addons.size) return false
            if (receivedMovie?.let { !policy.allowsGeneral(it) } == true) return false
            admission = policy
            return true
        }
        // Debugger-only aggregate for this accepted source request. Never used to select a source.
        var streamRowCounts: NativeStreamRows.Counts? = null
        // Capture nullable scope before any provider suspension; never retarget an absent participant.
        val indexerScope = if (!unbound || downloadOnly || partyLookup || station?.exclusive == true) null else nzbSourceAggregator?.captureNativeScope(read.owner)
        private var poolAuthorization: com.vortx.android.singularity.SourceIndexAuthorization? = null
        private var poolCaptureAttempted = false
        override val sourcePublicationId: String = java.util.UUID.randomUUID().toString()
        @Volatile var poolTarget: NativeSourceIndexTarget? = null
        @Volatile var poolResult: NativeSourceIndexResult? = null
        val poolTokens = mutableSetOf<String>()
        @Volatile var poolJob: Job? = null
        @Volatile var hoardJob: Job? = null
        var hoardPending = emptyList<com.vortx.android.singularity.SourceIndexClient.Descriptor>()
        @Volatile var poolRevoked: (() -> Unit)? = null
        private var poolRetirement: AutoCloseable? = null
        val bindings = mutableMapOf<String, SourceBinding>()
        val resolutionSequence = AtomicLong()
        var ticket: java.util.UUID? = null
        // Presentation only. A catalogue label must never approve metadata, pool or indexer work.
        var movieLabel: Pair<String, String?>? = null
        var receivedMovie: MetaDetail? = null
        var started = false
        var closed = false
        var adopted = false
        var latestGroups = emptyList<StreamGroup>()
        var linkedServers: LinkedServers? = null
        var indexerResult = NzbSourceAggregation.empty()
        var recovery: SourceRecovery? = null
        @Volatile private var preparedPoolSelection: NativeSourceIndexBinding? = null
        fun capturePoolOnce() {
            // sourceUpdates runs on IO. Capture once before provider suspension, not on a UI preparation call.
            if (!unbound || poolCaptureAttempted) return
            poolCaptureAttempted = true
            val captured = sourceIndexSource?.capture(session, read.owner)
            val admitted = synchronized(this@NativeCatalogRepository) {
                if (closed) false else {
                    poolAuthorization = captured
                    if (!isPoolRetired()) sourcePublications[sourcePublicationId] = java.lang.ref.WeakReference(this)
                    true
                }
            }
            if (!admitted) { sourceIndexSource?.retire(captured); return }
            poolRetirement = captured?.onRevoked {
                com.vortx.android.singularity.SourceIndexLifecycle.dispatchTeardown { revokePool(this@SourceContext) }
            }
        }
        fun poolAdmission() = poolAuthorization?.takeIf { it.isCurrent() }
        // Pending authorized publications must stay eligible before their asynchronous pool result arrives.
        fun isPoolRetired(): Boolean = poolAuthorization?.isRetired() != false
        fun retirePool() {
            sourceIndexSource?.retire(poolAuthorization)
            synchronized(this@NativeCatalogRepository) { sourcePublications.remove(sourcePublicationId) }
            poolRetirement?.close()
            poolRetirement = null
            com.vortx.android.singularity.SourceIndexLifecycle.dispatchTeardown { revokePool(this@SourceContext) }
        }
        override val owner: ContinueWatchingOwner get() = owner(read.owner)
        private fun visibleGroups(groups: List<StreamGroup>): List<StreamGroup> =
            if (poolResult?.isRetired(poolTarget) != false)
                groups.filterNot { it.base == com.vortx.android.singularity.SourceIndexClient.GROUP_ID } else groups
        override val groups: List<StreamGroup> get() = synchronized(this@NativeCatalogRepository) { visibleGroups(latestGroups) }

        override fun isCurrent(): Boolean = runCatching {
            session.withSourceOwner(read.owner) { currentUnderAdmission(session, read.owner) }
        }.getOrDefault(false)

        // The resolver already holds the authenticated Session through this check. Do not
        // reopen the same checkpoint inside that critical section for every provider poll.
        fun currentUnderAdmission(held: VortxNativeSession, owner: VortxNativeOwner): Boolean {
            check(Thread.holdsLock(held))
            return held === session && owner.sameSource(read.owner) && synchronized(this@NativeCatalogRepository) {
                sessionProvider() === session && stationCurrent() && !closed && (!adopted || foregroundSources === this) &&
                    (nzbSourceAggregator?.isAdmitted(indexerResult) != false) &&
                    (!prepared || preparedPoolSelection?.isRetired() != true)
            }
        }

        override fun updates(): Flow<StreamLoadUpdate> = sourceUpdates(this)

        override suspend fun resolve(source: StreamSource): Result<Playable> = resolveAttempt {
            check(isCurrent()) { "Native preparation expired" }
            val binding = synchronized(this@NativeCatalogRepository) { bindings[source.nativePlaybackToken] }
            val target = if (downloadOnly && type == MediaType.MOVIE) id else episodeId
            check(binding != null && binding.owner == read.owner && binding.context.videoId == target) { "Native prepared source expired" }
            if (downloadOnly) check(groups.any { group -> group.streams.any { it === source } } &&
                source.sourceInstallation != null && binding.server == null && binding.pooled == null &&
                source.url != null && nativeDirectPlayable(source)?.url == source.url) { "Download source expired" }
            val playable = resolveOwned(session, read, source, episode, binding, this, resolutionSequence)
            preparedPoolSelection = binding.pooled
            playable.copy(playbackContext = binding.context)
        }

        override fun adopt(): SourcePreparationAdoption? = runCatching {
            session.withSourceOwner(read.owner) { synchronized(this@NativeCatalogRepository) {
                if (!prepared || downloadOnly || adopted || !isCurrent() || latestGroups.isEmpty() ||
                    preparedPoolSelection?.isRetired() == true) return@withSourceOwner null
                val previous = foregroundSources
                adopted = true
                foregroundSources = this
                resolveSequence.incrementAndGet()
                object : SourcePreparationAdoption {
                    private val adoptedGroups = latestGroups
                    override val groups: List<StreamGroup> get() = synchronized(this@NativeCatalogRepository) { visibleGroups(adoptedGroups) }
                    override val sourcePublicationId = this@SourceContext.sourcePublicationId
                    private var rolledBack = false
                    private val published = java.util.concurrent.atomic.AtomicBoolean(false)
                    override fun commitPublished() {
                        if (published.compareAndSet(false, true)) previous?.takeIf { it !== this@SourceContext }?.retirePool()
                    }
                    override fun rollback() {
                        synchronized(this@NativeCatalogRepository) {
                            if (rolledBack || published.get()) return
                            rolledBack = true
                            if (foregroundSources === this@SourceContext) {
                                foregroundSources = previous
                                resolveSequence.incrementAndGet()
                            }
                            closed = true
                            resolutionSequence.incrementAndGet()
                        }
                        retirePool()
                        retireTicket()
                    }
                }
            } }
        }.getOrNull()

        fun retireTicket() {
            val captured = synchronized(this@NativeCatalogRepository) { ticket.also { ticket = null } }
            if (captured != null) session.retireResourceSlot(slot, captured)
        }

        override fun close() {
            synchronized(this@NativeCatalogRepository) {
                if (adopted || closed) return
                streamRowCounts = null
                closed = true
                resolutionSequence.incrementAndGet()
            }
            retireTicket()
            retirePool()
        }
    }

    private fun sourceContext(type: MediaType, id: String, episodeId: String?, episode: Episode?, prepared: Boolean,
                              downloadOnly: Boolean = false, station: LiveStationSelection? = null,
                              advanceInstallation: SourceInstallation? = null): SourceContext {
        val session = session()
        return session.withCurrentRead { read ->
            check(sessionProvider() === session) { "Native account changed" }
            SourceContext(session, read, type, id, episodeId, episode,
                if (prepared) "prepared-streams-${java.util.UUID.randomUUID()}" else "streams", prepared, downloadOnly, station = station,
                advanceInstallation = advanceInstallation)
                .also { check(sessionProvider() === session) { "Native account changed" } }
        }
    }

    override fun openSourcePreparation(type: MediaType, id: String, episode: Episode,
                                       advanceInstallation: SourceInstallation?): SourcePreparation? {
        if (type != MediaType.SERIES || episode.id.isBlank()) return null
        return sourceContext(type, id, episode.id, episode, prepared = true, advanceInstallation = advanceInstallation)
    }

    /** A read-only party search gets its own slot, no indexer, server or pool. Never expose the
     * resolver or replace the foreground player’s bindings. Only return settled comparison hints. */
    internal suspend fun partySourceHints(target: com.vortx.android.party.PartyTarget,
        current: () -> Boolean): Map<String, Int> {
        val session = session()
        val read = session.read()
        check(current() && !parental(read) && sessionProvider() === session)
        val lookup = session.withSourceOwner(read.owner) {
            SourceContext(session, read, target.type, target.id, target.episode?.id, target.episode,
                "prepared-streams-${java.util.UUID.randomUUID()}", prepared = true, downloadOnly = false,
                partyLookup = true)
        }
        return try {
            check(current())
            val update = lookup.updates().first { it.terminal }
            check(current() && lookup.isCurrent() && !update.timedOut && update.loaded == update.total)
            kotlinx.coroutines.withContext(Dispatchers.Default) {
                update.groups.asSequence().flatMap { it.streams.asSequence() }
                    .mapNotNull { it.partyMatch(target.mediaId) }.groupingBy { it }.eachCount()
            }
        } finally {
            lookup.close()
        }
    }

    /** Direct add-on files only. Never gives a failed row ownership of the active player's sources. */
    internal fun openDownloadPreparation(type: MediaType, id: String, episode: Episode?): SourcePreparation? {
        if (id.isBlank() || when (type) {
                MediaType.MOVIE -> episode != null
                MediaType.SERIES -> episode == null || episode.id.isBlank() || episode.season < 0 || episode.episode <= 0
                else -> true
            }) return null
        return sourceContext(type, id, episode?.id, episode, prepared = true, downloadOnly = true)
    }

    /** Approval can be revoked by another metadata request without advancing the profile epoch.
     * Hold the original session through the short account and index admission, never through a lookup. */
    internal fun admitDownloadReplacement(
        preparation: SourcePreparation,
        target: PlaybackContext,
        save: () -> Boolean,
    ): Boolean {
        val context = preparation as? SourceContext ?: return false
        if (!context.downloadOnly || context.id != target.contentId || context.type.id != target.type ||
            (context.episodeId ?: context.id) != target.videoId || context.episode?.season != target.season ||
            context.episode?.episode != target.episode || context.owner.profileId != target.owner.profileId) return false
        return context.session.withCurrentRead { live ->
            if (!live.owner.sameSource(context.read.owner) || !context.isCurrent()) return@withCurrentRead false
            if (parental(live)) {
                if (!hasApprovedPlaybackMetadata(live, target, strictEpisode = true)) return@withCurrentRead false
                val detail = synchronized(this) { detailCache[context.type to context.id]?.second } ?: return@withCurrentRead false
                if (SourceTitleMatch.normalized(detail.name) != SourceTitleMatch.normalized(target.title)) return@withCurrentRead false
            }
            save()
        }
    }
    private val resolveSequence = AtomicLong()
    private val playbackSequence = AtomicLong()
    private val nativeAuth = MutableStateFlow<AuthState>(AuthState.SignedOut)
    override val authState: StateFlow<AuthState> = nativeAuth
    fun publishAuthentication(state: AuthState) { nativeAuth.value = state }
    private val unavailableOwner = ContinueWatchingOwner("native-unavailable", "native-unavailable", "native-unavailable", true, 0)

    private suspend fun <T> attempt(dispatcher: CoroutineDispatcher = Dispatchers.IO, action: suspend () -> T): Result<T> = withContext(dispatcher) {
        try { Result.success(action()) } catch (error: CancellationException) { throw error }
        catch (error: Exception) { Result.failure(error) }
        catch (_: LinkageError) { Result.failure(IllegalStateException("Native artifact is missing or incompatible")) }
    }
    /** The IO hop itself can reject a successful return through prompt cancellation. Own the
     * produced lease across that hop; resolveOwned still owns failures before it returns. */
    private suspend fun resolveAttempt(action: suspend () -> Playable): Result<Playable> {
        var produced: Playable? = null
        return try {
            attempt { action().also { produced = it } }
        } catch (failure: Throwable) {
            runCatching { produced?.playbackLease?.close() }
            throw failure
        }
    }
    private fun unsupported(capability: String): Nothing = throw UnsupportedOperationException("Native $capability is not enabled in this build")
    private fun session() = sessionProvider()
    internal fun sourceSelection(): NativeSourceSelection? = runCatching { session().sourceSelection() }.getOrNull()
    /** IO only. Keep the exact native mount from the listing through handoff. Never sample a new session on play. */
    internal fun captureArchiveReplay(accountId: String, profileId: String): ArchiveReplayPolicy? {
        val captured = session()
        val read = captured.read()
        val owner = read.owner
        if (!owner.scope.accountID.equals("account.$accountId", ignoreCase = true) ||
            owner.profileID != profileId || parental(read) || !captured.retainsPlaybackOwner(owner)) return null
        return ArchiveReplayPolicy(profileId, { captured.retainsPlaybackOwner(owner) }) { query ->
            captured.resolve(query, owner)
        }
    }
    // sessionProvider checks the current authenticated mount before any native or network work.
    private fun addonSession(): VortxNativeSession = try {
        session()
    } catch (error: IllegalStateException) {
        if (error is CancellationException) throw error
        throw AddonAccountSetupRequiredException()
    }
    private fun action(type: String) = JSONObject().put("type", type)
    private fun library(read: VortxNativeRead) = read.state.getJSONObject("libraries").getJSONObject(read.owner.profileID)
    private fun profile(read: VortxNativeRead) = read.state.getJSONObject("roster").getJSONObject("profiles").getJSONObject(read.owner.profileID)
    private fun addonOwner(read: VortxNativeRead): String = when (profile(read).getString("addons")) {
        "own" -> read.owner.profileID
        "share_primary" -> read.owner.scope.ownerProfileID
        else -> error("Unknown add-on owner")
    }
    private fun addonDescriptors(read: VortxNativeRead): List<JSONObject> = addonDescriptors(session(), read)
    /** Use the caller's captured Session. Xperience never resolves through a late sessionProvider sample. */
    private fun addonDescriptors(session: VortxNativeSession, read: VortxNativeRead): List<JSONObject> {
        require(session.scope == read.owner.scope) { "Native owner changed" }
        val profileId = addonOwner(read)
        val response = session.installedAddons(read.owner, profileId)
        check(response.getString("kind") == "installed_addons" && response.getString("profileId") == profileId) { "Native addon projection unavailable" }
        return response.getJSONArray("addons").objects()
    }
    private fun registry(read: VortxNativeRead): List<VortxResourceAddon> = registry(session(), read)
    private fun registry(session: VortxNativeSession, read: VortxNativeRead): List<VortxResourceAddon> =
        registry(read, addonDescriptors(session, read))
    /** Shared installed-snapshot projection; also lets focused tests feed synthetic raw descriptors. */
    private fun registry(read: VortxNativeRead, descriptors: List<JSONObject>): List<VortxResourceAddon> {
        val disabled = NativeAddonPreferences.disabled(read)
        val ordered = inHomeAddonOrder(read, descriptors) { it.getString("transportUrl") }
        return ordered.filterNot { AddonOrder.normalize(it.getString("transportUrl")) in disabled }.map {
            // Transport is the stable membership identity; duplicate manifest IDs are valid configurations.
            VortxResourceAddon.fromTransportUrl(it.getString("transportUrl"), it.getJSONObject("manifest").toString())
        }
    }
    /** The order Home lists add-on catalogs in: this profile's own ranking when it has one, else the account order. */
    private fun <T> inHomeAddonOrder(read: VortxNativeRead, items: List<T>, transportUrl: (T) -> String): List<T> {
        val order = NativeAddonPreferences.order(read) ?: return items
        return items.sortedBy { order.indexOf(AddonOrder.normalize(transportUrl(it))).let { index -> if (index < 0) Int.MAX_VALUE else index } }
    }
    private fun catalogSpecs(addon: VortxResourceAddon, allowMissingCatalogs: Boolean = false,
        forSearch: Boolean = false): List<CatalogSpec> {
        val manifest = JSONObject(requireNotNull(addon.manifestJson))
        if (allowMissingCatalogs && !manifest.has("catalogs")) return emptyList()
        if (forSearch) {
            val rows = manifest.optJSONArray("catalogs") ?: return emptyList()
            return (0 until rows.length()).mapNotNull { index ->
                val row = rows.optJSONObject(index) ?: return@mapNotNull null
                if (HomeCatalogueSource.searchDefinition(manifest, row) == null) null else CatalogSpec(addon, row)
            }
        }
        return manifest.getJSONArray("catalogs").objects().map { CatalogSpec(addon, it) }
    }
    private fun catalogs(read: VortxNativeRead) = catalogs(registry(read))
    private fun catalogs(addons: List<VortxResourceAddon>) = addons.flatMap { catalogSpecs(it) }

    /**
     * Resolve/project from one caller-supplied admitted read and its owning Session. Call only inside
     * that Session's existing withCurrentRead admission; this method performs the existing
     * installed_addons native projection but never recaptures Session/current owner or issues a fetch.
     */
    internal fun xperienceCandidates(session: VortxNativeSession, read: VortxNativeRead): XperienceInstalledCatalogSnapshot =
        projectXperienceCandidates(read, addonDescriptors(session, read))

    /** Snapshot-only projection seam shared with xperienceCandidates; it does not acquire a Session. */
    internal fun xperienceCandidatesFromDescriptorSnapshot(
        read: VortxNativeRead,
        descriptors: List<JSONObject>,
    ): XperienceInstalledCatalogSnapshot = projectXperienceCandidates(read, descriptors)

    /**
     * Resolves and requests one imported Xperience source from the exact caller-owned Session/read.
     * Candidate projection and configured addon pairing happen in one current-read admission. The
     * request then uses the existing per-Session guarded resource bridge and re-admits the original
     * owner before the response is returned. Collection URLs never enter this path.
     * Only a RESOLVED call reaches session.load and can replace a prior request for this consumer.
     * Missing/ambiguous results return before opening a slot, so the caller must cancel its prior
     * coroutine and retain a selection-generation fence for every selection outcome.
     */
    internal suspend fun requestXperienceCatalog(
        session: VortxNativeSession,
        read: VortxNativeRead,
        source: com.vortx.android.xperience.XperienceCollections.Source,
        consumer: XperienceCatalogConsumerID,
        mapping: XperienceAddonBinding.Mapping? = null,
        skip: Int? = null,
        originalCurrent: () -> Boolean = { true },
    ): Result<XperienceCatalogRequestOutcome> = attempt {
        check(read.owner.scope == session.scope) { "Native owner changed" }
        data class Prepared(
            val read: VortxNativeRead,
            val resolution: XperienceAddonBinding.Resolution,
            val candidate: XperienceAddonBinding.Candidate? = null,
            val addon: VortxResourceAddon? = null,
            val request: VortxResourceRequest? = null,
        )
        val prepared = session.withCurrentRead { currentRead ->
            check(originalCurrent()) { "Original Xperience snapshot changed" }
            check(currentRead.owner == read.owner) { "Native owner changed" }
            val snapshot = projectXperienceCandidates(currentRead, addonDescriptors(session, currentRead))
            val resolution = snapshot.resolve(source, mapping)
            if (resolution !is XperienceAddonBinding.Resolution.Resolved) {
                Prepared(currentRead, resolution)
            } else {
                // The same capture seals candidate -> original configured addon directly.
                // A rejected descriptor before this entry cannot shift the request to its index.
                val configuredAddon = snapshot.pairedAddon(resolution.candidate)
                val type = requireNotNull(source.type)
                val policy = livePolicy(currentRead)
                check(!policy.protected || !LiveTypes.contains(type) && policy.allowsSource(configuredAddon.id)) { "Station unavailable" }
                val catalogId = requireNotNull(source.catalogId)
                val catalog = resolution.candidate.catalogs.single { it.type == type && it.id == catalogId }
                require(skip == null || (skip >= 0 && catalog.supportsSkip)) { "Catalog does not support this cursor" }
                val extras = source.genre?.let { listOf("genre" to it) }.orEmpty() +
                    skip?.let { listOf("skip" to it.toString()) }.orEmpty()
                Prepared(currentRead, resolution, resolution.candidate, configuredAddon,
                    VortxResourceRequest(VortxResourceRequest.Resource.CATALOG, type, catalogId, extras))
            }
        }
        if (prepared.resolution !is XperienceAddonBinding.Resolution.Resolved) {
            return@attempt XperienceCatalogRequestOutcome.Unresolved(prepared.resolution)
        }
        val candidate = requireNotNull(prepared.candidate)
        val addon = requireNotNull(prepared.addon)
        val request = requireNotNull(prepared.request)
        // Only a resolved load reaches this stable per-consumer slot. Independent consumers stay
        // isolated even for the same source; unresolved outcomes above do not retire a prior slot.
        val slot = "xperience:${consumer.slotToken}"
        currentCoroutineContext().ensureActive()
        check(originalCurrent()) { "Original Xperience snapshot changed" }
        val response = session.load(slot, prepared.read.owner, listOf(request to listOf(addon))).single()
        currentCoroutineContext().ensureActive()
        check(originalCurrent()) { "Original Xperience snapshot changed" }
        requireSettled(response)
        val originalCount = rawCount(response) // Before parental filtering; visible count is not a cursor.
        val admitted = policyPage(session, response, prepared.read, slot, listOf(response))
        val items = EngineState.parseCatalogs(VortxResourceProjection.board(listOf(admitted), listOf(addon)))
            .flatMap { it.items }.distinctBy { it.type to it.id }
        val supportsSkip = candidate.catalogs.single { it.type == source.type && it.id == source.catalogId }.supportsSkip
        currentCoroutineContext().ensureActive()
        session.publish(slot, prepared.read.owner, listOf(response)) {
            check(originalCurrent()) { "Original Xperience snapshot changed" }
            val policy = livePolicy(prepared.read)
            check(!policy.protected || !LiveTypes.contains(request.type) && policy.allowsSource(addon.id)) { "Station unavailable" }
            XperienceCatalogRequestOutcome.Loaded(candidate, admitted, policy.generalItems(items), originalCount, supportsSkip)
        }
    }

    /** Only opaque row IDs enter the picker. Changing policy retires the selected search, even
     * when the same options are restored before the next frame. No catalog requests are issued. */
    internal fun bingeCatSearchRows(admits: SearchAdmission): Flow<Pair<Any, Set<String>>> = flow {
        val mounted = session()
        mounted.searchChanges.collect { revision ->
            val read = mounted.read()
            fun current() = mounted.searchChanges.value === revision && sessionProvider() === mounted &&
                admits(mounted, read.owner.profileID) && mounted.retainsPlaybackOwner(read.owner)
            val rows = mutableSetOf<String>()
            if (current()) for (addon in registry(mounted, read)) {
                if (!HomeCatalogueSource.isBingeCat(addon.transportUrl)) continue
                val choice = searchChoice(read.owner, addon)
                for (spec in catalogSpecs(addon, forSearch = true)) {
                    if (choice.allows(spec.type)) rows += com.vortx.android.home.HomeLayout.rowKey(spec.key)
                }
            }
            emit(revision to if (current()) rows.toSet() else emptySet())
        }
    }.catch { emit(Any() to emptySet()) }.flowOn(Dispatchers.IO)

    /** Dedicated browse/search retains the original viewer and installation through every page. */
    internal suspend fun bingeCatPage(row: String, query: String?, expectedRevision: Any? = null,
        admits: SearchAdmission): Result<HomeCataloguePage> =
        homeCataloguePage(if (query == null) "home-bingecat" else "home-bingecat-search", admits,
            search = query != null, expectedRevision = expectedRevision) { installed, checkActive ->
            bingeCatRequest(installed, row, query, checkActive)
        }

    internal suspend fun homeGenrePage(row: String, access: HomeLayoutAccess, current: () -> Boolean): Result<HomeCataloguePage> =
        homeCataloguePage("home-genre:$row", { mount, profile ->
            current() && access.admits(mount, profile) && access.visible(row)
        }, access) { installed, checkActive ->
            homeGenreRequest(installed, access, row, checkActive)
        }

    private suspend fun homeCataloguePage(
        slot: String, admits: SearchAdmission, access: HomeLayoutAccess? = null,
        search: Boolean = false, expectedRevision: Any? = null,
        selection: (List<VortxResourceAddon>, () -> Unit) -> Pair<VortxResourceRequest, List<VortxResourceAddon>>?,
    ): Result<HomeCataloguePage> = attempt {
        val mounted = session()
        val read = mounted.read()
        if (access != null) {
            check(access.owner.admitsNative(read.owner.scope.accountID, read.owner.profileID))
            checkAddonViewer(read)
        }
        val revision = mounted.searchChanges.value
        val protection = liveLocks?.contentChanges?.value
        fun current() = liveLocks?.contentChanges?.value === protection && (!search || (mounted.searchChanges.value === revision &&
            (expectedRevision == null || expectedRevision === revision))) &&
            admits(mounted, read.owner.profileID) && mounted.retainsPlaybackOwner(read.owner)
        check(current())
        val caller = currentCoroutineContext()
        val (request, addons) = checkNotNull(selection(registry(mounted, read)) { caller.ensureActive() })
        val addon = addons.single()
        val policy = livePolicy(read)
        check(!policy.protected || !LiveTypes.contains(request.type) && policy.allowsSource(addon.id)) { "Station unavailable" }
        val spec = catalogSpecs(addon).single { it.type == request.type && it.id == request.id }
        val choice = if (search) searchChoice(read.owner, addon) else AddonSearchChoice()
        check(choice.allows(request.type)) { "Search is off for this catalog" }
        suspend fun fetch(previous: CatalogCursor?): HomeCataloguePage {
            val extras = request.extra + previous?.let { listOf("skip" to it.offset.toString()) }.orEmpty()
            require(canLoad(spec, extras.mapTo(hashSetOf()) { it.first }) && extras.all { spec.accepts(it.first, it.second) })
            val fetching = currentCoroutineContext()
            fetching.ensureActive()
            check(current())
            val page = mounted.load(slot, read.owner, listOf(spec.request(extras) to addons)) {
                fetching.isActive && current()
            }.single()
            currentCoroutineContext().ensureActive()
            check(current() && page.groups.singleOrNull()?.let { it.addonId == addon.id && it.status == "ready" } == true)
            val admitted = policyPage(mounted, page, read, slot, listOf(page))
            val items = EngineState.parseHomeCatalogs(VortxResourceProjection.board(listOf(admitted), addons),
                mapOf(spec.key to spec.drawEvidence))
                .flatMap { it.items }.filter { choice.allows(it.type.id) }.distinctBy { it.type to it.id }
            val cursor = CatalogCursor(mounted, spec, page, previous)
            currentCoroutineContext().ensureActive()
            return mounted.publish(slot, read.owner, listOf(page)) {
                check(current())
                HomeCataloguePage(livePolicy(read).generalItems(items), ::current, if (cursor.more) suspend { attempt { fetch(cursor) } } else null)
            }
        }
        fetch(null)
    }

    private class XperienceDescriptorFault : Exception()
    private class XperienceIdentityBudget {
        // Existing native/source JSON bound, not a new small manifest-ID/URL quota.
        private var remaining = OHJson.MAX
        fun admit(id: String) {
            var count = 0
            var index = 0
            while (index < id.length) {
                val first = id[index]
                val width = when {
                    Character.isHighSurrogate(first) -> {
                        require(index + 1 < id.length && Character.isLowSurrogate(id[index + 1])) { "Invalid installed registry" }
                        index += 2; 4
                    }
                    Character.isLowSurrogate(first) -> throw IllegalArgumentException("Invalid installed registry")
                    else -> { index++; if (first.code < 128) 1 else if (first.code < 2048) 2 else 3 }
                }
                require(count <= remaining - width) { "Invalid installed registry" }
                count += width
            }
            require(id.isNotBlank() && count < remaining) { "Invalid installed registry" }
            remaining -= count + 1
        }
    }
    private fun xperienceString(value: Any?): String {
        val text = value as? String ?: throw XperienceDescriptorFault()
        if (text.isEmpty()) throw XperienceDescriptorFault()
        var index = 0
        while (index < text.length) {
            val char = text[index++]
            if (Character.isHighSurrogate(char)) {
                if (index >= text.length || !Character.isLowSurrogate(text[index++])) throw XperienceDescriptorFault()
            } else if (Character.isLowSurrogate(char)) throw XperienceDescriptorFault()
        }
        return text
    }
    private fun xperienceCandidate(id: String, transport: String, catalogs: List<XperienceAddonBinding.Catalog>): XperienceAddonBinding.Candidate {
        // Catch only this pure factory's documented input rejection, not repository/JNI,
        // programmer, cancellation, linkage or memory failures from a wider operation.
        return try { XperienceAddonBinding.Candidate.fromInstalled(XperienceAddonBinding.InstalledDescriptor(id, transport, catalogs)) }
        catch (_: IllegalArgumentException) { throw XperienceDescriptorFault() }
    }
    private fun xperienceCatalogs(
        manifest: JSONObject, options: MutableMap<XperienceAddonBinding.Catalog, Set<String>>,
    ): List<XperienceAddonBinding.Catalog> {
        val catalogs = manifest.opt("catalogs") as? JSONArray ?: throw XperienceDescriptorFault()
        return (0 until catalogs.length()).mapNotNull { index ->
            val catalog = catalogs.opt(index) as? JSONObject ?: throw XperienceDescriptorFault()
            val type = xperienceString(catalog.opt("type"))
            val id = xperienceString(catalog.opt("id"))
            val supported = mutableSetOf<String>()
            var declaredGenres: Set<String>? = null
            val required = mutableSetOf<String>()
            if (catalog.has("extra")) {
                val extras = catalog.opt("extra") as? JSONArray ?: throw XperienceDescriptorFault()
                for (at in 0 until extras.length()) {
                    val extra = extras.opt(at) as? JSONObject ?: throw XperienceDescriptorFault()
                    val name = xperienceString(extra.opt("name"))
                    if (name == "genre") {
                        if (name in supported) declaredGenres = emptySet()
                        else if (extra.has("options")) {
                            declaredGenres = try {
                                val values = extra.optJSONArray("options") ?: throw XperienceDescriptorFault()
                                (0 until values.length()).mapTo(hashSetOf()) { xperienceString(values.opt(it)) }
                            } catch (_: XperienceDescriptorFault) {
                                // An unusable option list cannot disable unrelated catalogues on the same installation.
                                emptySet()
                            }
                        }
                    }
                    supported.add(name)
                    if (extra.has("isRequired")) {
                        val needed = extra.opt("isRequired") as? Boolean ?: throw XperienceDescriptorFault()
                        if (needed) required.add(name)
                    }
                }
            }
            for ((key, needed) in listOf("extraSupported" to false, "extraRequired" to true)) {
                if (catalog.has(key)) {
                    val extras = catalog.opt(key) as? JSONArray ?: throw XperienceDescriptorFault()
                    for (at in 0 until extras.length()) {
                        val name = xperienceString(extras.opt(at))
                        if (needed) required.add(name) else supported.add(name)
                    }
                }
            }
            if (required.any { it != "genre" } || !HomeCatalogueSource.catalogAllowed(manifest, type)) return@mapNotNull null
            XperienceAddonBinding.Catalog(type, id, "genre" in supported || "genre" in required,
                "genre" in required, "skip" in supported).also { spec ->
                declaredGenres?.let { options[spec] = it }
            }
        }
    }
    private fun projectXperienceCandidates(
        read: VortxNativeRead,
        descriptors: List<JSONObject>,
    ): XperienceInstalledCatalogSnapshot {
        data class Identified(val descriptor: JSONObject, val manifest: JSONObject, val id: String)
        val budget = XperienceIdentityBudget()
        // Missing/malformed/scalar-invalid or unbounded identity is global denial, even
        // when some earlier descriptors happened to be usable. No partial capture escapes.
        val identified = descriptors.map { descriptor ->
            val manifest = descriptor.opt("manifest") as? JSONObject
                ?: throw IllegalArgumentException("Invalid installed registry")
            val id = manifest.opt("id") as? String ?: throw IllegalArgumentException("Invalid installed registry")
            budget.admit(id)
            Identified(descriptor, manifest, id)
        }
        val disabled = NativeAddonPreferences.disabled(read)
        val order = NativeAddonPreferences.order(read)
        val pairings = mutableListOf<Pair<XperienceAddonBinding.Candidate, VortxResourceAddon>>()
        val options = java.util.IdentityHashMap<XperienceAddonBinding.Catalog, Set<String>>()
        val rejectedIDs = mutableSetOf<String>()
        val rejectedConfigurations = mutableMapOf<String, MutableSet<String>>()
        for (entry in identified) {
            val url = entry.descriptor.opt("transportUrl") as? String
            // Existing profile visibility/order policy only. This normalized preference key
            // is never a manifest identity, configured request endpoint, or candidate pairing.
            if (url != null && AddonOrder.normalize(url) in disabled) continue
            // No catalogs means no endpoint. It is not a malformed catalog sibling.
            if (!entry.manifest.has("catalogs")) continue
            var transportIdentity: XperienceAddonBinding.Candidate? = null
            try {
                if (url == null) throw XperienceDescriptorFault()
                transportIdentity = xperienceCandidate(entry.id, url, emptyList())
                val candidate = xperienceCandidate(entry.id, url, xperienceCatalogs(entry.manifest, options))
                val addon = VortxResourceAddon.fromTransportUrl(url, entry.manifest.toString())
                pairings.add(candidate to addon)
            } catch (_: XperienceDescriptorFault) {
                rejectedIDs.add(entry.id)
                transportIdentity?.transportFingerprint?.let { fingerprint ->
                    rejectedConfigurations.getOrPut(entry.id) { mutableSetOf() }.add(fingerprint)
                }
            }
        }
        val ordered = if (order == null) pairings else pairings.sortedBy { (_, addon) ->
            order.indexOf(AddonOrder.normalize(addon.transportUrl)).let { if (it < 0) Int.MAX_VALUE else it }
        }
        return XperienceInstalledCatalogSnapshot.capture(read.owner, addonOwner(read), ordered, rejectedIDs, rejectedConfigurations, options)
    }
    private fun canLoad(spec: CatalogSpec, extras: Set<String>) =
        spec.extras.none { it.optBoolean("isRequired") && it.getString("name") !in extras } &&
            spec.catalog.optJSONArray("extraRequired")?.strings().orEmpty().all { it in extras }
    private fun parental(read: VortxNativeRead): Boolean = profile(read).getJSONObject("parental").let {
        it.getBoolean("kids") || (!it.isNull("maturityCeiling") && it.has("maturityCeiling"))
    }
    private fun policyPage(page: VortxResourceSnapshot, read: VortxNativeRead, slot: String,
                           completed: List<VortxResourceSnapshot>, ticket: java.util.UUID? = null): VortxResourceSnapshot {
        if (!parental(read)) return page
        // Keep the existing generic path's provider resampling behavior unchanged.
        return policyPageUsing({ session() }, page, read, slot, completed, ticket)
    }

    /** Exact-session overload for operations that must not sample sessionProvider after suspension. */
    private fun policyPage(session: VortxNativeSession, page: VortxResourceSnapshot, read: VortxNativeRead, slot: String,
                           completed: List<VortxResourceSnapshot>, ticket: java.util.UUID? = null): VortxResourceSnapshot {
        if (!parental(read)) return page
        return policyPageUsing({ session }, page, read, slot, completed, ticket)
    }

    private fun policyPageUsing(currentSession: () -> VortxNativeSession, page: VortxResourceSnapshot, read: VortxNativeRead,
                                slot: String, completed: List<VortxResourceSnapshot>, ticket: java.util.UUID? = null): VortxResourceSnapshot {
        // A completed load can be superseded while its caller parses. Policy evidence is itself
        // publication: fence the complete admission/revocation, including blocked/null outcomes.
        return currentSession().publish(slot, read.owner, completed, ticket) {
        val kind = when (page.request.resource) {
            VortxResourceRequest.Resource.CATALOG -> "catalog"
            VortxResourceRequest.Resource.META -> "meta"
            else -> error("Parental metadata evidence required")
        }
        page.copy(groups = page.groups.map { group ->
            if (group.status != "ready") return@map group
            val raw = JSONObject(requireNotNull(group.contentJson))
            if (kind == "meta" && !raw.isNull("meta")) {
                val value = raw.getJSONObject("meta")
                require(value.getString("id") == page.request.id && value.getString("type") == page.request.type) { "Native metadata identity mismatch" }
            }
            if (kind == "catalog") {
                val identities = raw.getJSONArray("metas").objects().map { it.getString("type") to it.getString("id") }
                require(identities.distinct().size == identities.size) { "Ambiguous parental catalog identity" }
            }
            val response = if (kind == "meta" && raw.isNull("meta")) JSONObject().put("kind", kind).put("meta", JSONObject.NULL)
            else currentSession().resolve(JSONObject().put("kind", kind).also {
                if (kind == "catalog") it.put("metas", raw.getJSONArray("metas"))
                else it.put("meta", raw.get("meta"))
            }, read.owner)
            check(response.getString("kind") == kind) { "Native parental projection unavailable" }
            val field = if (kind == "catalog") "metas" else "meta"
            // The policy DTO may omit provider extensions (notably embedded streams). Use it
            // only as an admission decision; retain the exact approved provider object.
            val allowed: Any = if (kind == "meta") {
                if (response.isNull("meta")) JSONObject.NULL else raw.get("meta")
            } else {
                val ids = response.getJSONArray("metas").objects().map { it.getString("type") to it.getString("id") }.toSet()
                JSONArray(raw.getJSONArray("metas").objects().filter { (it.getString("type") to it.getString("id")) in ids })
            }
            val admitted = when (allowed) {
                is JSONObject -> setOf(allowed.getString("type") to allowed.getString("id"))
                is JSONArray -> allowed.objects().map { it.getString("type") to it.getString("id") }.toSet()
                else -> emptySet()
            }
            val observed = if (kind == "meta") setOf(page.request.type to page.request.id) else
                raw.getJSONArray("metas").objects().map { it.getString("type") to it.getString("id") }.toSet()
            currentSession().owned(read.owner) { synchronized(this) {
                val prior = admittedResources?.takeIf { it.first.sameSource(read.owner) }?.second.orEmpty()
                admittedResources = read.owner to (prior - observed + admitted).takeLastBounded(20_000)
                detailCache.entries.removeAll { (identity, entry) -> entry.first.sameViewer(read.owner) &&
                    (identity.first.id to identity.second) in (observed - admitted) }
            } }
            group.copy(contentJson = JSONObject(raw.toString()).put(field, allowed).toString())
        })
        }
    }
    private fun <T> Set<T>.takeLastBounded(size: Int): Set<T> = if (this.size <= size) this else toList().takeLast(size).toSet()
    private fun board(pages: List<VortxResourceSnapshot>, addons: List<VortxResourceAddon>, read: VortxNativeRead, slot: String) =
        VortxResourceProjection.board(pages.map { policyPage(it, read, slot, pages) }, addons)
    private fun rawCount(page: VortxResourceSnapshot) = page.groups.sumOf { it.items(page.request.resource).size }
    private fun visibleLocal(
        entries: List<MetaItem>, read: VortxNativeRead, original: VortxNativeSession? = null,
        liveBoard: Boolean = false,
    ): List<MetaItem> {
        val items = if (liveBoard) entries else livePolicy(read).storedItems(entries)
        if (!parental(read) || items.isEmpty()) return items
        // Library/watch records deliberately do not invent a certification. Unknown is blocked by
        // the same kernel policy until authenticated provider metadata supplies evidence.
        val raw = JSONArray(items.map { JSONObject().put("id", it.id).put("type", it.type.id).put("name", it.name) })
        val allowed = (original ?: session()).resolve(JSONObject().put("kind", "catalog").put("metas", raw), read.owner)
        check(allowed.getString("kind") == "catalog")
        val cached = synchronized(this) { detailCache.values.filter { it.first == read.owner }.map { it.second.type.id to it.second.id }.toSet() +
            admittedResources?.takeIf { it.first.sameSource(read.owner) }?.second.orEmpty() }
        val identities = allowed.getJSONArray("metas").objects().map { it.getString("type") to it.getString("id") }.toSet() + cached
        return items.filter { (it.type.id to it.id) in identities }
    }
    private fun owner(value: VortxNativeOwner) = ContinueWatchingOwner(value.profileID, value.scope.digest, value.scope.accountID, true, value.revision)
    override fun continueWatchingOwner() = runCatching { owner(session().playbackOwner()) }.getOrDefault(unavailableOwner)

    /** Read the owner’s local policy and only its already approved metadata. No add-on request. */
    internal suspend fun downloadedPlaybackPolicy(
        targets: List<PlaybackContext>,
        token: PlaybackOwnerToken,
    ): DownloadedPlaybackPolicy? = attempt {
        check(PlaybackOwnerEpoch.isCurrent(token))
        val session = session()
        val read = session.read()
        val capturedOwner = read.owner
        session.owned(capturedOwner) {
            check(PlaybackOwnerEpoch.isCurrent(token) && sessionProvider() === session)
            val restricted = parental(read)
            val permitted = targets.filterTo(mutableSetOf()) { target ->
                target.owner.profileId == read.owner.profileID &&
                    (!restricted || nativePlaybackIdentityCanRecord(target) &&
                        hasApprovedPlaybackMetadata(read, target, strictEpisode = true))
            }
            val witness = DownloadedPolicyWitness {
                runCatching {
                    sessionProvider() === session && session.acceptsMediaOwner(capturedOwner) &&
                        (!restricted || session.acceptsSelectionOwner(capturedOwner))
                }.getOrDefault(false)
            }
            DownloadedPlaybackPolicy(restricted, permitted, witness)
        }
    }.getOrNull()

    /** Query the local kernel only. The token predates the download probe and cannot be replaced. */
    internal suspend fun downloadedResumePositionMs(
        context: PlaybackContext,
        token: PlaybackOwnerToken,
        continueWatchingMs: Long? = null,
    ): Long = attempt {
        check(PlaybackOwnerEpoch.isCurrent(token))
        val session = session()
        val read = session.read()
        check(read.owner.profileID == context.owner.profileId)
        session.owned(read.owner) {
            check(PlaybackOwnerEpoch.isCurrent(token))
            check(!parental(read) || hasApprovedPlaybackMetadata(read, context, strictEpisode = true))
            val reply = session.resolve(JSONObject().put("kind", "resume_point").put("id", context.videoId), read.owner)
            check(reply.getString("kind") == "resume_point")
            val resume = reply.optJSONObject("resume") ?: return@owned 0L
            playableDownloadResumeMs(resume.getLong("offsetMs"), resume.getLong("durationMs"), continueWatchingMs)
        }
    }.getOrDefault(0L)

    override fun admitClientHomeRows(rows: List<Catalog>, expectedOwner: ContinueWatchingOwner): Result<List<Catalog>> = runCatching {
        val session = session(); val read = session.read()
        check(owner(read.owner) == expectedOwner) { "Native client rail owner changed" }
        session.owned(read.owner) { rows.map { row ->
            // Exact Live publication checks compare the whole source. Its display projection and
            // selections are independently restricted by LiveStationBoard and LiveViewModel.
            row.copy(items = visibleLocal(row.items, read, liveBoard = row.type?.let(LiveTypes::contains) == true))
        } }
    }

    private fun savedItems(read: VortxNativeRead): List<MetaItem> = library(read).getJSONArray("items").objects().filter {
        it.getString("kind") == "standard"
    }.map(::nativeSavedLibraryItem)
    /** An alert may use current, unrestricted saves only. Never infer follows from playback history. */
    internal fun episodeReminderSeries(mount: Any, profileId: String): List<MetaItem>? {
        val current = session()
        check(current === mount)
        return current.withCurrentRead { read ->
            check(read.owner.profileID == profileId)
            if (parental(read)) null else livePolicy(read).generalItems(savedItems(read)).episodeReminderSeries()
        }
    }

    /** Library also lists unsaved history. A mix can use only live, visible series bookmarks. */
    internal suspend fun savedSeriesForMix(expected: ContinueWatchingOwner): Result<List<MetaItem>> = attempt {
        val original = session()
        val read = original.read()
        check(owner(read.owner) == expected)
        val visible = visibleLocal(savedItems(read).filter { it.type == MediaType.SERIES }, read, original)
        original.owned(read.owner) {
            check(sessionProvider() === original)
            visible
        }
    }

    /** The materialized library contains live saves. The Library screen also appends viewing
     * history, which must never imply a bookmark. Only the admitted mount may supply these keys. */
    internal fun savedPosterUpdates(mount: Any, profileId: String): Flow<Set<Pair<String, String>>> {
        val original = mount as? VortxNativeSession ?: return flowOf(emptySet())
        return kotlinx.coroutines.flow.channelFlow<Set<Pair<String, String>>> {
            sessionChanges.collectLatest {
                if (runCatching { session() }.getOrNull() !== original) {
                    send(emptySet())
                    return@collectLatest
                }
                original.updates.collect { revision ->
                    val keys = try {
                        val live: Set<Pair<String, String>> = original.withCurrentRead { read ->
                            if (read.owner.profileID != profileId || parental(read)) return@withCurrentRead emptySet()
                            library(read).getJSONArray("items").objects().filter { it.getString("kind") == "standard" }
                                .mapTo(hashSetOf()) { it.getString("type") to it.getString("id") }
                        }
                        if (session() === original && original.updates.value == revision) live else emptySet()
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        emptySet()
                    }
                    send(keys)
                }
            }
        }.distinctUntilChanged().flowOn(Dispatchers.IO)
    }

    internal class HomeWatchAdmission(val history: HomeWatchHistory, val current: () -> Boolean)

    /** Native snapshots and installed-file checks stay on IO. Compose can only retire this exact result. */
    internal fun homeWatchUpdates(
        expected: ContinueWatchingOwner, options: HomeWatchOptions, admits: (Any, String) -> Boolean,
    ): Flow<HomeWatchAdmission?> = kotlinx.coroutines.flow.channelFlow {
        sessionChanges.collectLatest {
            val mounted = runCatching { session() }.getOrNull()
            if (mounted == null || !admits(mounted, expected.profileId)) {
                send(null)
                return@collectLatest
            }
            mounted.updates.collectLatest { revision ->
                val admitted = try {
                    check(admits(mounted, expected.profileId))
                    val read = mounted.read()
                    val native = read.owner
                    check(owner(native) == expected && !parental(read))
                    val history = if (!options.needsHistory) HomeWatchHistory() else {
                        val removals = read.state.optJSONObject("nativeSync")?.optJSONObject("libraries")
                            ?.optJSONObject(expected.profileId)?.optJSONObject("records")
                        HomeWatchHistory.from(playback(read, mounted), options.recent) { kind, id ->
                            removals?.optJSONObject("$kind:$id")?.optLong("removedAt", 0L) ?: 0L
                        }
                    }
                    check(session() === mounted && mounted.acceptsSourceOwner(native))
                    HomeWatchAdmission(history) {
                        mounted.sourceGenerationMatches(native) && admits(mounted, expected.profileId)
                    }.takeIf { it.current() }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    null
                }
                if (mounted.updates.value == revision) send(admitted)
            }
        }
    }.flowOn(Dispatchers.IO)

    private fun cw(read: VortxNativeRead): List<MetaItem> {
        val membership = lastStreams?.observeMembership(owner(read.owner))
        val saved = savedItems(read).groupBy(MetaItem::id)
        val projection = playback(read)
        val watched = projection.optJSONObject("watchedVideoIdsByTitle")
        val rows = projection.getJSONArray("continueWatching").objects().map { row ->
            nativeContinueWatchingItem(row, saved[row.optString("metaId")].orEmpty())
        }
        // Reconcile before parental and layout filtering. Device hints must never block the rail.
        if (membership != null) runCatching { membership(rows) }
        return visibleLocal(rows, read).map { item ->
            val timing = item.continueTiming ?: return@map item
            if (item.type != MediaType.SERIES) return@map item
            val schedule = synchronized(this) {
                detailCache[item.type to item.id]?.takeIf { it.first.sameInstallations(read.owner) }?.second?.continueSchedule
            } ?: return@map item
            item.copy(continueTiming = timing.withSchedule(item, schedule, watched))
        }
    }
    private fun playback(read: VortxNativeRead, captured: VortxNativeSession = session()): JSONObject = captured.resolve(
        JSONObject().put("kind", "profile_playback").put("profileId", read.owner.profileID), read.owner).checkedPlayback(read)
    private fun JSONObject.checkedPlayback(read: VortxNativeRead): JSONObject = also {
        check(it.getString("kind") == "profile_playback" && it.getString("profileId") == read.owner.profileID) { "Native playback projection unavailable" }
    }
    override suspend fun continueWatchingSnapshot(expectedOwner: ContinueWatchingOwner) = attempt {
        val session = session(); val read = session.read()
        check(owner(read.owner) == expectedOwner) { "Native owner changed" }
        session.owned(read.owner) { ContinueWatchingSnapshot(expectedOwner, cw(read)) }
    }
    override suspend fun playbackHistorySnapshot(expectedOwner: ContinueWatchingOwner) = attempt {
        val session = session(); val read = session.read()
        check(owner(read.owner) == expectedOwner) { "Native history owner changed" }
        session.owned(read.owner) {
            val saved = savedItems(read)
            val projection = playback(read)
            // Kernel history is completed watches; active partial playback is a separate lane.
            // Both are viewing evidence, unlike saved library membership alone.
            val records = projection.getJSONArray("history").objects() + projection.getJSONArray("continueWatching").objects()
            val items = records.sortedByDescending { it.getLong("updatedAt") }.map { item ->
                val id = item.getString("metaId")
                val matches = saved.filter { it.id == id }
                check(matches.size <= 1) { "Ambiguous native history media identity" }
                val type = item.optStringOrNull("type")?.let(MediaType::fromId) ?: matches.singleOrNull()?.type
                    ?: if (item.optStringOrNull("videoId")?.let { it != id } == true) MediaType.SERIES else MediaType.MOVIE
                val offset = item.getLong("offsetMs"); val duration = item.getLong("durationMs")
                MetaItem(id, type, item.getString("name"), poster = item.optStringOrNull("poster") ?: matches.singleOrNull()?.poster,
                    liveEvidence = item.liveTitleEvidence() || matches.singleOrNull()?.liveEvidence == true,
                    liveAliases = item.liveAliases() + matches.singleOrNull()?.liveAliases.orEmpty(),
                    watched = item.getBoolean("watched"), resumeSeconds = offset / 1000.0,
                    progress = if (duration > 0) (offset.toFloat() / duration).coerceIn(0f, 1f) else 0f)
            }.distinctBy { it.type to it.id }
            ContinueWatchingSnapshot(expectedOwner, visibleLocal(items, read))
        }
    }
    override suspend fun home() = attempt {
        val mounted = session()
        val viewer = owner(mounted.playbackOwner())
        val rows = loadHome(refresh = true).getOrThrow()
        check(sessionProvider() === mounted && continueWatchingOwner() == viewer) { "Native board changed" }
        livePolicy(viewer).generalRows(rows)
    }

    private suspend fun loadHome(refresh: Boolean): Result<List<Catalog>> = attempt {
        val session = session()
        val (read, selection) = session.withCurrentRead { read ->
            check(sessionProvider() === session)
            read to synchronized(this) {
                val existing = homeSelection
                if (!refresh && existing != null && existing.matches(session, read.owner)) existing
                else HomeLoad(session, read.owner, parental(read)).also {
                    homePages.clear()
                    homeSelection = it
                    liveGroups?.let { before ->
                        val viewer = owner(read.owner)
                        val rules = liveLocks?.read(viewer.accountSlot)?.rules
                        liveGroups = if (rules != null && rules.protected) {
                            val previous = before.policy(rules, session, viewer, it.update)
                            LiveGroupPublication(session, viewer, it.update, emptyList(), previous)
                        } else null
                        if (rules?.protected == true) liveLocks.membershipChanged()
                    }
                }
            }
        }
        selection.gate.withLock {
            session.owned(read.owner) {
                check(sessionProvider() === session && selection.matches(session, read.owner))
                val cached = synchronized(this) {
                    check(homeSelection === selection)
                    if (selection.ready) homePages.values.map { it.catalog } else null
                }
                if (cached != null) return@owned listOf(Catalog("continue", "Continue Watching", cw(read))) + cached
                null
            } ?: fetchHome(session, read, selection).also { if (refresh) homePageChanges.tryEmit(Unit) }
        }
    }

    private suspend fun fetchHome(session: VortxNativeSession, read: VortxNativeRead, selection: HomeLoad): List<Catalog> {
        val specs = catalogs(read).filter { canLoad(it, emptySet()) }
        val pages = session.load("board", read.owner, specs.map { it.request() to listOf(it.addon) })
        val parsedRows = EngineState.parseHomeCatalogs(board(pages, registry(read), read, "board"),
            specs.associate { it.key to it.drawEvidence }, specs.associate { it.key to it.title }).associateBy { it.id }
        val rows = specs.zip(pages).mapNotNull { (spec, page) ->
            val cursor = CatalogCursor(session, spec, page)
            val failed = page.groups.isNotEmpty() && page.groups.none { it.status == "ready" }
            // Keep a source-scoped action for policy-hidden pages and initial failures.
            val row = parsedRows[spec.key] ?: if (cursor.more || failed) {
                Catalog(spec.key, spec.title, emptyList(), type = spec.type)
            } else return@mapNotNull null
            HomePage(read.owner, spec, row.copy(hasNextPage = cursor.more || failed, pageGeneration = cursor.generation,
                pagePrompt = if (failed) CatalogPagePrompt.RETRY else null), cursor)
        }
        return session.publish("board", read.owner, pages) {
            check(sessionProvider() === session && selection.matches(session, read.owner))
            synchronized(this) {
                check(homeSelection === selection)
                rows.forEach { homePages[it.catalog.id] = it }
                selection.ready = true
                publishGroups(session, selection)
            }
            val current = Catalog("continue", "Continue Watching", cw(session.read()))
            listOf(current) + rows.map { it.catalog }
        }
    }
    override fun homeUpdates(): Flow<HomeUpdate> {
        val store = liveLocks ?: return liveBoardUpdates()
        return liveBoardUpdates().combine(store.contentChanges) { update, _ ->
            update.copy(rows = livePolicy(update.owner).generalRows(update.rows))
        }.flowOn(Dispatchers.Default)
    }

    /** Only the Live projector receives the complete board needed to resolve group membership. */
    internal fun liveBoardUpdates(): Flow<HomeUpdate> = kotlinx.coroutines.flow.channelFlow {
        sessionChanges.collectLatest {
            val session = runCatching { session() }.getOrNull()
            if (session == null) {
                send(HomeUpdate(emptyList(), profileId = unavailableOwner.profileId, authoritative = true, owner = unavailableOwner))
                return@collectLatest
            }
            merge(session.updates.map { Unit }, homePageChanges).collectLatest update@ {
                val (read, revision) = runCatching { session.withCurrentRead { it to session.updates.value } }.getOrNull() ?: return@update
                val result = loadHome(refresh = false)
                if (!runCatching { sessionProvider() === session && session.accepts(read.owner) &&
                        session.updates.value == revision }.getOrDefault(false)) return@update
                send(HomeUpdate(result.getOrThrow(), read.owner.revision, revision, read.owner.profileID, true, owner(read.owner)))
            }
        }
    }
    override fun ctxUpdates(): Flow<Unit> = kotlinx.coroutines.flow.channelFlow { sessionChanges.collectLatest {
        val session = runCatching { session() }.getOrNull() ?: return@collectLatest
        session.updates.collect {
            if (runCatching { check(sessionProvider() === session); session.read() }.isSuccess) send(Unit)
        }
    } }
    override suspend fun loadHomeRowNextPage(catalog: Catalog) = attempt {
        val session = session(); val read = session.read()
        val previous = synchronized(this) {
            val entry = homePages[catalog.id] ?: return@attempt Unit
            check(entry.owner.sameSource(read.owner) && entry.cursor.mount.get() === session) { "Native catalog changed" }
            if (!entry.catalog.hasNextPage || entry.cursor.loading || entry.catalog.pageGeneration != catalog.pageGeneration) return@attempt Unit
            entry.cursor.loading = true
            entry
        }
        val slot = "board:${catalog.id}"
        try {
            val extra = if (previous.cursor.offset == 0) emptyList() else listOf("skip" to previous.cursor.offset.toString())
            val page = session.load(slot, read.owner, listOf(previous.spec.request(extra) to listOf(previous.spec.addon))).single()
            requireSettled(page)
            val next = EngineState.parseHomeCatalogs(board(listOf(page), listOf(previous.spec.addon), read, slot),
                mapOf(previous.spec.key to previous.spec.drawEvidence)).flatMap { it.items }
            val cursor = CatalogCursor(session, previous.spec, page, previous.cursor)
            val items = com.vortx.android.home.mergeHomePreviews(previous.catalog.items, next)
            val updated = previous.catalog.copy(items = items, hasNextPage = cursor.more, pageGeneration = cursor.generation,
                pagePrompt = if (cursor.more && items.size == previous.catalog.items.size) CatalogPagePrompt.CONTINUE else null)
            session.publish(slot, read.owner, listOf(page)) {
                synchronized(this) {
                    check(sessionProvider() === session && homePages[catalog.id] === previous) { "Native catalog reload superseded page" }
                    val selection = checkNotNull(homeSelection)
                    check(selection.matches(session, read.owner)) { "Native catalog changed" }
                    homePages[catalog.id] = previous.copy(catalog = updated, cursor = cursor)
                    if (LiveTypes.contains(updated.type.orEmpty()) || next.any { it.liveAliases.isNotEmpty() })
                        publishGroups(session, selection)
                }
                homePageChanges.tryEmit(Unit)
            }
            Unit
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            // Preserve the exact cursor but retire any queued end event from the previous render.
            session.owned(read.owner) {
                synchronized(this) {
                    if (sessionProvider() === session && homePages[catalog.id] === previous) {
                        homePages[catalog.id] = previous.copy(catalog = previous.catalog.copy(
                            pageGeneration = java.util.UUID.randomUUID(), pagePrompt = CatalogPagePrompt.RETRY))
                        homePageChanges.tryEmit(Unit)
                    }
                }
            }
            throw error
        } finally { synchronized(this) { previous.cursor.loading = false } }
    }
    override suspend fun loadMoreHomeRows() = attempt { session(); Unit } // all available catalogs already loaded
    override suspend fun ensureLiveCatalogsLoaded() = loadHome(refresh = false).map { true }

    override suspend fun discover(requestJson: String?): Result<DiscoverResult> = attempt {
        val session = session(); val read = session.read(); val specs = discoverable(read)
        val selection = synchronized(this) {
            discoverPage = null
            java.util.UUID.randomUUID().also { discoverSelection = it }
        }
        if (specs.isEmpty()) {
            val empty = session.load("discover", read.owner, emptyList())
            return@attempt session.publish("discover", read.owner, empty) { DiscoverResult() }
        }
        val wire = requestJson?.let(::JSONObject)
        val spec = if (wire == null) specs.firstOrNull { canLoad(it, emptySet()) } ?: unsupported("required catalog selection")
            else specs.single { it.addon.id == wire.getString("addon") && it.type == wire.getJSONObject("request").getString("type") && it.id == wire.getJSONObject("request").getString("id") }
        val extras = wire?.getJSONObject("request")?.getJSONArray("extra")?.let { array -> (0 until array.length()).map {
            array.getJSONArray(it).let { pair -> pair.getString(0) to pair.getString(1) }
        } } ?: emptyList()
        require(extras.all { spec.accepts(it.first, it.second) && it.first != "skip" && it.first != "search" } && extras.map { it.first }.distinct().size == extras.size)
        check(canLoad(spec, extras.map { it.first }.toSet())) { "Catalog requires a selection" }
        val page = session.load("discover", read.owner, listOf(spec.request(extras) to listOf(spec.addon))).single()
        requireSettled(page)
        val items = livePolicy(read).generalItems(EngineState.parseDiscoverCatalogs(
            board(listOf(page), listOf(spec.addon), read, "discover"), spec.drawEvidence).flatMap { it.items })
        val cursor = CatalogCursor(session, spec, page)
        session.publish("discover", read.owner, listOf(page)) {
            synchronized(this) {
                check(sessionProvider() === session && discoverSelection == selection)
                discoverPage = DiscoverPage(read.owner, spec, extras, items, cursor)
            }
            DiscoverResult(items, discoverFilters(specs, spec, extras, cursor),
                spec.drawRow, owner(read.owner))
        }
    }

    override suspend fun discoverNextPage() = continueDiscover(null)
    override suspend fun discoverNextPage(pageGeneration: java.util.UUID) = continueDiscover(pageGeneration)

    private suspend fun continueDiscover(expected: java.util.UUID?): Result<DiscoverResult> = attempt {
        val session = session()
        val read = session.read()
        val previous = synchronized(this) {
            val entry = requireNotNull(discoverPage)
            check(entry.owner.sameSource(read.owner) && entry.cursor.mount.get() === session) { "Native owner changed" }
            check(expected == null || entry.cursor.generation == expected) { "Catalog selection changed" }
            check(!entry.cursor.loading) { "Catalog page already loading" }
            entry.cursor.loading = entry.cursor.more
            entry
        }
        val visible = discoverable(read)
        check(visible.any { it.key == previous.spec.key }) { "Catalogue unavailable" }
        if (!previous.cursor.more) return@attempt DiscoverResult(livePolicy(read).generalItems(previous.items),
            discoverFilters(visible, previous.spec, previous.extra, previous.cursor),
            previous.spec.drawRow, owner(read.owner))
        try {
            val request = previous.spec.request(previous.extra + ("skip" to previous.cursor.offset.toString()))
            val page = session.load("discover", read.owner, listOf(request to listOf(previous.spec.addon))).single()
            requireSettled(page)
            val next = EngineState.parseDiscoverCatalogs(board(listOf(page), listOf(previous.spec.addon), read, "discover"),
                previous.spec.drawEvidence).flatMap { it.items }
            val items = livePolicy(read).generalItems(com.vortx.android.model.mergeDiscoverPreviews(previous.items + next))
            val cursor = CatalogCursor(session, previous.spec, page, previous.cursor)
            session.publish("discover", read.owner, listOf(page)) {
                synchronized(this) {
                    check(sessionProvider() === session && discoverPage === previous)
                    discoverPage = previous.copy(items = items, cursor = cursor)
                }
                DiscoverResult(items, discoverFilters(visible, previous.spec, previous.extra, cursor),
                    previous.spec.drawRow, owner(read.owner))
            }
        } finally { synchronized(this) { previous.cursor.loading = false } }
    }
    private fun discoverFilters(specs: List<CatalogSpec>, selected: CatalogSpec, extra: List<Pair<String, String>>, cursor: CatalogCursor): DiscoverFilters {
        val visible = specs.filter { canLoad(it, emptySet()) || it === selected }
        val genres = selected.extras.find { it.getString("name") == "genre" }?.optJSONArray("options")?.strings().orEmpty()
        return DiscoverFilters(
            types = visible.distinctBy { it.type }.map { DiscoverTypeOption(it.type, it.type == selected.type, it.wire()) },
            catalogs = visible.filter { it.type == selected.type }.map { DiscoverCatalogOption(it.title, it.key == selected.key, it.wire()) },
            genres = genres.map { genre -> DiscoverGenreOption(genre, extra.contains("genre" to genre), selected.wire(listOf("genre" to genre))) },
            hasNextPage = cursor.more, pageGeneration = cursor.generation)
    }
    private fun searchChoice(owner: VortxNativeOwner, addon: VortxResourceAddon): AddonSearchChoice {
        val store = addonSearch ?: return AddonSearchChoice()
        return try { store.read(owner, addon.id) ?: AddonSearchChoice.none }
        catch (_: Exception) { AddonSearchChoice.none }
    }

    /** The two title-match fallbacks use only the fixed public top catalog. Never grant them
     * a different configured installation, owner, or an implicit search of every provider. */
    internal suspend fun titleSearch(): TitleSearchAccess? {
        val viewer = captureSearchViewer?.invoke()
        return attempt {
            val mounted = session()
            val read = mounted.read()
            val revision = mounted.searchChanges.value
            fun current() = mounted.searchChanges.value === revision && mounted.retainsPlaybackOwner(read.owner) &&
                viewer?.invoke(mounted, read.owner.profileID) != false && sessionProvider() === mounted
            if (!current() || parental(read)) return@attempt null
            val addon = registry(mounted, read).singleOrNull {
                it.transportUrl == "https://v3-cinemeta.strem.io/manifest.json"
            } ?: return@attempt null
            val choice = searchChoice(read.owner, addon)
            val available = catalogSpecs(addon, forSearch = true).filter { it.id == "top" && it.type in setOf("movie", "series") &&
                choice.allows(it.type) && canLoad(it, setOf("search")) }
            TitleSearchAccess(owner(read.owner)) { type, title ->
                runCatching {
                    current() && available.any { it.type == type && it.accepts("search", title) }
                }.getOrDefault(false)
            }
        }.getOrNull()
    }

    /** A cached Home row may suggest a title only while its original enabled installation still
     * owns it. This is a search-only projection. Home itself continues to show the complete row. */
    internal fun searchHomeUpdates(admits: SearchAdmission): Flow<HomeUpdate> = homeUpdates().map { update ->
        val mounted = session()
        val read = mounted.read()
        if (owner(read.owner) != update.owner || !admits(mounted, read.owner.profileID)) {
            return@map update.copy(rows = emptyList())
        }
        val choices = mutableMapOf<String, AddonSearchChoice>()
        val rows = update.rows.mapNotNull { row ->
            if (row.id == "continue") return@mapNotNull row
            val source = synchronized(this) { homePages[row.id] }?.takeIf {
                it.owner.sameSource(read.owner) && it.cursor.mount.get() === mounted && it.catalog.pageGeneration == row.pageGeneration
            }?.spec ?: return@mapNotNull null
            if (!HomeCatalogueSource.ordinarySearch(source.addon.transportUrl)) return@mapNotNull null
            val choice = choices.getOrPut(source.addon.id) { searchChoice(read.owner, source.addon) }
            if (!choice.allows(source.type)) null else row.copy(items = row.items.filter { choice.allows(it.type.id) })
        }
        update.copy(rows = if (admits(mounted, read.owner.profileID) && mounted.retainsPlaybackOwner(read.owner)) rows else emptyList())
    }.flowOn(Dispatchers.IO)

    /** Opt-in lookup only. Saved rows have no installation or verified age certificate. */
    internal fun searchSavedTitles(query: String, admits: SearchAdmission): Flow<SearchSavedTitles> = flow {
        val needle = normalizeForSuggestion(query)
        if (needle.length !in 2..160) {
            emit(SearchSavedTitles())
            return@flow
        }
        val original = session()
        val owner = original.read().owner
        val search = original.searchChanges.value
        val locks = liveLocks?.contentChanges?.value
        combine(sessionChanges, original.updates, original.searchChanges) { _, revision, _ -> revision }.collect { revision ->
            fun current() = runCatching {
                original.searchChanges.value === search && original.updates.value == revision &&
                    liveLocks?.contentChanges?.value === locks && sessionProvider() === original &&
                    original.retainsPlaybackOwner(owner) && admits(original, owner.profileID)
            }.getOrDefault(false)
            if (!current()) {
                emit(SearchSavedTitles())
                return@collect
            }
            val read = original.read()
            if (!read.owner.sameSource(owner) || parental(read)) {
                emit(SearchSavedTitles())
                return@collect
            }
            val matches = library(read).getJSONArray("items").objects().mapNotNull { row ->
                if (row.opt("kind") != "standard" || !SearchTitleFacts.visible(row) ||
                    row.opt("type") != "movie" && row.opt("type") != "series" || row.liveTitleEvidence() ||
                    (row.opt("id") as? String).isNullOrBlank() || (row.opt("name") as? String).isNullOrBlank()) return@mapNotNull null
                val facts = SearchTitleFacts.read(row, null, null, saved = true)
                if (needle !in normalizeForSuggestion(row.getString("name")) &&
                    facts.aliases.none { needle in normalizeForSuggestion(it) }) return@mapNotNull null
                nativeSavedLibraryItem(row).copy(searchFacts = facts)
            }
            val items = visibleLocal(matches, read, original)
            emit(if (current()) SearchSavedTitles(items, ::current) else SearchSavedTitles())
        }
    }.catch { emit(SearchSavedTitles()) }.flowOn(Dispatchers.IO)

    /** Suggestions read live bookmarks only. History and remote add-ons have separate admission rules. */
    override fun searchSuggestionUpdates(query: String): Flow<List<CoreSearchSuggestion>> {
        val needle = normalizeForSuggestion(query)
        if (needle.length < 2) return flowOf(emptyList())
        return flow {
            val original = session()
            var owner: VortxNativeOwner? = null
            combine(sessionChanges, original.updates) { _, revision -> revision }.collect { revision ->
                if (sessionProvider() !== original) {
                    emit(emptyList())
                    return@collect
                }
                val read = original.read()
                if (owner == null) owner = read.owner
                if (owner?.sameViewer(read.owner) != true) {
                    emit(emptyList())
                    return@collect
                }
                val matches = savedItems(read).filter { normalizeForSuggestion(it.name).contains(needle) }
                val hints = visibleLocal(matches, read, original).asSequence()
                    .distinctBy { normalizeForSuggestion(it.name) }
                    .take(MAX_SEARCH_SUGGESTIONS)
                    .map { CoreSearchSuggestion(it.id, it.name, it.type.id) }
                    .toList()
                val current = sessionProvider() === original && original.updates.value == revision &&
                    original.retainsPlaybackOwner(read.owner)
                emit(if (current) hints else emptyList())
            }
        }.catch { emit(emptyList()) }.distinctUntilChanged().flowOn(Dispatchers.IO)
    }

    override suspend fun search(query: String): Result<List<MetaItem>> {
        val updates = searchUpdates(query)
        return attempt {
            var result = emptyList<MetaItem>()
            updates.collect { (items, _) -> result = items }
            result
        }
    }
    override fun searchUpdates(query: String): Flow<Pair<List<MetaItem>, Boolean>> =
        searchSettlements(query, null, captureSearchViewer?.invoke()).map { it.items to it.loading }

    override fun searchPages(query: String, requests: Flow<SearchPageAction>, admits: SearchAdmission?): Flow<SearchPageSnapshot> =
        searchSettlements(query, requests, admits ?: captureSearchViewer?.invoke())

    internal fun searchVisiblePages(
        query: String, requests: Flow<SearchPageAction>, hidden: Set<String>, admits: SearchAdmission?,
    ) = searchSettlements(query, requests, admits ?: captureSearchViewer?.invoke(), hidden)

    private class SearchSource(index: Int, val spec: CatalogSpec, val cursor: CatalogCursor?, failed: Boolean, provider: String) {
        val action: SearchPageAction

        init {
            val catalog = spec.catalog.optStringOrNull("name")?.takeIf(HomeLayout::validName) ?: "Catalog ${index + 1}"
            val title = listOf(provider, catalog, spec.type).filter(String::isNotBlank).distinct().joinToString(" · ")
            action = SearchPageAction(java.util.UUID.randomUUID(), title, failed)
        }
    }

    /** Source state lives only in the collecting query. Legacy one-shot searches still terminate. */
    private fun searchSettlements(
        query: String, requests: Flow<SearchPageAction>?, admits: SearchAdmission?, hidden: Set<String> = emptySet(),
    ): Flow<SearchPageSnapshot> = flow {
        val session = session(); val read = session.read(); val text = query.trim()
        // A queued query may have crossed to a different mount during the dispatcher hop.
        val revision = session.searchChanges.value
        val protection = liveLocks?.contentChanges?.value
        val caller = currentCoroutineContext()
        fun viewerCurrent() = caller.isActive && session.searchChanges.value === revision &&
            liveLocks?.contentChanges?.value === protection &&
            admits?.invoke(session, read.owner.profileID) != false &&
            sessionProvider() === session
        check(viewerCurrent()) { "Search viewer changed" }
        val installed = if (text.length >= 2) registry(session, read) else emptyList()
        val counts = installed.groupingBy { it.id }.eachCount()
        val policy = livePolicy(read)
        val addons = installed.filter { counts[it.id] == 1 && policy.allowsSource(it.id) && HomeCatalogueSource.ordinarySearch(it.transportUrl) }
        val hideLive = policy.protected
        val choices = addons.associate { it.id to searchChoice(read.owner, it) }
        val specs = addons.flatMap { addon ->
            catalogSpecs(addon, forSearch = true).filter {
                it.key !in hidden && (!hideLive || !LiveTypes.contains(it.type)) && choices.getValue(addon.id).allows(it.type) &&
                    it.accepts("search", text) && canLoad(it, setOf("search"))
            }
        }
        // Several installations may share a manifest name. Use the same safe label on cards and paging.
        val names = specs.distinctBy { it.addon.id }.associate { spec ->
            spec.addon.id to spec.addon.manifestJson?.let { JSONObject(it).opt("name") as? String }
                ?.trim()?.takeIf(HomeLayout::validName).orEmpty()
        }
        val duplicates = names.values.groupingBy { it.lowercase() }.eachCount()
        val labels = names.entries.mapIndexed { index, (id, name) ->
            val suffix = "#${index + 1}"
            id to when {
                name.isEmpty() -> suffix
                duplicates.getValue(name.lowercase()) == 1 -> name
                else -> "${name.take(HomeLayout.NAME_LIMIT - suffix.length - 1)} $suffix"
            }
        }.toMap()
        val providerNames = specs.associate { it.key to labels.getValue(it.addon.id) }
        // A series catalog can return movies too. Apply the original installation's restrictions
        // before de-duplication, so an allowed peer still gets to contribute that title.
        val byRow = specs.groupBy { it.key }.mapValues { (_, matches) -> matches.singleOrNull()?.let { choices[it.addon.id] } }
        fun visible(json: String) = livePolicy(read).generalRows(EngineState.parseSearchCatalogs(json, providerNames)).flatMap { row ->
            val choice = byRow[row.id] ?: return@flatMap emptyList()
            row.items.filter { choice.allows(it.type.id) }
        }
        val queryExtra = listOf("search" to text)
        val sources = linkedMapOf<Int, SearchSource>()
        var batch: java.util.UUID? = null
        var items = emptyList<MetaItem>()
        fun snapshot(loading: Boolean) = SearchPageSnapshot(items, loading, sources.values.map { it.action }, !parental(read))
        if (text.length >= 2) emit(snapshot(true))
        // An empty query starts an empty batch too, revoking the preceding native consumer slot.
        check(viewerCurrent()) { "Search viewer changed" }
        session.loadIncrementally("search", read.owner, specs.map { it.request(queryExtra) to listOf(it.addon) },
            publishUnavailable = requests != null, admits = ::viewerCurrent) { pages, pending, ticket ->
            check(viewerCurrent()) { "Search viewer changed" }
            if (!pending && requests == null) requireAnySettled(pages)
            items = session.publish("search", read.owner, pages, ticket) {
                check(viewerCurrent()) { "Search session changed" }
                distinctSearchTitles(visible(board(pages, addons, read, "search")))
            }
            if (!pending && requests != null) {
                batch = ticket
                // A thrown leg is absent from the incremental result. Recover by trusted source
                // and request identity, never by the shifted position of its neighbour.
                val responses = pages.groupBy { it.sourceUrls.keys.singleOrNull() to it.request }
                specs.forEachIndexed { index, spec ->
                    val matches = responses[spec.addon.id to spec.request(queryExtra)].orEmpty()
                    if (matches.size > 1) return@forEachIndexed
                    val page = matches.singleOrNull()
                    val failed = page == null || page.groups.none { it.status == "ready" }
                    val cursor = if (failed) null else CatalogCursor(session, spec, checkNotNull(page), search = true)
                    if (failed || cursor?.more == true) sources[index] = SearchSource(index, spec, cursor, failed, labels.getValue(spec.addon.id))
                }
            }
            check(viewerCurrent()) { "Search changed" }
            emit(snapshot(pending))
        }
        val ticket = batch ?: return@flow
        if (sources.isEmpty() || requests == null) return@flow
        fun current() = viewerCurrent() && session.retainsSearchTicket(read.owner, ticket)
        requests.collect { requested ->
            val (index, source) = sources.entries.singleOrNull { it.value.action == requested } ?: return@collect
            check(current()) { "Search changed" }
            val extras = source.cursor?.let { queryExtra + ("skip" to it.offset.toString()) } ?: queryExtra
            val spec = source.spec
            if (!extras.all { (name, value) -> spec.accepts(name, value) }) {
                sources.remove(index)
                emit(snapshot(false))
                return@collect
            }
            emit(snapshot(true))
            val slot = "search-page"
            check(current()) { "Search changed" }
            try {
                val page = session.load(slot, read.owner, listOf(spec.request(extras) to listOf(spec.addon)), ::current).single()
                // This request always targets one provider. A missing receipt is not a ready
                // provider returning zero matches.
                check(page.groups.singleOrNull()?.let { it.addonId == spec.addon.id && it.status == "ready" } == true) {
                    "Search source unavailable"
                }
                session.publish(slot, read.owner, listOf(page)) {
                    check(current()) { "Search changed" }
                    val next = visible(board(listOf(page), listOf(spec.addon), read, slot))
                    val cursor = CatalogCursor(session, spec, page, source.cursor, search = true)
                    items = distinctSearchTitles(items + next)
                    if (cursor.more) sources[index] = SearchSource(index, spec, cursor, false, labels.getValue(spec.addon.id)) else sources.remove(index)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (!current()) throw error
                sources[index] = SearchSource(index, spec, source.cursor, true, labels.getValue(spec.addon.id))
            }
            check(current()) { "Search changed" }
            emit(snapshot(false))
        }
    }.flowOn(Dispatchers.IO)

    override suspend fun meta(type: MediaType, id: String): Result<MetaDetail> = liveMeta(type, id, null)

    /** A related card must never retire the open title's metadata or supplemental episode choices. */
    internal suspend fun cardTrailerMetadata(
        item: MetaItem, expected: ContinueWatchingOwner, token: PlaybackOwnerToken,
    ): MetaDetail? = attempt {
        val session = session()
        val caller = currentCoroutineContext()
        fun current() = caller.isActive && PlaybackOwnerEpoch.isCurrent(token) && sessionProvider() === session
        val read = session.read()
        check(current() && owner(read.owner) == expected && !parental(read) && item.supportsCardTrailer() &&
            livePolicy(read).allowsGeneral(item))
        val slot = "card-trailer"
        val addons = livePolicy(read).generalProviders(registry(session, read), item.type, item.id) { it.id }
        if (addons.isEmpty()) return@attempt null
        val request = VortxResourceRequest(VortxResourceRequest.Resource.META, item.type.id, item.id)
        val page = session.load(slot, read.owner, listOf(request to addons), ::current).single()
        session.publish(slot, read.owner, listOf(page)) {
            check(current())
            requireSettled(page)
            val selected = page.groups.firstNotNullOfOrNull { it.items(request.resource).singleOrNull() } ?: return@publish null
            check(livePolicy(read).allowsGeneral(item) && !selected.liveEvidence() && !selected.optBoolean("private"))
            EngineState.parseMetaDetail(VortxResourceProjection.metaDetails(page, null, null, addons),
                appliedAddonOrder = emptyList())?.takeIf {
                    it.id == item.id && it.type == item.type && livePolicy(read).allowsGeneral(it)
                }
        }
    }.getOrNull()

    // Only the opening screen receives this one-use proof. A copy, cached preview or
    // another screen cannot spend it, and it never becomes a source or account receipt.
    internal class SeriesOpening(val clock: TimeSource = TimeSource.Monotonic) {
        internal val proof = java.util.concurrent.atomic.AtomicReference<SeriesProof?>()
    }

    internal class SeriesProof(
        val shown: MetaDetail, val session: VortxNativeSession, val owner: VortxNativeOwner,
        val mount: PlaybackOwnerToken, val ticket: java.util.UUID, val request: VortxResourceRequest,
        val addons: List<VortxResourceAddon>, val page: VortxResourceSnapshot, val received: kotlin.time.TimeMark,
        val foreground: Long, val update: Long,
    )

    private fun ordinarySeriesOwner(read: VortxNativeRead) = !parental(read) &&
        read.owner.profileID == read.owner.scope.ownerProfileID &&
        profile(read).optJSONObject("account")?.optString("kind") in setOf("local_only", "shared", "own") &&
        read.state.optJSONObject("websiteProfileEditPending")?.optJSONArray("events")?.length() == 0 &&
        read.state.optJSONObject("websiteAddonEditPending")?.optJSONArray("events")?.length() == 0

    private fun publicSeriesMetadata(page: VortxResourceSnapshot, addons: List<VortxResourceAddon>): VortxResourceAddon? {
        val group = page.groups.singleOrNull() ?: return null
        val winner = addons.singleOrNull { it.id == group.addonId } ?: return null
        if (winner.transportUrl != "https://v3-cinemeta.strem.io/manifest.json" ||
            page.sourceUrls != mapOf(winner.id to winner.transportUrl)) return null
        if ((group.contentBytes ?: return null) > 512 * 1024L) return null
        // Do not let a different metadata provider take the winner's precedence.
        if (addons.any { other ->
                if (other == winner) false else {
                    val resources = other.manifestJson?.let(::JSONObject)?.optJSONArray("resources") ?: return@any true
                    (0 until resources.length()).any { i ->
                        val entry = resources.opt(i)
                        (entry as? String ?: (entry as? JSONObject)?.optString("name")).let { it.isNullOrBlank() || it == "meta" }
                    }
                }
            }) return null
        val raw = group.items(page.request.resource).singleOrNull() ?: return null
        fun eligible(item: JSONObject) = !item.liveOrScheduled() && !item.optBoolean("live") &&
            !item.has("streams") && !item.has("stream") && !item.has("url") &&
            !item.optBoolean("draft") && !item.optBoolean("isDraft") && !item.optBoolean("private")
        val videos = raw.optJSONArray("videos") ?: return null
        if (!eligible(raw) || videos.length() == 0 || (0 until videos.length()).any {
                videos.optJSONObject(it)?.let(::eligible) != true
            }) return null
        return winner
    }

    internal suspend fun liveMeta(type: MediaType, id: String, station: LiveStationSelection?,
                                  opening: SeriesOpening? = null, mixOwner: ContinueWatchingOwner? = null): Result<MetaDetail> {
        focusedMovie.getAndSet(null)?.retire()
        opening?.proof?.set(null)
        val started = TimeSource.Monotonic.markNow()
        val mount = PlaybackOwnerEpoch.capture()
        return attempt {
            val session = session(); val read = session.read()
            if (mixOwner != null) {
                // The IO handoff may have raced a profile switch or the removal of this bookmark.
                check(type == MediaType.SERIES && owner(read.owner) == mixOwner)
                val saved = savedItems(read).filter { it.type == type && it.id == id }
                check(visibleLocal(saved, read, session).size == 1)
            }
            val enabled = registry(session, read)
            val addons = station?.providers(enabled, owner(read.owner), type, id) { it.transportUrl }
                ?: livePolicy(read).generalProviders(enabled, type, id) { it.id }
            check(addons.isNotEmpty() || station == null && enabled.isEmpty() && livePolicy(read).allowsGeneral(type, id)) {
                "Station unavailable"
            }
            val lockSnapshot = liveLocks?.read(read.owner.scope.digest)
            var admitted: LiveLockRules? = null
            fun stationCurrent(): Boolean {
                if (station != null) return lockSnapshot?.let { liveLocks.read(it.slot) } === lockSnapshot &&
                    station.current(owner(read.owner), type, id) &&
                    (!station.onDemand || livePolicy(read).generalProviders(addons, type, id) { it.id }.size == 1)
                val policy = livePolicy(read)
                if (policy === admitted) return true
                if (policy.generalProviders(addons, type, id) { it.id }.size != addons.size) return false
                admitted = policy
                return true
            }
            val request = VortxResourceRequest(VortxResourceRequest.Resource.META, type.id, id)
            val caller = currentCoroutineContext()
            var primary: MetaDetail? = null
            var winningPage: VortxResourceSnapshot? = null
            var received: kotlin.time.TimeMark? = null
            var firstAt = 0L
            var eligible = false
            var choices = emptyList<Episode>()
            var lastPages = emptyList<VortxResourceSnapshot>()
            var lastTicket: java.util.UUID? = null
            val processed = mutableSetOf<String>()
            val owner = read.owner
            val restricted = parental(read)
            fun stillAllowed(): Boolean = !restricted || synchronized(this@NativeCatalogRepository) {
                admittedResources?.let { it.first.sameSource(owner) && (type.id to id) in it.second } == true
            }
            fun remainingPeerMs(): Long? {
                if (primary == null) return null
                if (!eligible || choices.isNotEmpty()) return 0L
                val elapsed = started.elapsedNow().inWholeMilliseconds
                return episodePeerWaitMs(elapsed, elapsed - firstAt)
            }
            check(stationCurrent()) { "Station changed" }
            session.loadProviders("meta", read.owner, addons.map { NativeProviderLeg(request, it) },
                remainingPeerMs = ::remainingPeerMs) { update, ticket ->
                lastPages = update.pages
                lastTicket = ticket
                // Keep the provider batch's current-owner and receipt checks. Only the final
                // description needs a fresh copy of the library and resume state.
                session.publishIfLatestReceipt<Unit>("meta", owner, update.pages, ticket) publish@{
                    caller.ensureActive()
                    check(stationCurrent() && sessionProvider() === session) { "Native account changed" }
                    // Receipts are in installation order, not arrival order. A later high-priority
                    // peer cannot replace the description or replay the first policy decision.
                    val page = update.pages.singleOrNull { processed.add(it.requestId) } ?: return@publish
                    val first = primary
                    if (first != null) {
                        check(stillAllowed()) { "Metadata approval retired" }
                        if (remainingPeerMs() == 0L || page.groups.none { it.items(request.resource).isNotEmpty() }) return@publish
                    }
                    if (mixOwner != null) {
                        val raw = page.groups.singleOrNull()?.items(request.resource)?.singleOrNull() ?: return@publish
                        if (!raw.seriesMixMetadata(id)) return@publish
                    }
                    val policyRead = if (restricted && !session.acceptsSourceOwner(owner)) {
                        session.read().also { check(it.owner.sameSource(owner)) { "Native owner changed" } }
                    } else read
                    val allowed = policyPage(session, page, policyRead, "meta", update.pages, ticket)
                    if (first == null) {
                        val detail = EngineState.parseMetaDetail(
                            VortxResourceProjection.providerDetails(listOf(allowed), request, null, addons),
                            appliedAddonOrder = emptyList()) ?: return@publish
                        check(detail.id == id && detail.type == type) { "Native metadata identity mismatch" }
                        if (station?.onDemand == true) {
                            val group = allowed.groups.singleOrNull()
                            val raw = group?.items(request.resource)?.singleOrNull()
                            check(raw != null && LivePublicationAccess.envelope(group.contentJson, true) &&
                                station.acceptsVodMetadata(raw) &&
                                station.acceptsVodDetail(detail, livePolicy(read))) { "Title unavailable" }
                        }
                        check(station != null || livePolicy(read).allowsGeneral(detail)) { "Station unavailable" }
                        primary = detail
                        winningPage = page
                        received = opening?.clock?.markNow()
                        firstAt = started.elapsedNow().inWholeMilliseconds
                        eligible = mount != null && type == MediaType.SERIES && detail.videos.isEmpty() &&
                            allowed.groups.singleOrNull()?.items(request.resource)?.singleOrNull()?.let {
                                it.opt("id") == id && it.opt("type") == type.id && !it.liveOrScheduled()
                            } == true
                    } else {
                        val peer = allowed.groups.singleOrNull()?.items(request.resource)?.singleOrNull() ?: return@publish
                        val rows = supplementalEpisodes(first, peer)
                        val policy = livePolicy(read)
                        if (remainingPeerMs() != 0L && (!policy.protected || rows.all {
                            policy.allowsStation(allowed.groups.single().addonId, it.id)
                        })) choices = rows
                    }
                } ?: error("Native request superseded")
            }
            val ticket = requireNotNull(lastTicket)
            session.publishIfLatestReceipt("meta", owner, lastPages, ticket) {
                val latest = session.read()
                check(latest.owner.sameSource(owner) && session.retainsMetaTicket(owner, ticket)) { "Native owner changed" }
                val detail = checkNotNull(primary) {
                    val fallback = "Native metadata unavailable or blocked"
                    if (restricted) fallback else lastPages.flatMap { it.groups }.resourceFailureMessage(fallback)
                }
                // Library, resume and watch identities have no installation component. A local playlist
                // ID must neither read nor mutate an unrelated title's saved state.
                val result = if (station?.onDemand == true) detail.copy(libraryItem = null,
                    watchedVideoIds = emptySet(), filmGuide = null, relations = emptyList()) else decorate(detail, latest)
                caller.ensureActive()
                check(stationCurrent() && (station != null || livePolicy(latest).allowsGeneral(result)) &&
                    (station?.onDemand != true || station.acceptsVodDetail(result, livePolicy(latest))) &&
                    sessionProvider() === session && stillAllowed()) { "Metadata approval retired" }
                if (station?.exclusive != true) synchronized(this@NativeCatalogRepository) { detailCache[type to id] = latest.owner to detail }
                val receipt = winningPage
                if (opening != null && station == null && type == MediaType.SERIES && mount != null &&
                    CanonicalContentIdentity.imdb(id) == id && detail.videos.isNotEmpty() && choices.isEmpty() &&
                    receipt?.request == request && lastPages.any { it === receipt } &&
                    ordinarySeriesOwner(read) && ordinarySeriesOwner(latest) && PlaybackOwnerEpoch.isCurrent(mount)) {
                    // Keep a bounded reference under the session lock. Parse only if the first
                    // source request can use it, off the lock and after its pool/indexer checks.
                    val length = receipt.groups.singleOrNull()?.contentJson?.length
                    if (length != null && length <= 512 * 1024) {
                        opening.proof.set(SeriesProof(result, session, owner, mount, ticket, request, addons,
                            receipt, checkNotNull(received), downloadSourceRevision.get(), session.updates.value))
                    }
                }
                val approved = choices
                if (approved.isEmpty() || mount == null) result else result.withEpisodeChoices {
                    val policy = livePolicy(read)
                    if (PlaybackOwnerEpoch.isCurrent(mount) && session.retainsMetaTicket(owner, ticket) && stillAllowed() &&
                        stationCurrent() && (!policy.protected || approved.all { policy.allowsGeneral(type, it.id) }))
                        approved else emptyList()
                }
            } ?: error("Native request superseded")
        }
    }

    private fun JSONObject.liveOrScheduled(): Boolean {
        val hints = optJSONObject("behaviorHints")
        return LiveTypes.contains(optString("type").trim()) || optBoolean("isLive") || optBoolean("hasScheduledVideos") ||
            hints?.optBoolean("isLive") == true || hints?.optBoolean("hasScheduledVideos") == true
    }

    private fun matchingSeries(first: MetaDetail, peer: JSONObject): Boolean {
        if (first.type != MediaType.SERIES || first.videos.isNotEmpty() ||
            peer.opt("id") != first.id || peer.opt("type") != first.type.id || peer.liveOrScheduled()) return false
        val years = listOfNotNull(first.releaseInfo, peer.optString("releaseInfo").takeUnless { peer.isNull("releaseInfo") })
            .map { it.trim() }.filter { it.isNotEmpty() }.map { it.take(4) }
        return years.all { year -> year.length == 4 && year.all { it in '0'..'9' } && year != "0000" } &&
            years.distinct().size <= 1
    }

    /** Project only text and the exact episode address. Never import a peer's streams, artwork,
     * links or playback hints. Reject ambiguous inventories as a whole, before numeric coercion. */
    private fun supplementalEpisodes(first: MetaDetail, peer: JSONObject): List<Episode> {
        if (!matchingSeries(first, peer)) return emptyList()
        val videos = peer.optJSONArray("videos") ?: return emptyList()
        if (videos.length() !in 1..10_000) return emptyList()
        val ids = mutableSetOf<String>()
        val coordinates = mutableSetOf<Pair<Int, Int>>()
        val nowMs = System.currentTimeMillis()
        return List(videos.length()) { i ->
            val row = videos.optJSONObject(i) ?: return emptyList()
            val id = row.opt("id") as? String ?: return emptyList()
            val season = (row.opt("season") as? Number)?.toString()?.toIntOrNull() ?: return emptyList()
            val number = (row.opt("episode") as? Number)?.toString()?.toIntOrNull() ?: return emptyList()
            if (season < 0 || number <= 0 || id == first.id || id.length !in 1..512 ||
                id == "." || id == ".." || id.any { !it.isLetterOrDigit() && it !in "._-:" } ||
                (':' in id && id != "${first.id}:$season:$number") ||
                !ids.add(id) || !coordinates.add(season to number)) return emptyList()
            if (row.liveOrScheduled()) return emptyList()
            val release = row.opt("released")
            if (!row.isNull("released") && release !is String) return emptyList()
            val episode = Episode(id, (row.opt("title") as? String)?.takeIf { it.isNotBlank() } ?: "Episode $number",
                season, number, released = (release as? String)?.trim()?.takeIf { it.isNotEmpty() })
            if (!episode.mayAutoAdvance(nowMs)) return emptyList()
            episode
        }
    }

    override suspend fun peekMeta(type: MediaType, id: String): MetaDetail? {
        val cached = synchronized(this) { detailCache[type to id] } ?: return null
        // Check the saved entry and its viewer in one read. A retired session
        // is a cache miss, never a reason to terminate the detail collector.
        return attempt {
            session().withCurrentRead { read ->
                if (cached.first.sameSource(read.owner) && livePolicy(read).allowsGeneral(cached.second))
                    decorate(cached.second, read).takeIf { livePolicy(read).allowsGeneral(it) } else null
            }
        }.getOrNull()
    }
    override suspend fun streams(type: MediaType, id: String, episodeId: String?, rememberedQuality: String?, wantedAddon: String?, forceRefresh: Boolean): Result<List<StreamGroup>> = attempt {
        var groups = emptyList<StreamGroup>()
        streamUpdates(type, id, episodeId, rememberedQuality, wantedAddon, forceRefresh).collect { groups = it.groups }
        groups
    }

    private val focusedMovie = java.util.concurrent.atomic.AtomicReference<FocusedMovieLookup?>()
    // Focus must never open a credential store or ask a pool/indexer for configuration. When
    // either is installed, only a prior explicit lookup may tell us it had no participant.
    @Volatile private var independentMovieOwner: VortxNativeOwner? = null

    internal fun focusMovie(id: String, expected: ContinueWatchingOwner, clock: TimeSource = TimeSource.Monotonic,
                            allowDescription: Boolean = true, allowed: () -> Boolean) = FocusedMovieLookup(id, clock, allowed, focusedMovie) {
        val session = session()
        val (read, descriptors, update) = session.withCurrentRead { read ->
            if (owner(read.owner) != expected || parental(read) || sessionProvider() !== session)
                return@withCurrentRead null
            Triple(read, addonDescriptors(session, read), session.updates.value)
        } ?: return@FocusedMovieLookup null
        // Hashing, manifest parsing and pin derivation must not hold the Session monitor.
        if (descriptors.size !in 1..48 || !livePolicy(read).allowsGeneral(MediaType.MOVIE, id)) return@FocusedMovieLookup null
        val installed = registry(read, descriptors)
        val enabled = livePolicy(read).generalProviders(installed, MediaType.MOVIE, id) { it.id }
        if (enabled.size != installed.size) return@FocusedMovieLookup null
        val plan = MovieInstallationPlan.prepare(read, descriptors, enabled) ?: return@FocusedMovieLookup null
        val independent = nzbSourceAggregator == null && sourceIndexSource == null || independentMovieOwner?.sameSource(read.owner) == true
        val leg = if (!independent || !allowDescription || !ordinarySeriesOwner(read)) null else movieDescriptionAddon(enabled)?.let { addon ->
            NativeProviderLeg(VortxResourceRequest(VortxResourceRequest.Resource.META, "movie", id), addon)
        }
        FocusedMovieLookup.Target(session, read.owner, update, plan, leg) {
            val policy = livePolicy(read)
            sessionProvider() === session && policy.allowsGeneral(MediaType.MOVIE, id) &&
                (!policy.protected || enabled.all { policy.allowsSource(it.id) })
        }
    }

    internal class MoviePreview(val title: String, val allowed: () -> Boolean,
                                val allowPartial: () -> Boolean = { true }, val publish: (MovieCard) -> Unit)

    private class MovieReady {
        val partial = CompletableDeferred<Unit>()
        val settled = CompletableDeferred<Unit>()
    }

    /** A successful Re-find may also finish the card. Only bind to the new request after the
     * caller has matched its source token and the original card is still visible. */
    internal class MovieCard(val detail: MetaDetail, val manualRows: Boolean, val update: (StreamLoadUpdate) -> MetaDetail?)

    private fun movieCard(card: MetaDetail, session: VortxNativeSession, owner: VortxNativeOwner,
                          mount: PlaybackOwnerToken, manualRows: Boolean) = MovieCard(card, manualRows) { update ->
        if (!PlaybackOwnerEpoch.isCurrent(mount) || sessionProvider() !== session ||
            !session.sourceGenerationMatches(owner)) return@MovieCard null
        val approved = synchronized(this) {
            val batch = foregroundSources ?: return@synchronized null
            if (batch.sourcePublicationId != update.sourcePublicationId || batch.session !== session ||
                !batch.read.owner.sameSource(owner) || batch.closed || batch.type != MediaType.MOVIE || batch.id != card.id ||
                batch.episodeId != null || batch.station != null || batch.prepared || batch.downloadOnly ||
                batch.partyLookup) return@synchronized null
            batch.movieLabel = card.name to card.poster
            batch.receivedMovie
        }
        approved?.copy(watchedVideoIds = card.watchedVideoIds, libraryItem = card.libraryItem)
    }

    internal fun interface MovieOpening {
        suspend fun collect(timeoutMs: Long, preview: MoviePreview?,
                            show: suspend (MetaDetail?, Flow<StreamLoadUpdate>) -> Unit): Boolean
        suspend fun collect(timeoutMs: Long, show: suspend (MetaDetail?, Flow<StreamLoadUpdate>) -> Unit): Boolean =
            collect(timeoutMs, null, show)
    }

    /** Ordinary IMDb movies always use the title id, even when the description times out.
     * Their foreground source request already fetches the same metadata. Let that one batch
     * supply both, without guessing a series episode or bypassing a profile decision. */
    internal suspend fun movieOpening(id: String, profileId: String): MovieOpening? {
        if (CanonicalContentIdentity.imdb(id) == null) return null
        val mount = PlaybackOwnerEpoch.capture() ?: return null
        val context = attempt {
            val session = session()
            session.withCurrentRead { read ->
                if (read.owner.profileID != profileId || parental(read) || sessionProvider() !== session) null
                else SourceContext(session, read, MediaType.MOVIE, id, null, null, "streams",
                    prepared = false, downloadOnly = false, focus = focusedMovie.get())
            }
        }.getOrNull() ?: return null
        // Checking an authenticated checkpoint may read the installed file. Keep that and
        // the provider monitor off Main, then reject a mount or revision change on return.
        suspend fun current(): Boolean = withContext(Dispatchers.IO) { context.isCurrent() } &&
            context.session.sourceGenerationMatches(context.read.owner) && PlaybackOwnerEpoch.isCurrent(mount)
        return MovieOpening { timeoutMs, preview, show ->
            supervisorScope {
                if (!current()) return@supervisorScope false
                val description = CompletableDeferred<MetaDetail?>()
                val ready = preview?.let { MovieReady() }
                // Only the foreground batch can publish rows. Keep its cumulative snapshots conflated
                // while the current account supplies the saved state and resume point.
                val pending = sourceUpdates(context, movieDetail = description, movieReady = ready)
                    .onCompletion { description.complete(null) }.conflate().produceIn(this)
                suspend fun decorated(raw: MetaDetail, provisional: Boolean) = attempt {
                    context.session.withCurrentRead { read ->
                        check(read.owner.sameSource(context.read.owner) && sessionProvider() === context.session)
                        decorate(raw, read, provisional).takeIf { livePolicy(read).allowsGeneral(it) }
                    }
                }.getOrNull()
                try {
                    var early: MetaDetail? = null
                    var manual = false
                    val started = TimeSource.Monotonic.markNow()
                    val detail = withTimeoutOrNull(timeoutMs) {
                        // Declining a partial must not consume the original settled-list signal.
                        var triedPartial = false
                        while (preview != null && ready != null && !description.isCompleted) {
                            manual = select<Boolean?> {
                                description.onAwait { null }
                                ready.settled.onAwait { false }
                                if (!triedPartial) ready.partial.onAwait { true }
                            } ?: break
                            triedPartial = true
                            fun allowed() = !description.isCompleted && preview.allowed() && (!manual || preview.allowPartial())
                            if (!allowed()) {
                                if (manual) continue
                                break
                            }
                            val card = decorated(MetaDetail(id, MediaType.MOVIE, preview.title), provisional = true) ?: break
                            if (current() && allowed()) {
                                early = card
                                return@withTimeoutOrNull card
                            }
                            if (!manual) break
                        }
                        decorated(description.await() ?: return@withTimeoutOrNull null, provisional = false)
                    }
                    // A provisional card may precede both the description and stream settlement.
                    // Keep the metadata signal live for subsequent publications in this batch.
                    val provisional = early != null && early === detail
                    if (!provisional || !manual) description.complete(null)
                    currentCoroutineContext().ensureActive()
                    if (provisional && preview != null) {
                        // No suspension between the last route/profile check and the initial publication.
                        preview.publish(movieCard(checkNotNull(detail), context.session, context.read.owner, mount, manual))
                    } else if (!current()) return@supervisorScope false
                    val updates = pending.consumeAsFlow()
                    show(detail, if (provisional && manual) updates.untilMovieChoice(
                        remainingMs = { timeoutMs - started.elapsedNow().inWholeMilliseconds }, current = ::current,
                    ).flowOn(Dispatchers.Default) else updates)
                    true
                } finally {
                    pending.cancel()
                }
            }
        }
    }

    override fun streamUpdates(type: MediaType, id: String, episodeId: String?, rememberedQuality: String?,
                               wantedAddon: String?, forceRefresh: Boolean, advanceInstallation: SourceInstallation?): Flow<StreamLoadUpdate> = flow {
        focusedMovie.getAndSet(null)?.retire()
        // Every native load starts a new provider slot. A manual refresh has no inherited automatic
        // preference. Remembered quality stays in ranking and cannot itself authorise a pool wait.
        sourceUpdates(sourceContext(type, id, episodeId, null, prepared = false, advanceInstallation = advanceInstallation),
            wantedAddon = wantedAddon.takeUnless { forceRefresh }).collect { emit(it) }
    }.flowOn(Dispatchers.IO)

    /** A remembered installation can take the first stream slot. The returned rows must
     * still pass the same live metadata, installation and release checks as any other play. */
    internal fun continueCardStreams(
        type: MediaType, id: String, episodeId: String?, profile: String, installation: String?, upNext: Boolean,
        onSoleProvider: () -> Unit,
    ): Flow<StreamLoadUpdate> = flow {
        focusedMovie.getAndSet(null)?.retire()
        val context = sourceContext(type, id, episodeId, null, prepared = false)
        check(context.read.owner.profileID == profile) { "Profile changed" }
        val sole = context.addons.singleOrNull()?.takeUnless { parental(context.read) }
        if (sole != null) onSoleProvider()
        sourceUpdates(context, resumeInstallation = installation, upNext = upNext, soleCardProvider = sole).collect { emit(it) }
    }.flowOn(Dispatchers.IO)

    internal fun liveStationStreams(
        type: MediaType, id: String, station: LiveStationSelection, episode: Episode? = null,
    ): Flow<StreamLoadUpdate> = flow {
        check(if (station.onDemand && type == MediaType.SERIES) !episode?.id.isNullOrBlank() else episode == null)
        sourceUpdates(sourceContext(type, id, episode?.id, episode, prepared = false, station = station)).collect { emit(it) }
    }.flowOn(Dispatchers.IO)

    /** A tap supplies a constraint, never authority. Use the normal foreground request and
     * its independent Kids, provider, index and playback checks. */
    internal fun manualEpisodeStreams(shown: MetaDetail, selected: Episode): Flow<StreamLoadUpdate> = flow {
        val context = sourceContext(shown.type, shown.id, selected.id, selected, prepared = false)
        check(selected in shown.supplementalEpisodes) { "Episode selection expired" }
        sourceUpdates(context, shown).collect { emit(it) }
    }.flowOn(Dispatchers.IO)

    private fun agreesWithSelection(shown: MetaDetail, selected: Episode, fresh: JSONObject): Boolean {
        if (!matchingSeries(shown, fresh)) return false
        if (fresh.isNull("videos") || fresh.optJSONArray("videos")?.length() == 0) return true
        val rows = supplementalEpisodes(shown, fresh)
        return rows.isNotEmpty() && rows.all { row ->
            val sameEpisode = row.season == selected.season && row.episode == selected.episode
            val sameId = row.id == selected.id
            sameId == sameEpisode
        }
    }

    /** Embedded video streams can override a movie's top-level files. Check the raw claims from
     * every admitted peer before the ordinary projection selects the first matching ID. */
    private fun downloadMetadataYear(context: SourceContext, metadata: List<JSONObject>): Int? {
        check(context.isCurrent())
        val names = metadata.map { SourceTitleMatch.normalized(it.opt("name") as? String ?: "") }.distinct()
        check(names.singleOrNull()?.isNotBlank() == true)
        val years = metadata.mapNotNull { SourceTitleMatch.year(it.optStringOrNull("releaseInfo")) }.distinct()
        check(years.size <= 1)
        fun requireAvailable(row: JSONObject) {
            check(!row.liveOrScheduled())
            if (row.isNull("released")) return
            val date = (row.get("released") as String).trim()
            val instant = runCatching { java.time.Instant.parse(date) }.getOrElse {
                java.time.LocalDate.parse(date).atStartOfDay().toInstant(java.time.ZoneOffset.UTC)
            }
            check(!instant.isAfter(java.time.Instant.now()))
        }
        for (meta in metadata) {
            check(meta.opt("id") == context.id && meta.opt("type") == context.type.id)
            requireAvailable(meta)
            if (meta.isNull("videos")) continue
            val selected = context.episode
            var found = false
            for (row in meta.getJSONArray("videos").objects()) {
                val same = (row.get("id") as String) == (selected?.id ?: context.id)
                if (selected != null) {
                    val season = (row.opt("season") as? Number)?.toString()?.toIntOrNull()
                    val number = (row.opt("episode") as? Number)?.toString()?.toIntOrNull()
                    check(same == (season == selected.season && number == selected.episode))
                } else if (same) {
                    check(!row.has("type") || row.opt("type") == MediaType.MOVIE.id)
                    check(row.isNull("season") && row.isNull("episode"))
                    if (!row.isNull("title")) check(SourceTitleMatch.normalized(row.get("title") as String) == names.single())
                }
                if (!same) continue
                check(!found)
                found = true
                requireAvailable(row)
            }
        }
        return years.singleOrNull()
    }

    /** Keep server discovery on the foreground detail path. An opaque row gets exactly the
     * same native title, owner, episode and retirement checks as an add-on source. */
    internal fun mediaServerStreams(detail: MetaDetail, episodeId: String?, wantedAddon: String? = null,
        linked: MediaServerLookup? = null, advanceInstallation: SourceInstallation? = null,
        lookup: (suspend (String, Int?, Int?, String, Int?) -> List<MediaServerSelection>)? = null,
    ): Flow<StreamLoadUpdate> = flow {
        check(!detail.hasEpisodeChoices)
        val context = sourceContext(detail.type, detail.id, episodeId, null, prepared = false,
            advanceInstallation = advanceInstallation)
        val episode = detail.serverEpisode(episodeId)
        val eligible = !parental(context.read) && livePolicy(context.read).allowsGeneral(detail) &&
            detail.id.isNotBlank() && when (detail.type) {
            MediaType.MOVIE -> episodeId == null || episodeId == detail.id
            MediaType.SERIES -> episode != null
            else -> false
        }
        check(context.isCurrent()) { "Media server owner changed" }
        if (eligible) {
            val year = detail.releaseInfo?.take(4)?.toIntOrNull()
            val request = linked ?: if (lookup == null)
                MediaServerRepository.lookup(detail.id, episode?.season, episode?.episode, detail.name, year)
            else MediaServerLookup(listOf(MediaServerLookup.Target("Server") {
                lookup(detail.id, episode?.season, episode?.episode, detail.name, year)
            }))
            if (request != null) context.linkedServers = LinkedServers(request, detail, episode)
        }
        sourceUpdates(context, wantedAddon = wantedAddon).collect { emit(it) }
    }.flowOn(Dispatchers.IO)

    /** Keep the same object, opaque token and playback binding as later siblings arrive. */
    private class LinkedServers(val lookup: MediaServerLookup, val detail: MetaDetail, val episode: Episode?) {
        val tokens = java.util.IdentityHashMap<MediaServerSelection, String>()
        var batch = lookup.snapshot()
        var published = false
        var canRetry = false
        var addonsUnavailable = false
    }

    private fun SourceContext.bindServerGroups(): List<StreamGroup> {
        val linked = linkedServers ?: return emptyList()
        return linked.batch.rows.filter { it.current() }.groupBy { it.row.vortxProvider }.values.map { versions ->
            StreamGroup(versions.first().row.addon, versions.map { server ->
                val source = server.row
                val token = linked.tokens.getOrPut(server) { java.util.UUID.randomUUID().toString() }
                val binding = bindings.getOrPut(token) {
                    val target = PlaybackContext(
                        PlaybackContext.Owner(read.owner.profileID, true), id, episodeId ?: id, type.id,
                        linked.episode?.season, linked.episode?.episode, linked.detail.name, linked.detail.poster,
                        PlaybackContext.Provenance(source.addon, source.quality, false, null, null),
                        nativeSessionRevision = read.owner.revision,
                        hasExplicitSeason = linked.episode?.hasExplicitSeason == true,
                        hasExplicitEpisode = linked.episode?.hasExplicitEpisode == true)
                    SourceBinding(read.owner, target, server = server)
                }
                check(binding.server === server && binding.owner == read.owner) { "Server selection expired" }
                source.copy(nativePlaybackToken = token)
            }, pinOrigin = SourcePinOrigin.local("mediaserver:" + versions.first().row.vortxProvider))
        }
    }

    internal fun initialSeriesStreams(detail: MetaDetail, episodeId: String, profileId: String, opening: SeriesOpening,
                                      forceRefresh: Boolean = false): Flow<StreamLoadUpdate> = flow {
        val proof = opening.proof.getAndSet(null)
        val context = sourceContext(MediaType.SERIES, detail.id, episodeId, null, prepared = false)
        val episode = detail.videos.singleOrNull { it.id == episodeId }
        val carried = proof?.takeIf {
            !forceRefresh && it.shown === detail && profileId == it.owner.profileID &&
                episode != null && episode.hasExplicitSeason && episode.hasExplicitEpisode && episode.mayAutoAdvance() &&
                CanonicalContentIdentity.imdb(detail.id, episode.season, episode.episode) == episodeId &&
                detail.videos.count { it.season == episode.season && it.episode == episode.episode } == 1
        }
        sourceUpdates(context, opening = carried).collect { emit(it) }
    }.flowOn(Dispatchers.IO)

    private fun sourceUpdates(context: SourceContext, shown: MetaDetail? = null,
                              opening: SeriesProof? = null, resumeInstallation: String? = null, upNext: Boolean = false,
                              wantedAddon: String? = null, movieDetail: CompletableDeferred<MetaDetail?>? = null,
                              movieReady: MovieReady? = null, soleCardProvider: VortxResourceAddon? = null): Flow<StreamLoadUpdate> = flow {
        synchronized(this@NativeCatalogRepository) {
            check(!context.started && !context.closed) { "Native source consumer already used" }
            context.started = true
        }
        if (!context.downloadOnly && !context.partyLookup && context.station?.exclusive != true) context.capturePoolOnce()
        val session = context.session; val read = context.read; val addons = context.addons
        val type = context.type; val id = context.id; val episodeId = context.episodeId
        val indexerScope = context.indexerScope
        val slot = context.slot
        val stream = VortxResourceRequest(VortxResourceRequest.Resource.STREAM, type.id, episodeId ?: id)
        val metaRequest = VortxResourceRequest(VortxResourceRequest.Resource.META, type.id, id)
        val foregroundMovie = type == MediaType.MOVIE && episodeId == null && context.station == null &&
            !context.prepared && !context.downloadOnly && !context.partyLookup && !parental(read)
        if (foregroundMovie) independentMovieOwner = read.owner.takeIf { indexerScope == null && context.isPoolRetired() }
        // Pool and configured indexer admission require their own fresh metadata. A focus
        // response is eligible only for the initial ordinary movie batch, never a refresh.
        val focused = if (movieDetail == null) null else focusedMovie.getAndSet(null)?.let { pending ->
            val addon = if (context.focusedDescription === pending && foregroundMovie && indexerScope == null &&
                context.isPoolRetired() && ordinarySeriesOwner(read)) {
                runCatching { movieDescriptionAddon(addons) }.getOrNull()
            } else null
            if (addon != null && pending.matches(session, read.owner, id, addon)) pending
            else { pending.retire(); null }
        }
        val cachedMovie = if (foregroundMovie) synchronized(this@NativeCatalogRepository) {
            detailCache[type to id]?.takeIf { it.first.sameSource(read.owner) }?.second
        } else null
        check(cachedMovie == null || livePolicy(read).allowsGeneral(cachedMovie)) { "Station unavailable" }
        val preferredVideo = cachedMovie?.movieVideoId?.takeIf { video ->
            livePolicy(read).generalProviders(addons, type, id, video) { it.id }.size == addons.size
        }
        // Keep a configured slot even while an earlier installation is still responding.
        val addonSlots = addons.withIndex().associate { it.value.transportUrl to it.index }
        val sourceBatch = VortxResourceProjection.SourceBatch(metaRequest, stream, addons, foregroundMovie, preferredVideo)
        // Only elide the read. Never inject another slot's page into a fresh source
        // receipt, provider budget, embedded-stream projection, indexer or pool.
        fun SeriesProof.currentOpening() = foreground == downloadSourceRevision.get() &&
            update == session.updates.value && PlaybackOwnerEpoch.isCurrent(mount) &&
            received.elapsedNow().inWholeMilliseconds in 0L..999L &&
            context.isCurrent() && session.retainsMetaTicket(owner, ticket)
        val skip = opening?.takeIf {
            indexerScope == null && context.isPoolRetired() && it.session === session &&
                it.owner.sameSource(read.owner) && it.request == metaRequest && it.addons == addons &&
                ordinarySeriesOwner(read) && it.currentOpening()
        }?.let { proof ->
            try { publicSeriesMetadata(proof.page, addons)?.takeIf { proof.currentOpening() } }
            catch (_: org.json.JSONException) { null }
        }
        val coroutine = currentCoroutineContext()
        // Capture once on the request's IO lane, before issuing resource requests. Never
        // substitute a newer permission during partial updates of this same selection.
        val identities = addons.associate { it.id to manifestID(it) }
        val unresolvedInstallation = SourceInstallation()
        val serviceSlots = addons.associate { addon ->
            val route = AddonUsenetStore.slot(read.owner, addon.id)
            addon.id to SourceInstallation(route, addonRoutes?.capture(route))
        }
        // Use the same owner and opaque installation check for admission order as for row binding.
        // A matching name, route slot or stale configuration cannot promote an unrelated provider.
        fun retainedInstallation(addon: VortxResourceAddon): SourceInstallation? {
            if (installationOwner?.sameViewer(read.owner) != true) return null
            return installations[addon.id]?.match(read.owner.installationRevision, identities[addon.id])
                ?.takeIf { original -> addonRoutes == null || original.serviceRoutes?.current() == true &&
                    serviceSlots.getValue(addon.id).serviceRoutes?.current() == true }
        }
        val rememberedStream = resumeInstallation?.takeUnless { parental(read) }?.let { key ->
            addons.singleOrNull { addon ->
                com.vortx.android.profile.LastStreamStore.installationKey(
                    context.pinOrigins[addon.transportUrl], read.owner.profileID) == key &&
                    serviceSlots.getValue(addon.id).serviceRoutes?.current() != false
            }
        }
        // Resume needs one exact file. Up next can use other installations once
        // the watched one has answered, including when that answer was empty.
        val resumeStream = rememberedStream?.takeUnless { upNext }
        val advanceStream = rememberedStream ?: context.advanceInstallation?.takeIf {
            type == MediaType.SERIES && !episodeId.isNullOrBlank() && !parental(read)
        }?.let { installation -> synchronized(this@NativeCatalogRepository) {
            addons.singleOrNull { retainedInstallation(it) === installation }
        } } ?: soleCardProvider
        val legs = addons.filterNot { it == skip }.map { NativeProviderLeg(metaRequest, it) } + addons.map { addon ->
            // Keep SourceBatch's movie leg so the winning request ID reaches projection.
            sourceBatch.streamLeg(addon).also { it.watchedEpisode = addon === advanceStream }
        }
        val tokens = mutableMapOf<List<Any?>, String>()
        var initializedBindings = false
        var checkedSelection = false
        var lastUpdate = NativeProviderUpdate(emptyList(), 0, legs.size)
        var lastTicket: java.util.UUID? = null
        var approvedSearch: com.vortx.android.nzb.NzbSearch? = null
        var issuedSearch: com.vortx.android.nzb.NzbSearch? = null
        val recoveryViewer = PlaybackOwnerEpoch.capture()
        var direct = NzbSourceAggregation.empty()
        var providersFinished = false
        val linked = context.linkedServers
        var serversFinished = linked == null
        var editionPrepared = false
        var indexerStarted = false
        var indexerFinished = indexerScope == null
        var checkedPolicy: LiveLockRules? = null
        val metadataAllowed = mutableMapOf<String, Boolean>()
        suspend fun publish(update: NativeProviderUpdate, ticket: java.util.UUID, terminal: Boolean,
                    serverUpdate: Boolean = false): StreamLoadUpdate? = session.publishIfLatestReceipt(slot, read.owner, update.pages, ticket) {
            coroutine.ensureActive()
            check(sessionProvider() === session) { "Native account changed" }
            check(context.stationCurrent() && synchronized(this@NativeCatalogRepository) { !context.closed }) { "Native source consumer closed" }
            // Never expose provisional files before the last provider can contradict the chosen episode.
            if (context.downloadOnly && !terminal)
                return@publishIfLatestReceipt StreamLoadUpdate(emptyList(), update.settled, update.total, false)
            // The secondary manual path also needs the complete fresh metadata set. A later
            // conflicting embedded row must not escape as a direct, indexed or pooled source.
            val vod = context.station?.takeIf { it.onDemand }
            if ((shown != null || vod != null) && !update.resourceSettled(VortxResourceRequest.Resource.META, addons.size))
                return@publishIfLatestReceipt StreamLoadUpdate(emptyList(), update.settled, update.total, false)
            if (vod != null) {
                if (!update.resourceSettled(VortxResourceRequest.Resource.STREAM, addons.size))
                    return@publishIfLatestReceipt StreamLoadUpdate(emptyList(), update.settled, update.total, false)
                check(update.pages.all { page -> page.groups.all { group ->
                    group.status != "ready" || LivePublicationAccess.envelope(group.contentJson, true)
                } }) { "Provider restricted this title" }
            }
            // publishIfLatestReceipt holds the session. A presentation-only merge may
            // have replaced the edit receipt. Ask the current parental policy for each
            // title without carrying an old permission through a change of viewer.
            val policyRead = if (parental(read) && read.owner != session.playbackOwner()) session.read().also {
                check(it.owner.sameSource(read.owner)) { "Native playback owner changed" }
            } else read
            val admitted = update.pages.map { if (it.request.resource == VortxResourceRequest.Resource.META)
                policyPage(session, it, policyRead, slot, update.pages, ticket) else it }
            // A direct reply can beat the same installation's metadata. Do not expose that
            // row until its existing lookup has had a chance to report a locked video ID.
            val policy = if (context.station == null || vod != null) livePolicy(read) else unlocked
            if (checkedPolicy !== policy) {
                checkedPolicy = policy
                metadataAllowed.clear()
            }
            val waiting = !update.resourceSettled(VortxResourceRequest.Resource.META, addons.size)
            val withheld = if (!policy.protected) emptySet() else {
                for (page in admitted) if (page.request == metaRequest) {
                    for (group in page.groups) {
                        val source = group.addonId
                        if (source !in policy.playlists || source in metadataAllowed) continue
                        metadataAllowed[source] = group.items(metaRequest.resource).all { policy.allowsMetadata(source, it) }
                    }
                }
                addons.mapNotNullTo(mutableSetOf()) { addon ->
                    addon.id.takeIf { it in policy.playlists && !(metadataAllowed[it] ?: !waiting) }
                }
            }
            val allowed = if (withheld.isEmpty()) admitted else admitted.map { page ->
                if (page.groups.none { it.addonId in withheld }) page
                else page.copy(groups = page.groups.filterNot { it.addonId in withheld })
            }
            val downloadYear = if (context.downloadOnly) downloadMetadataYear(context,
                allowed.filter { it.request == metaRequest }.flatMap { it.groups }.flatMap { it.items(metaRequest.resource) })
            else null
            if (shown != null) {
                val selected = checkNotNull(context.episode)
                check(selected in shown.supplementalEpisodes) { "Episode selection expired" }
                if (!checkedSelection) {
                    check(allowed.filter { it.request == metaRequest }.all { page ->
                        page.groups.all { group ->
                            group.items(metaRequest.resource).all { agreesWithSelection(shown, selected, it) }
                        }
                    }) { "Episode details have changed. Open the title again." }
                    checkedSelection = true
                }
            }
            val projection = sourceBatch.project(allowed)
            // Never borrow the winning metadata from another installation or the display cache.
            val liveRows = if (type == MediaType.TV || type == MediaType.CHANNEL)
                mutableMapOf<SourceBinding, LivePublication>() else null
            val guides = if (liveRows != null && !parental(read) &&
                !context.prepared && !context.downloadOnly && !context.partyLookup && episodeId == null) {
                allowed.filter { it.request == metaRequest }.flatMap { it.groups }.groupBy { it.addonId }
                    .mapNotNull { (key, replies) ->
                        val addon = addons.singleOrNull { it.id == key } ?: return@mapNotNull null
                        val metaReply = replies.singleOrNull() ?: return@mapNotNull null
                        val meta = metaReply.items(metaRequest.resource).singleOrNull() ?: return@mapNotNull null
                        if (meta.opt("id") != id || meta.opt("type") != type.id) return@mapNotNull null
                        val videos = meta.optJSONArray("videos") ?: return@mapNotNull null
                        if ((0 until videos.length()).any {
                            !LiveGuidePolicy.exactProgrammeTime(videos.optJSONObject(it)?.opt("released") as? String)
                        }) return@mapNotNull null
                        val station = LiveGuideChannel(id, type.id, "", null, addon.transportUrl)
                        val guide = LiveGuidePolicy.programmes(videos, station)
                        if (guide.size < 2 || guide.size != videos.length()) return@mapNotNull null
                        // A rendered row drops unknown provider fields. Grant capture only from the
                        // matching, unambiguous raw direct reply on this exact foreground station.
                        val streamReply = if (context.station?.channel?.addonBase == addon.transportUrl)
                            allowed.filter { it.request == stream }.flatMap { it.groups }
                                .singleOrNull { it.addonId == key }?.takeIf { it.status == "ready" } else null
                        val direct = if (streamReply != null && LiveRecordRights.permitsEnvelope(metaReply.contentJson) &&
                            LiveRecordRights.permitsEnvelope(streamReply.contentJson)) streamReply.items(stream.resource) else emptyList()
                        addon.transportUrl to (guide to LiveRecordRights.urls(meta, direct))
                    }.toMap()
            } else emptyMap()
            val currentDetail = projection.detail
            if (vod != null) {
                val raw = allowed.singleOrNull { it.request == metaRequest }?.groups?.singleOrNull()
                    ?.items(metaRequest.resource)?.singleOrNull()
                check(raw != null && vod.acceptsVodMetadata(raw) && currentDetail != null &&
                    vod.acceptsVodDetail(currentDetail, policy, context.episode)) { "Title or episode changed" }
            }
            val detail: MetaDetail? = currentDetail ?: if (context.station?.exclusive == true) null else synchronized(this) {
                detailCache[type to id]?.takeIf { it.first.sameViewer(read.owner) && it.second.liveSource !in withheld }?.second
            }
            check(detail == null || (detail.id == id && detail.type == type)) { "Native metadata identity mismatch" }
            check(context.station != null || detail == null || livePolicy(read).allowsGeneral(detail)) { "Station unavailable" }
            if (movieDetail != null && (currentDetail != null ||
                    update.resourceSettled(VortxResourceRequest.Resource.META, addons.size))) {
                movieDetail.complete(currentDetail)
            }
            // Prepared metadata must be approved in this exact request, never borrowed from a
            // foreground cached title; include the expected episode coordinates, not just its id.
            val identityDetail = if (context.prepared || shown != null) currentDetail else detail
            val approved = !context.prepared && !parental(read) || identityDetail != null && if (type == MediaType.SERIES) {
                episodeId != null && identityDetail.videos.any { it.id == episodeId &&
                    (!context.prepared || context.downloadOnly || context.partyLookup || it.mayAutoAdvance()) &&
                    (context.episode == null || it.season == context.episode.season && it.episode == context.episode.episode) }
            } else episodeId == null || episodeId == id
            if (context.partyLookup && terminal && type == MediaType.SERIES) {
                val rows = checkNotNull(currentDetail).videos
                val episode = checkNotNull(context.episode)
                check(rows.singleOrNull { it.id == episode.id }?.let {
                    it.season == episode.season && it.episode == episode.episode && it.releasedDate?.isAfter(java.time.Instant.now()) != true
                } == true && rows.count { it.season == episode.season && it.episode == episode.episode } == 1)
            }
            if (!approved) {
                if (terminal) error("Stream identity is not in approved metadata")
                return@publishIfLatestReceipt StreamLoadUpdate(emptyList(), update.settled, update.total, false)
            }
            // A same-owner cached detail is useful for display, not authorization for a fresh
            // indexer query. Wait for this request's identity-checked, parental-approved metadata.
            if (currentDetail != null) approvedSearch = nativeNzbSearch(currentDetail, type, id, episodeId)
            val parsed = when {
                vod != null -> policy.generalStreams(projection.groups).mapNotNull { group ->
                    if (group.base != vod.channel.addonBase) return@mapNotNull null
                    val sources = group.streams.filterNot { it.liveEvidence }
                    if (sources.isEmpty()) null else group.copy(streams = sources)
                }
                context.station == null -> livePolicy(read).generalStreams(projection.groups)
                else -> projection.groups
            }
            val rawGroups = if (!context.downloadOnly) parsed.map { group ->
                if (group.streams.none { it.isUsenet }) group else {
                    // Unattributed NZBs have no route authority. An NZB carrying a torrent hash must
                    // never join torrent cache probes, cache decoration or torrent contributions.
                    val installed = addons.singleOrNull { it.transportUrl == group.base } != null
                    group.copy(streams = group.streams.mapNotNull { row ->
                        when {
                            !row.isUsenet -> row
                            !installed -> null
                            row.infoHash != null -> row.copy(infoHash = null)
                            else -> row
                        }
                    })
                }
            } else parsed.mapNotNull { group ->
                val files = group.streams.filter { DownloadReplacement.matchesMetadata(it, checkNotNull(currentDetail),
                    context.episode, downloadYear) }
                if (files.isEmpty()) null else group.copy(streams = files)
            }
            if (currentDetail != null) {
                val target = nativeSourceIndexTarget(currentDetail, type, id, episodeId, context.episode)
                val prior = context.poolTarget
                if (prior != null && prior != target) context.retirePool()
                else if (prior == null && target != null) context.poolTarget = target
            }
            val selectedEpisode = detail?.videos?.find { it.id == episodeId }
            val indexerGroups = if (nzbSourceAggregator?.isAdmitted(direct, coroutine.isActive) == true) direct.groups else emptyList()
            val pooled = context.poolResult?.takeIf { it.isCurrent(context.poolTarget) }
            val combined = mergeNzbGroups(rawGroups, indexerGroups) + (pooled?.groups() ?: emptyList())
            val groups = if (parental(read)) combined.map { group -> group.copy(streams = group.streams.filter {
                StreamRanking.passesUserFilters(it, com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT.copy(isKids = true))
            }) } else combined
            if (terminal && NativeStreamRows.enabled()) {
                val counts = NativeStreamRows.total(update.pages, stream, addons, sourceBatch::streamRequest)
                synchronized(this@NativeCatalogRepository) {
                    if (coroutine.isActive && !context.closed && NativeStreamRows.enabled()) context.streamRowCounts = counts
                }
            }
            val addonsUnavailable = terminal && addons.isNotEmpty() &&
                update.pages.none { it.request.resource == VortxResourceRequest.Resource.STREAM && it.groups.any { group -> group.status == "ready" } }
            val failedLookup = addonsUnavailable && groups.none { it.streams.isNotEmpty() } &&
                !(linked != null && linked.lookup.current() && linked.batch.notices.isNotEmpty())
            val failureReason = if (failedLookup) update.pages.filter { it.request.resource == VortxResourceRequest.Resource.STREAM }
                .flatMap { it.groups }.resourceFailureMessage() else null
            val bound = synchronized(this) {
                if (terminal && recoveryViewer != null && !context.prepared && !context.downloadOnly &&
                    !context.partyLookup && context.station == null && !parental(read) &&
                    (type == MediaType.MOVIE || type == MediaType.SERIES) && PlaybackOwnerEpoch.isCurrent(recoveryViewer)) {
                    context.recovery = SourceRecovery.capture(recoveryViewer, detail, issuedSearch, direct,
                        addons, update.pages, withheld, sourceBatch, rememberPlaying = true) { addon ->
                        retainedInstallation(addon) ?: serviceSlots.getValue(addon.id)
                    }
                }
                if (failureReason != null && context.recovery == null) error(failureReason)
                if (detail != null && !context.downloadOnly && !context.partyLookup && context.station?.exclusive != true) detailCache[type to id] = policyRead.owner to detail
                if (!initializedBindings) {
                    if (!context.prepared) {
                        foregroundSources?.takeIf { it !== context }?.retirePool()
                        foregroundSources = context
                        resolveSequence.incrementAndGet()
                    }
                    initializedBindings = true
                }
                if (installationOwner?.sameInstallations(read.owner) != true) {
                    if (installationOwner?.sameViewer(read.owner) != true) installations.clear()
                    else installations.values.removeAll { it.retired() }
                    installationOwner = read.owner
                }
                groups.mapIndexed { index, group ->
                    val directGroup = indexerGroups.getOrNull(index - rawGroups.size)
                    val matched = if (directGroup != null) indexerInstallation(direct, directGroup.base)
                        else if (group.base.isBlank()) null else addons.singleOrNull { it.transportUrl == group.base }
                        ?.let { addon ->
                            val captured = serviceSlots.getValue(addon.id)
                            retainedInstallation(addon) ?: captured.also {
                                if (it.serviceRoutes?.current() != false) installations[addon.id] =
                                    NativeInstalledSource(it, read.owner.installationRevision, identities[addon.id])
                            }
                        }
                    val origin = if (directGroup == null && matched != null) context.pinOrigins[group.base]
                        else group.pinOrigin ?: SourcePinOrigin.local(group.base)
                    group.copy(pinOrigin = origin, addonSlot = addonSlots[group.base] ?: Int.MAX_VALUE,
                        streams = group.streams.map row@ { source ->
                        if (source.archive != null) return@row source // no playback token for a display-only refusal
                        // Only the separately admitted repository pool is a standalone torrent.
                        // A missing or ambiguous transport is never resolved by its display name.
                        val installation = matched ?: if (source.isTorrent &&
                            group.base != com.vortx.android.singularity.SourceIndexClient.GROUP_ID) unresolvedInstallation else null
                        // A later partial must not revoke the source token already being resolved.
                        val poolBinding = if (group.base == com.vortx.android.singularity.SourceIndexClient.GROUP_ID)
                            requireNotNull(pooled?.binding(source)) { "Unadmitted pooled source" } else null
                        check(!source.isMediaServer) { "Unadmitted server source" }
                        val tokenKey = if (poolBinding != null) listOf("repository-pool", source.id)
                        else if (source.isUsenet) listOf("repository-usenet", installation, source)
                        else listOf(installation, source.addon, source.id, source.fileIdx, source.fileMustInclude,
                            source.videoHash, source.videoSize, source.filename, source.bingeGroup, source.url, source.infoHash,
                            if (liveRows != null) source.requestHeaders.toMap() else null)
                        val token = tokens.getOrPut(tokenKey) { java.util.UUID.randomUUID().toString() }
                        val binding = context.bindSource(source, token, installation, detail, selectedEpisode, poolBinding)
                        val row = source.copy(nativePlaybackToken = token, sourceInstallation = installation)
                            .withIndexedTorrentEvidence(source)
                        val guide = guides[group.base]
                        val schedule = guide?.first
                        val url = row.url
                        if (liveRows != null && schedule != null && installation != null && url != null &&
                            poolBinding == null && !source.isUsenet && source.infoHash == null) {
                            val recordable = url in guide.second
                            liveRows[binding] = binding.liveGuide?.takeIf {
                                it.accepts(row) && it.schedule == schedule && it.recordable == recordable
                            } ?: LivePublication(schedule, installation, recordable, url, row.requestHeaders.toMap())
                        }
                        row
                    })
                } + context.bindServerGroups()
            }
            val authorization = context.poolAdmission()
            synchronized(this@NativeCatalogRepository) {
                context.latestGroups = bound
                if (foregroundMovie && currentDetail != null) context.receivedMovie = currentDetail
                linked?.addonsUnavailable = addonsUnavailable
                // A new partial may withdraw rewind authority without cancelling an ordinary resolve.
                if (liveRows != null) context.bindings.values.forEach { it.liveGuide = liveRows[it] }
                context.indexerResult = direct
                if (context.poolResult?.isRetired(context.poolTarget) == false) {
                    sourcePublications[context.sourcePublicationId] = java.lang.ref.WeakReference(context)
                }
                val target = context.poolTarget
                val sourceIndex = sourceIndexSource
                if (!serverUpdate && !context.prepared && target != null && authorization != null && sourceIndex != null && rawGroups.isNotEmpty()) {
                    context.hoardPending = com.vortx.android.singularity.SourceIndexClient.descriptors(rawGroups)
                    if (context.hoardJob?.isActive != true) {
                        val nextWorker = sourceIndex.launch(start = CoroutineStart.LAZY) {
                            val worker = currentCoroutineContext()[Job]
                            while (authorization.isCurrent()) {
                                val descriptors = synchronized(this@NativeCatalogRepository) {
                                    if (context.hoardPending.isEmpty()) {
                                        // Release the worker slot with the empty decision, before Job completion.
                                        if (context.hoardJob === worker) context.hoardJob = null
                                        null
                                    } else context.hoardPending.also { context.hoardPending = emptyList() }
                                }
                                if (descriptors == null) break
                                sourceIndex.hoard(target, descriptors, authorization)
                            }
                        }
                        // Install ownership before IO can finish the worker body or release its slot.
                        context.hoardJob = nextWorker
                        nextWorker.start()
                    }
                }
            }
            if (failureReason != null) throw SourceLookupFailed(context.sourcePublicationId, failureReason)
            val allStreams = update.resourceSettled(VortxResourceRequest.Resource.STREAM, addons.size) &&
                withheld.none { it !in metadataAllowed }
            // Only a watched release can use this narrower signal. Wait for every metadata peer
            // (including embedded files) and a complete stream response from that same installation.
            val confirmed = if (!update.waitingForWatchedEpisode && (!allStreams || resumeStream != null) &&
                type == MediaType.SERIES && shown == null &&
                !context.downloadOnly && !context.partyLookup && linked == null &&
                (resumeStream != null || indexerFinished && context.isPoolRetired()) &&
                !parental(read) && update.resourceSettled(VortxResourceRequest.Resource.META, addons.size))
                currentDetail?.serverEpisode(episodeId)?.takeIf { it.mayAutoAdvance() } else null
            val movie = foregroundMovie && !allStreams && shown == null && linked == null &&
                indexerFinished && context.isPoolRetired() && update.resourceSettled(VortxResourceRequest.Resource.META, addons.size)
            val finishedInstallations = if (confirmed == null && !movie) emptySet() else {
                val finished = allowed.mapNotNull { page ->
                    if (page.request.resource != VortxResourceRequest.Resource.STREAM) return@mapNotNull null
                    val group = page.groups.singleOrNull()?.takeIf { it.status == "ready" } ?: return@mapNotNull null
                    val base = page.sourceUrls[group.addonId] ?: return@mapNotNull null
                    // Movies can have a separate video ID, or fall back to the title ID per provider.
                    val addon = addons.singleOrNull { it.id == group.addonId && it.transportUrl == base } ?: return@mapNotNull null
                    base.takeIf { page.request == sourceBatch.streamRequest(addon) }
                }.toSet()
                buildSet {
                    for (group in bound) if (group.base in finished &&
                        (resumeStream == null || group.base == resumeStream.transportUrl)) {
                        group.streams.firstNotNullOfOrNull { it.sourceInstallation }?.let { add(it) }
                    }
                }
            }
            StreamLoadUpdate(bound, update.settled, update.total, terminal,
                selectionReady = terminal || serversFinished && indexerFinished && bound.any { it.streams.isNotEmpty() } && allStreams,
                sourcePublicationId = context.sourcePublicationId,
                settledEpisodeSources = if (confirmed != null) finishedInstallations.associateWith { confirmed } else emptyMap(),
                settledMovieSources = if (movie) finishedInstallations else emptySet())
        }?.let { snapshot ->
            // Keep progressive rows visible. Only automatic selection waits for required contributors.
            val maySelect = snapshot.selectionReady || snapshot.settledEpisodeSources.isNotEmpty() ||
                snapshot.settledMovieSources.isNotEmpty()
            if (!maySelect || !SourceDecisions.settlementEnabled) return@let snapshot
            // Required stream work can settle before unrelated metadata and background receipts.
            val allowed = SourceDecisions.allowSelection(maySelect, snapshot.timedOut) {
                coroutine.isActive && context.isCurrent()
            }
            // A newer provider receipt may have arrived while the query ran outside the lock.
            session.publishIfLatestReceipt(slot, read.owner, update.pages, ticket) {
                coroutine.ensureActive()
                check(sessionProvider() === session && synchronized(this@NativeCatalogRepository) { !context.closed })
                if (allowed) snapshot else snapshot.copy(selectionReady = false, settledEpisodeSources = emptyMap(),
                    settledMovieSources = emptySet())
            }
        }
        try { coroutineScope {
            val events = Channel<StreamEvent>(capacity = 1)
            val coordinatorScope = this
            var indexerJob: Job? = null
            var serverJob: Job? = null
            var poolStarted = false
            var poolFinished = context.poolAdmission() == null
            // Series history stores a display label, not a provider identity. An installed
            // add-on can share that label through its host or manifest. Keep normal timing
            // in that case, even if the installed source returns no rows on this request.
            val wantsPool = !poolFinished && type == MediaType.SERIES && !episodeId.isNullOrBlank() &&
                wantedAddon.equals(com.vortx.android.singularity.SourceIndexClient.GROUP_ADDON, ignoreCase = true) &&
                addons.none { addon ->
                    val host = runCatching { URI(addon.transportUrl).host }.getOrNull() ?: addon.transportUrl
                    host.equals(wantedAddon, ignoreCase = true) ||
                        addon.manifestJson?.let { JSONObject(it).optString("name").trim() }.equals(wantedAddon, ignoreCase = true)
                }
            var preferenceTimer: Job? = null
            var preferredWindowClosed = false
            var held: StreamLoadUpdate? = null
            fun admitServerDecision(snapshot: StreamLoadUpdate) {
                if (linked == null) return
                synchronized(this@NativeCatalogRepository) {
                    check(foregroundSources === context && !context.closed) { "Native request superseded" }
                    linked.published = snapshot.selectionReady
                    linked.canRetry = snapshot.terminal
                }
            }
            suspend fun present(snapshot: StreamLoadUpdate) {
                if (linked != null && !snapshot.terminal && snapshot.groups.none { it.streams.isNotEmpty() }) return
                // Only the explicitly preferred participant may hold an otherwise ready decision.
                // Its receipt, never a matching display name, releases the request. Paint every partial.
                val waiting = wantsPool && !poolFinished && !preferredWindowClosed
                // Required providers can spend this window too. Never start another 12 seconds
                // when the final required provider or indexer finishes.
                if (waiting && preferenceTimer == null &&
                    (snapshot.selectionReady || snapshot.groups.any { group -> group.streams.any { it.isFeatureCandidate } })) {
                    preferenceTimer = launch {
                        awaitPreferredPoolDeadline()
                        events.send(StreamEvent.PoolPreferenceElapsed)
                    }
                }
                held = snapshot.takeIf { waiting && it.selectionReady }
                val visible = if (held != null) snapshot.copy(selectionReady = false) else snapshot
                admitServerDecision(visible)
                val manual = movieReady != null && movieDetail?.isCompleted == false &&
                    !visible.selectionReady && !movieReady.settled.isCompleted
                val signal = if (manual) movieReady.partial else movieReady?.settled
                emit(if (manual) visible.copy(manualMovieRowsOnly = true) else visible)
                if (signal != null && !signal.isCompleted && visible.groups.any { group -> group.streams.any { row ->
                        if (manual) row.manualMovieLink()
                        else visible.selectionReady && row.isFeatureCandidate && row.nativePlaybackToken != null
                    } }) signal.complete(Unit)
            }
            context.poolRevoked = { coordinatorScope.launch { runCatching { events.send(StreamEvent.PoolRevoked) } } }
            val ownerWatcher = launch {
                session.updates.first { !session.acceptsSelectionOwner(read.owner) || sessionProvider() !== session }
                error("Native account changed")
            }
            val providers = launch {
                check(context.stationCurrent()) { "Station changed" }
                try {
                    session.loadProviders(slot, read.owner, legs, issueInitialReceipt = linked != null,
                        background = context.prepared, focused = focused, advanceStream = advanceStream) { update, ticket ->
                        synchronized(this@NativeCatalogRepository) {
                            check(!context.closed) { "Native source consumer closed" }
                            context.ticket = ticket
                        }
                        val accepted = CompletableDeferred<Unit>()
                        events.send(StreamEvent.Providers(update, ticket, accepted))
                        // Backpressure prevents provider receipts from outrunning this coordinator.
                        accepted.await()
                    }
                } finally { focused?.retire() }
                events.send(StreamEvent.ProvidersFinished)
            }
            try {
                while (!providersFinished || !indexerFinished || !poolFinished || !serversFinished) {
                    val event = events.receive()
                    when (event) {
                        is StreamEvent.Providers -> {
                            lastUpdate = event.update; lastTicket = event.ticket
                            val snapshot = publish(lastUpdate, event.ticket, terminal = false)
                            if (linked != null && serverJob == null) {
                                serverJob = launch {
                                    var completed = false
                                    linked.lookup.collect(admitted = context::isCurrent) { batch ->
                                        if (batch.finished || batch.rows.isNotEmpty()) events.send(StreamEvent.Servers(batch))
                                        completed = batch.finished
                                    }
                                    if (!completed) events.send(StreamEvent.Servers(MediaServerLookup.Batch(emptyList(), emptyList(), true)))
                                }
                            }
                            if (!indexerStarted && indexerScope != null) approvedSearch?.let { search ->
                                issuedSearch = search
                                indexerStarted = true
                                indexerJob = launch {
                                    val result = try { Result.success(nzbSourceAggregator!!.aggregate(search, indexerScope)) }
                                    catch (cancelled: CancellationException) {
                                        // Caller/owner retirement already cancels the coordinator. A
                                        // contributor's own cancellation must reach it too, not strand
                                        // the request forever waiting for an unreported completion.
                                        currentCoroutineContext().ensureActive()
                                        Result.failure(cancelled)
                                    }
                                    catch (_: Exception) { Result.success(NzbSourceAggregation.empty()) }
                                    events.send(StreamEvent.Indexer(result))
                                }
                            }
                            if (!poolStarted && !poolFinished) context.poolTarget?.let { target ->
                                val authorization = context.poolAdmission()
                                if (authorization == null) poolFinished = true else {
                                    poolStarted = true
                                    context.poolJob = launch {
                                        val result = try { sourceIndexSource?.load(target, authorization) }
                                        catch (cancelled: CancellationException) {
                                            currentCoroutineContext().ensureActive()
                                            null
                                        } catch (_: Exception) { null }
                                        events.send(StreamEvent.Pool(result))
                                    }
                                }
                            }
                            snapshot?.let { present(it) }
                            event.accepted.complete(Unit)
                        }
                        is StreamEvent.Indexer -> { direct = event.result.getOrThrow(); indexerFinished = true }
                        is StreamEvent.Servers -> {
                            check(context.isCurrent()) { "Media server owner changed" }
                            if (event.batch.rows.isNotEmpty() && !editionPrepared) {
                                editionResume.prepare(read.owner)
                                editionPrepared = true
                            }
                            serversFinished = event.batch.finished
                            checkNotNull(linked).batch = event.batch
                        }
                        is StreamEvent.Pool -> {
                            context.poolResult = event.result?.takeIf { it.isCurrent(context.poolTarget) }
                            poolFinished = true
                        }
                        StreamEvent.PoolRevoked -> { context.poolResult = null; poolFinished = true }
                        StreamEvent.PoolPreferenceElapsed -> {
                            preferredWindowClosed = true
                            val snapshot = held ?: continue
                            held = null
                            // Release only the decision from the latest admitted receipt. Rebuilding
                            // the projection would repeat contribution and cache work. A later pool
                            // response can still appear in the list without spending a second intent.
                            val ticket = lastTicket ?: continue
                            check(context.isCurrent()) { "Native source owner changed" }
                            session.publishIfLatestReceipt(slot, read.owner, lastUpdate.pages, ticket) {
                                coroutine.ensureActive()
                                check(sessionProvider() === session && synchronized(this@NativeCatalogRepository) { !context.closed })
                                snapshot.copy(selectionOnly = true)
                            }?.let {
                                admitServerDecision(it)
                                emit(it)
                            }
                            continue
                        }
                        StreamEvent.ProvidersFinished -> {
                            providersFinished = true
                            // No current approved metadata: suppress, rather than retarget, the query.
                            if (!indexerStarted) indexerFinished = true
                            if (!poolStarted) poolFinished = true
                        }
                    }
                    if (event !is StreamEvent.Providers) {
                        // A provider may have advanced its receipt just before sending its event.
                        // Defer that one partial; the queued callback will publish the retained direct
                        // result with the newer receipt. Slot/owner replacement still throws.
                        lastTicket?.let { ticket ->
                            publish(lastUpdate, ticket, providersFinished && indexerFinished && poolFinished && serversFinished,
                                serverUpdate = event is StreamEvent.Servers)?.let { present(it) }
                        }
                    }
                }
            } finally {
                preferenceTimer?.cancel()
                providers.cancel(); indexerJob?.cancel(); serverJob?.cancel(); ownerWatcher.cancel(); events.cancel()
                context.poolJob?.cancel()
                context.poolRevoked = null
            }
        } } finally {
            context.retireTicket()
            if (!initializedBindings) context.retirePool()
        }
    }.flowOn(Dispatchers.IO)
    suspend fun subtitles(type: MediaType, videoID: String, extra: List<Pair<String, String>> = emptyList()): Result<String> = attempt {
        val session = session(); val read = session.read()
        val addons = livePolicy(read).generalProviders(registry(read), type, videoID) { it.id }
        if (parental(read)) check(synchronized(this) { detailCache.values.any { (owner, meta) -> owner.sameViewer(read.owner) && meta.type == type &&
            (meta.id == videoID || meta.videos.any { it.id == videoID }) } }) { "Approved native metadata required for subtitles" }
        val page = session.load("subtitles", read.owner, listOf(VortxResourceRequest(VortxResourceRequest.Resource.SUBTITLES, type.id, videoID, extra) to addons)).single()
        requireSettled(page)
        session.publish("subtitles", read.owner, listOf(page)) {
            check(livePolicy(read).generalProviders(addons, type, videoID) { it.id }.size == addons.size)
            VortxResourceProjection.subtitles(page, addons)
        }
    }
    private fun requireSettled(page: VortxResourceSnapshot) {
        // Empty registry is a legitimate empty account; failed requested providers are never empty success.
        check(page.groups.isEmpty() || page.groups.any { it.status == "ready" }) { page.groups.resourceFailureMessage() }
    }
    private fun requireAnySettled(pages: List<VortxResourceSnapshot>) {
        val groups = pages.flatMap { it.groups }
        check(groups.isEmpty() || groups.any { it.status == "ready" }) { groups.resourceFailureMessage() }
    }
    private fun decorate(detail: MetaDetail, read: VortxNativeRead, provisional: Boolean = false): MetaDetail {
        val saved = savedItems(read).firstOrNull { it.id == detail.id && it.type == detail.type }
        val playback = session().detailPlayback(read.owner).checkedPlayback(read)
        val watched = playback.getJSONObject("watchedVideoIdsByTitle").optJSONArray(detail.id)?.strings()?.toSet().orEmpty()
        val resume = playback.getJSONArray("continueWatching").objects().find { it.getString("metaId") == detail.id }
        val display = if (!provisional) detail else {
            val cached = synchronized(this) { detailCache[detail.type to detail.id]?.takeIf { it.first.sameSource(read.owner) }?.second }
            val name = saved?.name ?: resume?.optStringOrNull("name")
            detail.copy(name = cached?.name ?: name?.takeUnless { it.isBlank() || it == detail.id } ?: detail.name,
                poster = cached?.poster ?: saved?.poster ?: resume?.optStringOrNull("poster"))
        }
        val titles = playback.getJSONObject("watchedTitles")
        val guide = if (detail.type == MediaType.MOVIE && !provisional && !parental(read)) {
            filmOrders()?.completed(detail.id) { titles.optInt(it, 0) }
        } else null
        return display.copy(relations = livePolicy(read).generalRelations(display.relations),
            watchedVideoIds = watched, filmGuide = guide, libraryItem = LibraryItemInfo(detail.id, saved == null, saved == null,
            resume?.optStringOrNull("videoId"), resume?.getLong("offsetMs") ?: 0, resume?.getLong("durationMs") ?: 0,
            titles.optInt(detail.id, 0)))
    }

    private fun cachedMovie(owner: VortxNativeOwner, id: String): MetaDetail? = synchronized(this) {
        detailCache[MediaType.MOVIE to id]?.takeIf { it.first.sameSource(owner) }?.second
    }

    /** Use the same mounted-account publication gate as profile metadata. No state serialization on render. */
    private fun <K> finishReceipt(session: VortxNativeSession, owner: VortxNativeOwner, update: Long,
                                  rows: Map<K, FinishTime>, token: PlaybackOwnerToken?): FinishTimes<K> {
        val publication = captureAddonPublication?.invoke(session, update)
        return FinishTimes(rows) {
            token != null && PlaybackOwnerEpoch.isCurrent(token) && session.sourceGenerationMatches(owner) &&
                session.updates.value == update && runCatching {
                    if (captureAddonPublication == null) sessionProvider() === session
                    else publication?.invoke {} == true
                }.getOrDefault(false)
        }
    }

    internal suspend fun downloadFinishTimes(records: List<DownloadRecord>, profileId: String, token: PlaybackOwnerToken):
        FinishTimes<DownloadRecord>? = attempt {
        check(PlaybackOwnerEpoch.isCurrent(token))
        val session = session()
        session.withCurrentRead { read ->
            check(read.owner.profileID == profileId && !parental(read) && PlaybackOwnerEpoch.isCurrent(token))
            val update = session.updates.value
            val index = NativeFinishTime(playback(read, session), library(read))
            val times = index.downloads(records) { cachedMovie(read.owner, it) }
            finishReceipt(session, read.owner, update, times, token)
        }
    }.getOrNull()

    override suspend fun library(requestJson: String?): Result<LibraryResult> = attempt {
        val token = PlaybackOwnerEpoch.capture()
        val session = session()
        val update = session.updates.value
        val read = session.read()
        val request = requestJson?.let(::JSONObject) ?: JSONObject().put("type", "all").put("sort", "recent")
        val type = request.getString("type"); val sort = request.getString("sort")
        require(sort in setOf("recent", "name"))
        // Saved titles, then every title watched or started that the viewer has not removed (twin of Apple).
        val saved = savedItems(read)
        val records = read.state.optJSONObject("nativeSync")?.optJSONObject("libraries")
            ?.optJSONObject(read.owner.profileID)?.optJSONObject("records")
        val projection = playback(read, session)
        val watched = NativePreviouslyWatched.titles(projection, saved.map { it.id }.toSet()) { kind, id ->
            records?.optJSONObject("$kind:$id")?.optLong("removedAt", 0)
        }
        val all = visibleLocal(saved + watched, read); var items = all.filter { type == "all" || it.type.id == type }
        if (sort == "name") items = items.sortedBy { it.name.lowercase() }
        fun wire(t: String = type, s: String = sort) = JSONObject().put("type", t).put("sort", s).toString()
        val times = NativeFinishTime(projection, library(read)).library(items) { cachedMovie(read.owner, it) }
        session.owned(read.owner) { LibraryResult(items, LibraryFilters(
            types = (listOf("all") + all.map { it.type.id }.distinct()).map { LibraryTypeOption(it, it == type, wire(t = it)) },
            sorts = listOf("recent", "name").map { LibrarySortOption(it, it == sort, wire(s = it)) }), owner = owner(read.owner),
            finishTimes = finishReceipt(session, read.owner, update, times, token)) }
    }
    internal class LibraryTransferOwner(val identity: ContinueWatchingOwner, private val retained: () -> Boolean) {
        fun current(): Boolean = runCatching(retained).getOrDefault(false)
    }

    /** IO only. Capture the full parental policy and exact native revision before the chooser.
     * Keep the owner alone, never the full read. Ordinary library adds retain this revision. */
    internal fun libraryTransferOwner(): LibraryTransferOwner {
        val captured = session()
        return captured.withCurrentRead { read ->
            check(!parental(read))
            val expected = read.owner
            LibraryTransferOwner(owner(expected)) {
                sessionProvider() === captured && captured.acceptsSourceOwner(expected)
            }
        }
    }

    override suspend fun libraryPortableItems(now: String) = libraryPortableItems(now, null)

    internal suspend fun libraryPortableItems(
        now: String, expected: ContinueWatchingOwner?,
    ): Result<List<LibraryPortability.Item>> = attempt {
        val captured = session()
        captured.withCurrentRead { read ->
            check(!parental(read) && (expected == null || owner(read.owner) == expected))
            val saved = savedItems(read)
            if (saved.isEmpty()) return@withCurrentRead emptyList()
            // One playback projection per export. Preserve the first resume and the order of
            // unique watched episodes used by the detail projection, without re-reading each row.
            val progress = playback(read, captured)
            val watched = progress.getJSONObject("watchedVideoIdsByTitle")
            val resumes = progress.getJSONArray("continueWatching").objects().asReversed().associateBy { it.getString("metaId") }
            saved.map { item ->
                val resume = resumes[item.id]
                LibraryPortability.Item(item.id, item.type.id, item.name, item.poster, resume?.optStringOrNull("videoId"),
                    (resume?.getLong("offsetMs") ?: 0L).coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
                    (resume?.getLong("durationMs") ?: 0L).coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
                    now, watched.optJSONArray(item.id)?.strings()?.distinct().orEmpty())
            }.also { check(sessionProvider() === captured) }
        }
    }
    private fun addAction(item: MetaItem, read: VortxNativeRead): JSONObject {
        val cached = synchronized(this) { detailCache[item.type to item.id]?.takeIf { it.first == read.owner }?.second }
        return action("add_library_item").put("profileId", read.owner.profileID)
            .put("item", nativeLibraryItemPayload(item, cached))
    }
    override suspend fun addToLibrary(item: MetaItem) = attempt { val session = session(); val read = session.read(); session.dispatch(listOf(addAction(item, read)), read.owner); Unit }
    /** A file picker may outlive its viewer. Recheck both the original native owner after the
     * IO hop and the host's access immediately before this candidate can be committed. */
    internal suspend fun addToLibrary(item: MetaItem, expected: ContinueWatchingOwner, current: () -> Boolean) = attempt {
        val caller = currentCoroutineContext()
        val session = session()
        val read = session.read()
        check(owner(read.owner) == expected && !parental(read) && current())
        session.dispatch(listOf(addAction(item, read)), read.owner, beforeCommit = {
            caller.ensureActive()
            check(current() && sessionProvider() === session)
        })
        Unit
    }
    override suspend fun saveToLibrary(item: MetaItem) = saveLibraryCard(item, null) { true }
    internal suspend fun saveLibraryCard(item: MetaItem, expected: ContinueWatchingOwner?, current: () -> Boolean) = attempt {
        val session = session()
        val read = session.read()
        check(current() && (expected == null || owner(read.owner) == expected && !parental(read)))
        dispatchLibraryMirror(session, read.owner, addAction(item, read), true, item.type, item.id, current)
    }

    private suspend fun dispatchLibraryMirror(session: VortxNativeSession, owner: VortxNativeOwner,
        command: JSONObject, added: Boolean, type: MediaType, id: String, current: () -> Boolean = { true }) {
        val caller = currentCoroutineContext()
        synchronized(session) {
            val origin = runCatching { captureLibraryMirrorOrigin(session, owner) }.getOrNull()
            caller.ensureActive()
            session.dispatch(listOf(command), owner, beforeCommit = { check(current()) })
            // The next mutation must not enroll ahead of this checkpoint. Recheck the
            // original owner and mount before handing off the work, while still serialized.
            if (origin != null) {
                try {
                    origin.admit {
                        caller.ensureActive()
                        mirrorLibrary(origin, added, type, id)
                        true
                    }
                } catch (_: Exception) {
                    // Optional scheduling cannot change an already-committed result.
                    // The original caller's cancellation is checked separately below.
                }
            }
        }
        caller.ensureActive()
    }
    override suspend fun removeFromLibrary(id: String) = removeLibraryCard(id, null, null) { true }
    internal suspend fun removeLibraryCard(id: String, expected: ContinueWatchingOwner?, type: MediaType?,
                                           current: () -> Boolean) = attempt {
        DiagnosticsLog.log("library", "action=remove_saved surface=library")
        val session = session(); val read = session.read(); val saved = savedItems(read).filter { it.id == id }
        check(current() && (expected == null || owner(read.owner) == expected))
        if (saved.isEmpty()) {
            // Watched-only Library title (twin of Apple): record the removal under its watch type. It was never
            // saved, so no watchlist was written for it and none is edited.
            val kind = checkNotNull(NativePreviouslyWatched.type(playback(read), id)) { "Unknown native library title" }
            check(type == null || type.id == kind)
            session.dispatch(listOf(action("remove_library_item").put("profileId", read.owner.profileID).put("key", "$kind:$id")),
                read.owner, beforeCommit = { check(current()) })
        } else {
            val item = saved.single()
            check(type == null || item.type == type)
            dispatchLibraryMirror(session, read.owner,
                action("remove_library_item").put("profileId", read.owner.profileID).put("key", "${item.type.id}:$id"),
                false, item.type, id, current)
        }
        Unit
    }
    override suspend fun addToLibrary(type: MediaType, id: String, name: String, poster: String?): Result<MetaDetail> = attempt {
        addToLibrary(MetaItem(id, type, name, poster)).getOrThrow(); peekMeta(type, id) ?: meta(type, id).getOrThrow()
    }
    override suspend fun saveToLibrary(type: MediaType, id: String, name: String, poster: String?): Result<MetaDetail> = attempt {
        saveToLibrary(MetaItem(id, type, name, poster)).getOrThrow(); peekMeta(type, id) ?: meta(type, id).getOrThrow()
    }
    override suspend fun removeFromLibrary(type: MediaType, id: String): Result<MetaDetail> = attempt {
        DiagnosticsLog.log("library", "action=remove_saved surface=detail")
        val session = session(); val read = session.read()
        dispatchLibraryMirror(session, read.owner,
            action("remove_library_item").put("profileId", read.owner.profileID).put("key", "${type.id}:$id"),
            false, type, id)
        peekMeta(type, id) ?: meta(type, id).getOrThrow()
    }
    private fun requireWatchIdentity(read: VortxNativeRead, type: MediaType, id: String) {
        require(type == MediaType.MOVIE || type == MediaType.SERIES) { "Native progress supports movies and series only" }
        check(savedItems(read).none { it.id == id && it.type != type }) { "Ambiguous native watch media identity" }
    }
    override suspend fun removeFromContinueWatching(target: ContinueWatchingDismissal) = attempt {
        DiagnosticsLog.log("library", "action=dismiss_continue_watching surface=menu")
        val session = session(); val read = session.read(); check(owner(read.owner) == target.owner)
        requireWatchIdentity(read, target.type, target.id)
        session.dispatch(listOf(action("remove_from_continue_watching").put("metaId", target.id)), read.owner); Unit
    }
    override suspend fun setCatalogWatched(item: MetaItem, isWatched: Boolean) = markLibraryCard(item, isWatched, null) { true }
    internal suspend fun markLibraryCard(item: MetaItem, isWatched: Boolean, expected: ContinueWatchingOwner?,
                                         current: () -> Boolean) = attempt {
        val session = session(); val read = session.read(); requireWatchIdentity(read, item.type, item.id)
        check(current() && (expected == null || owner(read.owner) == expected))
        if (item.type == MediaType.SERIES) {
            mutateWatchInventory(session, read, item.type, item.id, isWatched, guard = { check(current()) }) { it.videos.map(Episode::id) }
        } else dispatchWatched(session, read, MetaDetail(item.id, item.type, item.name, poster = item.poster), null, isWatched,
            guard = { check(current()) })
        Unit
    }
    override suspend fun setWatched(type: MediaType, id: String, isWatched: Boolean): Result<MetaDetail> = attempt {
        val session = session(); val read = session.read(); requireWatchIdentity(read, type, id)
        mutateWatchInventory(session, read, type, id, isWatched) { if (type == MediaType.SERIES) it.videos.map(Episode::id) else null }
    }
    override suspend fun setVideoWatched(type: MediaType, id: String, videoId: String, season: Int?, episode: Int?, isWatched: Boolean): Result<MetaDetail> = attempt {
        val session = session(); val read = session.read(); requireWatchIdentity(read, type, id)
        mutateWatchInventory(session, read, type, id, isWatched) { detail ->
            if (type == MediaType.MOVIE) {
                require(videoId == id && season == null && episode == null) { "Exact movie identity required" }; null
            } else {
                val selected = requireNotNull(detail.videos.singleOrNull { it.id == videoId }) { "Video is not in the returned inventory" }
                require((season == null || season == selected.season) && (episode == null || episode == selected.episode)) { "Episode identity mismatch" }
                listOf(selected.id)
            }
        }
    }
    override suspend fun setSeasonWatched(type: MediaType, id: String, season: Int, isWatched: Boolean): Result<MetaDetail> = attempt {
        require(type == MediaType.SERIES && season >= 0) { "A series season is required" }
        val session = session(); val read = session.read(); requireWatchIdentity(read, type, id)
        mutateWatchInventory(session, read, type, id, isWatched) { detail ->
            detail.videos.filter { it.season == season }.map(Episode::id).also { require(it.isNotEmpty()) { "Exact season inventory required" } }
        }
    }

    internal suspend fun inspectTvSeries(detail: MetaDetail, mount: Any, profile: String,
                                         through: Episode? = null, current: () -> Boolean) = attempt {
        val session = session()
        check(session === mount && current())
        val update = session.updates.value
        val read = session.read()
        check(read.owner.profileID == profile)
        requireWatchIdentity(read, detail.type, detail.id)
        val now = java.time.Instant.now()
        val library = if (through == null) null else {
            check(!parental(read))
            library(read)
        }
        val plan = TvSeriesPlan.preview(read.owner, detail, playback(read, session), now, library)
        if (through == null) plan else {
            check(session.updates.value == update && current())
            checkNotNull(plan.throughEpisode(through, now))
        }
    }

    internal suspend fun applyTvSeries(plan: TvSeriesPlan, current: () -> Boolean) = attempt {
        val session = session()
        // The metadata load suspends. A history update can change the library without replacing the owner.
        val update = session.updates.value
        val read = session.read()
        check(current() && plan.owner.sameSource(read.owner) && plan.ids.isNotEmpty())
        if (plan.prefix != null) check(!parental(read))
        requireWatchIdentity(read, MediaType.SERIES, plan.title)
        val job = kotlinx.coroutines.currentCoroutineContext()[kotlinx.coroutines.Job]
        var inverse: TvSeriesPlan? = null
        val fresh = mutateWatchInventory(session, read, MediaType.SERIES, plan.title, plan.mark,
            tvPlan = plan, guard = {
                check(job?.isActive == true && current())
                if (plan.prefix != null) check(session.updates.value == update && sessionProvider() === session)
            },
            onVerified = { inverse = it }) { plan.ids }
        fresh to checkNotNull(inverse)
    }

    private suspend fun mutateWatchInventory(session: VortxNativeSession, read: VortxNativeRead, type: MediaType, id: String,
                                            watched: Boolean, tvPlan: TvSeriesPlan? = null,
                                            guard: () -> Unit = {}, onVerified: (TvSeriesPlan) -> Unit = {},
                                            select: (MetaDetail) -> List<String>?): MetaDetail {
        // An isolated consumer never cancels/replaces the screen's visible meta or stream load.
        val slot = "watch-mutation"
        val addons = livePolicy(read).generalProviders(registry(read), type, id) { it.id }
        val page = session.load(slot, read.owner, listOf(VortxResourceRequest(VortxResourceRequest.Resource.META, type.id, id) to addons)).single()
        requireSettled(page)
        val approved = policyPage(page, read, slot, listOf(page))
        val raw = requireNotNull(approved.groups.firstNotNullOfOrNull { it.items(VortxResourceRequest.Resource.META).firstOrNull() }) {
            "Authoritative watch metadata unavailable or blocked"
        }
        require(raw.getString("id") == id && raw.getString("type") == type.id) { "Watch metadata identity mismatch" }
        if (type == MediaType.SERIES) {
            if (tvPlan?.prefix != null) tvPlan.requireRawPrefix(raw)
            val videos = raw.getJSONArray("videos").objects()
            require(videos.isNotEmpty() && videos.size <= 10_000 && videos.map { it.getString("id") }.distinct().size == videos.size) { "Complete unambiguous returned inventory required" }
            videos.forEach { video ->
                require(video.getString("id").isNotBlank() && video.getString("id") != id)
                for (key in listOf("season", "episode")) {
                    val value = video.get(key)
                    require(value is Number && java.math.BigDecimal(value.toString()).let { it.signum() >= 0 && it <= java.math.BigDecimal(Int.MAX_VALUE) && it.stripTrailingZeros().scale() <= 0 }) {
                        "Exact episode coordinates required"
                    }
                }
            }
        }
        val detail = requireNotNull(EngineState.parseMetaDetail(VortxResourceProjection.metaDetails(approved, null, null, addons), appliedAddonOrder = emptyList()))
        check(livePolicy(read).allowsGeneral(detail)) { "Station unavailable" }
        val videos = select(detail)
        return session.publish(slot, read.owner, listOf(page)) {
            guard()
            tvPlan?.requireCurrent(read.owner, detail, playback(read, session),
                if (tvPlan.prefix == null) null else library(read))
            dispatchWatched(session, read, detail, videos, watched, tvPlan, guard, onVerified)
            decorate(detail, session.read())
        }
    }
    private fun dispatchWatched(session: VortxNativeSession, read: VortxNativeRead, detail: MetaDetail, videos: List<String>?, watched: Boolean,
                                tvPlan: TvSeriesPlan? = null, guard: () -> Unit = {}, onVerified: (TvSeriesPlan) -> Unit = {}) {
        require(videos == null || videos.isNotEmpty())
        val actions = (videos?.map { it as String? } ?: listOf(null)).map { video ->
            action(if (watched) "mark_watched" else "reset_watched").put("metaId", detail.id).put("videoId", video)
                .put("name", detail.name.takeIf { it.isNotBlank() }).put("metadata", JSONObject().put("type", detail.type.id).put("poster", detail.poster))
        }
        session.dispatch(actions, read.owner, verifyCandidate = { candidate ->
            val proof = JSONObject(candidate.resolve(JSONObject().put("kind", "profile_playback").put("profileId", read.owner.profileID).toString()))
            check(proof.getString("kind") == "profile_playback") { "Native watched receipt unavailable" }
            if (videos == null) check((proof.getJSONObject("watchedTitles").optInt(detail.id) > 0) == watched) { "Native watched receipt mismatch" }
            else {
                val marked = proof.getJSONObject("watchedVideoIdsByTitle").optJSONArray(detail.id)?.strings().orEmpty().toSet()
                check(videos.all { (it in marked) == watched }) { "Native episode batch receipt mismatch" }
            }
            tvPlan?.verifyCandidate(proof)?.let(onVerified)
        }, beforeCommit = guard)
    }

    private fun installedAddonRows(read: VortxNativeRead, descriptors: List<JSONObject> = addonDescriptors(read)): List<InstalledAddon> {
        val disabled = NativeAddonPreferences.disabled(read)
        val ctx = JSONObject().put("profile", JSONObject().put("addons", JSONArray(descriptors)))
        return EngineState.parseInstalledAddons(ctx.toString()).map { it.copy(isDisabled = AddonOrder.normalize(it.transportUrl) in disabled) }
    }
    /** Installed rows in the order Home lists their catalogs; focused tests feed synthetic descriptors. */
    internal fun homeCatalogAddonRows(read: VortxNativeRead, descriptors: List<JSONObject>): List<InstalledAddon> =
        inHomeAddonOrder(read, installedAddonRows(read, descriptors)) { it.transportUrl }
    override suspend fun installedAddons() = installedAddons(null)
    private suspend fun installedAddons(token: Any?) = attempt {
        val session = addonSession()
        session.withCurrentRead {
            check(token == null || session.addonViewer.value === token) { "Add-on viewer changed" }
            installedAddonRows(it)
        }
    }
    override suspend fun homeCatalogAddons() = attempt {
        val session = addonSession()
        session.withCurrentRead { homeCatalogAddonRows(it, addonDescriptors(session, it)) }
    }
    override fun addonAccountReadiness(): Flow<AddonAccountReadiness> = sessionChanges.map {
        try {
            addonSession()
            AddonAccountReadiness.Ready
        } catch (_: AddonAccountSetupRequiredException) {
            AddonAccountReadiness.SetupRequired
        }
    }.distinctUntilChanged().flowOn(Dispatchers.IO)
    internal fun addonViewers(): Flow<AddonViewer?> = kotlinx.coroutines.flow.channelFlow<AddonViewer?> {
        sessionChanges.collectLatest {
            val mounted = try { addonSession() } catch (_: AddonAccountSetupRequiredException) {
                send(null)
                return@collectLatest
            }
            mounted.addonViewer.collect { token ->
                val result = attempt {
                    mounted.withCurrentRead { read ->
                        check(mounted.addonViewer.value === token && session() === mounted)
                        checkAddonViewer(read)
                        val main = read.owner.profileID == read.owner.scope.ownerProfileID
                        AddonViewer(addonOwner(read) == read.owner.profileID, addonEditor(token), token,
                            if (main) read.owner.scope.digest else null) {
                            mounted.addonViewer.value === token && runCatching { session() === mounted }.getOrDefault(false)
                        }
                    }
                }
                send(result.getOrNull())
            }
        }
    }.distinctUntilChanged { old, new -> old?.token === new?.token }.flowOn(Dispatchers.IO)

    // Keep the original profile grant across the IO hop, including QR deliveries and batch imports.
    // The native read still owns every manifest request and commit at its exact resource revision.
    internal fun playlistEditor(viewer: AddonViewer, current: () -> Boolean): AddonViewer {
        val token = checkNotNull(viewer.token)
        return AddonViewer(viewer.canEdit, addonEditor(token, current), token, viewer.mainOwnerDigest, current)
    }

    private fun addonEditor(token: Any, liveAccess: (() -> Boolean)? = null): CatalogRepository =
        object : CatalogRepository by this@NativeCatalogRepository {
        override suspend fun installedAddons() = this@NativeCatalogRepository.installedAddons(token)
        override suspend fun installAddon(url: String) = this@NativeCatalogRepository.installAddon(url, token, liveAccess)
        override suspend fun removeAddon(addon: InstalledAddon) = this@NativeCatalogRepository.removeAddon(addon, token, liveAccess)
        override suspend fun changeAddonUrl(oldAddon: InstalledAddon, newUrl: String) =
            this@NativeCatalogRepository.changeAddonUrl(oldAddon, newUrl, token)
        override suspend fun applyAddonOrder(transportUrls: List<String>) =
            this@NativeCatalogRepository.applyAddonOrder(transportUrls, token)
    }
    private fun checkAddonViewer(read: VortxNativeRead) {
        val viewer = profile(read)
        check(!viewer.optBoolean("deleted") && !viewer.getJSONObject("parental").getBoolean("kids")) {
            "This profile cannot manage add-ons"
        }
    }
    private fun VortxNativeSession.addonRead(token: Any?) = withCurrentRead { read ->
        check(token == null || addonViewer.value === token) { "Add-on viewer changed. Reopen Add-ons." }
        checkAddonViewer(read)
        read
    }
    private class AddonManagementOwner(
        val issuer: NativeCatalogRepository,
        val session: VortxNativeSession,
        val owner: VortxNativeOwner,
        val update: Long,
    )
    /** Called only while the captured Session is held. A successful local mutation may issue its
     * own successor here, but a caller cannot replace the original token with a fresh active owner. */
    private fun addonManagementSnapshot(session: VortxNativeSession, read: VortxNativeRead): AddonManagementSnapshot {
        val update = session.updates.value
        val authority = AddonManagementOwner(this, session, read.owner, update)
        val publication: (() -> Unit) -> Boolean = if (captureAddonPublication != null) {
            captureAddonPublication.invoke(session, update) ?: { _ -> false }
        } else { action ->
            // Deterministic repository fixtures have no account host. Production always injects the
            // same authenticated/mounted publication admission used by native profile metadata.
            if (runCatching { sessionProvider() === session }.getOrDefault(false) && session.updates.value == update) {
                action(); true
            } else false
        }
        val rows = homeCatalogAddonRows(read, addonDescriptors(session, read))
        return AddonManagementSnapshot(rows, authority, session.addonViewer.value, publication)
    }
    /** After the tap, progress checkpoints may replace the presentation while this viewer and
     * installation remain mounted. Playback only needs their original lightweight owner check. */
    internal fun streamSubtitleLifetime(snapshot: AddonManagementSnapshot): (() -> Boolean)? {
        val authority = snapshot.visibilityOwner as? AddonManagementOwner ?: return null
        if (authority.issuer !== this) return null
        val session = authority.session
        val owner = authority.owner
        return { try { sessionProvider() === session && session.retainsPlaybackInstallation(owner) } catch (_: Exception) { false } }
    }

    /** Reuse the exact installed transport and native viewer from the displayed management snapshot.
     * The caller must use snapshot.publishIfCurrent for both reading and changing the device setting. */
    internal fun usenetRouteSlot(snapshot: AddonManagementSnapshot, addon: InstalledAddon): String? {
        val authority = snapshot.visibilityOwner as? AddonManagementOwner ?: return null
        if (authority.issuer !== this ||
            snapshot.addons.singleOrNull { it.transportUrl == addon.transportUrl } != addon) return null
        return AddonUsenetStore.slot(authority.owner, VortxResourceAddon.fromTransportUrl(addon.transportUrl).id)
    }

    /** Reads and writes are admitted by the original rendered row. A shared viewer changes
     * only their own device setting, even when the installation belongs to the primary. */
    internal suspend fun editAddonSearch(snapshot: AddonManagementSnapshot, addon: InstalledAddon) =
        accessAddonSearch(snapshot, addon) { session, owner, store ->
            val supported = AddonSearchChoice.supported(addon)
            check(supported != AddonSearchChoice.none)
            AddonSearchEdit(snapshot, addon, session.searchChanges.value, supported, store.read(owner, addon.presentationKey))
        }

    internal suspend fun saveAddonSearch(edit: AddonSearchEdit, choice: AddonSearchChoice) =
        accessAddonSearch(edit.snapshot, edit.addon) { session, owner, store ->
            check(edit.revision === session.searchChanges.value && store.read(owner, edit.addon.presentationKey) == edit.choice)
            val old = edit.choice ?: AddonSearchChoice.none
            val next = AddonSearchChoice(if (edit.supported.movies) choice.movies else old.movies,
                if (edit.supported.series) choice.series else old.series)
            if (next != edit.choice) {
                session.retireSearch()
                store.save(owner, edit.addon.presentationKey, next)
            }
        }

    private suspend fun <T : Any> accessAddonSearch(snapshot: AddonManagementSnapshot, addon: InstalledAddon,
        action: (VortxNativeSession, VortxNativeOwner, AddonSearchStore) -> T): Result<T> {
        val viewer = captureSearchViewer?.invoke()
        return attempt(addonVisibilityDispatcher) {
            val authority = snapshot.visibilityOwner as? AddonManagementOwner
            check(authority != null && authority.issuer === this && sessionProvider() === authority.session)
            val session = authority.session
            session.withCurrentRead { read ->
                check(read.owner == authority.owner && session.updates.value == authority.update &&
                    snapshot.viewerToken === session.addonViewer.value)
                checkAddonViewer(read)
                check(!addon.isDisabled && snapshot.addons.singleOrNull { it.transportUrl == addon.transportUrl } == addon &&
                    registry(session, read).singleOrNull { it.transportUrl == addon.transportUrl } != null)
                var result: T? = null
                check(snapshot.publishIfCurrent {
                    check(viewer?.invoke(session, read.owner.profileID) != false)
                    result = action(session, read.owner, checkNotNull(addonSearch))
                })
                checkNotNull(result)
            }
        }
    }

    override suspend fun addonManagementSnapshot() = attempt {
        val session = addonSession()
        session.withCurrentRead { read -> addonManagementSnapshot(session, read) }
    }
    override suspend fun setAddonVisibility(snapshot: AddonManagementSnapshot, addon: InstalledAddon, disabled: Boolean) =
        attempt(addonVisibilityDispatcher) {
            val authority = snapshot.visibilityOwner as? AddonManagementOwner
            check(authority != null && authority.issuer === this) { "Add-on management owner expired" }
            val session = authority.session
            check(sessionProvider() === session) { "Native account changed" }
            session.withCurrentRead { read ->
                check(read.owner == authority.owner && session.updates.value == authority.update) { "Add-on management owner changed" }
                var successor: AddonManagementSnapshot? = null
                // Session -> original authenticated account -> original mounted lifecycle. Retirement
                // cannot clear/replace the mount between row validation and the durable checkpoint.
                // The existing descriptor helper also stays inside this original mounted admission.
                check(snapshot.publishIfCurrent {
                    check(snapshot.addons.singleOrNull { it.transportUrl == addon.transportUrl } == addon &&
                        installedAddonRows(read).singleOrNull { it.transportUrl == addon.transportUrl } == addon) {
                        "Add-on changed; reload installed add-ons"
                    }
                    check(!addon.isProtected || !disabled) { "Protected add-ons cannot be turned off" }
                    applyAddonDisabled(session, read, addon.transportUrl, disabled)
                    val acknowledged = session.read()
                    check(acknowledged.owner.scope == authority.owner.scope && acknowledged.owner.profileID == authority.owner.profileID &&
                        installedAddonRows(acknowledged).single { it.transportUrl == addon.transportUrl }.isDisabled == disabled) {
                        "Add-on visibility was not acknowledged"
                    }
                    successor = addonManagementSnapshot(session, acknowledged)
                }) { "Native add-on account changed before commit" }
                checkNotNull(successor)
            }
        }
    override fun normalizedAddonUrl(raw: String): String? = runCatching {
        val uri = URI(raw.trim()); require(uri.scheme in setOf("https", "http") && !uri.host.isNullOrEmpty() && uri.userInfo == null && uri.fragment == null && uri.query == null)
        val path = uri.rawPath.trimEnd('/').let { if (it.endsWith("/manifest.json")) it else "$it/manifest.json" }
        URI("${uri.scheme.lowercase()}://${uri.rawAuthority.lowercase()}$path").toASCIIString()
    }.getOrNull()
    override suspend fun installAddon(url: String) = installAddon(url, null)
    private suspend fun installAddon(url: String, token: Any?, liveAccess: (() -> Boolean)? = null) = attempt {
        val session = addonSession(); val read = session.addonRead(token); val normalized = requireNotNull(normalizedAddonUrl(url))
        check(addonOwner(read) == read.owner.profileID) { "Shared profiles customize visibility; install add-ons from the owner profile" }
        fun permitted(manifest: JSONObject) = liveAccess?.invoke() ?: !livePolicy(read).protectsManifest(normalized, manifest)
        check(permitted(JSONObject())) { "Live TV settings are protected" }
        val addon = VortxResourceAddon.fromTransportUrl(normalized)
        val response = session.load("install", read.owner, listOf(VortxResourceRequest(VortxResourceRequest.Resource.MANIFEST, "", "") to listOf(addon))).single()
        requireSettled(response)
        val manifest = response.groups.single().items(VortxResourceRequest.Resource.MANIFEST).single()
        session.publish("install", read.owner, listOf(response)) {
            check(permitted(manifest)) { "Live TV settings are protected" }
            session.dispatch(listOf(action("install_addon").put("profileId", addonOwner(read)).put("addon", JSONObject().put("transportUrl", normalized)
                .put("manifest", manifest).put("flags", JSONObject().put("official", false).put("protected", false)))), read.owner)
        }; Unit
    }
    override suspend fun removeAddon(addon: InstalledAddon) = removeAddon(addon, null)
    private suspend fun removeAddon(addon: InstalledAddon, token: Any?, liveAccess: (() -> Boolean)? = null) = attempt {
        val session = session(); val read = session.addonRead(token)
        check(addonOwner(read) == read.owner.profileID) { "Shared profiles customize visibility; remove add-ons from the owner profile" }
        // A direct cleanup must review the same live installation as a card action.
        // Compare the full descriptor including unknown extensions, ignoring JSON object key order.
        val key = AddonOrder.normalize(addon.transportUrl)
        val current = installedAddonRows(read, addonDescriptors(session, read))
            .singleOrNull { AddonOrder.normalize(it.transportUrl) == key }
        check(current != null && !current.isProtected && current.copy(rawDescriptorJson = addon.rawDescriptorJson) == addon &&
            NativeHostPreferences.equal(JSONObject(current.rawDescriptorJson), JSONObject(addon.rawDescriptorJson))) {
            "Add-on changed. Reload installed add-ons."
        }
        check(liveAccess?.invoke() ?: !livePolicy(read).protectsSource(current)) { "Live TV settings are protected" }
        session.dispatch(listOf(action("remove_addon").put("profileId", addonOwner(read)).put("transportUrl", addon.transportUrl)), read.owner); Unit
    }
    override suspend fun changeAddonUrl(oldAddon: InstalledAddon, newUrl: String) = changeAddonUrl(oldAddon, newUrl, null)
    private suspend fun changeAddonUrl(oldAddon: InstalledAddon, newUrl: String, token: Any?) = attempt {
        val session = addonSession(); val read = session.addonRead(token); val bucket = addonOwner(read)
        check(bucket == read.owner.profileID) { "Shared profiles cannot replace account add-ons" }
        val before = addonDescriptors(read)
        val oldKey = AddonOrder.normalize(oldAddon.transportUrl)
        val current = requireNotNull(before.singleOrNull { AddonOrder.normalize(it.getString("transportUrl")) == oldKey }) { "Add-on no longer installed" }
        check(NativeHostPreferences.equal(current, JSONObject(oldAddon.rawDescriptorJson))) { "Add-on descriptor changed; reload installed add-ons" }
        check(!livePolicy(read).protectsSource(oldAddon)) { "Live TV settings are protected" }
        val flags = current.getJSONObject("flags")
        check(!flags.getBoolean("protected") && !flags.getBoolean("official")) { "Protected or official add-ons cannot change endpoint" }
        val target = requireNotNull(normalizedAddonUrl(newUrl)) { "Unsupported add-on endpoint" }
        val targetKey = AddonOrder.normalize(target)
        require(targetKey == oldKey || before.none { AddonOrder.normalize(it.getString("transportUrl")) == targetKey }) { "Replacement endpoint is already installed" }
        val response = session.load("addon-replacement", read.owner,
            listOf(VortxResourceRequest(VortxResourceRequest.Resource.MANIFEST, "", "") to listOf(VortxResourceAddon.fromTransportUrl(target)))).single()
        requireSettled(response)
        val manifest = response.groups.single().items(VortxResourceRequest.Resource.MANIFEST).single()
        require(listOf("id", "name", "version").all { manifest.get(it) is String && manifest.getString(it).isNotBlank() }) { "Invalid replacement manifest" }
        require(listOf("types", "resources", "catalogs").all { manifest.get(it) is JSONArray }) { "Incomplete replacement manifest" }
        require(!manifest.optJSONObject("behaviorHints").let { it?.optBoolean("configurationRequired", false) ?: false }) { "Replacement add-on requires configuration" }
        check(!livePolicy(read).protectsSource(oldAddon) && !livePolicy(read).protectsManifest(target, manifest)) {
            "Live TV settings are protected"
        }
        val replacement = JSONObject(current.toString()).put("transportUrl", target).put("manifest", manifest)
        val order = before.map { if (AddonOrder.normalize(it.getString("transportUrl")) == oldKey) target else it.getString("transportUrl") }
        val host = NativeAddonPreferences.replacingHost(read, bucket, oldKey, targetKey)
        val actions = mutableListOf<JSONObject>()
        // A same-member spelling change must remove the previous value before installing its new
        // descriptor, otherwise the membership register may retain the old spelling on equal clocks.
        if (targetKey == oldKey) actions += action("remove_addon").put("profileId", bucket).put("transportUrl", current.getString("transportUrl"))
        actions += action("install_addon").put("profileId", bucket).put("addon", replacement)
        if (targetKey != oldKey) actions += action("remove_addon").put("profileId", bucket).put("transportUrl", current.getString("transportUrl"))
        actions += action("reorder_addons").put("profileId", bucket).put("transportUrls", JSONArray(order))
        val profiles = read.state.getJSONObject("roster").getJSONObject("profiles")
        profiles.keys().forEach { id ->
            val profile = profiles.getJSONObject(id)
            if (!profile.getBoolean("deleted") && (id == bucket || profile.getString("addons") == "share_primary" && bucket == read.owner.scope.ownerProfileID)) {
                val disabled = profile.getJSONObject("settings").getJSONArray("disabledAddons").strings()
                if (disabled.any { AddonOrder.normalize(it) == oldKey }) actions += action("patch_profile").put("id", id).put("edits", JSONArray().put(
                    JSONObject().put("field", "disabledAddons").put("value", JSONArray(disabled.map { if (AddonOrder.normalize(it) == oldKey) targetKey else it }.distinct()))))
            }
        }
        session.publish("addon-replacement", read.owner, listOf(response)) {
            check(!livePolicy(read).protectsSource(oldAddon) && !livePolicy(read).protectsManifest(target, manifest)) {
                "Live TV settings are protected"
            }
            session.dispatch(actions, read.owner, host, verifyCandidate = { candidate ->
                val query = JSONObject(candidate.resolve(JSONObject().put("kind", "installed_addons").put("profileId", bucket).toString()))
                check(query.getString("kind") == "installed_addons") { "Native replacement receipt unavailable" }
                val installed = query.getJSONArray("addons").objects()
                check(installed.map { AddonOrder.normalize(it.getString("transportUrl")) } == order.map(AddonOrder::normalize)) { "Native replacement order mismatch" }
                val accepted = installed.single { AddonOrder.normalize(it.getString("transportUrl")) == targetKey }
                check(accepted.getString("transportUrl") == target && NativeHostPreferences.equal(accepted.getJSONObject("flags"), flags) &&
                    listOf("id", "name", "version").all { accepted.getJSONObject("manifest").getString(it) == manifest.getString(it) }) { "Native replacement descriptor mismatch" }
                before.filterNot { AddonOrder.normalize(it.getString("transportUrl")) == oldKey }.forEach { unchanged ->
                    check(installed.any { NativeHostPreferences.equal(it, unchanged) }) { "Unrelated add-on changed during replacement" }
                }
            })
        }; Unit
    }
    override suspend fun setAddonDisabled(transportUrl: String, disabled: Boolean) = attempt {
        val session = session()
        session.withCurrentRead { read -> applyAddonDisabled(session, read, transportUrl, disabled) }
    }
    private fun applyAddonDisabled(session: VortxNativeSession, read: VortxNativeRead, transportUrl: String, disabled: Boolean) {
        val rules = livePolicy(read)
        if (rules.settings || rules.protected) {
            val addon = installedAddonRows(read).singleOrNull { AddonOrder.normalize(it.transportUrl) == AddonOrder.normalize(transportUrl) }
            check(addon != null && !rules.protectsSource(addon)) { "Live TV settings are protected" }
        }
        val values = NativeAddonPreferences.disabled(read).toMutableSet()
        if (disabled) values.add(AddonOrder.normalize(transportUrl)) else values.remove(AddonOrder.normalize(transportUrl))
        val host = read.state.getJSONObject("hostProfilePreferences")
        val raw = host.optJSONObject(read.owner.profileID) ?: NativeProfileAccess.projection(read).profiles.single { it.id == read.owner.profileID }.encode()
        val prefs = raw.optJSONObject("addonPreferences") ?: JSONObject().also { raw.put("addonPreferences", it) }
        prefs.put("disabledAddonURLsOverride", JSONArray(values.toList()))
        raw.put("disabledAddons", JSONArray(values.toList()))
        host.put(read.owner.profileID, raw).put("modifiedSeconds", maxOf(System.currentTimeMillis() / 1000.0, host.optDouble("modifiedSeconds", 0.0) + 0.001))
        session.dispatch(listOf(action("patch_profile").put("id", read.owner.profileID).put("edits", JSONArray().put(JSONObject().put("field", "disabledAddons").put("value", JSONArray(values.toList()))))), read.owner, host)
    }
    override suspend fun applyAddonOrder(transportUrls: List<String>) = applyAddonOrder(transportUrls, null)
    private suspend fun applyAddonOrder(transportUrls: List<String>, token: Any?) = attempt {
        val session = session(); val read = session.addonRead(token)
        dispatchAddonOrder(session, read, transportUrls)
    }
    internal suspend fun reorderInstalledAddons(snapshot: AddonManagementSnapshot, transportUrls: List<String>) =
        attempt(addonVisibilityDispatcher) {
            val authority = snapshot.visibilityOwner as? AddonManagementOwner
            check(authority != null && authority.issuer === this) { "Add-on management owner expired" }
            val session = authority.session
            check(sessionProvider() === session) { "Native account changed" }
            session.withCurrentRead { read ->
                check(read.owner == authority.owner && session.updates.value == authority.update) { "Installed add-ons changed" }
                check(snapshot.publishIfCurrent {
                    checkAddonViewer(read)
                    val installed = inHomeAddonOrder(read, installedAddonRows(read)) { it.transportUrl }
                    val requested = transportUrls.toSet()
                    check(installed.map { it.transportUrl } == snapshot.addons.map { it.transportUrl } &&
                        installed.size == transportUrls.size && requested.size == installed.size &&
                        installed.all { it.transportUrl in requested }) {
                        "Reload installed add-ons before reordering"
                    }
                    dispatchAddonOrder(session, read, transportUrls)
                }) { "Add-on management owner expired" }
            }
        }
    private fun dispatchAddonOrder(session: VortxNativeSession, read: VortxNativeRead, transportUrls: List<String>) {
        val rules = livePolicy(read)
        if (rules.settings || rules.protected) {
            check(installedAddonRows(read).none(rules::protectsSource)) { "Live TV settings are protected" }
        }
        val shared = read.owner.profileID != addonOwner(read)
        val actions = if (shared) emptyList() else listOf(action("reorder_addons").put("profileId", addonOwner(read)).put("transportUrls", JSONArray(transportUrls)))
        session.dispatch(actions, read.owner, NativeAddonPreferences.reorderedHost(read, transportUrls, shared))
    }
    suspend fun profiles(): Result<String> = attempt { session().read().state.getJSONObject("roster").toString() }
    internal fun watchHistoryTransfer(writer: (NativeHistoryTransfer.Write) -> Unit): NativeHistoryTransfer {
        val captured = session()
        return captured.withCurrentRead { read ->
            check(!parental(read))
            NativeHistoryTransfer(captured, read.owner, writer) { session() === captured }
        }
    }

    fun watchStatsSnapshot(
        admits: (VortxNativeSession, String) -> Boolean = { _, _ -> true },
        checkActive: () -> Unit = {},
    ): NativeWatchStatsSnapshot {
        val current = session()
        // The playback projection and state are already detached JSON. Release the session
        // monitor before indexing a large history and recheck this exact revision on publication.
        val captured = current.withCurrentRead { read ->
            check(!parental(read) && admits(current, read.owner.profileID))
            checkActive()
            Triple(read, playback(read, current), current.updates.value)
        }
        val read = captured.first
        val library = library(read)
        val index = NativeResumeIndex(library)
        val records = NativeWatchStatsProjection.records(captured.second, library, index, checkActive)
        val genres = synchronized(this) {
            detailCache.values.filter { it.first == read.owner }.associate {
                (it.second.type.id to index.key(it.second.id)) to it.second.genres
            }
        }
        return NativeWatchStatsSnapshot(current, captured.third, read.owner, records, genres)
    }
    fun <T> withWatchStatsSnapshot(snapshot: NativeWatchStatsSnapshot, publish: () -> T): T {
        val current = snapshot.session
        return synchronized(current) {
            check(sessionProvider() === current && current.retainsPlaybackOwner(snapshot.owner) &&
                current.updates.value == snapshot.update)
            publish()
        }
    }
    suspend fun addProfile(id: String, name: String) = attempt { session().dispatch(listOf(action("add_profile").put("id", id).put("name", name))); Unit }
    suspend fun switchProfile(id: String) = attempt {
        val session = session(); val read = session.read(); val target = read.state.getJSONObject("roster").getJSONObject("profiles").getJSONObject(id)
        if (target.optStringOrNull("pin") != null) unsupported("PIN verification")
        session.dispatch(listOf(action("switch_profile").put("id", id)), read.owner); Unit
    }
    suspend fun deleteProfile(id: String) = attempt { session().dispatch(listOf(action("delete_profile").put("id", id))); Unit }
    suspend fun renameProfile(id: String, name: String) = attempt {
        session().dispatch(listOf(action("patch_profile").put("id", id).put("edits", JSONArray().put(JSONObject().put("field", "name").put("value", name))))); Unit
    }
    suspend fun mergeNativeSync(document: String) = attempt { session().dispatch(listOf(action("merge_native_sync").put("document", JSONObject(document)))); Unit }

    private fun hasApprovedPlaybackMetadata(
        read: VortxNativeRead,
        context: PlaybackContext,
        strictEpisode: Boolean = false,
    ): Boolean = synchronized(this) {
        val type = MediaType.fromId(context.type)
        val (cachedOwner, detail) = detailCache[type to context.contentId] ?: return@synchronized false
        if (!cachedOwner.sameViewer(read.owner) || detail.type != type || detail.id != context.contentId) return@synchronized false
        if (strictEpisode && type == MediaType.SERIES) {
            detail.videos.any { it.id == context.videoId && it.season == context.season && it.episode == context.episode }
        } else {
            context.videoId == detail.id || detail.videos.any { it.id == context.videoId }
        }
    }

    internal data class WatchReview(val token: PlaybackSessionToken, val watched: Boolean,
                                    val positionMs: Long, val updatedAt: Long)

    /** Read the same profile and exact movie/episode that receives this player's progress ticks. */
    internal suspend fun reviewJellyfinWatch(lease: MediaServerPlayback, context: PlaybackContext,
                                             durationMs: Long, current: () -> Boolean): WatchReview? =
        jellyfinWatch(lease, context, durationMs, current, null)

    /** Confirmation consumes a second independent Jellyfin read, never a cached Played flag. */
    internal suspend fun importJellyfinWatch(lease: MediaServerPlayback, context: PlaybackContext,
                                             durationMs: Long, offered: JellyfinProgress, review: WatchReview,
                                             foreground: () -> Boolean, current: () -> Boolean): Boolean {
        if (!offered.watched || !offered.exactTitle || review.watched || !lease.ownsProgress(context) ||
            !current() || !foreground()) return false
        val fresh = lease.checkProgress(durationMs, current) ?: return false
        if (!fresh.watched || !fresh.exactTitle || offered.lastPlayed != fresh.lastPlayed ||
            offered.positionMs != fresh.positionMs || !foreground()) return false
        return jellyfinWatch(lease, context, durationMs, current, review) != null
    }

    /** A single foreground pass. The lease never receives a general history writer. */
    internal suspend fun syncJellyfinWatch(lease: MediaServerPlayback, context: PlaybackContext, durationMs: Long,
                                           previous: Boolean?, current: () -> Boolean): Boolean? {
        val mount = playing?.takeIf { it.context === context } ?: return null
        val live = { playing === mount && current() }
        suspend fun review() = jellyfinWatch(lease, context, durationMs, live, null, automatic = true)
        fun WatchReview.mark() = JellyfinWatchMark(watched, positionMs, updatedAt)
        if (!live() || review() == null) return null
        return lease.syncWatch(context, durationMs, previous, live, local = { review()?.mark() },
            apply = { expected, watched ->
                val receipt = WatchReview(mount.token, expected.watched, expected.positionMs, expected.updatedAt)
                jellyfinWatch(lease, context, durationMs, live, receipt, automatic = true, desired = watched) != null
            })
    }

    private suspend fun jellyfinWatch(lease: MediaServerPlayback, context: PlaybackContext, durationMs: Long,
                                      current: () -> Boolean, confirm: WatchReview?,
                                      automatic: Boolean = false, desired: Boolean = true): WatchReview? = attempt {
        val session = session()
        val read = session.read()
        val job = currentCoroutineContext()
        session.owned(read.owner) { synchronized(this) {
            val mount = checkNotNull(playing)
            fun guard() {
                job.ensureActive()
                check(current() && playing === mount && mount.context === context && mount.owner.sameViewer(read.owner) &&
                    context.nativeSessionRevision == read.owner.revision && sessionProvider() === session &&
                    lease.ownsProgress(context) && lease.canCheckProgress(durationMs))
            }
            guard()
            if (automatic) check(!parental(read))
            val type = MediaType.fromId(context.type)
            requireWatchIdentity(read, type, context.contentId)
            val state = playback(read)
            val movie = type == MediaType.MOVIE
            val titles = state.getJSONObject("watchedTitles")
            val marks = state.getJSONObject("watchedVideoIdsByTitle")
            val own = context.contentId
            val key = context.videoId
            if (!movie) check(!titles.has(key) && !marks.has(key))
            for (other in marks.keys()) {
                if (other != own) check(key !in marks.getJSONArray(other).strings())
            }
            for (group in listOf("history", "continueWatching")) {
                for (row in state.getJSONArray(group).objects()) {
                    if ((row.optStringOrNull("videoId") ?: row.getString("metaId")) == key) {
                        check(row.getString("metaId") == own && row.optStringOrNull("type")?.let { it == context.type } != false)
                    }
                }
            }
            val watched = if (movie) titles.optInt(own) > 0 else key in marks.optJSONArray(own)?.strings().orEmpty()
            val points = state.getJSONObject("resumeById")
            val resume = if (points.isNull(key)) null else points.getJSONObject(key)
            val review = WatchReview(mount.token, watched, resume?.getLong("offsetMs") ?: 0L,
                resume?.getLong("updatedAt") ?: 0L)
            guard()
            if (confirm != null) {
                check(!mount.importedWatch && watched != desired && review == confirm)
                val detail = MetaDetail(context.contentId, type, context.title, poster = context.poster)
                dispatchWatched(session, read, detail, if (movie) null else listOf(context.videoId), desired, guard = ::guard)
                // An explicit import wins over already queued ticks for this token, never the next play.
                if (!automatic) mount.importedWatch = true
                editionResume.completed(context)
            }
            review
        } }
    }.getOrNull()

    override suspend fun beginPlaybackSession(context: PlaybackContext?, ownerToken: ContinueWatchingOwner?) = attempt {
        val session = session()
        session.withCurrentRead { read ->
            val captured = context ?: return@withCurrentRead synchronized(this) {
                editionResume.clear()
                PlaybackSessionToken.NOOP
            }
            check(ownerToken == owner(read.owner) && captured.owner.profileId == read.owner.profileID && captured.owner.usesEngineHistory)
            check(captured.nativeSessionRevision == null || captured.nativeSessionRevision == read.owner.revision) { "Native playback owner expired" }
            require(captured.type in setOf("movie", "series"))
            requireWatchIdentity(read, MediaType.fromId(captured.type), captured.contentId)
            require(nativePlaybackIdentityCanRecord(captured)) { "Exact native episode identity required for playback history" }
            if (parental(read)) check(hasApprovedPlaybackMetadata(read, captured)) {
                "Approved native metadata required for playback"
            }
            synchronized(this) {
                editionResume.begin(captured)
                PlaybackSessionToken(playbackSequence.incrementAndGet()).also { playing = Playing(it, read.owner, captured) }
            }
        }
    }
    /** Only the current playback token may save through a newer edit receipt. Retain the
     * session lock from the authenticated local read through the normal strict dispatch. */
    private fun <T> VortxNativeSession.withPlaybackWriter(captured: VortxNativeOwner, action: (VortxNativeOwner) -> T): T =
        withCurrentRead { current ->
            check(current.owner.sameViewer(captured)) { "Native playback owner changed" }
            action(current.owner)
        }

    private fun progress(sessionToken: PlaybackSessionToken, positionMs: Long, durationMs: Long) {
        val session = session(); val current = synchronized(this) { playing } ?: return
        if (current.token != sessionToken) return
        if (!nativePlaybackIdentityCanRecord(current.context)) return
        require(positionMs >= 0 && durationMs >= 0)
        session.withPlaybackWriter(current.owner) { writer ->
            synchronized(this) {
                if (playing !== current || current.importedWatch) return@withPlaybackWriter
                val before = editionResume.beforeReport(current.context) { session.resolve(it, writer) }
                val report = session.dispatch(listOf(action("report_progress").put("metaId", current.context.contentId).put("videoId", current.context.videoId)
                    .put("name", current.context.title).put("positionMs", positionMs).put("durationMs", durationMs)
                    .put("metadata", JSONObject().put("type", current.context.type).put("poster", current.context.poster))), writer,
                    // A periodic tick: its account upload may wait for playback to go quiet. The final report at
                    // the end of playback stays an ordinary edit, so a finish reaches other devices promptly.
                    progressOnly = true)
                editionResume.afterReport(current.context, before, report, positionMs, durationMs) {
                    session.resolve(it, writer)
                }
            }
        }
    }
    override suspend fun reportProgress(session: PlaybackSessionToken, positionMs: Long, durationMs: Long) = attempt { progress(session, positionMs, durationMs) }
    override suspend fun endPlaybackSession(session: PlaybackSessionToken, positionMs: Long, durationMs: Long) =
        endPlaybackSessionWithDurableWatchReceipt(session, positionMs, durationMs).map { Unit }
    private fun watchedStamp(projection: JSONObject, context: PlaybackContext, requireType: Boolean): Long? =
        projection.getJSONArray("history").objects().filter { row ->
            row.getString("metaId") == context.contentId && row.getBoolean("watched") &&
                (!requireType || row.optStringOrNull("type") == context.type) &&
                (row.optStringOrNull("videoId") == context.videoId ||
                    context.type == "movie" && context.videoId == context.contentId && row.optStringOrNull("videoId") == null)
        }.maxOfOrNull { it.getLong("updatedAt") }

    override suspend fun endPlaybackSessionWithDurableWatchReceipt(session: PlaybackSessionToken, positionMs: Long, durationMs: Long): Result<DurableWatchedPlaybackReceipt?> = attempt {
        val nativeSession = this@NativeCatalogRepository.session(); val current = synchronized(this) { playing } ?: return@attempt null
        if (current.token != session) return@attempt null
        if (!nativePlaybackIdentityCanRecord(current.context)) return@attempt null
        require(positionMs >= 0 && durationMs >= 0)
        nativeSession.withPlaybackWriter(current.owner) { writer -> synchronized(this) {
            if (playing !== current) return@withPlaybackWriter null
            try {
                // A rejected or unstarted source has no admitted progress snapshot. Retire its
                // session without replacing an existing resume position with the empty snapshot.
                // A user-imported mark is not a playback completion or a download cleanup receipt.
                if (current.importedWatch) return@withPlaybackWriter null
                if (positionMs == 0L && durationMs == 0L) return@withPlaybackWriter null
                val query = JSONObject().put("kind", "profile_playback").put("profileId", writer.profileID)
                val prior = watchedStamp(nativeSession.resolve(query, writer), current.context, false) ?: 0L
                val before = editionResume.beforeReport(current.context) { nativeSession.resolve(it, writer) }
                val report = nativeSession.dispatch(listOf(action("report_progress").put("metaId", current.context.contentId).put("videoId", current.context.videoId)
                    .put("name", current.context.title).put("positionMs", positionMs).put("durationMs", durationMs)
                    .put("metadata", JSONObject().put("type", current.context.type).put("poster", current.context.poster))), writer)
                val committed = nativeSession.resolveCommitted(query, writer)
                check(committed.getString("kind") == "profile_playback" && committed.getString("profileId") == writer.profileID)
                val stamp = watchedStamp(committed, current.context, true)
                if (stamp == null || stamp <= prior) {
                    editionResume.afterReport(current.context, before, report, positionMs, durationMs) {
                        nativeSession.resolve(it, writer)
                    }
                } else {
                    editionResume.completed(current.context)
                }
                // The kernel alone decides completion. A prior watch plus a partial/zero terminal
                // report is not a new durable finish from this playback session.
                val admission = if (stamp != null && stamp > prior && durationMs > 0L) captureReclaimAdmission?.invoke(nativeSession, writer) else null
                if (stamp == null || admission == null) null else {
                    if (durableWatchReceipts.size >= 128) durableWatchReceipts.clear()
                    DurableWatchedPlaybackReceipt(current.context, owner(writer)).also {
                        durableWatchReceipts[it] = DurableWatchProof(writer, session, stamp, admission)
                    }
                }
            } finally {
                editionResume.end(current.context)
                if (playing === current) playing = null
            }
        } }
    }
    override fun reclaimAfterDurableWatchedPlaybackReceipt(receipt: DurableWatchedPlaybackReceipt, action: () -> Boolean): Boolean = runCatching { withReclaimLifecycle {
        val session = session()
        val proof = synchronized(this) { durableWatchReceipts[receipt] } ?: return@withReclaimLifecycle false
        session.withPlaybackWriter(proof.owner) { writer -> synchronized(this) {
            if (durableWatchReceipts[receipt] !== proof || receipt.owner != owner(writer) ||
                receipt.context.owner != PlaybackContext.Owner(writer.profileID, true)) return@withPlaybackWriter false
            // Production enters the download lifecycle first, then Session -> auth -> mounted lifecycle.
            // Point-in-time owner checks
            // alone cannot serialize a destructive callback with logout/epoch retirement.
            proof.admit {
                val committed = session.resolveCommitted(JSONObject().put("kind", "profile_playback").put("profileId", writer.profileID), writer)
                if (committed.getString("kind") != "profile_playback" || watchedStamp(committed, receipt.context, true) != proof.watchedAt) false else {
                    // The UI coordinator independently waits for every decoder/lease to release.
                    durableWatchReceipts.remove(receipt)
                    action()
                }
            }
        } }
    } }.getOrDefault(false)
    private fun SourceContext.serverBinding(source: StreamSource, episode: Episode?): SourceBinding? {
        val token = source.nativePlaybackToken ?: return null
        val binding = synchronized(this@NativeCatalogRepository) { bindings[token] } ?: return null
        val identity = binding.context
        if (prepared || downloadOnly || binding.server == null || binding.owner != read.owner ||
            identity.contentId != id || identity.videoId != (episode?.id ?: id) ||
            identity.season != episode?.season || identity.episode != episode?.episode ||
            (type == MediaType.SERIES) != (episode != null)) return null
        return binding
    }

    private fun SourceContext.stillPublished(source: StreamSource, binding: SourceBinding): Boolean =
        synchronized(this@NativeCatalogRepository) {
            foregroundSources === this && bindings[source.nativePlaybackToken] === binding &&
                latestGroups.any { source in it.streams }
        }

    /** A recovery tap is tied to the same original installation and foreground identity.
     * It never obtains a player lease or authorises a debrid transfer. */
    internal class RecoverySelection(
        val current: () -> Boolean,
        val admit: (() -> Boolean) -> Boolean,
    )

    internal fun recoverySelection(source: StreamSource, contentId: String, episode: Episode?): RecoverySelection? {
        val context = synchronized(this) { foregroundSources } ?: return null
        val token = source.nativePlaybackToken ?: return null
        val binding = synchronized(this) { context.bindings[token] } ?: return null
        val original = binding.usenet ?: return null
        val target = binding.context
        if (context.prepared || context.downloadOnly || context.id != contentId ||
            binding.pooled != null || binding.server != null || binding.owner != context.read.owner ||
            target.contentId != contentId || target.videoId != (episode?.id ?: contentId) ||
            target.season != episode?.season || target.episode != episode?.episode ||
            (context.type == MediaType.SERIES) != (episode != null) ||
            !source.isUsenet || source.sourceInstallation == null ||
            original.sourceInstallation !== source.sourceInstallation ||
            original.id != source.id || original.usenetUrls != source.usenetUrls ||
            original.usenetServers != source.usenetServers || original.usenetKnownHash != source.usenetKnownHash ||
            original.fileIdx != source.fileIdx || original.fileMustInclude != source.fileMustInclude ||
            original.url != source.url) return null
        val revision = downloadSourceRevision.get()
        fun current() = revision == downloadSourceRevision.get() && context.isCurrent() &&
            context.stillPublished(source, binding) && revision == downloadSourceRevision.get()
        return RecoverySelection(::current) { action ->
            context.session.withCurrentRead { live ->
                live.owner.sameSource(context.read.owner) && !parental(live) && current() && action()
            }
        }
    }

    internal data class ServerProgress(
        val groups: List<StreamGroup>,
        val notices: List<MediaServerLookup.Notice>,
        val pending: Boolean,
        val canRetry: Boolean,
        val addonsUnavailable: Boolean,
    )

    private fun SourceContext.bindSource(
        source: StreamSource, token: String, installation: SourceInstallation?, detail: MetaDetail?,
        selectedEpisode: Episode?, poolBinding: NativeSourceIndexBinding?,
        destination: MutableMap<String, SourceBinding> = bindings,
    ): SourceBinding {
        val playbackContext = PlaybackContext(
            PlaybackContext.Owner(read.owner.profileID, true), id, episodeId ?: id, type.id,
            selectedEpisode?.season, selectedEpisode?.episode, detail?.name ?: id, detail?.poster,
            PlaybackContext.Provenance(source.addon, source.quality, false, null, null),
            nativeSessionRevision = read.owner.revision,
            hasExplicitSeason = selectedEpisode?.hasExplicitSeason == true,
            hasExplicitEpisode = selectedEpisode?.hasExplicitEpisode == true)
        val binding = destination.getOrPut(token) {
            SourceBinding(read.owner, playbackContext, poolBinding, null,
                source.takeIf { it.isUsenet }?.copy(sourceInstallation = installation),
                source.takeIf { it.isTorrent }?.copy(sourceInstallation = installation))
        }
        if (poolBinding != null) poolTokens += token
        check(binding.owner == read.owner && binding.context.identityKey == playbackContext.identityKey) { "Native source identity changed" }
        // Metadata may arrive after this stream. Enrich the stable binding, never replace its
        // admission identity or revoke a resolver that already captured that exact object.
        if (detail != null) binding.context = playbackContext
        return binding
    }

    /** A foreground selection can outlive its provider ticket. Only expose opaque failed slots. */
    internal fun sourceFailures(publication: String?): List<SourceFailure> = synchronized(this) {
        val context = foregroundSources?.takeIf { it.sourcePublicationId == publication && !it.closed }
            ?: return@synchronized emptyList()
        val recovery = context.recovery ?: return@synchronized emptyList()
        if (sessionProvider() !== context.session || !context.session.sourceGenerationMatches(context.read.owner) ||
            !PlaybackOwnerEpoch.isCurrent(recovery.viewer)) emptyList() else recovery.targets.keys.toList()
    }

    internal class SourceRetryResult(val groups: List<StreamGroup>, val added: Int)

    // Only a published direct row can refresh the one installation that issued it.
    // Keep the old publication usable if that installation is unavailable.
    private fun SourceContext.playingTarget(source: StreamSource): SourceRecovery.Target.Addon? {
        val token = source.nativePlaybackToken ?: return null
        val installation = source.sourceInstallation ?: return null
        val target = recovery?.playing?.get(installation) ?: return null
        if (source.url.isNullOrBlank() || source.isTorrent || source.isUsenet || source.infoHash != null ||
            source.liveEvidence || source.isMediaServer || source.requestHeaders.isNotEmpty() ||
            source.vortxProvider != null || source.communityJsTransport || bindings[token] == null) return null
        return target.takeIf { latestGroups.singleOrNull { it.base == target.leg.addon.transportUrl }
            ?.streams?.singleOrNull { it.nativePlaybackToken == token }?.let {
                it.sourceInstallation === installation && it.url == source.url && it.id == source.id &&
                    it.filename == source.filename && it.requestHeaders.isEmpty()
            } == true }
    }

    internal fun canRefreshPlaying(publication: String, source: StreamSource): Boolean = synchronized(this) {
        foregroundSources?.takeIf { it.sourcePublicationId == publication && !it.closed }
            ?.playingTarget(source) != null
    }

    internal suspend fun refreshPlaying(publication: String, source: StreamSource, admitted: () -> Boolean) =
        retrySlot(publication, null, source, admitted)

    internal suspend fun retrySource(publication: String, notice: SourceFailure, admitted: () -> Boolean) =
        retrySlot(publication, notice, null, admitted)

    /** A retry never creates a new foreground context or reopens metadata, cache or pool work. */
    private suspend fun retrySlot(publication: String, notice: SourceFailure?, playing: StreamSource?,
                                  admitted: () -> Boolean): SourceRetryResult? {
        val context = synchronized(this) {
            foregroundSources?.takeIf { it.sourcePublicationId == publication && !it.closed }
        } ?: return null
        val recovery = context.recovery ?: return null
        val target = synchronized(this) {
            if (recovery.busy) null else (if (playing != null) context.playingTarget(playing)
                else recovery.targets[notice])?.also { recovery.busy = true }
        } ?: return null
        val task = currentCoroutineContext()
        val unchanged = nzbSourceAggregator?.deliveryWitness(context.indexerResult)
        fun current() = task.isActive && admitted() && PlaybackOwnerEpoch.isCurrent(recovery.viewer) &&
            (target !is SourceRecovery.Target.Addon || target.installation.serviceRoutes?.current() != false) &&
            sessionProvider() === context.session && context.session.sourceGenerationMatches(context.read.owner) &&
            synchronized(this) { foregroundSources === context && !context.closed && context.recovery === recovery }
        fun mounted() = current() && context.isCurrent()
        // Keep playback bindings private to this attempt until the accepting caller actually resumes.
        // Cancellation can discard a withContext result after the last IO-side check has succeeded.
        val freshBindings = mutableMapOf<String, SourceBinding>()
        return try {
            val prepared = withContext(Dispatchers.IO) {
                if (!mounted()) return@withContext null
                val answer = when (target) {
                    is SourceRecovery.Target.Addon -> context.retryAddon(target, recovery, playing != null, ::mounted)
                    is SourceRecovery.Target.Indexer -> nzbSourceAggregator?.retry(context.indexerResult, target.failure,
                        checkNotNull(recovery.search), ::mounted)?.let { it to 0L }
                } ?: return@withContext null
                task.ensureActive()
                context.session.withSourceOwner(context.read.owner) {
                    synchronized(this@NativeCatalogRepository) {
                        if (!mounted()) return@synchronized null
                        val group = answer.first.singleOrNull()?.let { group ->
                            val installed = target as? SourceRecovery.Target.Addon
                            val addon = installed?.leg?.addon
                            val installation = if (target is SourceRecovery.Target.Indexer)
                                indexerInstallation(context.indexerResult, group.base) else installed?.installation
                            val origin = if (addon == null) SourcePinOrigin.local(group.base) else context.pinOrigins[group.base]
                            val existing = context.latestGroups.firstOrNull { it.base == group.base }?.streams.orEmpty()
                                .mapTo(hashSetOf()) { it.copy(nativePlaybackToken = null, sourceInstallation = null) }
                            val selected = recovery.detail?.videos?.find { it.id == context.episodeId }
                            val fresh = group.streams.mapNotNull { raw ->
                                val source = if (raw.isUsenet && raw.infoHash != null) raw.copy(infoHash = null) else raw
                                if ((playing == null && source in existing) || source.isMediaServer) return@mapNotNull null
                                if (source.archive != null) return@mapNotNull source
                                val token = java.util.UUID.randomUUID().toString()
                                context.bindSource(source, token, installation, recovery.detail, selected, null, freshBindings)
                                source.copy(nativePlaybackToken = token, sourceInstallation = installation)
                                    .withIndexedTorrentEvidence(source)
                            }
                            group.copy(pinOrigin = origin, addonSlot = if (addon == null) Int.MAX_VALUE
                                else recovery.order.getValue(group.base), streams = fresh)
                        }
                        group to answer.second
                    }
                }
            } ?: return null
            task.ensureActive()
            synchronized(this) {
                if (!current() || unchanged?.invoke() == false ||
                    (if (playing != null) context.playingTarget(playing) else recovery.targets[notice]) !== target)
                    return@synchronized null
                val (group, bytes) = prepared
                val groups = if (playing == null) recoveredGroups(context.latestGroups, group, recovery.order) else {
                    if (group == null || group.streams.isEmpty() || target !is SourceRecovery.Target.Addon ||
                        group.base != target.leg.addon.transportUrl) return@synchronized null
                    context.latestGroups.map { if (it.base == group.base) group else it }
                }
                context.bindings.putAll(freshBindings)
                if (target is SourceRecovery.Target.Addon) {
                    if (group != null) remember(target.leg.addon, target.installation, context.read.owner)
                    context.linkedServers?.addonsUnavailable = false
                }
                context.latestGroups = groups
                recovery.remainingBytes -= bytes
                if (notice != null) recovery.targets.remove(notice)
                SourceRetryResult(context.groups, group?.streams?.size ?: 0)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        } finally {
            synchronized(this) { recovery.busy = false }
        }
    }

    private suspend fun SourceContext.retryAddon(
        target: SourceRecovery.Target.Addon, recovery: SourceRecovery, playing: Boolean, mounted: () -> Boolean,
    ): Pair<List<StreamGroup>, Long>? {
        val slot = "source-retry-$sourcePublicationId"
        val leg = if (playing) target.leg.copy(watchedEpisode = true) else target.leg
        val addon = leg.addon
        var ticket: java.util.UUID? = null
        var result: Pair<List<StreamGroup>, Long>? = null
        try {
            session.loadProviders(slot, read.owner, listOf(leg), admits = mounted) { update, receipt ->
                ticket = receipt
                session.publishIfLatestReceipt(slot, read.owner, update.pages, receipt) {
                    if (!mounted()) return@publishIfLatestReceipt Unit
                    val page = update.pages.singleOrNull() ?: return@publishIfLatestReceipt Unit
                    val reply = page.groups.singleOrNull() ?: return@publishIfLatestReceipt Unit
                    val bytes = reply.contentBytes ?: return@publishIfLatestReceipt Unit
                    if (page.request != leg.request || page.sourceUrls[addon.id] != addon.transportUrl ||
                        reply.addonId != addon.id || reply.status != "ready" || bytes > recovery.remainingBytes)
                        return@publishIfLatestReceipt Unit
                    val entry = VortxResourceProjection.entry(reply, leg.request, listOf(addon))
                    val parsed = EngineState.parseStreamGroupArray(JSONArray().put(entry), leg.request.id)
                    result = livePolicy(read).generalStreams(parsed) to bytes
                }
            }
        } finally {
            ticket?.let { session.retireResourceSlot(slot, it) }
        }
        return result
    }

    /** Status never uses an address, filename, server label or error body. No resource work on Main. */
    internal fun serverProgress(publicationId: String?): ServerProgress? {
        val context = synchronized(this) { foregroundSources?.takeIf { it.sourcePublicationId == publicationId } }
            ?: return null
        val linked = context.linkedServers ?: return null
        if (sessionProvider() !== context.session || !context.session.retainsPlaybackOwner(context.read.owner) ||
            !linked.lookup.current()) return null
        val snapshot = linked.lookup.snapshot()
        return synchronized(this) {
            if (foregroundSources !== context || context.closed) return@synchronized null
            val groups = context.latestGroups.filter { it.streams.firstOrNull()?.isMediaServer == true }
                .filter { context.bindings[it.streams.first().nativePlaybackToken]?.server?.current?.invoke() == true }
            ServerProgress(groups, snapshot.notices.filter { it.stage != MediaServerLookup.Stage.READY },
                pending = !linked.published, canRetry = linked.canRetry && snapshot.finished,
                addonsUnavailable = linked.addonsUnavailable)
        }
    }

    internal suspend fun retryServer(publicationId: String, notice: MediaServerLookup.Notice,
                                     admitted: () -> Boolean = { true }): ServerProgress? =
        withContext(Dispatchers.IO) {
            val context = synchronized(this@NativeCatalogRepository) {
                foregroundSources?.takeIf { it.sourcePublicationId == publicationId && it.linkedServers?.canRetry == true }
            } ?: return@withContext null
            val linked = context.linkedServers ?: return@withContext null
            val task = currentCoroutineContext()
            fun mounted() = task.isActive && admitted() && context.isCurrent() && linked.lookup.current() &&
                synchronized(this@NativeCatalogRepository) { foregroundSources === context && context.linkedServers === linked }
            var committed = false
            linked.lookup.collect(notice, ::mounted) { batch ->
                if (!mounted()) return@collect
                if (batch.finished && batch.rows.isNotEmpty()) editionResume.prepare(context.read.owner)
                context.session.owned(context.read.owner) {
                    synchronized(this@NativeCatalogRepository) {
                        if (!mounted()) return@synchronized
                        linked.batch = batch
                        linked.published = batch.finished
                        linked.canRetry = batch.finished
                        // Preserve every ordinary, pooled and indexed binding. A retry cannot
                        // retarget the native request, fire a cache check or spend a play intent.
                        context.latestGroups = context.latestGroups.filterNot { group ->
                            group.streams.any { it.isMediaServer }
                        } + context.bindServerGroups()
                        committed = batch.finished
                    }
                }
            }
            if (committed && mounted()) serverProgress(publicationId) else null
        }

    /** Only a unique, visible, currently bound file may replace a ranked server row. */
    internal fun preferredServerCopy(proposed: StreamSource, episode: Episode?, rows: List<StreamSource>): StreamSource? =
        automaticServerCopy(proposed, episode, rows)?.first

    private fun automaticServerCopy(proposed: StreamSource, episode: Episode?, rows: List<StreamSource>):
        Pair<StreamSource, ServerEditionResume.Automatic>? {
        val context = synchronized(this) { foregroundSources } ?: return null
        if (!synchronized(this) { context.linkedServers?.published == true }) return null
        val target = context.serverBinding(proposed, episode) ?: return null
        val candidates = rows.mapNotNull { row ->
            val binding = context.serverBinding(row, episode) ?: return@mapNotNull null
            val server = binding.server ?: return@mapNotNull null
            if (!server.accepts(row) { context.stillPublished(row, binding) }) return@mapNotNull null
            row to server
        }
        if (candidates.none { it.first == proposed }) return null
        val choice = editionResume.preferred(target.owner, target.context, candidates.map { it.second }) ?: return null
        return if (choice.current()) candidates[choice.index].first to choice else null
    }

    /** Read the native owner once off the UI thread. The list never receives a playable or a grant. */
    internal fun currentServerCopies(contentId: String, episode: Episode?, rows: List<StreamSource>): Set<StreamSource> {
        val context = synchronized(this) { foregroundSources } ?: return emptySet()
        if (context.id != contentId || !context.isCurrent()) return emptySet()
        return rows.filterTo(linkedSetOf()) { source ->
            val binding = context.serverBinding(source, episode) ?: return@filterTo false
            binding.server?.accepts(source) { context.stillPublished(source, binding) } == true
        }
    }

    /** A download candidate may only come from the exact, still-published foreground version.
     * It supplies metadata to a separate authorisation check, never a playback URL to the downloader. */
    internal fun serverOriginal(source: StreamSource, episode: Episode?): MediaServerOriginal? {
        val context = synchronized(this) { foregroundSources } ?: return null
        val binding = context.serverBinding(source, episode) ?: return null
        return binding.server?.originalDownload(source) {
            context.isCurrent() && context.stillPublished(source, binding)
        }
    }

    /** A prepared link may be older than the viewer's last position. Refresh only the exact
     * episode under its original source owner, without another provider or resolver request. */
    internal fun preparedEpisodePositionMs(preparation: SourcePreparation, source: StreamSource,
                                           playable: Playable, episode: Episode): Long? {
        val context = preparation as? SourceContext ?: return null
        val video = playable.playbackContext ?: return null
        val owner = context.read.owner
        if (!context.prepared || context.downloadOnly || context.station != null ||
            context.type != MediaType.SERIES || context.id != video.contentId ||
            context.episodeId != episode.id || video.videoId != episode.id || episode.id.isBlank() ||
            context.episode?.season != episode.season || context.episode.episode != episode.episode ||
            video.season != null && video.season != episode.season || video.episode != null && video.episode != episode.episode ||
            video.owner != PlaybackContext.Owner(owner.profileID, true) || video.nativeSessionRevision != owner.revision)
            return null
        return runCatching {
            context.session.withSourceOwner(owner) {
                check(context.session === sessionProvider() && context.currentUnderAdmission(context.session, owner))
                val binding = synchronized(this@NativeCatalogRepository) {
                    checkNotNull(context.bindings[source.nativePlaybackToken])
                }
                check(binding.owner == owner && binding.context.identityKey == video.identityKey)
                val server = binding.server
                check(server == null || binding.context === video)
                if (server == null) context.session.playbackResumeMs(owner, episode.id)
                else synchronized(this@NativeCatalogRepository) {
                    editionResume.selected(owner, video, server) { context.session.resolveEditionResume(owner, it) }
                }
            }
        }.getOrNull()
    }

    override suspend fun resolve(source: StreamSource, episode: Episode?): Result<Playable> =
        resolveForeground(source, episode, permitsUsenetFallbackCreate = false)
    override suspend fun resolveForDownload(source: StreamSource, episode: Episode?): Result<Playable> =
        resolveForeground(source, episode, permitsUsenetFallbackCreate = false, download = true)
    override suspend fun resolveExplicitPick(source: StreamSource, episode: Episode?): Result<Playable> =
        resolveForeground(source, episode, permitsUsenetFallbackCreate = true)
    private class ServerStart(val positionMs: Long, val explicit: Boolean)
    internal suspend fun resolveServerAt(source: StreamSource, episode: Episode?, positionMs: Long, explicit: Boolean) =
        resolveForeground(source, episode, permitsUsenetFallbackCreate = false, serverStart = ServerStart(positionMs, explicit))

    private suspend fun resolveForeground(source: StreamSource, episode: Episode?,
        permitsUsenetFallbackCreate: Boolean, download: Boolean = false,
        serverStart: ServerStart? = null): Result<Playable> = resolveAttempt {
        check(source.archive == null) { "Archive playback is unavailable" }
        val session = session()
        val context = checkNotNull(synchronized(this) { foregroundSources }) { "Native source selection expired; reload sources" }
        check(context.session === session) { "Native account changed" }
        // A play uses only the bound identity and a live resume query. Downloads also
        // need a fresh snapshot for the current parental and file admission checks.
        val read = if (download) session.read() else session.withSourceOwner(context.read.owner) { context.read }
        check(!download || context.station?.onDemand != true) { "Offline title identity unavailable" }
        val binding = synchronized(this) {
            val selected = context.bindings[source.nativePlaybackToken]
            val label = context.movieLabel
            if (label != null && selected != null && selected.owner.sameSource(read.owner) && selected.context.title == context.id) {
                selected.context = selected.context.copy(title = label.first, poster = selected.context.poster ?: label.second)
            }
            selected
        }
        check(binding != null && binding.owner.sameSource(read.owner)) { "Native source selection expired; reload sources" }
        check(binding.pooled == null || binding.pooled.accepts(source, context.poolTarget)) { "Pooled source admission expired" }
        check(episode == null || episode.id == binding.context.videoId) { "Native episode selection changed" }
        if (serverStart != null) check(source.isMediaServer && binding.server != null && serverStart.positionMs >= 0L) {
            "Server selection expired. Reload sources."
        }
        val automatic = if (binding.server != null && !permitsUsenetFallbackCreate && serverStart?.explicit != true && !download) {
            val rows = synchronized(this) { context.latestGroups.flatMap { it.streams }.filter { it.isMediaServer } }
            val choice = automaticServerCopy(source, episode, rows)
            check(choice != null && choice.first == source) { "Choose a server version to play." }
            choice.second
        } else null
        if (binding.server != null) {
            val target = binding.context
            check((target.type == MediaType.SERIES.id) == (episode != null) &&
                target.season == episode?.season && target.episode == episode?.episode) {
                "Server episode changed. Reload sources."
            }
        }
        if (!context.prepared && context.episode != null)
            check(episode == context.episode) { "Episode selection changed" }
        val playable = resolveOwned(session, read, source, episode, binding, context,
            permitsUsenetFallbackCreate = permitsUsenetFallbackCreate, download = download, automatic = automatic,
            requestedStartMs = serverStart?.positionMs)
        if (binding.server != null) return@resolveAttempt playable
        val publication = synchronized(this) {
            binding.liveGuide?.takeIf { it.accepts(source) && context.stillPublished(source, binding) }
        }
        val access = if (publication != null && !download && episode == null && playable.url == source.url &&
            playable.headers == source.requestHeaders && !playable.isTorrent && !source.isUsenet &&
            !playable.communityJsTransport && playable.playbackLease == null && playable.url.startsWith("https://")) {
            val owner = read.owner
            val lifetime = NativePlaybackLifetime(sessionProvider, session, owner)
            val policy = ArchiveReplayPolicy(owner.profileID, {
                runCatching { lifetime.retained() && context.stationCurrent() && binding.liveGuide === publication }.getOrDefault(false)
            }) { query -> session.resolve(query, owner) }
            LiveProgrammeAccess(binding.context.videoId, playable.url, playable.headers.toMap(), publication.schedule,
                policy, publication.recordable)
        } else null
        // A null context takes the existing no-history route on phone and TV. Keep the
        // installation and owner checks even when the player has no library identity.
        if (context.station?.onDemand == true) playable.copy(playbackContext = null, startPositionMs = 0L,
            providerAdmission = { playable.providerIsCurrent() && context.stationCurrent() })
        else playable.copy(playbackContext = binding.context, liveProgramme = access)
    }
    private suspend fun resolveOwned(session: VortxNativeSession, read: VortxNativeRead, source: StreamSource,
        episode: Episode?, binding: SourceBinding? = null, context: SourceContext? = null,
        sequenceOwner: AtomicLong = resolveSequence, permitsUsenetFallbackCreate: Boolean = false,
        download: Boolean = false, automatic: ServerEditionResume.Automatic? = null,
        requestedStartMs: Long? = null): Playable {
        val revision = if (download) downloadSourceRevision else sequenceOwner
        val sequence = if (download) revision.get() else revision.incrementAndGet()
        val sourceToken = source.nativePlaybackToken
        val resolutionCoroutine = currentCoroutineContext()
        // The resolver may await local preparation. Its retirement probe uses the same captured
        // owner and selection checks as final admission, without capturing a newer session/owner.
        fun requireCurrent() {
            resolutionCoroutine.ensureActive()
            check(sessionProvider() === session && revision.get() == sequence) { "Native playback superseded" }
            if (binding != null) synchronized(this) {
                check(context != null && context.currentUnderAdmission(session, read.owner) && context.bindings[sourceToken] === binding &&
                    (sequenceOwner !== resolveSequence || foregroundSources === context)) { "Native source selection expired" }
            }
            binding?.pooled?.let { pooled ->
                check(pooled.accepts(source, context?.poolTarget)) { "Pooled source admission expired" }
            }
        }
        session.withSourceOwner(read.owner) { requireCurrent() }
        val sourceCurrent = { try { session.withSourceOwner(read.owner) { requireCurrent(); true } } catch (_: Exception) { false } }
        val playable = try {
            val server = binding?.server
            if (binding != null && (binding.torrent != null || source.isTorrent)) {
                val original = checkNotNull(binding.torrent) { "Torrent installation expired" }
                check(source.isTorrent && original.sourceInstallation === source.sourceInstallation &&
                    original.infoHash == source.infoHash && original.fileIdx == source.fileIdx &&
                    original.url == source.url && original.id.substringBefore('#') == source.id.substringBefore('#')) {
                    "Torrent installation changed"
                }
            }
            if (binding?.usenet != null || source.isUsenet) {
                val original = checkNotNull(binding?.usenet) { "Usenet installation expired" }
                check(source.isUsenet && original.sourceInstallation === source.sourceInstallation &&
                    original.id == source.id && original.usenetUrls == source.usenetUrls &&
                    original.usenetServers == source.usenetServers && original.usenetKnownHash == source.usenetKnownHash &&
                    original.fileIdx == source.fileIdx && original.fileMustInclude == source.fileMustInclude &&
                    original.url == source.url) { "Usenet installation changed" }
            }
            check((server != null) == source.isMediaServer) { "Server source binding mismatch" }
            if (server != null) {
                check(!download) { "Server downloads require separate permission." }
                val lifetime = NativePlaybackLifetime(sessionProvider, session, read.owner)
                server.resolve(source, lifetime::retained)
            } else com.vortx.android.debrid.withProviderSource(sourceCurrent, read.owner.profileID) {
                suspend fun resolve() = playbackResolver.resolve(source, episode, isCurrent = sourceCurrent,
                    // A handed-off lease outlives its resolve Job and subsequent source loads.
                    playbackIsCurrent = NativePlaybackLifetime(sessionProvider, session, read.owner),
                    permitsUsenetFallbackCreate = permitsUsenetFallbackCreate)
                if (!download && source.isTorrent && source.fileIdx == null && binding != null &&
                    currentCoroutineContext()[MovieFileChooser] != null) {
                    check(context != null && context.type == MediaType.MOVIE && episode == null &&
                        !context.prepared && !context.downloadOnly && binding.context.videoId == context.id) {
                        "Select a movie again from Sources."
                    }
                }
                if (!download || !source.isTorrent) resolve() else {
                    check(!com.vortx.android.debrid.providerPlayIsCurrent()) { "Choose Download again from Sources." }
                    val adult = peerAdmission { !parental(read) }
                    val selection = PeerDownloadSelection {
                        synchronized(this@NativeCatalogRepository) {
                            adult && context != null && binding != null && !context.closed && foregroundSources === context &&
                                !context.prepared && !context.downloadOnly && binding.pooled == null &&
                                revision.get() == sequence && context.bindings[sourceToken] === binding &&
                                binding.context.videoId == (episode?.id ?: context.id) &&
                                ((context.type == MediaType.MOVIE && episode == null) ||
                                    (context.type == MediaType.SERIES && episode != null && episode.id.isNotBlank() &&
                                        episode.season >= 0 && episode.episode > 0)) &&
                                context.latestGroups.asSequence().flatMap { it.streams.asSequence() }
                                    .singleOrNull { it.nativePlaybackToken == sourceToken }
                                    ?.let { PeerDownloadSelection.declared(source, it) } == true
                        }
                    }
                    withContext(selection) { resolve() }
                }
            }
        } catch (cancelled: CancellationException) {
            // Resolver retirement is a handled stale selection, not cancellation of its caller.
            // A genuinely cancelled caller or a still-current resolver cancellation stays terminal.
            resolutionCoroutine.ensureActive()
            session.withSourceOwner(read.owner) { requireCurrent() }
            throw cancelled
        }
        try {
            currentCoroutineContext().ensureActive()
            check(playable.providerIsCurrent()) { "Provider changed" }
            if (context?.station?.onDemand == true) check(!source.liveEvidence && !playable.isLive) { "Title unavailable" }
            if (context?.station == null && (source.liveEvidence || playable.isLive)) {
                check(!livePolicy(read).protected) { "Station unavailable" }
            }
            val ready = session.withSourceOwner(read.owner) {
                requireCurrent()
                if (binding?.server != null) return@withSourceOwner synchronized(this) {
                    requireCurrent()
                    val captured = binding.context.copy()
                    val checkedPosition = editionResume.selected(read.owner, captured, binding.server, automatic, requestedStartMs) {
                        session.resolveEditionResume(read.owner, it)
                    }
                    requireCurrent()
                    check(playable.providerIsCurrent()) { "Server source changed" }
                    check(automatic?.current() != false) { "Choose a server version to play." }
                    val offset = checkedPosition ?: throw ServerPositionUnavailable()
                    (playable.playbackLease as? MediaServerPlayback)?.bindProgress(captured)
                    val resolved = playable.copy(playbackContext = captured, startPositionMs = offset)
                    if (automatic == null) resolved else resolved.copy(providerAdmission = {
                        playable.providerIsCurrent() && automatic.current()
                    })
                }
                if (!download && sequenceOwner === resolveSequence) synchronized(this) {
                    requireCurrent()
                    editionResume.forgetReceipt()
                }
                if (binding == null || context?.station?.onDemand == true) playable else {
                    playable.copy(startPositionMs = session.playbackResumeMs(read.owner, binding.context.videoId))
                }
            }
            if (download || binding == null) return ready
            // The host can commit later, after a removal and even a reinstall. Capture only
            // this generation, never the provider job or the full account snapshot.
            val mounted = sessionProvider
            val owner = read.owner
            return ready.copy(selectionAdmission = { mounted() === session && session.sourceGenerationMatches(owner) })
        } catch (error: Throwable) { runCatching { playable.playbackLease?.close() }; throw error }
    }
    override suspend fun resolveDirectLink(url: String, title: String): Result<Playable> = resolveAttempt {
        val session = session(); val read = session.read()
        check(!parental(read)) { "Uncertified direct links are blocked by parental settings" }
        val source = StreamSource(id = url, addon = "Direct link", title = title, url = url)
        requireNotNull(nativeDirectPlayable(source)) { "Only HTTP(S) direct links are supported" }
        resolveOwned(session, read, source, null)
    }
    override suspend fun resolveMagnet(infoHash: String, title: String, fileIdx: Int?): Result<Playable> = resolveAttempt {
        val session = session(); val read = session.read()
        check(!parental(read)) { "Uncertified magnets are blocked by parental settings" }
        require(Regex("[a-fA-F0-9]{40}").matches(infoHash) && (fileIdx == null || fileIdx >= 0))
        resolveOwned(session, read, StreamSource(id = infoHash, addon = "Magnet", title = title,
            infoHash = infoHash, fileIdx = fileIdx, isTorrent = true), null)
    }
    override suspend fun signIn(email: String, password: String) = attempt<Unit> { unsupported("Stremio authentication") }
    override suspend fun signOut() {
        if (signOutAccount != null) signOutAccount.invoke() else session().close()
        nativeAuth.value = AuthState.SignedOut
    }
}

private fun JSONArray?.objects(): List<JSONObject> = this?.let { array -> (0 until array.length()).map(array::getJSONObject) }.orEmpty()
private fun JSONArray.strings(): List<String> = (0 until length()).map(::getString)
private fun JSONObject.optStringOrNull(key: String): String? = if (isNull(key) || !has(key)) null else getString(key)
