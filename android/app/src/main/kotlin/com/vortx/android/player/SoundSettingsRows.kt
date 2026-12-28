package com.vortx.android.player

import android.content.Context
import android.content.SharedPreferences
import android.text.format.DateFormat
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXTheme
import java.time.LocalTime
import java.time.format.DateTimeFormatter

internal fun currentSoundRules(context: Context): SoundRules {
    val viewer = CaptionViewer.current(context) ?: return SoundRules()
    return SoundRulesFile(captionFile(context), viewer.key).read()
}

internal fun soundTime(context: Context, minute: Int): String {
    val pattern = if (DateFormat.is24HourFormat(context)) "HH:mm" else "h:mm a"
    return LocalTime.of(minute / 60, minute % 60).format(
        DateTimeFormatter.ofPattern(pattern, context.resources.configuration.locales[0]))
}

internal class SoundSettingsEditor(val slot: SoundRulesFile, val current: () -> Boolean) {
    var rules by mutableStateOf(slot.read())
    var retired = false

    fun save(expected: SoundRules, next: SoundRules) {
        ContinueWatchingOwnerGate.serialized {
            if (slot.replace(expected, next) { !retired && rules == expected && current() }) rules = next
        }
    }
}

@Composable
internal fun rememberSoundSettings(viewer: CaptionViewer?): SoundSettingsEditor? {
    if (viewer == null) return null
    val context = LocalContext.current.applicationContext
    val file = remember(context) { captionFile(context) }
    val editor = remember(file, viewer) {
        SoundSettingsEditor(SoundRulesFile(file, viewer.key)) { viewer == CaptionViewer.current(context) }
    }
    DisposableEffect(editor) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if ((key == null || key == editor.slot.key) && !editor.retired && editor.current()) editor.rules = editor.slot.read()
        }
        file.registerOnSharedPreferenceChangeListener(listener)
        onDispose {
            editor.retired = true
            file.unregisterOnSharedPreferenceChangeListener(listener)
        }
    }
    return editor
}

/** Shared touch and D-pad adjustments. The host supplies its existing switch with the appropriate focus treatment. */
@Composable
internal fun SoundSettingsRows(
    editor: SoundSettingsEditor?,
    output: AudioOutputMode,
    toggle: @Composable (String, String?, Boolean, () -> Unit) -> Unit,
) {
    val rules = editor?.rules ?: return
    val context = LocalContext.current
    val colors = VortXTheme.colors
    val spacing = VortXTheme.spacing
    toggle(stringResource(R.string.sound_night_schedule), stringResource(R.string.sound_night_detail),
        rules.nightEnabled) { editor.save(rules, rules.copy(nightEnabled = !rules.nightEnabled)) }
    if (rules.nightEnabled) {
        SoundStep(stringResource(R.string.sound_start, soundTime(context, rules.start))) {
            editor.save(rules, rules.copy(start = Math.floorMod(rules.start + 15 * it, 1440)))
        }
        SoundStep(stringResource(R.string.sound_end, soundTime(context, rules.end))) {
            editor.save(rules, rules.copy(end = Math.floorMod(rules.end + 15 * it, 1440)))
        }
        if (!rules.scheduled) Text(stringResource(R.string.sound_equal_times),
            style = VortXTheme.type.body.copy(color = colors.textPrimary),
            modifier = Modifier.padding(horizontal = spacing.sm).semantics { liveRegion = LiveRegionMode.Polite })
    }
    SoundStep(stringResource(R.string.sound_ceiling, rules.ceiling), rules.ceiling > 5, rules.ceiling < 100) {
        editor.save(rules, rules.copy(ceiling = (rules.ceiling + 5 * it).coerceIn(5, 100)))
    }
    Text(stringResource(R.string.sound_ceiling_detail), style = VortXTheme.type.label.copy(color = colors.textSecondary),
        modifier = Modifier.padding(horizontal = spacing.sm, vertical = spacing.xs))
    if (MpvEngineFactory.isBundled && output == AudioOutputMode.PASSTHROUGH) {
        Text(stringResource(R.string.sound_decode_detail), style = VortXTheme.type.body.copy(color = colors.textPrimary),
            modifier = Modifier.padding(horizontal = spacing.sm, vertical = spacing.xs))
        for (codec in ReceiverCodec.entries) {
            val label = when (codec) {
                ReceiverCodec.AC3 -> "AC-3"
                ReceiverCodec.EAC3 -> "E-AC-3"
                ReceiverCodec.TRUEHD -> "TrueHD"
                ReceiverCodec.DTS -> "DTS / DTS-HD"
            }
            val decode = codec in rules.decode
            toggle(stringResource(R.string.sound_decode, label), null, decode) {
                editor.save(rules, rules.copy(decode = if (decode) rules.decode - codec else rules.decode + codec))
            }
        }
    }
}

@Composable
private fun SoundStep(label: String, lower: Boolean = true, raise: Boolean = true, adjust: (Int) -> Unit) {
    val spacing = VortXTheme.spacing
    Row(Modifier.fillMaxWidth().padding(horizontal = spacing.sm, vertical = spacing.xs),
        horizontalArrangement = Arrangement.spacedBy(spacing.xs), verticalAlignment = Alignment.CenterVertically) {
        Text(label, modifier = Modifier.weight(1f).semantics { liveRegion = LiveRegionMode.Polite },
            style = VortXTheme.type.body.copy(color = VortXTheme.colors.textPrimary))
        for (step in listOf(-1, 1)) {
            val description = stringResource(if (step < 0) R.string.sound_lower else R.string.sound_raise, label)
            GlassButton(onClick = { adjust(step) }, enabled = if (step < 0) lower else raise,
                modifier = Modifier.heightIn(min = 48.dp)) {
                Text(if (step < 0) "−" else "+", modifier = Modifier.clearAndSetSemantics { contentDescription = description })
            }
        }
    }
}
