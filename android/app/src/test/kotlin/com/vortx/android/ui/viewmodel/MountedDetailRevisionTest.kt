package com.vortx.android.ui.viewmodel

import androidx.compose.runtime.AbstractApplier
import androidx.compose.runtime.Composition
import androidx.compose.runtime.Recomposer
import androidx.lifecycle.ViewModelStoreOwner
import kotlin.coroutines.EmptyCoroutineContext
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertSame
import org.junit.Test

/** Run the shared phone and TV route owner through real Compose commits. */
class MountedDetailRevisionTest {
    private class NoNodes : AbstractApplier<Unit>(Unit) {
        override fun insertTopDown(index: Int, instance: Unit) = Unit
        override fun insertBottomUp(index: Int, instance: Unit) = Unit
        override fun move(from: Int, to: Int, count: Int) = Unit
        override fun remove(index: Int, count: Int) = Unit
        override fun onClear() = Unit
    }

    @Test fun theMountedVisitKeepsItsModelUntilExitOrRealOwnerChange() {
        val recomposer = Recomposer(EmptyCoroutineContext)
        val composition = Composition(NoNodes(), recomposer)
        val original = Any()
        fun frame(latest: Long, playing: Boolean, route: Long = 4, viewer: Any = original,
                  delivery: Long = 1): ViewModelStoreOwner {
            lateinit var model: ViewModelStoreOwner
            composition.setContent {
                val revision = rememberDetailSourceRevision(latest, playing, route, viewer)
                val credentials = rememberDetailSourceRevision(delivery, playing, route, viewer)
                model = rememberReplacingViewModelStoreOwner("$route:$credentials:$revision", viewer)
            }
            return model
        }
        try {
            val stale = frame(1, false)
            val title = frame(2, false)
            assertNotSame(stale, title)
            assertSame(title, frame(3, true)) // Play and a changed preference land together.
            assertSame(title, frame(4, true)) // Re-render while browsing episodes.
            assertSame(title, frame(5, true)) // Sync during Next and at end.
            val returned = frame(5, false)
            assertNotSame(title, returned)
            assertSame(returned, frame(5, true))
            val replaced = frame(5, true, viewer = Any())
            assertNotSame(returned, replaced)
            val back = frame(5, true)
            assertNotSame(returned, back)
            val route = frame(5, true, route = 5)
            assertNotSame(back, route)
            assertSame(route, frame(5, true, route = 5, delivery = 2))
            assertNotSame(route, frame(5, false, route = 5, delivery = 2))
        } finally {
            composition.dispose()
            recomposer.cancel()
        }
    }
}
