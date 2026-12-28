package com.vortx.android.player

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import java.time.LocalTime
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive

/** Only opted-in playback polls the PCM receipt. A pause, seek or output swap can invalidate it even
 * when the route name stays the same. A playing background session also follows local clock changes. */
@Composable
internal fun NightSoundEffect(
    engine: PlayerEngine, session: NightSoundSession, rules: SoundRules, state: PlayerState,
    route: Long, current: () -> Boolean,
) {
    if (!rules.scheduled) return
    val manual by session.manual.collectAsStateWithLifecycle()
    val lifecycle by LocalLifecycleOwner.current.lifecycle.currentStateFlow.collectAsState()
    val active = current()
    val latest by rememberUpdatedState(current)
    LaunchedEffect(engine, session, rules, manual, route, lifecycle, active, state.isPaused, state.seekLoad, state.audioTracks) {
        if (!active || lifecycle == Lifecycle.State.DESTROYED || state.isPaused) return@LaunchedEffect
        while (isActive && latest()) {
            engine.refreshAudioPresets()
            val preset = session.next(rules, LocalTime.now(), engine.state.value.sessionAudioPreset)
            if (preset != null && latest()) engine.setSessionAudioPreset(preset)
            // Re-read wall time at each whole second, including minute boundaries, rather than
            // assuming a fixed UTC offset or scheduling an alarm that can outlive this title.
            delay(1000L - System.currentTimeMillis().mod(1000L))
        }
    }
}

@Composable
internal fun nightSoundOptions(
    session: NightSoundSession?, rules: SoundRules, tv: Boolean, resume: () -> Unit,
): List<SheetOption> {
    if (session == null || !rules.scheduled) return emptyList()
    val manual by session.manual.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val hours = stringResource(R.string.sound_night_hours, soundTime(context, rules.start), soundTime(context, rules.end))
    return listOf(if (manual != null) SheetOption(stringResource(R.string.sound_manual), false,
        detail = hours, dismissOnPick = tv, onPick = resume)
    else SheetOption(hours, false, detail = stringResource(R.string.sound_auto), enabled = false, isStatus = true))
}
