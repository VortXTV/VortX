package com.vortx.android.player.warm

import com.vortx.android.model.Playable
import com.vortx.android.player.mpv.MpvPlayer
import org.junit.Assert.*
import org.junit.Test

class NextVideoMpvTest {
    @Test fun theFullPlayerOpensTheBufferOnlyForThisMount() {
        val origin = EpisodeOrigin()
        val reads = origin.connection()
        NextVideoPlayback(reads, origin.buffered(reads)).use { lease ->
            val file = Playable(EpisodeOrigin.link, "Next", mountIdentity = Any(), watchPartyVideoId = "e2")
            val player = requireNotNull(lease.attach(file, 100))
            assertEquals(player.transportUrl, MpvPlayer.loadTarget(player))
            assertEquals(file.url, MpvPlayer.loadTarget(player.copy(mountIdentity = Any())))
            assertEquals(file.url, MpvPlayer.loadTarget(player.copy(playbackLease = null)))
            assertEquals(file.url, MpvPlayer.loadTarget(player.copy(transportUrl = null)))
            lease.close()
            assertEquals(file.url, MpvPlayer.loadTarget(player))
        }
    }
}
