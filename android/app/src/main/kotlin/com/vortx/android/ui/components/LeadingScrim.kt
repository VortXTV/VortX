package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.unit.LayoutDirection

/** Keep the dark part behind start-aligned hero text when the layout mirrors. */
@Composable
internal fun leadingScrim(start: Color, fade: Float, end: Color = Color.Transparent): Brush =
    if (LocalLayoutDirection.current == LayoutDirection.Rtl) {
        Brush.horizontalGradient((1f - fade) to end, 1f to start)
    } else {
        Brush.horizontalGradient(0f to start, fade to end)
    }
