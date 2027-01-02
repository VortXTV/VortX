package com.vortx.android.home

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.iptv.LiveLockRules
import com.vortx.android.model.Catalog
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SourceRequestFence
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.time.Instant
import java.util.concurrent.atomic.AtomicInteger

internal const val CONTINUE_WATCHING_SOURCE_KEY = "vortx.home.continueWatching.source"
internal const val CONTINUE_WATCHING_WINDOW_KEY = "vortx.home.continueWatching.window"

enum class ContinueWatchingSource(val raw: String, val label: String) {
    LOCAL("local", "VortX"), TRAKT("trakt", "Trakt"), SIMKL("simkl", "SIMKL"), UNKNOWN("unknown", "Unavailable");
    companion object {
        fun fromRaw(raw: String?): ContinueWatchingSource = if (raw == null) LOCAL else entries.firstOrNull { it.raw == raw } ?: UNKNOWN
    }
}

enum class ContinueWatchingWindow(val raw: String, val label: String, val cap: Int?) {
    LAST_90_DAYS("last90Days", "Last 90 days", null), ITEMS_20("20", "20 items", 20),
    ITEMS_40("40", "40 items", 40), ITEMS_60("60", "60 items", 60),
    ITEMS_80("80", "80 items", 80), ITEMS_100("100", "100 items", 100);
    companion object { fun fromRaw(raw: String?) = entries.firstOrNull { it.raw == raw } ?: ITEMS_20 }
}

internal data class ContinueWatchingSelection(
    val source: ContinueWatchingSource = ContinueWatchingSource.LOCAL,
    val window: ContinueWatchingWindow = ContinueWatchingWindow.ITEMS_20,
    val revision: Long = 0,
)

/** Writers retire captured capabilities before SharedPreferences can defer its main-thread callback. */
internal object ContinueWatchingSelectionRevision {
    private val value = java.util.concurrent.atomic.AtomicLong(0)
    fun current(): Long = value.get()
    fun changed(): Long = value.incrementAndGet()
}

/** Flat keys are only the active profile projection; capture puts every edit in the portable roster. */
internal class ContinueWatchingPreferences(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
    private val _state = MutableStateFlow(read())
    val state = _state.asStateFlow()
    private val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == CONTINUE_WATCHING_SOURCE_KEY || key == CONTINUE_WATCHING_WINDOW_KEY) {
            ContinueWatchingSelectionRevision.changed()
            _state.value = read()
        }
    }
    init { prefs.registerOnSharedPreferenceChangeListener(listener) }
    private fun read() = ContinueWatchingSelection(
        ContinueWatchingSource.fromRaw(prefs.getString(CONTINUE_WATCHING_SOURCE_KEY, null)),
        ContinueWatchingWindow.fromRaw(prefs.getString(CONTINUE_WATCHING_WINDOW_KEY, null)), ContinueWatchingSelectionRevision.current(),
    )
    fun current(): ContinueWatchingSelection = read()
    fun close() = prefs.unregisterOnSharedPreferenceChangeListener(listener)
}

internal data class ContinueWatchingPermit(
    val owner: ContinueWatchingOwner,
    val profileId: String,
    val accountId: String,
    val selection: ContinueWatchingSelection,
    val sessionEpoch: Long?,
)

/** Home and foreground events share one read until the viewer or selection changes. Main thread only. */
internal class ContinueWatchingRefreshJob {
    private var job: Job? = null
    var permit: ContinueWatchingPermit? = null
        private set

    fun start(scope: CoroutineScope, next: ContinueWatchingPermit, renderedOwner: ContinueWatchingOwner?, read: suspend () -> Unit) {
        if (next.owner != renderedOwner) {
            clear()
            return
        }
        if (permit == next && job?.isActive == true) return
        job?.cancel()
        permit = next
        val request = scope.launch(start = CoroutineStart.LAZY) { read() }
        job = request
        request.start()
    }

    fun clear() {
        job?.cancel()
        job = null
        permit = null
    }
}

