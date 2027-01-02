package com.vortx.android.player

import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.debrid.captureProviderGesture
import com.vortx.android.engine.withBingeTransport
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.mediaserver.serverAccessEnded
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourceSortPolicy
import com.vortx.android.sources.SourceObservations
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.forSpeech
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * Stable host authority across player recompositions. Every authority transition and accepted completion shares
 * one lock, while the atomic holder lets an old resolver query the exact live token without a Compose-state capture.
 */
internal class PlayerSourceSwitchCoordinator {
    private data class LiveAuthority(
        val outerSessionId: Long,
        val request: PlayerSourceSwitchAuthority?,
    )

    private val lock = Any()
    private val outerSessionIds = AtomicLong(0L)
    private val requestIds = AtomicLong(0L)
    private val liveAuthority = AtomicReference<LiveAuthority?>(null)

    fun replaceOuterSession(): Long = synchronized(lock) {
        outerSessionIds.incrementAndGet().also { outerSessionId ->
            liveAuthority.set(LiveAuthority(outerSessionId, request = null))
        }
    }

    fun ownsOuterSession(outerSessionId: Long): Boolean = liveAuthority.get()?.outerSessionId == outerSessionId

    /** Background item reads cannot adopt a later source request, even after a failed switch settles. */
    fun captureSourceWitness(outerSessionId: Long): (() -> Boolean)? {
        val captured = liveAuthority.get()?.takeIf { it.outerSessionId == outerSessionId } ?: return null
        return { liveAuthority.get() === captured }
    }

    // The phone countdown and TV's automatic Next return through the shell after EOF.
    // An intervening choice retires the offer, even if it has already finished or failed.
    private var offeredEnd: LiveAuthority? = null

    private fun availableEnd(outerSessionId: Long) = liveAuthority.get()?.takeIf {
        it.outerSessionId == outerSessionId && it.request == null && offeredEnd !== it
    }

    // Post-play never sends an episode request to the shell. Observe this exact source and seek
    // without consuming the shell's one-shot handoff, so a replay can reach a fresh end.
    fun capturePostPlayEnd(outerSessionId: Long, end: PlayerState): ((PlayerState) -> Boolean)? = synchronized(lock) {
        val source = availableEnd(outerSessionId) ?: return@synchronized null
        { live: PlayerState ->
            live.hasEnded && !live.hasError && !live.seekPending &&
                live.seekLoad == end.seekLoad && live.seekRevision == end.seekRevision &&
                synchronized(lock) { availableEnd(outerSessionId) === source }
        }
    }

    fun offerEpisodeHandoff(outerSessionId: Long): Boolean = synchronized(lock) {
        offeredEnd = availableEnd(outerSessionId) ?: return@synchronized false
        true
    }

    /** Replaying the same live file may lead to a fresh completion. Never disturb a different request. */
    fun withdrawEpisodeHandoff(outerSessionId: Long) = synchronized(lock) {
        val live = liveAuthority.get()
        if (live?.outerSessionId == outerSessionId && live === offeredEnd) offeredEnd = null
    }

    fun beginEpisodeRequest(
        state: PlayerSourceSwitchState, episode: Episode, fromEnd: Boolean = false, fromDrawer: Boolean = false,
    ): PlayerSourceSwitchAuthority? = synchronized(lock) {
        val live = liveAuthority.get() ?: return@synchronized null
        if (state.playable.privateSession != null || live.outerSessionId != state.outerSessionId ||
            fromEnd && offeredEnd !== live) return@synchronized null
        // Keep the first resolver and its original gesture, warm claim and admission checks.
        val pending = state.pendingEpisodeSwitch
        if (pending != null && pending.authority == live.request && pending.episode.id == episode.id) {
            // A deliberate pick of the episode already loading changes just its opening
            // position. Keep the prepared release and the original provider admission.
            if (fromDrawer && !fromEnd && pending.episode.season == episode.season &&
                pending.episode.episode == episode.episode) pending.preferSavedPosition()
            return@synchronized null
        }
        beginRequest(state.outerSessionId)
    }

    fun beginRequest(outerSessionId: Long): PlayerSourceSwitchAuthority? = synchronized(lock) {
        val live = liveAuthority.get()?.takeIf { it.outerSessionId == outerSessionId } ?: return@synchronized null
        PlayerSourceSwitchAuthority(
            outerSessionId = outerSessionId,
            requestId = requestIds.incrementAndGet(),
        ).also { request -> liveAuthority.set(live.copy(request = request)) }
    }

    fun isCurrent(authority: PlayerSourceSwitchAuthority): Boolean =
        liveAuthority.get()?.let { it.outerSessionId == authority.outerSessionId && it.request == authority } == true

    /**
     * Linearization point for a resolver completion. Other threads cannot replace authority while [finish]
     * accepts host state and commits ViewModel side effects. Always retire this request,
     * including when post-publication notification throws; a reentrant newer request is left intact.
     */
    fun finishIfCurrent(authority: PlayerSourceSwitchAuthority, finish: () -> Unit): Boolean =
        finishAttempt(authority) { finish(); true }

    // An expired selection can keep the SAME pending request for one fresh lookup outside the lock.
    internal fun finishAttempt(authority: PlayerSourceSwitchAuthority, finish: () -> Boolean): Boolean = synchronized(lock) {
        val live = liveAuthority.get()
        if (live?.outerSessionId != authority.outerSessionId || live.request != authority) return@synchronized false
        var retire = true
        try {
            retire = finish()
        } finally {
            if (retire) liveAuthority.compareAndSet(live, live.copy(request = null))
        }
        true
    }

    /** Old keyed effects may dispose after a replacement has published, so invalidate only their exact session. */
    fun invalidateIfCurrent(outerSessionId: Long) = synchronized(lock) {
        if (liveAuthority.get()?.outerSessionId == outerSessionId) liveAuthority.set(null)
    }
}

/** Exact host authority for one resolver completion. A source handle alone is never authority. */
internal data class PlayerSourceSwitchAuthority(
    val outerSessionId: Long,
    val requestId: Long,
)

internal data class PendingPlayerSourceSwitch(
    val authority: PlayerSourceSwitchAuthority,
    val source: StreamSource,
    val automatic: Boolean = false,
    val verified: VerifiedEpisodeCopy? = null,
) {
    val sourceHandle: String = playerSourceHandle(source)
    val providerGesture = if (automatic) null else captureProviderGesture()
}

