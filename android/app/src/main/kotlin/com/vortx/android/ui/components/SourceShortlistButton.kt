package com.vortx.android.ui.components

import android.os.SystemClock
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.debrid.TorrentCacheOrder
import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.engine.StreamRanking
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.model.MediaType
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.captionFile
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.SHORTLIST_TIER_LIMIT
import com.vortx.android.sources.SHORTLIST_WAIT_MS
import com.vortx.android.sources.ShortlistOrder
import com.vortx.android.sources.ShortlistPick
import com.vortx.android.sources.ShortlistRow
import com.vortx.android.sources.ShortlistSettings
import com.vortx.android.sources.ShortlistStep
import com.vortx.android.sources.ShortlistStore
import com.vortx.android.sources.ShortlistTier
import com.vortx.android.sources.SourcePressKey
import com.vortx.android.sources.SourceShortlistIndex
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sources.exactShortlistFile
import com.vortx.android.sources.shortlistCaps
import com.vortx.android.sources.shortlistStep
import com.vortx.android.ui.badges.BadgeButton
import com.vortx.android.ui.badges.BadgePanel
import com.vortx.android.ui.badges.LocalBadgeArt
import com.vortx.android.ui.badges.SourceFactBadges
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import java.text.NumberFormat
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

internal class ShortlistProfile(
    val viewer: TrackViewer,
    private val store: ShortlistStore,
    val current: () -> Boolean,
) {
    var settings by mutableStateOf(store.read())
        private set

    fun save(next: ShortlistSettings): Boolean {
        val saved = store.write(settings, next)
        settings = store.read()
        return saved
    }
}

@Composable
internal fun rememberShortlistProfile(model: DetailViewModel?, tracks: PlayedTracks?): ShortlistProfile? {
    if (model == null || model.choosingDownloadSource || model.routeType !in listOf(MediaType.MOVIE, MediaType.SERIES)) return null
    val viewer = tracks?.viewer ?: return null
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val manager = app.syncManager ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val roster = profiles.pickerRoster.collectAsStateWithLifecycle().value ?: return null
    val paused by manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle()
    if (paused || !tracks.current()) return null
    return remember(model, roster, viewer, manager) {
        val current = {
            viewer.retainedBy(TrackViewer.current(app)) && app.isPickerRosterCurrent(manager, roster) &&
                !manager.pickerFileRecoveryPaused.value && profiles.pickerRoster.value === roster
        }
        if (current()) ShortlistProfile(viewer, ShortlistStore(captionFile(app), roster.account.id,
            viewer.profileId, current), current) else null
    }
}

@Composable
private fun rateLabel(rate: Double): String {
    val digits = if (rate < 0.01) stringResource(R.string.shortlist_less_than) else
        remember(rate, LocalConfiguration.current) {
            NumberFormat.getNumberInstance().apply { maximumFractionDigits = 2 }.format(rate)
        }
    return stringResource(R.string.shortlist_estimated, digits)
}

@Composable
internal fun withShortlistCost(row: StreamSource, explanation: String): String {
    if (!row.isMediaServer) return explanation
    val rate = remember(SourcePressKey(row)) { row.exactShortlistFile()?.gbPerHour } ?: return explanation
    return listOf(explanation, rateLabel(rate)).filter { it.isNotBlank() }.joinToString(" · ")
}

