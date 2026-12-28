package com.vortx.android.ui.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.key.*
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.vortx.android.R
import com.vortx.android.ui.screens.BrowseChoice
import com.vortx.android.ui.screens.SettingsSection
import com.vortx.android.ui.screens.ToggleRow
import com.vortx.android.ui.theme.GlassButton
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.visibleBackground
import kotlinx.coroutines.launch

/** These controls live outside the editable list, even if every optional section was hidden. */
@Composable
internal fun SimpleViewControls(
    viewer: ViewerLayoutState,
    order: SettingsOrderState,
    menu: SettingsMenu<*>,
    keyboard: Boolean,
    searching: Boolean,
    clearSearch: () -> Unit,
    row: @Composable (String, String, FocusRequester, () -> Unit) -> Unit,
) {
    val layout = viewer.value
    val toggleFocus = remember { FocusRequester() }
    val allFocus = remember { FocusRequester() }
    var preview by remember(viewer) { mutableStateOf<ViewerLayout?>(null) }
    var restore by remember(viewer) { mutableStateOf(false) }
    var failed by remember(viewer) { mutableStateOf(false) }

    fun dismiss() {
        preview = null
        restore = keyboard
    }

    fun apply(before: ViewerLayout) {
        failed = !viewer.save(before, before.copy(simple = !before.simple))
        if (!failed) {
            order.showAll = false
            clearSearch()
        }
        dismiss()
    }

    if (layout.simple) {
        val expand = !viewer.expanded || searching
        row(
            stringResource(if (expand) R.string.simple_view_all else R.string.simple_view_less),
            stringResource(if (expand) R.string.simple_view_all_detail else R.string.simple_view_less_detail),
            allFocus,
        ) {
            clearSearch()
            viewer.expanded = expand
        }
    }
    row(
        stringResource(if (layout.simple) R.string.simple_view_off else R.string.simple_view),
        stringResource(if (layout.simple) R.string.simple_view_off_detail else R.string.simple_view_hint),
        toggleFocus,
    ) {
        if (layout.simple) apply(layout) else preview = layout
    }
    if (failed) LayoutSaveError()
    preview?.let { before ->
        val count = menu.visible(order.layout, simple = true).size
        SimpleViewPreview(count, menu.ids.size, keyboard, ::dismiss) { apply(before) }
    }
    LaunchedEffect(restore) {
        if (restore) {
            withFrameNanos { }
            (if (viewer.value.simple) allFocus else toggleFocus).requestFocus()
            restore = false
        }
    }
}

@Composable
private fun SimpleViewPreview(count: Int, total: Int, keyboard: Boolean, dismiss: () -> Unit, apply: () -> Unit) {
    Dialog(onDismissRequest = dismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        SimpleViewPreviewContent(count, total, keyboard, dismiss, apply)
    }
}

@Composable
internal fun SimpleViewPreviewContent(count: Int, total: Int, keyboard: Boolean, dismiss: () -> Unit, apply: () -> Unit) {
    val title = stringResource(R.string.simple_view)
    val cancel = remember { FocusRequester() }
    val reader = remember { FocusRequester() }
    val scroll = rememberScrollState()
    val scope = rememberCoroutineScope()
    var reading by remember { mutableStateOf(false) }
    Column(
        Modifier.padding(16.dp).widthIn(max = 560.dp).fillMaxWidth().heightIn(max = 600.dp)
            .background(VortXTheme.colors.surface1, VortXShapes.card).padding(20.dp)
            .semantics { paneTitle = title }
            .onPreviewKeyEvent {
                if (it.key != Key.Escape) false else {
                    if (it.type == KeyEventType.KeyUp) dismiss()
                    true
                }
            },
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(
            Modifier.weight(1f, fill = false)
                .then(if (reading) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.control) else Modifier)
                .verticalScroll(scroll)
                .focusRequester(reader)
                .onFocusChanged { reading = it.isFocused }
                .onPreviewKeyEvent { event ->
                    val step = when {
                        event.key == Key.DirectionDown && scroll.canScrollForward -> 1
                        event.key == Key.DirectionUp && scroll.canScrollBackward -> -1
                        else -> return@onPreviewKeyEvent false
                    }
                    if (event.type == KeyEventType.KeyDown) {
                        scope.launch { scroll.scrollBy(step * scroll.viewportSize * 0.75f) }
                    }
                    true
                }
                .focusable(keyboard && scroll.maxValue > 0)
                .padding(6.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Text(title, style = VortXTheme.type.sectionTitle, modifier = Modifier.semantics { heading() })
            Text(stringResource(R.string.simple_view_count, count, total), style = VortXTheme.type.cardTitle)
            Text(stringResource(R.string.simple_view_preview), style = VortXTheme.type.body)
            Text(stringResource(R.string.simple_view_access), style = VortXTheme.type.body)
            Text(stringResource(R.string.settings_order_local), style = VortXTheme.type.label)
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            GlassButton(dismiss, modifier = Modifier.focusRequester(cancel).heightIn(min = 48.dp)) {
                Text(stringResource(R.string.settings_order_cancel))
            }
            GlassButton(apply, modifier = Modifier.heightIn(min = 48.dp)) {
                Text(stringResource(R.string.settings_order_apply))
            }
        }
    }
    LaunchedEffect(keyboard) {
        if (keyboard) {
            withFrameNanos { }
            (if (scroll.maxValue > 0) reader else cancel).requestFocus()
        }
    }
}

