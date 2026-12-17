package com.vortx.android.ui.components

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.clickable
import com.vortx.android.ui.theme.VortXMotion
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.glassAction
import com.vortx.android.ui.theme.vortxGlassProminent

/// Primary actions adapt their label and glyph to the profile accent. Loading and disabled actions
/// keep the quiet fill and the same touch target.
@Composable
fun PrimaryButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    loading: Boolean = false,
    leadingIcon: ImageVector? = null,
) {
    val colors = VortXTheme.colors
    val interactionSource = remember { MutableInteractionSource() }
    val pressed by interactionSource.collectIsPressedAsState()
    val active = enabled && !loading
    val reduced = VortXTheme.reducedMotion
    val scale by animateFloatAsState(
        targetValue = if (pressed && active) VortXMotion.PRESS_SCALE else 1f,
        animationSpec = VortXMotion.stateAware(reduced),
        label = "primaryButtonScale",
    )
    val fill = colors.control
    val ink = if (active) colors.glassAction().ink else colors.textTertiary

    Row(
        modifier = modifier
            .scale(scale)
            .then(
                if (active) {
                    Modifier.vortxGlassProminent(shape = VortXShapes.control, tint = colors.accent)
                } else {
                    Modifier.clip(VortXShapes.control).background(fill, VortXShapes.control)
                },
            )
            .clickable(
                enabled = enabled && !loading,
                interactionSource = interactionSource,
                indication = null,
                role = Role.Button,
                onClick = onClick,
            )
            .padding(horizontal = 32.dp, vertical = 15.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
    ) {
        if (loading) {
            CircularProgressIndicator(modifier = Modifier.size(18.dp), color = ink, strokeWidth = 2.dp)
        } else if (leadingIcon != null) {
            Icon(leadingIcon, contentDescription = null, tint = ink, modifier = Modifier.size(20.dp))
        }
        Text(text = text, style = VortXTheme.type.label.copy(fontWeight = androidx.compose.ui.text.font.FontWeight.Bold, color = ink))
    }
}