@Composable
internal fun SourceShortlistButton(
    model: DetailViewModel,
    profile: ShortlistProfile,
    tracks: PlayedTracks,
    guide: SourceGuidePresentation,
    groups: List<StreamGroup>,
    best: StreamSource?,
    revision: Long,
    tv: Boolean,
    resolving: Boolean,
    onManual: () -> Boolean,
    onPlay: (ShortlistPick) -> Unit,
) {
    val generation = model.torrentRouteGeneration
    var opened by remember(profile, generation, revision, resolving) { mutableStateOf<Long?>(null) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val action = remember(profile, generation, revision) { Any() }
    val liveAction by rememberUpdatedState(action)
    val first = remember { FocusRequester() }
    var restore by remember { mutableStateOf(false) }
    fun close() { opened = null; restore = true }
    fun open() {
        if (liveAction !== action || !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) ||
            !profile.current() || !tracks.current() || !onManual() || !model.openShortlist(profile.viewer, generation)) return
        opened = SystemClock.elapsedRealtime()
    }
    val button = stringResource(R.string.shortlist_title)
    val enabled = profile.settings.tiers.isNotEmpty()
    if (tv) TvFilterChip(button, enabled, ::open, Modifier.focusRequester(first), enabled = !resolving)
    else Chip(button, enabled, ::open, Modifier.focusRequester(first), enabled = !resolving)
    if (restore) LaunchedEffect(Unit) {
        restore = false
        try { first.requestFocus() } catch (_: IllegalStateException) { /* A removed source list has no focus target. */ }
    }
    val started = opened ?: return
    LifecycleEventEffect(Lifecycle.Event.ON_STOP) { opened = null }
    val completed by model.shortlistComplete.collectAsStateWithLifecycle()
    val manualOnly by model.manualMovieRowsOnly.collectAsStateWithLifecycle()
    val detail by model.meta.collectAsStateWithLifecycle()
    val cache by model.cacheEvidence.collectAsStateWithLifecycle()
    val accountOrder by TorrentCacheOrder.changes.collectAsStateWithLifecycle()
    val boundary by MediaServerRepository.configurationBoundary.collectAsStateWithLifecycle()
    val prefs = model.manualSourcePreferences()
    // The modal alone owns the index. A late publication gets a new slot, without resetting the deadline.
    val admission = remember(profile, tracks, guide, generation, revision, manualOnly, detail, boundary, cache,
        accountOrder, prefs.cacheTag,
        SourceFilterRows(groups), best?.let(::SourcePressKey)) {
        model.shortlistAdmission(profile.viewer, revision) { profile.current() && tracks.current() }
    }
    var index by remember(admission) { mutableStateOf<SourceShortlistIndex?>(null) }
    var error by remember(admission) { mutableStateOf(false) }
    val latest by rememberUpdatedState(admission)
    LaunchedEffect(admission) {
        if (admission == null || guide.checking) return@LaunchedEffect
        try {
            val next = withContext(Dispatchers.Default) {
                SourceShortlistIndex(groups, best, prefs, revision, tracks.snapshot,
                    admission.confirmed, { !guide.permitsShortlist(it) || admission.blocked(it) },
                    admission.episode) { ensureActive() }
            }
            ensureActive()
            if (admission.current()) index = next else error = true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            error = true
        }
    }
    var expired by remember(started) { mutableStateOf(false) }
    LaunchedEffect(started) {
        delay((SHORTLIST_WAIT_MS - (SystemClock.elapsedRealtime() - started)).coerceAtLeast(0L))
        expired = true
    }
    ShortlistSheet(tv, profile, index, expired, completed?.generation == generation,
        error || admission == null, ::close) { row ->
        if (best == null || latest !== admission || admission == null || !admission.current() ||
            !lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) || opened != started ||
            !row.inPublication(groups) || !guide.permitsShortlist(row.source) || !profile.current()) return@ShortlistSheet false
        val pick = ShortlistPick(row, best) {
            admission.current() && !admission.blocked(row.source) &&
                (!row.source.isTorrent || admission.confirmed(row.source))
        }
        if (!pick.current()) return@ShortlistSheet false
        opened = null
        onPlay(pick)
        true
    }
}

@Composable
private fun Heading(label: String) {
    Text(label, Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle, color = VortXTheme.colors.textPrimary)
}