internal data class PendingPlayerEpisodeSwitch(
    val authority: PlayerSourceSwitchAuthority,
    val episode: Episode,
    val automatic: Boolean = false,
    val retry: Boolean = false,
    val providerGesture: (() -> Boolean)? = if (automatic || retry) null else captureProviderGesture(),
    val advance: Boolean = false,
    private val retryingPick: Boolean = false,
) {
    // Retry keeps the failed destination's meaning, never its provider authorization.
    val automaticResolution get() = automatic || retry && !retryingPick
    val manualPick get() = !automaticResolution && !advance
    @Volatile private var pickedDuringLookup = false
    fun preferSavedPosition() { pickedDuringLookup = true }
    val resumeRequested get() = manualPick || pickedDuringLookup

    /** A denied Next offers sources for its target. Browsing other episodes stays in the player. */
    fun deniedAdvance(previous: PlayerSourceSwitchState, result: PlayerSourceSwitchState): Boolean =
        !manualPick && previous.pendingEpisodeSwitch == this &&
            result.pendingEpisodeSwitch == null && result.failedEpisode == episode
}

/** A shell's Up Next request enters the same pending/accepted host state as an episode-menu pick. */
data class PlayerEpisodeHandoffRequest(val sequence: Long, val episode: Episode, val automatic: Boolean = false) {
    internal val providerGesture = if (automatic) null else captureProviderGesture()
}

/**
 * Invalidated with the producing ViewModel. This prevents a resolution returned by an obsolete ViewModel
 * instance from mutating its source identity or the profile's sticky preference after host acceptance.
 */
internal class PlayerSourceSwitchCommitGate {
    @Volatile private var valid = true

    fun invalidate() {
        valid = false
    }

    fun isValid(): Boolean = valid
}

/**
 * A resolver result owns its incoming resource until the host accepts it or [discard] retires it. The host
 * calls [commitIfCurrent] only for the exact request authority. The second authority check belongs to the
 * producing ViewModel and protects its identity and sticky write if its request, owner or lifetime changed.
 */
class PlayerSourceSwitchResolution internal constructor(
    val playable: Playable,
    /// Episodes and revalidated manual copies carry the actual source, including its new binding.
    internal val resolvedSource: StreamSource? = null,
    private val commitGate: PlayerSourceSwitchCommitGate,
    private val commitAuthorityIsCurrent: () -> Boolean,
    private val commitAccepted: () -> Unit,
    private val commitRejected: () -> Unit = {},
    private val commitPublished: () -> Unit = {},
) {
    private enum class Ownership { PENDING, ADOPTED, DISCARDED }
    private val ownershipLock = Any()

    /// True when the player's own admission (wrong audio, decoded size) chose this source, not the viewer.
    /// Set by [completePlayerSourceSwitch] before the commit seam runs, so the producer can tell the two apart.
    @Volatile internal var automaticSelection: Boolean = false
    private var ownership = Ownership.PENDING
    private var accepting = false
    private var refresh: (suspend () -> Result<PlayerSourceSwitchResolution>)? = null
    private var expired = false

    private var stillRequestedPreparation: (() -> Boolean)? = null
    private var canRelistDirect: (() -> Boolean)? = null

    internal fun onSelectionExpired(
        preparedRequest: (() -> Boolean)? = null,
        canRelist: (() -> Boolean)? = null,
        lookup: suspend () -> Result<PlayerSourceSwitchResolution>,
    ) = apply {
        stillRequestedPreparation = preparedRequest
        canRelistDirect = canRelist
        refresh = lookup
    }

    internal fun takeSelectionRefresh() = synchronized(ownershipLock) {
        refresh.takeIf { expired && ownership == Ownership.DISCARDED }.also { refresh = null }
    }

    /** Transfer the incoming lease to the mounted player only once, at host acceptance. */
    internal fun commitIfCurrent(hostAuthorityIsCurrent: () -> Boolean): Boolean =
        commitIfCurrent(hostAuthorityIsCurrent) { acknowledgePublished -> acknowledgePublished() }

    /**
     * The host must acknowledge immediately after installing state, before any fallible notification.
     * The acknowledgment only changes ownership, cannot throw, and is irreversible: a later exception or
     * reentrant replacement/disposal cannot make an already published lease resolver-owned again.
     */
    internal fun commitIfCurrent(
        hostAuthorityIsCurrent: () -> Boolean,
        acceptReplacement: (acknowledgePublished: () -> Unit) -> Unit,
    ): Boolean {
        var published = false
        try {
            return synchronized(ownershipLock) {
                if (ownership != Ownership.PENDING || accepting) return@synchronized false
                // Keep an uninstalled resource pending, but block duplicate/reentrant commit callbacks.
                accepting = true
                try {
                    if (!commitGate.isValid() || !playable.providerIsCurrent()) {
                        discard()
                        return@synchronized false
                    }
                    val current = commitAuthorityIsCurrent()
                    if (!hostAuthorityIsCurrent()) {
                        discard()
                        return@synchronized false
                    }
                    // A native preparation itself expires on a selection change.
                    // Never adopt it. Its still-live direct request may re-list once.
                    if (!current || !playable.selectionIsCurrent()) {
                        expired = current || (stillRequestedPreparation?.invoke() == true && !playable.selectionIsCurrent()) ||
                            canRelistDirect?.invoke() == true
                        discard()
                        return@synchronized false
                    }
                    commitAccepted()
                    if (ownership != Ownership.PENDING) return@synchronized false
                    acceptReplacement {
                        synchronized(ownershipLock) {
                            if (accepting && ownership == Ownership.PENDING) {
                                ownership = Ownership.ADOPTED
                                published = true
                            }
                        }
                    }
                    check(ownership == Ownership.ADOPTED) { "Player replacement publication was not acknowledged" }
                    true
                } catch (failure: Throwable) {
                    discard()
                    throw failure
                } finally {
                    accepting = false
                }
            }
        } finally {
            // Acknowledgment is irreversible. Cleanup is once-only, nonthrowing, and outside ownershipLock,
            // including when the host throws after acknowledging the mounted replacement.
            if (published) runCatching(commitPublished)
        }
    }

    /** A stale, cancelled or malformed result still owns its new resource, never the outgoing one. */
    internal fun discard() {
        val rejected = synchronized(ownershipLock) {
            if (ownership != Ownership.PENDING) false else {
                ownership = Ownership.DISCARDED
                true
            }
        }
        if (!rejected) return
        // Rollback is producer-owned and may itself be stale; its callback checks that authority.
        // Neither callback failure may mask cancellation or prevent the other cleanup from running.
        runCatching { commitRejected() }
        runCatching { playable.playbackLease?.close() }
    }
}

/** One outer player sitting, including its launch episode. Never retain a URL, a decoder,
 * or a position here. The authenticated resolver supplies the target's current saved clock. */
internal class PresentedEpisodes {
    private data class Seen(val owner: PlaybackContext.Owner, val revision: Long, val series: String,
                            val video: String, val season: Int, val episode: Int)
    private val shown = mutableSetOf<Seen>()

