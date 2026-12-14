package com.vortx.android.player

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme

internal data class CaptionChoice(val title: String, val next: SubtitleStyle, val selected: Boolean)
internal data class CaptionGroup(val title: String, val choices: List<CaptionChoice>)
internal data class CaptionAction(val title: String, val selected: Boolean = false, val run: () -> Unit)

@Composable
internal fun captionGroups(style: SubtitleStyle): List<CaptionGroup> {
    val a = style.adjustments
    fun option(title: String, next: CaptionAdjustments) = CaptionChoice(title, style.copy(adjustments = next), a == next)
    val default = stringResource(R.string.caption_default)
    val off = stringResource(R.string.caption_off)
    return listOf(
        CaptionGroup(stringResource(R.string.caption_position), listOf(
            option(stringResource(R.string.caption_bottom), a.copy(position = CaptionPosition.BOTTOM)),
            option(stringResource(R.string.caption_raised), a.copy(position = CaptionPosition.RAISED)),
            option(stringResource(R.string.caption_top), a.copy(position = CaptionPosition.TOP)),
        )),
        CaptionGroup(stringResource(R.string.caption_bold), listOf(
            option(off, a.copy(bold = false)), option(stringResource(R.string.caption_on), a.copy(bold = true)),
        )),
        CaptionGroup(stringResource(R.string.caption_text_opacity),
            CaptionAdjustments.opacityLevels.map { option("$it%", a.copy(opacity = it)) }),
        if (style.backgroundColorArgb == 0) {
            CaptionGroup(stringResource(R.string.caption_outline), listOf(
                option(default, a.copy(edge = CaptionEdge.DEFAULT)),
                option(stringResource(R.string.caption_strong), a.copy(edge = CaptionEdge.STRONG)),
                option(off, a.copy(edge = CaptionEdge.OFF)),
            ))
        } else {
            CaptionGroup(stringResource(R.string.caption_box_opacity),
                CaptionAdjustments.fillLevels.map { option(if (it == 0) default else "$it%", a.copy(fill = it)) })
        },
    )
}

@Composable
internal fun savedCaptionActions(settings: CaptionSettings, apply: (SubtitleStyle) -> Unit): List<CaptionAction> {
    if (!settings.available) return emptyList()
    val result = mutableListOf<CaptionAction>()
    listOf(settings.looks.first, settings.looks.second).forEachIndexed { index, slot ->
        if (slot == null) {
            result += CaptionAction(stringResource(R.string.caption_save, index + 1)) { settings.save(index, settings.style) }
        } else {
            result += CaptionAction(stringResource(R.string.caption_apply, index + 1), slot == settings.style) { apply(slot) }
            result += CaptionAction(stringResource(R.string.caption_clear, index + 1)) { settings.save(index, null) }
        }
    }
    result += CaptionAction(stringResource(R.string.caption_reset)) { apply(SubtitleStyle.defaults()) }
    return result
}

@Composable
internal fun SubtitlePreview(style: SubtitleStyle) {
    val sample = stringResource(R.string.caption_sample)
    val label = stringResource(R.string.caption_preview)
    val density = LocalDensity.current
    val alignment = when (style.adjustments.position) {
        CaptionPosition.TOP -> Alignment.TopCenter
        CaptionPosition.RAISED -> Alignment.Center
        CaptionPosition.BOTTOM -> Alignment.BottomCenter
    }
    BoxWithConstraints(
        Modifier.fillMaxWidth().height(160.dp).clip(RoundedCornerShape(VortXTheme.radius.card))
            .background(Brush.horizontalGradient(listOf(Color(0xFFF0EAD1), Color(0xFF7E9DAB), Color(0xFF0D1A2B))))
            .clearAndSetSemantics { contentDescription = label }
            .padding(12.dp),
        contentAlignment = alignment,
    ) {
        val size = captionPreviewSize(style.exoTextSizeFraction, maxWidth.value, maxHeight.value)
        val outline = style.edge == CaptionEdge.STRONG || (style.edge == CaptionEdge.DEFAULT && !style.isModern)
        val shadow = style.edge == CaptionEdge.DEFAULT && style.isModern
        val textStyle = VortXTheme.type.body.copy(
            fontSize = with(density) { size.dp.toSp() },
            lineHeight = with(density) { (size * 1.25f).dp.toSp() },
            fontWeight = if (style.adjustments.bold) FontWeight.Bold else FontWeight.Normal,
            textAlign = TextAlign.Center,
            shadow = if (shadow) Shadow(Color.Black, Offset(1f, 2f), 4f) else null,
        )
        Box(Modifier.background(Color(style.backgroundColorArgb)).padding(horizontal = 4.dp)) {
            if (outline) {
                Text(sample, color = Color.Black, maxLines = 2, softWrap = false,
                    style = textStyle.copy(drawStyle = Stroke(width = with(density) { 2.dp.toPx() })))
            }
            Text(sample, color = Color(style.foregroundColorArgb), style = textStyle, maxLines = 2, softWrap = false)
        }
    }
}

/** Keep the sample in view while editing the last row, including on a narrow phone or a TV remote. */
@Composable
internal fun CaptionEditor(onClose: () -> Unit, preview: @Composable () -> Unit, controls: @Composable () -> Unit) {
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        BoxWithConstraints(
            Modifier.fillMaxSize().padding(16.dp).clip(RoundedCornerShape(VortXTheme.radius.card))
                .background(VortXTheme.colors.surface1).padding(12.dp),
        ) {
            if (maxWidth > maxHeight) {
                Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState())) { preview() }
                    Column(Modifier.weight(1.2f).verticalScroll(rememberScrollState())) { controls() }
                }
            } else {
                Column {
                    preview()
                    Column(Modifier.weight(1f).verticalScroll(rememberScrollState())) { controls() }
                }
            }
        }
    }
}
