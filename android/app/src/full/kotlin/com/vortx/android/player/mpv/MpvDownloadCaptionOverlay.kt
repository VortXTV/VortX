package com.vortx.android.player.mpv

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.text.Cue
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.SubtitleView
import com.vortx.android.player.SceneWords
import com.vortx.android.player.SubtitleStyle
import com.vortx.android.player.maskSceneCues
import com.vortx.android.player.asMedia3Style
import com.vortx.android.player.placement
import com.vortx.android.player.readingText
import com.vortx.android.player.rememberCaptionFace
import com.vortx.android.player.subtitles.SubtitleCuePresentation
import com.vortx.android.player.subtitles.SubtitleReferencePresentation
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.isActive

/** Local plain cues stay in memory and outside the video transform. They never enter the native playlist. */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
internal class MpvDownloadCaptionOverlay {
    private class Layer(val text: SubtitleCuePresentation, val retained: () -> Boolean,
                        val sample: () -> MpvDownloadCaptionClock.Frame?) {
        @Volatile var drawn: List<Cue> = emptyList()
    }

    fun readingText(): String? = layer.value?.takeIf { it.retained() }?.drawn?.readingText()

    private val layer = MutableStateFlow<Layer?>(null)
    private val style = MutableStateFlow<SubtitleStyle?>(null)
    private val controls = MutableStateFlow(0)
    val active: Boolean get() = layer.value != null
    val sceneMask = MutableStateFlow<SceneWords?>(null)

    fun clear() { layer.value = null }
    fun restyle(value: SubtitleStyle) { style.value = value }
    fun setTransportHeight(height: Int) { controls.value = height.coerceAtLeast(0) }
    fun mount(text: SubtitleCuePresentation, retained: () -> Boolean, sample: () -> MpvDownloadCaptionClock.Frame?) {
        layer.value = Layer(text, retained, sample)
    }

    @Composable
    fun Surface(modifier: Modifier, fit: Boolean, videoSize: () -> Pair<Int, Int>?) {
        val current = layer.collectAsState().value ?: return
        val context = LocalContext.current
        val look = style.collectAsState().value ?: remember(current) { SubtitleStyle.current(context) }
        val face = rememberCaptionFace(look)
        val appearance = remember(look, face) { look.asMedia3Style(face) }
        var aspect by remember(current) { mutableStateOf(0f) }
        LaunchedEffect(current, fit) {
            if (fit) {
                val picture = withContext(Dispatchers.IO) { videoSize() }
                if (picture != null && current.retained()) aspect = picture.first.toFloat() / picture.second
            }
        }
        val transport by controls.collectAsState()
        var size by remember { mutableStateOf(IntSize.Zero) }
        var cues by remember(current) { mutableStateOf(emptyList<Cue>()) }
        LaunchedEffect(current) {
            val clock = SubtitleReferencePresentation.Clock()
            while (isActive && layer.value === current) {
                val frame = current.sample()
                if (frame == null) {
                    // Seeking can briefly remove time-pos. Hide the previous line until a fresh sample.
                    current.drawn = emptyList()
                    cues = emptyList()
                    clock.reset()
                    if (!current.retained()) {
                        layer.compareAndSet(current, null)
                        break
                    }
                } else {
                    val update = clock.sample(current.text, frame.positionMs, frame.delayMs)
                    if (update.changed && layer.value === current) {
                        current.drawn = update.cues
                        cues = update.cues
                    }
                }
                delay(50)
            }
        }
        val mask by sceneMask.collectAsState()
        val shown = remember(cues, mask) { maskSceneCues(cues, mask) }
        AndroidView(
            factory = { SubtitleView(it).apply { isFocusable = false } },
            modifier = modifier.onSizeChanged { size = it },
            update = { view ->
                val position = look.placement(size.width, size.height, size.height, aspect, fit,
                    if (cues.size == 1) transport else 0)
                view.setStyle(appearance)
                view.setFractionalTextSize(position.textFraction)
                view.setBottomPaddingFraction(position.bottomPadding)
                view.setCues(if (layer.value === current && sceneMask.value === mask) shown else emptyList())
            },
        )
    }
}