    private fun Playable.seriesContext(): PlaybackContext? = playbackContext?.takeIf {
        !isLive && !isTrailer && privateSession == null && it.type == "series" && it.nativeSessionRevision != null &&
            it.owner.profileId.isNotBlank() && it.contentId.isNotBlank() && it.videoId.isNotBlank() &&
            it.videoId == watchPartyVideoId
    }

    fun record(video: Playable, evidence: PlaybackStartupEvidence) {
        if (!BingeQualityAdmission.rendersPicture(evidence)) return
        val context = video.seriesContext() ?: return
        if (!context.hasExplicitSeason || !context.hasExplicitEpisode) return
        shown += Seen(context.owner, context.nativeSessionRevision ?: return, context.contentId, context.videoId,
            context.season ?: return, context.episode ?: return)
    }

    fun contains(playing: Playable, target: Episode): Boolean {
        val from = playing.seriesContext() ?: return false
        return target.hasExplicitSeason && target.hasExplicitEpisode &&
            Seen(from.owner, from.nativeSessionRevision ?: return false, from.contentId, target.id,
                target.season, target.episode) in shown
    }

    fun clear() = shown.clear()
}

/**
 * Source-owned player state. [revision] changes only after a replacement has resolved successfully, so a
 * failed switch leaves the live engine and every keyed playback effect untouched. The accepted revision is
 * part of [sessionKey], which also forces a rebuild when two distinct source rows resolve to the same URL.
 */
internal data class PlayerSourceSwitchState(
    val outerSessionId: Long,
    val playable: Playable,
    val currentSource: StreamSource?,
    val revision: Long = 0L,
    val pendingSwitch: PendingPlayerSourceSwitch? = null,
    val pendingEpisodeSwitch: PendingPlayerEpisodeSwitch? = null,
    val errorMessage: String? = null,
    val failedEpisode: Episode? = null,
    val failedEpisodeWasPick: Boolean = false,
    val episodeResume: ManualEpisodeResume? = null,
    val presentedEpisodes: PresentedEpisodes = PresentedEpisodes(),
) {
    // A guest's old position is a floor for history, never a jump on a retry or engine rebuild.
    fun retryPosition(fallback: Long) =
        episodeResume?.takeUnless { it.followingOnly }?.protectedPositionMs ?: fallback.coerceAtLeast(0L)

    // A resumed episode defers its opening seek to the first usable picture.
    fun forEngine(resumeAt: Long): Playable = when {
        episodeResume?.pending == true -> playable.copy(startPositionMs = 0L)
        resumeAt >= 0L -> playable.copy(startPositionMs = retryPosition(resumeAt))
        else -> playable
    }

    val isSwitching: Boolean get() = pendingSwitch != null || pendingEpisodeSwitch != null
    val sessionKey: PlayerPlaybackSessionKey get() = PlayerPlaybackSessionKey(outerSessionId, playable, revision)
}

/** A stable key for every engine-owned effect in [PlayerScreen]. */
internal data class PlayerPlaybackSessionKey(
    val outerSessionId: Long,
    val playable: Playable,
    val revision: Long,
)

// Display text only. Never derive labels from a stream locator, grant or headers.
private val privateSourceLine = Regex(
    """(?i)[@?=\\]|(?:^|\s)/(?=\S)|[a-z0-9.)_-]/[\w%/]|(?:magnet|data|file|https?|ftp):|\b(?:basic|bearer|password|passcode|pin|auth|user|key|code|id|login|session)(?=\b|[_0-9])|token|username|account|authorization|cookie|api[-_ ]?key|passkey|secret|credential|sessionid|[a-z0-9_-]{28,}|(?:[a-f0-9]{2}[:-]){4}|[\x00-\x08\x0B-\x1F\x7F\x{202a}-\x{202e}\x{2066}-\x{2069}]""",
)

private val privateSourceHeading = Regex(
    """(?i)(?:^|[^\p{L}])(?:basic|bearer|password|passcode|pin|auth|user|key|code|id|login|session|(?:auth|access|refresh|api)?[-_ ]?token|username|account|authorization|cookie|api[-_ ]?key|passkey|secret|credentials?|session[-_ ]?id)\s*[:=]?\s*$""",
)

private fun String.privateHeading(): Boolean = privateSourceHeading.containsMatchIn(this) ||
    ((endsWith(':') || endsWith('=')) && privateSourceLine.containsMatchIn(this))

private fun String.displayLine(): Boolean =
    isNotBlank() && length <= 1024 && !privateSourceLine.containsMatchIn(this)

internal data class PlayerSourceChoice(
    val source: StreamSource,
    val selected: Boolean,
    private val reading: SourcePrefsSnapshot,
) {
    val addon by lazy {
        source.addon.trim().displayLabel(allowed = { it.displayLine() && it.none(Char::isISOControl) }).ifBlank { null }
    }
    private val lines by lazy {
        val fields = listOf(source.title, source.description).filterNotNull().filter(String::isNotBlank)
        val result = linkedSetOf<String>()
        var skipValue = false
        for (field in fields.ifEmpty { listOfNotNull(source.filename) }) {
            if (field.length > 16_384) continue
            for (part in field.lineSequence()) {
                val line = part.trim()
                if (line.isEmpty()) continue
                val visible = if (fields.isEmpty() || field == source.filename) line else line.displayLabel()
                val decoded = visible.forSpeech()
                // A hidden heading still suppresses the following value, even across fields.
                val heading = line.privateHeading() || decoded.privateHeading()
                if (!skipValue && !heading && line.displayLine() && decoded.displayLine()) result.add(visible)
                skipValue = heading
                if (result.size == 16) break
            }
            if (result.size == 16) break
        }
        result.toList()
    }
    val label get() = lines.firstOrNull() ?: addon ?: "Source"
    val description by lazy { lines.drop(1).joinToString("\n") }

    // Only the visible style needs a reading. The row survives sheet dismissal on this player.
    val facts: SourceRowFacts by lazy { StreamRanking.badgeFacts(source, reading, showSwarm = false) }
    val detail: String by lazy {
        val (tags, size) = StreamRanking.sourceDetail(source)
        listOfNotNull(addon?.takeUnless { it == label }, tags, size).distinct().joinToString(" · ")
    }
}

internal data class PlayerQualityChoice(
    val source: StreamSource,
    val label: String,
    val detail: String,
    val selected: Boolean,
)

internal data class PlayerEpisodeChoice(
    val episode: Episode,
    val selected: Boolean,
)

/**
 * A pending resolver is cancellable by selecting a different row. The selected row itself remains
 * inert. Episode choices and source-to-source replacements remain reachable, but source/quality rows
 * cannot replace a pending episode: its resolver may already own a different episode's source context.
 */
