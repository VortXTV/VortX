package com.vortx.android.ui.tv

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme

/**
 * Shown once on TV Home, the first time this profile's synced layout hides add-on catalog rows here. A
 * dialog rather than a row, so the remote lands on "Got it" without moving Home's own first focus.
 */
@Composable
internal fun TvCatalogLayoutNote(onDismiss: () -> Unit) {
    val focus = remember { FocusRequester() }
    Dialog(onDismissRequest = onDismiss) {
        Box(
            modifier = Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.78f)),
            contentAlignment = Alignment.Center,
        ) {
            Column(
                modifier = Modifier
                    .widthIn(max = 640.dp)
                    .clip(RoundedCornerShape(24.dp))
                    .background(VortXTheme.colors.surface1)
                    .padding(VortXTheme.spacing.lg),
                verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.md),
            ) {
                Text(
                    stringResource(R.string.catalog_layout_note_title),
                    style = VortXTheme.type.screenTitle,
                    modifier = Modifier.semantics { heading() },
                )
                Text(stringResource(R.string.catalog_layout_note_body), style = VortXTheme.type.body)
                TvAddonActionButton(
                    label = stringResource(R.string.catalog_layout_note_dismiss),
                    onClick = onDismiss,
                    modifier = Modifier.focusRequester(focus),
                )
            }
        }
    }
    LaunchedEffect(Unit) { runCatching { focus.requestFocus() } }
}
