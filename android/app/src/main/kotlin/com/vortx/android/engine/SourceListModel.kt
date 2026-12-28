package com.vortx.android.engine

import com.vortx.android.model.MediaType
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.singularity.SourceIndexClient
import com.vortx.android.singularity.SourceIndexServeSource
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.ProviderHealth
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SourceLimits
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceSortPolicy
import com.vortx.android.torbox.TorBoxSearchSource
import com.vortx.android.usenet.UsenetOutcomeLookups
import com.vortx.android.usenet.UsenetReleaseMemory
import com.vortx.android.usenet.UsenetReleaseOutcomes
import com.vortx.android.communityjs.CommunityJsProviderSource
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

// Warm only later publications of a request that already has an in-player source picker.
// Capture preferences on Main. The assembler owns the expensive full sort on Dispatchers.Default.
internal class PlayerSourceOrder {
    data class Input(
        val generation: Long, val limit: Int, val prefs: SourcePrefsSnapshot,
        val pin: ResolvedPin?, val sticky: SeriesSourceSticky.Preference?, val unhealthy: Set<String>,
    )
    private class Result(val input: Input, val groups: List<StreamGroup>, val rows: List<StreamSource>)

    @Volatile private var requested: Input? = null
    @Volatile private var prepared: Result? = null

    fun lookup(input: Input, groups: List<StreamGroup>): List<StreamSource>? {
        requested = input
        // Reference identity also rejects a revoked/filtered pool or an equal-looking earlier publication.
        return prepared?.takeIf { it.groups === groups && it.input == input }?.rows
    }

    fun prepare(generation: Long, groups: List<StreamGroup>) {
        prepared = null
        val input = requested?.takeIf { it.generation == generation } ?: return
        // Release verdicts and swarm limits may expire between assembly and display. Use live ranking there.
        if (input.prefs.limits.active || groups.sumOf { it.streams.size } <= input.limit ||
            groups.any { group -> group.streams.any { it.isUsenet } }) return
        val rows = StreamRanking.rankedCandidates(groups, continuity = null, pin = input.pin, sticky = input.sticky,
            providerPenalty = { it.trim().lowercase() in input.unhealthy }, prefs = input.prefs)
        prepared = Result(input, groups, rows.take(input.limit))
    }
}

data class SourceContributorSettlement(
    val requestGeneration: Long = -1L,
    val settled: Boolean = true,
)

