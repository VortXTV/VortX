package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme

internal data class CaptionChoice(val title: String, val next: SubtitleStyle, val selected: Boolean)
internal data class CaptionGroup(val title: String, val choices: List<CaptionChoice>)
internal data class CaptionAction(val title: String, val selected: Boolean = false, val run: () -> Unit)

@Composable
internal fun captionGroups(style: SubtitleStyle, portrait: Boolean, settings: CaptionSettings): List<CaptionGroup> {
    val a = style.adjustments
    fun option(title: String, next: CaptionAdjustments) = CaptionChoice(title, style.copy(adjustments = next), a == next)
    val default = stringResource(R.string.caption_default)
    val off = stringResource(R.string.caption_off)
    return listOfNotNull(
        CaptionGroup(stringResource(if (portrait) R.string.caption_position_portrait else R.string.caption_position_landscape), listOf(
            option(stringResource(R.string.caption_bottom), a.withPosition(portrait, CaptionPosition.BOTTOM)),
            option(stringResource(R.string.caption_raised), a.withPosition(portrait, CaptionPosition.RAISED)),
            option(stringResource(R.string.caption_top), a.withPosition(portrait, CaptionPosition.TOP)),
        )),
        if (settings.personal && settings.looks.hasFont) CaptionGroup(stringResource(R.string.caption_face), listOf(
            option(default, a.copy(localFont = false)),
            option(stringResource(R.string.caption_face_local), a.copy(localFont = true)),
        )) else null,
        CaptionGroup(stringResource(R.string.caption_tint), listOf(
            option(default, a.copy(ink = CaptionInk.ORIGINAL)),
            option(stringResource(R.string.caption_cyan), a.copy(ink = CaptionInk.CYAN)),
            option(stringResource(R.string.caption_mint), a.copy(ink = CaptionInk.MINT)),
            option(stringResource(R.string.caption_peach), a.copy(ink = CaptionInk.PEACH)),
            option(stringResource(R.string.caption_rose), a.copy(ink = CaptionInk.ROSE)),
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
                option(stringResource(R.string.caption_shadow), a.copy(edge = CaptionEdge.SHADOW)),
                option(off, a.copy(edge = CaptionEdge.OFF)),
            ))
        } else {
            CaptionGroup(stringResource(R.string.caption_box_opacity),
                CaptionAdjustments.fillLevels.map { option(if (it == 0) default else "$it%", a.copy(fill = it)) })
        },
        if (style.backgroundColorArgb != 0) CaptionGroup(stringResource(R.string.caption_box_colour), listOf(
            option(stringResource(R.string.caption_black), a.copy(box = CaptionBox.BLACK)),
            option(stringResource(R.string.caption_navy), a.copy(box = CaptionBox.NAVY)),
            option(stringResource(R.string.caption_charcoal), a.copy(box = CaptionBox.CHARCOAL)),
            option(stringResource(R.string.caption_plum), a.copy(box = CaptionBox.PLUM)),
        )) else null,
    )
}

@Composable
internal fun savedCaptionActions(settings: CaptionSettings, apply: (SubtitleStyle) -> Unit): List<CaptionAction> {
    if (!settings.available) return emptyList()
    val result = mutableListOf<CaptionAction>()
    if (settings.personal) {
        var editing by remember(settings.viewer) { mutableStateOf(false) }
        if (editing) CaptionPresetEditor(settings) { editing = false }
        result += CaptionAction(stringResource(R.string.caption_edit_named)) { editing = true }
        settings.looks.named.forEach { preset ->
            result += CaptionAction(stringResource(R.string.caption_apply_named, preset.name),
                preset.style == settings.style) { apply(preset.style) }
        }
    }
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

/** Keep the sample in view while editing the last row, including on a narrow phone or a TV remote. */
@Composable
internal fun CaptionEditor(onClose: () -> Unit, preview: @Composable () -> Unit, controls: @Composable () -> Unit) {
    Dialog(onDismissRequest = onClose, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        BoxWithConstraints(
            Modifier.fillMaxSize().padding(16.dp).clip(RoundedCornerShape(VortXTheme.radius.card))
                .background(VortXTheme.colors.surface2).padding(12.dp),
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
