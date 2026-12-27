package com.vortx.android.ui.theme

import android.provider.Settings
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/// Chrome uses one profile accent tint on every supported Android version. Solid canvas, media,
/// subtitle styling and QR codes have separate contrast requirements. No backdrop capture.
object VortXGlass {
    val scrimColor = Color.Black
    fun fill(accent: Color, alpha: Float): Color = accent.copy(alpha = alpha)
    fun opaque(highContrast: Boolean, glassEnabled: Boolean): Boolean = highContrast || !glassEnabled
    fun control(opaque: Boolean, fallback: Color, accent: Color, alpha: Float = pillFillAlpha): Color =
        if (opaque) fallback.copy(alpha = 1f) else fill(accent, alpha)

    // Compose the dark glass and profile tint once, without sampling the underlying artwork.
    // Even a white frame and white tint stay below 36% sRGB behind the light labels.
    internal fun artworkControl(opaque: Boolean, fallback: Color, accent: Color, alpha: Float): Color =
        if (opaque) fallback.copy(alpha = 1f)
        else scrimColor.copy(alpha = .65f).compositeOver(fill(accent, alpha))

    // Only selected and primary actions use the full accent when transparency is disabled.
    fun action(opaque: Boolean, accent: Color, alpha: Float, backdrop: Color): Action {
        val fill = control(opaque, accent, accent, alpha)
        val ink = if (fill.compositeOver(backdrop).luminance() > 0.179f) Color.Black else Color.White
        return Action(fill, ink)
    }

    // Video and artwork can put any colour behind the *same* control. The black and white
    // composites bound all sRGB frames, including any translucent panels between them.
    internal fun mediaAction(accent: Color, alpha: Float): Action {
        fun onBlack(face: Color) = (face.compositeOver(Color.Black).luminance() + .05f) / .05f
        fun onWhite(face: Color) = 1.05f / (face.compositeOver(Color.White).luminance() + .05f)
        val face = fill(accent, alpha)
        if (onBlack(face) >= 4.5f) return Action(face, Color.Black)
        if (onWhite(face) >= 4.5f) return Action(face, Color.White)

        // Only a mid-tone that fails both bounds needs adjustment. Search both directions
        // to one sRGB step, keeping the profile hue and the original .84 or .94 opacity.
        val base = accent.copy(alpha = 1f)
        fun mix(toward: Color, amount: Float) =
            toward.copy(alpha = amount).compositeOver(base).copy(alpha = alpha)
        var low = 0f
        var high = 1f
        repeat(8) {
            val amount = (low + high) / 2f
            if (onBlack(mix(Color.White, amount)) >= 4.5f || onWhite(mix(Color.Black, amount)) >= 4.5f) {
                high = amount
            } else low = amount
        }
        val lighter = mix(Color.White, high)
        return if (onBlack(lighter) >= 4.5f) Action(lighter, Color.Black)
            else Action(mix(Color.Black, high), Color.White)
    }

    data class Action(val fill: Color, val ink: Color)

    fun sidebarAlpha(expanded: Boolean): Float = if (expanded) partyChatFillAlpha else panelFillAlpha

    // A light custom tint can make even a black backdrop bright. Use dark
    // ink when it already wins there, and keep the glyph shadow over moving pictures.
    fun chatInk(accent: Color, opaque: Boolean, control: Boolean = false): Color {
        if (opaque) return Color.White
        val total = if (control) partyChatControlAlpha else partyChatFillAlpha
        val minimum = fill(accent, total).compositeOver(Color.Black).luminance()
        return if (minimum > 0.179f) Color.Black else Color.White
    }

    // Elevation belongs to the perimeter. Text alone carries its own shadow over bright frames.
    val inkShadow = androidx.compose.ui.graphics.Shadow(
        scrimColor.copy(alpha = 0.92f), androidx.compose.ui.geometry.Offset(0f, 1f), 3f,
    )

