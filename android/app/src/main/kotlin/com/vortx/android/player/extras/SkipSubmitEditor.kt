package com.vortx.android.player.extras

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vortx.android.model.Playable
import com.vortx.android.player.formatTime
import com.vortx.android.skip.SkipDBClient
import com.vortx.android.skip.SkipTimestampService
import com.vortx.android.skip.mountedSkipIdentity
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlin.math.abs

/**
 * The external scrobble ref drops season zero. Recover a special only when the mounted video ID proves
 * that exact title and episode. A zero in catalog metadata alone may be a default for a missing season.
 */
internal fun skipSubmissionSeason(playable: Playable): Int? {
    val ref = playable.mediaRef ?: return null
    if (!ref.isSeries || ref.season != null) return ref.season
    val imdb = ref.imdb ?: return null
    val episode = ref.episode ?: return null
    val special = "$imdb:0:$episode"
    val context = playable.playbackContext
    if ((playable.watchPartyVideoId ?: context?.videoId) != special) return null
    if (context != null && (context.type != "series" || context.contentId != imdb || context.videoId != special ||
            (context.season != null && context.season != 0) || (context.episode != null && context.episode != episode))
    ) return null
    return 0
}

/** Do not let one mounted identifier hide a conflict with the saved or active playback context. */
internal fun skipSubmissionVideoId(playable: Playable): String? {
    val ref = playable.mediaRef ?: return null
    val context = playable.playbackContext
    val video = playable.watchPartyVideoId ?: context?.videoId ?: return null
    val admission = playable.downloadedPlaybackAdmission
    if (admission != null && (!admission.ownerToken.isActive || admission.target != context)) return null
    val season = skipSubmissionSeason(playable)
    // A saved row has no online catalogue selection to corroborate an opaque episode ID.
    val saved = admission != null || (playable.watchPartyVideoId == null && context?.nativeSessionRevision == null)
    if (ref.isSeries && video != "${ref.imdb}:$season:${ref.episode}") {
        // An opaque online ID can name more than one catalogue row. Verify the selection,
        // keeping the original IMDb reference as the only submission key.
        if (saved) return null
        val selected = playable.mountedSkipIdentity() ?: return null
        if (selected.metaId != ref.imdb || selected.videoId != video ||
            selected.season != season || selected.episode != ref.episode) return null
    }
    if (context != null && (context.contentId != ref.imdb || context.videoId != video ||
            context.type != (if (ref.isSeries) "series" else "movie") ||
            (context.season != null && context.season != season) ||
            (context.episode != null && context.episode != ref.episode))
    ) return null
    return video
}

/** Offer the recorded end, independent of a recap or an edited start. The same checks run again on explicit use. */
internal suspend fun checkedIntroEnd(
    edit: SkipEditPolicy.Submission,
    current: () -> Boolean,
    read: suspend (String, Int?, Int?, Long) -> Int? = SkipTimestampService::cachedIntroEnd,
): Long? {
    val duration = edit.durationMs ?: return null
    if (edit.kind != "intro" || edit.issue != null || !current()) return null
    val end = read(edit.imdbId, edit.season, edit.episode, duration)?.toLong() ?: return null
    currentCoroutineContext().ensureActive()
    if (!current()) return null
    return end.takeIf { edit.copy(endMs = end).compatible && abs(end - edit.endMs) > 3_000L }
}

/**
 * The in-player "contribute a skip time" editor, the Android analogue of Apple `SkipDBSubmitView`. Captures
 * a segment kind and its start/end (seeded from the playhead, nudged by buttons since the modal cannot scrub)
 * and submits through [SkipDBClient.submit], the same DUAL/triple-submit path Apple uses (authoritative
 * skip.vortx.tv plus the best-effort community + custom legs), then invalidates the cache so the next fetch
 * sees the contribution. Self-contained (its own dark panel) so it stays out of the chrome's internals.
 *
 * The caller gates visibility with [SkipEditPolicy.canEdit]; this view assumes a submittable title.
 */
