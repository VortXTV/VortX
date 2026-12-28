package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.TorrentProbeBatch
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CacheCheckGenerationGateTest {

    @Test
    fun lateEarlierSnapshotCannotDecorateAfterANewerSnapshotBegins() {
        val gate = CacheCheckGenerationGate()
        val early = gate.begin()
        val latest = gate.begin()

        assertFalse(gate.isCurrent(early))
        assertTrue(gate.isCurrent(latest))
    }

    @Test
    fun cacheProbeChecksBothLanesBeforeOpeningTheAccountStore() {
        val torrent = StreamSource("row", "addon", "film", isTorrent = true, infoHash = "A".repeat(40))
        val direct = torrent.copy(url = "https://video.invalid/film.mp4")
        val notEligible = listOf(direct, torrent.copy(infoHash = "bad"), torrent.copy(fileIdx = -1),
            torrent.copy(isTorrent = false), torrent.copy(isMediaServer = true),
            torrent.copy(externalUrl = "https://example.invalid/"))
        val ordinary = listOf(StreamGroup("direct", List(800) { direct }), StreamGroup("other", notEligible))
        val mixed = ordinary + StreamGroup("late", listOf(torrent))
        assertFalse(hasTorrentProbeCandidate(ordinary, emptyList()))
        assertTrue(hasTorrentProbeCandidate(mixed, emptyList()))
        assertTrue(hasTorrentProbeCandidate(ordinary, listOf(torrent)))
        for (groups in listOf(emptyList(), ordinary, mixed)) {
            for (extra in listOf(emptyList(), notEligible, listOf(torrent))) {
                val batch = TorrentProbeBatch(groups.flatMap { it.streams } + extra)
                assertEquals(!batch.isEmpty(), hasTorrentProbeCandidate(groups, extra))
            }
        }
    }
}
