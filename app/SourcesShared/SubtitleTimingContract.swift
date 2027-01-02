import Foundation

/// Apple mirror of the shared subtitle timing contract (scripts/tests/fixtures/subtitle-timing-contract.json):
/// every named constant, every viewer string by id, the length caps, the setting, the remote gate
/// precedence and the saved-record key layout. The Android and web apps keep the same values in their
/// own contract files; scripts/test-subtitle-timing-core.sh fails if this file drifts from the shared one.
///
/// Names match the shared contract exactly so a value can be found by name on every platform. Times in
/// milliseconds are `Int64`, times in seconds are `Double`, counts, bytes, rates and characters are `Int`.
/// Viewer copy comes only from here and never names a build, flavor, engine or player library.
enum SubtitleTimingContract {
    // MARK: - Constants (design 5.6)

    static let AUTO_TIMING_DEFAULT: Bool = true

    static let HAND_STEP_FINE_S: Double = 0.1
    static let HAND_STEP_COARSE_S: Double = 0.5
    static let HAND_GRID_S: Double = 0.1
    static let HAND_MAX_ABS_S: Double = 120

    static let ALIGN_MAX_INPUT_BYTES: Int = 1048576
    static let REFERENCE_MIN_CUES: Int = 8
    static let REFERENCE_MAX_CUES: Int = 1024
    static let REFERENCE_WINDOW_END_MS: Int64 = 1080000
    static let SCORING_WINDOW_END_MS: Int64 = 900000
    static let ALIGN_MIN_CONFIDENCE: Int = 700
    static let ALIGN_MIN_MATCHED: Int = 8
    static let ALIGN_MAX_MEDIAN_RESIDUAL_MS: Int64 = 150
    static let ALIGN_MAX_ABS_OFFSET_MS: Int64 = 120000
    static let ALIGN_MAX_ABS_RATE_PPM: Int = 50000
    static let ALIGN_MAX_WORK: Int = 40000000
    static let ALIGN_MAX_OUTPUT_CUES: Int = 12000

    /// A typed rejection is a no fit only against at least this many reference timings; also the full
    /// reference the thin-reference bar asks for.
    static let NO_FIT_MIN_REFERENCE_CUES: Int = 40
    /// Thin-reference bar: a correction larger than this either way needs a full reference.
    static let AUTO_LARGE_SHIFT_MS: Int64 = 5000
    /// Wall clock for one automatic attempt, mount to verdict.
    static let ATTEMPT_BUDGET_S: Double = 45
    /// Below this either way a correction is a plain shift.
    static let RATE_NEGLIGIBLE_PPM: Int = 150
    /// Largest per-cue deviation from the median shift for folding a correction into a hand value.
    static let FOLD_MAX_SPREAD_MS: Int64 = 50
    /// Smaller corrections are silent.
    static let NOTICE_MIN_SHIFT_MS: Int64 = 300
    static let NOTICE_SECONDS: Double = 4

    static let FALLBACK_MAX_CANDIDATES: Int = 3
    static let FALLBACK_BUDGET_S: Double = 20
    static let FALLBACK_EARLY_STOP_CONFIDENCE: Int = 850

    /// Allowance between a line starting and the viewer's pause press.
    static let LINE_REACTION_MS: Int64 = 250
    static let LINE_WINDOW_S: Double = 90
    static let TWO_TAP_MAX_GAP_S: Double = 20
    static let ANCHOR_MIN_GAP_S: Double = 300
    static let RATIO_SNAP_PPM: Int = 2000

    static let VIEWER_FILE_MAX_BYTES: Int = 8388608
    static let LINE_LIST_MAX_CUES: Int = 12000
    /// The existing parser timeline bound (7 days). A retimed cue ending past it refuses the change.
    static let CUE_TIMELINE_MAX_MS: Int64 = 604800000
    static let MEMORY_MAX_ENTRIES: Int = 600
    static let MOUNT_BASES_PER_SUBTITLE: Int = 8

