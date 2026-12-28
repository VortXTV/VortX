package com.vortx.android.ui.theme

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.vortx.android.ui.settings.*

/** Presentation is confined to browsing. The player, system type scale and saved profile stay independent. */
@Composable
internal fun ViewerPresentation(
    enabled: Boolean = true,
    scheme: ColorScheme = MaterialTheme.colorScheme,
    profileScale: Float = 1f,
    content: @Composable () -> Unit,
) {
    val viewer = if (enabled) rememberViewerLayout() else null
    val preferences = viewer?.value ?: ViewerLayout()
    val density = LocalDensity.current
    val typeface = when (preferences.typeface) {
        ViewerTypeface.DEFAULT -> null
        ViewerTypeface.SANS -> FontFamily.SansSerif
        ViewerTypeface.SERIF -> FontFamily.Serif
    }
    val colors = VortXTheme.colors
    val scale = remember(colors, typeface) { vortxTypeScale(colors, typeface) }
    val typography = remember(colors, typeface) { materialTypography(colors, scale, typeface) }
    val multiplier = profileScale * preferences.textMultiplier
    val readingDensity = remember(density, multiplier) {
        if (multiplier == 1f) density else Density(density.density, density.fontScale * multiplier)
    }
    CompositionLocalProvider(
        LocalViewerLayout provides viewer,
        LocalVortXTypeScale provides scale,
        LocalDensity provides readingDensity,
    ) {
        MaterialTheme(colorScheme = scheme, typography = typography, content = content)
    }
}

@Composable
internal fun ViewerLayout.visibleBackground(): ViewerBackground {
    val profile = LocalProfileTheme.current
    // During loading, keep the original canvas until the imported palette decision is known.
    val customPalette = profile != null && (!profile.loaded || profile.palette != null)
    return effectiveBackground(VortXTheme.colors.oled, rememberGlassOpaque(), customPalette)
}

/** Solid, dark stops protect the foreground without decoding artwork or tinting the actual posters. */
@Composable
internal fun Modifier.viewerCanvas(tv: Boolean = false): Modifier {
    val preferences = LocalViewerLayout.current?.value ?: ViewerLayout()
    val colors = VortXTheme.colors
    val backdrop = preferences.visibleBackground()
    val brush = remember(colors.canvas, backdrop) {
        when (backdrop) {
            ViewerBackground.OFF -> null
            ViewerBackground.DUSK -> Brush.linearGradient(listOf(Color(0xFF2D071A), colors.canvas, Color(0xFF120931)))
            ViewerBackground.OCEAN -> Brush.linearGradient(listOf(Color(0xFF001C23), colors.canvas, Color(0xFF09112D)))
        }
    }
    val canvas = if (brush == null) background(colors.canvas) else background(brush)
    return if (tv && preferences.extraTvInsets) canvas.padding(horizontal = 24.dp, vertical = 16.dp) else canvas
}

/** Observe the existing click target, without adding another keyboard stop. */
@Composable
internal fun Modifier.viewerFocusRing(): Modifier {
    var focused by remember { mutableStateOf(false) }
    return onFocusChanged { focused = it.isFocused }
        .then(if (focused) Modifier.border(3.dp, VortXTheme.colors.textPrimary, VortXShapes.chip) else Modifier)
}
