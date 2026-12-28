package com.vortx.android.player

import android.os.SystemClock
import android.speech.tts.Voice
import android.widget.Toast
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

internal class CaptionVoiceSource(
    val engine: PlayerEngine, val timing: PlayerSubtitleTimingHost, val wantsPlayback: () -> Boolean,
)

internal class CaptionVoiceMenu(
    val voices: List<Voice>, val choose: (Voice) -> Unit, val stop: () -> Unit,
) {
    var active by mutableStateOf<Voice?>(null)
}

@Composable
internal fun rememberCaptionVoice(
    source: CaptionVoiceSource?, file: ViewerSubtitleFile.Result.Loaded?, owner: CaptionReadingSession?,
    timing: SubtitleTimingUi, sheet: ControlSheet, muted: Boolean, playerVolume: Double, speed: Float,
): CaptionVoiceMenu? {
    if (source == null || owner == null || file?.localInput?.encoding == null ||
        CaptionVoicePlayback.music(file.title)) return null
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val engine = source.engine
    val selection = engine.captureSubtitleSelection() ?: return null
    if (timing.line != null || timing.ear != null || !timing.isActive(file.subtitleKey)) return null
    val primary = engine.primarySubtitleId
    val rate by rememberUpdatedState(speed)
    val audible by rememberUpdatedState(if (muted) 0f else (playerVolume / 100).toFloat())
    val latest by rememberUpdatedState(source)
    return key(owner, engine, selection, primary, file, lifecycle, timing.ratio, timing.handSeconds, timing.statusRows) {
        var menu by remember { mutableStateOf<CaptionVoiceMenu?>(null) }
        if (sheet == ControlSheet.SUBTITLE || sheet == ControlSheet.CAPTION_VOICE || menu?.active != null) {
            DisposableEffect(Unit) { onDispose { menu?.stop?.invoke() } }
            LaunchedEffect(Unit) {
                lifecycle.repeatOnLifecycle(Lifecycle.State.RESUMED) {
                    fun admitted() = isActive && lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
                        owner.admit { true } && engine.isSubtitleSelectionCurrent(selection) &&
                        engine.secondarySubtitleId < 0 && engine.primarySubtitleId == primary &&
                        (engine.hasUnlistedPrimarySubtitle || primary >= 0 && engine.state.value.subtitleTracks.any {
                            it.id == primary && it.selected
                        })
                    if (!admitted()) return@repeatOnLifecycle
                    val timeline = source.timing.voiceTimeline(file.subtitleKey, file.cues) ?: return@repeatOnLifecycle
                    fun current() = admitted() && timeline.current()
                    fun playing() = latest.wantsPlayback() && engine.state.value.let {
                        !it.isPaused && !it.isBuffering && !it.seekPending && !it.hasError && !it.hasEnded
                    }
                    fun unavailable() {
                        if (current()) Toast.makeText(context, R.string.caption_voice_failed, Toast.LENGTH_SHORT).show()
                    }
                    val output = CaptionVoiceOutput(context)
                    try {
                        val voices = output.connect()
                        if (voices.isEmpty() || !current()) return@repeatOnLifecycle
                        val playback = CaptionVoicePlayback.create(timeline.cues, timeline.offsetMs, { text, pace, level ->
                            val voice = menu?.active ?: return@create false
                            output.speak(voice, text, pace, level) {
                                current() && playing() && rate == pace && audible == level && menu?.active == voice
                            }
                        }, output::stop) ?: return@repeatOnLifecycle
                        lateinit var picker: CaptionVoiceMenu
                        fun stop() {
                            playback.retire()
                            if (menu === picker) menu = null
                        }
                        picker = CaptionVoiceMenu(voices, { choice ->
                            if (menu === picker && current() && choice in voices) {
                                val ready = try { output.select(choice) } catch (_: RuntimeException) { false }
                                if (ready && current() && menu === picker) picker.active = choice else {
                                    stop()
                                    unavailable()
                                }
                            }
                        }, ::stop)
                        menu = picker
                        while (menu === picker && current()) {
                            if (picker.active == null) {
                                delay(160)
                                continue
                            }
                            if (output.hasError) { unavailable(); break }
                            if (!playing()) playback.interrupt()
                            else if (!playback.sample(engine.currentPositionMs, rate, audible, SystemClock.elapsedRealtime(),
                                    engine.state.value.seekRevision)) {
                                unavailable()
                                break
                            }
                            delay(60)
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: RuntimeException) {
                        if (menu?.active != null) unavailable()
                    } finally {
                        menu?.stop?.invoke()
                        output.close()
                    }
                }
            }
            menu
        } else null
    }
}
