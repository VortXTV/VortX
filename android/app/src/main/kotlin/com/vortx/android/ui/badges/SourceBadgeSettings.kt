package com.vortx.android.ui.badges

import android.view.KeyEvent
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.core.graphics.ColorUtils
import com.vortx.android.R
import com.vortx.android.engine.SourceRowFacts
import com.vortx.android.engine.StreamRanking
import com.vortx.android.ui.components.Badge
import com.vortx.android.ui.components.BadgeStyle
import com.vortx.android.ui.screens.SettingsSection
import com.vortx.android.ui.theme.VortXTheme

private data class BadgeListState(val session: BadgeSession, val tv: Boolean, val playbackPending: Boolean)
private val LocalBadgeList = compositionLocalOf<BadgeListState?> { null }

@Composable
internal fun SourceBadgeList(tv: Boolean, playbackPending: Boolean = false,
                             content: @Composable (styled: Boolean) -> Unit) {
    val session = rememberBadgeSession()
    val styled = !playbackPending && !session.blocked && if (session.localPack == null) {
        session.prefs.style != "classic" && session.isCurrent()
    } else session.isCurrent()
    // Apply a saved order and visibility before any row paints or speaks. Legacy styling can wait a frame.
    val art = if (styled && session.localPack != null) {
        rememberBadgeArt(session.prefs, tv, session.localPack)
    } else {
        var mounted by remember(session.keys, styled) { mutableStateOf(false) }
        if (styled && !mounted) LaunchedEffect(session.keys) { withFrameNanos { }; mounted = true }
        if (styled && mounted) rememberBadgeArt(session.prefs, tv) else null
    }
    CompositionLocalProvider(
        LocalBadgeList provides BadgeListState(session, tv, playbackPending),
        LocalBadgeArt provides art,
    ) { content(styled) }
}

@Composable
internal fun SourceBadgeChooser(hasRows: Boolean, resolving: Boolean, previewFacts: SourceRowFacts?) {
    val (session, tv, pending) = LocalBadgeList.current ?: return
    // Both shells leave the detail composition during playback, PIN entry and profile picking.
    // Let a pending auto-play consume this list first. Leaving the list records no answer.
    if (previewFacts == null || !session.prefs.canOffer(hasRows, session.kids, session.blocked, resolving || pending)) return
    var ready by remember(session.keys) { mutableStateOf(false) }
    LaunchedEffect(session.keys) { withFrameNanos { }; ready = true }
    if (!ready || !session.isCurrent()) return
    fun choose(style: String) = session.update(session.prefs.choose(style))
    BadgePanel(tv, { choose("classic") }) { first ->
        Text(stringResource(R.string.badge_chooser), style = VortXTheme.type.sectionTitle)
        Text(stringResource(R.string.badge_chooser_help), style = VortXTheme.type.body)
        for ((id, label) in listOf("plain" to R.string.badge_plain, "tinted" to R.string.badge_tinted)) {
            val art = rememberBadgeArt(session.prefs.copy(style = id), tv)
            Column(Modifier.fillMaxWidth().background(VortXTheme.colors.canvas, RoundedCornerShape(12.dp)).padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(stringResource(R.string.badge_first_source), style = VortXTheme.type.label)
                SourceFactBadges(art, previewFacts)
                Text(stringResource(R.string.badge_quality_only), style = VortXTheme.type.label)
                SourceFactBadges(art, previewFacts.resolutionOnly())
            }
            BadgeButton(stringResource(label), onClick = { choose(id) },
                modifier = if (id == "plain") Modifier.focusRequester(first) else Modifier)
        }
        BadgeButton(stringResource(R.string.badge_keep), { choose("classic") }, quiet = true)
    }
}

/** A partial preview can only remove known information, never add an example format. */
internal fun SourceRowFacts.resolutionOnly() =
    SourceRowFacts(quality, emptyList(), emptyList(), emptyList(), showsCached = false)

