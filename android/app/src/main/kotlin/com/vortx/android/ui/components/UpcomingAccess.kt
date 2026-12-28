package com.vortx.android.ui.components

import com.vortx.android.home.HomeLayout
import com.vortx.android.ui.displayLabel
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.ReleaseEvent
import com.vortx.android.home.ReleaseFeed
import com.vortx.android.home.ReleaseIndicators
import com.vortx.android.home.releaseProviders
import com.vortx.android.iptv.LiveViewModel
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.notifications.EpisodeNotificationOwner
import com.vortx.android.notifications.EpisodeReminderStore
import com.vortx.android.notifications.NewEpisodeNotifications
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.UiState
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.HomeViewModel
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.time.ZoneId
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal typealias CalendarStation = (LiveViewModel, MetaItem, String) -> Unit

/** The viewer, installations and native admission all come from this one local publication. */
internal class UpcomingAccess(
    val feed: ReleaseFeed, val repo: NativeCatalogRepository, val events: List<ReleaseEvent>,
    val owner: EpisodeNotificationOwner, val store: EpisodeReminderStore, val app: VortXApplication,
    private val snapshot: AddonManagementSnapshot, private val valid: () -> Boolean,
) {
    val hasProvider = snapshot.addons.any { it.providesMeta && !it.isDisabled }
    val streamSources = snapshot.addons.filter { it.providesStreams && !it.isDisabled }.mapTo(hashSetOf()) { it.presentationKey }
    fun current() = valid() && snapshot.publishIfCurrent {}
    fun admits(event: ReleaseEvent) = events.any { it === event } && current() &&
        repo.generalTitleAllowed(event.item.type, event.item.id)
    fun alerts() = NewEpisodeNotifications.isEnabled(app) && NewEpisodeNotifications.canPost(app)

    suspend fun update(event: ReleaseEvent?, operation: () -> Boolean): Boolean = withContext(Dispatchers.IO) {
        val transaction = currentCoroutineContext()
        var ok = false
        if (current() && (event == null || admits(event))) snapshot.publishIfCurrent {
            transaction.ensureActive()
            if (valid()) ok = operation()
        }
        ok
    }
}

@Composable
internal fun UpcomingEntry(home: HomeViewModel, onItem: (MetaItem) -> Unit, open: CalendarStation?) {
    val owner = home.homeWatchOwner.collectAsStateWithLifecycle().value ?: return
    val active = rememberLiveBackupAccess(owner) ?: return
    var shown by remember(owner, active) { mutableStateOf(false) }
    Chip(stringResource(R.string.upcoming_calendar), false, { if (active()) shown = true })
    if (shown) Dialog(onDismissRequest = { shown = false }, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        UpcomingCalendar(home, false, { shown = false; onItem(it) }, open?.let { route ->
            { vm, item, key -> shown = false; route(vm, item, key) }
        }, { shown = false })
    }
}

