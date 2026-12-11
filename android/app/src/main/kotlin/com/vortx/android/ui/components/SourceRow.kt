package com.vortx.android.ui.components

import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlassRow

/// One ranked source (DESIGN-SYSTEM.md §3 "Source row"): a surface-card row, leading play/download
/// icon, then the badge line in a fixed order: Pinned, the edged [quality] pill (none when the quality is
/// unknown), the [addon] badge, TORRENT when [isTorrent], the cached badge, then the range and audio
/// [pills]. Under it one quiet [facts] line (source class, codec, Direct, size, seeders, language codes),
/// then the add-on-authored [title] and [description]. Tapping resolves + plays; [enabled] dims + disables
/// the row while another resolve is in flight.
///
/// [pinned] marks the stream the user's source pin floats to the top (Apple's per-row pin badge, #15);
/// [onLongClick] (additive: null keeps every existing call site unchanged) opens the pin menu the
/// caller anchors to this row, the Android analogue of Apple's `.contextMenu { pinMenu(...) }`.
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun SourceRow(
    addon: String,
    title: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    quality: String? = null,
    isTorrent: Boolean = false,
    /// Range pills, then the audio pill or a plain junk word, drawn after the cached badge.
    pills: List<String> = emptyList(),
    /// The quiet facts line pieces ([com.vortx.android.engine.SourceRowFacts.facts]), joined with " · ".
    facts: List<String> = emptyList(),
    /// The same facts with formats spelled out, appended to the row's spoken label.
    spokenFacts: String? = null,
    enabled: Boolean = true,
    pinned: Boolean = false,
    /// DET-8: the cached badge when the ranker marks this source instant-from-cache (never for the
    /// viewer's own media server). False by default (no badge).
    cached: Boolean = false,
    // Compact rows (Apple `vortx.streams.compactLabels`, #117): drop the raw release-title line, leaving the
    // parsed badges and the facts line. Additive default keeps every existing call site unchanged.
    compact: Boolean = false,
    onLongClick: (() -> Unit)? = null,
    description: String? = null,
) {
    val colors = VortXTheme.colors
    Row(
        modifier = modifier
            .fillMaxWidth()
            .vortxGlassRow()
            .semantics {
                contentDescription = listOfNotNull("$addon source, $title", spokenFacts?.takeIf { it.isNotBlank() })
                    .joinToString(", ")
                stateDescription = when {
                    !enabled -> "Unavailable while another source is starting"
                    cached -> "Cached"
                    pinned -> "Pinned"
                    else -> "Available"
                }
            }
            .then(
                if (onLongClick != null) {
                    Modifier.combinedClickable(enabled = enabled, onClick = onClick, onLongClick = onLongClick)
                } else {
                    Modifier.clickable(enabled = enabled, onClick = onClick)
                },
            )
            .padding(VortXTheme.spacing.sm),
        horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
    ) {
        Icon(
            imageVector = if (isTorrent) VortXIcons.arrowDownCircle else VortXIcons.playCircle,
            contentDescription = null,
            tint = if (enabled) colors.accent else colors.textTertiary,
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
        ) {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                if (pinned) Badge("Pinned")
                quality?.let { Badge(it, style = BadgeStyle.Quality) }
                Badge(addon)
                if (isTorrent) Badge("Torrent")
                // DET-8: the instant-from-cache badge, cream on the accent tint so it reads as the decisive signal.
                if (cached) Badge("⚡ Cached", style = BadgeStyle.Status)
                pills.forEach { Badge(it) }
            }
            if (facts.isNotEmpty()) {
                Text(
                    text = facts.joinToString(" · "),
                    style = VortXTheme.type.label.copy(color = colors.textTertiary),
                )
            }
            if (!compact) {
                Text(
                    text = sourceAuthoredText(title, description),
                    style = VortXTheme.type.cardTitle.copy(color = if (enabled) colors.textPrimary else colors.textTertiary),
                )
            }
        }
    }
}