@Composable
private fun Hint(label: String, live: Boolean = false) {
    Text(label, if (live) Modifier.semantics { liveRegion = LiveRegionMode.Polite } else Modifier,
        style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
}

private enum class Page { PICKS, EDIT, FORMAT, CONFIRM }

@Composable
private fun ShortlistSheet(
    tv: Boolean, profile: ShortlistProfile, index: SourceShortlistIndex?, expired: Boolean, complete: Boolean,
    failed: Boolean, close: () -> Unit, play: (ShortlistRow) -> Boolean,
) {
    var page by remember { mutableStateOf(Page.PICKS) }
    var editing by remember { mutableStateOf(0) }
    var pending by remember { mutableStateOf<ShortlistRow?>(null) }
    var stale by remember { mutableStateOf(false) }
    var saveFailed by remember { mutableStateOf(false) }
    val settings = profile.settings
    var priority by remember(settings.tiers) { mutableStateOf(0) }
    val tier = settings.tiers.getOrNull(priority)
    val matches = remember(index, priority, settings.tiers, settings.order) { index?.matches(settings, priority).orEmpty() }
    fun back() {
        if (page == Page.PICKS) close() else { page = Page.PICKS; pending = null; stale = false }
    }
    fun save(value: ShortlistSettings) {
        saveFailed = !profile.save(value)
        if (!saveFailed) page = Page.PICKS
    }
    key(page) {
        BadgePanel(tv, ::back) { first ->
            BadgeButton(stringResource(if (page == Page.PICKS) R.string.shortlist_manual else R.string.shortlist_back),
                ::back, Modifier.focusRequester(first))
            if (saveFailed) Hint(stringResource(R.string.shortlist_saving_failed), true)
            when (page) {
                Page.EDIT -> TierEditor(index, settings, editing, ::save)
                Page.FORMAT -> FormatEditor(settings, matches.firstOrNull() ?: index?.rows?.firstOrNull(),
                    index?.preview, ::save)
                Page.CONFIRM -> {
                    Heading(stringResource(R.string.shortlist_confirm))
                    val row = pending
                    if (stale || row == null || row !in matches || failed) {
                        Hint(stringResource(R.string.shortlist_changed), true)
                    } else {
                        SourcePreview(row, settings)
                        BadgeButton(stringResource(R.string.shortlist_play), { stale = !play(row) })
                    }
                }
                Page.PICKS -> {
                    Heading(stringResource(R.string.shortlist_title))
                    Hint(stringResource(R.string.shortlist_help))
                    if (failed) Hint(stringResource(R.string.shortlist_changed), true)
                    else if (index == null && !expired) Hint(stringResource(R.string.shortlist_reviewing), true)
                    else if (tier == null && index?.rows.isNullOrEmpty()) Hint(stringResource(R.string.shortlist_empty), true)
                    else if (tier != null) {
                        Heading(tierLabel(priority, tier))
                        when (shortlistStep(matches.isNotEmpty(), complete, if (expired) SHORTLIST_WAIT_MS else 0L)) {
                            ShortlistStep.WAIT -> Hint(stringResource(R.string.shortlist_wait), true)
                            ShortlistStep.ASK -> {
                                if (priority < settings.tiers.lastIndex) {
                                    Hint(stringResource(R.string.shortlist_missing, priority + 1), true)
                                    val next = priority + 1
                                    BadgeButton(stringResource(R.string.shortlist_fallback, next + 1), { priority = next })
                                } else Hint(stringResource(R.string.shortlist_exhausted, priority + 1), true)
                                BadgeButton(stringResource(R.string.shortlist_manual), close)
                            }
                            ShortlistStep.OFFER -> matches.forEach { row ->
                                key(row) {
                                    SourcePreview(row, settings)
                                    BadgeButton(stringResource(R.string.shortlist_select, rowLabel(row)), {
                                        pending = row
                                        page = Page.CONFIRM
                                    })
                                }
                            }
                        }
                    }
                    if (priority > 0) BadgeButton(stringResource(R.string.shortlist_reset), { priority = 0 })
                    Heading(stringResource(R.string.shortlist_edit))
                    settings.tiers.forEachIndexed { i, item ->
                        BadgeButton(tierLabel(i, item), { editing = i; page = Page.EDIT }, chosen = priority == i)
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            if (i > 0) BadgeButton(stringResource(R.string.shortlist_move, i + 1), { save(settings.movedUp(i)) })
                            BadgeButton(stringResource(R.string.shortlist_remove, i + 1), { save(settings.removed(i)) })
                        }
                    }
                    if (settings.tiers.size < SHORTLIST_TIER_LIMIT && !index?.heights.isNullOrEmpty()) {
                        BadgeButton(stringResource(R.string.shortlist_add, settings.tiers.size + 1), {
                            editing = settings.tiers.size
                            page = Page.EDIT
                        })
                    }
                    if (settings.tiers.isNotEmpty()) {
                        Heading(stringResource(R.string.shortlist_sort))
                        Options(ShortlistOrder.entries, settings.order, { order ->
                            stringResource(when (order) {
                                ShortlistOrder.RANK -> R.string.shortlist_rank
                                ShortlistOrder.COST -> R.string.shortlist_cheapest
                                ShortlistOrder.SIZE -> R.string.shortlist_smallest
                            })
                        }) { save(settings.copy(order = it)) }
                        BadgeButton(stringResource(R.string.shortlist_off), { save(settings.copy(tiers = emptyList())) })
                    }
                    BadgeButton(stringResource(R.string.shortlist_format), { page = Page.FORMAT })
                    Hint(stringResource(R.string.shortlist_scope))
                    Hint(stringResource(R.string.shortlist_rate_help))
                }
            }
        }
    }
}

