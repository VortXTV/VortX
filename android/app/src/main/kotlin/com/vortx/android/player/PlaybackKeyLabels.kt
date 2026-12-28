package com.vortx.android.player

import androidx.annotation.StringRes
import com.vortx.android.R

@get:StringRes
internal val PlaybackAction.label: Int
    get() = when (this) {
        PlaybackAction.TOGGLE -> R.string.player_transport_toggle
        PlaybackAction.PLAY -> R.string.player_transport_play
        PlaybackAction.PAUSE -> R.string.player_transport_pause
        PlaybackAction.BACK -> R.string.playback_keys_back_step
        PlaybackAction.FORWARD -> R.string.playback_keys_forward_step
        PlaybackAction.REWIND -> R.string.playback_keys_back_edge
        PlaybackAction.FAST_FORWARD -> R.string.playback_keys_forward_edge
        PlaybackAction.LOUDER -> R.string.playback_keys_louder
        PlaybackAction.QUIETER -> R.string.playback_keys_quieter
        PlaybackAction.MUTE -> R.string.playback_keys_mute
        PlaybackAction.CAPTIONS -> R.string.playback_keys_captions
        PlaybackAction.AUDIO -> R.string.playback_keys_audio
        PlaybackAction.SUBTITLES -> R.string.player_controls_subtitles
        PlaybackAction.SLOWER -> R.string.playback_keys_slower
        PlaybackAction.FASTER -> R.string.playback_keys_faster
        PlaybackAction.ASPECT -> R.string.playback_keys_aspect
        PlaybackAction.INFO -> R.string.pad_info
        PlaybackAction.SKIP -> R.string.playback_keys_skip
        PlaybackAction.PREVIOUS_EPISODE -> R.string.pad_episode_previous
        PlaybackAction.NEXT_EPISODE -> R.string.pad_episode_next
        PlaybackAction.PREVIOUS -> R.string.playback_keys_previous
        PlaybackAction.NEXT -> R.string.playback_keys_next
        PlaybackAction.SOURCES -> R.string.player_sources
    }

@StringRes
internal fun GamepadContext.hintLabel(action: PlaybackAction): Int? = when (action) {
    PlaybackAction.PREVIOUS, PlaybackAction.NEXT -> {
        val ahead = action == PlaybackAction.NEXT
        when (shoulder(ahead)) {
            is ControllerShoulderTarget.Chapter -> if (ahead) R.string.pad_chapter_next else R.string.pad_chapter_previous
            ControllerShoulderTarget.Episode -> if (ahead) R.string.pad_episode_next else R.string.pad_episode_previous
            ControllerShoulderTarget.None -> null
        }
    }
    PlaybackAction.SOURCES -> action.label.takeIf { sources }
    PlaybackAction.NEXT_EPISODE -> action.label.takeIf { next && !live }
    PlaybackAction.PREVIOUS_EPISODE -> action.label.takeIf { previous && !live }
    PlaybackAction.REWIND, PlaybackAction.FAST_FORWARD,
    PlaybackAction.BACK, PlaybackAction.FORWARD -> action.label.takeIf { canSeek }
    PlaybackAction.AUDIO -> action.label.takeIf { audio }
    PlaybackAction.SKIP -> action.label.takeIf { skip }
    else -> action.label
}
