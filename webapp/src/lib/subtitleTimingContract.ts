// Web copy of the shared subtitle timing contract (scripts/tests/fixtures/subtitle-timing-contract.json):
// the named constants, the frame rate table, the viewer copy by id, the web setting field and the saved
// timing keys. subtitleCues.test.mjs compares every value here with the fixture, and the Apple and Android
// apps carry the same values, so a change belongs in the fixture first. Every app keeps every constant,
// including ones only another app uses, so the three copies stay comparable line by line.
//
// Copy keeps the contract placeholders as written: {d} is a signed delay with one decimal ("+1.5", "-0.3",
// "+0.0"), {label} is a frame ratio label. No imports and no DOM, so Node tests import it directly.

// ---- Constants (design 5.6) -------------------------------------------------------------------------

export const AUTO_TIMING_DEFAULT = true;
export const HAND_STEP_FINE_S = 0.1;
export const HAND_STEP_COARSE_S = 0.5;
export const HAND_GRID_S = 0.1;
export const HAND_MAX_ABS_S = 120;
export const ALIGN_MAX_INPUT_BYTES = 1_048_576;
export const REFERENCE_MIN_CUES = 8;
export const REFERENCE_MAX_CUES = 1024;
export const REFERENCE_WINDOW_END_MS = 1_080_000;
export const SCORING_WINDOW_END_MS = 900_000;
export const ALIGN_MIN_CONFIDENCE = 700;
export const ALIGN_MIN_MATCHED = 8;
export const ALIGN_MAX_MEDIAN_RESIDUAL_MS = 150;
export const ALIGN_MAX_ABS_OFFSET_MS = 120_000;
export const ALIGN_MAX_ABS_RATE_PPM = 50_000;
export const ALIGN_MAX_WORK = 40_000_000;
export const ALIGN_MAX_OUTPUT_CUES = 12_000;
export const NO_FIT_MIN_REFERENCE_CUES = 40;
export const AUTO_LARGE_SHIFT_MS = 5_000;
export const ATTEMPT_BUDGET_S = 45;
export const RATE_NEGLIGIBLE_PPM = 150;
export const FOLD_MAX_SPREAD_MS = 50;
export const NOTICE_MIN_SHIFT_MS = 300;
export const NOTICE_SECONDS = 4;
export const FALLBACK_MAX_CANDIDATES = 3;
export const FALLBACK_BUDGET_S = 20;
export const FALLBACK_EARLY_STOP_CONFIDENCE = 850;
export const LINE_REACTION_MS = 250;
export const LINE_WINDOW_S = 90;
export const TWO_TAP_MAX_GAP_S = 20;
export const ANCHOR_MIN_GAP_S = 300;
export const RATIO_SNAP_PPM = 2_000;
/** Largest own or fetched subtitle file, in bytes. */
export const VIEWER_FILE_MAX_BYTES = 8_388_608;
/** Most cues kept from one subtitle file. */
export const LINE_LIST_MAX_CUES = 12_000;
/** A retimed cue ending past this (7 days) refuses the frame rate choice on every app. */
export const CUE_TIMELINE_MAX_MS = 604_800_000;
export const MEMORY_MAX_ENTRIES = 600;
/** Saved hand records per profile on the web app. */
export const WEB_MEMORY_MAX_ENTRIES = 300;
/** Add-on subtitle files kept per language on the web app. */
export const WEB_MAX_PER_LANGUAGE = 3;
/** Add-on subtitle files kept in total on the web app. */
export const WEB_MAX_TRACKS = 12;
export const MOUNT_BASES_PER_SUBTITLE = 8;
export const ANDROID_MPV_RETAINED_FILES = 48;
export const STATUS_MAX_CHARS = 40;
export const NOTICE_MAX_CHARS = 48;
export const ROW_LABEL_MAX_CHARS = 24;
export const ROW_DETAIL_MAX_CHARS = 32;

// ---- Frame rate fix table -----------------------------------------------------------------------------

export type FrameRatioId = "r25_23976" | "r23976_25" | "r24_23976" | "r23976_24" | "r25_24" | "r24_25";

/** Shown time = cue time x numerator / denominator. 23.976 means 24000/1001. */
export interface FrameRatio {
  readonly id: FrameRatioId;
  readonly label: string;
  readonly numerator: number;
  readonly denominator: number;
}

/** The frame rate fix list, in order after "Off". */
export const FRAME_RATIOS: readonly FrameRatio[] = Object.freeze([
  Object.freeze({ id: "r25_23976", label: "25 to 23.976 fps", numerator: 1001, denominator: 960 }),
  Object.freeze({ id: "r23976_25", label: "23.976 to 25 fps", numerator: 960, denominator: 1001 }),
  Object.freeze({ id: "r24_23976", label: "24 to 23.976 fps", numerator: 1001, denominator: 1000 }),
  Object.freeze({ id: "r23976_24", label: "23.976 to 24 fps", numerator: 1000, denominator: 1001 }),
  Object.freeze({ id: "r25_24", label: "25 to 24 fps", numerator: 25, denominator: 24 }),
  Object.freeze({ id: "r24_25", label: "24 to 25 fps", numerator: 24, denominator: 25 }),
] satisfies FrameRatio[]);

/** The table ratio with this id, or null (a saved record or a menu value is untrusted). */
export function frameRatioById(id: string): FrameRatio | null {
  return FRAME_RATIOS.find((ratio) => ratio.id === id) ?? null;
}

// ---- Viewer copy (design 5.10), by contract id ----------------------------------------------------------

