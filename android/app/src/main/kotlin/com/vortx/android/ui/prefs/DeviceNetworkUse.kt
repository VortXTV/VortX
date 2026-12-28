package com.vortx.android.ui.prefs

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.flow.stateIn

/** One application-scoped observer for phone and TV. A cost-only change never waits
 * for the debounced offline banner. No host, address or network identity is stored. */
internal class DeviceNetworkUse(app: Context, scope: CoroutineScope) {
    private val prefs = VisualEffects.browsingPrefs(app)
    private val manager = app.getSystemService(ConnectivityManager::class.java)
    private val key = "networkUse"

    fun choose(mode: NetworkUse.Mode): Boolean = runCatching {
        prefs.edit().putString(key, mode.name).apply()
        prefs.getString(key, null) == mode.name
    }.getOrDefault(false)

    private fun cost(): NetworkUse.Cost {
        val network = manager ?: return NetworkUse.Cost.UNKNOWN
        val active = network.activeNetwork ?: return NetworkUse.Cost.OFFLINE
        val caps = network.getNetworkCapabilities(active) ?: return NetworkUse.Cost.UNKNOWN
        val result = NetworkUse.Cost.from(
            validated = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED),
            metered = network.isActiveNetworkMetered || !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
            cellular = caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR),
            limited = network.restrictBackgroundStatus != ConnectivityManager.RESTRICT_BACKGROUND_STATUS_DISABLED,
        )
        return if (network.activeNetwork == active) result else NetworkUse.Cost.UNKNOWN
    }

    private fun mode() = NetworkUse.Mode.from(runCatching { prefs.getString(key, null) }.getOrNull())

    // A delayed system cost read must never publish a stale preference over the viewer’s choice.
    private val modes = callbackFlow {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, name ->
            if (name == key || name == null) trySend(Unit)
        }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        trySend(Unit)
        awaitClose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
    }.conflate().map { mode() }

    // Callbacks only invalidate the sample. Read the latest path serially off the callback threads.
    private val costs = callbackFlow {
        fun refresh() { trySend(Unit) }
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = refresh()
            override fun onLost(network: Network) = refresh()
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = refresh()
        }
        if (manager == null || runCatching { manager.registerDefaultNetworkCallback(callback) }.isFailure) {
            close()
            return@callbackFlow
        }
        val saver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) = refresh()
        }
        val registered = runCatching {
            ContextCompat.registerReceiver(app, saver, IntentFilter(ConnectivityManager.ACTION_RESTRICT_BACKGROUND_CHANGED),
                ContextCompat.RECEIVER_NOT_EXPORTED)
        }.isSuccess
        refresh()
        awaitClose {
            runCatching { manager.unregisterNetworkCallback(callback) }
            if (registered) runCatching { app.unregisterReceiver(saver) }
        }
    }.conflate().map { runCatching { cost() }.getOrDefault(NetworkUse.Cost.UNKNOWN) }
        .onStart { emit(NetworkUse.Cost.UNKNOWN) }

    val state = combine(modes, costs, ::NetworkUse)
        .stateIn(scope, SharingStarted.Eagerly, NetworkUse(mode(), NetworkUse.Cost.UNKNOWN))
}