    // A dark glyph already contrasts with its selected fill. Keep the lift on the control.
    fun shadowForInk(ink: Color) =
        if (ink == Color.Black) androidx.compose.ui.graphics.Shadow.None else inkShadow

    const val barFillAlpha = 0.10f
    const val navigationFillAlpha = 0.24f
    const val sourceFillAlpha = 0.24f
    const val playerControlFillAlpha = 0.22f
    const val playerPanelShade = 0.60f
    const val episodeShadeAlpha = 0.64f
    const val seekBufferedAlpha = 0.78f
    const val seekRemainingAlpha = 0.52f
    const val seekSegmentAlpha = 0.90f
    const val pillFillAlpha = 0.10f
    const val dialogItemAlpha = 0.50f
    const val cardFillAlpha = 0.10f
    const val rowFocusFillAlpha = 0.10f
    const val panelFillAlpha = 0.10f
    const val partyChatFillAlpha = 0.65f
    const val partyChatControlAlpha = 0.80f
    // Buttons and fields add only the missing tint over an already tinted chat panel.
    const val nestedChatControlAlpha = (partyChatControlAlpha - partyChatFillAlpha) / (1f - partyChatFillAlpha)
    // The room already has a panel. Composite this layer over it to reach 65% exactly.
    const val inlineChatFillAlpha = (partyChatFillAlpha - panelFillAlpha) / (1f - panelFillAlpha)
    const val badgeFillAlpha = 0.10f
    const val fieldFillAlpha = 0.10f
    const val primaryFillAlpha = 0.94f
    const val prominentTintAlpha = primaryFillAlpha
    const val chipSelectedAlpha = 0.84f

    // Reach full contrast behind the caption itself. The visible centre of the artwork stays clear.
    val episodeShade = Brush.verticalGradient(
        0.36f to Color.Transparent,
        0.77f to scrimColor.copy(alpha = episodeShadeAlpha),
        1f to scrimColor.copy(alpha = episodeShadeAlpha),
    )

    /// Named rim and sheen values shared with docs/design/glass-tokens.json (the parity test reads both).
    const val sheenTopAlpha = 0f
    const val rimTopAlpha = 0.14f
    const val rimBottomFactor = 0.42f
    val rimBottom = Color(0.949f, 0.925f, 0.886f)

    /// The 1px edge treatment: a bright top highlight fading into a faint warm hairline toward the bottom
    /// (Apple: `inset 0 1px 0 rgba(255,255,255,~.12)` over a `1px solid rgba(242,236,226,~.14)` border).
    /// One gradient stroke reads as both, so a single bordered brush gives the lit top edge.
    fun highlightBrush(top: Float = rimTopAlpha): Brush = Brush.verticalGradient(
        0f to Color.White.copy(alpha = top),
        1f to rimBottom.copy(alpha = top * rimBottomFactor),
    )

    /// Soft drop-shadow presets under a raised element, expressed as [VortXElevationSpec] so they ride the
    /// app's existing [Modifier.vortxShadow] path. Elevations approximate the Apple blur radii; the black
    /// alpha matches each Apple preset. Colored tinting only renders on API 31+ (a framework limit, see
    /// [VortXElevation]); every surface still reads lifted below that.
    object Shadow {
        val bar = VortXElevationSpec(elevation = 20.dp, color = Color.Black.copy(alpha = 0.50f))
        val pill = VortXElevationSpec(elevation = 14.dp, color = Color.Black.copy(alpha = 0.45f))
        val disc = VortXElevationSpec(elevation = 5.dp, color = Color.Black.copy(alpha = 0.26f))
        val card = VortXElevationSpec(elevation = 9.dp, color = Color.Black.copy(alpha = 0.28f))
        val panel = VortXElevationSpec(elevation = 26.dp, color = Color.Black.copy(alpha = 0.55f))
        val toast = VortXElevationSpec(elevation = 16.dp, color = Color.Black.copy(alpha = 0.40f))
        /// Flat surfaces can receive lift from their parent.
        val flat = VortXElevationSpec(elevation = 0.dp, color = Color.Transparent)
    }
}