/// Owns a detail screen's source-list ASSEMBLY pipeline off the render path: raw engine stream groups ->
/// merge (TorBox search + media-server groups) -> disabled-add-on subtraction -> direct-links
/// filter -> [StreamRanking], all coalesced and run OFF the caller's thread, publishing ONE immutable ranked
/// [SourceListState] per real change. The Kotlin port of Apple `app/SourcesShared/SourceListModel.swift`.
/// Authorized pool groups arrive inside the repository's raw publication; the legacy source is settlement-only.
///
/// WHY (from Apple): the detail bodies used to re-assemble the whole list on EVERY engine bump (a `revision`
/// storm 6-7x/sec while sources load), saturating the main thread on a 1200+ stream title. This model inverts
/// the flow, exactly like the Apple original:
///
///   1. O(1) EPOCH SIGNATURE: a tuple of the raw/media group hashes plus the TorBox / Singularity source
///      epochs plus one hash of the small ranking inputs. Comparing signatures skips the whole assembly when
///      the published output is already correct.
///   2. 250 ms TRAILING COALESCER: a [conflate] + [kotlinx.coroutines.delay] window over the input flows, so
///      a burst of engine events during source loading produces at most ~4 rebuilds/sec and the LAST event of
///      a burst always lands. It subscribes to the SPECIFIC input flows, never a global "something changed".
///   3. OFF-THREAD ASSEMBLY, PUBLISH ONCE: on a coalesced change it snapshots the immutable inputs, runs the
///      merge + subtraction + rank on [Dispatchers.Default], and publishes ONE [SourceListState] to [state].
///
/// The engine's own [NativeCatalogRepository.streams] already ranks the raw add-on groups, and
/// [com.vortx.android.ui.viewmodel.DetailViewModel] already merges the media-server groups. This model is the
/// unified assembler that folds ALL the lanes (add-on + TorBox + Singularity + media-server) into ONE ranked
/// list through the SAME [StreamRanking] the rest of the app uses, so every lane is ranked together. Wiring it
/// into [com.vortx.android.ui.viewmodel.DetailViewModel] is a follow-up wave; the model is complete + testable
/// standalone here.
///
/// One instance per detail screen. The source-list UI consumes ONLY [state].
class SourceListModel(
    /// The scope the coalescer and off-thread assembly run on. Owned by the caller
    /// (e.g. a ViewModel's scope); [close] stops the coalescer.
    private val scope: CoroutineScope,
    private val coalesceMs: Long = COALESCE_MS,
    private val sourceSticky: SeriesSourceSticky? = null,
    private val comparisonType: MediaType? = null,
) {
    internal val playerOrder = PlayerSourceOrder()
    private val _state = MutableStateFlow(SourceListState())

    /// The assembled, filtered, ranked source list, ready to render. Replaced atomically per rebuild.
    val state: StateFlow<SourceListState> = _state.asStateFlow()

    // ---- Inputs (set by the owner as the engine / sources settle) ----

    private val rawGroups = MutableStateFlow<List<StreamGroup>>(emptyList())
    private val mediaServerGroups = MutableStateFlow<List<StreamGroup>>(emptyList())
    private val context = MutableStateFlow(Context())
    private val playbackWaiters = MutableStateFlow(0)

    private var torbox: TorBoxSearchSource? = null
    private var singularity: SourceIndexServeSource? = null
    private var communityJs: CommunityJsProviderSource? = null
    private var job: Job? = null
    private var publishedSignature: Signature? = null
    @Volatile private var comparison: VortxRankingShadow.Input? = null

    internal fun comparePublishedOrder(state: SourceListState, current: () -> Boolean) {
        val input = comparison ?: return
        if (input.displayed !== state.groups) return
        VortxRankingShadow.shared.compare(scope, input) {
            comparison === input && _state.value === state && current()
        }
    }

    /// The view-owned ranking inputs the assembly needs, the Kotlin analogue of Apple's `Context` struct.
    /// [prefs] is the FROZEN [SourcePrefsSnapshot] the off-thread rank reads (never a live store); [contentId]
    /// owns target-scoped TorBox rows. Repository source contexts own pool reads and contributions.
    data class Context(
        val metaId: String = "",
        val streamId: String? = null, // null = all loaded groups (movie); set = one episode's groups
        val requestGeneration: Long = 0L,
        val continuity: String? = null, // remembered quality signature for the best() pick (null for live)
        val binge: String? = null,
        val pin: ResolvedPin? = null,
        val sticky: SeriesSourceSticky.Preference? = null,
        val unhealthyAddons: Set<String> = emptySet(),
        val prefs: SourcePrefsSnapshot = SourcePrefsSnapshot.DEFAULT,
        val directLinksOnly: Boolean = false, // drop unresolved raw torrents, preserve resolved direct links
        val disabledAddons: Set<String> = emptySet(), // per-profile disabled add-on labels
        val contentId: String? = null, // canonical auxiliary target id
        val titleMatch: SourceTitleMatch.Target? = null, // the opened title, for the title-match filter (#172)
        val titleMatchThreshold: Int = 0, // SourcePreferencesStore.titleMatchThreshold; 0 = off
        // Restrict only the automatic pick. The viewer can still choose any normally visible row.
        val keepInstantSource: Boolean = false,
        val automaticBinge: Boolean = false,
        val sourceAudioHint: String? = null,
    )

    // ---- Binding + input setters ----

    /// Wire the model to its per-screen TorBox + Singularity sources and start the coalesced rebuild pipeline.
    /// Idempotent. Paints once immediately (back-navigation can arrive with streams already resident), then
    /// coalesces subsequent input changes. Mirrors Apple `bind`.
    fun bind(torbox: TorBoxSearchSource, singularity: SourceIndexServeSource) = bind(torbox, singularity, null)

    fun bind(torbox: TorBoxSearchSource, singularity: SourceIndexServeSource, communityJs: CommunityJsProviderSource?) {
        if (job != null) return
        this.torbox = torbox
        this.singularity = singularity
        this.communityJs = communityJs
        job = scope.launch(Dispatchers.Default) {
            rebuild() // immediate first paint
            // One expiry per active observation. A setting, title or publication change cancels the wait.
            launch {
                combine(context, torbox.streams) { ctx, rows -> ctx to rows }.collectLatest { (ctx, rows) ->
                    val id = ctx.contentId ?: return@collectLatest
                    // The visible count expires even when there is no active seed or age filter.
                    val snapshot = torbox.snapshotFor(id)
                    if (snapshot.streams !== rows) return@collectLatest
                    val observed = rows.minOfOrNull { (it.measurement as? SourceMeasurement.Swarm)?.observedMs ?: Long.MAX_VALUE }
                        ?.takeIf { it != Long.MAX_VALUE } ?: return@collectLatest
                    val elapsed = android.os.SystemClock.elapsedRealtime() - observed
                    kotlinx.coroutines.delay((SourceLimits.SWARM_WINDOW_MS - elapsed).coerceAtLeast(0L))
                    if (context.value == ctx) torbox.expireWaitingEvidence(id, ctx.requestGeneration, snapshot.epoch)
                }
            }
            val baseChanges = combine(
                rawGroups,
                mediaServerGroups,
                context,
                torbox.streams,
                singularity.streams,
            ) { _, _, _, _, _ -> Unit }
            val contributorChanges = communityJs?.let { js -> baseChanges.combine(js.groups) { _, _ -> Unit } } ?: baseChanges
            val settlementChanges = contributorChanges
                .combine(torbox.settlement) { _, _ -> Unit }
                .combine(singularity.settlement) { _, _ -> Unit }
            val contributorsSettled = communityJs?.let { js -> settlementChanges.combine(js.settled) { _, _ -> Unit } } ?: settlementChanges
            // A release this device just learned is missing or playing re-ranks the open list.
            val allChanges = UsenetReleaseMemory.installed()?.let { memory ->
                contributorsSettled.combine(memory.changesFlow) { _, _ -> Unit }
            } ?: contributorsSettled
            allChanges
                .conflate()
                .collect {
                    // A pending pick can interrupt an existing display delay. Rebuilds
                    // still run serially here and read the latest contributor snapshots.
                    if (coalesceMs > 0 && playbackWaiters.value == 0) {
                        withTimeoutOrNull(coalesceMs) { playbackWaiters.first { it > 0 } }
                    }
                    rebuild()
                }
        }
    }

    /// Replace the raw engine stream groups (the ranked add-on lane from [NativeCatalogRepository.streams]).
    fun setRawGroups(groups: List<StreamGroup>) { rawGroups.value = groups }

    /// Replace the media-server direct-play groups (the lane [com.vortx.android.ui.viewmodel.DetailViewModel]
    /// resolves from [com.vortx.android.mediaserver.MediaServerRepository]).
    fun setMediaServerGroups(groups: List<StreamGroup>) { mediaServerGroups.value = groups }

    internal fun matchesSourceInputs(snapshot: SourceListState) = snapshot.rawGroupsHash == rawGroups.value.hashCode() &&
        snapshot.mediaServerGroupsHash == mediaServerGroups.value.hashCode()

    /// Update the view-owned ranking inputs. Publishes nothing synchronously; only nudges the coalescer.
    /// Mirrors Apple `setContext`.
    fun setContext(ctx: Context) {
        // This method is called by DetailViewModel on Main. Snapshot the preferences here before the background
        // assembly starts, matching Apple's main-actor snapshot and keeping SharedPreferences out of ranking.
        val sticky = if (ctx.streamId != null && ctx.metaId.isNotEmpty()) {
            if (ctx.automaticBinge) ctx.sticky else sourceSticky?.preference(ctx.metaId) ?: ctx.sticky
        } else {
            null
        }
        context.value = ctx.copy(
            sticky = sticky,
            unhealthyAddons = ProviderHealth.activeAddons(),
        )
    }

    /// Stop the coalescer. The TorBox / Singularity sources own their own scopes (close them separately).
    fun close() { job?.cancel() }

    /** A contributor may change before the coalescer publishes a replacement list.
     * Check identities on Main and leave the full input hashes to the background comparison. */
    internal fun observationGuard(sample: SourceListState): () -> Boolean {
        val tb = torbox ?: return { false }
        val sing = singularity ?: return { false }
        val js = communityJs
        val raw = rawGroups.value
        val media = mediaServerGroups.value
        val ctx = context.value
        val tbState = tb.settlement.value
        val singState = sing.settlement.value
        val jsSettled = js?.settled?.value
        return {
            state.value === sample && context.value === ctx && rawGroups.value === raw && mediaServerGroups.value === media &&
                torbox === tb && singularity === sing && communityJs === js &&
                tb.epoch == sample.torboxEpoch && sing.epoch == sample.singularityEpoch &&
                (js?.epoch?.value ?: 0) == sample.communityJsEpoch && js?.settled?.value == jsSettled &&
                tb.settlement.value == tbState && sing.settlement.value == singState
        }
    }

    /** Read existing contributor receipts without waiting or starting any work. */
    internal fun observationSettled(sample: SourceListState): Boolean {
        val tb = torbox ?: return false
        val sing = singularity ?: return false
        val js = communityJs
        return state.value === sample && sourceAssemblySettledForTarget(sample, sample.requestGeneration, sample.streamId,
            tb.settlement.value, sing.settlement.value, tb.epoch, sing.epoch, js?.epoch?.value ?: 0,
            js?.settled?.value ?: true, rawGroups.value.hashCode(), mediaServerGroups.value.hashCode())
    }

    /**
     * Wait until the target's unified list has been assembled after both asynchronous contributor lanes settle.
     * The outer deadline is unconditional; on timeout the freshest target-scoped snapshot is returned, never a
     * previous episode's state. Media-server groups are already awaited before the raw lane is installed.
     */
    suspend fun awaitSettledTarget(
        requestGeneration: Long,
        streamId: String?,
        deadlineMs: Long,
    ): SourceListState? {
        val tb = torbox ?: return null
        val sing = singularity ?: return null
        val js = communityJs
        val jsSettled = js?.settled ?: MutableStateFlow(true)
        val jsEpoch = js?.epoch ?: MutableStateFlow(0)
        playbackWaiters.update { it + 1 }
        val settled = try {
            withTimeoutOrNull(deadlineMs) {
                combine(state, tb.settlement, sing.settlement, jsSettled, jsEpoch) { current, torboxState, singularityState, communitySettled, communityEpoch ->
                    current.takeIf { sourceAssemblySettledForTarget(it, requestGeneration, streamId,
                        torboxState, singularityState, tb.epoch, sing.epoch, communityEpoch, communitySettled,
                        rawGroups.value.hashCode(), mediaServerGroups.value.hashCode()) }
                }.first { it != null }
            }
        } finally {
            playbackWaiters.update { it - 1 }
        }
        return settled ?: state.value.takeIf {
            it.requestGeneration == requestGeneration && it.streamId == streamId
        }
    }

    // ---- Rebuild (coalesced; assemble off-thread, publish once) ----

    private fun rebuild() {
        val tb = torbox ?: return
        val sing = singularity ?: return
        val js = communityJs
        val mode = VortxRankingShadow.shared.mode()
        val compareOwner = if (mode != null) PlaybackOwnerEpoch.capture() else null
        val ctx = context.value
        val raw = rawGroups.value
        val media = mediaServerGroups.value
        val torboxSnapshot = tb.snapshotFor(ctx.contentId)
        val singularitySnapshot = stableContributorSnapshot(
            readEpoch = { sing.epoch },
            readStreams = { sing.streams.value },
        )
        val jsSnapshot = js?.let { source ->
            stableContributorSnapshot(
                readEpoch = { source.epoch.value },
                readStreams = { source.groups.value },
            )
        } ?: ContributorSnapshot(emptyList<StreamGroup>(), 0)
        // Ask the local engine once per list what it remembers about the usenet rows; its answer lands in the
        // release memory, whose change rebuilds this list with the rows marked before anything plays.
        // Rows with their own add-on servers are created on those first, so the engine never judges them here.
        UsenetOutcomeLookups.installed()?.ask(UsenetReleaseOutcomes.judgedLinks(
            raw.flatMap { group -> group.streams.map { it.usenetUrls to it.usenetServers } }),
            "${ctx.metaId}\u001F${ctx.streamId.orEmpty()}", scope)
        val releases = UsenetReleaseMemory.installed()?.snapshot() ?: UsenetReleaseMemory.Snapshot.EMPTY

        val signature = Signature(
            rawHash = raw.hashCode(),
            mediaHash = media.hashCode(),
            torboxEpoch = torboxSnapshot.epoch,
            singularityEpoch = singularitySnapshot.epoch,
            communityJsEpoch = jsSnapshot.epoch,
            inputsHash = inputsHash(ctx),
            pin = ctx.pin,
            releasesRevision = releases.revision,
        )
        if (signature == publishedSignature) return // published output already correct: skip the assembly
        publishedSignature = signature

        // The repository has already attached any authorized pool rows to raw. A second frontend snapshot
        // carries no repository binding authority and must never be merged into the live list.
        var eligible: List<StreamGroup>? = null
        val assembled = assemble(raw, torboxSnapshot.streams, emptyList(), jsSnapshot.streams, media, ctx, releases,
            onEligible = if (compareOwner != null) { groups -> eligible = groups } else null,
        ).copy(
            torboxEpoch = torboxSnapshot.epoch,
            singularityEpoch = singularitySnapshot.epoch,
            communityJsEpoch = jsSnapshot.epoch,
            rawGroupsHash = signature.rawHash,
            mediaServerGroupsHash = signature.mediaHash,
        )
        comparison = if (compareOwner == null || mode == null) null else eligible?.let {
            VortxRankingShadow.capture(it, assembled.groups, compareOwner, mode, comparisonType, ctx.streamId)
        }
        playerOrder.prepare(assembled.requestGeneration, assembled.groups)
        _state.value = assembled
    }

    /// A stable hash of the non-pin ranking inputs, mirroring Apple's `Hasher.combine`
    /// fold. Uses [SourcePrefsSnapshot.cacheTag] (a stable string) rather than the snapshot's identity, so an
    /// equal-but-rebuilt preference snapshot does not force a spurious rebuild.
    private fun inputsHash(ctx: Context): Int = listOf(
        ctx.metaId,
        ctx.streamId,
        ctx.requestGeneration,
        ctx.continuity,
        ctx.binge,
        ctx.sticky?.addon,
        ctx.sticky?.bingeGroup,
        ctx.sticky?.resolution,
        ctx.sticky?.watchedClass,
        ctx.keepInstantSource,
        ctx.automaticBinge,
        ctx.unhealthyAddons.sorted().joinToString(","),
        ctx.prefs.cacheTag,
        ctx.sourceAudioHint,
        ctx.directLinksOnly,
        ctx.disabledAddons.sorted().joinToString(","),
        ctx.contentId,
        ctx.titleMatch,
        ctx.titleMatchThreshold,
    ).hashCode()

    /// O(1) rebuild signature: input hashes + source epochs. Equal signature = the published output is already
    /// correct, so the whole assembly is skipped. Mirrors Apple's `Signature`.
    private data class Signature(
        val rawHash: Int,
        val mediaHash: Int,
        val torboxEpoch: Int,
        val singularityEpoch: Int,
        val communityJsEpoch: Int,
        val inputsHash: Int,
        // Two installations may share every visible field. Compare the full preference on an open list.
        val pin: ResolvedPin?,
        val releasesRevision: Long,
    )

    internal data class ContributorSnapshot<T>(
        val streams: T,
        val epoch: Int,
    )

    companion object {
        /// The coalescing window. At most ~4 rebuilds/sec while an engine burst streams sources in. Mirrors
        /// Apple's `coalesceMs`.
        const val COALESCE_MS = 250L

        /**
         * Read one contributor's rows and epoch as a coherent publication snapshot. Contributors replace
         * their rows before incrementing the epoch. Without the second epoch read, an interleaving can pair
         * old rows with the new epoch; the signature then suppresses the later rebuild carrying the real rows.
         */
        internal fun <T> stableContributorSnapshot(
            readEpoch: () -> Int,
            readStreams: () -> T,
        ): ContributorSnapshot<T> {
            while (true) {
                val epochBefore = readEpoch()
                val streams = readStreams()
                val epochAfter = readEpoch()
                if (epochBefore == epochAfter) return ContributorSnapshot(streams, epochAfter)
            }
        }

        /// The PURE assembly: subtract disabled add-ons, merge the TorBox + Singularity + media-server lanes in
        /// Apple's order (TorBox first, then Singularity, then media-server groups), apply the direct-links
        /// filter, then rank through the SAME [StreamRanking] the app uses. The state defers both quality
        /// menus until requested. Value types in, value types out, no state. Mirrors the
        /// detached-task body of Apple `SourceListModel.rebuild`.
        fun assemble(
            raw: List<StreamGroup>,
            torboxStreams: List<StreamSource>,
            singularityStreams: List<StreamSource>,
            communityJsGroups: List<StreamGroup>,
            mediaServerGroups: List<StreamGroup>,
            ctx: Context,
            releases: UsenetReleaseMemory.Snapshot = UsenetReleaseMemory.Snapshot.EMPTY,
            onEligible: ((List<StreamGroup>) -> Unit)? = null,
        ): SourceListState {
            // Repository-authorized pool groups already travel in raw and remain visible. Contribution
            // eligibility is a separate boundary below, so displaying raw cannot recapture pooled rows.
            var assembled = TorBoxSearchSource.merge(torboxStreams, enabledRawGroups(raw, ctx.disabledAddons))

            // Merge order preserved from Apple's displayGroups: Singularity after raw + TorBox, then the
            // media-server direct-play groups. Final rank order is decided by StreamRanking, not merge order.
            assembled = mergeMediaServer(
                mediaServerGroups,
                CommunityJsProviderSource.merge(
                    SourceIndexServeSource.merge(
                    singularityStreams,
                    assembled,
                    ),
                    communityJsGroups,
                ),
            )

            assembled = displayGroups(assembled, ctx)
            if (!ctx.prefs.useAddonOrder) onEligible?.invoke(assembled)

            // Keep the installed reading for existing callers. This publication captures its own menu prefs.
            StreamRanking.installReading(ctx.prefs)
            StreamRanking.installReleases(releases)
            val ranked = StreamRanking.rankedGroups(assembled, prefs = ctx.prefs, pin = ctx.pin, releases = releases,
                orderRows = if (SourceDecisions.orderingEnabled) SourceDecisions::order else null)
            val best = StreamRanking.best(
                ranked,
                continuity = ctx.continuity,
                binge = ctx.binge,
                pin = ctx.pin,
                sticky = ctx.sticky,
                providerPenalty = { addon -> addon.trim().lowercase() in ctx.unhealthyAddons },
                prefs = ctx.prefs,
                releases = releases,
                keepInstantSource = ctx.keepInstantSource,
                automaticBinge = ctx.automaticBinge,
            )
            return SourceListState(
                // The unscored feed already follows the provider response with known-dead rows last.
                // Keep its row identities and avoid building a redundant reverse-order map.
                groups = if (ctx.prefs.useAddonOrder && ctx.sourceAudioHint.isNullOrBlank()) ranked
                    else SourceSortPolicy.captureOrder(assembled, ranked, releases, ctx.sourceAudioHint),
                best = best,
                qualityPrefs = SourceListState.QualityPrefs(ctx.prefs),
                hadRawGroups = raw.isNotEmpty(),
                requestGeneration = ctx.requestGeneration,
                streamId = ctx.streamId,
                releases = releases,
            )
        }

        /** One captured display policy for coalesced, immediate and prepared-source paths. */
        fun displayGroups(groups: List<StreamGroup>, ctx: Context): List<StreamGroup> {
            val direct = directLinkDisplayGroups(groups, ctx.directLinksOnly)
            val admitted = StreamRanking.applyUserFilters(direct, ctx.prefs)
            // Fallback can restore only ordinarily admitted rows, never parental/diagnostic denials.
            return StreamRanking.titleMatched(admitted, ctx.titleMatch, ctx.titleMatchThreshold)
        }

        /**
         * Apply the viewer's direct-links-only display preference without mistaking an already-resolved
         * debrid row for a raw torrent. Some resolvers retain [StreamSource.infoHash] and [StreamSource.isTorrent]
         * as provenance after attaching a direct [StreamSource.url]; those rows are playable direct links and
         * must stay. A media-server row also stays even if malformed upstream metadata set the torrent flag.
         * [StreamSource.externalUrl] is only a hand-off descriptor and cannot make a torrent directly playable.
         * This pure filter is shared by the coalesced assembly and Detail's immediate paint and Smart Source
         * pick, so no pre-coalescer path can publish or rank a forbidden raw torrent.
         */
        fun directLinkDisplayGroups(
            groups: List<StreamGroup>,
            enabled: Boolean,
        ): List<StreamGroup> {
            if (!enabled) return groups
            return groups.mapNotNull { group ->
                val streams = group.streams.filterNot { stream ->
                    val directUrl = stream.url?.trim().orEmpty()
                    val hasDirectUrl =
                        directUrl.startsWith("https://", ignoreCase = true) ||
                            directUrl.startsWith("http://", ignoreCase = true)
                    stream.isTorrent &&
                        !hasDirectUrl &&
                        !stream.isMediaServer
                }
                if (streams.isEmpty()) null else group.copy(streams = streams)
            }
        }

        /// The only groups eligible for contribution: enabled raw add-on results plus TorBox search results.
        /// This is evaluated before any direct-links-only display filter. Repository pool groups are excluded
        /// by their stable base, preserving configured add-on identity even when its label is "Singularity".
        /// The media-server lane has no input here, so private server URLs are structurally ineligible.
        fun contributionGroups(
            raw: List<StreamGroup>,
            torboxStreams: List<StreamSource>,
            disabledAddons: Set<String>,
        ): List<StreamGroup> {
            val enabledRaw = enabledRawGroups(raw, disabledAddons)
                .filterNot { it.base == SourceIndexClient.GROUP_ID }
            return TorBoxSearchSource.merge(torboxStreams, enabledRaw)
        }

        private fun enabledRawGroups(raw: List<StreamGroup>, disabledAddons: Set<String>): List<StreamGroup> {
            if (disabledAddons.isEmpty()) return raw
            val disabled = disabledAddons.map { it.trim().lowercase() }.toSet()
            return raw.filter { it.addon.trim().lowercase() !in disabled }
        }

        /// Extract canonical torrent descriptors from the contribution-only group boundary.
        fun contributionDescriptors(
            raw: List<StreamGroup>,
            torboxStreams: List<StreamSource>,
            disabledAddons: Set<String>,
        ): List<SourceIndexClient.Descriptor> =
            SourceIndexClient.descriptors(contributionGroups(raw, torboxStreams, disabledAddons))

        /// Append the pre-built media-server direct-play groups (one per server), deduped against streams
        /// already present by playable handle so a server copy never duplicates an add-on's identical direct
        /// link. Mirrors Apple `MediaServerSource.merge` (append + handle dedup).
        private fun mergeMediaServer(media: List<StreamGroup>, groups: List<StreamGroup>): List<StreamGroup> {
            if (media.isEmpty()) return groups
            val seen = HashSet<String>()
            for (group in groups) for (s in group.streams) seen.add(handleOf(s))
            val fresh = media.mapNotNull { group ->
                val streams = group.streams.filter { seen.add(handleOf(it)) }
                if (streams.isEmpty()) null else group.copy(streams = streams)
            }
            return if (fresh.isEmpty()) groups else groups + fresh
        }

        /// The playable handle (url / infoHash / nzbUrl before the `#name#desc` suffix the engine encodes into
        /// [StreamSource.id]) used to de-dup a media-server copy against an identical add-on stream.
        private fun handleOf(s: StreamSource): String = s.id.substringBefore('#')
    }
}