internal fun playerReplacementChoiceEnabled(selected: Boolean, episodeSwitchPending: Boolean = false): Boolean =
    !selected && !episodeSwitchPending

/**
 * Quarantines a terminal callback observed while an old source is being replaced. If that replacement
 * fails, the old revision stays visible but its EOF/error is still stale with respect to the viewer's
 * selection and must not advance an episode or restart the automatic retry ladder. A successful
 * replacement increments the revision, naturally admitting terminals from the new engine.
 */
internal class PlayerTerminalFence {
    private var quarantinedRevision: Long? = null

    fun suppress(revision: Long, replacementPending: Boolean, terminal: Boolean): Boolean {
        if (!terminal) return false
        if (replacementPending) {
            quarantinedRevision = revision
            return true
        }
        return quarantinedRevision == revision
    }

    /** A deliberate new picker choice supersedes a failed predecessor's terminal verdict. */
    fun reopenManualRetry(revision: Long) {
        if (quarantinedRevision == revision) quarantinedRevision = null
    }
}

/// The current-season episodes for the in-player picker, in episode order, with the playing one selected.
/// Empty for movies / an unmappable ref, so the chrome hides the control. Mirrors Apple's `.episodes` panel.
internal fun playerEpisodeChoices(
    episodes: List<Episode>,
    currentMediaRef: MediaRef?,
): List<PlayerEpisodeChoice> {
    val current = currentMediaRef?.takeIf { it.isSeries } ?: return emptyList()
    val season = current.season ?: return emptyList()
    return episodes.asSequence()
        .filter { it.season == season }
        .sortedWith(compareBy<Episode> { it.episode }.thenBy { it.id })
        .map { episode ->
            PlayerEpisodeChoice(
                episode = episode,
                selected = episode.season == current.season && episode.episode == current.episode,
            )
        }
        .toList()
}

/**
 * Match the semantic handle used by ranking and retry de-duplication. The NUL suffix is the cache-busting
 * decoration applied after an account cache check; it must not make the same row lose its current checkmark.
 */
internal fun playerSourceHandle(source: StreamSource): String =
    source.id.substringBefore('#').substringBefore('\u0000')

internal fun playerSourceIsCurrent(source: StreamSource, currentSource: StreamSource?): Boolean =
    currentSource != null && playerSourceHandle(source) == playerSourceHandle(currentSource)

/** A ranked automatic input and a separately projected manual list from the same publication.
 *  Keep the latter lazy: an unopened sheet needs no scan or source-label parsing. */
class PlayerSourceMenu internal constructor(
    internal val ranked: List<StreamSource>,
    private val groups: List<StreamGroup>,
    internal val prefs: SourcePrefsSnapshot,
    private val limit: Int,
    internal val observations: SourceObservations? = null,
) {
    internal companion object {
        val Empty = PlayerSourceMenu(emptyList(), emptyList(), SourcePrefsSnapshot.DEFAULT, 0)
    }

    internal fun isNotEmpty(): Boolean = ranked.isNotEmpty()

    /** A Live route can offer other providers. Verify the active installation, opaque row and
     * exact direct input before attributing a channel preference or a programme to this player. */
    internal fun matchesLiveSource(
        source: StreamSource?, playable: Playable, station: com.vortx.android.iptv.LiveGuideChannel,
    ): Boolean {
        if (source == null || !playable.isLive || playable.privateSession != null || source.sourceInstallation == null ||
            source.nativePlaybackToken.isNullOrBlank() || source.url != playable.url || source.requestHeaders != playable.headers ||
            source.isMediaServer || source.isTorrent || source.communityJsTransport || source.isUsenet ||
            station.addonBase.isBlank()) return false
        return groups.singleOrNull { group ->
            group.streams.any { row ->
                row.sourceInstallation === source.sourceInstallation && row.nativePlaybackToken == source.nativePlaybackToken &&
                    row.url == source.url && row.requestHeaders == source.requestHeaders
            }
        }?.base == station.addonBase
    }

    /** Keep installation counts distinct even when two configurations share a label. */
    internal fun shownGroups(rows: List<StreamSource>): List<StreamGroup> {
        val shown = java.util.IdentityHashMap<StreamSource, Boolean>(rows.size)
        rows.forEach { shown[it] = true }
        return groups.mapNotNull { group ->
            group.streams.filter { shown.remove(it) == true }.takeIf { it.isNotEmpty() }
                ?.let { group.copy(streams = it) }
        }
    }

    private val available by lazy {
        val visible = StreamRanking.applyUserFilters(groups, prefs)
        SourceSortPolicy.addonGroups(visible, groups).mapNotNull { group ->
            group.streams.filter { it.isFeatureCandidate }.distinctBy(::playerSourceHandle)
                .takeIf { it.isNotEmpty() }
        }
    }

    /** Only a displayed row claims its handle. Later providers keep matches that an earlier
     *  provider could not fit, and unused slots go back to the earliest remaining results. */
    internal fun manual(audioHint: String?): List<StreamSource> {
        if (limit <= 0 || available.isEmpty()) return emptyList()
        val seen = HashSet<String>()
        val windows = available.map { provider ->
            val choices = playerSourcesRankedByAudioHint(provider, audioHint)
            StreamRanking.knownDeadLast(choices).iterator() to mutableListOf<StreamSource>()
        }
        fun distribute(share: Int) {
            for ((remaining, shown) in windows) {
                while (shown.size < share && seen.size < limit && remaining.hasNext()) {
                    val row = remaining.next()
                    if (seen.add(playerSourceHandle(row))) shown.add(row)
                }
            }
        }
        distribute(maxOf(1, limit / windows.size))
        if (seen.size < limit) distribute(limit)
        return windows.flatMap { it.second }
    }
}

internal fun playerSourceChoices(
    sources: List<StreamSource>,
    currentSource: StreamSource?,
    audioLanguageHint: String? = null,
    reading: SourcePrefsSnapshot = StreamRanking.reading(),
): List<PlayerSourceChoice> = playerSourcesRankedByAudioHint(sources, audioLanguageHint).map { source ->
    PlayerSourceChoice(
        source = source,
        reading = reading,
        selected = playerSourceIsCurrent(source, currentSource),
    )
}

/**
 * Reorder the in-player source list from conservative release-name metadata only. An explicit match floats
 * first, an unlabelled or multi-language release stays in the middle, and a clearly different single-language
 * release moves last. Every source remains visible in its original relative order inside each bucket because
 * filenames are only a hint. The mounted engine's real [PlayerTrack] inventory remains authoritative for audio
 * selection through [TrackSelector].
 */