/** Process-only capability. Never serialized; its immutable capture cannot adopt a newer route owner. */
class ContinueWatchingAdmission internal constructor(
    internal val downloadedResumeOwner: PlaybackOwnerToken? = null,
    internal val renderedDownloadId: String? = null,
    internal val peerTarget: com.vortx.android.downloads.PeerReselection? = null,
    internal val sourceChoice: MetaItem? = null,
    private val acceptsPosition: () -> Boolean = { true },
    internal val localViewer: (() -> Boolean)? = null,
    private val localPosition: (() -> MetaItem?)? = null,
    internal val localPress: ContinueWatchingPress? = null,
    private val acceptsCapture: () -> Boolean,
) {
    internal fun canStart(): Boolean = isCurrent() && runCatching {
        acceptsPosition() && (localPosition == null || localPosition.invoke() != null)
    }.getOrDefault(false)

    // A rendered card must still be present at Select. Only this new, visit-local grant
    // can outlive a progress publication that removes it or moves the rail to another episode.
    internal fun capturePress(item: MetaItem): MetaItem? {
        val viewer = localViewer ?: return null
        val owner = downloadedResumeOwner ?: return null
        if (localPress != null || renderedDownloadId != null || peerTarget != null || sourceChoice != null ||
            !canStart()) return null
        val position = positionFor(item)?.takeIf { it.validContinueWatchingPosition() } ?: return null
        val grant = ContinueWatchingAdmission(owner, localViewer = viewer, localPress = ContinueWatchingPress(),
            localPosition = { position },
            acceptsCapture = viewer)
        return item.copy(continueWatchingAdmission = grant).takeIf { canStart() && grant.canStart() }
    }

    // Only read progress from the original rail. Never replace the tapped card or its authority.
    internal fun positionFor(item: MetaItem): MetaItem? {
        if (item.continueWatchingAdmission !== this) return null
        val read = localPosition ?: return item.takeIf { canStart() }
        if (!isCurrent()) return null
        return runCatching(read).getOrNull()?.takeIf { it.matchesContinueWatchingTarget(item) }
    }

    fun isCurrent(): Boolean = downloadedResumeOwner?.let(PlaybackOwnerEpoch::isCurrent) != false &&
        runCatching(acceptsCapture).getOrDefault(false)
}

/** Re-evaluate the original Up Next walk against each fresh inventory, even after a
 * settings change replaces the detail model. Later progress cannot skip the chosen episode. */
internal class ContinueWatchingPress {
    private val initial = java.util.concurrent.atomic.AtomicReference<Set<String>?>()
    private val successor = java.util.concurrent.atomic.AtomicReference<Episode?>()

    fun acceptsSuccessor(episode: Episode): Boolean {
        if (successor.compareAndSet(null, episode)) return true
        val first = checkNotNull(successor.get())
        return first.id == episode.id && first.season == episode.season && first.episode == episode.episode
    }

    fun watchedForUpNext(origin: String, watched: Set<String>): Set<String> {
        initial.get()?.let { return it }
        val atPress = watched + origin
        return if (initial.compareAndSet(null, atPress)) atPress else checkNotNull(initial.get())
    }
}

/** An unpressed card is usable only while its exact target is still on the rail. */
internal fun localContinueWatchingAdmission(
    epoch: PlaybackOwnerToken,
    item: MetaItem,
    row: () -> MetaItem?,
    viewer: () -> Boolean,
    renderedDownloadId: String? = null,
    tap: () -> Boolean = { true },
): ContinueWatchingAdmission {
    val revision = ContinueWatchingSelectionRevision.current()
    fun current() = row()?.takeIf { it.matchesContinueWatchingTarget(item) }
    return ContinueWatchingAdmission(epoch, renderedDownloadId,
        localPosition = { current()?.takeIf { it.validContinueWatchingPosition() } },
        localViewer = { revision == ContinueWatchingSelectionRevision.current() && viewer() &&
            revision == ContinueWatchingSelectionRevision.current() }) {
        viewer() && tap() && current() != null
    }
}

internal class ContinueWatchingEpisode(private val titleId: String, private val target: Episode) {
    @Volatile private var checked: MetaDetail? = null

