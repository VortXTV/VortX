package com.vortx.android.ui.badges

import android.view.KeyEvent
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme

private enum class ExampleSource(val label: Int, val filename: String) {
    Film(R.string.badge_sample_film, "Orbit.2026.2160p.Remux.DV.HDR10.HEVC.Atmos.7.1.English.Spanish.18.4 GB.mkv"),
    Web(R.string.badge_sample_web, "Bridge.2026.1080p.WEB-DL.H.264.DDP.5.1.English.2.3 GB.mkv"),
    Server(R.string.badge_sample_server, "Ridge.2026.720p.BluRay.AV1.AAC.French.890 MB.mkv"),
    Warning(R.string.badge_sample_warning, "Harbour.2026.720p.CAM.mkv"),
    Custom(R.string.badge_filename, ""),
}

internal fun badgePreviewFacts(filename: String, direct: Boolean) =
    StreamRanking.badgeFacts(StreamSource(id = "preview", addon = "", title = "", filename = filename,
        isMediaServer = direct), showSwarm = false)

@Composable
internal fun BadgeEditorPreview(art: BadgeArt, filename: String = ExampleSource.Film.filename, direct: Boolean = false) {
    val facts = remember(filename, direct) { badgePreviewFacts(filename, direct) }
    Column(Modifier.fillMaxWidth().background(VortXTheme.colors.canvas, RoundedCornerShape(12.dp)).padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(stringResource(R.string.badge_preview), style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
        SourceFactBadges(art, facts, preview = true)
    }
}

@Composable
internal fun BadgeStyleButtons(style: String, choose: (String) -> Unit) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        listOf("classic" to R.string.badge_classic, "plain" to R.string.badge_plain,
            "tinted" to R.string.badge_tinted).forEach { (id, label) ->
            BadgeButton(stringResource(label), { choose(id) }, Modifier.testTag("badge-style-$id"), chosen = style == id)
        }
    }
}

/** Drafts live only for this admission. Saving an override never submits a picker edit. */
@Composable
internal fun SourceBadgeEditor(tv: Boolean, session: BadgeSession, close: () -> Unit) {
    val opening = remember(session.keys) { session }
    var draftOverride by remember { mutableStateOf(opening.localPack) }
    val draft = draftOverride ?: BadgePack.from(opening.profilePrefs)
    var example by remember { mutableStateOf(ExampleSource.Film) }
    var customName by remember { mutableStateOf("") }
    var tint by remember { mutableStateOf<String?>(null) }
    var importing by remember { mutableStateOf(false) }
    var resumeCategory by remember { mutableStateOf<String?>(null) }
    var failure by remember { mutableStateOf(false) }
    val scroll = rememberScrollState()
    val art = rememberBadgeArt(draft.preferences(), tv, draftOverride)
    val category = tint
    if (category != null) {
        BadgePanel(tv, { tint = null }) { first ->
            TintPicker(art, category, first) { draftOverride = draft.copy(tints = it.tints) }
            BadgeButton(stringResource(R.string.badge_done), { tint = null }, Modifier.testTag("badge-colour-done"))
        }
        return
    }
    if (importing) {
        BadgeImportPanel(tv, draft, opening.isCurrent, { importing = false }) {
            draftOverride = it
            importing = false
        }
        return
    }

    Dialog(onDismissRequest = close, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        val colors = VortXTheme.colors
        val first = remember { FocusRequester() }
        val focusId = remember { resumeCategory }
        Surface(modifier = Modifier.padding(12.dp).widthIn(max = 660.dp).fillMaxWidth().heightIn(max = 780.dp)
            .imePadding().onPreviewKeyEvent {
                val event = it.nativeKeyEvent
                if (event.keyCode != KeyEvent.KEYCODE_MENU && event.keyCode != KeyEvent.KEYCODE_ESCAPE) false
                else {
                    if (event.action == KeyEvent.ACTION_UP && !event.isCanceled) close()
                    true
                }
            }, shape = RoundedCornerShape(20.dp), color = colors.control, contentColor = colors.textPrimary) {
            BoxWithConstraints(Modifier.fillMaxWidth().padding(16.dp)) {
                val pinPreview = maxHeight >= 460.dp && maxWidth >= 310.dp && LocalDensity.current.fontScale <= 1.3f
                val preview: @Composable () -> Unit = {
                    BadgeEditorPreview(art, if (example == ExampleSource.Custom) customName else example.filename,
                        direct = example == ExampleSource.Server)
                }
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text(stringResource(R.string.badge_edit), style = VortXTheme.type.sectionTitle)
                    if (pinPreview) preview()
                    Column(Modifier.weight(1f, fill = false).verticalScroll(scroll),
                        verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        if (!pinPreview) preview()
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            ExampleSource.entries.forEach { source ->
                                BadgeButton(stringResource(source.label), { example = source },
                                    when {
                                        source == ExampleSource.Film && focusId == null -> Modifier.focusRequester(first)
                                        source == ExampleSource.Custom -> Modifier.testTag("badge-filename")
                                        else -> Modifier
                                    },
                                    chosen = example == source)
                            }
                        }
                        if (example == ExampleSource.Custom) {
                            OutlinedTextField(customName, { if (it.length <= 512) customName = it },
                                modifier = Modifier.fillMaxWidth().testTag("badge-name"), label = { Text(stringResource(R.string.badge_filename)) },
                                singleLine = true)
                        }
                        Text(stringResource(R.string.badge_scope), style = VortXTheme.type.body, color = colors.textSecondary)
                        BadgeStyleButtons(draft.style) { draftOverride = draft.copy(style = it) }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            for ((preset, label) in listOf(BadgePreset.All to R.string.badge_all,
                                BadgePreset.Essentials to R.string.badge_essentials, BadgePreset.Technical to R.string.badge_technical)) {
                                val next = draft.preset(preset)
                                BadgeButton(stringResource(label), { draftOverride = next }, chosen = draft == next)
                            }
                        }
                        BadgeTransferControls(draft, opening.isCurrent) { resumeCategory = null; importing = true }
                        Text(stringResource(R.string.badge_order), style = VortXTheme.type.cardTitle)
                        Text(stringResource(if (draft.style == "tinted") R.string.badge_colour_help else R.string.badge_layout_help),
                            style = VortXTheme.type.label, color = colors.textSecondary)
                        draft.order.forEachIndexed { index, id ->
                            key(id) {
                                BadgeCategoryRow(art, draft, index, id,
                                    if (focusId == id) Modifier.focusRequester(first) else Modifier,
                                    { draftOverride = it }, { resumeCategory = id; tint = id })
                            }
                        }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            BadgeButton(stringResource(R.string.badge_reset_layout), { draftOverride = BadgePack() })
                            BadgeButton(stringResource(R.string.badge_use_profile), { draftOverride = null }, chosen = draftOverride == null)
                        }
                    }
                    if (failure) Text(stringResource(R.string.badge_save_error), Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                        style = VortXTheme.type.label)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        BadgeButton(stringResource(R.string.badge_save), {
                            if (opening.isCurrent() && opening.savePack(draftOverride)) close() else failure = true
                        }, Modifier.testTag("badge-save"), chosen = true)
                        BadgeButton(stringResource(R.string.badge_cancel), close, quiet = true)
                    }
                }
            }
        }
        if (tv) LaunchedEffect(Unit) { first.requestFocus() }
    }
}

