package com.vortx.android.player

import android.content.res.Resources
import androidx.annotation.StringRes
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.vortx.android.R
import com.vortx.android.player.subtitles.SubtitleEarTool
import com.vortx.android.player.subtitles.SubtitleFrameRatio
import com.vortx.android.player.subtitles.SubtitleTimingContract
import com.vortx.android.player.subtitles.SubtitleTimingCopy
import com.vortx.android.player.subtitles.SubtitleTimingNotice
import com.vortx.android.player.subtitles.SubtitleTimingRow
import com.vortx.android.player.subtitles.SubtitleTimingStatus
import com.vortx.android.player.subtitles.SubtitleTimingText
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.vortxGlassToast
import kotlinx.coroutines.delay

// The S1 surface on Android (design 5.10, task K6): every timing string the viewer reads comes from its
// contract resource by id, and the notice is one pill over the picture that never takes focus or blocks play.

@StringRes
internal fun subtitleTimingNoticeRes(notice: SubtitleTimingNotice): Int = when (notice) {
    SubtitleTimingNotice.N_CORRECTED -> R.string.subtitle_timing_n_corrected
    SubtitleTimingNotice.N_CORRECTED_RATE -> R.string.subtitle_timing_n_corrected_rate
    SubtitleTimingNotice.N_COMMUNITY -> R.string.subtitle_timing_n_community
    SubtitleTimingNotice.N_HAND -> R.string.subtitle_timing_n_hand
    SubtitleTimingNotice.N_RATIO -> R.string.subtitle_timing_n_ratio
    SubtitleTimingNotice.N_TOO_FAR -> R.string.subtitle_timing_n_too_far
    SubtitleTimingNotice.N_TAPS_APART -> R.string.subtitle_timing_n_taps_apart
    SubtitleTimingNotice.N_NO_AUTO -> R.string.subtitle_timing_n_no_auto
    SubtitleTimingNotice.N_RESTORE_FAILED -> R.string.subtitle_timing_n_restore_failed
    SubtitleTimingNotice.N_SUB_LIMIT -> R.string.subtitle_timing_n_sub_limit
    SubtitleTimingNotice.N_FILE_ADDED -> R.string.subtitle_timing_n_file_added
    SubtitleTimingNotice.N_FILE_UNREADABLE -> R.string.subtitle_timing_n_file_unreadable
    SubtitleTimingNotice.N_FILE_TOO_BIG -> R.string.subtitle_timing_n_file_too_big
}

@StringRes
internal fun subtitleTimingStatusRes(status: SubtitleTimingStatus): Int = when (status) {
    SubtitleTimingStatus.ST_ORIGINAL -> R.string.subtitle_timing_st_original
    SubtitleTimingStatus.ST_ORIGINAL_NOREF -> R.string.subtitle_timing_st_original_noref
    SubtitleTimingStatus.ST_ORIGINAL_INELIGIBLE -> R.string.subtitle_timing_st_original_ineligible
    SubtitleTimingStatus.ST_ORIGINAL_UNCHECKED -> R.string.subtitle_timing_st_original_unchecked
    SubtitleTimingStatus.ST_ORIGINAL_PLAYER -> R.string.subtitle_timing_st_original_player
    SubtitleTimingStatus.ST_ORIGINAL_NOMATCH -> R.string.subtitle_timing_st_original_nomatch
    SubtitleTimingStatus.ST_ORIGINAL_OFF -> R.string.subtitle_timing_st_original_off
    SubtitleTimingStatus.ST_RESTORE_FAILED -> R.string.subtitle_timing_st_restore_failed
    SubtitleTimingStatus.ST_CHECKING -> R.string.subtitle_timing_st_checking
    SubtitleTimingStatus.ST_IN_TIME -> R.string.subtitle_timing_st_in_time
    SubtitleTimingStatus.ST_CORRECTED -> R.string.subtitle_timing_st_corrected
    SubtitleTimingStatus.ST_CORRECTED_RATE -> R.string.subtitle_timing_st_corrected_rate
    SubtitleTimingStatus.ST_COMMUNITY -> R.string.subtitle_timing_st_community
    SubtitleTimingStatus.ST_HAND -> R.string.subtitle_timing_st_hand
    SubtitleTimingStatus.ST_HAND_ORIGINAL -> R.string.subtitle_timing_st_hand_original
    SubtitleTimingStatus.ST_HAND_RATIO -> R.string.subtitle_timing_st_hand_ratio
    SubtitleTimingStatus.ST_HAND_ON_AUTO -> R.string.subtitle_timing_st_hand_on_auto
    SubtitleTimingStatus.ST_FIXED -> R.string.subtitle_timing_st_fixed
    SubtitleTimingStatus.ST_FIXED_HINT -> R.string.subtitle_timing_st_fixed_hint
}