    fun accepts(detail: MetaDetail?): Boolean {
        if (detail == null || detail.id != titleId || detail.type != com.vortx.android.model.MediaType.SERIES) return false
        if (checked === detail) return true
        val row = detail.videos.singleOrNull { it.id == target.id } ?: return false
        if (row.season != target.season || row.episode != target.episode ||
            row.hasExplicitSeason != target.hasExplicitSeason || row.hasExplicitEpisode != target.hasExplicitEpisode) return false
        checked = detail
        return true
    }
}

/** A protected catalogue may contain thousands of episodes. Reuse only a positive check for
 * the exact immutable policy and detail. Always obtain the current policy from the repository. */
internal class ContinueWatchingVisibility(private val card: MetaItem, private val policy: () -> LiveLockRules) {
    @Volatile private var approved: Pair<LiveLockRules, MetaDetail>? = null

    fun allows(detail: MetaDetail): Boolean {
        val rules = policy()
        if (!rules.protected) return true
        approved?.let { if (it.first === rules && it.second === detail) return true }
        if (!rules.allowsGeneral(card) || !rules.allowsGeneral(detail) || policy() !== rules) return false
        approved = rules to detail
        return true
    }
}

/** One local player can hand off to its explicit episode picker and back. Each change retires
 * the previous admission, including callbacks already suspended in a provider operation. */
internal class ContinueWatchingMount(
    private val opening: ContinueWatchingAdmission?,
    private val profileAccess: () -> Any? = { ProfileStore.sharedOrNull()?.preparedPlaybackAccess },
) {
    private inner class Lease(
        val profile: Any,
        val allowed: () -> Boolean,
        val request: SourceRequestFence.Token? = null,
        val selected: (SourceRequestFence.Token) -> Boolean = { false },
    ) {
        val grant = ContinueWatchingAdmission(acceptsPosition = { false }) {
            mounted.get() === this && (request == null || selected(request)) && allowed() &&
                (request == null || selected(request)) && mounted.get() === this
        }
    }

    private val mounted = java.util.concurrent.atomic.AtomicReference<Lease?>()
    val current get() = mounted.get()?.grant ?: opening
    val picker get() = mounted.get()?.takeIf { it.request != null }?.grant

    fun accept(item: MetaItem, profile: Any, safe: () -> Boolean) {
        val card = opening ?: return
        val viewer = card.localViewer ?: return
        val epoch = card.downloadedResumeOwner ?: return
        if (item.continueWatchingAdmission !== card || card.renderedDownloadId != null ||
            card.sourceChoice != null || card.peerTarget != null || profileAccess() !== profile || !card.canStart()) return
        val previous = mounted.get()
        if (previous?.grant?.isCurrent() == true) return
        mounted.compareAndSet(previous, Lease(profile, allowed = {
            PlaybackOwnerEpoch.isCurrent(epoch) && profileAccess() === profile && safe() && viewer() &&
                profileAccess() === profile && PlaybackOwnerEpoch.isCurrent(epoch)
        }))
    }

    fun chooseEpisode(request: SourceRequestFence.Token, selected: (SourceRequestFence.Token) -> Boolean) {
        val player = mounted.get() ?: return
        if (player.request != null || request.targetId.isNullOrBlank() || !player.grant.isCurrent() || !selected(request)) return
        mounted.compareAndSet(player, Lease(player.profile, player.allowed, request, selected))
    }

    // Refresh and audio re-ranking allocate a new request even for the same episode. Never
    // transfer a tap or an outstanding resolver, just permission to display and pick fresh rows.
    fun captureRefresh(): ((SourceRequestFence.Token) -> Unit)? {
        val prior = mounted.get() ?: return null
        val request = prior.request ?: return null
        if (!prior.grant.isCurrent()) return null
        return { next ->
            if (next.generation == request.generation + 1 && next.profileId == request.profileId &&
                next.targetId == request.targetId && mounted.get() === prior &&
                prior.selected(next) && prior.allowed()) {
                mounted.compareAndSet(prior, Lease(prior.profile, prior.allowed, next, prior.selected))
            }
        }
    }

    fun acceptPick(request: SourceRequestFence.Token?, profile: Any) {
        val pick = mounted.get() ?: return
        if (request == null || pick.request !== request || profile !== pick.profile || !pick.grant.isCurrent()) return
        mounted.compareAndSet(pick, Lease(profile, pick.allowed))
    }

    fun clear() { mounted.set(null) }

    fun captureExit(): () -> Unit {
        val expected = mounted.get()
        return { mounted.compareAndSet(expected, null) }
    }
}

