import Foundation

// Executable contract for the subtitle timing constants, viewer copy and pure timing math (design
// sections 5.6 and 5.10, task A1). The shared vectors file is read from the first argument and the
// contract file it names beside it, so the Apple values cannot drift from the Android and web ones.
// Pure Foundation: no player, network, saved data or engine. Run by scripts/test-subtitle-timing-core.sh.

private typealias C = SubtitleTimingContract

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL  \(name)")
    }
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (\(failures - before) failed checks)")
}

// MARK: - Fixture shapes

private struct FixtureCue: Decodable {
    let startMs: Int64
    let endMs: Int64
    let text: String
    var timed: SubtitleTimedCue { SubtitleTimedCue(startMs: startMs, endMs: endMs, text: text) }
}

private struct ToolExpectation: Decodable {
    let handSeconds: Double?
    let refused: String?
}

private struct FormatDelayVector: Decodable { let id: String; let ms: Int64; let tenths: Int64; let text: String }
private struct LineAnchorVector: Decodable {
    let id: String; let pausedAtMs: Int64; let cueShownStartMs: Int64; let currentHandSeconds: Double
    let expected: ToolExpectation
}
private struct EarVector: Decodable {
    let id: String; let heardAtMs: Int64; let seenAtMs: Int64; let currentHandSeconds: Double
    let expected: ToolExpectation
}
private struct AnchorFixture: Decodable {
    let videoMs: Int64; let cueMs: Int64
    var anchor: SubtitleAnchor { SubtitleAnchor(videoMs: videoMs, cueMs: cueMs) }
}
private struct RatioVector: Decodable { let id: String; let first: AnchorFixture; let second: AnchorFixture; let expected: String? }
private struct RetimeVector: Decodable { let id: String; let ratio: String; let cues: [FixtureCue]; let expected: [FixtureCue]? }
private struct SrtVector: Decodable { let id: String; let cues: [FixtureCue]; let expected: String? }
private struct ObservedExpectation: Decodable {
    let shiftMs: Int64?; let ratePpm: Int32?; let spreadMs: Int64?; let foldable: Bool; let confidence: UInt16
}
private struct ObservedVector: Decodable {
    let id: String; let sent: [FixtureCue]; let returned: [FixtureCue]; let confidence: UInt16
    let expected: ObservedExpectation
}

private struct VectorsFile: Decodable {
    let schema: String
    let version: Int
    let contract: String
    let formatDelay: [FormatDelayVector]
    let lineAnchorHand: [LineAnchorVector]
    let earHand: [EarVector]
    let ratio: [RatioVector]
    let retime: [RetimeVector]
    let srt: [SrtVector]
    let observedCorrection: [ObservedVector]
}

private enum ConstantValue: Decodable, Equatable {
    case flag(Bool)
    case number(Double)

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) {
            self = .flag(flag)
        } else {
            self = .number(try container.decode(Double.self))
        }
    }
}

private struct ConstantEntry: Decodable { let value: ConstantValue }
private struct RatioEntry: Decodable { let id: String; let label: String; let numerator: Int64; let denominator: Int64 }
private struct CopyEntry: Decodable { let role: String; let text: String; let detail: String? }
private struct DashRule: Decodable { let banned: [String]; let allowedMinusSign: String; let allowedOnlyInRoles: [String] }
private struct SettingEntry: Decodable { let nativeKey: String; let `default`: Bool }
private struct Allowance: Decodable, Equatable {
    let referenceAttempt: Bool; let communityShift: Bool; let candidateCheck: Bool
    let handTools: Bool; let savedHandRestore: Bool
}
private struct PrecedenceRow: Decodable { let settingOn: Bool; let gateOn: Bool; let allows: Allowance }
private struct RemoteGate: Decodable { let name: String; let precedence: [PrecedenceRow] }
private struct PersistenceEntry: Decodable {
    let nativeKeyPrefix: String
    let subtitleKeyPrefixes: [String: String]
    let viewerFileIdentityHostSuffix: String
}