@Composable
fun SkipSubmitEditor(
    isSeries: Boolean,
    imdbId: String,
    videoId: String?,
    season: Int?,
    episode: Int?,
    currentPositionMs: Long,
    durationMs: Long,
    lookupComplete: Boolean,
    mountedDurationMs: () -> Long,
    emberAccent: Color,
    current: () -> Boolean,
    onCancel: () -> Unit,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val upper = if (durationMs > 0L) minOf(durationMs, Int.MAX_VALUE.toLong()) else Int.MAX_VALUE.toLong()
    val destinations = remember { SkipDBClient.Destinations.configured() }

    var kind by remember { mutableStateOf(SkipKind.INTRO) }
    var startMs by remember { mutableStateOf(currentPositionMs.coerceIn(0L, upper)) }
    var endMs by remember { mutableStateOf((startMs + DEFAULT_SPAN_MS).coerceAtMost(upper)) }
    var submitting by remember { mutableStateOf(false) }
    var report by remember { mutableStateOf<SkipDBClient.Report?>(null) }
    var editRevision by remember { mutableStateOf(0L) }

    fun nudge(target: Boolean, deltaMs: Long) {
        editRevision++
        if (target) startMs = (startMs + deltaMs).coerceIn(0L, upper)
        else endMs = (endMs + deltaMs).coerceIn(0L, upper)
    }

    val edit = SkipEditPolicy.Submission(isSeries, imdbId, season, episode, kind.wire, startMs, endMs,
        durationMs.takeIf { it > 0 }, videoId)
    val issue = edit.issue
    val latestOwner by rememberUpdatedState(current)
    val latestDraft by rememberUpdatedState(edit)
    val revision = editRevision
    var suggestion by remember(edit, revision, lookupComplete) { mutableStateOf<Long?>(null) }
    fun sameDraft() = scope.isActive && revision == editRevision && edit == latestDraft &&
        !submitting && report == null && latestOwner() && mountedDurationMs() == durationMs

    LaunchedEffect(edit, revision, lookupComplete) {
        if (lookupComplete) suggestion = checkedIntroEnd(edit, ::sameDraft)
    }

    fun submit() {
        if (submitting || report != null || issue != null || !current()) return
        submitting = true
        scope.launch {
            val result = SkipDBClient.submit(edit, destinations, current)
            if (!current()) return@launch
            report = result
            submitting = false
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.5f))
            .clickable(onClick = onDismiss),
    ) {
        Column(
            modifier = Modifier
                .align(Alignment.Center)
                .fillMaxWidth(0.92f)
                .clip(RoundedCornerShape(16.dp))
                .background(VortXTheme.colors.control)
                .verticalScroll(rememberScrollState())
                .padding(20.dp)
                // Swallow taps so a click inside the panel does not dismiss via the scrim.
                .clickable(enabled = false, onClick = {}),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Text("Contribute a skip time", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 17.sp)

            report?.let {
                Text(it.message, color = Color.White, fontSize = 14.sp)
                PanelButton("Done", emberAccent, filled = true) { onDismiss() }
                return@Column
            }
            if (submitting) {
                Text("Submitting…", color = Color.White, fontSize = 14.sp)
                PanelButton("Close", emberAccent, filled = false) { onDismiss() }
                return@Column
            }

            // Segment kind picker.
            Text("Segment", color = Color.White.copy(alpha = 0.7f), fontSize = 12.sp)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                SkipKind.entries.filter { isSeries || it != SkipKind.RECAP }.forEach { candidate ->
                    val selected = kind == candidate
                    Text(
                        text = candidate.label,
                        color = Color.White,
                        fontSize = 13.sp,
                        fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                        modifier = Modifier
                            .clip(RoundedCornerShape(8.dp))
                            .background(VortXTheme.colors.control)
                            .then(if (selected) Modifier.border(2.dp, emberAccent, RoundedCornerShape(8.dp)) else Modifier)
                            .clickable {
                                editRevision++
                                kind = candidate
                            }
                            .padding(horizontal = 12.dp, vertical = 8.dp),
                    )
                }
            }

            TimeRow("Start", startMs, emberAccent, onNudge = { nudge(true, it) }, onNow = {
                editRevision++
                startMs = currentPositionMs.coerceIn(0L, upper)
            })
            TimeRow("End", endMs, emberAccent, onNudge = { nudge(false, it) }, onNow = {
                editRevision++
                endMs = currentPositionMs.coerceIn(0L, upper)
            })

            suggestion?.let { offered ->
                PanelButton("Use recorded intro end · ${editorTime(offered)}", emberAccent, filled = false) {
                    scope.launch {
                        val confirmed = checkedIntroEnd(edit, ::sameDraft)
                        if (!sameDraft() || suggestion != offered) return@launch
                        if (confirmed == offered) {
                            editRevision++
                            endMs = confirmed
                        } else {
                            // A refreshed value needs its own confirmation. Expired offers disappear.
                            suggestion = confirmed
                        }
                    }
                }
            }

            if (issue != null) {
                Text(issue, color = Color(0xFFE0803F), fontSize = 13.sp)
            } else {
                Text(destinations.summary(edit), color = Color.White, fontSize = 13.sp)
            }

            Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                PanelButton("Cancel", emberAccent, filled = false, modifier = Modifier) { onCancel() }
                PanelButton("Submit", emberAccent, filled = true, enabled = issue == null) { submit() }
            }
        }
    }
}

