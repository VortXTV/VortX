package com.vortx.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.HourglassTop
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.PlayCircle
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.debrid.TorBoxUsenetWaitBoard
import com.vortx.android.debrid.TorBoxUsenetWaitPresentation
import com.vortx.android.debrid.TorBoxWaitAction
import com.vortx.android.debrid.TorBoxWaitPhase
import com.vortx.android.debrid.TorBoxWaitRow
import com.vortx.android.debrid.TorBoxWaitTone
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.theme.VortXColors
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.theme.artworkDetail
import com.vortx.android.ui.theme.artworkFill
import com.vortx.android.ui.theme.vortxControlLift
import com.vortx.android.ui.theme.VortXTheme

/** The words a TorBox wait row uses, by the shared copy id, from strings_torbox_wait.xml. */
object TorBoxWaitWords {
    val RESOURCES: Map<String, Int> = mapOf(
        "headline.starting" to R.string.torbox_wait_headline_starting,
        "headline.preparing" to R.string.torbox_wait_headline_preparing,
        "headline.ready" to R.string.torbox_wait_headline_ready,
        "headline.stillPreparing" to R.string.torbox_wait_headline_still_preparing,
        "headline.stopped" to R.string.torbox_wait_headline_stopped,
        "headline.failed" to R.string.torbox_wait_headline_failed,
        "stage.queued" to R.string.torbox_wait_stage_queued,
        "stage.downloading" to R.string.torbox_wait_stage_downloading,
        "stage.finishing" to R.string.torbox_wait_stage_finishing,
        "percent.visual" to R.string.torbox_wait_percent_visual,
        "percent.spoken" to R.string.torbox_wait_percent_spoken,
        "eta.lessThanMinute" to R.string.torbox_wait_eta_less_than_minute,
        "eta.minutes.one" to R.string.torbox_wait_eta_minutes_one,
        "eta.minutes.other" to R.string.torbox_wait_eta_minutes_other,
        "eta.anHour" to R.string.torbox_wait_eta_an_hour,
        "eta.hours" to R.string.torbox_wait_eta_hours,
        "detail.ready" to R.string.torbox_wait_detail_ready,
        "detail.stillPreparing" to R.string.torbox_wait_detail_still_preparing,
        "detail.stopped" to R.string.torbox_wait_detail_stopped,
        "detail.failed" to R.string.torbox_wait_detail_failed,
        "announce.starting" to R.string.torbox_wait_announce_starting,
        "announce.queued" to R.string.torbox_wait_announce_queued,
        "announce.downloading" to R.string.torbox_wait_announce_downloading,
        "announce.finishing" to R.string.torbox_wait_announce_finishing,
        "announce.ready" to R.string.torbox_wait_announce_ready,
        "announce.stillPreparing" to R.string.torbox_wait_announce_still_preparing,
        "announce.stopped" to R.string.torbox_wait_announce_stopped,
        "announce.failed" to R.string.torbox_wait_announce_failed,
        "action.stopWaiting" to R.string.torbox_wait_action_stop_waiting,
        "action.playNow" to R.string.torbox_wait_action_play_now,
        "action.dismiss" to R.string.torbox_wait_action_dismiss,
        "hint.stopWaiting" to R.string.torbox_wait_hint_stop_waiting,
        "hint.playNow" to R.string.torbox_wait_hint_play_now,
        "hint.dismiss" to R.string.torbox_wait_hint_dismiss,
    )

    /** "headline.stillPreparing" reads torbox_wait_headline_still_preparing. */
    fun resourceName(id: String): String =
        "torbox_wait_" + id.replace(Regex("([a-z])([A-Z])"), "$1_$2").lowercase().replace('.', '_')
}

/** The words for this screen's language. */
@Composable
fun rememberTorBoxWaitWords(): (String) -> String {
    val resources = LocalContext.current.resources
    return remember(resources) { { id -> resources.getString(TorBoxWaitWords.RESOURCES.getValue(id)) } }
}

/** What every source row shows for TorBox waits, by release key, and what each row action does. */
@Immutable
class TorBoxWaitRows(
    val rows: Map<String, TorBoxWaitRow>,
    val onAction: (key: String, action: TorBoxWaitAction) -> Unit,
) {
    /** The row a source shows, or null for a source with no wait. */
    fun forSource(source: StreamSource): Pair<String, TorBoxWaitRow>? {
        if (!source.isUsenet || rows.isEmpty()) return null
        val key = TorBoxUsenetWaitPresentation.key(source.usenetUrls, source.usenetKnownHash) ?: return null
        return rows[key]?.let { key to it }
    }

    companion object {
        val NONE = TorBoxWaitRows(emptyMap()) { _, _ -> }
    }
}