/** No provider text, handles or links enter either the preview or its spoken description. */
@Composable
internal fun SourceFactBadges(art: BadgeArt, facts: SourceRowFacts, preview: Boolean = false) {
    val cached = if (art.tv) "Instant" else "Cached"
    val arranged = art.arranged(facts.quality, facts.pills, facts.facts)
    val summary = remember(facts, cached, arranged) {
        val formats = arranged?.joinToString(", ") { it.spoken } ?: StreamRanking.spokenRowFacts(facts)
        listOfNotNull(cached.takeIf { facts.showsCached }, formats.ifBlank { null }).joinToString(", ")
    }
    if (summary.isEmpty()) {
        if (arranged == null || preview) {
            Text(stringResource(if (arranged == null) R.string.badge_no_details else R.string.badge_preview_empty),
                style = VortXTheme.type.label)
        }
        return
    }
    FlowRow(
        modifier = Modifier.clearAndSetSemantics { contentDescription = summary },
        horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        val classic = art.prefs.style == "classic"
        if (arranged == null) facts.quality?.let {
            if (classic) Badge(it, style = BadgeStyle.Quality) else SourceBadge(art, "quality", it, spokenByRow = true)
        }
        if (facts.showsCached) {
            if (classic) Badge(cached, style = BadgeStyle.Status)
            else SourceBadge(art, "cached", if (art.tv) "showsCached on Android TV" else "showsCached", spokenByRow = true)
        }
        if (arranged != null) {
            arranged.forEach { PresentedSourceBadge(art, it) }
        } else if (classic) {
            facts.pills.forEach { Badge(it) }
            if (facts.facts.isNotEmpty()) Text(facts.factsLine, style = VortXTheme.type.label)
        } else {
            facts.pills.forEach { SourceBadge(art, "pill", it, spokenByRow = true) }
            facts.facts.forEach { SourceBadge(art, "fact", it, spokenByRow = true) }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun BadgePanel(tv: Boolean, close: () -> Unit, content: @Composable ColumnScope.(FocusRequester) -> Unit) {
    val body: @Composable () -> Unit = {
        val first = remember { FocusRequester() }
        Column(
            modifier = Modifier.fillMaxWidth().heightIn(max = 680.dp)
                .onPreviewKeyEvent {
                    val event = it.nativeKeyEvent
                    if (event.keyCode != KeyEvent.KEYCODE_MENU && event.keyCode != KeyEvent.KEYCODE_ESCAPE) false
                    else {
                        if (event.action == KeyEvent.ACTION_UP && !event.isCanceled) close()
                        true
                    }
                }
                .verticalScroll(rememberScrollState()).padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
            content = { content(first) },
        )
        if (tv) LaunchedEffect(Unit) { first.requestFocus() }
    }
    if (!tv && !VortXTheme.reducedMotion) {
        ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) { body() }
    } else {
        Dialog(onDismissRequest = close) {
            Surface(shape = RoundedCornerShape(20.dp), color = VortXTheme.colors.control) { body() }
        }
    }
}

@Composable
internal fun Modifier.badgeClick(onClick: () -> Unit): Modifier {
    val press = remember { BadgePress() }
    return this.onFocusChanged { if (!it.isFocused) press.cancel() }
        .onPreviewKeyEvent {
            val event = it.nativeKeyEvent
            when (event.keyCode) {
                KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER,
                KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_SPACE -> {
                    if (press.activate(event.keyCode, event.action == KeyEvent.ACTION_DOWN, event.repeatCount) &&
                        event.action == KeyEvent.ACTION_UP && !event.isCanceled) onClick()
                    true
                }
                else -> false
            }
        }
        .clickable(onClick = onClick)
}

/** A high-contrast D-pad focus ring distinct from the persistent selection. */
@Composable
internal fun BadgeButton(label: String, onClick: () -> Unit, modifier: Modifier = Modifier,
                        chosen: Boolean = false, quiet: Boolean = false) {
    val colors = VortXTheme.colors
    var focused by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(12.dp)
    Row(modifier.heightIn(min = 48.dp)
        .onFocusChanged { focused = it.isFocused }
        .background(colors.control, shape)
        .border(if (focused) 3.dp else 1.dp,
            if (focused) colors.textPrimary else if (chosen) colors.accentBright else if (quiet) Color.Transparent else colors.hairline, shape)
        .semantics { role = Role.Button; selected = chosen }
        .badgeClick(onClick).padding(horizontal = 14.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically) {
        Text(label, style = VortXTheme.type.label, color = when {
            chosen -> colors.accentBright
            quiet -> colors.textSecondary
            else -> colors.textPrimary
        })
    }
}

internal data class BadgeExample(val title: Int, val kind: String, val text: String)
internal val badgeExamples = linkedMapOf(
    "quality" to BadgeExample(R.string.badge_quality, "quality", "4K"),
    "range" to BadgeExample(R.string.badge_range, "pill", "DV"),
    "audio" to BadgeExample(R.string.badge_audio, "pill", "ATMOS"),
    "sourceType" to BadgeExample(R.string.badge_source_type, "fact", "Remux"),
    "codec" to BadgeExample(R.string.badge_codec, "fact", "HEVC"),
    "direct" to BadgeExample(R.string.badge_direct, "fact", "Direct"),
    "size" to BadgeExample(R.string.badge_size, "fact", "1.1 GB"),
    "seeders" to BadgeExample(R.string.badge_seeders, "fact", "9 seeders"),
    "languages" to BadgeExample(R.string.badge_languages, "fact", "EN ES"),
)

@Composable
internal fun SourceBadgeSettings(isTv: Boolean) {
    val session = rememberBadgeSession()
    if (session.blocked || session.kids || !session.isCurrent()) return
    val prefs = session.prefs
    var editing by remember(session.keys) { mutableStateOf(false) }
    var customizing by remember(session.keys) { mutableStateOf(false) }
    SettingsSection(stringResource(R.string.badge_style), stringResource(R.string.badge_style_help)) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            BadgeStyleButtons(prefs.style) { session.update(prefs.choose(it)) }
            if (session.localPack != null) {
                val art = rememberBadgeArt(prefs, isTv, session.localPack)
                BadgeEditorPreview(art)
                Text(stringResource(R.string.badge_local_active), style = VortXTheme.type.label)
            } else if (prefs.style == "classic") {
                Badge("DV")
            } else {
                val art = rememberBadgeArt(prefs, isTv)
                SourceBadge(art, "pill", "DV")
                if (prefs.style == "tinted") {
                    BadgeButton(stringResource(R.string.badge_colours), { editing = true })
                    if (editing) BadgeColours(art, session) { editing = false }
                }
            }
            BadgeButton(stringResource(R.string.badge_edit), { customizing = true })
            if (customizing) key(session.keys) {
                SourceBadgeEditor(isTv, session) { customizing = false }
            }
        }
    }
}

@Composable
private fun BadgeColours(art: BadgeArt, session: BadgeSession, done: () -> Unit) {
    var category by remember { mutableStateOf<String?>(null) }
    val current = category
    fun back() { if (current == null) done() else category = null }
    key(current) {
        BadgePanel(art.tv, ::back) { first ->
            if (current == null) {
                Text(stringResource(R.string.badge_colours), style = VortXTheme.type.sectionTitle)
                Text(stringResource(R.string.badge_colour_help), style = VortXTheme.type.body)
                badgeExamples.forEach { (id, sample) ->
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        BadgeButton(stringResource(sample.title), { category = id },
                            modifier = if (id == "quality") Modifier.focusRequester(first) else Modifier)
                        Box(Modifier.align(Alignment.CenterVertically)) { SourceBadge(art, sample.kind, sample.text) }
                    }
                }
                BadgeButton(stringResource(R.string.badge_reset), { session.update(art.prefs.copy(tints = emptyMap())) })
            } else {
                TintPicker(art, current, first, session.update)
            }
            BadgeButton(stringResource(R.string.badge_done), ::back)
        }
    }
}