@StringRes
internal fun subtitleTimingRowRes(row: SubtitleTimingRow): Int = when (row) {
    SubtitleTimingRow.R_BACK_AUTO -> R.string.subtitle_timing_r_back_auto
    SubtitleTimingRow.R_REMOVE_HAND -> R.string.subtitle_timing_r_remove_hand
    SubtitleTimingRow.R_USE_ORIGINAL -> R.string.subtitle_timing_r_use_original
    SubtitleTimingRow.R_STEP_EARLIER_COARSE -> R.string.subtitle_timing_r_step_earlier_coarse
    SubtitleTimingRow.R_STEP_LATER_COARSE -> R.string.subtitle_timing_r_step_later_coarse
    SubtitleTimingRow.R_STEP_EARLIER_FINE -> R.string.subtitle_timing_r_step_earlier_fine
    SubtitleTimingRow.R_STEP_LATER_FINE -> R.string.subtitle_timing_r_step_later_fine
    SubtitleTimingRow.R_LINE -> R.string.subtitle_timing_r_line
    SubtitleTimingRow.R_TAP -> R.string.subtitle_timing_r_tap
    SubtitleTimingRow.R_RATIO -> R.string.subtitle_timing_r_ratio
}

@StringRes
internal fun subtitleTimingRowDetailRes(row: SubtitleTimingRow): Int? = when (row) {
    SubtitleTimingRow.R_LINE -> R.string.subtitle_timing_r_line_detail
    SubtitleTimingRow.R_TAP -> R.string.subtitle_timing_r_tap_detail
    SubtitleTimingRow.R_RATIO -> R.string.subtitle_timing_r_ratio_detail
    SubtitleTimingRow.R_BACK_AUTO, SubtitleTimingRow.R_REMOVE_HAND, SubtitleTimingRow.R_USE_ORIGINAL,
    SubtitleTimingRow.R_STEP_EARLIER_COARSE, SubtitleTimingRow.R_STEP_LATER_COARSE,
    SubtitleTimingRow.R_STEP_EARLIER_FINE, SubtitleTimingRow.R_STEP_LATER_FINE -> null
}

/** True for the four delay steps, whose detail is the viewer's own value. */
internal val SubtitleTimingRow.isStep: Boolean
    get() = this == SubtitleTimingRow.R_STEP_EARLIER_COARSE || this == SubtitleTimingRow.R_STEP_LATER_COARSE ||
        this == SubtitleTimingRow.R_STEP_EARLIER_FINE || this == SubtitleTimingRow.R_STEP_LATER_FINE

/** The timing strings of the current locale, read once per configuration. Plain values: no Compose inside. */
internal class SubtitleTimingStrings(resources: Resources) {
    private val templates: Map<SubtitleTimingCopy, String> =
        SubtitleTimingNotice.entries.associateWith { resources.getString(subtitleTimingNoticeRes(it)) } +
            SubtitleTimingStatus.entries.associateWith { resources.getString(subtitleTimingStatusRes(it)) }
    private val labels = SubtitleTimingRow.entries.associateWith { resources.getString(subtitleTimingRowRes(it)) }
    private val details = SubtitleTimingRow.entries.mapNotNull { row ->
        subtitleTimingRowDetailRes(row)?.let { row to resources.getString(it) }
    }.toMap()

    /** "Fits this video", the only mark a list row carries in this wave (design S4). */
    val fitsBadge: String = resources.getString(R.string.subtitle_timing_b_fits)