private struct ContractFile: Decodable {
    let schema: String
    let version: Int
    let constants: [String: ConstantEntry]
    let frameRatios: [RatioEntry]
    let copy: [String: CopyEntry]
    let fill: [String: String]
    let dashRule: DashRule
    let setting: SettingEntry
    let remoteGate: RemoteGate
    let persistence: PersistenceEntry
}

// MARK: - Helpers

private func codePoints(_ text: String) -> Int { text.unicodeScalars.count }

private func scalar(_ code: UInt32) -> Character { Character(Unicode.Scalar(code)!) }

private let longDashes: Set<Character> = [scalar(0x2012), scalar(0x2013), scalar(0x2014), scalar(0x2015)]
private let minusSign = scalar(0x2212)

private func returnedCues(_ cues: [FixtureCue]) -> [SubtitleReferenceNativeQuery.RetimedCue]? {
    var out: [SubtitleReferenceNativeQuery.RetimedCue] = []
    for cue in cues {
        guard let start = UInt64(exactly: cue.startMs), let end = UInt64(exactly: cue.endMs) else { return nil }
        out.append(SubtitleReferenceNativeQuery.RetimedCue(startMs: start, endMs: end, text: cue.text))
    }
    return out
}

private func nearly(_ actual: Double?, _ expected: Double) -> Bool {
    guard let actual else { return false }
    return abs(actual - expected) <= 1e-6
}

// Vector groups replayed here, and the groups later tasks of the lane replay. A group nobody claims
// fails, so a new kind of vector cannot be skipped by every platform at once.
private let handledGroups: Set<String> = [
    "formatDelay", "lineAnchorHand", "earHand", "ratio", "retime", "srt", "observedCorrection",
    "mountLedger", "timingPage", "transitions", // replayed by SubtitleTimingStateTests (A2)
    "lineTool", "earTool", "lineWindow", "lineSearchKey", "lineSearch", // replayed by SubtitleTimingToolsTests (A7)
]
private let laterGroups: Set<String> = []

@main enum SubtitleTimingMathTests {
    @MainActor static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else {
            print("usage: SubtitleTimingMathTests <subtitle-timing-vectors.json>")
            exit(2)
        }
        let vectorsURL = URL(fileURLWithPath: arguments[1])
        let vectorsData = try Data(contentsOf: vectorsURL)
        let vectors = try JSONDecoder().decode(VectorsFile.self, from: vectorsData)
        let contractURL = vectorsURL.deletingLastPathComponent().appendingPathComponent(vectors.contract)
        let contract = try JSONDecoder().decode(ContractFile.self, from: Data(contentsOf: contractURL))

        group("fixture schemas and vector group ownership") {
            check("vectors schema", vectors.schema == "vortx.subtitle-timing.vectors" && vectors.version == 1)
            check("contract schema", contract.schema == "vortx.subtitle-timing.contract" && contract.version == 1)
            let top = (try? JSONSerialization.jsonObject(with: vectorsData)) as? [String: Any] ?? [:]
            let groups = Set(top.compactMap { key, value -> String? in
                guard let list = value as? [[String: Any]], list.first?["id"] != nil else { return nil }
                return key
            })
            check("every vector group is claimed: \(groups.sorted())", groups == handledGroups.union(laterGroups))
        }

        group("constants mirror the shared contract") { checkConstants(contract) }
        group("frame rate ratios mirror the shared contract") { checkRatios(contract) }
        group("viewer copy mirrors the shared contract") { checkCopy(contract) }
        group("filled copy stays within the length caps") { checkCaps(contract) }
        group("dash rule holds in the copy and the sources") { checkDashes(contract) }
        group("setting, remote gate and persistence mirror the shared contract") { checkSettingGateAndKeys(contract) }

        group("delay formatting vectors") {
            for vector in vectors.formatDelay {
                check("\(vector.id) tenths", SubtitleTimingMath.tenths(fromMs: vector.ms) == vector.tenths)
                check("\(vector.id) text", SubtitleTimingMath.delayText(tenths: vector.tenths) == vector.text)
            }
            check("seconds round half up", SubtitleTimingMath.tenths(fromSeconds: -0.15) == -1
                && SubtitleTimingMath.tenths(fromSeconds: 2) == 20 && SubtitleTimingMath.tenths(fromSeconds: -2.2) == -22)
            check("non-finite seconds have no tenths", SubtitleTimingMath.tenths(fromSeconds: .nan) == nil
                && SubtitleTimingMath.tenths(fromSeconds: .infinity) == nil
                && SubtitleTimingMath.tenths(fromSeconds: 1e300) == nil)
            check("extreme tenths format without trapping",
                  SubtitleTimingMath.delayText(tenths: Int64.min).hasPrefix("-")
                  && SubtitleTimingMath.tenths(fromMs: Int64.min) < 0 && SubtitleTimingMath.tenths(fromMs: Int64.max) > 0)
        }