internal fun playerSourcesRankedByAudioHint(
    sources: List<StreamSource>,
    audioLanguageHint: String?,
): List<StreamSource> {
    val wanted = TrackSelector.canonical(audioLanguageHint).takeIf(String::isNotEmpty) ?: return sources
    if (sources.size < 2) return sources
    // Parse each occurrence once. Appending in input order preserves ranking within each priority.
    val matches = ArrayList<StreamSource>(sources.size)
    val uncertain = ArrayList<StreamSource>()
    val other = ArrayList<StreamSource>()
    for (source in sources) {
        when (playerSourceAudioHintPriority(source, wanted)) {
            2 -> matches.add(source)
            1 -> uncertain.add(source)
            else -> other.add(source)
        }
    }
    matches.addAll(uncertain)
    matches.addAll(other)
    return matches
}

private fun playerSourceAudioHintPriority(source: StreamSource, wanted: String): Int {
    val text = listOfNotNull(
        source.title,
        source.description,
        source.filename,
        source.quality,
    ).joinToString(" ").lowercase()
    val advertised = StreamRanking.languageCodesAdvertised(text).map(TrackSelector::canonical)
    return when {
        wanted in advertised -> 2
        StreamRanking.isMultiLanguage(text) || advertised.isEmpty() -> 1
        else -> 0
    }
}

internal fun playerQualityChoices(
    options: List<Pair<String, StreamSource>>,
    currentSource: StreamSource?,
): List<PlayerQualityChoice> {
    val currentQuality = currentSource?.let(StreamRanking::qualityLabel)
    return options.map { (label, source) ->
        PlayerQualityChoice(
            source = source,
            label = label,
            detail = StreamRanking.sizeText(source).orEmpty(),
            selected = currentQuality == label,
        )
    }
}

internal fun beginPlayerSourceSwitch(
    state: PlayerSourceSwitchState,
    source: StreamSource,
    authority: PlayerSourceSwitchAuthority,
): PlayerSourceSwitchState = beginPlayerSourceSwitch(state, source, authority, automatic = false)

/** The host reads current state before issuing authority, including callbacks from an already open sheet. */
internal fun requestPlayerSourceSwitch(
    state: PlayerSourceSwitchState,
    source: StreamSource,
    coordinator: PlayerSourceSwitchCoordinator,
): PlayerSourceSwitchState {
    // Do not revoke the episode's authority while its context can still be live, even if cancellation
    // would be requested next. A non-cooperative resolver may not roll that context back immediately.
    if (state.playable.privateSession != null || state.pendingEpisodeSwitch != null) return state
    return coordinator.beginRequest(state.outerSessionId)?.let { authority ->
        beginPlayerSourceSwitch(state, source, authority)
    } ?: state
}

internal fun beginPlayerSourceSwitch(
    state: PlayerSourceSwitchState,
    source: StreamSource,
    authority: PlayerSourceSwitchAuthority,
    automatic: Boolean,
): PlayerSourceSwitchState = beginPlayerSourceSwitch(state, source, authority, automatic, null)

internal fun beginPlayerSourceSwitch(
    state: PlayerSourceSwitchState,
    source: StreamSource,
    authority: PlayerSourceSwitchAuthority,
    automatic: Boolean,
    verified: VerifiedEpisodeCopy?,
): PlayerSourceSwitchState = if (state.playable.privateSession != null) state else state.copy(
    pendingSwitch = PendingPlayerSourceSwitch(authority, source, automatic, verified),
    pendingEpisodeSwitch = null,
    errorMessage = null,
)

internal fun beginPlayerEpisodeSwitch(
    state: PlayerSourceSwitchState,
    episode: Episode,
    authority: PlayerSourceSwitchAuthority,
    automatic: Boolean = false,
    retry: Boolean = false,
    providerGesture: (() -> Boolean)? = if (automatic || retry) null else captureProviderGesture(),
    advance: Boolean = false,
): PlayerSourceSwitchState = if (state.playable.privateSession != null) state else state.copy(
    pendingSwitch = null,
    pendingEpisodeSwitch = PendingPlayerEpisodeSwitch(authority, episode, automatic, retry,
        providerGesture.takeUnless { automatic || retry }, advance,
        retryingPick = retry && !advance && state.failedEpisode == episode && state.failedEpisodeWasPick),
    errorMessage = null,
)

/** Only the Retry button can capture a new Play, and only for the exact failed
 * manual pick. A retry scheduled by recovery cannot reuse this authority. */
internal fun beginPressedEpisodeRetry(
    state: PlayerSourceSwitchState,
    episode: Episode,
    authority: PlayerSourceSwitchAuthority,
    capture: () -> (() -> Boolean) = ::captureProviderGesture,
): PlayerSourceSwitchState {
    if (authority.outerSessionId != state.outerSessionId || state.failedEpisode != episode ||
        state.isSwitching || state.playable.privateSession != null || state.playable.serverAccessEnded()) return state
    val retry = beginPlayerEpisodeSwitch(state, episode, authority, retry = true)
    val pending = retry.pendingEpisodeSwitch?.takeIf { it.manualPick } ?: return retry
    return retry.copy(pendingEpisodeSwitch = pending.copy(providerGesture = capture()))
}

internal data class PlayerSourceSwitchCompletion(
    val state: PlayerSourceSwitchState,
    val requestAccepted: Boolean,
    val resolution: PlayerSourceSwitchResolution? = null,
)

internal data class PlayerEpisodeSwitchCompletion(
    val state: PlayerSourceSwitchState,
    val requestAccepted: Boolean,
    val resolution: PlayerSourceSwitchResolution? = null,
)

private fun PlayerSourceSwitchState.episodeFailed(pending: PendingPlayerEpisodeSwitch, message: String = "") =
    copy(pendingEpisodeSwitch = null, failedEpisode = pending.episode, failedEpisodeWasPick = pending.resumeRequested,
        errorMessage = message)

/** A saved clock belongs to the resolved episode and its authenticated viewer. Never borrow the
 * outgoing clock, a title-level offset, or a position from a different owner or episode. */
private fun PendingPlayerEpisodeSwitch.resumeMs(state: PlayerSourceSwitchState, incoming: Playable): Long {
    val outgoing = state.playable
    if ((!resumeRequested && !state.presentedEpisodes.contains(outgoing, episode)) ||
        incoming.isLive || incoming.isTrailer || incoming.startPositionMs <= 5_000L) return 0L
    val from = outgoing.playbackContext ?: return 0L
    val to = incoming.playbackContext ?: return 0L
    if (to.owner.profileId.isBlank() || to.owner != from.owner || to.nativeSessionRevision == null ||
        to.nativeSessionRevision != from.nativeSessionRevision || to.contentId.isBlank() ||
        to.contentId != from.contentId || to.type != "series" || from.type != "series" ||
        episode.id.isBlank() || to.videoId != episode.id || incoming.watchPartyVideoId != episode.id ||
        to.season != null && to.season != episode.season || to.episode != null && to.episode != episode.episode) return 0L
    return incoming.startPositionMs
}