    // Mirrored for parity with the other apps; not read by the Apple app.
    static let WEB_MEMORY_MAX_ENTRIES: Int = 300
    static let WEB_MAX_PER_LANGUAGE: Int = 3
    static let WEB_MAX_TRACKS: Int = 12
    static let ANDROID_MPV_RETAINED_FILES: Int = 48

    static let STATUS_MAX_CHARS: Int = 40
    static let NOTICE_MAX_CHARS: Int = 48
    static let ROW_LABEL_MAX_CHARS: Int = 24
    static let ROW_DETAIL_MAX_CHARS: Int = 32

    // MARK: - Setting, remote gate and saved records (design 5.9)

    /// Flat settings key beside its `stremiox.tracks.` siblings; synced through the existing settings blob.
    static let SETTING_NATIVE_KEY = "stremiox.tracks.autoSubtitleTiming"
    /// Remote feature gate that can only further stop the community shift.
    static let REMOTE_GATE_NAME = "subtitleSync"
    /// Device-local saved hand records: this prefix plus the profile id. Never synced.
    static let MEMORY_KEY_PREFIX = "vortx.subtitleTiming.v3."
    static let SUBTITLE_KEY_ADDON_PREFIX = "addon:"
    static let SUBTITLE_KEY_POOL_PREFIX = "pool:"
    static let SUBTITLE_KEY_FILE_PREFIX = "file:"
    static let SUBTITLE_KEY_EMBEDDED_PREFIX = "embedded:"
    /// A viewer's own file gets a non-fetchable identity on this reserved domain.
    static let VIEWER_FILE_IDENTITY_HOST_SUFFIX = ".invalid"

    /// What may run for a given setting and remote gate. The setting off stops everything automatic;
    /// the gate only ever stops the community shift; hand tools and saved hand records always work.
    struct Allowance: Equatable, Sendable {
        let referenceAttempt: Bool
        let communityShift: Bool
        let candidateCheck: Bool
        let handTools: Bool
        let savedHandRestore: Bool
    }

    static func allowance(settingOn: Bool, gateOn: Bool) -> Allowance {
        Allowance(referenceAttempt: settingOn, communityShift: settingOn && gateOn, candidateCheck: settingOn,
                  handTools: true, savedHandRestore: true)
    }

    // MARK: - Viewer copy (design 5.10)

    enum Role: String, Sendable, CaseIterable {
        case notice, status, row, stepLabel, info, badge, header, tool, setting

        /// Largest length of the filled text, in Unicode code points; nil when the role has no cap.
        var textCap: Int? {
            switch self {
            case .notice: SubtitleTimingContract.NOTICE_MAX_CHARS
            case .status, .info: SubtitleTimingContract.STATUS_MAX_CHARS
            case .row, .stepLabel: SubtitleTimingContract.ROW_LABEL_MAX_CHARS
            case .badge: SubtitleTimingContract.ROW_DETAIL_MAX_CHARS
            case .header, .tool, .setting: nil
            }
        }

        var detailCap: Int? { self == .row ? SubtitleTimingContract.ROW_DETAIL_MAX_CHARS : nil }
    }

    /// One viewer string. `{d}` is a signed delay with one decimal (`SubtitleTimingMath.delayText`),
    /// `{label}` a frame ratio label.
    struct Copy: Hashable, Sendable {
        let id: String
        let role: Role
        let text: String
        let detail: String?

        init(_ id: String, _ role: Role, _ text: String, detail: String? = nil) {
            self.id = id
            self.role = role
            self.text = text
            self.detail = detail
        }

        func filled(d: String? = nil, label: String? = nil) -> String {
            var result = text
            if let d { result = result.replacingOccurrences(of: "{d}", with: d) }
            if let label { result = result.replacingOccurrences(of: "{label}", with: label) }
            return result
        }
    }

