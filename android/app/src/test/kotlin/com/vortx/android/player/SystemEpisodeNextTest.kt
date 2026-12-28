package com.vortx.android.player

import androidx.media3.common.C
import androidx.media3.common.Player
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class SystemEpisodeNextTest {
    private val offer = SystemNextOffer("episode-2", load = 4, seekRevision = 1)

    @Test fun onlyThePublishedCurrentOfferCanDispatchAndOnlyOnce() {
        val requests = mutableListOf<String>()
        val next = SystemEpisodeNext<String>()
        assertFalse(next.dispatch(offer, requests::add))
        val first = next.publish(offer)
        assertSame(first, next.publish(offer))
        assertTrue(next.dispatch(offer, requests::add))
        assertFalse(next.dispatch(offer, requests::add))
        assertEquals(listOf("episode-2"), requests)
    }

    @Test fun queuedCallbacksRecheckDestinationLoadAndSeek() {
        for (stale in listOf(
            offer.copy(episode = "episode-3"),
            offer.copy(load = 5),
            offer.copy(seekRevision = 2),
            null,
        )) {
            val next = SystemEpisodeNext<String>()
            next.publish(offer)
            assertFalse(next.dispatch(stale) { error("A stale command must not call the manual resolver") })
        }
    }

    @Test fun withdrawalAndRepublishGiveTheNotificationANewOffer() {
        val next = SystemEpisodeNext<String>()
        val old = next.publish(offer)
        assertNull(next.publish(null))
        assertFalse(next.dispatch(offer) { error("A withdrawn offer must not dispatch") })
        assertNotSame(old, next.publish(offer))
        next.retire()
        assertNull(next.publish(offer))
        assertFalse(next.dispatch(offer) { error("The disposed session must not be revived") })
    }

    @Test fun transportAcceptsOnlyThePlatformNextSentinelAndExactCommand() {
        assertTrue(isSystemNextSeek(C.INDEX_UNSET, C.TIME_UNSET, Player.COMMAND_SEEK_TO_NEXT))
        assertFalse(isSystemNextSeek(0, C.TIME_UNSET, Player.COMMAND_SEEK_TO_NEXT))
        assertFalse(isSystemNextSeek(C.INDEX_UNSET, 0, Player.COMMAND_SEEK_TO_NEXT))
        assertFalse(isSystemNextSeek(C.INDEX_UNSET, C.TIME_UNSET, Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM))
        assertFalse(isSystemNextSeek(C.INDEX_UNSET, C.TIME_UNSET, Player.COMMAND_SEEK_TO_DEFAULT_POSITION))
    }
}
