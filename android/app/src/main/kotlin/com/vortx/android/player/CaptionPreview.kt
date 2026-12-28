package com.vortx.android.player

import android.content.res.Configuration
import android.graphics.Paint
import android.util.TypedValue
import android.view.View
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.text.Cue
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.SubtitleView
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun captionPortrait(tv: Boolean): Boolean =
    !tv && LocalConfiguration.current.orientation == Configuration.ORIENTATION_PORTRAIT

/** Use the same plain-text cue and renderer as the playback overlay. No live text enters Settings. */
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@Composable
internal fun SubtitlePreview(style: SubtitleStyle, portrait: Boolean = captionPortrait(false), modifier: Modifier = Modifier) {
    val sample = stringResource(R.string.caption_sample)
    val position = style.adjustments.positionFor(portrait)
    val positionLabel = stringResource(when (position) {
        CaptionPosition.TOP -> R.string.caption_top
        CaptionPosition.RAISED -> R.string.caption_raised
        CaptionPosition.BOTTOM -> R.string.caption_bottom
    })
    val label = stringResource(R.string.caption_preview_spoken, sample, positionLabel, style.fontSize)
    val density = LocalDensity.current.density
    val face = rememberCaptionFace(style)
    val appearance = remember(style, face) { style.asMedia3Style(face) }
    val cues = remember(sample) { listOf(Cue.Builder().setText(sample).build()) }
    BoxWithConstraints(
        modifier.fillMaxWidth().height(160.dp).clip(RoundedCornerShape(VortXTheme.radius.card))
            .background(Brush.horizontalGradient(listOf(Color(0xFFF0EAD1), Color(0xFF7E9DAB), Color(0xFF0D1A2B))))
            .clearAndSetSemantics { contentDescription = label },
    ) {
        val width = maxWidth.value
        val height = maxHeight.value
        val size = remember(appearance, sample, width, height, style.exoTextSizeFraction) {
            val metrics = Paint().apply { typeface = appearance.typeface; textSize = 100f }
            val longest = sample.lines().maxOf { metrics.measureText(it) }.coerceAtLeast(1f)
            minOf(captionPreviewSize(style.exoTextSizeFraction, width, height),
                width * 84f / longest, height * 35f / metrics.fontSpacing.coerceAtLeast(1f))
        }
        val gap = when (position) {
            CaptionPosition.BOTTOM -> .08f
            CaptionPosition.RAISED -> .35f
            CaptionPosition.TOP -> .92f - size * 2.8f / height.coerceAtLeast(1f)
        }
        AndroidView(
            factory = { context -> SubtitleView(context).apply {
                isFocusable = false
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                setApplyEmbeddedStyles(false)
            } },
            modifier = Modifier.fillMaxSize(),
            update = { view ->
                view.setStyle(appearance)
                view.setFixedTextSize(TypedValue.COMPLEX_UNIT_PX, size * density)
                view.setBottomPaddingFraction(gap.coerceIn(0f, .92f))
                view.setCues(cues)
            },
        )
    }
}

@Composable
internal fun CaptionEditPreview(
    settings: CaptionSettings, portrait: Boolean, onOrientation: ((Boolean) -> Unit)?, apply: (SubtitleStyle) -> Unit,
) {
    if (onOrientation == null) {
        SubtitlePreview(settings.style, portrait)
        return
    }
    val original = settings.style
    val looks = settings.looks
    var preview by remember(settings.viewer, portrait, original, looks) { mutableStateOf(original) }
    val gestures = if (looks.lockPosition && looks.lockSize) Modifier else
        Modifier.pointerInput(settings.viewer, portrait, original, looks) {
            awaitEachGesture {
                awaitFirstDown(requireUnconsumed = false)
                var zoom = 1f
                var vertical = 0f
                var changed = false
                try {
                    do {
                        val event = awaitPointerEvent()
                        if (event.changes.any { it.isConsumed }) return@awaitEachGesture
                        zoom *= event.calculateZoom()
                        vertical += event.calculatePan().y
                        changed = changed || (!looks.lockPosition && kotlin.math.abs(vertical) > viewConfiguration.touchSlop) ||
                            (!looks.lockSize && kotlin.math.abs(zoom - 1f) > .025f)
                        if (changed) {
                            preview = original.previewChange(portrait, vertical / size.height.coerceAtLeast(1), zoom,
                                looks.lockPosition, looks.lockSize)
                            event.changes.forEach { it.consume() }
                        }
                    } while (event.changes.any { it.pressed })
                    if (changed && preview != original) apply(preview)
                } finally { preview = original }
            }
        }
    SubtitlePreview(preview, portrait, gestures)
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        for (vertical in listOf(true, false)) {
            FilterChip(selected = portrait == vertical, onClick = { onOrientation(vertical) },
                label = { Text(stringResource(if (vertical) R.string.caption_portrait else R.string.caption_landscape)) },
                modifier = Modifier.weight(1f).heightIn(min = 48.dp))
        }
    }
}
