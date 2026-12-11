package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.UsenetReleaseMemory
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A row's release label ("Unavailable", "Played fine") is part of what the source list renders. A label-only
 * change (a release played, nothing reordered) must still reach Compose, so the list state carries the release
 * memory it was ranked with, and the rows read their label from that state rather than a global the UI cannot
 * observe.
 */
class SourceListVerdictLabelsTest {
    private val first = StreamSource(id = "first", addon = "Usenet", title = "2160p WEB-DL",
        nzbUrl = "https://indexer.example.invalid/api?t=get&id=first&apikey=KEY")
    private val second = StreamSource(id = "second", addon = "Usenet", title = "1080p WEB-DL",
        nzbUrl = "https://indexer.example.invalid/api?t=get&id=second&apikey=KEY")

    private fun played(): UsenetReleaseMemory.Snapshot {
        var saved: String? = null
        val memory = UsenetReleaseMemory(object : UsenetReleaseMemory.Storage {
            override fun read(): String? = saved
            override fun write(value: String?) { saved = value }
            override fun readForgetOwed(): String? = null
            override fun writeForgetOwed(token: String?) = Unit
            override fun readBookOwner(): String? = null
            override fun writeBookOwner(owner: String) = Unit
        }) { 1_800_000_000_000L }
        memory.recordPlayed(second.usenetUrls, null)
        return memory.snapshot()
    }

    private fun assembled(releases: UsenetReleaseMemory.Snapshot) = SourceListModel.assemble(
        raw = listOf(StreamGroup("Usenet", listOf(first, second))), torboxStreams = emptyList(),
        singularityStreams = emptyList(), communityJsGroups = emptyList(), mediaServerGroups = emptyList(),
        ctx = SourceListModel.Context(),
        releases = releases,
    )

    @Test
    fun aLabelOnlyChangeIsANewSourceListState() {
        val before = assembled(UsenetReleaseMemory.Snapshot.EMPTY)
        val after = assembled(played())
        assertEquals("a played release does not reorder the list", before.groups, after.groups)
        assertNotEquals("the state still changes, so the rows redraw with the new label", before, after)
    }

    private fun read(relative: String): String =
        listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .first { it.isFile }
            .readText()

    @Test
    fun rowsReadTheLabelFromTheListStateTheyRender() {
        val installedDefault = Regex("""releaseLabel\(\s*[\w.]+\s*\)""")
        for (file in listOf(
            "src/main/kotlin/com/vortx/android/ui/screens/DetailScreen.kt",
            "src/main/kotlin/com/vortx/android/ui/tv/TvSourceList.kt",
        )) {
            val source = read(file)
            assertTrue("$file reads a release label", source.contains("StreamRanking.releaseLabel("))
            assertTrue("$file never reads the label from the unobservable installed memory",
                installedDefault.find(source) == null)
        }
    }
}
