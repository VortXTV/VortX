package com.vortx.android.player.mpv

import org.junit.Assert.*
import org.junit.Test

class MpvReplayTest {
    private val properties = mutableMapOf(
        "command-list" to """[{"name":"frame-step"},{"name":"frame-back-step"}]""",
        "pause" to "yes", "vid" to "1", "seeking" to "no", "paused-for-cache" to "no",
        "sid" to "3", "secondary-sid" to "no", "sub-visibility" to "no",
    )
    private val commands = mutableListOf<List<String>>()
    private val writes = mutableListOf<Pair<String, String>>()
    private fun player() = MpvReplay(properties::get, { name, value ->
        writes += name to value
        properties[name] = value
    }, { commands += it.toList() }, Any())

    @Test fun stepRequiresAnAdvertisedNativeCommandAndAPausedSelectedVideo() {
        val replay = player()
        assertTrue(replay.step(backward = false))
        assertTrue(replay.step(backward = true))
        properties["pause"] = "no"
        assertFalse(replay.step(backward = true))
        properties["pause"] = "yes"
        properties["vid"] = "no"
        assertFalse(replay.step(backward = true))
        properties["vid"] = "1"
        properties["seeking"] = "yes"
        assertFalse(replay.step(backward = false))
        properties["seeking"] = "no"
        properties["command-list"] = """[{"name":"frame-step"}]"""
        assertFalse(player().step(backward = true))
        properties["command-list"] = "[]"
        assertFalse(player().step(backward = false))
        assertEquals(listOf(listOf("frame-step"), listOf("frame-back-step")), commands)
        assertTrue(writes.isEmpty())
    }

    @Test fun onlyTheHeldPrimaryCanBeShownAndNoTrackIsReselectedOrAdded() {
        val replay = player()
        assertNull(replay.show(8) { true })
        assertNull(replay.show(3) { false })
        val first = requireNotNull(replay.show(3) { true })
        assertTrue(first.current())
        replay.end()
        val second = requireNotNull(replay.show(3) { true })
        first.restore()
        assertFalse(first.current())
        assertTrue(second.current())
        second.restore()
        assertEquals(listOf("yes", "no", "yes", "no").map { "sub-visibility" to it }, writes)
        assertTrue(commands.isEmpty())
    }

    @Test fun activeSecondaryChangedPrimaryAndStaleOwnerAreNeverOverwritten() {
        val replay = player()
        properties["secondary-sid"] = "5"
        assertNull(replay.show(3) { true })
        properties["secondary-sid"] = "no"
        val first = requireNotNull(replay.show(3) { true })
        properties["sid"] = "8"
        first.restore()
        assertEquals("yes", properties["sub-visibility"])
        properties["sub-visibility"] = "no"
        var owns = true
        val second = requireNotNull(replay.show(8) { owns })
        owns = false
        second.restore()
        assertEquals("yes", properties["sub-visibility"])
        assertEquals(2, writes.size)
    }
}