    // Notices: non-modal, NOTICE_SECONDS, at most one per mount.
    static let N_CORRECTED = Copy("N_CORRECTED", .notice, "Subtitle timing corrected: {d} s")
    static let N_CORRECTED_RATE = Copy("N_CORRECTED_RATE", .notice, "Subtitle timing and frame rate corrected")
    static let N_COMMUNITY = Copy("N_COMMUNITY", .notice, "Community timing applied: {d} s")
    static let N_HAND = Copy("N_HAND", .notice, "Your timing: {d} s")
    static let N_RATIO = Copy("N_RATIO", .notice, "Frame rate fix applied: {label}")
    static let N_TOO_FAR = Copy("N_TOO_FAR", .notice, "More than 2 minutes out. Try another subtitle.")
    static let N_TAPS_APART = Copy("N_TAPS_APART", .notice, "Presses too far apart. Try again.")
    static let N_NO_AUTO = Copy("N_NO_AUTO", .notice, "Automatic timing is not available here")
    static let N_RESTORE_FAILED = Copy("N_RESTORE_FAILED", .notice, "Saved timing could not be restored")
    static let N_SUB_LIMIT = Copy("N_SUB_LIMIT", .notice, "No room for more subtitles in this video")
    static let N_FILE_ADDED = Copy("N_FILE_ADDED", .notice, "Subtitle file added")
    static let N_FILE_UNREADABLE = Copy("N_FILE_UNREADABLE", .notice, "Cannot read this file. Use SRT, VTT or ASS.")
    static let N_FILE_TOO_BIG = Copy("N_FILE_TOO_BIG", .notice, "Subtitle file too big (8 MB limit)")

    // Timing page status lines, drawn as status rows, never as headers.
    static let ST_ORIGINAL = Copy("ST_ORIGINAL", .status, "Original timing")
    static let ST_ORIGINAL_NOREF = Copy("ST_ORIGINAL_NOREF", .status, "No timing reference found")
    static let ST_ORIGINAL_INELIGIBLE = Copy("ST_ORIGINAL_INELIGIBLE", .status, "Auto sync unavailable for this track")
    static let ST_ORIGINAL_UNCHECKED = Copy("ST_ORIGINAL_UNCHECKED", .status, "Original timing: could not check")
    static let ST_ORIGINAL_PLAYER = Copy("ST_ORIGINAL_PLAYER", .status, "Original timing: this player can't check")
    static let ST_ORIGINAL_NOMATCH = Copy("ST_ORIGINAL_NOMATCH", .status, "Original timing: no correction found")
    static let ST_ORIGINAL_OFF = Copy("ST_ORIGINAL_OFF", .status, "Original timing: automatic timing is off")
    static let ST_RESTORE_FAILED = Copy("ST_RESTORE_FAILED", .status, "Saved timing could not be restored")
    static let ST_CHECKING = Copy("ST_CHECKING", .status, "Checking timing...")
    static let ST_IN_TIME = Copy("ST_IN_TIME", .status, "Checked: already in time")
    static let ST_CORRECTED = Copy("ST_CORRECTED", .status, "Corrected automatically: {d} s")
    static let ST_CORRECTED_RATE = Copy("ST_CORRECTED_RATE", .status, "Corrected for timing and frame rate")
    static let ST_COMMUNITY = Copy("ST_COMMUNITY", .status, "Community timing: {d} s")
    static let ST_HAND = Copy("ST_HAND", .status, "Your timing: {d} s")
    static let ST_HAND_ORIGINAL = Copy("ST_HAND_ORIGINAL", .status, "Your choice: original timing")
    static let ST_HAND_RATIO = Copy("ST_HAND_RATIO", .status, "Your timing: {d} s, {label}")
    static let ST_HAND_ON_AUTO = Copy("ST_HAND_ON_AUTO", .status, "Your timing: {d} s plus automatic")
    static let ST_FIXED = Copy("ST_FIXED", .status, "Timing is fixed for this subtitle")
    static let ST_FIXED_HINT = Copy("ST_FIXED_HINT", .status, "Pick another subtitle to adjust it")

