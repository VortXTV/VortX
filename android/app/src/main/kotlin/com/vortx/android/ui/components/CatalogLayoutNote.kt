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

/** When the one-time catalog layout note may show, so it never interrupts a viewer already browsing Home. */
object CatalogLayoutNoteTiming {
    /**
     * TV: the note is a dialog that takes focus, so it opens only as Home first shows rows on a visit. [decided]
     * is what this visit has already settled (null until Home shows rows); a note that turns up while the viewer
     * is already moving through Home waits for the next visit.
     */
    fun tvArrival(decided: Boolean?, homeShown: Boolean, pending: Boolean): Boolean? =
        decided ?: if (homeShown) pending else null

    /**
     * Phone: a keyed list keeps the row that was on top in place, so a note added later sits just above the
     * screen. Bring it into view when the viewer is still at the top (the list now starts at most one row in);
     * further down, it waits at the top of Home.
     */
    fun revealOnPhone(firstVisibleItemIndex: Int): Boolean = firstVisibleItemIndex <= 1
}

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
