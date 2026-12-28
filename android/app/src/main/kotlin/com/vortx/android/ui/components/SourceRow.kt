package com.vortx.android.ui.components

import com.vortx.android.ui.badges.LocalBadgeArt
import com.vortx.android.ui.badges.SourceBadge
import com.vortx.android.ui.badges.PresentedSourceBadge
import com.vortx.android.ui.badges.arranged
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
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.profile.ProfileStore
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import com.vortx.android.engine.StreamRanking
import com.vortx.android.ui.displayLabel
import com.vortx.android.ui.theme.VortXIcons
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.artworkDetail
import com.vortx.android.ui.theme.artworkFill
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.vortxGlass

// One observer per list. Resume re-reads the monotonic sample age even if a delayed
// expiry task did not run while the device was asleep. No search is issued here.
@Composable
internal fun rememberSourceCountRevision(cacheRevision: Long): Any {
    val profiles = ProfileStore.sharedOrNull()
    val selection = profiles?.preparedPlaybackChanges?.collectAsStateWithLifecycle()?.value
    val viewer = profiles?.activeProfile?.collectAsStateWithLifecycle()?.value?.id
    var revision by remember(cacheRevision, selection, viewer) { mutableStateOf(Any()) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { revision = Any() }
    return revision
}

/// One ranked source (DESIGN-SYSTEM.md §3 "Source row"): a surface-card row, leading play/download
/// icon, then the badge line in a fixed order: Pinned, the edged [quality] pill (none when the quality is
/// unknown), the [addon] badge, TORRENT when [isTorrent], the cached badge, the remembered usenet [release]
/// ("Unavailable" or "Played fine"), then the range and audio [pills]. Under it one quiet [facts] line
/// (source class, codec, Direct, size, seeders, language codes), then the add-on-authored [title] and
/// [description]. Tapping resolves + plays; [enabled] dims + disables the row while another resolve is in
/// flight.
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
    /// What this device remembers about a usenet release ("Unavailable" or "Played fine"), null for none.
    release: String? = null,
    route: String? = null,
    explanation: String = "",
) {
    val colors = VortXTheme.colors
    val art = LocalBadgeArt.current
    val arranged = art?.arranged(quality, pills, facts)
    Row(
        modifier = modifier
            .fillMaxWidth()
            .vortxGlass(VortXShapes.card, fill = colors.artworkFill(VortXGlass.sourceFillAlpha),
                highlight = 0.28f, shadow = VortXGlass.Shadow.card)
            .semantics {
                if (arranged == null) {
                    contentDescription = sourceRowSpokenLabel(addon, sourceAuthoredText(title, description), spokenFacts)
                } else {
                    contentDescription = sourceRowSpokenLabel(addon, sourceAuthoredText(title, description),
                        arranged.joinToString(", ") { it.spoken })
                }
                stateDescription = sourceRowStateDescription(enabled, cached, pinned, release) +
                    route?.let { ", " + it }.orEmpty() + explanation.takeIf(String::isNotBlank)?.let { ", " + it }.orEmpty()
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
            tint = if (enabled) colors.textPrimary else colors.artworkDetail,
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
                if (arranged == null) {
                    if (art == null) quality?.let { Badge(it, style = BadgeStyle.Quality) }
                    else quality?.let { SourceBadge(art, "quality", it, spokenByRow = spokenFacts != null) }
                }
                Badge(addon)
                if (isTorrent) Badge("Torrent")
                route?.let { Badge(it) }
                // DET-8: the instant-from-cache badge, cream on the accent tint so it reads as the decisive signal.
                if (cached) {
                    if (art == null || art.prefs.style == "classic") Badge("⚡ Cached", style = BadgeStyle.Status)
                    else SourceBadge(art, "cached", "showsCached", spokenByRow = enabled)
                }
                release?.let { Badge(it) }
                if (art == null) pills.forEach { Badge(it) }
                else if (arranged != null) arranged.forEach { PresentedSourceBadge(art, it, spokenByRow = spokenFacts != null) }
                else pills.forEach { pill -> SourceBadge(art, "pill", pill, spokenByRow = spokenFacts != null) { Badge(pill) } }
            }
            if (facts.isNotEmpty()) {
                if (art == null) {
                    Text(
                        text = facts.joinToString(" · ") { it.displayLabel() },
                        style = VortXTheme.type.label.copy(color = if (enabled) colors.textPrimary else colors.artworkDetail),
                    )
                } else if (arranged == null) {
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        facts.forEach { SourceBadge(art, "fact", it, spokenByRow = spokenFacts != null) }
                    }
                }
            }
            if (explanation.isNotBlank()) {
                Text(explanation, style = VortXTheme.type.label.copy(color = colors.textPrimary),
                    modifier = Modifier.clearAndSetSemantics {})
            }
            if (!compact) {
                Text(
                    text = sourceAuthoredText(title, description),
                    modifier = Modifier.clearAndSetSemantics {},
                    style = VortXTheme.type.cardTitle.copy(color = if (enabled) colors.textPrimary else colors.artworkDetail),
                )
            }
        }
    }
}

/**
 * What TalkBack says about a source row's state. The row's semantics replace its badge texts, so the release label
 * the row shows is spoken here too: a known-dead release is "Unavailable on your providers" (never "Available"), and
 * one that played is "Played fine". The waiting state does not say "Unavailable", so the two never read alike.
 */
internal fun sourceRowStateDescription(enabled: Boolean, cached: Boolean, pinned: Boolean, release: String?): String {
    val state = when {
        !enabled -> "Waiting for another source to start"
        cached -> "Cached"
        pinned -> "Pinned"
        else -> null
    }
    val remembered = release?.let(::sourceRowSpokenRelease)
    return when {
        state == null -> remembered ?: "Available"
        remembered == null -> state
        else -> "$state, ${remembered.replaceFirstChar { it.lowercase() }}"
    }
}

/** A remembered usenet release as TalkBack says it, on the phone and TV rows alike. */
internal fun sourceRowSpokenRelease(release: String): String =
    if (release == StreamRanking.RELEASE_DEAD_LABEL) "Unavailable on your providers" else release