private fun resolution(height: Int) = if (height == 2160) "4K" else "${height}p"

@Composable
private fun tierLabel(index: Int, tier: ShortlistTier): String {
    val summary = listOfNotNull(resolution(tier.height), tier.codec, tier.range,
        if (tier.cached) stringResource(R.string.shortlist_cache_badge) else null,
        tier.audio?.let { stringResource(R.string.shortlist_audio) + " " + it.uppercase(Locale.ROOT) },
        tier.subtitles?.let { stringResource(R.string.shortlist_subtitles) + " " + it.uppercase(Locale.ROOT) },
        tier.maxGB?.let { stringResource(R.string.shortlist_maximum, it) }).joinToString(" · ")
    return stringResource(R.string.shortlist_available, index + 1, summary)
}

@Composable
private fun <T> Options(values: List<T>, current: T?, label: @Composable (T) -> String, select: (T) -> Unit) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        values.forEach { value -> BadgeButton(label(value), { select(value) }, chosen = current == value) }
    }
}

@Composable
private fun TierEditor(index: SourceShortlistIndex?, settings: ShortlistSettings, slot: Int, save: (ShortlistSettings) -> Unit) {
    val existing = settings.tiers.getOrNull(slot)
    val heights = index?.heights.orEmpty()
    var draft by remember(slot) { mutableStateOf(existing ?: ShortlistTier(
        heights.firstOrNull { ShortlistTier(it) !in settings.tiers } ?: heights.firstOrNull() ?: 0)) }
    Heading(stringResource(R.string.shortlist_resolution))
    if (heights.isEmpty()) {
        Hint(stringResource(R.string.shortlist_empty))
        return
    }
    Options(heights, draft.height, { resolution(it) }) { draft = ShortlistTier(it) }
    val offered = remember(index, draft.height) { index?.rows.orEmpty().filter { it.height == draft.height } }
    if (offered.isEmpty()) return
    @Composable
    fun choices(title: Int, values: List<String>, value: String?, edit: (String?) -> Unit) {
        if (values.isEmpty() && value == null) return
        Hint(stringResource(title))
        Options(listOf(null) + values, value,
            { it ?: stringResource(R.string.shortlist_any) }, edit)
    }
    val codecs = remember(offered) { offered.mapNotNull { it.codec }.distinct().sorted() }
    val ranges = remember(offered) { offered.flatMap { it.ranges }.distinct().sorted() }
    val audio = remember(offered) { offered.flatMap { it.audio }.distinct().sorted() }
    val subtitles = remember(offered) { offered.flatMap { it.subtitles }.distinct().sorted() }
    val hasCache = remember(offered) { offered.any { it.source.isTorrent } }
    val hasRates = remember(offered) { offered.any { it.file?.gbPerHour != null } }
    choices(R.string.shortlist_codec, codecs, draft.codec) { draft = draft.copy(codec = it) }
    choices(R.string.shortlist_range, ranges, draft.range) { draft = draft.copy(range = it) }
    choices(R.string.shortlist_audio, audio, draft.audio) { draft = draft.copy(audio = it) }
    choices(R.string.shortlist_subtitles, subtitles, draft.subtitles) { draft = draft.copy(subtitles = it) }
    if (draft.cached || hasCache) BadgeButton(stringResource(R.string.shortlist_cached),
        { draft = draft.copy(cached = !draft.cached) }, chosen = draft.cached)
    if (draft.maxGB != null || hasRates) {
        Hint(stringResource(R.string.shortlist_cap))
        Options(listOf(null) + shortlistCaps, draft.maxGB, { it?.toString() ?: stringResource(R.string.shortlist_any) }) {
            draft = draft.copy(maxGB = it)
        }
    }
    val changed = settings.replacing(slot, draft)
    val available = remember(offered, draft) { offered.any(draft::accepts) }
    when {
        changed == null -> Hint(stringResource(R.string.shortlist_duplicate), true)
        !available -> Hint(stringResource(R.string.shortlist_empty), true)
        else -> BadgeButton(stringResource(R.string.shortlist_apply), { save(changed) })
    }
}