    /** The line picker (design S3) and the frame rate list's first choice (S2). */
    val lineTitle: String = resources.getString(R.string.subtitle_timing_t_line_title)
    val linePrompt: String = resources.getString(R.string.subtitle_timing_t_line_prompt)
    val linePause: String = resources.getString(R.string.subtitle_timing_t_line_pause)

    /** The line picker's search box, its clear control's spoken name, and what it says when nothing matches. */
    val lineSearch: String = resources.getString(R.string.subtitle_timing_t_line_search)
    val lineSearchClear: String = resources.getString(R.string.subtitle_timing_t_line_search_clear)
    val lineNoMatch: String = resources.getString(R.string.subtitle_timing_t_line_no_match)
    val ratioOff: String = resources.getString(R.string.subtitle_timing_r_ratio_off)

    /** The own-file rows (design S6): the row that opens the picker, and a TV's information row when none can. */
    val addFile: String = resources.getString(R.string.subtitle_timing_r_add_file)
    val ownFilesTv: String = resources.getString(R.string.subtitle_timing_i_own_files_tv)

    /** A status line or notice with its {d} and {label} filled. */
    fun text(text: SubtitleTimingText): String = text.render(templates[text.entry] ?: text.entry.template)

    fun label(row: SubtitleTimingRow): String = labels.getValue(row)

    fun detail(row: SubtitleTimingRow): String? = details[row]

    private val measured = resources.getString(R.string.picture_preview_drift)
    private val marked = resources.getString(R.string.picture_preview_mark,
        com.vortx.android.player.subtitles.SubtitleTimingContract.ANCHOR_MIN_GAP_S / 60)

    fun drift(timing: SubtitleTimingUi): String? = when {
        timing.driftPerHourMs != null -> measured.format(timing.driftPerHourMs)
        timing.lineMarked && SubtitleTimingRow.R_LINE in timing.rows -> marked
        else -> null
    }
}

/** What the hand tools' surfaces ask the screen to do (design S2 and S3). */
internal class SubtitleTimingToolActions(
    val onChooseRatio: (SubtitleFrameRatio?) -> Unit = {},
    /** The line picker's Pause control. */
    val onLinePause: () -> Unit = {},
    /** A line of the kept list, by its index. */
    val onLinePick: (Int) -> Unit = {},
    val onLineClose: () -> Unit = {},
    val onEarPlay: () -> Unit = {},
    val onEarPress: (SubtitleEarTool.Control) -> Unit = {},
    val onEarAnswer: (SubtitleEarTool.First) -> Unit = {},
    val onEarClose: () -> Unit = {},
)

@Composable
internal fun rememberSubtitleTimingStrings(): SubtitleTimingStrings {
    val resources = LocalContext.current.resources
    val configuration = LocalConfiguration.current
    return remember(resources, configuration) { SubtitleTimingStrings(resources) }
}

/**
 * The one timing notice, a pill over the picture. Not a dialog: it takes no focus, blocks no input and pauses
 * nothing. It is read out politely, lasts the contract's notice time and the newest replaces an older one
 * (keyed on [serial], so the same text shown twice is shown again).
 */
@Composable
internal fun SubtitleTimingNoticePill(
    notice: SubtitleTimingText?,
    serial: Long,
    strings: SubtitleTimingStrings,
    modifier: Modifier = Modifier,
) {
    var visible by remember { mutableStateOf(false) }
    var shown by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(serial) {
        if (notice == null || serial == 0L) return@LaunchedEffect
        shown = strings.text(notice)
        visible = true
        delay(SubtitleTimingContract.NOTICE_SECONDS * MILLIS_PER_SECOND)
        visible = false
    }
    AnimatedVisibility(visible = visible && shown != null, enter = fadeIn(), exit = fadeOut(), modifier = modifier) {
        Text(
            text = shown.orEmpty(),
            color = Color.White,
            fontSize = 14.sp,
            fontWeight = FontWeight.Medium,
            textAlign = TextAlign.Center,
            maxLines = 2,
            modifier = Modifier
                .semantics { liveRegion = LiveRegionMode.Polite }
                .widthIn(max = 420.dp)
                .vortxGlassToast(VortXShapes.chip)
                .padding(horizontal = 16.dp, vertical = 8.dp),
        )
    }
}

private const val MILLIS_PER_SECOND = 1_000L