/// Android exposes High contrast text as a proxy for reducing transparency.
@Composable
fun rememberReduceTransparency(): Boolean {
    val context = LocalContext.current
    return remember {
        Settings.Secure.getInt(context.contentResolver, HIGH_TEXT_CONTRAST_ENABLED, 0) == 1
    }
}

/// The `Settings.Secure` key for the accessibility "High contrast text" preference. It is a stable
/// platform key (currently `@hide` as a typed constant) read via its string name with a safe 0 default,
/// so an absent key simply reads "off" rather than throwing.
private const val HIGH_TEXT_CONTRAST_ENABLED = "high_text_contrast_enabled"

internal val LocalGlassOpaque = staticCompositionLocalOf<Boolean?> { null }

@Composable
fun rememberGlassOpaque(): Boolean = LocalGlassOpaque.current ?: VortXGlass.opaque(
    rememberReduceTransparency(), com.vortx.android.ui.prefs.currentVisualEffects().glass,
)

@Composable
internal fun glassButtonColors() = ButtonDefaults.buttonColors(
    containerColor = VortXTheme.colors.control,
    contentColor = VortXTheme.colors.textPrimary,
    disabledContainerColor = VortXTheme.colors.control,
    disabledContentColor = VortXTheme.colors.textTertiary,
)

@Composable
internal fun GlassButton(
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    shape: Shape = ButtonDefaults.shape,
    content: @Composable RowScope.() -> Unit,
) {
    val interactions = remember { MutableInteractionSource() }
    val focused = interactions.collectIsFocusedAsState().value
    Button(
        onClick = onClick,
        interactionSource = interactions,
        modifier = modifier,
        enabled = enabled,
        shape = shape,
        colors = glassButtonColors(),
        border = when {
            !enabled -> BorderStroke(1.dp, VortXTheme.colors.hairline)
            focused -> BorderStroke(3.dp, VortXTheme.colors.textPrimary)
            else -> BorderStroke(1.dp, VortXTheme.colors.accentBright)
        },
        elevation = ButtonDefaults.elevatedButtonElevation(),
        content = content,
    )
}

@Composable
internal fun VortXColors.glassAction(
    alpha: Float = VortXGlass.primaryFillAlpha,
    tint: Color = accent,
    backdrop: Color? = null,
): VortXGlass.Action {
    val opaque = rememberGlassOpaque()
    return remember(opaque, tint, alpha, backdrop) { resolveGlassAction(opaque, alpha, tint, backdrop) }
}

internal fun VortXColors.resolveGlassAction(
    opaque: Boolean,
    alpha: Float,
    tint: Color = accent,
    backdrop: Color? = null,
) = if (opaque || backdrop != null) VortXGlass.action(opaque, tint, alpha, backdrop ?: surface1)
    else VortXGlass.mediaAction(tint, alpha)

// A dialog has a known canvas. Flatten its tint once so nested controls cannot
// accumulate opacity or inherit artwork colours from outside the dialog.
internal fun VortXColors.resolveDialogControl(opaque: Boolean): VortXGlass.Action {
    if (opaque) return VortXGlass.action(true, surface1, 1f, canvas)
    val face = VortXGlass.action(false, accent, VortXGlass.dialogItemAlpha, canvas)
    return face.copy(fill = face.fill.compositeOver(canvas))
}

@Composable
internal fun VortXColors.dialogControl(): VortXGlass.Action = resolveDialogControl(rememberGlassOpaque())

@Composable
internal fun VortXColors.glassFill(alpha: Float): Color =
    VortXGlass.control(rememberGlassOpaque(), surface1, accent, alpha)

@Composable
internal fun VortXColors.artworkFill(alpha: Float = VortXGlass.pillFillAlpha): Color =
    VortXGlass.artworkControl(rememberGlassOpaque(), surface1, accent, alpha)

internal val VortXColors.artworkDetail: Color get() = textPrimary.copy(alpha = .86f)