@Composable
private fun FormatEditor(
    settings: ShortlistSettings, example: ShortlistRow?, preview: SourceRowFacts?, save: (ShortlistSettings) -> Unit,
) {
    var draft by remember { mutableStateOf(settings) }
    Heading(stringResource(R.string.shortlist_format))
    Hint(stringResource(R.string.shortlist_format_help))
    Hint(stringResource(R.string.shortlist_preview))
    val sample = example?.badges ?: preview
    val art = LocalBadgeArt.current
    if (sample != null) {
        if (!draft.compact && example != null) Hint(rowLabel(example))
        val facts = draft.present(sample)
        if (art != null) SourceFactBadges(art, facts, preview = true)
        else Hint(StreamRanking.spokenRowFacts(facts))
        if (draft.showTracks && example != null) embeddedTracks(example).forEach { Hint(it) }
    } else Hint(stringResource(R.string.shortlist_empty))
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        BadgeButton(stringResource(R.string.shortlist_compact), { draft = draft.copy(compact = !draft.compact) }, chosen = draft.compact)
        BadgeButton(stringResource(R.string.shortlist_formats), { draft = draft.copy(showFormat = !draft.showFormat) }, chosen = draft.showFormat)
        BadgeButton(stringResource(R.string.shortlist_size), { draft = draft.copy(showSize = !draft.showSize) }, chosen = draft.showSize)
        BadgeButton(stringResource(R.string.shortlist_tracks), { draft = draft.copy(showTracks = !draft.showTracks) }, chosen = draft.showTracks)
    }
    BadgeButton(stringResource(R.string.shortlist_save_format), { save(draft) })
}

private val safeName = Regex("""[\p{L}\p{N} _-]{1,40}""")

@Composable
private fun rowLabel(row: ShortlistRow): String = listOfNotNull(row.source.addon.takeIf(safeName::matches),
    stringResource(R.string.shortlist_number, row.groupNumber, row.rowNumber)).joinToString(" · ")

@Composable
private fun embeddedTracks(row: ShortlistRow) = listOfNotNull(
    if (row.audio.isNotEmpty()) stringResource(R.string.shortlist_audio) + " " +
        row.audio.joinToString(", ").uppercase(Locale.ROOT) else null,
    if (row.subtitles.isNotEmpty()) stringResource(R.string.shortlist_subtitles) + " " +
        row.subtitles.joinToString(", ").uppercase(Locale.ROOT) else null,
)

@Composable
private fun SourcePreview(row: ShortlistRow, settings: ShortlistSettings) {
    val facts = settings.present(row.badges)
    val route = stringResource(when {
        row.source.isMediaServer -> R.string.shortlist_server
        row.source.isTorrent -> R.string.shortlist_cache_badge
        else -> R.string.shortlist_direct
    })
    val parts = listOfNotNull(rowLabel(row), route, StreamRanking.spokenRowFacts(facts),
        row.file?.gbPerHour?.let { rateLabel(it) }) + if (settings.showTracks) embeddedTracks(row) else emptyList()
    Text(parts.joinToString(if (settings.compact) " · " else "\n"), Modifier.fillMaxWidth(),
        style = VortXTheme.type.body, color = VortXTheme.colors.textPrimary)
}
