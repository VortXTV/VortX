package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

/** Where the player screen feeds the handoff summary (Apple `BingeHandoffWiringTests`). */
class BingeHandoffWiringContractTest {
    private val screen = File("src/main/kotlin/com/vortx/android/player/PlayerScreen.kt").readText()
    private val trace = File("src/main/kotlin/com/vortx/android/player/BingeHandoffTrace.kt").readText()

    @Test fun `one shared recorder writes to the always-on binge channel`() {
        assertTrue(trace.contains("val recorder = BingeHandoffRecorder<String>("))
        assertTrue(trace.contains("DiagnosticsLog.log(\"binge\", it)"))
        assertTrue(trace.contains("label = { DiagnosticRedaction.token(\"url\", it) }"))
    }

    @Test fun `a natural end arms the summary before the host offers the next episode`() {
        val ended = screen.substringAfter("var queueCompletionAttempted by remember(playbackSessionKey)")
            .substringBefore("// Periodic progress writeback while playing")
        assertTrue(ended.contains("BingeHandoffTrace.recorder.armAtEof()\n            currentOnEnded()"))
    }

    @Test fun `an accepted episode replacement binds the summary to the next file`() {
        val accepted = screen.substringAfter("acceptedEpisodeReplacement(previous, accepted)?.let { replacement ->")
            .substringBefore("currentOnEpisodeSwitched(replacement.playable")
        // The bind names the add-on link and which transport the engine opens for it (final URL or add-on link).
        assertTrue(accepted.contains("replacement.playable.mountIdentity?.let { mount ->"))
        assertTrue(accepted.contains("BingeHandoffTrace.recorder.bind(replacement.playable.url,"))
    }

    @Test fun `the render marker and the deadline both belong to the accepted mount`() {
        val frame = screen.substringAfter("private fun BingeHandoffFrameEffect(").substringBefore("\n    }\n")
        assertTrue(frame.contains("startupEvidence.handoffMark()"))
        assertTrue(frame.contains("BingeHandoffTrace.recorder.mark(mark, url, mount)"))
        assertTrue(frame.contains("delay(BINGE_HANDOFF_FINISH_MS)"))
        assertTrue(frame.contains("BingeHandoffTrace.recorder.finish(url, mount)"))
        assertTrue(screen.contains("BingeHandoffFrameEffect(currentPlayable.url, currentPlayable.mountIdentity, playerState.startupEvidence)"))
    }
}