/** Only a manual pick or a return to a shown episode can resume. A failed switch leaves the session intact. */
internal fun completePlayerEpisodeSwitch(
    state: PlayerSourceSwitchState,
    pending: PendingPlayerEpisodeSwitch,
    result: Result<PlayerSourceSwitchResolution>,
    followingHost: Boolean = false,
): PlayerEpisodeSwitchCompletion {
    if (
        pending.authority.outerSessionId != state.outerSessionId ||
        state.pendingEpisodeSwitch != pending || state.playable.privateSession != null ||
        result.getOrNull()?.playable?.privateSession != null
    ) {
        result.getOrNull()?.discard()
        return PlayerEpisodeSwitchCompletion(state, requestAccepted = false)
    }
    return result.fold(
        onSuccess = { resolution ->
            if (resolution.playable.url.isBlank() || resolution.resolvedSource == null) {
                resolution.discard()
                PlayerEpisodeSwitchCompletion(
                    state.episodeFailed(pending),
                    requestAccepted = true,
                )
            } else {
                val saved = pending.resumeMs(state, resolution.playable)
                val start = if (followingHost) 0L else saved
                PlayerEpisodeSwitchCompletion(
                    state = state.copy(
                        playable = resolution.playable.copy(startPositionMs = start),
                        episodeResume = saved.takeIf { it > 0L }?.let {
                            if (followingHost) ManualEpisodeResume.protectOnly(it) else ManualEpisodeResume(it)
                        },
                        currentSource = resolution.resolvedSource,
                        revision = state.revision + 1L,
                        pendingEpisodeSwitch = null,
                        errorMessage = null,
                        failedEpisode = null,
                        failedEpisodeWasPick = false,
                    ),
                    requestAccepted = true,
                    resolution = resolution,
                )
            }
        },
        onFailure = { error ->
            PlayerEpisodeSwitchCompletion(
                state.episodeFailed(pending, error.message.orEmpty()),
                requestAccepted = true,
            )
        },
    )
}

internal fun applyPlayerEpisodeSwitchCompletion(
    currentState: PlayerSourceSwitchState,
    pending: PendingPlayerEpisodeSwitch,
    completion: PlayerEpisodeSwitchCompletion,
    publishAccepted: (PlayerSourceSwitchState, acknowledgePublished: () -> Unit) -> Unit = { _, acknowledge -> acknowledge() },
    hostAuthorityIsCurrent: () -> Boolean,
): PlayerSourceSwitchState {
    if (
        !completion.requestAccepted ||
        currentState.outerSessionId != pending.authority.outerSessionId ||
        currentState.pendingEpisodeSwitch != pending ||
        !hostAuthorityIsCurrent()
    ) {
        completion.resolution?.discard()
        return currentState
    }
    // A server refusal can race a warmed Up Next or arrive while the resolver is suspended.
    // Keep the interruption visible instead of opening the next episode's recovery sheet.
    if (currentState.playable.serverAccessEnded()) {
        completion.resolution?.discard()
        return currentState.copy(pendingEpisodeSwitch = null, failedEpisode = null, failedEpisodeWasPick = false)
    }
    val resolution = completion.resolution ?: return completion.state
    val mayAdvance = { hostAuthorityIsCurrent() && !currentState.playable.serverAccessEnded() }
    if (resolution.commitIfCurrent(mayAdvance) { publishAccepted(completion.state, it) }) return completion.state
    if (currentState.playable.serverAccessEnded()) return currentState.copy(pendingEpisodeSwitch = null, failedEpisode = null, failedEpisodeWasPick = false)
    return currentState.episodeFailed(pending)
}

/**
 * Host-owned history identity for the app shell. [acceptedRevision] makes an accepted episode transition
 * observable even when the replacement [Playable] is value-equal to the previous one.
 */
internal data class PlayerEpisodeHistoryIdentity(
    val playable: Playable,
    val acceptedRevision: Long = 0L,
)

internal fun advancePlayerEpisodeHistory(
    current: PlayerEpisodeHistoryIdentity,
    replacement: Playable?,
    acceptedRevision: Long?,
): PlayerEpisodeHistoryIdentity {
    if (replacement == null || acceptedRevision == null || acceptedRevision <= current.acceptedRevision) {
        return current
    }
    return PlayerEpisodeHistoryIdentity(replacement, acceptedRevision)
}

internal data class AcceptedPlayerEpisodeReplacement(
    val playable: Playable,
    val revision: Long,
)

/**
 * An episode replacement is accepted by its owned revision transition, not by [Playable] value inequality:
 * two episodes may legitimately resolve to value-equal handles when canonical ids are unavailable.
 */
internal fun acceptedEpisodeReplacement(
    previousState: PlayerSourceSwitchState,
    acceptedState: PlayerSourceSwitchState,
): AcceptedPlayerEpisodeReplacement? = if (
    previousState.pendingEpisodeSwitch != null &&
        acceptedState.outerSessionId == previousState.outerSessionId &&
        acceptedState.pendingEpisodeSwitch == null &&
        acceptedState.revision == previousState.revision + 1L
) {
    AcceptedPlayerEpisodeReplacement(acceptedState.playable, acceptedState.revision)
} else {
    null
}

/** A label or a resolution by itself cannot prove which release the viewer watched. */
internal fun StreamSource.sameAutomaticRelease(candidate: StreamSource): Boolean =
    addon.isNotBlank() && addon == candidate.addon && !bingeGroup.isNullOrBlank() && bingeGroup == candidate.bingeGroup

/** The live player callback exposes one verified delivery only while its publication
 * and language policy are current. Keep that authority on this pending switch alone. */
internal class VerifiedEpisodeCopy(
    private val before: PlayerSourceSwitchState,
    private val offered: StreamSource,
    private val current: () -> List<StreamSource>,
) {
    fun permits(state: PlayerSourceSwitchState, candidate: StreamSource): Boolean {
        val from = before.currentSource ?: return false
        val video = before.playable
        return state.outerSessionId == before.outerSessionId && state.revision == before.revision &&
            state.playable === video && state.currentSource === from && candidate === offered &&
            video.inheritedAudioIntent?.requireDecodedMain == true && video.mountIdentity != null &&
            !video.watchPartyVideoId.isNullOrBlank() && !video.isTorrent && !from.isTorrent && !candidate.isTorrent &&
            !candidate.isUsenet && !candidate.url.isNullOrBlank() && candidate.url != from.url &&
            from.addon.isNotBlank() && from.addon == candidate.addon && from.sourceInstallation != null &&
            from.sourceInstallation === candidate.sourceInstallation && current().singleOrNull() == candidate
    }
}

internal fun PlayerSourceSwitchState.admitsAutomaticSource(candidate: StreamSource): Boolean =
    admitsAutomaticSource(candidate, null)

