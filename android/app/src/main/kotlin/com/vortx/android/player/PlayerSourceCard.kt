package com.vortx.android.player

import androidx.compose.foundation.focusable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.vortx.android.ui.theme.VortXColors
import com.vortx.android.ui.theme.VortXGlass

internal data class PlayerSourceCard(val fill: Color, val edge: Color, val width: Dp)

internal fun playerSourceCard(
    colors: VortXColors,
    opaque: Boolean,
    selection: VortXGlass.Action?,
    focused: Boolean,
): PlayerSourceCard {
    // Keep the outline visible all the way around, including on a light selected fill.
    val ink = selection?.ink ?: Color.White
    return PlayerSourceCard(
        fill = selection?.fill ?: VortXGlass.artworkControl(opaque, colors.surface2, colors.accent, .44f),
        edge = ink.copy(alpha = when {
            focused -> 1f
            selection != null -> .86f
            else -> .44f
        }),
        width = if (focused) 3.dp else 1.dp,
    )
}

/** The current source is readable by remote and TalkBack, never actionable. */
internal fun Modifier.disabledPlayerSource(current: Boolean, tv: Boolean): Modifier =
    semantics(mergeDescendants = true) {
        role = Role.RadioButton
        selected = current
        disabled()
    }.then(if (tv && current) Modifier.focusable() else Modifier)

/** Page within an oversized row, leaving some text in view. Zero returns Up/Down to focus search. */
internal fun playerSourcePage(top: Int, height: Int, viewport: Int, down: Boolean): Int {
    if (viewport <= 0 || height <= viewport) return 0
    val step = viewport - viewport / 4
    return if (down) (top + height - viewport).coerceIn(0, step) else top.coerceIn(-step, 0)
}
