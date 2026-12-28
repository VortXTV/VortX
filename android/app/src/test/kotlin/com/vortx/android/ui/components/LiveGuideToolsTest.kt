package com.vortx.android.ui.components

import com.vortx.android.iptv.GuideMatch
import com.vortx.android.iptv.GuideSize
import com.vortx.android.iptv.LiveGuideChannel
import com.vortx.android.iptv.LiveTVStorage
import org.junit.Assert.*
import org.junit.Test

class LiveGuideToolsTest {
    @Test fun onlyTheSizeSurvivesReopeningTheGuide() {
        val values = mutableMapOf<String, String>()
        val storage = object : LiveTVStorage {
            override fun read(key: String) = values[key]
            override fun write(key: String, value: String?) { values[key] = requireNotNull(value) }
            override fun clear() = error("No other settings should be modified")
        }
        val tools = GuideTools(storage)
        assertEquals(GuideSize.STANDARD, tools.size)
        assertFalse(tools.isOpen)
        tools.sizing = true
        assertTrue(tools.isOpen)
        tools.resize(GuideSize.LARGE)
        assertFalse(tools.isOpen)
        tools.findEvents = false
        assertTrue(tools.isOpen)
        tools.selected = GuideMatch(LiveGuideChannel("id", "tv", "Local", null, "private"), null)
        assertEquals(mapOf(GuideSize.KEY to "LARGE"), values)
        val reopened = GuideTools(storage)
        assertEquals(GuideSize.LARGE, reopened.size)
        assertFalse(reopened.isOpen)
        reopened.resize(GuideSize.STANDARD)
        assertEquals(GuideSize.STANDARD, GuideTools(storage).size)
    }
}