internal fun MetaItem.validContinueWatchingPosition(): Boolean =
    progress?.let { it !in 0f..<1f } != true &&
        resumeSeconds?.let { !it.isFinite() || it < 0 || it * 1000 >= Long.MAX_VALUE } != true &&
        (preferredEpisode?.upNext != true || (resumeSeconds ?: 0.0) == 0.0)

internal fun MetaItem.currentContinueWatchingPosition(): MetaItem? {
    val admission = continueWatchingAdmission ?: return this
    return admission.positionFor(this)
}

internal fun MetaItem.matchesContinueWatchingTarget(other: MetaItem): Boolean =
    id == other.id && type == other.type && preferredEpisode == other.preferredEpisode &&
        watched == other.watched && continueWatchingUnavailableMessage == other.continueWatchingUnavailableMessage

/** Both local and remote published cards carry their immutable, process-only route authority. */
internal fun continueWatchingItemWithAdmission(item: MetaItem, token: String?, admission: ContinueWatchingAdmission?): MetaItem =
    item.copy(continueWatchingPermit = token, continueWatchingAdmission = admission)

internal suspend fun <T> continueWatchingAdmittedResult(admission: ContinueWatchingAdmission?,
    discard: (T) -> Unit = {}, resolve: suspend () -> Result<T>): Result<T> {
    if (admission?.isCurrent() == false) return Result.failure(IllegalStateException("Continue Watching request expired"))
    val result = resolve()
    if (admission?.isCurrent() == false) {
        result.getOrNull()?.let(discard)
        return Result.failure(IllegalStateException("Continue Watching request expired"))
    }
    return result
}

internal fun saveableContinueWatchingEpisode(hint: com.vortx.android.model.PreferredEpisode?, admission: ContinueWatchingAdmission?): com.vortx.android.model.PreferredEpisode? =
    hint.takeIf { admission == null }

internal suspend fun continueWatchingFocusDwell(admission: ContinueWatchingAdmission, dwell: suspend () -> Unit): Boolean {
    if (!admission.isCurrent()) return false
    dwell()
    return admission.isCurrent()
}

internal fun continueWatchingPermitIsCurrent(captured: ContinueWatchingPermit?, current: ContinueWatchingPermit,
    renderedOwner: ContinueWatchingOwner?, capturedToken: String?, acceptedToken: String?): Boolean =
    captured != null && captured == current && capturedToken != null && capturedToken == acceptedToken &&
        (current.sessionEpoch != null || current.selection.source == ContinueWatchingSource.LOCAL) &&
        current.selection.source != ContinueWatchingSource.UNKNOWN &&
        continueWatchingOwnerIsKnown(current.owner, current.profileId) && renderedOwner == current.owner

internal fun continueWatchingHeroCatalogs(rows: List<Catalog>): List<Catalog> =
    rows.filterNot { isHomeWatchRail(it.id) && it.readOnly }

/** Generic metadata enrichment has no CW owner lease; use the captured CW presentation unchanged. */
internal fun continueWatchingMayUseGenericEnrichment(item: MetaItem): Boolean = item.continueWatchingPermit == null

internal fun continueWatchingOwnerIsKnown(owner: ContinueWatchingOwner, profileId: String): Boolean =
    owner.profileId == profileId && owner.accountSlot.isNotBlank() && owner.principal.isNotBlank() &&
        !owner.principal.contains("unavailable", ignoreCase = true) &&
        !owner.principal.contains("unknown", ignoreCase = true)

