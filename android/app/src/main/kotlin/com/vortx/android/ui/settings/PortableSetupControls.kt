package com.vortx.android.ui.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.LocalSaveableStateRegistry
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.key.*
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.ui.screens.ToggleRow
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme

private enum class SetupAction { EXPORT, IMPORT, RESET }
private class SetupReview(val action: SetupAction, val setup: PortableSetup)

private fun SetupGroup.title() = when (this) {
    SetupGroup.GRADIENT -> R.string.viewer_background
    SetupGroup.FONT -> R.string.viewer_typeface
    SetupGroup.SIZING -> R.string.viewer_comfortable
    SetupGroup.SIMPLE -> R.string.simple_view
    SetupGroup.NAVIGATION -> R.string.viewer_navigation
    SetupGroup.MARGIN -> R.string.viewer_safe
}

private fun SetupGroup.label(value: Int) = when (this) {
    SetupGroup.GRADIENT -> when (value) {
        1 -> R.string.viewer_background_dusk
        2 -> R.string.viewer_background_ocean
        else -> R.string.viewer_background_off
    }
    SetupGroup.FONT -> when (value) {
        1 -> R.string.viewer_typeface_serif
        3 -> R.string.viewer_typeface_sans
        else -> R.string.viewer_typeface_default
    }
    SetupGroup.NAVIGATION -> when (value) {
        0 -> R.string.viewer_navigation_bottom
        1 -> R.string.viewer_navigation_top
        2 -> R.string.viewer_navigation_auto
        else -> R.string.viewer_navigation_side
    }
    else -> if (value == 1) R.string.setup_on else R.string.setup_off
}

@Composable
internal fun PortableSetupButton(viewer: ViewerLayoutState, tv: Boolean) {
    if (!viewer.permitsSetup) return
    val keyboard = tv || LocalInputModeManager.current.inputMode == InputMode.Keyboard
    val opener = remember { FocusRequester() }
    var showing by remember(viewer, tv) { mutableStateOf(false) }
    var restore by remember(viewer, tv) { mutableStateOf(false) }
    GlassButton(
        { if (viewer.current(viewer.value)) showing = true },
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm).heightIn(min = 48.dp).focusRequester(opener),
    ) { Text(stringResource(R.string.setup_transfer)) }
    if (showing) key(viewer, tv) {
        val dismiss = { showing = false; restore = keyboard }
        Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
            SetupDialog(viewer, tv, keyboard, dismiss)
        }
    }
    LaunchedEffect(restore) {
        if (restore) {
            withFrameNanos { }
            opener.requestFocus()
            restore = false
        }
    }
}