@Composable
internal fun Modifier.sourceNotice(edge: Color): Modifier =
    vortxGlass(VortXShapes.control, fill = VortXTheme.colors.artworkFill(VortXGlass.sourceFillAlpha),
        activeFill = edge, shadow = VortXGlass.Shadow.disc).padding(horizontal = 10.dp, vertical = 6.dp)

/** A single accessible glyph with a small downward shadow. No offscreen blur of the video or row. */
@Composable
internal fun GlassIcon(
    imageVector: ImageVector,
    contentDescription: String?,
    tint: Color = Color.White,
    size: Dp = 24.dp,
) {
    Box(Modifier.size(size), contentAlignment = Alignment.Center) {
        if (!rememberGlassOpaque()) {
            Icon(imageVector, contentDescription = null, tint = Color.Black.copy(alpha = 0.75f * tint.alpha),
                modifier = Modifier.offset(y = 1.dp).requiredSize(size + 2.dp))
        }
        Icon(imageVector, contentDescription, tint = tint, modifier = Modifier.size(size))
    }
}

/** Keep the IconButton's existing touch area, action and accessibility label. */
@Composable
internal fun NavigationBackIcon(contentDescription: String, tint: Color = Color.White) {
    NavigationIcon(VortXIcons.back, contentDescription, tint, idleAlpha = VortXGlass.navigationFillAlpha)
}

@Composable
internal fun NavigationIcon(
    imageVector: ImageVector,
    contentDescription: String,
    tint: Color = VortXTheme.colors.textPrimary,
    idleAlpha: Float = VortXGlass.pillFillAlpha,
    active: Boolean = false,
) {
    val colors = VortXTheme.colors
    val selection = if (active) colors.glassAction(VortXGlass.chipSelectedAlpha,
        backdrop = colors.glassFill(VortXGlass.navigationFillAlpha).compositeOver(colors.canvas)) else null
    // Leave a margin for the shadow inside Material's circular icon clip.
    Box(Modifier.size(36.dp).vortxGlass(CircleShape, fill = selection?.fill ?: colors.glassFill(idleAlpha),
        highlight = .32f, shadow = VortXGlass.Shadow.disc), contentAlignment = Alignment.Center) {
        if (selection == null) GlassIcon(imageVector, contentDescription, tint)
        else Icon(imageVector, contentDescription, tint = selection.ink)
    }
}

@Composable
internal fun Modifier.vortxPlayerGlass(shape: Shape, tint: Color): Modifier = vortxGlass(
    shape, highlight = 0.32f, shadow = VortXGlass.Shadow.disc,
    fill = VortXGlass.control(rememberGlassOpaque(), VortXTheme.colors.surface1, tint, VortXGlass.playerControlFillAlpha),
)

/** M3 supplies the one menu shadow. A second glass panel behind it would double the tint and lift. */
@Composable
internal fun GlassDropdownMenu(
    expanded: Boolean,
    onDismissRequest: () -> Unit,
    modifier: Modifier = Modifier,
    fillAlpha: Float = VortXGlass.sourceFillAlpha,
    shape: Shape = VortXShapes.control,
    content: @Composable ColumnScope.() -> Unit,
) {
    DropdownMenu(
        expanded = expanded,
        onDismissRequest = onDismissRequest,
        modifier = modifier,
        shape = shape,
        containerColor = VortXTheme.colors.artworkFill(fillAlpha),
        border = BorderStroke(1.dp, VortXGlass.highlightBrush(.32f)),
        shadowElevation = VortXGlass.Shadow.disc.elevation,
        content = content,
    )
}

@Composable
internal fun Modifier.vortxMenuChoice(selection: VortXGlass.Action?): Modifier =
    if (selection == null) this else vortxGlass(
        VortXShapes.control, fill = selection.fill, highlight = .32f, shadow = VortXGlass.Shadow.disc,
    )