@Composable
internal fun UpcomingCalendar(
    home: HomeViewModel, tv: Boolean, onItem: (MetaItem) -> Unit, open: CalendarStation?,
    close: () -> Unit, modifier: Modifier = Modifier,
) {
    val app = LocalContext.current.applicationContext as? VortXApplication
    val profiles = ProfileStore.sharedOrNull()
    val manager = app?.syncManager
    val session = manager?.sessionUiState?.collectAsStateWithLifecycle()?.value
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, session)
    val repo = app?.catalogRepository as? NativeCatalogRepository
    val candidate = home.releases.collectAsStateWithLifecycle().value
    val state = home.state.collectAsStateWithLifecycle().value
    val access = candidate?.let { rememberLiveBackupAccess(it.owner) }
    val protection = repo?.liveLocks?.changes?.collectAsStateWithLifecycle()?.value
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var retry by remember { mutableStateOf(0) }
    Surface(modifier.fillMaxSize(), color = VortXTheme.colors.canvas, contentColor = VortXTheme.colors.textPrimary) {
        @Composable fun unavailable(loading: Boolean, canRetry: Boolean = false) {
            Column(Modifier.padding(24.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(stringResource(R.string.upcoming_calendar), style = VortXTheme.type.screenTitle)
                Text(stringResource(if (loading) R.string.upcoming_loading else R.string.upcoming_error))
                if (canRetry) GuideEditorControl(tv, stringResource(R.string.upcoming_retry)) { retry++ }
                GuideEditorControl(tv, stringResource(R.string.live_guide_close), click = close)
            }
        }
        if (candidate == null) return@Surface unavailable(state is UiState.Loading || state is UiState.Success)
        if (candidate.failed || access == null || app == null || profiles == null || repo == null ||
            roster == null || roster.needsSelection || roster.activeID != candidate.profile) return@Surface unavailable(false)
        val owner = EpisodeNotificationOwner.parse(candidate.owner.accountSlot, candidate.profile)
            ?: return@Surface unavailable(false)
        val saved = LocalSavedPosters.current
        val enabled by remember(app) { NewEpisodeNotifications.enabledChanges(app) }
            .collectAsStateWithLifecycle(initialValue = NewEpisodeNotifications.isEnabled(app))
        key(candidate, roster, access, protection, retry, saved, enabled) {
            fun valid() = access() && !profiles.needsPicker && app.isPickerRosterCurrent(manager, roster) &&
                home.ownsCalendar(candidate, repo) && repo.liveLocks?.changes?.value === protection
            val result by produceState<Result<UpcomingAccess>?>(null) {
                lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
                    try {
                        repo.ctxUpdates().collectLatest {
                            value = try {
                                withContext(Dispatchers.IO) {
                                    check(valid())
                                    val snapshot = repo.addonManagementSnapshot().getOrThrow()
                                    val answers = releaseProviders(snapshot.addons).values.toSet()
                                    val rows = candidate.events.filter { event ->
                                        event.provider in answers && ((event.item.type.id to event.item.id) in saved ||
                                            candidate.watchlist.contains(event.item))
                                    }
                                    val catalog = Catalog("vortx.home.upcoming", "", rows.map { it.item })
                                    val approved = repo.admitClientHomeRows(listOf(catalog), candidate.owner).getOrThrow()
                                    val visible = repo.livePolicy(candidate.owner).generalRows(approved)
                                        .flatMap { it.items }.toSet()
                                    val upcoming = UpcomingAccess(candidate, repo, rows.filter { it.item in visible },
                                        owner, NewEpisodeNotifications.reminders(app), app, snapshot, ::valid)
                                    ensureActive()
                                    check(upcoming.current())
                                    Result.success(upcoming)
                                }
                            } catch (cancelled: CancellationException) { throw cancelled }
                            catch (error: Exception) { Result.failure(error) }
                        }
                    } finally { value = null }
                }
            }
            val ready = result?.getOrNull()
            if (ready != null && ready.current()) {
                UpcomingChoices(ready, tv, onItem, open, close)
            } else {
                unavailable(result == null, canRetry = result != null)
            }
        }
    }
}

@Composable
private fun calendarClock(events: List<ReleaseEvent>): Clock {
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    return produceState(Clock.fixed(Instant.now(), ZoneId.systemDefault()), events, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
            val changes = MutableStateFlow(0L)
            val listener = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) { changes.value++ }
            }
            ContextCompat.registerReceiver(context, listener, IntentFilter(Intent.ACTION_DATE_CHANGED).apply {
                addAction(Intent.ACTION_TIME_CHANGED)
                addAction(Intent.ACTION_TIMEZONE_CHANGED)
            }, ContextCompat.RECEIVER_NOT_EXPORTED)
            try {
                changes.collectLatest {
                    while (isActive) {
                        val now = Instant.now()
                        val zone = ZoneId.systemDefault()
                        value = Clock.fixed(now, zone)
                        val next = events.mapNotNull { it.date.instant }.filter { it > now }.minOrNull()
                        val midnight = now.atZone(zone).toLocalDate().plusDays(1).atStartOfDay(zone).toInstant()
                        val boundary = minOf(next ?: midnight, midnight)
                        delay(Duration.between(now, boundary).toMillis().coerceIn(1L, 15_000L))
                    }
                }
            } finally { context.unregisterReceiver(listener) }
        }
    }.value
}