@Composable
private fun SetupDialog(viewer: ViewerLayoutState, tv: Boolean, keyboard: Boolean, dismiss: () -> Unit) {
    val title = stringResource(R.string.setup_title)
    val closeFocus = remember { FocusRequester() }
    var before by remember { mutableStateOf(viewer.value) }
    var review by remember { mutableStateOf<SetupReview?>(null) }
    var undo by remember { mutableStateOf<ViewerLayout?>(null) }
    var input by remember { mutableStateOf("") }
    var output by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf<Int?>(null) }
    var file by remember { mutableStateOf<SetupFileRequest?>(null) }
    val busy = file != null

    fun inspect(text: String) {
        if (!viewer.current(before)) return
        val setup = PortableSetup.parse(text)
        status = if (setup == null) R.string.setup_invalid else null
        if (setup != null) {
            input = ""
            review = SetupReview(SetupAction.IMPORT, setup)
        }
    }

    fun save(next: ViewerLayout, reverting: Boolean) {
        if (!viewer.saveSetup(before, next)) {
            status = R.string.setup_failed
            return
        }
        undo = if (reverting) null else before
        before = next
        review = null
        status = if (reverting) R.string.setup_restored else R.string.setup_saved
    }

    file?.let { request ->
        PortableSetupFile(request, { file === request && viewer.current(before) }, { file = null }) { text ->
            file = null
            if (text == null) status = R.string.setup_file_failed
            else if (request.output != null) status = R.string.setup_file_saved
            else inspect(text)
        }
    }

    Column(
        Modifier.padding(16.dp).widthIn(max = 580.dp).fillMaxWidth().heightIn(max = 640.dp)
            .background(VortXTheme.colors.surface1, VortXShapes.card).padding(16.dp)
            .semantics { paneTitle = title }.onPreviewKeyEvent {
                if (it.key != Key.Escape) false else {
                    if (it.type == KeyEventType.KeyUp) dismiss()
                    true
                }
            },
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        GlassButton(dismiss, modifier = Modifier.focusRequester(closeFocus).heightIn(min = 48.dp)) {
            Text(stringResource(R.string.setup_close))
        }
        val pending = review
        val exported = output
        val original = undo
        val valid = viewer.value == before && viewer.current(before)
        Column(
            Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(4.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(title, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
            (if (valid) status else R.string.settings_order_failed)?.let {
                Text(stringResource(it), style = VortXTheme.type.body, modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
            }
            if (valid) when {
                pending != null -> SetupReviewRows(pending, before, tv) { selected ->
                    if (review !== pending || !viewer.current(before)) return@SetupReviewRows
                    if (pending.action == SetupAction.EXPORT) {
                        output = pending.setup.code(selected)
                        review = null
                    } else save(pending.setup.applying(selected, before, tv), false)
                }
                exported != null -> {
                    Text(stringResource(R.string.setup_ready), style = VortXTheme.type.body)
                    SelectionContainer { Text(exported, style = VortXTheme.type.cardTitle) }
                    SetupActionButton(R.string.setup_save, !busy) {
                        if (file == null && viewer.current(before)) file = SetupFileRequest(exported)
                    }
                }
                original != null -> SetupActionButton(R.string.setup_undo) { save(original, true) }
                status != R.string.setup_restored -> {
                    Text(stringResource(R.string.setup_summary), style = VortXTheme.type.body)
                    SetupActionButton(R.string.setup_export, !busy) {
                        status = null
                        review = SetupReview(SetupAction.EXPORT, PortableSetup.from(before, tv))
                    }
                    SetupActionButton(R.string.setup_reset, !busy) {
                        status = null
                        review = SetupReview(SetupAction.RESET, PortableSetup.from(ViewerLayout(), tv))
                    }
                    CompositionLocalProvider(LocalSaveableStateRegistry provides null) {
                        OutlinedTextField(input, { text ->
                            input = text.takeIf { it.length <= PortableSetup.LIMIT }.orEmpty()
                            status = if (input == text) null else R.string.setup_invalid
                        }, singleLine = true, enabled = !busy, label = { Text(stringResource(R.string.setup_code)) },
                            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii),
                            modifier = Modifier.fillMaxWidth())
                    }
                    SetupActionButton(R.string.setup_preview, !busy && input.isNotBlank()) { inspect(input) }
                    SetupActionButton(R.string.setup_open, !busy) {
                        if (file == null && viewer.current(before)) {
                            input = ""
                            status = null
                            file = SetupFileRequest(null)
                        }
                    }
                }
                else -> Unit
            }
        }
        LaunchedEffect(keyboard, pending, exported, original, valid) {
            if (keyboard) {
                withFrameNanos { }
                closeFocus.requestFocus()
            }
        }
    }
}

@Composable
private fun SetupActionButton(label: Int, enabled: Boolean = true, action: () -> Unit) {
    GlassButton(action, modifier = Modifier.heightIn(min = 48.dp), enabled = enabled) { Text(stringResource(label)) }
}

@Composable
private fun SetupReviewRows(review: SetupReview, before: ViewerLayout, tv: Boolean, confirm: (Set<SetupGroup>) -> Unit) {
    val current = PortableSetup.from(before, tv)
    var selected by remember(review) { mutableStateOf(emptySet<SetupGroup>()) }
    val exporting = review.action == SetupAction.EXPORT
    val heading = when (review.action) {
        SetupAction.EXPORT -> R.string.setup_include
        SetupAction.IMPORT -> R.string.setup_review
        SetupAction.RESET -> R.string.setup_defaults
    }
    Text(stringResource(heading), style = VortXTheme.type.cardTitle)
    for ((group, value) in review.setup.choices) {
        val title = stringResource(group.title())
        val old = current.choices[group]
        if (old == null || !group.supports(value, tv)) {
            Text(stringResource(R.string.setup_skip, title), style = VortXTheme.type.body)
        } else if (!exporting && old == value) {
            Text(stringResource(R.string.setup_same, title, stringResource(group.label(value))), style = VortXTheme.type.body)
        } else {
            val next = stringResource(group.label(value))
            val detail = if (exporting) next else stringResource(R.string.setup_change, stringResource(group.label(old)), next)
            ToggleRow(title, detail, group in selected) { selected = if (it) selected + group else selected - group }
        }
    }
    SetupActionButton(if (exporting) R.string.setup_create else R.string.setup_apply, selected.isNotEmpty()) {
        if (selected.isNotEmpty()) confirm(selected)
    }
}