        group("line tool anchor vectors") {
            for vector in vectors.lineAnchorHand {
                let actual = SubtitleTimingMath.lineAnchorHand(pausedAtMs: vector.pausedAtMs,
                    cueShownStartMs: vector.cueShownStartMs, currentHandSeconds: vector.currentHandSeconds)
                if let expected = vector.expected.handSeconds {
                    check(vector.id, nearly(actual, expected))
                } else {
                    check("\(vector.id) refused as \(vector.expected.refused ?? "?")",
                          actual == nil && vector.expected.refused == "N_TOO_FAR")
                }
            }
            check("overflowing anchor is refused", SubtitleTimingMath.lineAnchorHand(pausedAtMs: Int64.min,
                cueShownStartMs: Int64.max, currentHandSeconds: 0) == nil)
            check("non-finite current hand is refused", SubtitleTimingMath.lineAnchorHand(pausedAtMs: 1000,
                cueShownStartMs: 1000, currentHandSeconds: .nan) == nil)
        }

        group("ear tool vectors") {
            for vector in vectors.earHand {
                let apart = SubtitleTimingMath.earTapsTooFarApart(heardAtMs: vector.heardAtMs, seenAtMs: vector.seenAtMs)
                let actual = SubtitleTimingMath.earHand(heardAtMs: vector.heardAtMs, seenAtMs: vector.seenAtMs,
                    currentHandSeconds: vector.currentHandSeconds)
                switch (vector.expected.handSeconds, vector.expected.refused) {
                case let (expected?, _):
                    check(vector.id, !apart && nearly(actual, expected))
                case (nil, "N_TAPS_APART"):
                    check("\(vector.id) refused as presses too far apart", apart && actual == nil)
                case (nil, "N_TOO_FAR"):
                    check("\(vector.id) refused as too far out", !apart && actual == nil)
                default:
                    check("\(vector.id) has a known expectation", false)
                }
            }
            check("overflowing gap is refused", SubtitleTimingMath.earTapsTooFarApart(heardAtMs: Int64.max,
                seenAtMs: Int64.min) && SubtitleTimingMath.earHand(heardAtMs: Int64.max, seenAtMs: Int64.min,
                currentHandSeconds: 0) == nil)
        }

        group("two-anchor frame rate vectors") {
            for vector in vectors.ratio {
                let actual = SubtitleTimingMath.ratio(firstAnchor: vector.first.anchor, secondAnchor: vector.second.anchor)
                check("\(vector.id) gives \(vector.expected ?? "no ratio")", actual?.rawValue == vector.expected)
            }
            check("negative anchors give no ratio", SubtitleTimingMath.ratio(
                firstAnchor: SubtitleAnchor(videoMs: -1, cueMs: 0),
                secondAnchor: SubtitleAnchor(videoMs: 400_000, cueMs: 383_616)) == nil)
            check("extreme anchors give no ratio without trapping", SubtitleTimingMath.ratio(
                firstAnchor: SubtitleAnchor(videoMs: Int64.min, cueMs: Int64.min),
                secondAnchor: SubtitleAnchor(videoMs: Int64.max, cueMs: Int64.max)) == nil)
        }

        group("cue retiming vectors") {
            for vector in vectors.retime {
                guard let ratio = SubtitleFrameRatio(rawValue: vector.ratio) else {
                    check("\(vector.id) names a known ratio", false)
                    continue
                }
                let actual = SubtitleTimingMath.retimed(vector.cues.map(\.timed), by: ratio)
                check(vector.id, actual == vector.expected?.map(\.timed))
            }
            check("overflowing cue is refused", SubtitleTimingMath.retimed(
                [SubtitleTimedCue(startMs: Int64.max - 1, endMs: Int64.max, text: "x")], by: .r25_23976) == nil)
            check("negative cue is refused", SubtitleTimingMath.retimed(
                [SubtitleTimedCue(startMs: -1, endMs: 10, text: "x")], by: .r24_25) == nil)
        }