@Composable
private fun UpcomingChoices(
    access: UpcomingAccess, tv: Boolean, onItem: (MetaItem) -> Unit, open: CalendarStation?, close: () -> Unit,
) {
    val clock = calendarClock(access.events)
    val now = clock.instant()
    val zone = clock.zone
    val today = now.atZone(zone).toLocalDate()
    val events = remember(access, zone, today) { access.events.filter { it.date.day(zone) >= today } }
    val listings = rememberUpcomingListings(access, open)
    val scope = rememberCoroutineScope()
    val store = access.store
    val owner = access.owner
    var changing by remember { mutableStateOf(false) }
    var failed by remember { mutableStateOf(false) }
    var revision by remember { mutableStateOf(0) }
    val consent = remember(access, revision, clock) { store.indicatorConsent(owner) }
    val queue = remember(access, revision, clock) { if (access.alerts()) store.calendarQueue(owner) else null }
    val settings = remember(access, revision, clock) { store.settings(owner) }
    var reminders by remember(access, queue, today, zone) { mutableStateOf(emptyList<ReleaseEvent>()) }
    fun active() = scope.isActive && zone == ZoneId.systemDefault() && today == java.time.LocalDate.now(zone) && access.current()
    fun save(event: ReleaseEvent?, operation: () -> Boolean) {
        if (changing || !active()) return
        changing = true
        scope.launch {
            try {
                failed = !access.update(event) { active() && operation() }
                revision++
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { failed = true }
            finally { changing = false }
        }
    }

    LaunchedEffect(access, queue, clock, revision) {
        if (queue == null || !active()) return@LaunchedEffect
        val due = events.filter { it.date.day(zone) == today && (it.date.instant ?: now) <= now }
        for (event in due) {
            if (!store.calendarReminder(owner, queue, event)) continue
            try {
                val delivered = access.update(event) {
                    active() && access.alerts() && store.reserveCalendar(owner, queue, event, System.currentTimeMillis(), zone)
                }
                if (delivered && active()) reminders = reminders + event
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { failed = true }
        }
    }

    UpcomingCalendarPanel(tv, events, now, zone, close,
        onOpen = { if (access.admits(it)) onItem(it.item) }, current = ::active,
        late = access.feed.limited, noProvider = !access.hasProvider,
        quality = { event -> consent?.let {
            ReleaseIndicators.current.get(it, event.programmeKey, android.os.SystemClock.elapsedRealtime(), access.streamSources)
        } },
        preferences = {
            GuideEditorControl(tv, stringResource(R.string.upcoming_proof), selected = consent != null, enabled = !changing) {
                save(null) {
                    store.indicators(owner, consent, consent == null).also { if (it) ReleaseIndicators.current.clear() }
                }
            }
            Text(stringResource(R.string.upcoming_proof_detail), style = VortXTheme.type.label)
            Text(stringResource(if (queue != null) R.string.upcoming_reminders else R.string.upcoming_reminders_off),
                style = VortXTheme.type.label)
            if (failed) CalendarNotice(stringResource(R.string.upcoming_change_failed))
            if (reminders.isNotEmpty() && queue != null && store.calendarQueue(owner) == queue && access.alerts()) {
                CalendarNotice(stringResource(R.string.upcoming_due) + " · " + reminders.joinToString { it.item.name.displayLabel() })
            }
        },
        actions = { event ->
            val scheduled = event.date.instant?.let { it > now } ?: (event.date.day(zone) > today)
            if (queue != null && scheduled && event.programmeKey != null &&
                (event.item.type != MediaType.SERIES || settings?.enabled(event.item.id) == true)) {
                val set = store.calendarReminder(owner, queue, event)
                GuideEditorControl(tv, stringResource(if (set) R.string.upcoming_remove else R.string.upcoming_reminder),
                    selected = set, enabled = !changing) {
                    save(event) {
                        access.alerts() && store.calendarReminder(owner, queue, event) == set &&
                            store.setCalendarReminder(owner, queue, event, !set)
                    }
                }
            }
            if (listings != null && event.programmeKey != null) {
                val preferred = if (listings.canRemember()) store.station(owner, event) else null
                UpcomingProgrammeControls(event, tv, zone, now, listings, preferred, { next, stillListed ->
                    save(event) { stillListed() && store.rememberStation(owner, event, preferred, next) }
                }, { failed = true })
            }
        },
    )
}
