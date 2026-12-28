package com.vortx.android.player

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import com.vortx.android.R
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import kotlin.math.roundToInt

@Composable
internal fun PictureAndPreviewsSheet(menu: PlaybackPicture, tv: Boolean, dismiss: () -> Unit) {
    val visit = menu.visit
    val colour = visit.output == PictureOutput.COLOUR
    var levels by remember(visit) { mutableStateOf(visit.values) }
    var failed by remember(visit) { mutableStateOf(false) }
    val title = stringResource(R.string.picture_preview_title)
    val colors = VortXTheme.colors
    val keyboard = tv || LocalInputModeManager.current.inputMode == InputMode.Keyboard
    val first = remember { FocusRequester() }
    fun adjust(next: PictureValues) {
        failed = !visit.change(next)
        levels = visit.values
    }
    val options = menu.settings

    Dialog(onDismissRequest = dismiss, properties = DialogProperties(
        usePlatformDefaultWidth = false, securePolicy = SecureFlagPolicy.SecureOn,
    )) {
        LaunchedEffect(visit) {
            if (keyboard) {
                withFrameNanos { }
                runCatching { first.requestFocus() }
            }
        }
        Column(
            Modifier.padding(12.dp).widthIn(max = 540.dp).fillMaxWidth().heightIn(max = 680.dp)
                .background(colors.surface1, VortXShapes.card).semantics { paneTitle = title }
                .playerSheetBackKeys(visit, dismiss).padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(title, Modifier.semantics { heading() }, style = VortXTheme.type.sectionTitle, color = colors.textPrimary)
            Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(stringResource(if (colour) R.string.picture_preview_native else R.string.picture_preview_shade),
                    color = colors.textSecondary)
                FlowRow(Modifier.selectableGroup(), horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    PicturePreset.entries.forEach { preset ->
                        val name = when (preset) {
                            PicturePreset.ORIGINAL -> R.string.picture_preview_original
                            PicturePreset.CINEMA -> if (colour) R.string.picture_preview_cinema else R.string.picture_preview_warm
                            PicturePreset.VIVID -> if (colour) R.string.picture_preview_vivid else R.string.picture_preview_cool
                            PicturePreset.NIGHT -> R.string.picture_preview_night
                        }
                        val value = preset.values(visit.output)
                        PictureChoice(stringResource(name), levels == value,
                            if (preset == PicturePreset.ORIGINAL) Modifier.focusRequester(first) else Modifier) { adjust(value) }
                    }
                }
                PictureSlider(if (colour) R.string.picture_preview_brightness else R.string.picture_preview_dim,
                    levels.first, if (colour) -25..25 else 0..40) { adjust(levels.copy(first = it)) }
                PictureSlider(if (colour) R.string.picture_preview_contrast else R.string.picture_preview_warmth,
                    levels.second, if (colour) -25..25 else -20..20) { adjust(levels.copy(second = it)) }
                if (colour) PictureSlider(R.string.picture_preview_saturation, levels.third, -25..25) {
                    adjust(levels.copy(third = it))
                }
                Text(stringResource(R.string.picture_preview_density), Modifier.semantics { heading() },
                    style = VortXTheme.type.cardTitle, color = colors.textPrimary)
                Text(stringResource(if (colour) R.string.picture_preview_local else R.string.picture_preview_read),
                    color = colors.textSecondary)
                FlowRow(Modifier.selectableGroup(), horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    PreviewDensity.entries.forEach { density ->
                        val name = when (density) {
                            PreviewDensity.OFF -> R.string.picture_preview_off
                            PreviewDensity.LIGHT -> R.string.picture_preview_light
                            PreviewDensity.STANDARD -> R.string.picture_preview_standard
                            PreviewDensity.DENSE -> R.string.picture_preview_dense
                        }
                        PictureChoice(stringResource(name), options.density == density) {
                            failed = !menu.save(options.copy(density = density))
                        }
                    }
                }
                if (options.density != PreviewDensity.OFF) {
                    Text(stringResource(R.string.picture_preview_delay), Modifier.semantics { heading() },
                        style = VortXTheme.type.cardTitle, color = colors.textPrimary)
                    FlowRow(Modifier.selectableGroup(), horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        SeekPreviewSettings.delays.forEach { delay ->
                            val label = if (delay == 0) stringResource(R.string.picture_preview_instant)
                                else stringResource(R.string.picture_preview_delay_ms, delay)
                            PictureChoice(label, options.delayMs == delay) {
                                failed = !menu.save(options.copy(delayMs = delay))
                            }
                        }
                    }
                    Text(stringResource(R.string.picture_preview_how), color = colors.textSecondary)
                }
            }
            if (failed) Text(stringResource(R.string.picture_preview_failed), color = colors.textPrimary,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                GlassButton(onClick = { adjust(PictureValues()) }) { Text(stringResource(R.string.picture_preview_reset)) }
                GlassButton(onClick = dismiss) { Text(stringResource(R.string.picture_preview_done)) }
            }
        }
    }
}

@Composable
private fun PictureChoice(label: String, active: Boolean, modifier: Modifier = Modifier, choose: () -> Unit) {
    var focused by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    Text(if (active) "✓ $label" else label, style = VortXTheme.type.cardTitle, color = colors.textPrimary,
        modifier = modifier.heightIn(min = 48.dp)
            .background(colors.surface2, VortXShapes.control)
            .border(if (focused) 3.dp else 1.dp,
                if (focused) colors.textPrimary else if (active) colors.accentBright else colors.hairline, VortXShapes.control)
            .onFocusChanged { focused = it.isFocused }
            .selectable(active, role = Role.RadioButton, onClick = choose)
            .padding(12.dp))
}

@Composable
private fun PictureSlider(labelId: Int, value: Int, range: IntRange, change: (Int) -> Unit) {
    val label = stringResource(labelId)
    val colors = VortXTheme.colors
    var focused by remember { mutableStateOf(false) }
    Text("$label  $value", color = colors.textPrimary, modifier = Modifier.clearAndSetSemantics { })
    Slider(value = value.toFloat(), onValueChange = { change(it.roundToInt().coerceIn(range)) },
        valueRange = range.first.toFloat()..range.last.toFloat(), steps = range.last - range.first - 1,
        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
            .then(if (focused) Modifier.border(2.dp, colors.textPrimary, VortXShapes.control) else Modifier)
            .onFocusChanged { focused = it.isFocused }
            .semantics { contentDescription = label; stateDescription = value.toString() }
            .onPreviewKeyEvent {
                val delta = when (it.key) {
                    Key.DirectionLeft -> -1
                    Key.DirectionRight -> 1
                    else -> return@onPreviewKeyEvent false
                }
                if (!it.nativeKeyEvent.hasNoModifiers()) return@onPreviewKeyEvent false
                if (it.type == KeyEventType.KeyDown) change((value + delta).coerceIn(range))
                true
            })
}