        group("SRT output vectors") {
            for vector in vectors.srt {
                let actual = SubtitleTimingMath.srt(vector.cues.map(\.timed))
                check(vector.id, actual == vector.expected.map { Data($0.utf8) })
            }
            check("negative start is refused", SubtitleTimingMath.srt(
                [SubtitleTimedCue(startMs: -1, endMs: 10, text: "x")]) == nil)
        }

        group("observed correction vectors") {
            for vector in vectors.observedCorrection {
                guard let returned = returnedCues(vector.returned) else {
                    check("\(vector.id) has unsigned returned times", false)
                    continue
                }
                let actual = SubtitleTimingMath.observedCorrection(sent: vector.sent.map(\.timed), returned: returned,
                    confidence: vector.confidence)
                let expected = vector.expected
                check("\(vector.id) foldable", actual.foldable == expected.foldable)
                check("\(vector.id) confidence", actual.confidence == expected.confidence)
                if let shift = expected.shiftMs { check("\(vector.id) shift", actual.shiftMs == shift) }
                if let rate = expected.ratePpm { check("\(vector.id) rate", actual.ratePpm == rate) }
                if let spread = expected.spreadMs { check("\(vector.id) spread", actual.spreadMs == spread) }
            }
            checkObservedEdges()
        }

        let state = try SubtitleTimingStateTests.run(vectorsData: vectorsData, contractData: Data(contentsOf: contractURL))
        checks += state.checks
        failures += state.failures

        let tools = try SubtitleTimingToolsTests.run(vectorsData: vectorsData)
        checks += tools.checks
        failures += tools.failures

