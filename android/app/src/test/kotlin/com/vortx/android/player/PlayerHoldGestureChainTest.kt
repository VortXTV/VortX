package com.vortx.android.player

import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.AwaitPointerEventScope
import androidx.compose.ui.input.pointer.PointerEvent
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventTimeoutCancellationException
import androidx.compose.ui.input.pointer.PointerId
import androidx.compose.ui.input.pointer.PointerInputChange
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.platform.ViewConfiguration
import androidx.compose.ui.unit.IntSize
import java.io.File
import kotlin.coroutines.Continuation
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.createCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Press and hold to play faster on the player's real touch layers: the tap layer and the drag layer PlayerScreen.kt hands
 * to PlayerTouchSurface, then the hold layer it adds. Each event goes through the three pointer passes in the order the
 * UI uses for a chain of pointerInput modifiers (Initial from the outer layer in, Main from the inner layer out, Final
 * from the outer layer in), and every layer sees the same changes, so a change one layer consumes is consumed for all.
 * The tap, drag and hold detectors are the real ones; only the delivery of events and time is the test's own.
 */
class PlayerHoldGestureChainTest {

    @Test fun `holding the picture plays faster, and letting go is neither a tap nor a seek`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.letPass(HOLD_WAIT_MS)
        assertEquals("the hold starts once the delay has passed", listOf(HOLD_SPEED), surface.holdStarts)
        surface.move(CENTRE + Offset(200f, 0f))
        surface.up()
        surface.letPass(SETTLE_MS)
        assertEquals("letting go plays at the viewer's own speed again", listOf(true), surface.holdEnds)
        assertEquals("letting go does not also toggle the controls", 0, surface.taps)
        assertEquals(0, surface.doubleTaps)
        assertEquals("a held finger cannot turn into a seek", emptyList<Long>(), surface.seeks)
    }

    @Test fun `a small wobble inside the dead zone still becomes a hold`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.letPass(100L)
        surface.move(CENTRE + Offset(4f, -3f))
        surface.letPass(HOLD_WAIT_MS)
        assertEquals(listOf(HOLD_SPEED), surface.holdStarts)
        surface.up()
        surface.letPass(SETTLE_MS)
        assertEquals(0, surface.taps)
    }

    @Test fun `a short tap still toggles the controls and never plays faster`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.letPass(100L)
        surface.up()
        surface.letPass(SETTLE_MS)
        assertEquals(1, surface.taps)
        assertEquals(emptyList<Double>(), surface.holdStarts)
        assertEquals(emptyList<Boolean>(), surface.holdEnds)
    }

    @Test fun `a press that slides away is a seek, not a hold`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        for (step in 1..10) {
            surface.letPass(16L)
            surface.move(CENTRE + Offset(10f * step, 0f))
        }
        surface.letPass(HOLD_WAIT_MS)
        assertEquals(emptyList<Double>(), surface.holdStarts)
        surface.up()
        surface.letPass(SETTLE_MS)
        assertEquals(1, surface.seeks.size)
        assertEquals(0, surface.taps)
    }

    @Test fun `a second finger keeps a hold from starting`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.letPass(100L)
        surface.down(CENTRE + Offset(-300f, 100f), id = 1L)
        surface.letPass(HOLD_WAIT_MS)
        assertEquals(emptyList<Double>(), surface.holdStarts)
        surface.up(id = 1L)
        surface.up()
        surface.letPass(SETTLE_MS)
        assertEquals(emptyList<Double>(), surface.holdStarts)
    }

    @Test fun `when a hold is not allowed a long press is still a tap`() = runTest {
        val surface = HoldChainSurface(this, holdSpeed = null)
        surface.down(CENTRE)
        surface.letPass(HOLD_WAIT_MS)
        surface.up()
        surface.letPass(SETTLE_MS)
        assertEquals(emptyList<Double>(), surface.holdStarts)
        assertEquals(1, surface.taps)
    }

    @Test fun `the layers run here in the order the player stacks them`() {
        val screen = File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
        val layers = screen.substringAfter("PlayerTouchSurface(").substringAfter("modifier = Modifier")
            .substringBefore("onHud = { gestureHud = it },")
        val tap = layers.indexOf("detectTapGestures(")
        assertTrue("the tap layer comes first", tap >= 0)
        assertTrue(layers.indexOf("onDoubleTap = { offset ->") > tap)
        assertTrue("the drag layer comes after it", layers.indexOf("detectPlayerDragGestures(") > tap)
        val gestures = File("src/main/kotlin/com/vortx/android/player/PlayerGestures.kt").readText()
        val surface = gestures.substringAfter("internal fun BoxScope.PlayerTouchSurface(").substringBefore("\n}\n")
        assertTrue("the hold sits inside the host's layers",
            Regex("""modifier = modifier\s*\.playerHoldToSpeed\(""").containsMatchIn(surface))
        assertTrue(Regex("""\)\s*\.playerWheelSeek\(""").containsMatchIn(surface))
    }
}