/// Process-lifetime contribution dedup keyed by content id plus canonical torrent identity. It marks only the
/// descriptors actually returned to the caller, so a per-run limit cannot strand an unsubmitted tail forever.
/// Capacity is fail-closed: once [maxEntries] is reached, new unique claims stop and existing process-lifetime
/// claims are never evicted. Retained only for pure compatibility fixtures; live repository capture and
/// process-wide client reservations do not use this legacy ledger.
internal class SourceHoardLedger(private val maxEntries: Int = 40_000) {
    private val seen = LinkedHashSet<String>()

    @Synchronized
    fun takeNew(
        contentId: String,
        descriptors: List<SourceIndexClient.Descriptor>,
        limit: Int = Int.MAX_VALUE,
    ): List<SourceIndexClient.Descriptor> {
        if (limit <= 0 || maxEntries <= 0 || SourceIndexClient.canonicalContentId(contentId) != contentId) {
            return emptyList()
        }
        val fresh = ArrayList<SourceIndexClient.Descriptor>(minOf(descriptors.size, limit))
        for (descriptor in descriptors) {
            if (fresh.size >= limit) break
            val key = "$contentId|${descriptor.kind}|${descriptor.id}"
            if (key in seen) continue
            if (seen.size >= maxEntries) break
            seen.add(key)
            fresh.add(descriptor)
        }
        return fresh
    }
}