@Composable
private fun BadgeCategoryRow(art: BadgeArt, draft: BadgePack, index: Int, id: String,
                             colourFocus: Modifier, change: (BadgePack) -> Unit, tint: () -> Unit) {
    val sample = badgeExamples.getValue(id)
    val title = stringResource(sample.title)
    val hidden = id in draft.hidden
    val colors = VortXTheme.colors
    val action = stringResource(if (hidden) R.string.badge_show_category else R.string.badge_hide_category, title)
    val colourAction = stringResource(R.string.badge_colour_for, title)
    val position = stringResource(R.string.badge_position, index + 1, title)
    val anchor = remember { BringIntoViewRequester() }
    Column(Modifier.fillMaxWidth().bringIntoViewRequester(anchor).background(colors.canvas, RoundedCornerShape(14.dp)).padding(10.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(position, Modifier.weight(1f),
                style = VortXTheme.type.cardTitle, color = if (hidden) colors.textSecondary else colors.textPrimary)
            if (hidden) Text(stringResource(R.string.badge_hidden), style = VortXTheme.type.label, color = colors.textSecondary)
            else PresentedSourceBadge(art, PresentedBadge(sample.kind, sample.text, title), spokenByRow = false)
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            BadgeButton(stringResource(if (hidden) R.string.badge_show else R.string.badge_hide), { change(draft.toggle(id)) },
                Modifier.testTag("badge-toggle-$id").semantics { contentDescription = action })
            for (up in listOf(true, false)) {
                val move = stringResource(if (up) R.string.badge_move_up else R.string.badge_move_down, title)
                val enabled = if (up) index > 0 else index < draft.order.lastIndex
                var focused by remember { mutableStateOf(false) }
                LaunchedEffect(index) { if (focused) anchor.bringIntoView() }
                val tag = if (up) "badge-up-$id" else "badge-down-$id"
                Box(Modifier.size(48.dp).testTag(tag).onFocusChanged { focused = it.isFocused }
                    .border(if (focused) 3.dp else 1.dp, if (focused) colors.textPrimary else colors.hairline, RoundedCornerShape(12.dp))
                    .semantics {
                        contentDescription = move
                        stateDescription = position
                        role = Role.Button
                        if (!enabled) disabled()
                    }
                    .badgeClick { if (enabled) change(draft.move(id, if (up) -1 else 1)) },
                    contentAlignment = Alignment.Center) {
                    Icon(if (up) VortXIcons.chevronUp else VortXIcons.chevronDown, contentDescription = null,
                        tint = if (enabled) colors.textPrimary else colors.textSecondary.copy(alpha = .5f))
                }
            }
            if (draft.style == "tinted") BadgeButton(stringResource(R.string.badge_colour), tint,
                colourFocus.testTag("badge-colour-$id").semantics { contentDescription = colourAction })
        }
    }
}
