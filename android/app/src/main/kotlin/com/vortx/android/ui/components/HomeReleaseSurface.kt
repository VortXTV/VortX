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
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.home.HomeReleaseDay
import com.vortx.android.home.projectHomeReleases
import com.vortx.android.model.Catalog
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.HomeRowItem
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

@Composable
internal fun rememberHomeReleaseRows(
    rows: List<HomeRowItem>, layoutAccess: HomeLayoutAccess?, accepts: (Catalog, MetaItem) -> Boolean = { _, _ -> true },
): List<HomeRowItem> {
    val access = rememberReleaseLayout(layoutAccess) ?: return rows
    val watch = LocalHomeWatch.current ?: return rows
    if (access.layout.releaseSources.isEmpty() || !watch.current() ||
        !access.owner.admitsNative(watch.owner.principal, watch.owner.profileId)) return rows
    val context = LocalContext.current.applicationContext
    val preferences = remember(context) { HomeRailPreferences.shared(context) }
    val rails by preferences.state.collectAsStateWithLifecycle()
    if (HomeRail.ADDON_CATALOGS in rails.hidden) return rows
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val today = stringResource(R.string.home_releases_today)
    val yesterday = stringResource(R.string.home_releases_yesterday)
    val check by rememberUpdatedState(accepts)
    // Immediately withhold a replaced board, even across equal profile names and clock changes.
    return key(access, watch, rows, lifecycle, today, yesterday) {
        val displayed by produceState(rows) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                val changes = MutableStateFlow(0L)
                val clock = object : BroadcastReceiver() {
                    override fun onReceive(context: Context?, intent: Intent?) { changes.value++ }
                }
                ContextCompat.registerReceiver(context, clock, IntentFilter(Intent.ACTION_DATE_CHANGED).apply {
                    addAction(Intent.ACTION_TIME_CHANGED)
                    addAction(Intent.ACTION_TIMEZONE_CHANGED)
                }, ContextCompat.RECEIVER_NOT_EXPORTED)
                try {
                    changes.collectLatest { revision ->
                        while (isActive && changes.value == revision && watch.current()) coroutineScope {
                            val window = currentCoroutineContext()
                            fun live() = window.isActive && changes.value == revision && watch.current() &&
                                HomeRail.ADDON_CATALOGS !in preferences.state.value.hidden && access.isReleaseCurrent()
                            value = rows
                            val board = withContext(Dispatchers.Default) {
                                projectHomeReleases(rows, access, Clock::systemDefaultZone, today, yesterday, ::live) { row, item ->
                                    check(row, item)
                                }
                            }
                            if (live()) value = board.rows
                            delay(Duration.between(Instant.now(), board.nextChange).toMillis().coerceAtLeast(1L))
                        }
                        value = rows
                    }
                } finally {
                    value = rows
                    context.unregisterReceiver(clock)
                }
            }
        }
        displayed
    }
}
