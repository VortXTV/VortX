package com.vortx.android.ui.viewmodel

import androidx.compose.runtime.Composable
import androidx.compose.runtime.RememberObserver
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.remember
import androidx.lifecycle.ViewModelStore
import androidx.lifecycle.ViewModelStoreOwner

/**
 * One bounded ViewModel store for one committed route generation. Compose forgets the old owner only after
 * the replacement composition commits, then [onForgotten] clears every stale model. [onAbandoned] also clears
 * a newly created owner if its composition never commits, so neither side of a retried composition leaks work.
 */
internal class ReplacingViewModelStoreOwner : ViewModelStoreOwner, RememberObserver {
    private val store = ViewModelStore()

    override val viewModelStore: ViewModelStore
        get() = store

    override fun onRemembered() = Unit

    override fun onForgotten() = clear()

    override fun onAbandoned() = clear()

    fun clear() {
        store.clear()
    }
}

/** Keep one route store alive across Detail -> Player while bounding it to the current source generation. */
@Composable
internal fun rememberReplacingViewModelStoreOwner(generation: String, viewer: Any? = null): ViewModelStoreOwner {
    return remember(generation, viewer) { ReplacingViewModelStoreOwner() }
}

// Keep the model that actually mounted the file, including when the settings write and Play
// land in one frame. Commit the latest list revision on return to Details. Each lookup still
// reads current preferences, and account, access and route changes have their own lifetime.
@Composable
internal fun rememberDetailSourceRevision(latest: Long, playing: Boolean, route: Long, viewer: Any?): Long {
    val applied = remember(route, viewer) { longArrayOf(latest) }
    if (!playing) SideEffect { applied[0] = latest }
    return if (playing) applied[0] else latest
}