/** Unknown activity clocks survive capped views but cannot claim to be within the last 90 days. */
private fun continueWatchingIndices(items: List<MetaItem>, window: ContinueWatchingWindow, nowMillis: Long): List<Int> {
    val cap = window.cap
    val candidates = if (cap != null) items.indices else {
        val boundary = nowMillis - 90L * 24 * 60 * 60 * 1000
        items.indices.filter { items[it].continueWatchingActivityAtMillis?.let { at -> at in boundary..nowMillis } == true }
    }
    val ordered = candidates.sortedWith(compareByDescending<Int> { items[it].continueWatchingActivityAtMillis }
        .thenBy { items[it].type.id }.thenBy { items[it].id })
    return if (cap == null) ordered else ordered.take(cap)
}

internal fun boundContinueWatching(items: List<MetaItem>, window: ContinueWatchingWindow, nowMillis: Long): List<MetaItem> =
    continueWatchingIndices(items, window, nowMillis).map(items::get)

/** Keep the whole pause snapshot, but only spend network requests on visible titles. */
internal suspend fun <T> continueWatchingArtwork(
    seeds: List<T>, window: ContinueWatchingWindow, nowMillis: Long,
    fallback: (T) -> MetaItem, resolve: suspend (T) -> MetaItem,
): List<MetaItem> {
    val cards = Array(seeds.size) { fallback(seeds[it]) }
    val visible = continueWatchingIndices(cards.asList(), window, nowMillis)
    val next = AtomicInteger()
    coroutineScope {
        List(minOf(6, visible.size)) {
            async {
                while (true) {
                    ensureActive()
                    val index = visible.getOrNull(next.getAndIncrement()) ?: break
                    cards[index] = resolve(seeds[index])
                }
            }
        }.awaitAll()
    }
    return cards.asList()
}

internal fun parseContinueWatchingActivity(raw: String?): Long? = raw?.let {
    runCatching { Instant.parse(it).toEpochMilli() }.getOrNull()
}

/** Union aliases transitively before choosing a winner, including rows bridging IMDB and TMDB ids. */
internal fun <T> dedupeContinueWatchingSeeds(seeds: List<T>, aliases: (T) -> Set<String>, comparator: Comparator<T>): List<T> {
    val owners = HashMap<String, Int>()
    val parent = IntArray(seeds.size) { it }
    val winner = IntArray(seeds.size) { it }
    fun root(start: Int): Int {
        var i = start
        while (parent[i] != i) {
            parent[i] = parent[parent[i]]
            i = parent[i]
        }
        return i
    }
    fun join(first: Int, other: Int) {
        parent[other] = first
        if (comparator.compare(seeds[winner[other]], seeds[winner[first]]) < 0) winner[first] = winner[other]
    }
    seeds.forEachIndexed { index, seed ->
        val matches = aliases(seed).mapNotNullTo(mutableSetOf()) { key ->
            owners.putIfAbsent(key, index)?.let(::root)
        }
        val first = matches.minOrNull() ?: return@forEachIndexed
        // Preserve the original stable tie order: first group, bridge, then later groups.
        join(first, index)
        if (matches.size > 1) matches.sorted().drop(1).forEach { join(first, it) }
    }
    return seeds.indices.filter { parent[it] == it }.map { seeds[winner[it]] }.sortedWith(comparator)
}

/** Exactly one primary row; selecting a disconnected remote never publishes local progress as that service. */
internal fun withSelectedContinueWatchingRail(
    rows: List<Catalog>, selection: ContinueWatchingSelection, remoteItems: List<MetaItem>,
    status: String?, nowMillis: Long,
): List<Catalog> {
    val local = rows.firstOrNull { it.id == HomeRail.CONTINUE_CATALOG_ID }
    val base = rows.filterNot { it.id == HomeRail.CONTINUE_CATALOG_ID || it.id == TRAKT_CONTINUE_WATCHING_CATALOG_ID }
    val items = boundContinueWatching(if (selection.source == ContinueWatchingSource.LOCAL) local?.items.orEmpty() else remoteItems,
        selection.window, nowMillis)
    if (selection.source == ContinueWatchingSource.LOCAL && items.isEmpty()) return base
    return listOf(Catalog(HomeRail.CONTINUE_CATALOG_ID,
        if (selection.source == ContinueWatchingSource.LOCAL) "Continue Watching" else "Continue Watching from ${selection.source.label}",
        items, readOnly = selection.source != ContinueWatchingSource.LOCAL, statusMessage = status)) + base
}