        // The runner works from the repository root, which the saved timing tests read sources from.
        let memory = try SubtitleTimingMemoryTests.run(contractData: Data(contentsOf: contractURL),
            repositoryRoot: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
        checks += memory.checks
        failures += memory.failures

        print("\(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - Contract mirror

    @MainActor private static func checkConstants(_ contract: ContractFile) {
        // One row per contract name. A constant missing on the Swift side fails to compile; a name
        // missing here or in the shared contract fails the set comparison below.
        let numbers: [String: Double] = [
            "HAND_STEP_FINE_S": C.HAND_STEP_FINE_S,
            "HAND_STEP_COARSE_S": C.HAND_STEP_COARSE_S,
            "HAND_GRID_S": C.HAND_GRID_S,
            "HAND_MAX_ABS_S": C.HAND_MAX_ABS_S,
            "ALIGN_MAX_INPUT_BYTES": Double(C.ALIGN_MAX_INPUT_BYTES),
            "REFERENCE_MIN_CUES": Double(C.REFERENCE_MIN_CUES),
            "REFERENCE_MAX_CUES": Double(C.REFERENCE_MAX_CUES),
            "REFERENCE_WINDOW_END_MS": Double(C.REFERENCE_WINDOW_END_MS),
            "SCORING_WINDOW_END_MS": Double(C.SCORING_WINDOW_END_MS),
            "ALIGN_MIN_CONFIDENCE": Double(C.ALIGN_MIN_CONFIDENCE),
            "ALIGN_MIN_MATCHED": Double(C.ALIGN_MIN_MATCHED),
            "ALIGN_MAX_MEDIAN_RESIDUAL_MS": Double(C.ALIGN_MAX_MEDIAN_RESIDUAL_MS),
            "ALIGN_MAX_ABS_OFFSET_MS": Double(C.ALIGN_MAX_ABS_OFFSET_MS),
            "ALIGN_MAX_ABS_RATE_PPM": Double(C.ALIGN_MAX_ABS_RATE_PPM),
            "ALIGN_MAX_WORK": Double(C.ALIGN_MAX_WORK),
            "ALIGN_MAX_OUTPUT_CUES": Double(C.ALIGN_MAX_OUTPUT_CUES),
            "NO_FIT_MIN_REFERENCE_CUES": Double(C.NO_FIT_MIN_REFERENCE_CUES),
            "AUTO_LARGE_SHIFT_MS": Double(C.AUTO_LARGE_SHIFT_MS),
            "ATTEMPT_BUDGET_S": C.ATTEMPT_BUDGET_S,
            "RATE_NEGLIGIBLE_PPM": Double(C.RATE_NEGLIGIBLE_PPM),
            "FOLD_MAX_SPREAD_MS": Double(C.FOLD_MAX_SPREAD_MS),
            "NOTICE_MIN_SHIFT_MS": Double(C.NOTICE_MIN_SHIFT_MS),
            "NOTICE_SECONDS": C.NOTICE_SECONDS,
            "FALLBACK_MAX_CANDIDATES": Double(C.FALLBACK_MAX_CANDIDATES),
            "FALLBACK_BUDGET_S": C.FALLBACK_BUDGET_S,
            "FALLBACK_EARLY_STOP_CONFIDENCE": Double(C.FALLBACK_EARLY_STOP_CONFIDENCE),
            "LINE_REACTION_MS": Double(C.LINE_REACTION_MS),
            "LINE_WINDOW_S": C.LINE_WINDOW_S,
            "TWO_TAP_MAX_GAP_S": C.TWO_TAP_MAX_GAP_S,
            "ANCHOR_MIN_GAP_S": C.ANCHOR_MIN_GAP_S,
            "RATIO_SNAP_PPM": Double(C.RATIO_SNAP_PPM),
            "VIEWER_FILE_MAX_BYTES": Double(C.VIEWER_FILE_MAX_BYTES),
            "LINE_LIST_MAX_CUES": Double(C.LINE_LIST_MAX_CUES),
            "CUE_TIMELINE_MAX_MS": Double(C.CUE_TIMELINE_MAX_MS),
            "MEMORY_MAX_ENTRIES": Double(C.MEMORY_MAX_ENTRIES),
            "WEB_MEMORY_MAX_ENTRIES": Double(C.WEB_MEMORY_MAX_ENTRIES),
            "WEB_MAX_PER_LANGUAGE": Double(C.WEB_MAX_PER_LANGUAGE),
            "WEB_MAX_TRACKS": Double(C.WEB_MAX_TRACKS),
            "MOUNT_BASES_PER_SUBTITLE": Double(C.MOUNT_BASES_PER_SUBTITLE),
            "ANDROID_MPV_RETAINED_FILES": Double(C.ANDROID_MPV_RETAINED_FILES),
            "STATUS_MAX_CHARS": Double(C.STATUS_MAX_CHARS),
            "NOTICE_MAX_CHARS": Double(C.NOTICE_MAX_CHARS),
            "ROW_LABEL_MAX_CHARS": Double(C.ROW_LABEL_MAX_CHARS),
            "ROW_DETAIL_MAX_CHARS": Double(C.ROW_DETAIL_MAX_CHARS),
        ]
        let flags: [String: Bool] = ["AUTO_TIMING_DEFAULT": C.AUTO_TIMING_DEFAULT]
        let swiftNames = Set(numbers.keys).union(flags.keys)
        let sharedNames = Set(contract.constants.keys)
        check("same constant names (missing here: \(sharedNames.subtracting(swiftNames).sorted()), "
              + "extra here: \(swiftNames.subtracting(sharedNames).sorted()))", swiftNames == sharedNames)
        for (name, entry) in contract.constants {
            if let flag = flags[name] {
                check("\(name) value", entry.value == .flag(flag))
            } else if let number = numbers[name] {
                check("\(name) value", entry.value == .number(number))
            }
        }
    }

    @MainActor private static func checkRatios(_ contract: ContractFile) {
        let swift = SubtitleFrameRatio.allCases
        check("same ratios in the same order", swift.map(\.rawValue) == contract.frameRatios.map(\.id))
        for (ratio, entry) in zip(swift, contract.frameRatios) {
            check("\(entry.id) label", ratio.label == entry.label)
            check("\(entry.id) value", ratio.numerator == entry.numerator && ratio.denominator == entry.denominator)
        }
    }

    @MainActor private static func checkCopy(_ contract: ContractFile) {
        let ids = C.allCopy.map(\.id)
        check("copy ids are unique", Set(ids).count == ids.count)
        check("same copy ids (missing here: \(Set(contract.copy.keys).subtracting(ids).sorted()), "
              + "extra here: \(Set(ids).subtracting(contract.copy.keys).sorted()))", Set(ids) == Set(contract.copy.keys))
        for copy in C.allCopy {
            guard let entry = contract.copy[copy.id] else { continue }
            check("\(copy.id) role", copy.role.rawValue == entry.role)
            check("\(copy.id) text", copy.text == entry.text)
            check("\(copy.id) detail", copy.detail == entry.detail)
        }
        check("filling a delay", C.N_CORRECTED.filled(d: "+1.5") == "Subtitle timing corrected: +1.5 s")
        check("filling a delay and a label", C.ST_HAND_RATIO.filled(d: "-0.3", label: SubtitleFrameRatio.r25_24.label)
            == "Your timing: -0.3 s, 25 to 24 fps")
        check("filling leaves plain copy alone", C.ST_CHECKING.filled(d: "+1.0") == "Checking timing...")
    }

    @MainActor private static func checkCaps(_ contract: ContractFile) {
        let longestDelay = SubtitleTimingMath.delayText(tenths: Int64((C.HAND_MAX_ABS_S * 10).rounded()))
        // Several labels tie for the longest; the shared fill value must be one of them.
        let longestLength = SubtitleFrameRatio.allCases.map { codePoints($0.label) }.max() ?? 0
        let longestLabel = contract.fill["label"] ?? ""
        check("longest delay is the shared fill value", longestDelay == contract.fill["d"])
        check("the shared fill label is a ratio label of the longest length",
              SubtitleFrameRatio.allCases.contains { $0.label == longestLabel } && codePoints(longestLabel) == longestLength)
        check("negative bound is no longer", codePoints(SubtitleTimingMath.delayText(
            tenths: -Int64((C.HAND_MAX_ABS_S * 10).rounded()))) == codePoints(longestDelay))
        for copy in C.allCopy {
            if let cap = copy.role.textCap {
                let filled = copy.filled(d: longestDelay, label: longestLabel)
                check("\(copy.id) \"\(filled)\" within \(cap)", codePoints(filled) <= cap)
            }
            if let detail = copy.detail {
                let cap = copy.role.detailCap
                check("\(copy.id) detail has a cap", cap != nil)
                check("\(copy.id) detail within cap", codePoints(detail) <= (cap ?? 0))
            }
        }
        for ratio in SubtitleFrameRatio.allCases {
            check("\(ratio.rawValue) label within the row cap", codePoints(ratio.label) <= C.ROW_LABEL_MAX_CHARS)
        }
    }

    @MainActor private static func checkDashes(_ contract: ContractFile) {
        check("shared minus sign", contract.dashRule.allowedMinusSign == String(minusSign))
        check("minus sign only in step labels", contract.dashRule.allowedOnlyInRoles == ["stepLabel"])
        for copy in C.allCopy {
            let texts = [copy.text, copy.detail].compactMap { $0 }
            check("\(copy.id) has no long dash", texts.allSatisfy { !$0.contains { longDashes.contains($0) } })
            if copy.role == .stepLabel {
                check("\(copy.id) uses the minus sign, not a hyphen", !copy.text.contains("-")
                    && copy.text.contains(minusSign) == copy.id.contains("EARLIER"))
            } else {
                check("\(copy.id) has no minus sign", texts.allSatisfy { !$0.contains(minusSign) })
            }
        }
        for path in ["app/SourcesShared/SubtitleTimingContract.swift", "app/SourcesShared/SubtitleTimingMath.swift",
                     "app/SourcesShared/SubtitleTimingState.swift"] {
            guard let source = try? String(contentsOfFile: path, encoding: .utf8) else {
                check("\(path) is readable from the repository root", false)
                continue
            }
            check("\(path) has no long dash", !source.contains { longDashes.contains($0) })
            let minusLines = source.split(separator: "\n").filter { $0.contains(minusSign) }
            check("\(path) uses the minus sign only on step label lines",
                  minusLines.allSatisfy { $0.contains("R_STEP_EARLIER_") })
        }
    }

    @MainActor private static func checkSettingGateAndKeys(_ contract: ContractFile) {
        check("setting key", C.SETTING_NATIVE_KEY == contract.setting.nativeKey)
        check("setting default", C.AUTO_TIMING_DEFAULT == contract.setting.default)
        check("remote gate name", C.REMOTE_GATE_NAME == contract.remoteGate.name)
        check("every gate combination is listed", contract.remoteGate.precedence.count == 4)
        for row in contract.remoteGate.precedence {
            let swift = C.allowance(settingOn: row.settingOn, gateOn: row.gateOn)
            let mirrored = Allowance(referenceAttempt: swift.referenceAttempt, communityShift: swift.communityShift,
                candidateCheck: swift.candidateCheck, handTools: swift.handTools, savedHandRestore: swift.savedHandRestore)
            check("allowance with setting \(row.settingOn), gate \(row.gateOn)", mirrored == row.allows)
        }
        check("saved record key prefix", C.MEMORY_KEY_PREFIX == contract.persistence.nativeKeyPrefix)
        check("subtitle key prefixes", [
            "addon": C.SUBTITLE_KEY_ADDON_PREFIX, "pool": C.SUBTITLE_KEY_POOL_PREFIX,
            "file": C.SUBTITLE_KEY_FILE_PREFIX, "embedded": C.SUBTITLE_KEY_EMBEDDED_PREFIX,
        ] == contract.persistence.subtitleKeyPrefixes)
        check("own file identity host suffix",
              C.VIEWER_FILE_IDENTITY_HOST_SUFFIX == contract.persistence.viewerFileIdentityHostSuffix)
    }

    // MARK: - Observed correction edges

    @MainActor private static func checkObservedEdges() {
        let sent = [
            SubtitleTimedCue(startMs: 10_000, endMs: 11_000, text: "a"),
            SubtitleTimedCue(startMs: 20_000, endMs: 21_000, text: "b"),
        ]
        let shifted = [
            SubtitleReferenceNativeQuery.RetimedCue(startMs: 11_000, endMs: 12_000, text: "a"),
            SubtitleReferenceNativeQuery.RetimedCue(startMs: 21_000, endMs: 22_000, text: "b"),
            SubtitleReferenceNativeQuery.RetimedCue(startMs: 31_000, endMs: 32_000, text: "c"),
        ]
        let more = SubtitleTimingMath.observedCorrection(sent: sent, returned: shifted, confidence: 900)
        check("more cues returned than sent is not foldable", !more.foldable && more.confidence == 900)
        let fewer = SubtitleTimingMath.observedCorrection(sent: sent, returned: Array(shifted.prefix(1)), confidence: 800)
        check("fewer cues returned than sent is not foldable", !fewer.foldable && fewer.confidence == 800)
        let equal = SubtitleTimingMath.observedCorrection(sent: sent, returned: Array(shifted.prefix(2)), confidence: 750)
        check("an equal plain shift is foldable", equal.foldable && equal.shiftMs == 1000 && equal.ratePpm == 0)
        let huge = SubtitleTimingMath.observedCorrection(sent: Array(sent.prefix(1)), returned: [
            SubtitleReferenceNativeQuery.RetimedCue(startMs: UInt64.max - 1, endMs: UInt64.max, text: "a"),
        ], confidence: 700)
        check("a returned time past the timeline is not foldable", !huge.foldable && huge.confidence == 700)
        let steep = SubtitleTimingMath.observedCorrection(sent: [
            SubtitleTimedCue(startMs: 0, endMs: 10, text: "a"), SubtitleTimedCue(startMs: 1, endMs: 10, text: "b"),
        ], returned: [
            SubtitleReferenceNativeQuery.RetimedCue(startMs: 0, endMs: 10, text: "a"),
            SubtitleReferenceNativeQuery.RetimedCue(startMs: 100_000_000, endMs: 100_000_010, text: "b"),
        ], confidence: 700)
        check("a rate past the 32-bit range is clamped, not trapped", steep.ratePpm == Int32.max && !steep.foldable)
    }
}