@Composable
private fun LayoutSaveError() {
    Text(stringResource(R.string.settings_order_failed), style = VortXTheme.type.label,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite })
}

@Composable
internal fun ViewerLayoutControls(tv: Boolean) {
    val viewer = LocalViewerLayout.current ?: return
    val layout = viewer.value
    var failed by remember(viewer) { mutableStateOf(false) }
    fun update(next: ViewerLayout) { failed = !viewer.save(layout, next) }

    SettingsSection(stringResource(R.string.viewer_layout), stringResource(R.string.settings_order_local)) {
        BrowseChoice(tv, stringResource(R.string.viewer_background), layout.background, listOf(
            ViewerBackground.OFF to stringResource(R.string.viewer_background_off),
            ViewerBackground.DUSK to stringResource(R.string.viewer_background_dusk),
            ViewerBackground.OCEAN to stringResource(R.string.viewer_background_ocean),
        )) { update(layout.copy(background = it)) }
        if (layout.visibleBackground() != layout.background) {
            LayoutNote(stringResource(R.string.viewer_gradient_paused))
        }
        BrowseChoice(tv, stringResource(R.string.viewer_typeface), layout.typeface, listOf(
            ViewerTypeface.DEFAULT to stringResource(R.string.viewer_typeface_default),
            ViewerTypeface.SANS to stringResource(R.string.viewer_typeface_sans),
            ViewerTypeface.SERIF to stringResource(R.string.viewer_typeface_serif),
        )) { update(layout.copy(typeface = it)) }
        ToggleRow(stringResource(R.string.viewer_comfortable), stringResource(R.string.viewer_comfortable_hint, 12),
            layout.comfortable) { update(layout.copy(comfortable = it)) }
        val navigation = stringResource(R.string.viewer_navigation)
        val top = stringResource(R.string.viewer_navigation_top)
        if (tv) {
            BrowseChoice(true, navigation, layout.topOnTv, listOf(
                false to stringResource(R.string.viewer_navigation_side), true to top,
            )) { update(layout.copy(topOnTv = it)) }
            ToggleRow(stringResource(R.string.viewer_safe), stringResource(R.string.viewer_safe_detail),
                layout.extraTvInsets) { update(layout.copy(extraTvInsets = it)) }
        } else {
            BrowseChoice(false, navigation, layout.navigation, listOf(
                ViewerNavigation.AUTO to stringResource(R.string.viewer_navigation_auto),
                ViewerNavigation.TOP to top,
                ViewerNavigation.BOTTOM to stringResource(R.string.viewer_navigation_bottom),
            )) { update(layout.copy(navigation = it)) }
            LayoutNote(stringResource(R.string.viewer_navigation_hint))
        }
        if (failed) LayoutSaveError()
        PortableSetupButton(viewer, tv)
    }
}

@Composable
private fun LayoutNote(text: String) {
    Text(text, style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary,
        modifier = Modifier.padding(horizontal = VortXTheme.spacing.sm))
}
