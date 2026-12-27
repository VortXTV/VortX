package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vortx.android.R

/** One spoken fact per row. Remote focus follows the reading, not the changing value or its index. */
@Composable
internal fun PlaybackInfoRows(rows: List<Pair<String, String>>, tv: Boolean) {
    val sections = remember(rows) { playbackInfoSections(rows) }
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val stacked = maxWidth < 400.dp || LocalDensity.current.fontScale > 1.4f
        Column(Modifier.fillMaxWidth()) {
            if (sections.isEmpty()) {
                Text(stringResource(R.string.playback_info_empty), color = Color.White, fontSize = 15.sp)
            }
            sections.forEach { (section, readings) ->
                val title = when (section) {
                    PlaybackInfoSection.PLAYER -> R.string.playback_info_section_player
                    PlaybackInfoSection.VIDEO -> R.string.playback_info_section_video
                    PlaybackInfoSection.AUDIO -> R.string.playback_info_section_audio
                    PlaybackInfoSection.OUTPUT -> R.string.playback_info_section_output
                    PlaybackInfoSection.PERFORMANCE -> R.string.playback_info_section_performance
                    PlaybackInfoSection.SOURCE -> R.string.playback_info_section_source
                }
                Text(stringResource(title), color = Color.White, fontWeight = FontWeight.Bold, fontSize = 17.sp,
                    modifier = Modifier.semantics { heading() }.padding(start = 8.dp, top = 16.dp, bottom = 6.dp))
                readings.forEach { (label, value) ->
                    key(section, label) {
                        var focused by remember { mutableStateOf(false) }
                        val face = Modifier.fillMaxWidth().heightIn(min = 48.dp)
                            .background(if (focused) Color.White else Color.Transparent, RoundedCornerShape(8.dp))
                            .semantics(mergeDescendants = true) {}
                            .then(if (tv) Modifier.onFocusChanged { focused = it.isFocused }.focusable() else Modifier)
                            .padding(vertical = 8.dp, horizontal = 8.dp)
                        val ink = if (focused) Color.Black else Color.White
                        val labelInk = ink.copy(alpha = 0.82f)
                        val name = playbackInfoLabel(label)
                        val text = when (value) {
                            "Hardware" -> stringResource(R.string.playback_info_hardware)
                            "Software" -> stringResource(R.string.playback_info_software)
                            "Stereo" -> stringResource(R.string.playback_info_stereo)
                            "Mono" -> stringResource(R.string.playback_info_mono)
                            "Speakers" -> stringResource(R.string.playback_info_speakers)
                            "Wired" -> stringResource(R.string.playback_info_wired)
                            "Remote output" -> stringResource(R.string.playback_info_remote)
                            "Encoded audio" -> stringResource(R.string.playback_info_encoded)
                            else -> value
                        }
                        if (stacked) {
                            Column(face, verticalArrangement = Arrangement.spacedBy(3.dp)) {
                                Text(name, color = labelInk, fontSize = 14.sp)
                                Text(text, color = ink, fontWeight = FontWeight.Medium, fontSize = 16.sp)
                            }
                        } else {
                            Row(face, verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                                Text(name, color = labelInk, fontSize = 15.sp, modifier = Modifier.weight(0.42f))
                                Text(text, color = ink, fontWeight = FontWeight.Medium, fontSize = 16.sp,
                                    modifier = Modifier.weight(0.58f))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun playbackInfoLabel(label: String): String = when (label) {
    "Player" -> stringResource(R.string.playback_info_player)
    "Container" -> stringResource(R.string.playback_info_container)
    "Selected subtitle track" -> stringResource(R.string.playback_info_subtitle)
    "Video input" -> stringResource(R.string.playback_info_video)
    "Video codec" -> stringResource(R.string.playback_info_video_codec)
    "Video decoder mode" -> stringResource(R.string.playback_info_video_mode)
    "Video decoder component" -> stringResource(R.string.playback_info_video_decoder)
    "Hardware decode" -> stringResource(R.string.playback_info_hardware_api)
    "Video bitrate" -> stringResource(R.string.playback_info_video_rate)
    "Frame rate" -> stringResource(R.string.playback_info_fps)
    "Video bit depth" -> stringResource(R.string.playback_info_depth)
    "Color primaries" -> stringResource(R.string.playback_info_primaries)
    "Dolby Vision input" -> stringResource(R.string.playback_info_dv)
    "Dolby Vision layer" -> stringResource(R.string.playback_info_dv_layer)
    "Dolby Vision base layer" -> stringResource(R.string.playback_info_dv_base)
    "Dolby Vision RPU metadata" -> stringResource(R.string.playback_info_dv_rpu)
    "RPU compression" -> stringResource(R.string.playback_info_compression)
    "Audio input" -> stringResource(R.string.playback_info_audio)
    "Audio decoder mode" -> stringResource(R.string.playback_info_audio_mode)
    "Audio decoder component" -> stringResource(R.string.playback_info_audio_decoder)
    "Input layout" -> stringResource(R.string.playback_info_layout)
    "Sample rate" -> stringResource(R.string.playback_info_sample_rate)
    "Audio bitrate" -> stringResource(R.string.playback_info_audio_rate)
    "Video after filters" -> stringResource(R.string.playback_info_filtered)
    "Display mode" -> stringResource(R.string.playback_info_display)
    "Display HDR/SDR ratio" -> stringResource(R.string.playback_info_ratio)
    "Player audio output" -> stringResource(R.string.playback_info_audio_output)
    "Output format" -> stringResource(R.string.playback_info_output_format)
    "Output sample rate" -> stringResource(R.string.playback_info_output_sample_rate)
    "Output layout" -> stringResource(R.string.playback_info_output_layout)
    "Expected Android route" -> stringResource(R.string.playback_info_expected)
    "Audio driver" -> stringResource(R.string.playback_info_driver)
    "Buffer ahead" -> stringResource(R.string.playback_info_buffer)
    "Dropped frames" -> stringResource(R.string.playback_info_dropped)
    "Decoder drops" -> stringResource(R.string.playback_info_decoder_drops)
    "Source claims" -> stringResource(R.string.playback_info_claims)
    "Missing parts" -> stringResource(R.string.playback_info_missing)
    "Video decoder" -> stringResource(R.string.playback_info_support)
    ACTIVE_ANDROID_ROUTE -> stringResource(R.string.player_active_android_route)
    else -> label
}