private val SIZE = IntSize(1_000, 600)
private val CENTRE = Offset(500f, 300f)
private const val HOLD_SPEED = 2.0
private const val HOLD_WAIT_MS = 600L
private const val SETTLE_MS = 1_000L

/// The player's bare picture: the tap layer (outermost), the drag layer and the hold layer, with what each reported.
@OptIn(ExperimentalCoroutinesApi::class)
private class HoldChainSurface(private val test: TestScope, holdSpeed: Double? = HOLD_SPEED) {
    val holdStarts = mutableListOf<Double>()
    val holdEnds = mutableListOf<Boolean>()
    val seeks = mutableListOf<Long>()
    var taps = 0
    var doubleTaps = 0

    private data class Contact(val position: Offset, val uptimeMillis: Long)

    private val contacts = linkedMapOf<Long, Contact>()

    private val layers = listOf(
        HoldChainLayer(test.backgroundScope) {
            detectTapGestures(onTap = { taps++ }, onDoubleTap = { doubleTaps++ })
        },
        HoldChainLayer(test.backgroundScope) {
            detectPlayerDragGestures(
                currentPositionMs = { 600_000L },
                currentDurationMs = { 3_600_000L },
                currentBrightness = { 0.5f },
                currentVolumeFraction = { 0.5f },
                onBrightness = {},
                onVolumeFraction = {},
                onSeekCommit = { seeks += it },
                onHud = {},
            )
        },
        HoldChainLayer(test.backgroundScope) {
            detectPlayerHoldToSpeed(
                holdSpeedFor = { holdSpeed },
                onHoldStart = { holdStarts += it },
                onHoldEnd = { holdEnds += it },
            )
        },
    )

    fun down(position: Offset, id: Long = 0L) = send(id, position, pressed = true)

    fun move(position: Offset, id: Long = 0L) = send(id, position, pressed = true)

    fun up(id: Long = 0L) = send(id, contacts.getValue(id).position, pressed = false)

    /// Lets [ms] pass, running every timer due by then.
    fun letPass(ms: Long) {
        test.testScheduler.advanceTimeBy(ms)
        test.testScheduler.runCurrent()
    }

    private fun send(id: Long, position: Offset, pressed: Boolean) {
        val now = test.testScheduler.currentTime
        val ids = if (id in contacts) contacts.keys.toList() else contacts.keys.toList() + id
        val changes = ids.map { pointer ->
            val last = contacts[pointer]
            val moving = pointer == id
            PointerInputChange(
                id = PointerId(pointer),
                uptimeMillis = now,
                position = if (moving) position else last?.position ?: position,
                pressed = if (moving) pressed else true,
                previousUptimeMillis = last?.uptimeMillis ?: now,
                previousPosition = last?.position ?: position,
                previousPressed = last != null,
                isInitiallyConsumed = false,
                type = PointerType.Touch,
            )
        }
        changes.forEach { change ->
            val pointer = change.id.value
            if (change.pressed) contacts[pointer] = Contact(change.position, now) else contacts.remove(pointer)
        }
        deliver(PointerEvent(changes))
    }