internal fun PlayerSourceSwitchState.admitsAutomaticSource(candidate: StreamSource, verified: VerifiedEpisodeCopy?): Boolean {
    val current = currentSource ?: return false
    if (playable.serverAccessEnded()) return false
    val admitted = verified?.permits(this, candidate) ?: current.sameAutomaticRelease(candidate)
    if (!admitted) return false
    val preference = SeriesSourceSticky.Preference(
        current.addon, current.bingeGroup, playable.bingeQualityFloor ?: StreamRanking.knownResolution(current),
    )
    return StreamRanking.admitsBingeSource(candidate, preference, keepInstantSource = !playable.isTorrent)
}

/**
 * Accept only the result for the pending row. Success advances the session key; failure deliberately keeps
 * the current [Playable], source, and revision so playback continues on the old engine.
 */
internal fun completePlayerSourceSwitch(
    state: PlayerSourceSwitchState,
    pending: PendingPlayerSourceSwitch,
    result: Result<PlayerSourceSwitchResolution>,
    latestPositionMs: Long,
): PlayerSourceSwitchCompletion {
    if (
        pending.authority.outerSessionId != state.outerSessionId ||
        state.pendingSwitch != pending || state.playable.privateSession != null ||
        result.getOrNull()?.playable?.privateSession != null
    ) {
        result.getOrNull()?.discard()
        return PlayerSourceSwitchCompletion(state, requestAccepted = false)
    }
    return result.fold(
        onSuccess = { resolution ->
            val bound = resolution.resolvedSource ?: pending.source
            val incompatible = bound != pending.source && (bound.sourceInstallation == null ||
                bound.sourceInstallation !== pending.source.sourceInstallation || bound.nativePlaybackToken.isNullOrBlank() ||
                bound.copy(nativePlaybackToken = pending.source.nativePlaybackToken) != pending.source) ||
                pending.automatic && ((!state.playable.isTorrent && resolution.playable.isTorrent) ||
                    !state.admitsAutomaticSource(bound, pending.verified))
            if (resolution.playable.url.isBlank() || incompatible) {
                resolution.discard()
                PlayerSourceSwitchCompletion(
                    state.copy(pendingSwitch = null, errorMessage = ""),
                    requestAccepted = true,
                )
            } else {
                val opening = resolution.playable.episodeRetryStart(state.playable,
                    state.retryPosition(latestPositionMs), state.episodeResume?.pending == true)
                val guest = state.episodeResume?.takeIf { it.followingOnly }?.protectedPositionMs?.let {
                    resolution.playable.sameEpisodePosition(state.playable, it)
                }?.takeIf { it > 0L }
                resolution.automaticSelection = pending.automatic
                val replacement = resolution.playable
                    .atSourceSwitchPosition(latestPositionMs, state.playable)
                    .copy(
                        userForcedSource = !pending.automatic,
                        bingeQualityFloor = if (pending.automatic) {
                            resolution.playable.bingeQualityFloor ?: state.playable.bingeQualityFloor
                        } else null,
                        bingeMeasuredHeight = if (pending.automatic) {
                            resolution.playable.bingeMeasuredHeight ?: state.playable.bingeMeasuredHeight
                        } else null,
                    )
                val floor = state.episodeResume?.takeUnless { it.followingOnly }?.protectedPositionMs
                val protectedEpisode = floor?.takeIf {
                    opening == null && it > 5_000L && state.playable.playbackContext?.type == "series"
                }?.let { replacement.sameEpisodePosition(state.playable, it) }
                val mounted = when {
                    opening != null -> replacement.copy(startPositionMs = opening)
                    protectedEpisode != null -> replacement.copy(startPositionMs = protectedEpisode)
                    state.episodeResume?.protecting == true ->
                        replacement.atSourceSwitchPosition(state.retryPosition(latestPositionMs), state.playable)
                    else -> replacement
                }
                // The decoder is already seeking for Continue Watching. Keep its
                // original floor on the same timeline without issuing another seek.
                val openingGuard = when {
                    opening != null -> opening.takeIf { it > 0L }?.let(::ManualEpisodeResume)
                    state.episodeResume?.followingOnly == true -> guest?.let { ManualEpisodeResume.protectOnly(it) }
                    protectedEpisode != null -> mounted.openingResumeProtection()
                    else -> null
                }
                PlayerSourceSwitchCompletion(
                    state = state.copy(
                        playable = mounted,
                        episodeResume = openingGuard,
                        currentSource = bound,
                        revision = state.revision + 1L,
                        pendingSwitch = null,
                        errorMessage = null,
                        failedEpisode = null,
                        failedEpisodeWasPick = false,
                    ),
                    requestAccepted = true,
                    resolution = resolution,
                )
            }
        },
        onFailure = { error ->
            PlayerSourceSwitchCompletion(
                state.copy(
                    pendingSwitch = null,
                    errorMessage = error.message.orEmpty(),
                ),
                requestAccepted = true,
            )
        },
    )
}

/** Commit an exact-token success, or retain the outgoing session if the producing ViewModel is stale. */
internal fun applyPlayerSourceSwitchCompletion(
    currentState: PlayerSourceSwitchState,
    pending: PendingPlayerSourceSwitch,
    completion: PlayerSourceSwitchCompletion,
    publishAccepted: (PlayerSourceSwitchState, acknowledgePublished: () -> Unit) -> Unit = { _, acknowledge -> acknowledge() },
    hostAuthorityIsCurrent: () -> Boolean,
): PlayerSourceSwitchState {
    if (
        !completion.requestAccepted ||
        currentState.outerSessionId != pending.authority.outerSessionId ||
        currentState.pendingSwitch != pending ||
        !hostAuthorityIsCurrent()
    ) {
        completion.resolution?.discard()
        return currentState
    }
    val resolution = completion.resolution ?: return completion.state
    val maySwitch = { hostAuthorityIsCurrent() && (!pending.automatic || !currentState.playable.serverAccessEnded()) }
    if (resolution.commitIfCurrent(maySwitch) { publishAccepted(completion.state, it) }) return completion.state
    return currentState.copy(pendingSwitch = null, errorMessage = "")
}

/** A failed selection check is distinct from an obsolete player, owner, route, provider or tap.
 * Only the producer can supply a fresh lookup. Never replay a gesture or publish an interim failure. */
