package com.vortx.android.cast

import com.vortx.android.player.PlayerState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CastSessionCoordinatorTest {
    @Test fun receiverVideoEvidenceIsIndependentOfTheAdvertisedContainer() {
        fun read(mime: String?, width: Int, height: Int, capable: Boolean = true) =
            CastVideoOutput.read(capable, mime, width, height)
        assertEquals(CastVideoOutput.AUDIO_ONLY, read(" Audio/MP4; codecs=aac", 1920, 1080))
        assertEquals(CastVideoOutput.AUDIO_ONLY, read("video/mp4", 1920, 1080, false))
        assertEquals(CastVideoOutput.UNREPORTED, read("video/mp4", 0, 0))
        assertEquals(CastVideoOutput.UNREPORTED, read(null, 1920, -1))
        assertEquals(CastVideoOutput.UNREPORTED, read("audio/x-mpegurl", 0, 0))
        assertEquals(CastVideoOutput.VIDEO, read("application/x-mpegURL", 1920, 1080))
    }

    @Test fun onlyAMatchingAudioOnlyReceiptCanRejectOurLoad() {
        val f = Fixture().pending()
        val sender = f.coordinator
        val binding = checkNotNull(sender.binding)
        val audio = status("load-A", 20_000L).copy(output = CastVideoOutput.AUDIO_ONLY)
        assertNull(sender.freshStatus(binding, audio.copy(receipt = "other"), 4L))
        assertTrue(f.failures.isEmpty())
        val stop = checkNotNull(sender.freshStatus(binding, audio, 5L))
        assertFalse(sender.isOwned)
        assertTrue(f.events.isEmpty())
        assertEquals(listOf("owner" to CastFailure.AUDIO_ONLY), f.failures)
        assertFalse(stop.claim(binding, "other", "https://receiver.invalid/file", null, false))
        assertTrue(stop.claim(binding, "load-A", "https://receiver.invalid/file", null, false))
        assertNull(sender.freshStatus(binding, audio, 6L))
        assertEquals(1, f.failures.size)
    }

    @Test fun lostVideoRestoresTheLastVideoPositionAndPauseExactlyOnce() {
        val f = Fixture().pending()
        val sender = f.coordinator
        val binding = checkNotNull(sender.binding)
        val paused = status("load-A", 40_000L).copy(playing = false, paused = true)
        sender.freshStatus(binding, paused, 4L)
        assertTrue(sender.isOwned)
        assertFalse(sender.videoReported)
        sender.freshStatus(binding, paused.copy(output = CastVideoOutput.VIDEO), 5L)
        assertTrue(sender.videoReported)
        assertNotNull(sender.freshStatus(binding, status("load-A", 900_000L).copy(output = CastVideoOutput.AUDIO_ONLY), 6L))
        assertFalse(sender.isOwned)
        assertFalse(sender.videoReported)
        val back = checkNotNull(sender.takeResume("owner"))
        assertEquals(40_000L, back.positionMs)
        assertFalse(back.wantsPlay)
        assertNull(sender.takeResume("owner"))
        assertEquals(listOf("owner" to CastFailure.AUDIO_ONLY), f.failures)
    }

    @Test fun refusingANewSelectionWithdrawsUnsentChoicesButKeepsAcceptedVideo() {
        for (started in listOf(false, true)) {
            val f = Fixture()
            val sender = f.coordinator
            assertTrue(sender.chooseRoute("owner", "A", 0L))
            sender.starting(f.a, "A", 1L)
            val old = if (started) sender.started(f.a, f.ca, "A", 2L, f.a)!! else null
            sender.refuseChoice("other", CastFailure.AUDIO_ONLY)
            if (old != null) assertTrue(sender.preparing(old))
            sender.refuseChoice("owner", CastFailure.AUDIO_ONLY)
            if (old == null) {
                assertNull(sender.started(f.a, f.ca, "A", 3L, f.a))
            } else {
                assertFalse(sender.preparing(old))
                assertFalse(sender.begin(old, "old", 3L, "https://media.invalid/a.mp4"))
            }
            sender.tick(true, 60_000L)
            assertEquals(listOf("owner" to CastFailure.AUDIO_ONLY), f.failures)
            assertTrue(f.events.isEmpty())
        }
        val playing = Fixture().active()
        val sender = playing.coordinator
        val accepted = sender.point
        sender.refuseChoice("owner", CastFailure.AUDIO_ONLY)
        assertTrue(sender.canControl)
        assertEquals(accepted, sender.point)
    }

    @Test fun aSpeakerDetectedDuringPreparationCannotReceiveTheVideoOrRetireANewerSelection() {
        val f = Fixture()
        val failures = mutableListOf<CastFailure>()
        val sender = f.coordinator
        sender.onFailure = { _, reason -> failures += reason }
        fun choose(): CastSessionCoordinator.LoadTicket {
            assertTrue(sender.chooseRoute("owner", "A", 0L))
            sender.starting(f.a, "A", 1L)
            return checkNotNull(sender.started(f.a, f.ca, "A", 2L, f.a))
        }
        val old = choose()
        assertTrue(sender.checkOutput(old, canSendVideo = true))
        assertFalse(sender.checkOutput(old, canSendVideo = false))
        assertFalse(sender.begin(old, "load", 3L, "https://media.invalid/a.mp4"))
        assertEquals(listOf(CastFailure.AUDIO_ONLY), failures)
        val next = choose()
        assertFalse(sender.checkOutput(old, canSendVideo = false))
        assertTrue(sender.checkOutput(next, canSendVideo = true))
        assertTrue(sender.begin(next, "current", 3L, "https://media.invalid/b.mp4"))
        assertEquals(listOf(CastFailure.AUDIO_ONLY), failures)
    }

    @Test fun `a replaced binding forgets the old ticket and its delayed failure`() {
        val f = Fixture()
        val messages = mutableListOf<CastFailure>()
        f.coordinator.onFailure = { _, failure -> messages += failure }
        assertTrue(f.coordinator.chooseRoute("owner", "A", 0L))
        f.coordinator.starting(f.a, "A", 1L)
        val first = f.coordinator.started(f.a, f.ca, "A", 2L, f.a)!!
        f.coordinator.observe(Any(), Any(), "B")
        assertFalse(f.coordinator.preparing(first))
        f.coordinator.tick(true, 60_000L)
        f.coordinator.ended(f.a, failed = true)
        assertTrue("Stale receiver alerts $messages", messages.isEmpty())
    }

    @Test fun `a delayed probe cannot authorise a retired receiver`() {
        val retired = mutableSetOf<String>()
        for (cause in listOf("switch", "stop", "leave", "suspend", "ended", "expired", "replacement", "detach")) {
            val f = Fixture()
            assertTrue(f.coordinator.chooseRoute("owner", "A", 0L))
            f.coordinator.starting(f.a, "A", 1L)
            val ticket = f.coordinator.started(f.a, f.ca, "A", 2L, f.a)!!
            when (cause) {
                "switch" -> f.coordinator.select("other")
                "stop" -> f.coordinator.retire(stopReceiver = true)
                "leave" -> f.coordinator.prepareExit("owner", true)
                "suspend" -> f.coordinator.suspended(f.a, f.ca, 8L)
                "ended" -> f.coordinator.ended(f.a)
                "expired" -> f.coordinator.tick(true, 60_000L)
                "replacement" -> f.coordinator.chooseRoute("owner", "A", 9L)
                "detach" -> f.coordinator.detach()
            }
            if (f.coordinator.begin(ticket, "late", if (cause == "expired") 60_001L else 10L, "https://receiver.invalid/file")) retired += cause
            assertFalse(f.coordinator.isOwned)
            assertTrue(f.events.isEmpty())
        }
        assertTrue("Late LOAD after $retired", retired.isEmpty())
    }

    @Test fun unconfirmedOrRevokedCaptionCannotTakePlaybackFromTheLocalViewer() {
        for (mode in listOf("missing", "wrong", "revoked", "suspended", "valid")) {
            val f = Fixture()
            var selected = true
            val approval = CastCaptionApproval("en") { selected }
            assertTrue(f.coordinator.chooseRoute("owner", "A", 0L, approval))
            f.coordinator.starting(f.a, "A", 1L)
            val ticket = f.coordinator.started(f.a, f.ca, "A", 2L, f.a)!!
            val binding = f.coordinator.binding!!
            assertTrue(f.coordinator.begin(ticket, "load-A", 3L, "https://receiver.invalid/file"))
            if (mode == "revoked") selected = false
            if (mode == "suspended") f.coordinator.suspended(f.a, f.ca, 4L)
            val echo = status("load-A", 90_000L).copy(activeCaptionKey = when (mode) {
                "missing" -> null
                "wrong" -> "fr"
                else -> "en"
            })
            val stop = f.coordinator.freshStatus(binding, echo, 5L)
            if (mode == "valid") {
                assertNull(stop)
                assertTrue(f.coordinator.isOwned)
                assertFalse(f.coordinator.awaitingCaption)
                selected = false
                f.coordinator.freshStatus(binding, echo.copy(activeCaptionKey = null), 6L)
                assertTrue(f.coordinator.isOwned)
                continue
            }
            assertFalse(mode, f.coordinator.isOwned)
            assertTrue(mode, f.events.isEmpty())
            assertNotNull(mode, stop)
            val failure = if (mode == "missing" || mode == "wrong") CastFailure.MEDIA else CastFailure.CAPTION
            assertEquals(listOf("owner" to failure), f.failures)
        }
    }

    @Test fun `an observed foreign session grants neither a load nor media authority`() {
        val f = Fixture()
        f.coordinator.observe(f.a, f.ca, "A")
        assertFalse(f.coordinator.isOwned)
        assertFalse(f.coordinator.canControl)
        f.status(f.coordinator.binding!!, "foreign", 1_900_000L)
        assertNull(f.coordinator.point)
        assertNull(f.coordinator.started(f.a, f.ca, "A", 0L, f.a))
        assertNull(f.coordinator.loadId)
        assertTrue(f.events.isEmpty())
    }

    @Test fun `only the chosen already-connected receiver can consume an explicit handoff`() {
        val f = Fixture()
        f.coordinator.observe(f.a, f.ca, "A")
        assertTrue(f.coordinator.chooseRoute("owner", "A", 0L))
        f.coordinator.starting(f.a, "A", 1L)
        val ticket = f.coordinator.started(f.a, f.ca, "A", 2L, f.a)!!
        assertTrue(f.coordinator.begin(ticket, "load-A", 3L, "https://receiver.invalid/file"))
        assertFalse(f.coordinator.isOwned)
        f.status(f.coordinator.binding!!, "load-A", 300_000L)
        assertTrue(f.coordinator.isOwned)
        assertEquals(300_000L, f.coordinator.point!!.positionMs)
        assertFalse(f.coordinator.begin(ticket, "second-load", 4L, "https://receiver.invalid/file"))
    }

    @Test fun `first suspension expires even without a resuming callback and repeats cannot extend it`() {
        val f = Fixture().active()
        f.coordinator.suspended(f.a, f.ca, 100L)
        f.coordinator.suspended(f.a, f.ca, 10_000L)
        f.coordinator.resuming(f.a, f.ca, "A", 14_000L)
        assertTrue(f.coordinator.isOwned) // The local CAST blocker remains until the bounded retirement.
        assertFalse(f.coordinator.canControl)
        assertNull(f.coordinator.tick(true, 15_100L))
        assertFalse(f.coordinator.isOwned) // The production adapter publishes this to release CAST.
        assertFalse(f.coordinator.isPlaying)
        assertNull(f.coordinator.takeResume("another-owner"))
        assertEquals(300_000L, f.coordinator.takeResume("owner")!!.positionMs)
    }

    @Test fun `same-client cached UUID and near-end extrapolation cannot restore resume authority`() {
        val f = Fixture().active()
        val before = f.coordinator.point
        f.coordinator.suspended(f.a, f.ca, 100L)
        val cachedNearEnd = status("load-A", 1_999_000L)
        f.coordinator.resumed(f.a, f.ca, "A", 200L, f.a)
        // A bind/read/progress tick may see cachedNearEnd, but none is a received-status event.
        assertEquals("load-A", cachedNearEnd.receipt)
        repeat(10) { f.coordinator.tick(true, 300L + it) }
        assertFalse(f.coordinator.canControl)
        assertFalse(f.coordinator.isPlaying)
        assertEquals(before, f.coordinator.point)
        f.coordinator.tick(true, 15_100L)
        assertFalse(f.coordinator.isOwned)
        assertEquals(before, f.coordinator.confirmed("owner"))
    }

    @Test fun `a fresh matching post-resume status restores authority in its exact epoch`() {
        val f = Fixture().active()
        val oldBinding = f.coordinator.binding!!
        f.coordinator.suspended(f.a, f.ca, 100L)
        f.coordinator.resumed(f.a, f.ca, "A", 200L, f.a)
        f.status(oldBinding, "load-A", 1_999_000L, now = 300L)
        assertFalse(f.coordinator.canControl)
        f.status(f.coordinator.binding!!, "load-A", 360_000L, now = 400L)
        assertTrue(f.coordinator.canControl)
        assertTrue(f.coordinator.isPlaying)
        assertEquals(360_000L, f.coordinator.point!!.positionMs)
    }

    @Test fun `fresh paused resumed status stays paused and foreign or ended status retires authority`() {
        for (kind in listOf("paused", "foreign", "ended")) {
            val f = Fixture().active()
            f.coordinator.suspended(f.a, f.ca, 100L)
            f.coordinator.resumed(f.a, f.ca, "A", 200L, f.a)
            val received = when (kind) {
                "paused" -> status("load-A", 330_000L).copy(playing = false, paused = true)
                "foreign" -> status("foreign", 1_999_000L)
                else -> status("load-A", 1_999_000L).copy(playing = false)
            }
            f.coordinator.freshStatus(f.coordinator.binding!!, received, 300L)
            assertFalse(kind, f.coordinator.isPlaying)
            if (kind == "paused") {
                assertTrue(f.coordinator.canControl)
                assertEquals(330_000L, f.coordinator.point!!.positionMs)
            } else {
                assertFalse(f.coordinator.isOwned)
                assertEquals(300_000L, f.coordinator.confirmed("owner")!!.positionMs)
            }
        }
    }

    @Test fun `fresh status during reconnection is retained but cannot admit before resumed`() {
        val f = Fixture().active()
        f.coordinator.suspended(f.a, f.ca, 100L)
        f.status(f.coordinator.binding!!, "load-A", 350_000L, now = 200L)
        assertFalse(f.coordinator.canControl)
        assertEquals(300_000L, f.coordinator.point!!.positionMs)
        f.coordinator.resumed(f.a, f.ca, "A", 300L, f.a)
        assertTrue(f.coordinator.canControl)
        assertEquals(350_000L, f.coordinator.point!!.positionMs)
    }

    @Test fun `a replacement resume client needs its own post-suspension receipt`() {
        val f = Fixture().active()
        f.coordinator.suspended(f.a, f.ca, 100L)
        val old = f.coordinator.binding!!
        val replacementSession = Any()
        val replacementClient = Any()
        f.coordinator.resuming(replacementSession, replacementClient, "A", 200L)
        f.coordinator.resumed(replacementSession, replacementClient, "A", 300L, replacementSession)
        f.status(old, "load-A", 1_999_000L, now = 400L)
        assertFalse(f.coordinator.canControl)
        f.status(f.coordinator.binding!!, "load-A", 400_000L, now = 500L)
        assertTrue(f.coordinator.canControl)
        assertEquals(400_000L, f.coordinator.point!!.positionMs)
    }

    @Test fun `replacement pair cannot inherit an earlier resumed callback in the same attempt`() {
        for (sameSession in listOf(true, false)) {
            val f = Fixture().active()
            f.coordinator.suspended(f.a, f.ca, 100L)
            f.coordinator.resumed(f.a, f.ca, "A", 200L, f.a)
            val earlier = f.coordinator.binding!!
            val session = if (sameSession) f.a else Any()
            val client = Any()
            f.coordinator.resuming(session, client, "A", 300L)
            val replacement = f.coordinator.binding!!
            assertFalse(earlier.same(replacement))
            f.status(replacement, "load-A", 350_000L, now = 400L)
            assertFalse("sameSession=$sameSession", f.coordinator.canControl)
            assertEquals(300_000L, f.coordinator.point!!.positionMs)
            // Exact-pair status may be retained, but only this pair's actual resumed admits it.
            f.coordinator.resumed(session, client, "A", 500L, session)
            assertTrue("sameSession=$sameSession", f.coordinator.canControl)
            assertEquals(350_000L, f.coordinator.point!!.positionMs)
            assertEquals("load-A", f.coordinator.loadId)
        }
    }

    @Test fun `repeated resuming retires readiness without extending the first deadline`() {
        val f = Fixture().active()
        f.coordinator.suspended(f.a, f.ca, 100L)
        f.coordinator.resumed(f.a, f.ca, "A", 200L, f.a)
        f.coordinator.resuming(f.a, f.ca, "A", 14_000L)
        f.status(f.coordinator.binding!!, "load-A", 350_000L, now = 14_001L)
        assertFalse(f.coordinator.canControl)
        assertEquals(300_000L, f.coordinator.point!!.positionMs)
        assertNull(f.coordinator.tick(true, 15_100L)) // Reconnect expiry returns locally without STOP.
        assertFalse(f.coordinator.isOwned)
        assertEquals(300_000L, f.coordinator.takeResume("owner")!!.positionMs)
    }

    @Test fun `repeated real suspension retires both earlier readiness and earlier proof`() {
        for (proofBeforeSecondSuspend in listOf(true, false)) {
            val f = Fixture().active()
            f.coordinator.suspended(f.a, f.ca, 100L)
            if (proofBeforeSecondSuspend) {
                f.status(f.coordinator.binding!!, "load-A", 350_000L, now = 200L)
            } else {
                f.coordinator.resumed(f.a, f.ca, "A", 200L, f.a)
            }
            f.coordinator.suspended(f.a, f.ca, 300L)
            if (proofBeforeSecondSuspend) {
                f.coordinator.resumed(f.a, f.ca, "A", 400L, f.a)
            } else {
                f.status(f.coordinator.binding!!, "load-A", 360_000L, now = 400L)
            }
            assertFalse("proofBeforeSecondSuspend=$proofBeforeSecondSuspend", f.coordinator.canControl)
            assertEquals(300_000L, f.coordinator.point!!.positionMs)
            if (proofBeforeSecondSuspend) {
                f.status(f.coordinator.binding!!, "load-A", 370_000L, now = 500L)
                assertEquals(370_000L, f.coordinator.point!!.positionMs)
            } else {
                f.coordinator.resumed(f.a, f.ca, "A", 500L, f.a)
                assertEquals(360_000L, f.coordinator.point!!.positionMs)
            }
            assertTrue(f.coordinator.canControl)
        }
    }

    @Test fun `a different current receiver resume retires old ownership without adopting foreign media`() {
        val f = Fixture().active()
        assertNull(f.coordinator.resumed(f.b, f.cb, "B", 100L, f.b))
        assertFalse(f.coordinator.isOwned)
        assertFalse(f.coordinator.canControl)
        assertEquals(300_000L, f.coordinator.takeResume("owner")!!.positionMs)
        assertTrue(f.coordinator.binding!!.session === f.b)
    }

    @Test fun `chosen B grant survives both outgoing A teardown callback orders owned and foreign`() {
        for (ownedA in listOf(false, true)) for (startingFirst in listOf(false, true)) {
            val f = if (ownedA) Fixture().active() else Fixture().also { it.coordinator.observe(it.a, it.ca, "A") }
            val oldBinding = f.coordinator.binding!!
            assertTrue(f.coordinator.chooseRoute("owner", "B", 100L))
            if (startingFirst) f.coordinator.starting(f.b, "B", 200L)
            f.coordinator.ended(f.a)
            if (!startingFirst) f.coordinator.starting(f.b, "B", 300L)
            val ticket = f.coordinator.started(f.b, f.cb, "B", 400L, f.b)
            assertNotNull("owned=$ownedA startingFirst=$startingFirst", ticket)
            assertTrue(f.coordinator.begin(ticket!!, "load-B", 500L, "https://receiver.invalid/file"))
            val boundB = f.coordinator.binding!!
            f.coordinator.ended(f.a)
            assertNull(f.coordinator.started(f.a, f.ca, "A", 600L, f.b))
            f.status(oldBinding, "load-A", 1_999_000L, now = 700L)
            assertEquals("load-B", f.coordinator.loadId)
            f.status(boundB, "load-B", 0L, now = 800L)
            assertTrue(f.coordinator.isOwned)
            assertEquals(0L, f.coordinator.point!!.positionMs)
        }
    }

    @Test fun `wrong route or unrelated session cannot consume the pending selected route grant`() {
        val f = Fixture()
        assertTrue(f.coordinator.chooseRoute("owner", "B", 0L))
        f.coordinator.starting(f.a, "A", 100L)
        assertNull(f.coordinator.started(f.a, f.ca, "A", 200L, f.a))
        f.coordinator.starting(f.b, "B", 300L)
        assertNull(f.coordinator.started(f.b, f.cb, "B", 400L, f.a))
        assertNotNull(f.coordinator.started(f.b, f.cb, "B", 500L, f.b))
    }

    @Test fun `intentional continuation exit precedes admission invalidation and never requests stop`() {
        val f = Fixture().active()
        val old = f.coordinator.binding!!
        f.coordinator.leavePlayer("owner") // The real host invokes this before playerExitRequested.
        val writesAtExit = f.events.size
        assertFalse(f.coordinator.isOwned)
        assertNull(f.coordinator.tick(false, 1_000L))
        f.status(old, "load-A", 1_999_000L, now = 1_001L)
        f.coordinator.detach()
        assertEquals(writesAtExit, f.events.size)
        assertEquals(300_000L, f.coordinator.confirmed("owner")!!.positionMs)
    }

    @Test fun `account or source revocation remains distinct from intentional continuation`() {
        val account = Fixture().active()
        assertNotNull(account.coordinator.tick(false, 100L))
        assertFalse(account.coordinator.isOwned)
        val source = Fixture().active()
        assertNotNull(source.coordinator.select("other-episode"))
        assertFalse(source.coordinator.isOwned)
        assertNull(source.coordinator.confirmed("other-episode"))
    }

    @Test fun repeatedReceiverPressesUseThePendingTargetButOnlyPublishTheConfirmedPoint() {
        val f = Fixture().active()
        val session = f.coordinator
        fun press(delta: Long, now: Long): Long? = session.relativeTarget(delta)?.let { session.seek(it, now) }
        assertEquals(310_000L, press(10_000L, 10L))
        assertEquals(320_000L, press(10_000L, 20L))
        f.status(session.binding!!, "load-A", 310_000L, now = 30L)
        assertEquals(300_000L, session.point!!.positionMs)
        assertEquals(330_000L, press(10_000L, 40L))
        f.status(session.binding!!, "load-A", 330_100L, now = 50L)
        assertEquals(320_100L, press(-10_000L, 60L))
        assertEquals(2_000_000L, press(Long.MAX_VALUE, 70L))
        assertEquals(0L, press(Long.MIN_VALUE, 80L))
        session.retire(false)
        assertNull(session.relativeTarget(10_000))
        assertEquals(330_100L, session.takeResume("owner")!!.positionMs)
    }

    @Test fun `unconfirmed near-end seek is never the final history or local resume point`() {
        val f = Fixture().active()
        assertEquals(1_999_000L, f.coordinator.seek(1_999_000L, 100L))
        f.status(f.coordinator.binding!!, "load-A", 301_000L, now = 200L)
        assertFalse(f.coordinator.isPlaying)
        assertEquals(300_000L, f.coordinator.point!!.positionMs)
        f.coordinator.retire(false)
        assertEquals(300_000L, f.coordinator.takeResume("owner")!!.positionMs)
        assertEquals(300_000L, f.events.last().point!!.positionMs)
    }

    @Test fun `confirmed rewind to zero remains a valid final point and exact owner resume`() {
        val f = Fixture().active()
        f.coordinator.seek(0L, 100L)
        f.status(f.coordinator.binding!!, "load-A", 0L, now = 200L)
        f.coordinator.retire(false)
        assertNull(f.coordinator.takeResume("other-owner"))
        assertEquals(0L, f.coordinator.takeResume("owner")!!.positionMs)
        assertEquals(0L, f.coordinator.confirmed("owner")!!.positionMs)
    }

    @Test fun `same URL episode replacement and expired grants cannot inherit old proof`() {
        val f = Fixture().active()
        val old = f.coordinator.binding!!
        f.coordinator.select("same-url-other-episode")
        assertNull(f.coordinator.takeResume("owner"))
        f.status(old, "load-A", 1_999_000L, now = 100L)
        assertFalse(f.coordinator.isOwned)
        assertTrue(f.coordinator.chooseRoute("same-url-other-episode", "B", 200L))
        f.coordinator.starting(f.b, "B", 60_201L)
        assertNull(f.coordinator.started(f.b, f.cb, "B", 60_202L, f.b))
        assertNull(f.coordinator.confirmed("same-url-other-episode"))
    }

    @Test fun `foreign and idle transitional status before first echo preserve one pending explicit load`() {
        val f = Fixture()
        f.coordinator.observe(f.a, f.ca, "A") // The selected receiver was already playing foreign media.
        assertTrue(f.coordinator.chooseRoute("owner", "A", 0L))
        f.coordinator.starting(f.a, "A", 1L)
        val ticket = f.coordinator.started(f.a, f.ca, "A", 2L, f.a)!!
        assertTrue(f.coordinator.begin(ticket, "new-load", 3L, "https://receiver.invalid/file"))
        val binding = f.coordinator.binding!!
        f.status(binding, "foreign-old-load", 1_999_000L, now = 4L)
        f.coordinator.freshStatus(binding, status("foreign-old-load", 0L).copy(playing = false), 5L)
        f.coordinator.freshStatus(binding, status("new-load", 0L).copy(playing = false), 6L)
        assertEquals("new-load", f.coordinator.loadId)
        assertFalse(f.coordinator.isOwned)
        assertFalse(f.coordinator.canControl)
        assertFalse(f.coordinator.isPlaying)
        assertTrue(f.events.isEmpty())
        assertFalse(f.coordinator.begin(ticket, "duplicate-request", 7L, "https://receiver.invalid/file"))
        f.status(binding, "new-load", 60_000L, now = 8L)
        assertTrue(f.coordinator.isOwned)
        assertEquals("new-load", f.coordinator.loadId)
        assertEquals(60_000L, f.coordinator.point!!.positionMs)
        f.status(binding, "foreign-replacement", 1_999_000L, now = 9L)
        assertFalse(f.coordinator.isOwned) // Foreign status still retires an already-confirmed load.
        assertEquals(60_000L, f.coordinator.confirmed("owner")!!.positionMs)
    }

    @Test fun `unconfirmed load still ends on explicit failure revoked owner or bounded expiry`() {
        for (resolution in listOf("failure", "revoked", "timeout")) {
            val f = Fixture()
            assertTrue(f.coordinator.chooseRoute("owner", "A", 0L))
            f.coordinator.starting(f.a, "A", 1L)
            val ticket = f.coordinator.started(f.a, f.ca, "A", 2L, f.a)!!
            assertTrue(f.coordinator.begin(ticket, "pending", 3L, "https://receiver.invalid/file"))
            val binding = f.coordinator.binding!!
            f.status(binding, "old", 1_999_000L, now = 4L)
            val stop = when (resolution) {
                "failure" -> f.coordinator.retire(stopReceiver = true) // actual SDK result-failure path
                "revoked" -> f.coordinator.tick(false, 100L)
                else -> f.coordinator.tick(true, 60_003L)
            }
            assertNotNull(resolution, stop)
            assertNull(f.coordinator.loadId)
            assertFalse(f.coordinator.isOwned)
            f.status(binding, "pending", 1_999_000L, now = 60_004L)
            assertFalse(f.coordinator.isOwned)
            assertTrue(f.events.none { it.point != null })
        }
    }

    @Test fun `buffering and load acceptance alone leave the local player and timeline untouched`() {
        for (paused in listOf(false, true)) {
            val f = Fixture().pending()
            val binding = f.coordinator.binding!!
            f.coordinator.freshStatus(binding, status("load-A", 1_990_000L).copy(playing = false, buffering = true), 4L)
            assertFalse(f.coordinator.isOwned)
            assertFalse(f.coordinator.canControl)
            assertTrue(f.events.isEmpty())
            f.coordinator.freshStatus(binding, status("load-A", 250L).copy(playing = !paused, paused = paused), 5L)
            assertTrue(f.coordinator.isOwned)
            assertEquals(paused, f.coordinator.isPaused)
            assertEquals(250L, f.events.single().point!!.positionMs)
            assertNull(f.coordinator.failLoad(binding, "load-A")) // stale SDK result after playback
            assertTrue(f.failures.isEmpty())
        }
    }

    @Test fun `route failure timeout and rejected media explain only the current attempt once`() {
        val connect = Fixture()
        assertTrue(connect.coordinator.chooseRoute("owner", "A", 0L))
        connect.coordinator.starting(connect.a, "A", 1L)
        connect.coordinator.ended(connect.b)
        assertTrue(connect.failures.isEmpty())
        connect.coordinator.ended(connect.a)
        assertEquals(listOf("owner" to CastFailure.CONNECTION), connect.failures)
        val timeout = Fixture()
        assertTrue(timeout.coordinator.chooseRoute("owner", "A", 0L))
        timeout.coordinator.tick(true, 60_001L)
        assertEquals(listOf("owner" to CastFailure.TIMEOUT), timeout.failures)

        for (mode in listOf("timeout", "callback", "idle-error", "exit", "revoked", "replacement")) {
            val f = Fixture().pending()
            val binding = f.coordinator.binding!!
            val error = status("load-A", 0L).copy(playing = false, failed = true)
            f.coordinator.freshStatus(binding, error.copy(receipt = "foreign"), 4L)
            assertNull(f.coordinator.failLoad(binding.copy(epoch = 999L), "load-A"))
            assertTrue(f.failures.isEmpty())
            when (mode) {
                "timeout" -> assertNotNull(f.coordinator.tick(true, 60_003L))
                "callback" -> assertNotNull(f.coordinator.failLoad(binding, "load-A"))
                "idle-error" -> f.coordinator.freshStatus(binding, error, 5L)
                "exit" -> assertNotNull(f.coordinator.prepareExit("owner", true))
                "revoked" -> f.coordinator.tick(false, 5L)
                else -> f.coordinator.select("new-owner")
            }
            assertNull(f.coordinator.failLoad(binding, "load-A"))
            f.coordinator.freshStatus(binding, status("load-A", 500L), 60_004L)
            assertFalse(mode, f.coordinator.isOwned)
            assertTrue(mode, f.events.isEmpty())
            when (mode) {
                "timeout" -> assertEquals(listOf("owner" to CastFailure.TIMEOUT), f.failures)
                "callback", "idle-error" -> assertEquals(listOf("owner" to CastFailure.MEDIA), f.failures)
                else -> assertTrue(mode, f.failures.isEmpty())
            }
        }
    }

    @Test fun `caption permission belongs to one chooser action and must still match at LOAD`() {
        val f = Fixture()
        var selected = "en"
        val approval = CastCaptionApproval("en") { selected == "en" }
        assertTrue(f.coordinator.chooseRoute("owner", "A", 0L, approval))
        f.coordinator.starting(f.a, "A", 1L)
        val first = f.coordinator.started(f.a, f.ca, "A", 2L, f.a)!!
        assertEquals("en", first.caption?.currentKey())
        selected = "es"
        assertNull(first.caption?.currentKey())
        assertTrue(f.coordinator.chooseRoute("owner", "B", 3L))
        assertFalse(f.coordinator.begin(first, "stale", 4L, "https://receiver.invalid/file"))
        f.coordinator.starting(f.b, "B", 5L)
        assertNull(f.coordinator.started(f.b, f.cb, "B", 6L, f.b)!!.caption)
    }

    @Test fun `timed out LOAD stops its own late echo once without taking the player or history`() {
        val f = Fixture().pending()
        val binding = f.coordinator.binding!!
        val expired = f.coordinator.tick(true, 60_003L)!!
        assertFalse(expired.claim(binding, "load-A", "https://receiver.invalid/file", null, true))
        assertFalse(expired.claim(binding, "load-A", "https://receiver.invalid/other", null, false))
        assertFalse(expired.claim(binding, "load-A", "https://receiver.invalid/file", "https://receiver.invalid/other", false))
        assertFalse(expired.issued)
        assertFalse(expired.claim(binding, null, "https://receiver.invalid/file", null, false))
        assertFalse(expired.claim(binding, "other-media", "https://receiver.invalid/file", null, false))
        val late = status("load-A", 1_999_000L)
        assertNull(f.coordinator.freshStatus(binding, status("foreign", 100L), 60_004L))
        for (other in listOf(binding.copy(session = Any()), binding.copy(client = Any()),
            binding.copy(route = "B"), binding.copy(epoch = 900L))) {
            assertFalse(expired.claim(other, "load-A", "https://receiver.invalid/file", null, false))
            assertNull(f.coordinator.freshStatus(other, late, 60_005L))
        }
        val stop = f.coordinator.freshStatus(binding, late, 60_006L)!!
        assertFalse(stop.claim(binding, "foreign", "https://receiver.invalid/file", null, false)) // Media changed again before the SDK call.
        assertTrue(f.coordinator.freshStatus(binding, late, 60_007L)!!.claim(binding, "load-A", "https://receiver.invalid/file", null, false))
        assertFalse(expired.claim(binding, "load-A", "https://receiver.invalid/file", null, false))
        assertNull(f.coordinator.freshStatus(binding, late, 60_008L))
        assertFalse(f.coordinator.isOwned)
        assertNull(f.coordinator.takeResume("owner"))
        assertTrue(f.events.isEmpty())
        assertEquals(listOf("owner" to CastFailure.TIMEOUT), f.failures)
    }

    @Test fun `late stop expires and cannot claim a replacement binding or a new load`() {
        for (mode in listOf("expiry", "replacement", "retry", "immediate")) {
            val f = Fixture().pending()
            val binding = f.coordinator.binding!!
            val stop = f.coordinator.tick(true, 60_003L)!!
            val late = status("load-A", 1_999_000L)
            when (mode) {
                "expiry" -> assertNull(f.coordinator.freshStatus(binding, late, 120_003L))
                "replacement" -> {
                    f.coordinator.observe(f.b, f.cb, "B")
                    assertNull(f.coordinator.freshStatus(binding, late, 60_004L))
                    assertNull(f.coordinator.freshStatus(f.coordinator.binding!!, late, 60_004L))
                }
                "retry" -> {
                    assertTrue(f.coordinator.chooseRoute("owner", "A", 60_004L))
                    f.coordinator.starting(f.a, "A", 60_005L)
                    val ticket = f.coordinator.started(f.a, f.ca, "A", 60_006L, f.a)!!
                    assertTrue(f.coordinator.begin(ticket, "retry", 60_007L, "https://receiver.invalid/file"))
                    val old = f.coordinator.freshStatus(binding, late, 60_008L)!!
                    assertFalse(old.claim(binding, "retry", "https://receiver.invalid/file", null, false))
                    assertTrue(old.claim(binding, "load-A", "https://receiver.invalid/file", null, false))
                    f.status(binding, "retry", 400L, now = 60_009L)
                    assertNull(f.coordinator.freshStatus(binding, late, 60_010L))
                    assertTrue(f.coordinator.isOwned)
                    assertEquals(400L, f.events.single().point!!.positionMs)
                }
                "immediate" -> {
                    assertTrue(stop.claim(binding, "load-A", "https://receiver.invalid/file", null, false))
                    assertNull(f.coordinator.freshStatus(binding, late, 60_004L))
                }
            }
        }
    }

    @Test fun `a VOD clock past duration cannot overwrite a confirmed pause and DVR positions remain independent`() {
        for (live in listOf(false, true)) {
            val f = Fixture().pending(isLive = live)
            val binding = f.coordinator.binding!!
            f.coordinator.freshStatus(binding, status("load-A", 304_000L).copy(playing = false, paused = true), 4L)
            f.status(binding, "load-A", 2_900_000L)
            f.coordinator.retire(true)
            val result = f.coordinator.takeResume("owner")!!
            assertEquals(if (live) 2_900_000L else 304_000L, result.positionMs)
            assertEquals(live, result.wantsPlay)
            assertEquals(result.positionMs, f.events.last().point?.positionMs)
        }
    }

    @Test fun `handback keeps one accepted clock and transport through buffering and unconfirmed seeks`() {
        val f = Fixture().active()
        val binding = f.coordinator.binding!!
        val paused = status("load-A", 304_000L).copy(playing = false, paused = true)
        f.coordinator.freshStatus(binding, paused, 11L)
        f.coordinator.freshStatus(binding, status("load-A", 305_000L).copy(buffering = true), 12L)
        f.coordinator.seek(900_000L, 13L)
        f.status(binding, "load-A", 310_000L, 14L)
        f.coordinator.suspended(f.a, f.ca, 15L)
        assertEquals(false, f.coordinator.point?.playing)
        f.coordinator.retire(true)
        assertNull(f.coordinator.takeResume("other"))
        val result = f.coordinator.takeResume("owner")!!
        assertFalse(result.wantsPlay)
        assertEquals(304_000L, result.positionMs)
        assertNull(f.coordinator.takeResume("owner"))
    }

    @Test fun `startup and idle cannot authorise a handback or replace a confirmed pause`() {
        for (confirmed in listOf(false, true)) {
            val f = Fixture().pending()
            val binding = f.coordinator.binding!!
            val idle = status("load-A", 999_000L).copy(playing = false)
            if (confirmed) f.coordinator.freshStatus(binding, idle.copy(positionMs = 0, paused = true), 4L)
            f.coordinator.freshStatus(binding, idle.copy(buffering = true), 5L)
            f.coordinator.freshStatus(binding, idle, 6L)
            f.coordinator.retire(false)
            val handback = f.coordinator.takeResume("owner")
            if (confirmed) {
                assertFalse(handback!!.wantsPlay)
                assertEquals(0L, handback.positionMs)
            } else assertNull(handback)
        }
    }

    @Test fun `confirmed successor cannot inherit a previous receipt when its clock is invalid`() {
        val f = Fixture().active()
        f.coordinator.retire(true)
        assertTrue(f.coordinator.chooseRoute("owner", "B", 20L))
        f.coordinator.starting(f.b, "B", 21L)
        val ticket = f.coordinator.started(f.b, f.cb, "B", 22L, f.b)!!
        assertTrue(f.coordinator.begin(ticket, "load-B", 23L, "https://receiver.invalid/file"))
        f.coordinator.freshStatus(ticket.binding, status("load-B", -1L), 24L)
        f.coordinator.retire(true)
        assertNull(f.coordinator.takeResume("owner"))
    }

    @Test fun deniedRouteIsDistinctFromUnavailableOrAlreadyDismissed() {
        val f = Fixture()
        val c = f.coordinator
        c.routeFailed("owner", "A", SecurityException())
        assertTrue(f.failures.isEmpty())
        assertTrue(c.chooseRoute("owner", "A", 1L))
        c.routeFailed("owner", "A", SecurityException())
        assertTrue(c.chooseRoute("owner", "B", 2L))
        c.routeFailed("owner", "B", IllegalStateException())
        assertNull(c.tick(true, 90_000L))
        assertEquals(listOf(CastFailure.PERMISSION, CastFailure.CONNECTION), f.failures.map { it.second })
    }

    @Test fun settledPictureInPictureSeekBeforeFirstEchoStillSupersedesLoad() {
        for (viaTick in listOf(false, true)) {
            var state = PlayerState(positionMs = 300_000L, seekRevision = 7L)
            val start = checkNotNull(state.castSeekStamp(3L))
            val f = Fixture().pending(localStart = CastLocalStart(true) { state.castSeekStamp(3L) == start })
            val c = f.coordinator
            val binding = c.binding!!
            val echo = status("load-A", 301_000L)
            assertNull(c.freshStatus(binding, echo.copy(playing = false, buffering = true), 4L))

            // PiP calls engine.seekBy directly. Both native callbacks can finish between Cast reads.
            state = state.copy(seekPending = true, seekRevision = 8L)
            assertNull(state.castSeekStamp(3L))
            state = state.copy(seekPending = false, positionMs = 310_000L, seekLandingMs = 310_000L)
            val stop = checkNotNull(if (viaTick) c.tick(true, 5L) else c.freshStatus(binding, echo, 5L))
            assertTrue(stop.claim(binding, "load-A", "https://receiver.invalid/file", null, false))
            assertNull(c.freshStatus(binding, echo, 6L))
            assertFalse(c.isOwned)
            assertNull(c.takeResume("owner"))
            assertTrue(f.events.isEmpty())
            assertTrue(f.failures.isEmpty())
        }
    }

    @Test fun ordinaryLocalClockMovementCannotInvalidateTheCastStart() {
        var state = PlayerState(positionMs = 300_000L, seekRevision = 7L)
        val stamp = checkNotNull(state.castSeekStamp(3L))
        assertFalse(stamp == state.castSeekStamp(4L))
        val f = Fixture().pending(localStart = CastLocalStart(true) { state.castSeekStamp(3L) == stamp })
        state = state.copy(positionMs = 301_000L)
        val c = f.coordinator
        assertNull(c.tick(true, 4L))
        assertNull(c.freshStatus(c.binding!!, status("load-A", 300_000L), 5L))
        assertTrue(c.isOwned)
        assertEquals(300_000L, c.point?.positionMs)
    }

    @Test fun localPauseOrSeekWinsWhileTheReceiverIsPreparing() {
        for (pause in listOf(false, true)) for (viaTick in listOf(false, true)) {
            val initial = Any()
            var intent = initial
            var seekRevision = 3L
            val start = CastLocalStart(autoplay = true) { intent === initial && seekRevision == 3L }
            val f = Fixture().pending(localStart = start)
            val c = f.coordinator
            val binding = c.binding!!
            val echo = status("load-A", 300_000L)
            assertNull(c.freshStatus(binding, echo.copy(playing = false, buffering = true), 4L))
            if (pause) intent = Any() else seekRevision++
            val stop = checkNotNull(if (viaTick) c.tick(true, 5L) else c.freshStatus(binding, echo, 5L))
            assertFalse(stop.claim(binding, "unrelated", "https://receiver.invalid/file", null, false))
            assertTrue(stop.claim(binding, "load-A", "https://receiver.invalid/file", null, false))
            assertNull(c.freshStatus(binding, echo, 6L))
            assertFalse(c.isOwned)
            assertNull(c.takeResume("owner"))
            assertTrue(f.events.isEmpty())
            assertTrue(f.failures.isEmpty())
        }
    }

    @Test fun receiverMustHonourAPausedLoadButCanResumeAfterAcceptance() {
        var unchanged = true
        val start = CastLocalStart(autoplay = false) { unchanged }
        val echo = status("load-A", 300_000L)
        val rejected = Fixture().pending(localStart = start)
        val r = rejected.coordinator
        assertNotNull(r.freshStatus(r.binding!!, echo, 4L))
        assertFalse(r.isOwned)
        assertNull(r.takeResume("owner"))
        assertTrue(rejected.events.isEmpty())
        assertEquals(CastFailure.PAUSED_START, rejected.failures.single().second)

        val accepted = Fixture().pending(localStart = start)
        val c = accepted.coordinator
        assertNull(c.freshStatus(c.binding!!, echo.copy(playing = false, paused = true), 4L))
        assertTrue(c.isOwned)
        unchanged = false
        assertNull(c.tick(true, 5L))
        assertNull(c.freshStatus(c.binding!!, echo.copy(positionMs = 301_000L), 6L))
        assertTrue(c.isPlaying)
        assertTrue(accepted.failures.isEmpty())
    }

    @Test fun restrictedCommandsStayIndependentAndNeverArmASeekTimeout() {
        val f = Fixture().active()
        val c = f.coordinator
        val echo = status("load-A", 300_000L)
        c.freshStatus(c.binding!!, echo.copy(supportsPause = false), 5L)
        assertFalse(c.canTogglePlayback)
        assertEquals(310_000L, c.relativeTarget(10_000L))
        c.freshStatus(c.binding!!, echo.copy(supportsSeek = false), 6L)
        assertTrue(c.canTogglePlayback)
        assertNull(c.relativeTarget(10_000L))
        assertNull(c.seek(310_000L, 7L))
        assertNull(c.tick(true, 60_000L))
        assertTrue(c.isOwned)
        assertTrue(f.failures.isEmpty())
        c.freshStatus(c.binding!!, echo, 60_001L)
        assertEquals(310_000L, c.seek(310_000L, 60_002L))
    }

    private class Fixture {
        val events = mutableListOf<CastTimelineUpdate>()
        val failures = mutableListOf<Pair<String, CastFailure>>()
        val coordinator = CastSessionCoordinator { events += it }.also { coordinator ->
            coordinator.onFailure = { owner, reason -> failures += owner to reason }
        }
        val a = Any(); val ca = Any(); val b = Any(); val cb = Any()
        init { coordinator.select("owner") }
        fun pending(isLive: Boolean = false, localStart: CastLocalStart? = null): Fixture {
            check(coordinator.chooseRoute("owner", "A", 0L))
            coordinator.starting(a, "A", 1L)
            check(coordinator.begin(coordinator.started(a, ca, "A", 2L, a)!!, "load-A", 3L,
                "https://receiver.invalid/file", isLive = isLive, localStart = localStart))
            return this
        }
        fun active(): Fixture {
            pending()
            status(coordinator.binding!!, "load-A", 300_000L, now = 4L)
            return this
        }
        fun status(binding: CastSessionCoordinator.Binding, id: String, position: Long, now: Long = 10L) {
            coordinator.freshStatus(binding, CastSessionCoordinatorTest.status(id, position), now)
        }
    }
    companion object {
        private fun status(id: String, position: Long) = CastSessionCoordinator.Status(id, position, 2_000_000L,
            playing = true, paused = false, buffering = false, supportsPause = true, supportsSeek = true)
    }
}
