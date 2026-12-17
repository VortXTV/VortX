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
 * to PlayerTouchSurface, then the hold and pinch layers it adds. Each event goes through the three pointer passes in the order the
 * UI uses for a chain of pointerInput modifiers (Initial from the outer layer in, Main from the inner layer out, Final
 * from the outer layer in), and every layer sees the same changes, so a change one layer consumes is consumed for all.
 * The tap, drag, hold and pinch detectors are the real ones; only the delivery of events and time is the test's own.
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

    @Test fun `a pinch follows both directions before release and never changes the saved aspect`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.down(Offset(700f, 300f), id = 1L)
        for (x in listOf(800f, 880f, 780f)) surface.move(Offset(x, 300f), id = 1L)
        assertEquals(listOf(1.5f, 1.9f, 1.4f), surface.zooms)
        surface.up(id = 1L)
        surface.up()
        assertTrue(surface.seeks.isEmpty())
        assertTrue(surface.holdStarts.isEmpty())
    }

    @Test fun `the next pinch starts at the last zoom and respects both bounds`() = runTest {
        val surface = HoldChainSurface(this)
        fun pinch(start: Float, end: Float) {
            surface.down(CENTRE)
            surface.down(Offset(start, 300f), id = 1L)
            surface.move(Offset(end, 300f), id = 1L)
            surface.up()
            surface.up(id = 1L)
        }
        pinch(700f, 900f)
        pinch(700f, 900f)
        pinch(800f, 700f)
        pinch(800f, 600f)
        assertEquals(listOf(2f, 3f, 2f, 1f), surface.zooms)
        assertEquals(0, surface.taps + surface.doubleTaps)
        assertTrue(surface.seeks.isEmpty())
    }

    @Test fun `interrupted preview rolls back even if an extra finger lands on a control`() = runTest {
        for (case in listOf("third", "control", "blocked")) {
            val surface = HoldChainSurface(this)
            surface.down(CENTRE)
            surface.down(Offset(700f, 300f), id = 1L)
            surface.move(Offset(800f, 300f), id = 1L)
            assertEquals(listOf(1.5f), surface.zooms)
            when (case) {
                "third" -> surface.down(Offset(940f, 400f), id = 2L)
                "control" -> surface.control(true)
                else -> {
                    surface.pinchEnabled = false
                    surface.move(Offset(900f, 300f), id = 1L)
                }
            }
            assertEquals(case, listOf(1.5f, 1f), surface.zooms)
            if (case == "control") surface.control(false)
            if (case == "third") surface.up(id = 2L)
            surface.up(id = 1L)
            surface.up()
            assertEquals(0, surface.taps + surface.doubleTaps + surface.controlTaps)
            assertTrue(surface.seeks.isEmpty())
        }
    }

    @Test fun `zoom cannot be changed after the picture has been retired`() {
        val values = mutableListOf<Float>()
        var active = true
        val zoom = PlayerPictureZoom({ active }, values::add)
        zoom.preview(Float.NaN)
        zoom.preview(Float.POSITIVE_INFINITY)
        zoom.preview(2f)
        zoom.finish(true)
        zoom.preview(1.25f)
        active = false
        zoom.finish(true)
        zoom.preview(1.5f)
        assertEquals(listOf(2f, 2.5f, 2f), values)
        zoom.retire()
        active = true
        zoom.preview(2f)
        assertEquals(listOf(2f, 2.5f, 2f, 1f), values)
    }

    @Test fun `pinching out then shrinking again restores fit without tapping or seeking`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.down(Offset(700f, 300f), id = 1L)
        surface.move(Offset(708f, 300f), id = 1L)
        assertTrue(surface.zooms.isEmpty())
        surface.move(Offset(800f, 300f), id = 1L)
        surface.move(Offset(760f, 300f), id = 1L)
        surface.up(id = 1L)
        surface.up()
        assertEquals(listOf(1.5f, 1.3f), surface.zooms)
        surface.down(CENTRE)
        surface.down(Offset(800f, 300f), id = 1L)
        surface.move(Offset(640f, 300f), id = 1L)
        surface.up()
        surface.move(Offset(430f, 300f), id = 1L)
        surface.up(id = 1L)
        surface.letPass(SETTLE_MS)
        assertEquals(listOf(1.5f, 1.3f, 1f), surface.zooms)
        assertTrue(surface.seeks.isEmpty())
        assertTrue(surface.levels.isEmpty())
        assertEquals(0, surface.taps + surface.doubleTaps)
    }

    @Test fun `even a stationary second contact drops an in-flight seek before either release order`() = runTest {
        for (firstUp in listOf(0L, 1L)) {
            val surface = HoldChainSurface(this)
            surface.down(CENTRE)
            surface.move(CENTRE + Offset(100f, 0f))
            assertTrue(surface.hud is PlayerGestureHud.Seek)
            surface.down(Offset(250f, 200f), id = 1L)
            assertEquals(null, surface.hud)
            surface.up(id = firstUp)
            surface.up(id = 1L - firstUp)
            surface.letPass(SETTLE_MS)
            assertTrue(surface.seeks.isEmpty())
            assertTrue(surface.zooms.isEmpty())
            assertEquals(0, surface.taps + surface.doubleTaps)
            surface.down(CENTRE)
            surface.move(CENTRE + Offset(120f, 0f))
            surface.up()
            assertEquals(1, surface.seeks.size)
        }
    }

    @Test fun `a pinch stops live level changes and never turns the remaining finger into a swipe`() = runTest {
        for (x in listOf(200f, 800f)) {
            val surface = HoldChainSurface(this)
            surface.down(Offset(x, 400f))
            surface.move(Offset(x, 300f))
            assertTrue(if (x < 500f) surface.hud is PlayerGestureHud.Brightness else surface.hud is PlayerGestureHud.Volume)
            val original = surface.levels.toList()
            assertTrue(original.isNotEmpty())
            surface.down(CENTRE, id = 1L)
            assertEquals(null, surface.hud)
            surface.move(Offset(x, 100f))
            surface.up(id = 1L)
            surface.move(Offset(x, 500f))
            surface.up()
            surface.letPass(SETTLE_MS)
            assertEquals(original, surface.levels)
            assertTrue(surface.seeks.isEmpty())
            assertEquals(0, surface.taps + surface.doubleTaps)
        }
    }

    @Test fun `the second finger ends active speed immediately and may then pinch`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.letPass(HOLD_WAIT_MS)
        assertEquals(listOf(HOLD_SPEED), surface.holdStarts)
        surface.down(Offset(730f, 300f), id = 1L)
        assertEquals(listOf(true), surface.holdEnds)
        surface.move(Offset(900f, 300f), id = 1L)
        surface.up()
        surface.up(id = 1L)
        surface.letPass(SETTLE_MS)
        assertEquals(listOf(true), surface.holdEnds)
        assertEquals(listOf(400f / 230f), surface.zooms)
        assertEquals(0, surface.taps + surface.doubleTaps)
        assertTrue(surface.seeks.isEmpty())
    }

    @Test fun `a third finger, interrupted pinch or disabled zoom cannot drain into a new gesture`() = runTest {
        for (case in listOf("extra", "interrupted", "blocked", "revoked")) {
            val surface = HoldChainSurface(this)
            surface.pinchEnabled = case != "blocked"
            surface.down(CENTRE)
            surface.down(Offset(730f, 300f), id = 1L)
            when (case) {
                "extra" -> {
                    surface.down(Offset(100f, 300f), id = 2L)
                    surface.up(id = 2L)
                }
                "interrupted" -> {
                    surface.up(id = 1L)
                    surface.down(Offset(730f, 300f), id = 1L)
                }
                "revoked" -> {
                    surface.pinchEnabled = false
                    surface.move(Offset(740f, 300f), id = 1L)
                    surface.pinchEnabled = true
                }
            }
            surface.move(Offset(900f, 300f), id = 1L)
            surface.up(id = 1L)
            surface.move(Offset(500f, 110f))
            surface.letPass(HOLD_WAIT_MS)
            surface.up()
            surface.letPass(SETTLE_MS)
            assertTrue(case, surface.zooms.isEmpty())
            assertTrue(case, surface.seeks.isEmpty())
            assertTrue(case, surface.levels.isEmpty())
            assertTrue(case, surface.holdStarts.isEmpty())
            assertEquals(case, 0, surface.taps + surface.doubleTaps)
        }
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

    @Test fun `a control contact cancels the picture seek without activating the control`() = runTest {
        val surface = HoldChainSurface(this)
        surface.down(CENTRE)
        surface.move(CENTRE + Offset(100f, 0f))
        assertTrue(surface.hud is PlayerGestureHud.Seek)
        surface.control(true)
        assertEquals(null, surface.hud)
        surface.control(false)
        surface.up()
        surface.letPass(SETTLE_MS)
        assertTrue(surface.seeks.isEmpty())
        assertEquals(0, surface.controlTaps)
        assertTrue(surface.zooms.isEmpty())
        surface.control(true)
        surface.control(false)
        surface.letPass(SETTLE_MS)
        assertEquals(1, surface.controlTaps)
    }

    @Test fun `a separate control path cancels even a stationary active or pending hold`() = runTest {
        for (active in listOf(true, false)) {
            val surface = HoldChainSurface(this)
            surface.down(CENTRE)
            if (active) surface.letPass(HOLD_WAIT_MS)
            surface.control(true)
            assertEquals(if (active) listOf(true) else emptyList(), surface.holdEnds)
            surface.letPass(HOLD_WAIT_MS)
            surface.control(false)
            surface.up()
            surface.letPass(SETTLE_MS)
            assertEquals(if (active) listOf(HOLD_SPEED) else emptyList(), surface.holdStarts)
            assertEquals(if (active) listOf(true) else emptyList(), surface.holdEnds)
            assertTrue(surface.zooms.isEmpty())
            assertEquals(0, surface.controlTaps + surface.taps + surface.doubleTaps)
        }
    }

    @Test fun `a second contact on the picture cannot act while a control owns the press`() = runTest {
        for (gesture in listOf("hold", "seek", "tap")) {
            val surface = HoldChainSurface(this)
            surface.control(true)
            surface.down(CENTRE)
            when (gesture) {
                "hold" -> surface.letPass(HOLD_WAIT_MS)
                "seek" -> surface.move(CENTRE + Offset(150f, 0f))
            }
            surface.control(false)
            surface.up()
            surface.letPass(SETTLE_MS)
            assertEquals(gesture, 1, surface.controlTaps)
            assertTrue(gesture, surface.holdStarts.isEmpty())
            assertTrue(gesture, surface.seeks.isEmpty())
            assertTrue(gesture, surface.zooms.isEmpty())
            assertEquals(gesture, 0, surface.taps + surface.doubleTaps)
        }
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
        assertTrue(screen.substringAfter("PlayerSurfaceBox(").substringBefore("PlayerTouchSurface(")
            .contains("guardPictureContacts(touchGuard)"))
        assertTrue(surface.indexOf("detectPlayerPinch(") > surface.indexOf(".playerWheelSeek("))
        assertTrue(surface.contains("pinchEnabled && !touchExploration"))
        assertTrue("apply = engine::setPictureZoom" in screen)
        assertTrue("pictureZoom.retire()" in screen)
        assertTrue("lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)" in
            screen.substringAfter("val pictureZoom = remember(").substringBefore("DisposableEffect(pictureZoom)"))
        val pinch = screen.substringAfter("pinchEnabled = ").substringBefore("partyState =")
        listOf("!isTvPlayer", "!controlsLocked", "!overlayOpen", "!pip.isInPip", "!effectiveError",
            "!playerExitRequested", "!castOwned", "!showStartupCover", "pictureZoom = pictureZoom").forEach { assertTrue(it, it in pinch) }
    }
}