private suspend fun PlayerSourceSwitchCoordinator.resolveCurrentSelection(
    authority: PlayerSourceSwitchAuthority,
    resolve: suspend () -> Result<PlayerSourceSwitchResolution>,
    applyResult: (result: Result<PlayerSourceSwitchResolution>, shouldPublishFailure: () -> Boolean) -> Unit,
) {
    val context = currentCoroutineContext()
    var lookup = resolve
    repeat(2) { attempt ->
        context.ensureActive()
        if (!isCurrent(authority)) return
        val result = try {
            lookup()
        } catch (cancelled: CancellationException) {
            context.ensureActive()
            Result.failure(IllegalStateException("Choose another source to continue."))
        } catch (error: Throwable) {
            Result.failure(error)
        }
        var retry: (suspend () -> Result<PlayerSourceSwitchResolution>)? = null
        try {
            // A provider can swallow cancellation. Even then the returned lease is resolver-owned.
            context.ensureActive()
            finishAttempt(authority) {
                context.ensureActive()
                applyResult(result) {
                    if (attempt == 0 && context.isActive && isCurrent(authority)) {
                        retry = result.getOrNull()?.takeSelectionRefresh()
                    }
                    retry == null
                }
                retry == null
            }
        } finally {
            result.getOrNull()?.discard()
        }
        lookup = retry ?: return
    }
}

/**
 * Production host path for one resolver job. A resolver may ignore coroutine cancellation; only the stable
 * coordinator can accept its result, commit the producing ViewModel, and publish the replacement state.
 * [publishState] acknowledges immediately after host assignment, before invoking external callbacks.
 */
internal suspend fun resolveAndApplyPlayerSourceSwitch(
    coordinator: PlayerSourceSwitchCoordinator,
    pending: PendingPlayerSourceSwitch,
    resolver: suspend (StreamSource) -> Result<PlayerSourceSwitchResolution>,
    currentState: () -> PlayerSourceSwitchState,
    latestPositionMs: () -> Long,
    publishState: (PlayerSourceSwitchState, acknowledgePublished: () -> Unit) -> Unit,
) {
    val resolutionContext = currentCoroutineContext()
    val state = currentState()
    if (state.playable.privateSession != null) return
    coordinator.resolveCurrentSelection(pending.authority, resolve = {
        val binge = pending.automatic
        if (binge && !state.admitsAutomaticSource(pending.source, pending.verified)) {
            Result.failure(IllegalStateException("Choose another source to continue."))
        } else {
            withBingeTransport(binge && !state.playable.isTorrent) { resolver(pending.source) }
        }
    }) { result, shouldPublishFailure ->
        val liveState = currentState()
        val completion = completePlayerSourceSwitch(
            state = liveState,
            pending = pending,
            result = result,
            latestPositionMs = latestPositionMs(),
        )
        var published = false
        val accepted = applyPlayerSourceSwitchCompletion(
            currentState = liveState,
            pending = pending,
            completion = completion,
            publishAccepted = { replacement, acknowledge ->
                publishState(replacement) {
                    acknowledge()
                    published = true
                }
            },
            hostAuthorityIsCurrent = { resolutionContext.isActive && coordinator.isCurrent(pending.authority) },
        )
        if (!published && coordinator.isCurrent(pending.authority) && shouldPublishFailure()) publishState(accepted) {}
    }
}

/**
 * Production host path for one episode-switch resolver job. Mirrors [resolveAndApplyPlayerSourceSwitch]:
 * only the stable coordinator can accept the result, commit the producing ViewModel, and publish the
 * replacement state, so a resolver that ignores cancellation still cannot mutate a superseded session.
 */
internal suspend fun resolveAndApplyPlayerEpisodeSwitch(
    coordinator: PlayerSourceSwitchCoordinator,
    pending: PendingPlayerEpisodeSwitch,
    resolver: suspend (Episode) -> Result<PlayerSourceSwitchResolution>,
    currentState: () -> PlayerSourceSwitchState,
    followingHost: () -> Boolean = { false },
    publishState: (PlayerSourceSwitchState, acknowledgePublished: () -> Unit) -> Unit,
) {
    val resolutionContext = currentCoroutineContext()
    val state = currentState()
    if (state.playable.privateSession != null) return
    coordinator.resolveCurrentSelection(pending.authority, resolve = {
        if (state.playable.serverAccessEnded()) {
            Result.failure(IllegalStateException("Choose another source to continue."))
        } else resolver(pending.episode)
    }) { result, shouldPublishFailure ->
        val liveState = currentState()
        val completion = completePlayerEpisodeSwitch(liveState, pending, result, followingHost())
        var published = false
        val accepted = applyPlayerEpisodeSwitchCompletion(
            currentState = liveState,
            pending = pending,
            completion = completion,
            publishAccepted = { replacement, acknowledge ->
                publishState(replacement) {
                    acknowledge()
                    published = true
                }
            },
            hostAuthorityIsCurrent = { resolutionContext.isActive && coordinator.isCurrent(pending.authority) },
        )
        if (!published && coordinator.isCurrent(pending.authority) && shouldPublishFailure()) publishState(accepted) {}
    }
}

/** A source retry can re-arm an unfinished jump only on the same owner's exact episode and cut.
 * Null leaves the normal retry policy in charge. Zero discards an incompatible opening clock. */
internal fun Playable.episodeRetryStart(outgoing: Playable, requestedMs: Long, pending: Boolean): Long? {
    if (!pending) return null
    if (requestedMs != outgoing.startPositionMs) return 0L
    return sameEpisodePosition(outgoing, requestedMs)
}

private fun Playable.sameEpisodePosition(outgoing: Playable, requestedMs: Long): Long {
    val from = outgoing.playbackContext ?: return 0L
    val to = playbackContext ?: return 0L
    val server = playbackLease as? MediaServerPlayback
    if (server != null && server.editionHandle.isNullOrBlank()) return 0L
    if (requestedMs <= 5_000L || isTrailer || isLive ||
        privateSession != null || outgoing.privateSession != null || from.owner.profileId.isBlank() ||
        to.owner != from.owner || from.nativeSessionRevision == null || to.nativeSessionRevision != from.nativeSessionRevision ||
        from.type != "series" || to.type != from.type || from.contentId.isBlank() || to.contentId != from.contentId ||
        from.videoId.isBlank() || to.videoId != from.videoId || watchPartyVideoId != to.videoId ||
        outgoing.watchPartyVideoId != from.videoId || to.season != from.season || to.episode != from.episode) return 0L
    return atSourceSwitchPosition(requestedMs, outgoing).startPositionMs
}

/** Preserve the live offset within an edition. A different cut may have a different timeline. */
internal fun Playable.atSourceSwitchPosition(positionMs: Long, outgoing: Playable? = null): Playable {
    val from = outgoing?.playbackLease as? MediaServerPlayback
    val to = playbackLease as? MediaServerPlayback
    val sameTimeline = (from == null && to == null) ||
        (from?.editionHandle != null && from.editionHandle == to?.editionHandle)
    return copy(startPositionMs = if (sameTimeline) positionMs.coerceAtLeast(0L) else 0L)
}
