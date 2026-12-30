package com.vortx.android.player.subtitles

/**
 * Android copy of the shared subtitle timing contract (scripts/tests/fixtures/subtitle-timing-contract.json):
 * the named constants, the frame rate table, the viewer copy by id, the setting, the remote gate and the
 * device-local memory keys. SubtitleTimingContractTest compares every value here with the fixture, and
 * the Apple and web apps carry the same values, so a change belongs in the fixture first.
 *
 * Copy keeps the contract placeholders verbatim: {d} is SubtitleTimingMath.formatTenths output and
 * {label} is a SubtitleFrameRatio label. A string id with a detail has a second constant ending in _DETAIL.
 */
object SubtitleTimingContract {
    // Constants (design 5.6). Milliseconds and whole seconds are Long, counts, ppm and bytes are Int.
    const val AUTO_TIMING_DEFAULT = true
    const val HAND_STEP_FINE_S = 0.1
    const val HAND_STEP_COARSE_S = 0.5
    const val HAND_GRID_S = 0.1
    const val HAND_MAX_ABS_S = 120L
    const val ALIGN_MAX_INPUT_BYTES = 1_048_576
    const val REFERENCE_MIN_CUES = 8
    const val REFERENCE_MAX_CUES = 1024
    const val REFERENCE_WINDOW_END_MS = 1_080_000L
    const val SCORING_WINDOW_END_MS = 900_000L
    const val ALIGN_MIN_CONFIDENCE = 700
    const val ALIGN_MIN_MATCHED = 8
    const val ALIGN_MAX_MEDIAN_RESIDUAL_MS = 150L
    const val ALIGN_MAX_ABS_OFFSET_MS = 120_000L
    const val ALIGN_MAX_ABS_RATE_PPM = 50_000
    const val ALIGN_MAX_WORK = 40_000_000L
    const val ALIGN_MAX_OUTPUT_CUES = 12_000
    const val NO_FIT_MIN_REFERENCE_CUES = 40
    const val AUTO_LARGE_SHIFT_MS = 5_000L
    const val ATTEMPT_BUDGET_S = 45L
    const val RATE_NEGLIGIBLE_PPM = 150
    const val FOLD_MAX_SPREAD_MS = 50L
    const val NOTICE_MIN_SHIFT_MS = 300L
    const val NOTICE_SECONDS = 4L
    const val FALLBACK_MAX_CANDIDATES = 3
    const val FALLBACK_BUDGET_S = 20L
    const val FALLBACK_EARLY_STOP_CONFIDENCE = 850
    const val LINE_REACTION_MS = 250L
    const val LINE_WINDOW_S = 90L
    const val TWO_TAP_MAX_GAP_S = 20L
    const val ANCHOR_MIN_GAP_S = 300L
    const val RATIO_SNAP_PPM = 2_000
    const val VIEWER_FILE_MAX_BYTES = 8_388_608
    const val LINE_LIST_MAX_CUES = 12_000
    const val CUE_TIMELINE_MAX_MS = 604_800_000L
    const val MEMORY_MAX_ENTRIES = 600
    const val WEB_MEMORY_MAX_ENTRIES = 300
    const val WEB_MAX_PER_LANGUAGE = 3
    const val WEB_MAX_TRACKS = 12
    const val MOUNT_BASES_PER_SUBTITLE = 8
    const val ANDROID_MPV_RETAINED_FILES = 48
    const val STATUS_MAX_CHARS = 40
    const val NOTICE_MAX_CHARS = 48
    const val ROW_LABEL_MAX_CHARS = 24
    const val ROW_DETAIL_MAX_CHARS = 32

    // Notices (design 5.10): non-modal, NOTICE_SECONDS, at most one per mount.
    const val N_CORRECTED = "Subtitle timing corrected: {d} s"
    const val N_CORRECTED_RATE = "Subtitle timing and frame rate corrected"
    const val N_COMMUNITY = "Community timing applied: {d} s"
    const val N_HAND = "Your timing: {d} s"
    const val N_RATIO = "Frame rate fix applied: {label}"
    const val N_TOO_FAR = "More than 2 minutes out. Try another subtitle."
    const val N_TAPS_APART = "Presses too far apart. Try again."
    const val N_NO_AUTO = "Automatic timing is not available here"
    const val N_RESTORE_FAILED = "Saved timing could not be restored"
    const val N_SUB_LIMIT = "No room for more subtitles in this video"
    const val N_FILE_ADDED = "Subtitle file added"
    const val N_FILE_UNREADABLE = "Cannot read this file. Use SRT, VTT or ASS."
    const val N_FILE_TOO_BIG = "Subtitle file too big (8 MB limit)"

