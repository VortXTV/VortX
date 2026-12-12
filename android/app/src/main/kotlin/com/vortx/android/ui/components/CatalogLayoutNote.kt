package com.vortx.android.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme

/**
 * Shown once on phone Home, the first time this profile's synced layout hides add-on catalog rows here, so
 * rows that vanished because of a choice made on another device never look like a fault.
 */
@Composable
fun CatalogLayoutNote(onDismiss: () -> Unit, modifier: Modifier = Modifier) {
    SurfaceCard(modifier = modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite }) {
        Column(
            modifier = Modifier.padding(start = VortXTheme.spacing.md, end = VortXTheme.spacing.xs,
                top = VortXTheme.spacing.md, bottom = VortXTheme.spacing.xs),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            Text(
                stringResource(R.string.catalog_layout_note_title),
                style = VortXTheme.type.cardTitle,
                modifier = Modifier.semantics { heading() },
            )
            Text(
                stringResource(R.string.catalog_layout_note_body),
                style = VortXTheme.type.body.copy(color = VortXTheme.colors.textSecondary),
                modifier = Modifier.padding(end = VortXTheme.spacing.sm),
            )
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.catalog_layout_note_dismiss)) }
        }
    }
}
