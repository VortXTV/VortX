package com.vortx.android.player.mpv

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MpvExternalAudioLoadContractTest {
    @Test
    fun `external audio is cleared and associated before each replacement file`() {
        val source = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        val load = source.substringAfter("override fun load(").substringBefore("override fun play(")
        val clear = load.indexOf("mpv.command(arrayOf(\"change-list\", \"audio-files\", \"clr\", \"\"))")
        val append = load.indexOf("mpv.command(arrayOf(\"change-list\", \"audio-files\", \"append\", audio))")
        val target = load.indexOf("val target = prefetchTarget(playable)")
        val open = load.indexOf("mpv.loadFileWithEntryID(target, playable.episodeOpeningLanguage())")
        assertTrue("clear even when next file has no sidecar", clear >= 0 && clear < load.indexOf("playable.audioUrl?.let"))
        assertTrue("raw URL append precedes asynchronous file initialization", clear < append && append < target && target < open)
        assertFalse("no earlier direct loadfile", load.contains("arrayOf(\"loadfile\""))
        val nativeLoad = File("../mpv-seam/src/main/cpp/main.cpp").readText()
            .substringAfter("jni_func(jlong, nativeLoadFileWithEntryID, jlong instance, jstring jurl, jstring language) {", "")
            .substringBefore("\n}", "")
        assertTrue(nativeLoad.contains("""const char *arguments[] = { "loadfile", url, "replace", valid ? "-1" : nullptr, valid ? hint : nullptr, nullptr };"""))
        assertTrue(nativeLoad.contains("mpv_command_ret(mpv_instance->mpv, arguments, &result)"))
        assertFalse("no race-prone post-load audio-add", load.contains("arrayOf(\"audio-add\""))
    }
}
