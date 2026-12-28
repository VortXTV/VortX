package com.vortx.android.ui.components

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.catalog.DiscoverRegion
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeReleaseDay
import com.vortx.android.home.HomeReleaseBoard
import com.vortx.android.home.projectDiscoverShelves
import com.vortx.android.home.projectHomeReleases
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.model.previewFacts
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.prefs.HomeDiscoverPreferences
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.isActive
import kotlinx.coroutines.withContext

internal val LocalHomeReleaseDay = compositionLocalOf<HomeReleaseDay?> { null }

@Composable
internal fun rememberReleaseLayout(access: HomeLayoutAccess?): HomeLayoutAccess? {
    if (access == null) return null
    val revision by access.releaseRevision.collectAsStateWithLifecycle()
    return remember(access, revision) { access.forReleases() }.takeIf { it.isReleaseCurrent() }
}

// An otherwise equal replacement can hold new source and page permissions.
private class ShelfSource(private val rows: List<HomeRowItem>) {
    override fun equals(other: Any?) = other is ShelfSource && other.rows === rows
    override fun hashCode() = System.identityHashCode(rows)
}

@Composable
internal fun rememberHomeReleaseRows(
    rows: List<HomeRowItem>, layoutAccess: HomeLayoutAccess?, accepts: (Catalog, MetaItem) -> Boolean = { _, _ -> true },
): List<HomeRowItem> {
    val access = rememberReleaseLayout(layoutAccess) ?: return rows
    val watch = LocalHomeWatch.current
    val releases = access.layout.releaseSources.isNotEmpty() && watch != null && watch.current() &&
        access.owner.admitsNative(watch.owner.principal, watch.owner.profileId)
    val edits = LocalHomeRecommendations.current
    if (!releases && edits == null) return rows
    val context = LocalContext.current.applicationContext
    val preferences = remember(context) { HomeRailPreferences.shared(context) }
    val rails by preferences.state.collectAsStateWithLifecycle()
    if (HomeRail.ADDON_CATALOGS in rails.hidden) return rows
    val store = preferences.discoverDraws
    val revision = store.revision.collectAsStateWithLifecycle().value
    val manager = (context as? VortXApplication)?.syncManager
    val paused = manager?.pickerFileRecoveryPaused?.collectAsStateWithLifecycle()?.value != false
    val owner = edits?.snapshot?.owner
    val saved = remember(store, owner, revision, paused) {
        if (owner == null || paused) emptyList() else store.read(owner).filter { it.home }
    }
    val admission = LocalCardTrailerAdmission.current
    fun permitted() = owner != null && edits.current() && admission != null &&
        access.owner.admitsNative(owner.native.principal, owner.native.profileId) &&
        (!access.layout.watch.needsHistory || watch != null) && manager != null &&
        context.syncManager === manager && !manager.pickerFileRecoveryPaused.value &&
        store.revision.value == revision
    val discover = saved.isNotEmpty() && permitted()
    if (!releases && !discover) return rows
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val today = stringResource(R.string.home_releases_today)
    val yesterday = stringResource(R.string.home_releases_yesterday)
    val check by rememberUpdatedState(accepts)
    // Immediately withhold a replaced board, even across equal profile names and clock changes.
    return key(access, watch, ShelfSource(rows), lifecycle, today, yesterday, edits, revision, discover, manager) {
        val displayed by produceState(rows) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                val changes = MutableStateFlow(0L)
                var observedRegion = if (discover) DiscoverRegion.effective(context) else null
                val stop = if (discover) HomeDiscoverPreferences(context).observeChanges {
                    val region = DiscoverRegion.effective(context)
                    if (region != observedRegion) {
                        observedRegion = region
                        changes.value++
                    }
                } else null
                val clock = object : BroadcastReceiver() {
                    override fun onReceive(context: Context?, intent: Intent?) { changes.value++ }
                }
                ContextCompat.registerReceiver(context, clock, IntentFilter(Intent.ACTION_DATE_CHANGED).apply {
                    addAction(Intent.ACTION_TIME_CHANGED)
                    addAction(Intent.ACTION_TIMEZONE_CHANGED)
                }, ContextCompat.RECEIVER_NOT_EXPORTED)
                try {
                    changes.collectLatest { revision ->
                        val region = observedRegion
                        while (isActive && changes.value == revision && watch?.current?.invoke() != false) coroutineScope {
                            val window = currentCoroutineContext()
                            fun live() = window.isActive && changes.value == revision && watch?.current?.invoke() != false &&
                                HomeRail.ADDON_CATALOGS !in preferences.state.value.hidden && access.isReleaseCurrent()
                            value = rows
                            val board = withContext(Dispatchers.Default) {
                                val clock = Clock.systemDefaultZone()
                                val tomorrow = java.time.LocalDate.now(clock).plusDays(1).atStartOfDay(clock.zone).toInstant()
                                val base = if (releases) {
                                    projectHomeReleases(rows, access, Clock::systemDefaultZone, today, yesterday, ::live) { row, item ->
                                        check(row, item)
                                    }
                                } else HomeReleaseBoard(rows, emptyList(), tomorrow)
                                if (!discover || edits == null || owner == null || admission == null) return@withContext base
                                val shown = projectDiscoverShelves(base.rows, saved, edits.snapshot, region, Clock::systemDefaultZone,
                                    access::visible, { live() && permitted() }) { row, item ->
                                    admission(item, owner.native) && check(row, item)
                                }
                                var boundary = base.nextChange
                                // Ordinary shelves can also gain a title at its first release.
                                for (row in rows) if (row is HomeRowItem.CatalogRow && row.releases == null) {
                                    for (item in row.catalog.items) {
                                        val next = item.previewFacts?.nextBoundary(clock) ?: continue
                                        if (next < boundary) boundary = next
                                    }
                                }
                                HomeReleaseBoard(shown, base.days, boundary)
                            }
                            if (live() && (!discover || permitted())) value = board.rows
                            delay(Duration.between(Instant.now(), board.nextChange).toMillis().coerceAtLeast(1L))
                        }
                        value = rows
                    }
                } finally {
                    value = rows
                    stop?.invoke()
                    context.unregisterReceiver(clock)
                }
            }
        }
        displayed
    }
}