export const TIMING_COPY = Object.freeze({
  // Notices: non-modal, NOTICE_SECONDS, at most one per mount.
  N_CORRECTED: "Subtitle timing corrected: {d} s",
  N_CORRECTED_RATE: "Subtitle timing and frame rate corrected",
  N_COMMUNITY: "Community timing applied: {d} s",
  N_HAND: "Your timing: {d} s",
  N_RATIO: "Frame rate fix applied: {label}",
  N_TOO_FAR: "More than 2 minutes out. Try another subtitle.",
  N_TAPS_APART: "Presses too far apart. Try again.",
  N_NO_AUTO: "Automatic timing is not available here",
  N_RESTORE_FAILED: "Saved timing could not be restored",
  N_SUB_LIMIT: "No room for more subtitles in this video",
  N_FILE_ADDED: "Subtitle file added",
  N_FILE_UNREADABLE: "Cannot read this file. Use SRT, VTT or ASS.",
  N_FILE_TOO_BIG: "Subtitle file too big (8 MB limit)",
  // Timing page status lines.
  ST_ORIGINAL: "Original timing",
  ST_ORIGINAL_NOREF: "No timing reference found",
  ST_ORIGINAL_INELIGIBLE: "Auto sync unavailable for this track",
  ST_ORIGINAL_UNCHECKED: "Original timing: could not check",
  ST_ORIGINAL_PLAYER: "Original timing: this player can't check",
  ST_ORIGINAL_NOMATCH: "Original timing: no correction found",
  ST_ORIGINAL_OFF: "Original timing: automatic timing is off",
  ST_RESTORE_FAILED: "Saved timing could not be restored",
  ST_CHECKING: "Checking timing...",
  ST_IN_TIME: "Checked: already in time",
  ST_CORRECTED: "Corrected automatically: {d} s",
  ST_CORRECTED_RATE: "Corrected for timing and frame rate",
  ST_COMMUNITY: "Community timing: {d} s",
  ST_HAND: "Your timing: {d} s",
  ST_HAND_ORIGINAL: "Your choice: original timing",
  ST_HAND_RATIO: "Your timing: {d} s, {label}",
  ST_HAND_ON_AUTO: "Your timing: {d} s plus automatic",
  ST_FIXED: "Timing is fixed for this subtitle",
  ST_FIXED_HINT: "Pick another subtitle to adjust it",
  // Timing page rows. The earlier step labels use the minus sign U+2212, never a hyphen or a dash.
  R_BACK_AUTO: "Back to automatic timing",
  R_REMOVE_HAND: "Remove my timing",
  R_USE_ORIGINAL: "Use original timing",
  R_LINE: "Match a line I heard",
  R_TAP: "Sync a spoken line",
  R_RATIO: "Frame rate fix",
  R_RATIO_OFF: "Off",
  R_ADD_FILE: "Add subtitle file",
  R_STEP_EARLIER_COARSE: "Earlier  −0.5s",
  R_STEP_LATER_COARSE: "Later  +0.5s",
  R_STEP_EARLIER_FINE: "Earlier  −0.1s",
  R_STEP_LATER_FINE: "Later  +0.1s",
  // List, header, tools and setting.
  I_OWN_FILES_TV: "Own files: use a phone, computer or web",
  B_FITS: "Fits this video",
  H_TIMING: "Timing",
  T_LINE_TITLE: "Which line did you just hear?",
  T_LINE_PROMPT: "Pause right as a line starts",
  T_LINE_PAUSE: "Pause",
  T_LINE_SEARCH: "Search lines",
  T_LINE_SEARCH_CLEAR: "Clear search",
  T_LINE_NO_MATCH: "No lines match your search",
  T_EAR_HEAR: "I hear the line",
  T_EAR_SEE: "I see the words",
  T_EAR_PROMPT_TOUCH: "Tap each button once for the same line.",
  T_EAR_PLAY: "Play",
  T_EAR_PROMPT_PAUSED: "Play the video to sync a spoken line.",
  T_EAR_PROMPT_HEAR: "Tap when you hear the same line.",
  T_EAR_PROMPT_SEE: "Tap when you see its words.",
  T_EAR_MARK: "First press",
  T_EAR_MARK_AGAIN: "Second press",
  T_EAR_PROMPT_REMOTE: "Press when you hear a line or see its words.",
  T_EAR_PROMPT_AGAIN: "Press again when the other happens.",
  T_EAR_QUESTION: "Which came first?",
  T_EAR_SOUND: "Dialogue",
  T_EAR_SUBTITLE: "Subtitle",
  S_NAME: "Automatic subtitle timing",
  S_DESCRIPTION: "Lines up add-on, community and your own subtitles with the video when VortX can. Timing you set yourself is always kept.",
  S_WEB_EXTRA: "Not available in the web player yet. Use Timing in the subtitle menu.",
} as const);

export type TimingCopyId = keyof typeof TIMING_COPY;

/** The second line of the Timing rows that carry one. */
export const TIMING_COPY_DETAIL = Object.freeze({
  R_LINE: "Pause on a line, pick it",
  R_TAP: "Match dialogue to its subtitle",
  R_RATIO: "For subtitles that drift",
} as const satisfies Partial<Record<TimingCopyId, string>>);

// ---- Setting and saved timing -------------------------------------------------------------------------

/** The device-local web setting field (not account synced in this wave). Default AUTO_TIMING_DEFAULT. */
export const AUTO_TIMING_SETTING_FIELD = "subtitleAutoTiming";
/** Profile-scoped localStorage key of the saved hand timing records. */
export const SUBTITLE_TIMING_STORE_KEY = "vortx.web.subtitleTiming.v1";
/** Subtitle key prefixes: add-on file URL hash, community id, own file bytes hash, embedded track. */
export const SUBTITLE_KEY_PREFIXES = Object.freeze({
  addon: "addon:",
  pool: "pool:",
  file: "file:",
  embedded: "embedded:",
} as const);
