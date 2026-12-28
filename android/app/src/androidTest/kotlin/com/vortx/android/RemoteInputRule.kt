package com.vortx.android

import android.os.Build
import android.view.KeyEvent
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.performSemanticsAction
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.rules.ExternalResource

/** A handheld test host stays in touch mode after a tap. A real remote starts in key mode. */
class RemoteInputRule : ExternalResource() {
    private val input = InstrumentationRegistry.getInstrumentation()
    private var enabled = false

    @Suppress("DEPRECATION")
    fun enable() {
        enabled = true
        input.setInTouchMode(false)
        input.waitForIdleSync()
    }

    fun select(target: SemanticsNodeInteraction) {
        check(enabled)
        target.performSemanticsAction(SemanticsActions.RequestFocus).assertIsFocused()
        input.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_CENTER)
        input.waitForIdleSync()
    }

    @Suppress("DEPRECATION")
    override fun after() {
        if (enabled) {
            if (Build.VERSION.SDK_INT >= 33) input.resetInTouchMode() else input.setInTouchMode(true)
        }
    }
}