@Composable
internal fun TintPicker(art: BadgeArt, id: String, first: FocusRequester, update: (BadgePreferences) -> Unit) {
    val sample = badgeExamples.getValue(id)
    val custom = art.prefs.tints[id]
    fun setTint(value: String?) = update(art.prefs.copy(
        tints = if (value == null) art.prefs.tints - id else art.prefs.tints + (id to value)))
    Text(stringResource(sample.title), style = VortXTheme.type.sectionTitle)
    SourceBadge(art, sample.kind, sample.text)
    val note = custom?.let { art.palette.custom(id, it)?.note }
    if (note != null) {
        Text(stringResource(if (note == "status") R.string.badge_status_note else R.string.badge_accent_note),
            Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = VortXTheme.type.body)
    }
    BadgeButton(stringResource(R.string.badge_automatic), { setTint(null) }, Modifier.focusRequester(first), chosen = custom == null)
    val swatches = art.catalog.data.getJSONArray("swatches")
    FlowRow(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        for (index in 0 until swatches.length()) {
            val swatch = swatches.getJSONObject(index)
            val hex = swatch.getString("hex")
            val name = swatch.getString("name")
            var focused by remember { mutableStateOf(false) }
            Box(Modifier.size(48.dp)
                .onFocusChanged { focused = it.isFocused }
                .border(3.dp, if (focused) VortXTheme.colors.textPrimary else Color.Transparent, CircleShape)
                .semantics { contentDescription = name; selected = custom == hex; role = Role.RadioButton }
                .badgeClick { setTint(hex) }
                .padding(6.dp)
                .border(2.dp, if (custom == hex) Color.White else Color.Transparent, CircleShape)
                .padding(3.dp).background(Color(android.graphics.Color.parseColor(hex)), CircleShape))
        }
    }
    var entered by remember(custom) { mutableStateOf(custom.orEmpty()) }
    val colour = badgeColourInput(entered)
    OutlinedTextField(entered, { if (it.length <= 7) entered = it }, singleLine = true,
        label = { Text(stringResource(R.string.badge_hex)) },
        modifier = Modifier.fillMaxWidth().testTag("badge-hex"), isError = entered.isNotBlank() && colour == null)
    if (colour != null) {
        BadgeButton(stringResource(R.string.badge_hex_apply), { setTint(colour) },
            Modifier.testTag("badge-hex-apply"), chosen = colour == custom)
    }
    if (!art.tv) {
        var free by remember(custom) { mutableStateOf(false) }
        BadgeButton(stringResource(R.string.badge_custom), { free = !free })
        if (free) {
            val initial = remember(custom) {
                FloatArray(3).also { ColorUtils.colorToHSL(android.graphics.Color.parseColor(custom ?: "#3366CC"), it) }
            }
            var hsl by remember(custom) { mutableStateOf(initial.toList()) }
            val hex = "#%06X".format(ColorUtils.HSLToColor(hsl.toFloatArray()) and 0xFFFFFF)
            val preview = rememberBadgeArt(art.prefs.copy(tints = art.prefs.tints + (id to hex)), false)
            SourceBadge(preview, sample.kind, sample.text)
            listOf(R.string.badge_hue, R.string.badge_saturation, R.string.badge_lightness).forEachIndexed { i, title ->
                val label = stringResource(title)
                Text(label, style = VortXTheme.type.label)
                Slider(value = hsl[i], onValueChange = { n -> hsl = hsl.toMutableList().also { it[i] = n } },
                    valueRange = 0f..(if (i == 0) 360f else 1f), modifier = Modifier.semantics { contentDescription = label })
            }
            BadgeButton(stringResource(R.string.badge_apply), { setTint(hex); free = false })
        }
    }
}