    // Timing page rows, in order after the status line.
    static let R_BACK_AUTO = Copy("R_BACK_AUTO", .row, "Back to automatic timing")
    static let R_REMOVE_HAND = Copy("R_REMOVE_HAND", .row, "Remove my timing")
    static let R_USE_ORIGINAL = Copy("R_USE_ORIGINAL", .row, "Use original timing")
    static let R_LINE = Copy("R_LINE", .row, "Match a line I heard", detail: "Pause on a line, pick it")
    static let R_TAP = Copy("R_TAP", .row, "Sync a spoken line", detail: "Match dialogue to its subtitle")
    static let R_RATIO = Copy("R_RATIO", .row, "Frame rate fix", detail: "For subtitles that drift")
    static let R_RATIO_OFF = Copy("R_RATIO_OFF", .row, "Off")
    static let R_ADD_FILE = Copy("R_ADD_FILE", .row, "Add subtitle file")

    // Step labels keep the minus sign U+2212, which is not a dash.
    static let R_STEP_EARLIER_COARSE = Copy("R_STEP_EARLIER_COARSE", .stepLabel, "Earlier  −0.5s")
    static let R_STEP_LATER_COARSE = Copy("R_STEP_LATER_COARSE", .stepLabel, "Later  +0.5s")
    static let R_STEP_EARLIER_FINE = Copy("R_STEP_EARLIER_FINE", .stepLabel, "Earlier  −0.1s")
    static let R_STEP_LATER_FINE = Copy("R_STEP_LATER_FINE", .stepLabel, "Later  +0.1s")

    static let I_OWN_FILES_TV = Copy("I_OWN_FILES_TV", .info, "Own files: use a phone, computer or web")
    static let B_FITS = Copy("B_FITS", .badge, "Fits this video")
    static let H_TIMING = Copy("H_TIMING", .header, "Timing")

    // Line tool and ear tool.
    static let T_LINE_TITLE = Copy("T_LINE_TITLE", .tool, "Which line did you just hear?")
    static let T_LINE_PROMPT = Copy("T_LINE_PROMPT", .tool, "Pause right as a line starts")
    static let T_LINE_PAUSE = Copy("T_LINE_PAUSE", .tool, "Pause")
    static let T_LINE_SEARCH = Copy("T_LINE_SEARCH", .tool, "Search lines")
    static let T_LINE_SEARCH_CLEAR = Copy("T_LINE_SEARCH_CLEAR", .tool, "Clear search")
    static let T_LINE_NO_MATCH = Copy("T_LINE_NO_MATCH", .tool, "No lines match your search")
    static let T_EAR_HEAR = Copy("T_EAR_HEAR", .tool, "I hear the line")
    static let T_EAR_SEE = Copy("T_EAR_SEE", .tool, "I see the words")
    static let T_EAR_PROMPT_TOUCH = Copy("T_EAR_PROMPT_TOUCH", .tool, "Tap each button once for the same line.")
    static let T_EAR_PLAY = Copy("T_EAR_PLAY", .tool, "Play")
    static let T_EAR_PROMPT_PAUSED = Copy("T_EAR_PROMPT_PAUSED", .tool, "Play the video to sync a spoken line.")
    static let T_EAR_PROMPT_HEAR = Copy("T_EAR_PROMPT_HEAR", .tool, "Tap when you hear the same line.")
    static let T_EAR_PROMPT_SEE = Copy("T_EAR_PROMPT_SEE", .tool, "Tap when you see its words.")
    static let T_EAR_MARK = Copy("T_EAR_MARK", .tool, "First press")
    static let T_EAR_MARK_AGAIN = Copy("T_EAR_MARK_AGAIN", .tool, "Second press")
    static let T_EAR_PROMPT_REMOTE = Copy("T_EAR_PROMPT_REMOTE", .tool, "Press when you hear a line or see its words.")
    static let T_EAR_PROMPT_AGAIN = Copy("T_EAR_PROMPT_AGAIN", .tool, "Press again when the other happens.")
    static let T_EAR_QUESTION = Copy("T_EAR_QUESTION", .tool, "Which came first?")
    static let T_EAR_SOUND = Copy("T_EAR_SOUND", .tool, "Dialogue")
    static let T_EAR_SUBTITLE = Copy("T_EAR_SUBTITLE", .tool, "Subtitle")