/** Segment kinds offered by the editor. [wire] is the skip service's `segment_type` (credits -> outro). */
private enum class SkipKind(val label: String, val wire: String) {
    INTRO("Intro", "intro"),
    RECAP("Recap", "recap"),
    CREDITS("Credits", "outro"),
    PREVIEW("Preview", "preview"),
}

private fun editorTime(ms: Long) = formatTime(ms) + if (ms % 1000 == 0L) "" else ".%03d".format(ms % 1000)

@Composable
private fun TimeRow(label: String, valueMs: Long, accent: Color, onNudge: (Long) -> Unit, onNow: () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(label, color = Color.White.copy(alpha = 0.7f), fontSize = 12.sp, modifier = Modifier.weight(1f))
            Text(editorTime(valueMs), color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
        }
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            NudgeChip("-30s", accent) { onNudge(-30_000L) }
            NudgeChip("-5s", accent) { onNudge(-5_000L) }
            NudgeChip("Now", accent) { onNow() }
            NudgeChip("+5s", accent) { onNudge(5_000L) }
            NudgeChip("+30s", accent) { onNudge(30_000L) }
        }
    }
}

@Composable
private fun NudgeChip(label: String, accent: Color, onClick: () -> Unit) {
    Text(
        text = label,
        color = Color.White,
        fontSize = 12.sp,
        modifier = Modifier
            .clip(RoundedCornerShape(6.dp))
            .background(VortXTheme.colors.control)
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 6.dp),
    )
}

@Composable
private fun PanelButton(
    label: String,
    accent: Color,
    filled: Boolean,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    onClick: () -> Unit,
) {
    Text(
        text = label,
        color = Color.White,
        fontWeight = FontWeight.SemiBold,
        fontSize = 14.sp,
        modifier = modifier
            .clip(RoundedCornerShape(10.dp))
            .background(VortXTheme.colors.control)
            .then(if (filled) Modifier.border(1.dp, accent.copy(alpha = if (enabled) 1f else 0.4f), RoundedCornerShape(10.dp)) else Modifier)
            .clickable(enabled = enabled, onClick = onClick)
            .padding(horizontal = 18.dp, vertical = 10.dp),
    )
}

private const val DEFAULT_SPAN_MS = 90_000L