/** The account's waits as rows, in this screen's words. */
@Composable
internal fun rememberTorBoxWaitRows(
    statuses: Map<String, TorBoxUsenetWaitBoard.Status>,
    onAction: (key: String, action: TorBoxWaitAction) -> Unit,
): TorBoxWaitRows {
    val words = rememberTorBoxWaitWords()
    return remember(statuses, words) {
        if (statuses.isEmpty()) TorBoxWaitRows(emptyMap(), onAction)
        else TorBoxWaitRows(statuses.mapValues { TorBoxUsenetWaitPresentation.row(it.value, words) }, onAction)
    }
}

/**
 * Says each new stage of a wait once (TalkBack), never each new percent or time, and nothing when the page opens on
 * a row that is already showing. Ready waits while the tapped play that waited is [starting]: that play nearly always
 * starts by itself and clears the row, so the offer is said only when it outlives the play.
 */
@Composable
internal fun TorBoxWaitAnnouncer(statuses: Map<String, TorBoxUsenetWaitBoard.Status>, starting: Set<String>) {
    val view = LocalView.current
    val words = rememberTorBoxWaitWords()
    val said = remember { arrayOfNulls<Map<String, TorBoxWaitPhase>>(1) }
    LaunchedEffect(statuses, starting) {
        val news = TorBoxUsenetWaitPresentation.news(said[0], statuses, starting)
        said[0] = news.said
        @Suppress("DEPRECATION")
        if (news.phases.isNotEmpty()) view.announceForAccessibility(news.phases.joinToString(" ") { words("announce.${it.id}") })
    }
}

/** The tint a row's tone reads in. */
fun torBoxWaitTint(tone: TorBoxWaitTone, colors: VortXColors): Color = when (tone) {
    TorBoxWaitTone.WORKING -> colors.accent
    TorBoxWaitTone.READY -> colors.accentBright
    TorBoxWaitTone.INFO -> colors.textSecondary
    TorBoxWaitTone.PROBLEM -> colors.danger
}

/** The glyph a row's tone shows. */
fun torBoxWaitIcon(tone: TorBoxWaitTone): ImageVector = when (tone) {
    TorBoxWaitTone.WORKING -> Icons.Filled.HourglassTop
    TorBoxWaitTone.READY -> Icons.Filled.PlayCircle
    TorBoxWaitTone.INFO -> Icons.Filled.Info
    TorBoxWaitTone.PROBLEM -> Icons.Filled.Warning
}

/**
 * The wait under a phone source row: what TorBox is doing in plain words, a bar while it downloads, and the actions
 * that make sense now (Stop waiting, then Play now or Dismiss). TalkBack reads the row as one sentence with the
 * percent spelled out; each button says what it does.
 */
@Composable
fun TorBoxWaitStrip(
    row: TorBoxWaitRow,
    onAction: (TorBoxWaitAction) -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = VortXTheme.colors
    val words = rememberTorBoxWaitWords()
    val tint = torBoxWaitTint(row.tone, colors)
    val shape = RoundedCornerShape(VortXTheme.radius.chip)
    Column(
        modifier = modifier
            .fillMaxWidth()
            .vortxControlLift(shape)
            .background(colors.artworkFill(VortXGlass.sourceFillAlpha), shape)
            .border(1.dp, tint.copy(alpha = 0.5f), shape)
            .padding(VortXTheme.spacing.sm),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs),
            modifier = Modifier.semantics(mergeDescendants = true) { contentDescription = row.spoken },
        ) {
            Icon(torBoxWaitIcon(row.tone), contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
            Column(Modifier.weight(1f)) {
                Text(
                    text = row.headline,
                    style = VortXTheme.type.label.copy(color = colors.textPrimary, fontWeight = FontWeight.SemiBold),
                )
                row.detail?.let {
                    Text(text = it, style = VortXTheme.type.label.copy(color = colors.artworkDetail))
                }
            }
        }
        row.fraction?.let { fraction ->
            LinearProgressIndicator(
                progress = { fraction },
                color = tint,
                trackColor = colors.hairline,
                modifier = Modifier.fillMaxWidth().clearAndSetSemantics {},
            )
        }
        Row(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            // Keyed by position, so the first button keeps focus when Stop waiting turns into Play now or Dismiss.
            row.actions.forEachIndexed { index, action ->
                key(index) {
                    val hint = words("hint.${action.id}")
                    Chip(
                        label = words("action.${action.id}"),
                        selected = action == TorBoxWaitAction.PLAY_NOW,
                        onClick = { onAction(action) },
                        modifier = Modifier.semantics { onClick(label = hint) { onAction(action); true } },
                    )
                }
            }
        }
    }
}

/** The strip for one phone source row, when that row's release has a wait. Play now plays the row itself. */
@Composable
internal fun SourceTorBoxWait(source: StreamSource, waits: TorBoxWaitRows, onPlay: () -> Unit) {
    val (key, row) = waits.forSource(source) ?: return
    TorBoxWaitStrip(row = row, onAction = { action ->
        if (action == TorBoxWaitAction.PLAY_NOW) onPlay() else waits.onAction(key, action)
    })
}