private val SIZE = IntSize(1_000, 600)
private val CENTRE = Offset(500f, 300f)
private const val HOLD_SPEED = 2.0
private const val HOLD_WAIT_MS = 600L
private const val SETTLE_MS = 1_000L

/// The player's bare picture: the tap layer (outermost), the drag, hold and pinch layers, with what each reported.
@OptIn(ExperimentalCoroutinesApi::class)
private class HoldChainSurface(private val test: TestScope, holdSpeed: Double? = HOLD_SPEED) {
    val holdStarts = mutableListOf<Double>()
    val holdEnds = mutableListOf<Boolean>()
    val seeks = mutableListOf<Long>()
    var pinchEnabled = true
    val zooms = mutableListOf<Float>()
    val pictureZoom = PlayerPictureZoom { zooms += it }
    val levels = mutableListOf<Float>()
    var hud: PlayerGestureHud? = null
    var taps = 0
    var doubleTaps = 0

    private data class Contact(val position: Offset, val uptimeMillis: Long)

    private val contacts = linkedMapOf<Long, Contact>()

    var controlTaps = 0
    private val button = HoldChainLayer(test.backgroundScope) {
        detectTapGestures(onTap = { controlTaps++ })
    }

    private val guard = PlayerTouchGuard()
    private val parent = HoldChainLayer(test.backgroundScope) {
        guardPictureContacts(guard) { hud = null }
    }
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
                onBrightness = { levels += it },
                onVolumeFraction = { levels += it },
                onSeekCommit = { seeks += it },
                onHud = { hud = it },
            )
        },
        HoldChainLayer(test.backgroundScope) {
            detectPlayerHoldToSpeed(
                holdSpeedFor = { if (guard.multiple) null else holdSpeed },
                onHoldStart = { speed ->
                    holdStarts += speed
                    guard.endHold = { holdEnds += it }
                },
                onHoldEnd = guard::finishHold,
            )
        },
        HoldChainLayer(test.backgroundScope) {
            detectPlayerPinch(
                enabled = { pinchEnabled },
                guard = guard,
                pictureZoom = pictureZoom,
            )
        },
    )

    fun control(pressed: Boolean) = send(9L, Offset(960f, 50f), pressed)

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
        // A control and the picture are siblings. Only the ancestor gets both contacts.
        // Leave a stationary picture with no event when the control alone changes.
        val all = PointerEvent(changes)
        parent.offer(all, PointerEventPass.Initial)
        if (id == 9L) {
            val controlEvent = PointerEvent(changes.filter { it.id.value == 9L })
            for (pass in PointerEventPass.entries) button.offer(controlEvent, pass)
        } else {
            deliver(PointerEvent(changes.filter { it.id.value != 9L }))
        }
        parent.offer(all, PointerEventPass.Main)
        parent.offer(all, PointerEventPass.Final)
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