/// One fill and one edge per control. Do not stack a second tint under a selected label.
@Composable
fun Modifier.vortxGlass(
    shape: Shape,
    fillAlpha: Float = VortXGlass.barFillAlpha,
    highlight: Float = 0.14f,
    shadow: VortXElevationSpec = VortXGlass.Shadow.bar,
    activeFill: Color? = null,
    fill: Color = VortXTheme.colors.glassFill(fillAlpha),
): Modifier {
    val base = this.vortxShadow(shadow, shape).clip(shape).background(fill, shape)
    return if (activeFill != null) base.border(2.dp, activeFill, shape)
        else base.border(1.dp, VortXGlass.highlightBrush(highlight), shape)
}

@Composable
fun Modifier.vortxGlassProminent(
    shape: Shape,
    tint: Color = VortXTheme.colors.accent,
    highlight: Float = 0.18f,
): Modifier {
    return vortxGlass(
        shape, highlight = highlight, shadow = VortXGlass.Shadow.pill, activeFill = tint,
        fill = VortXTheme.colors.glassAction(VortXGlass.prominentTintAlpha, tint).fill,
    )
}

@Composable
fun Modifier.vortxGlassChip(
    selected: Boolean,
    tint: Color = VortXTheme.colors.accent,
    edge: Color = tint,
    idleAlpha: Float = VortXGlass.pillFillAlpha,
    idleFill: Color? = null,
): Modifier = vortxGlass(
    shape = VortXShapes.chip,
    fill = if (selected) VortXTheme.colors.glassAction(VortXGlass.chipSelectedAlpha, tint).fill
        else idleFill ?: VortXTheme.colors.artworkFill(idleAlpha),
    shadow = VortXGlass.Shadow.disc,
    activeFill = if (selected) edge else null,
)

@Composable
fun Modifier.vortxGlassRow(focused: Boolean = false): Modifier = vortxGlass(
    shape = VortXShapes.card,
    fillAlpha = if (focused) VortXGlass.rowFocusFillAlpha else VortXGlass.cardFillAlpha,
    shadow = VortXGlass.Shadow.card,
    activeFill = if (focused) VortXTheme.colors.accentBright else null,
)

/// A text-entry field glass, tuned ([VortXGlass.fieldFillAlpha]) so typed text keeps contrast over the fill.
@Composable
fun Modifier.vortxGlassField(shape: Shape = VortXShapes.control): Modifier =
    vortxGlass(shape = shape, fillAlpha = VortXGlass.fieldFillAlpha, shadow = VortXGlass.Shadow.pill)

/// Panels keep the same tint as controls, with a deeper outside shadow.
@Composable
fun Modifier.vortxPlayerPanel(shape: Shape): Modifier = vortxGlass(
    shape = shape,
    fill = if (rememberGlassOpaque()) VortXTheme.colors.surface1.copy(alpha = 1f)
        else VortXGlass.scrimColor.copy(alpha = VortXGlass.playerPanelShade),
    shadow = VortXGlass.Shadow.panel,
)

@Composable
fun Modifier.vortxGlassPanel(shape: Shape): Modifier =
    vortxGlass(shape = shape, fillAlpha = VortXGlass.panelFillAlpha, shadow = VortXGlass.Shadow.panel)

/// A compact, non-interactive notice (toast) glass: legible fill plus a soft toast shadow.
@Composable
fun Modifier.vortxGlassToast(shape: Shape): Modifier =
    vortxGlass(shape = shape, fillAlpha = VortXGlass.fieldFillAlpha, shadow = VortXGlass.Shadow.toast)

/// A full-width strip keeps its lit top edge.
@Composable
fun Modifier.vortxGlassStrip(fillAlpha: Float = VortXGlass.barFillAlpha): Modifier {
    val colors = VortXTheme.colors
    val fill = VortXGlass.control(rememberGlassOpaque(), colors.surface1, colors.accent, fillAlpha)
    return this.drawBehind {
        drawRect(color = fill)
        // The 1px lit top edge, drawn flush along the top so the strip stays edge-to-edge chrome.
        drawRect(color = Color.White.copy(alpha = 0.12f), size = Size(size.width, 1.dp.toPx()))
    }
}