/// The assembled, filtered, ranked source-list output the detail UI renders. The Kotlin analogue of Apple
/// SourceListModel's four `@Published` outputs (`groups` / `best` / `tiers` / `resolutionOptions`), collapsed
/// into one immutable value so an unchanged list is a single [StateFlow] no-op.
data class SourceListState(
    val groups: List<StreamGroup> = emptyList(),
    val best: StreamSource? = null,
    private val qualityPrefs: QualityPrefs = QualityPrefs(SourcePrefsSnapshot.DEFAULT),
    val requestGeneration: Long = -1L,
    val streamId: String? = null,
    val torboxEpoch: Int = -1,
    val singularityEpoch: Int = -1,
    val communityJsEpoch: Int = 0,
    val rawGroupsHash: Int = 0,
    val mediaServerGroupsHash: Int = 0,
    /// The release memory this list was ranked with. Rows read their "Unavailable" / "Played fine" label from it,
    /// so a label-only change (nothing reordered) is still a new state. A snapshot is one instance per memory
    /// revision, so an unchanged memory keeps the state equal.
    val releases: UsenetReleaseMemory.Snapshot = UsenetReleaseMemory.Snapshot.EMPTY,
    internal val hadRawGroups: Boolean = false,
) {
    // Recompiled regexes can have different identities. Use the same preference key as the ranker so
    // equivalent snapshots stay equal without evaluating either menu during StateFlow publication.
    class QualityPrefs internal constructor(private val prefs: SourcePrefsSnapshot) {
        override fun equals(other: Any?) = other is QualityPrefs && prefs.cacheTag == other.prefs.cacheTag
        override fun hashCode() = prefs.cacheTag.hashCode()
        internal fun matchesAudio(current: SourcePrefsSnapshot) = prefs.audioLanguages == current.audioLanguages
        internal fun options(groups: List<StreamGroup>) = lazy(LazyThreadSafetyMode.PUBLICATION) {
            StreamRanking.resolutionOptions(groups, prefs)
        }
    }

    val tiers: List<String> by lazy(LazyThreadSafetyMode.PUBLICATION) { StreamRanking.tiers(groups) }
    // A pending native lookup may span several language choices on the same request.
    internal fun rankedForAudio(current: SourcePrefsSnapshot?) = current == null || qualityPrefs.matchesAudio(current)
    internal fun qualitiesFor(visible: List<StreamGroup>) = qualityPrefs.options(visible)
    internal val playerQualities = qualitiesFor(groups)
    val resolutionOptions: List<Pair<String, StreamSource>> get() = playerQualities.value
}

/** Completion is usable only after the coalescer has published every contributor's accepted epoch. */
internal fun sourceAssemblySettledForTarget(
    current: SourceListState, requestGeneration: Long, streamId: String?,
    torbox: SourceContributorSettlement, singularity: SourceContributorSettlement,
    torboxEpoch: Int, singularityEpoch: Int, communityJsEpoch: Int, communityJsSettled: Boolean,
    rawGroupsHash: Int = current.rawGroupsHash, mediaServerGroupsHash: Int = current.mediaServerGroupsHash,
): Boolean = current.requestGeneration == requestGeneration && current.streamId == streamId &&
    torbox.requestGeneration == requestGeneration && torbox.settled &&
    singularity.requestGeneration == requestGeneration && singularity.settled && communityJsSettled &&
    current.torboxEpoch == torboxEpoch && current.singularityEpoch == singularityEpoch && current.communityJsEpoch == communityJsEpoch &&
    current.rawGroupsHash == rawGroupsHash && current.mediaServerGroupsHash == mediaServerGroupsHash