    // Setting.
    static let S_NAME = Copy("S_NAME", .setting, "Automatic subtitle timing")
    static let S_DESCRIPTION = Copy("S_DESCRIPTION", .setting,
        "Lines up add-on, community and your own subtitles with the video when VortX can. Timing you set yourself is always kept.")
    static let S_WEB_EXTRA = Copy("S_WEB_EXTRA", .setting,
        "Not available in the web player yet. Use Timing in the subtitle menu.")

    /// Every viewer string, for the contract runner and for lookups by id.
    static let allCopy: [Copy] = [
        N_CORRECTED, N_CORRECTED_RATE, N_COMMUNITY, N_HAND, N_RATIO, N_TOO_FAR, N_TAPS_APART, N_NO_AUTO,
        N_RESTORE_FAILED, N_SUB_LIMIT, N_FILE_ADDED, N_FILE_UNREADABLE, N_FILE_TOO_BIG,
        ST_ORIGINAL, ST_ORIGINAL_NOREF, ST_ORIGINAL_INELIGIBLE, ST_ORIGINAL_UNCHECKED,
        ST_ORIGINAL_PLAYER, ST_ORIGINAL_NOMATCH,
        ST_ORIGINAL_OFF, ST_RESTORE_FAILED, ST_CHECKING, ST_IN_TIME, ST_CORRECTED, ST_CORRECTED_RATE,
        ST_COMMUNITY, ST_HAND, ST_HAND_ORIGINAL, ST_HAND_RATIO, ST_HAND_ON_AUTO, ST_FIXED, ST_FIXED_HINT,
        R_BACK_AUTO, R_REMOVE_HAND, R_USE_ORIGINAL, R_LINE, R_TAP, R_RATIO, R_RATIO_OFF, R_ADD_FILE,
        R_STEP_EARLIER_COARSE, R_STEP_LATER_COARSE, R_STEP_EARLIER_FINE, R_STEP_LATER_FINE,
        I_OWN_FILES_TV, B_FITS, H_TIMING,
        T_LINE_TITLE, T_LINE_PROMPT, T_LINE_PAUSE, T_LINE_SEARCH, T_LINE_SEARCH_CLEAR, T_LINE_NO_MATCH,
        T_EAR_HEAR, T_EAR_SEE, T_EAR_PROMPT_TOUCH, T_EAR_PLAY, T_EAR_PROMPT_PAUSED,
        T_EAR_PROMPT_HEAR, T_EAR_PROMPT_SEE, T_EAR_MARK, T_EAR_MARK_AGAIN,
        T_EAR_PROMPT_REMOTE, T_EAR_PROMPT_AGAIN, T_EAR_QUESTION, T_EAR_SOUND, T_EAR_SUBTITLE,
        S_NAME, S_DESCRIPTION, S_WEB_EXTRA,
    ]
}

/// The six frame rate ratios, in the order the Frame rate fix list offers them after Off.
/// Shown time = cue time x numerator / denominator; 23.976 means 24000/1001.
enum SubtitleFrameRatio: String, CaseIterable, Sendable {
    case r25_23976
    case r23976_25
    case r24_23976
    case r23976_24
    case r25_24
    case r24_25

    var numerator: Int64 {
        switch self {
        case .r25_23976: 1001
        case .r23976_25: 960
        case .r24_23976: 1001
        case .r23976_24: 1000
        case .r25_24: 25
        case .r24_25: 24
        }
    }

    var denominator: Int64 {
        switch self {
        case .r25_23976: 960
        case .r23976_25: 1001
        case .r24_23976: 1000
        case .r23976_24: 1001
        case .r25_24: 24
        case .r24_25: 25
        }
    }

    var label: String {
        switch self {
        case .r25_23976: "25 to 23.976 fps"
        case .r23976_25: "23.976 to 25 fps"
        case .r24_23976: "24 to 23.976 fps"
        case .r23976_24: "23.976 to 24 fps"
        case .r25_24: "25 to 24 fps"
        case .r24_25: "24 to 25 fps"
        }
    }

    /// The rate this ratio applies, in parts per million.
    var ratePpm: Double { (Double(numerator) / Double(denominator) - 1) * 1e6 }
}