    // Timing page status lines.
    const val ST_ORIGINAL = "Original timing"
    const val ST_ORIGINAL_NOREF = "No timing reference found"
    const val ST_ORIGINAL_INELIGIBLE = "Auto sync unavailable for this track"
    const val ST_ORIGINAL_UNCHECKED = "Original timing: could not check"
    const val ST_ORIGINAL_PLAYER = "Original timing: this player can't check"
    const val ST_ORIGINAL_NOMATCH = "Original timing: no correction found"
    const val ST_ORIGINAL_OFF = "Original timing: automatic timing is off"
    const val ST_RESTORE_FAILED = "Saved timing could not be restored"
    const val ST_CHECKING = "Checking timing..."
    const val ST_IN_TIME = "Checked: already in time"
    const val ST_CORRECTED = "Corrected automatically: {d} s"
    const val ST_CORRECTED_RATE = "Corrected for timing and frame rate"
    const val ST_COMMUNITY = "Community timing: {d} s"
    const val ST_HAND = "Your timing: {d} s"
    const val ST_HAND_ORIGINAL = "Your choice: original timing"
    const val ST_HAND_RATIO = "Your timing: {d} s, {label}"
    const val ST_HAND_ON_AUTO = "Your timing: {d} s plus automatic"
    const val ST_FIXED = "Timing is fixed for this subtitle"
    const val ST_FIXED_HINT = "Pick another subtitle to adjust it"

    // Timing page rows. The earlier step labels use the minus sign U+2212, never a hyphen or a dash.
    const val R_BACK_AUTO = "Back to automatic timing"
    const val R_REMOVE_HAND = "Remove my timing"
    const val R_USE_ORIGINAL = "Use original timing"
    const val R_LINE = "Match a line I heard"
    const val R_LINE_DETAIL = "Pause on a line, pick it"
    const val R_TAP = "Sync a spoken line"
    const val R_TAP_DETAIL = "Match dialogue to its subtitle"
    const val R_RATIO = "Frame rate fix"
    const val R_RATIO_DETAIL = "For subtitles that drift"
    const val R_RATIO_OFF = "Off"
    const val R_ADD_FILE = "Add subtitle file"
    const val R_STEP_EARLIER_COARSE = "Earlier  −0.5s"
    const val R_STEP_LATER_COARSE = "Later  +0.5s"
    const val R_STEP_EARLIER_FINE = "Earlier  −0.1s"
    const val R_STEP_LATER_FINE = "Later  +0.1s"

    // List, header, tools and setting.
    const val I_OWN_FILES_TV = "Own files: use a phone, computer or web"
    const val B_FITS = "Fits this video"
    const val H_TIMING = "Timing"
    const val T_LINE_TITLE = "Which line did you just hear?"
    const val T_LINE_PROMPT = "Pause right as a line starts"
    const val T_LINE_PAUSE = "Pause"
    const val T_LINE_SEARCH = "Search lines"
    const val T_LINE_SEARCH_CLEAR = "Clear search"
    const val T_LINE_NO_MATCH = "No lines match your search"
    const val T_EAR_HEAR = "I hear the line"
    const val T_EAR_SEE = "I see the words"
    const val T_EAR_PROMPT_TOUCH = "Tap each button once for the same line."
    const val T_EAR_PLAY = "Play"
    const val T_EAR_PROMPT_PAUSED = "Play the video to sync a spoken line."
    const val T_EAR_PROMPT_HEAR = "Tap when you hear the same line."
    const val T_EAR_PROMPT_SEE = "Tap when you see its words."
    const val T_EAR_MARK = "First press"
    const val T_EAR_MARK_AGAIN = "Second press"
    const val T_EAR_PROMPT_REMOTE = "Press when you hear a line or see its words."
    const val T_EAR_PROMPT_AGAIN = "Press again when the other happens."
    const val T_EAR_QUESTION = "Which came first?"
    const val T_EAR_SOUND = "Dialogue"
    const val T_EAR_SUBTITLE = "Subtitle"
    const val S_NAME = "Automatic subtitle timing"
    // Kept on one line so a text search for the contract string finds it.
    const val S_DESCRIPTION = "Lines up add-on, community and your own subtitles with the video when VortX can. Timing you set yourself is always kept."
    const val S_WEB_EXTRA = "Not available in the web player yet. Use Timing in the subtitle menu."

    // Setting, remote gate and device-local memory.
    const val SETTING_KEY = "stremiox.tracks.autoSubtitleTiming"
    const val REMOTE_GATE = "subtitleSync"
    const val MEMORY_KEY_PREFIX = "vortx.subtitleTiming.v3."
    const val LEGACY_MEMORY_KEY = "vortx.subtitleOffsetMemory.v1"
    const val SUBTITLE_KEY_ADDON = "addon:"
    const val SUBTITLE_KEY_POOL = "pool:"
    const val SUBTITLE_KEY_FILE = "file:"
    const val SUBTITLE_KEY_EMBEDDED = "embedded:"
}

/**
 * The frame rate fix table, in list order after "Off". Shown time = cue time x numerator / denominator;
 * 23.976 means 24000/1001.
 */
enum class SubtitleFrameRatio(val id: String, val label: String, val numerator: Long, val denominator: Long) {
    R25_23976("r25_23976", "25 to 23.976 fps", 1001, 960),
    R23976_25("r23976_25", "23.976 to 25 fps", 960, 1001),
    R24_23976("r24_23976", "24 to 23.976 fps", 1001, 1000),
    R23976_24("r23976_24", "23.976 to 24 fps", 1000, 1001),
    R25_24("r25_24", "25 to 24 fps", 25, 24),
    R24_25("r24_25", "24 to 25 fps", 24, 25);

    /** The rate this ratio applies, in parts per million. */
    val ppm: Double get() = (numerator.toDouble() / denominator - 1.0) * 1e6

    companion object {
        fun fromId(id: String): SubtitleFrameRatio? = entries.firstOrNull { it.id == id }
    }
}