    private fun deliver(event: PointerEvent) {
        layers.forEach { it.offer(event, PointerEventPass.Initial) }
        layers.asReversed().forEach { it.offer(event, PointerEventPass.Main) }
        layers.forEach { it.offer(event, PointerEventPass.Final) }
    }
}

/// One pointerInput modifier. Like the UI's own, it runs [detector] at once, hands each pass of an event to the handler
/// waiting for that pass and resumes it straight away on the caller's thread, and ends a timeout by resuming the
/// waiting handler with a PointerEventTimeoutCancellationException from a timer on [scope].
private class HoldChainLayer(
    private val scope: CoroutineScope,
    detector: suspend PointerInputScope.() -> Unit,
) : PointerInputScope {
    private val handlers = mutableListOf<Handler<*>>()
    private var latest = PointerEvent(emptyList())

    override val density = 1f
    override val fontScale = 1f
    override val size: IntSize = SIZE
    override val viewConfiguration: ViewConfiguration = HoldChainViewConfiguration

    init {
        scope.launch(start = CoroutineStart.UNDISPATCHED) { detector(this@HoldChainLayer) }
    }

    fun offer(event: PointerEvent, pass: PointerEventPass) {
        if (pass == PointerEventPass.Initial) latest = event
        handlers.toList().forEach { it.offer(event, pass) }
    }

    override suspend fun <R> awaitPointerEventScope(block: suspend AwaitPointerEventScope.() -> R): R =
        suspendCancellableCoroutine { continuation ->
            val handler = Handler(continuation)
            handlers += handler
            block.createCoroutine(handler, handler).resume(Unit)
            continuation.invokeOnCancellation { handler.cancel(it) }
        }

    private inner class Handler<R>(private val completion: Continuation<R>) : AwaitPointerEventScope, Continuation<R> {
        private var awaiter: CancellableContinuation<PointerEvent>? = null
        private var awaitPass = PointerEventPass.Main

        override val context: CoroutineContext = EmptyCoroutineContext
        override val density: Float get() = this@HoldChainLayer.density
        override val fontScale: Float get() = this@HoldChainLayer.fontScale
        override val size: IntSize get() = this@HoldChainLayer.size
        override val viewConfiguration: ViewConfiguration get() = this@HoldChainLayer.viewConfiguration
        override val currentEvent: PointerEvent get() = latest

        fun offer(event: PointerEvent, pass: PointerEventPass) {
            if (pass != awaitPass) return
            val waiting = awaiter ?: return
            awaiter = null
            waiting.resume(event)
        }

        fun cancel(cause: Throwable?) {
            awaiter?.cancel(cause)
            awaiter = null
        }

        override fun resumeWith(result: Result<R>) {
            handlers -= this
            completion.resumeWith(result)
        }

        override suspend fun awaitPointerEvent(pass: PointerEventPass): PointerEvent =
            suspendCancellableCoroutine { continuation ->
                awaitPass = pass
                awaiter = continuation
            }

        // The UI's own contract: a timeout reaches the block as this exception, and only this one is turned into null.
        override suspend fun <T> withTimeoutOrNull(timeMillis: Long, block: suspend AwaitPointerEventScope.() -> T): T? =
            try {
                withTimeout(timeMillis, block)
            } catch (timeout: PointerEventTimeoutCancellationException) {
                null
            }

        override suspend fun <T> withTimeout(timeMillis: Long, block: suspend AwaitPointerEventScope.() -> T): T {
            val timer = scope.launch {
                delay(timeMillis)
                val waiting = awaiter ?: return@launch
                awaiter = null
                waiting.resumeWithException(PointerEventTimeoutCancellationException(timeMillis))
            }
            try {
                return block()
            } finally {
                timer.cancel()
            }
        }
    }
}

private object HoldChainViewConfiguration : ViewConfiguration {
    override val longPressTimeoutMillis = 400L
    override val doubleTapTimeoutMillis = 300L
    override val doubleTapMinTimeMillis = 40L
    override val touchSlop = 16f
}
