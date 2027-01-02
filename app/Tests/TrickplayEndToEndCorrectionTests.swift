// Focused standalone regression harness:
// xcrun swiftc -swift-version 5 -strict-concurrency=complete -warnings-as-errors \
//   -D TRICKPLAY_E2E_POLICY_TESTING -parse-as-library \
//   app/SourcesShared/CommunityTrickplay.swift app/Tests/TrickplayEndToEndCorrectionTests.swift \
//   -o /tmp/trickplay-e2e-correction-tests && /tmp/trickplay-e2e-correction-tests

import Foundation

@main
private enum TrickplayEndToEndCorrectionTests {
    nonisolated(unsafe) private static var passed = 0

    static func main() {
        testActualCaptureTimestampsSurviveVTTAndResumeGaps()
        testPartialCommunityCoverageFallsBack()
        testLegacyIntervalOnlyArtifactRemainsSupported()
        testNearestSelectionAndExtremeScrubTimes()
        testHostileVTTCoordinatesFailSoft()
        testBoundedRetentionContinuesPastSixHundred()
        testBoundedRetentionHonorsSmallerFleetMaximum()
        testRetainedCadencePreservesCoverageAndSeekGaps()
        testPreStrideGapEvidenceSurvivesAdversarialSheetStrides()
        testMediaGenerationRejectsStaleEpisodeCallback()
        testFetchEpochClaimRejectsABA()
        testCommunityConsentBlocksUploadAdmission()
        testCommunityConsentRevocationBlocksPost()
        testCommunityFetchContract()
        testDownloadedBodiesStayBounded()
        testDownloadedSpriteGeometry()
        testStoreAndUICompletionContract()
        testProtectedUHDHDRCaptureContract()
        testProductionWiringUsesThePolicies()
        print("TrickplayEndToEndCorrectionTests: \(passed)/\(passed) passed")
    }

    private static func expect(
        _ condition: @autoclosure () -> Bool,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard condition() else {
            fatalError("\(file):\(line): \(message)")
        }
        passed += 1
    }

    private static func testActualCaptureTimestampsSurviveVTTAndResumeGaps() {
        let times = [120.0, 130.0, 400.0, 410.0]
        let vtt = TrickplayTimeline.makeVTT(
            captureTimes: times,
            nominalInterval: 10,
            cols: 2,
            tileW: 320,
            tileH: 180
        )
        expect(vtt != nil, "valid actual capture timestamps must produce a VTT")
        expect(
            vtt!.contains("00:02:00.000 --> 00:02:10.000")
                && vtt!.contains("00:06:40.000 --> 00:06:50.000"),
            "VTT cue starts must retain resume-position capture timestamps"
        )
        expect(
            !vtt!.contains("00:02:20.000 --> 00:06:40.000"),
            "a playback gap must not be represented as community thumbnail coverage"
        )

        let parsed = TrickplayTimeline.parseVTT(
            vtt!,
            frameCount: times.count,
            cols: 2,
            tileW: 320,
            tileH: 180
        )
        expect(parsed?.map(\.start) == times, "downloaded VTT must restore the actual capture timeline")
        expect(
            parsed?[2].tileIndex == 2 && parsed?[2].x == 0 && parsed?[2].y == 180,
            "timestamp cues must retain their row-major sprite coordinates"
        )
        expect(
            cueIndex(at: 150, parsed: parsed, frameCount: times.count) == nil,
            "the gap after a pre-seek capture must fall through to local cache"
        )
        expect(
            cueIndex(at: 400, parsed: parsed, frameCount: times.count) == 2,
            "the resumed capture must become available at its actual playback time"
        )
    }

    private static func testPartialCommunityCoverageFallsBack() {
        let parsed = TrickplayTimeline.makeCues(
            captureTimes: [40, 50],
            nominalInterval: 10,
            cols: 2,
            tileW: 320,
            tileH: 180
        )
        expect(
            cueIndex(at: 45, parsed: parsed, frameCount: 2) == 0,
            "a time inside community coverage should use its community tile"
        )
        expect(
            cueIndex(at: 39.999, parsed: parsed, frameCount: 2) == nil,
            "a partial sheet must not mask a local frame before its first cue"
        )
        expect(
            cueIndex(at: 60, parsed: parsed, frameCount: 2) == nil,
            "a partial sheet must not clamp beyond its final cue"
        )
        expect(
            cueIndex(at: -1, parsed: parsed, frameCount: 2) == nil,
            "negative scrub time must fail soft to local lookup"
        )
    }

    private static func testNearestSelectionAndExtremeScrubTimes() {
        func nearby(_ time: Double, cues: [TrickplayTimelineCue]? = nil, interval: Double = 10,
                    count: Int = 3, width: Int = 320) -> Int? {
            TrickplayTimeline.nearestCue(at: time, parsedCues: cues, frameCount: count,
                legacyInterval: interval, cols: 3, tileW: width, tileH: 180)?.tileIndex
        }
        for bad in [Double.nan, .infinity, -.infinity, -1] {
            expect(nearby(bad) == nil, "an invalid timestamp must not display the first frame")
        }
        expect(nearby(.greatestFiniteMagnitude) == 2, "clamp a finite overshoot before converting to Int")
        expect(nearby(10, interval: .leastNonzeroMagnitude) == 2, "an infinite quotient must not trap")
        expect(nearby(10, width: Int.max) == nil, "a tile must have a representable right edge")
        expect(nearby(20, interval: .greatestFiniteMagnitude) == nil, "reject a non-finite legacy span")
        expect(nearby(20, cues: []) == nil, "there is no fallback tile in an empty timeline")
        func vtt(_ times: [Double], interval: Double) -> String? {
            TrickplayTimeline.makeVTT(captureTimes: times, nominalInterval: interval,
                cols: 3, tileW: 320, tileH: 180)
        }
        expect(vtt([1], interval: 0.0001) == nil, "rounded cue ends must follow the start")
        expect(vtt([0, 10, 1e16], interval: 10) == nil, "a finite capture can overflow milliseconds")
        let lastSafe = (Double(Int64.max) / 1000).nextDown
        expect(vtt([lastSafe], interval: 10) == nil, "the last cue must also end in range")
        expect(TrickplayTimeline.makeCues(captureTimes: [0, 10, 20], nominalInterval: 10,
            cols: 3, tileW: Int.max, tileH: 180) == nil, "a generated sheet needs a valid tile extent")
        let cues = (0..<51).map { index -> TrickplayTimelineCue in
            let start = Double(index * 10 + 2)
            return TrickplayTimelineCue(start: start, end: start + 4, x: index * 320, y: 0,
                width: 320, height: 180, tileIndex: index)
        }
        for tick in 0...1040 {
            let time = Double(tick) / 2
            let expected = cues.first { $0.contains(time) }
            let fallback = cues.min { a, b in
                max(a.start - time, time - a.end, 0) < max(b.start - time, time - b.end, 0)
            }
            expect(cueIndex(at: time, parsed: cues, frameCount: cues.count) == expected?.tileIndex,
                "an approximate frame must never extend exact coverage")
            expect(nearby(time, cues: cues) == (expected ?? fallback)?.tileIndex,
                "gap ties prefer the earlier frame and actual coverage wins")
        }
        expect(nearby(.greatestFiniteMagnitude, cues: cues) == cues.last?.tileIndex,
            "far past the last cue, rounded distance ties must not return the first frame")
    }

    private static func testLegacyIntervalOnlyArtifactRemainsSupported() {
        expect(
            cueIndex(at: 0, parsed: nil, frameCount: 2) == 0
                && cueIndex(at: 19.999, parsed: nil, frameCount: 2) == 1,
            "an older artifact without advertised VTT must retain interval-based lookup"
        )
        expect(
            cueIndex(at: 20, parsed: nil, frameCount: 2) == nil,
            "legacy lookup must still return nil outside its real finite span"
        )
        expect(
            TrickplayTimeline.parseVTT(
                "WEBVTT\n\nnot a cue\n",
                frameCount: 2,
                cols: 2,
                tileW: 320,
                tileH: 180
            ) == nil,
            "a malformed advertised VTT must be rejected instead of inventing coverage"
        )
        expect(
            cueIndex(at: 5, parsed: [], frameCount: 2) == nil,
            "an advertised but unavailable VTT must leave community coverage empty for local fallback"
        )
    }

    private static func testHostileVTTCoordinatesFailSoft() {
        let extremeY = """
        WEBVTT

        00:00:00.000 --> 00:00:10.000
        sprite#xywh=0,\(Int.max),1,1

        """
        expect(
            TrickplayTimeline.parseVTT(
                extremeY,
                frameCount: 2,
                cols: 2,
                tileW: 1,
                tileH: 1
            ) == nil,
            "an extreme representable row coordinate must fail soft instead of overflowing tile indexing"
        )

        let extremeX = """
        WEBVTT

        00:00:00.000 --> 00:00:10.000
        sprite#xywh=\(Int.max),0,1,1

        """
        expect(
            TrickplayTimeline.parseVTT(
                extremeX,
                frameCount: 2,
                cols: 2,
                tileW: 1,
                tileH: 1
            ) == nil,
            "an extreme representable column coordinate must fail soft to local fallback"
        )
    }

    private static func testBoundedRetentionContinuesPastSixHundred() {
        var retainedTimes: [Double] = []
        for capture in 0...1_200 {
            let candidates = retainedTimes + [Double(capture) * 10]
            let retained = TrickplaySessionFrameRetention.retainedIndices(
                captureTimes: candidates,
                limit: 600
            )
            retainedTimes = retained.map { candidates[$0] }
        }

        expect(retainedTimes.count == 600, "the whole-session capture buffer must stay bounded at 600")
        expect(
            retainedTimes.first == 0 && retainedTimes.last == 12_000,
            "bounded decimation must preserve both the opening and latest observed capture"
        )
        expect(
            zip(retainedTimes, retainedTimes.dropFirst()).allSatisfy(<),
            "retained whole-session captures must remain strictly time ordered"
        )
        expect(
            retainedTimes.contains { abs($0 - 6_000) <= 40 },
            "decimation must retain representative middle coverage, not only opening and tail frames"
        )
    }

    private static func testBoundedRetentionHonorsSmallerFleetMaximum() {
        let fleetMaximum = 37
        let captureLimit = TrickplaySessionFrameRetention.captureLimit(
            frameBoundsMax: fleetMaximum
        )
        expect(captureLimit == fleetMaximum, "a validated non-default fleet maximum must be retained exactly")
        expect(
            TrickplaySessionFrameRetention.captureLimit(frameBoundsMax: 1) == 2,
            "capture retention must keep the sprite builder's two-frame floor"
        )

        var retainedTimes: [Double] = []
        for capture in 0...200 {
            let candidates = retainedTimes + [Double(capture) * 10]
            let retained = TrickplaySessionFrameRetention.retainedIndices(
                captureTimes: candidates,
                limit: captureLimit
            )
            retainedTimes = retained.map { candidates[$0] }
        }
        expect(
            retainedTimes.count == fleetMaximum,
            "capture must never cross a smaller live frame maximum and poison later uploads"
        )
        expect(
            retainedTimes.first == 0 && retainedTimes.last == 2_000,
            "smaller-bound decimation must keep accepting and retain the newest capture"
        )
        expect(
            retainedTimes.contains { abs($0 - 1_000) <= 80 },
            "smaller-bound decimation must still represent the middle of the observed session"
        )
    }

    private static func testRetainedCadencePreservesCoverageAndSeekGaps() {
        var retainedTimes: [Double] = []
        for capture in 0...1_200 {
            let candidates = retainedTimes + [Double(capture) * 10]
            let retained = TrickplaySessionFrameRetention.retainedIndices(
                captureTimes: candidates,
                limit: 600
            )
            retainedTimes = retained.map { candidates[$0] }
        }
        let retainedCadence = TrickplayTimeline.nominalCadence(
            captureTimes: retainedTimes,
            fallbackInterval: 10
        )
        expect(
            retainedCadence == 20,
            "whole-session decimation must advertise its retained ordinary cadence instead of stale ten seconds"
        )

        let sheetStride = Int(ceil(Double(retainedTimes.count) / 80))
        let targetCount = Int(ceil(Double(retainedTimes.count) / Double(sheetStride)))
        let selectedIndices = TrickplaySessionFrameRetention.evenlySpacedIndices(
            count: retainedTimes.count,
            targetCount: targetCount
        )
        let selectedTimes = selectedIndices.map { retainedTimes[$0] }
        expect(
            selectedTimes.first == retainedTimes.first && selectedTimes.last == retainedTimes.last,
            "additional sheet decimation must preserve both retained timeline endpoints"
        )
        let effectiveInterval = retainedCadence * Double(sheetStride)
        let expectedFrames = max(1, Int((12_000 / effectiveInterval).rounded()))
        let advertisedCoverage = Double(selectedTimes.count) / Double(expectedFrames)
        expect(
            advertisedCoverage >= 0.98,
            "retained cadence must keep worker metadata coverage near the continuous-session truth"
        )
        let continuousFences = TrickplayTimeline.selectedCueEndFences(
            retainedCaptureTimes: retainedTimes,
            selectedIndices: selectedIndices,
            retainedCadence: retainedCadence
        )!
        let continuousCues = TrickplayTimeline.makeCues(
            captureTimes: selectedTimes,
            nominalInterval: effectiveInterval,
            gapFenceInterval: retainedCadence,
            cueEndFences: continuousFences,
            cols: 10,
            tileW: 1,
            tileH: 1
        )!
        let sampleTimes = Array(stride(from: 0.0, through: 12_000.0, by: 10))
        let coveredSamples = sampleTimes.filter { time in
            TrickplayTimeline.cue(
                at: time,
                parsedCues: continuousCues,
                frameCount: continuousCues.count,
                legacyInterval: effectiveInterval,
                cols: 10,
                tileW: 1,
                tileH: 1
            ) != nil
        }
        expect(
            Double(coveredSamples.count) / Double(sampleTimes.count) >= 0.98,
            "a continuous post-cap session must remain near-continuously covered after sheet decimation"
        )

        for sparseSeekTimes in [[120.0, 400.0], [120.0, 400.0, 800.0]] {
            let sparseCadence = TrickplayTimeline.nominalCadence(
                captureTimes: sparseSeekTimes,
                fallbackInterval: 10
            )
            expect(
                sparseCadence == 10,
                "sparse seek-only timestamps cannot manufacture a coarser ordinary cadence"
            )
            let sparseIndices = Array(sparseSeekTimes.indices)
            let sparseFences = TrickplayTimeline.selectedCueEndFences(
                retainedCaptureTimes: sparseSeekTimes,
                selectedIndices: sparseIndices,
                retainedCadence: sparseCadence
            )!
            let sparseCues = TrickplayTimeline.makeCues(
                captureTimes: sparseSeekTimes,
                nominalInterval: sparseCadence,
                gapFenceInterval: sparseCadence,
                cueEndFences: sparseFences,
                cols: 2,
                tileW: 1,
                tileH: 1
            )!
            expect(
                TrickplayTimeline.cue(
                    at: sparseSeekTimes.count == 2 ? 200 : 500,
                    parsedCues: sparseCues,
                    frameCount: sparseCues.count,
                    legacyInterval: sparseCadence,
                    cols: 2,
                    tileW: 1,
                    tileH: 1
                ) == nil,
                "a real sparse seek gap must remain available to persistent local fallback"
            )
        }
        let stridedSeekCues = TrickplayTimeline.makeCues(
            captureTimes: [120, 400],
            nominalInterval: 160,
            gapFenceInterval: 20,
            cueEndFences: TrickplayTimeline.selectedCueEndFences(
                retainedCaptureTimes: [120, 400],
                selectedIndices: [0, 1],
                retainedCadence: 20
            )!,
            cols: 2,
            tileW: 1,
            tileH: 1
        )!
        expect(
            TrickplayTimeline.cue(
                at: 200,
                parsedCues: stridedSeekCues,
                frameCount: stridedSeekCues.count,
                legacyInterval: 160,
                cols: 2,
                tileW: 1,
                tileH: 1
            ) == nil,
            "a larger sheet stride must not bridge the real 120-to-400 seek gap"
        )
    }

    private static func testPreStrideGapEvidenceSurvivesAdversarialSheetStrides() {
        for sheetStride in [8, 15, 30] {
            let retainedCadence = 20.0
            let firstBlockDeltas = [10.0]
                + Array(repeating: retainedCadence, count: sheetStride - 2)
                + [50.0]
            let allDeltas = firstBlockDeltas
                + Array(repeating: retainedCadence, count: sheetStride)
            var retainedTimes = [120.0]
            for delta in allDeltas {
                retainedTimes.append(retainedTimes.last! + delta)
            }
            let selectedIndices = [0, sheetStride, sheetStride * 2]
            let selectedTimes = selectedIndices.map { retainedTimes[$0] }
            let effectiveInterval = retainedCadence * Double(sheetStride)
            expect(
                selectedTimes[1] - selectedTimes[0] == effectiveInterval + retainedCadence,
                "the adversarial selected delta must equal the old post-stride discontinuity threshold"
            )

            let cueEndFences = TrickplayTimeline.selectedCueEndFences(
                retainedCaptureTimes: retainedTimes,
                selectedIndices: selectedIndices,
                retainedCadence: retainedCadence
            )
            let preGapTime = retainedTimes[sheetStride - 1]
            expect(
                cueEndFences?[0] == preGapTime + retainedCadence,
                "pre-stride analysis must carry the last pre-gap coverage boundary through sheet sampling"
            )
            let vtt = TrickplayTimeline.makeVTT(
                captureTimes: selectedTimes,
                nominalInterval: effectiveInterval,
                gapFenceInterval: retainedCadence,
                cueEndFences: cueEndFences!,
                cols: 2,
                tileW: 1,
                tileH: 1
            )!
            let parsed = TrickplayTimeline.parseVTT(
                vtt,
                frameCount: selectedTimes.count,
                cols: 2,
                tileW: 1,
                tileH: 1
            )
            expect(
                TrickplayTimeline.cue(
                    at: preGapTime + retainedCadence + 1,
                    parsedCues: parsed,
                    frameCount: selectedTimes.count,
                    legacyInterval: effectiveInterval,
                    cols: 2,
                    tileW: 1,
                    tileH: 1
                ) == nil,
                "sheet stride \(sheetStride) must not bridge a genuine gap hidden at the old threshold"
            )
        }
    }

    private static func testMediaGenerationRejectsStaleEpisodeCallback() {
        expect(
            TrickplayPreviewReadGate.accepts(
                requestToken: 41,
                requestMediaKey: "episode-a",
                currentToken: 41,
                currentMediaKey: "episode-a"
            ),
            "the current episode's current read may publish"
        )
        expect(
            !TrickplayPreviewReadGate.accepts(
                requestToken: 41,
                requestMediaKey: "episode-a",
                currentToken: 42,
                currentMediaKey: "episode-b"
            ),
            "a true episode reconfigure must reject the outgoing read callback"
        )
        expect(
            !TrickplayPreviewReadGate.accepts(
                requestToken: 41,
                requestMediaKey: "episode-a",
                currentToken: 43,
                currentMediaKey: "episode-a"
            ),
            "a later return to the same media key must not revive an old generation"
        )
    }

    private static func testFetchEpochClaimRejectsABA() {
        let claims: [(String, Bool)] = [("A1", TrickplayFetchClaim.accepts(requestEpoch: 1, requestKey: "a", currentEpoch: 3, currentKey: "a")), ("B2", TrickplayFetchClaim.accepts(requestEpoch: 2, requestKey: "b", currentEpoch: 3, currentKey: "a")), ("A3", TrickplayFetchClaim.accepts(requestEpoch: 3, requestKey: "a", currentEpoch: 3, currentKey: "a"))]
        let published = claims.filter { $0.1 }.map { $0.0 }; let cleared = claims.filter { $0.1 }.map { $0.0 }
        expect(published == ["A3"] && cleared == ["A3"], "only A3 may publish and clear the retained fetch handle")
    }

    private static func testCommunityConsentBlocksUploadAdmission() {
        let store = source("app/SourcesShared/ScrubThumbnails.swift")
        guard let admissionStart = store.range(of: "private var permitsCommunityUpload: Bool"),
              let admissionEnd = store.range(of: "    deinit", range: admissionStart.upperBound..<store.endIndex) else {
            fatalError("cannot inspect community upload-admission boundary")
        }
        let admission = store[admissionStart.lowerBound..<admissionEnd.lowerBound]
        expect(
            !TrickplayCommunityPoolParticipation.permits(
                featureEnabled: true,
                masterConsent: false
            ),
            "withdrawn master consent must block community upload admission"
        )
        expect(
            TrickplayCommunityPoolParticipation.permits(
                featureEnabled: true,
                masterConsent: true
            ),
            "the master consent does not override an enabled community feature"
        )
        expect(
            admission.contains("guard MoatConsent.contributeAndConsume else { return false }")
                && admission.contains("communityEnabled: CommunityTrickplay.isEnabled"),
            "upload admission must apply master consent before reserving a policy claim"
        )
    }

    private static func testCommunityConsentRevocationBlocksPost() {
        let community = source("app/SourcesShared/CommunityTrickplay.swift")
        guard let postStart = community.range(of: "private static func post("),
              let postEnd = community.range(of: "/// `scheme://host/path`", range: postStart.upperBound..<community.endIndex) else {
            fatalError("cannot inspect community POST boundary")
        }
        let post = community[postStart.lowerBound..<postEnd.lowerBound]
        guard let signing = post.range(of: "VortXEdgeAuth.sign(&req)"),
              let consent = post.range(of: "guard MoatConsent.contributeAndConsume"),
              let request = post.range(of: "URLSession.shared.data(for: req)") else {
            fatalError("cannot inspect post-consent ordering")
        }
        expect(
            signing.lowerBound < consent.lowerBound && consent.lowerBound < request.lowerBound,
            "a consent revocation during sprite composition must stop publication before URLSession POST"
        )
    }

    private static func testCommunityFetchContract() {
        let community = source("app/SourcesShared/CommunityTrickplay.swift")
        guard let fetchStart = community.range(of: "enum FetchUnavailableReason"),
              let fetchEnd = community.range(of: "// MARK: - Upload-after-generate", range: fetchStart.upperBound..<community.endIndex) else {
            fatalError("cannot inspect community fetch boundary")
        }
        let fetch = community[fetchStart.lowerBound..<fetchEnd.lowerBound]
        expect(["enum FetchUnavailableReason", "metadataUnavailable", "metadataInvalid", "spriteUnavailable", "advertisedIndexInvalid",
                "var diagnosticCode: String", "metadata-unavailable", "metadata-invalid", "sprite-unavailable", "advertised-index-invalid",
                "case hit(Sheet)", "unavailable(FetchUnavailableReason)", "cancelled"].allSatisfy { fetch.contains($0) }
                    && !fetch.contains("String(describing:"),
               "community fetch must expose only finite typed outcomes and transport-free diagnostic codes")
        expect(["ContinuousClock.now.advanced(by: .seconds(3))", "ContinuousClock.now.advanced(by: .seconds(5))", "Task.sleep(until:",
                "withTaskGroup", "group.cancelAll()", "group.addTask { .sprite", "group.addTask { .vtt"].allSatisfy { fetch.contains($0) },
               "metadata/assets must use absolute 3s/5s structured deadlines")
        expect(fetch.contains("enum FetchStatus: Sendable") && fetch.contains("statusCode: Int") && !fetch.contains("cues = []") && !fetch.contains("?? []")
            && fetch.contains("return .unavailable(.advertisedIndexInvalid)"),
               "asset groups must pass typed status data and never manufacture an advertised-index hit")
        expect(fetch.contains("guard isEnabled else { return .unavailable(.metadataUnavailable) }")
                && fetch.components(separatedBy: "guard isEnabled else").count >= 4,
               "give-to-get consent must prevent both new fetches and later community asset consumption")
        expect(fetch.contains("TrickplayDurableReadbackWitness.workerAsset(meta.sprite")
                && fetch.contains("TrickplayDurableReadbackWitness.workerAsset(rawVTT")
                && fetch.contains("fetchAssets(spriteURL: spriteURL, vttURL: vttURL, readback: true)")
                && fetch.contains("fetchMetadata(at: url, rejectRedirects: true)"),
               "only same-origin signed metadata and indexed assets with redirects denied can supply thumbnails")
        expect(fetch.contains("session.bytes(for: request)") && !fetch.contains(".data(for:")
                && fetch.contains("defer { session.invalidateAndCancel() }")
                && fetch.contains("TrickplayDownloadBody(maximumBytes: maximumBytes")
                && fetch.contains("guard body.append(byte) else")
                && fetch.contains("TrickplayDownloadBudget.metadataBytes")
                && fetch.contains("TrickplayDownloadBudget.indexBytes")
                && fetch.contains("TrickplayDownloadBudget.spriteBytes"),
               "every mounted community request must stream into its bounded accumulator and cancel rejected transfers")
        guard let geometry = fetch.range(of: "TrickplayDownloadBudget.permitsSprite"),
              let decode = fetch.range(of: "CGImageSourceCreateImageAtIndex") else {
            fatalError("cannot inspect sprite geometry/decode ordering")
        }
        expect(geometry.lowerBound < decode.lowerBound
                && fetch.contains("kCGImageSourceShouldCache: false")
                && fetch.contains("kCGImageSourceShouldCacheImmediately: true")
                && !fetch.contains("ScrubImage(data: spriteData)"),
               "downloaded dimensions and declared tile grid must be admitted before eager image materialization")
    }

    private static func testDownloadedBodiesStayBounded() {
        expect(TrickplayDownloadBudget.metadataBytes == 64 * 1024
                && TrickplayDownloadBudget.indexBytes == 256 * 1024
                && TrickplayDownloadBudget.spriteBytes == 3 * 1024 * 1024,
               "descriptor, index, and image budgets must remain explicit and independent")
        expect(TrickplayDownloadBody(maximumBytes: 0, expectedContentLength: -1) == nil,
               "an invalid capacity must be rejected")
        expect(TrickplayDownloadBody(maximumBytes: 4, expectedContentLength: -2) == nil,
               "only the standard unknown content length may bypass header admission")
        expect(TrickplayDownloadBody(maximumBytes: 4, expectedContentLength: 5) == nil,
               "an oversized declared length must be rejected before retaining response bytes")
        expect(TrickplayDownloadBody(maximumBytes: 4, expectedContentLength: Int64.max) == nil,
               "an extreme declared length must not overflow a reservation")
        for declared in [Int64(-1), 0, 1, 4] {
            guard var body = TrickplayDownloadBody(maximumBytes: 4, expectedContentLength: declared) else {
                fatalError("valid bounded body rejected")
            }
            expect(body.data.isEmpty, "an admitted stream starts empty")
            for byte in UInt8(1)...UInt8(4) {
                expect(body.append(byte), "a body at or below the exact budget must be retained")
            }
            expect(!body.append(5) && !body.append(6)
                    && body.data == Data([1, 2, 3, 4]),
                   "unknown or dishonest lengths cannot retain even one overflow byte")
        }
    }

    private static func testDownloadedSpriteGeometry() {
        func permits(_ width: Int, _ height: Int, _ frames: Int, _ cols: Int,
                     _ tileW: Int = 320, _ tileH: Int = 180) -> Bool {
            TrickplayDownloadBudget.permitsSprite(width: width, height: height,
                frameCount: frames, cols: cols, tileW: tileW, tileH: tileH)
        }
        expect(permits(2880, 1620, 80, 9), "the normal 80-tile sheet must remain readable")
        expect(permits(960, 360, 5, 3), "a partial final row must retain its full rendered row")
        expect(permits(1000, 400, 5, 3), "bounded producer padding must remain valid")
        expect(permits(4320, 2430, 80, 9, 480, 270), "older 480x270 sheets must remain valid")
        expect(permits(6400, 3600, 400, 20), "the largest current Apple-generated sheet must remain readable")
        expect(!permits(959, 360, 5, 3) && !permits(960, 359, 5, 3),
               "the declared grid must fit completely before image decode")
        expect(!permits(100_000, 100_000, 1, 1), "small compressed image bombs must fail pixel admission")
        expect(!permits(Int.max, 2, 1, 1) && !permits(1, Int.max, 1, 1),
               "overflowing or oversized pixel counts must fail closed")
        expect(!permits(320, 180, Int.max, 1) && !permits(320, 180, 1, Int.max)
                && !permits(320, 180, 1, 2, Int.max, 180)
                && !permits(320, 180, 2, 1, 320, Int.max),
               "extreme metadata must not overflow row or grid arithmetic")
        expect(!permits(0, 180, 1, 1) && !permits(320, 0, 1, 1)
                && !permits(320, 180, 0, 1) && !permits(320, 180, 1, 0)
                && !permits(320, 180, 1, 1, 0, 180) && !permits(320, 180, 1, 1, 320, -1),
               "nonpositive dimensions or metadata must fail soft")
    }

    private static func testStoreAndUICompletionContract() {
        let store = source("app/SourcesShared/ScrubThumbnails.swift")
        let tv = source("app/SourcesTV/TVPlayerView.swift")
        guard let showStart = store.range(of: "func show(time: Double)"), let clearStart = store.range(of: "func clear()", range: showStart.upperBound..<store.endIndex),
              let clearEnd = store.range(of: "private func previewStateForRemoteState", range: clearStart.upperBound..<store.endIndex),
              let deinitStart = store.range(of: "    deinit {"),
              let deinitEnd = store.range(of: "\n    }", range: deinitStart.upperBound..<store.endIndex),
              let uiStart = tv.range(of: "private var trickplayControls"), let bubbleStart = tv.range(of: "private func trickplayStatusBubble", range: uiStart.upperBound..<tv.endIndex) else {
            fatalError("cannot inspect trickplay completion boundaries")
        }
        let show = store[showStart.lowerBound..<clearStart.lowerBound]; let clear = store[clearStart.lowerBound..<clearEnd.lowerBound]
        let ui = tv[uiStart.lowerBound..<bubbleStart.lowerBound]
        let teardown = store[deinitStart.upperBound..<deinitEnd.lowerBound]
        guard let leaseCancellation = teardown.range(of: "pendingLocalReadLease?.cancel()"),
              let fetchCancellation = teardown.range(of: "hostedTask?.cancel()") else {
            fatalError("store deinit must directly cancel its pending local-read lease and hosted fetch")
        }
        expect(["private var hostedTask: Task<Void, Never>?", "private var hostedClaim", "enum PreviewState",
                "private var activeScrubTime: Double?", "private var pendingLocalReadToken: Int?",
                "private var pendingLocalReadLease: TrickplayLocalReadLease?"].allSatisfy { store.contains($0) },
               "the store must own the hosted request, authorization, state and pending read")
        expect(leaseCancellation.lowerBound < fetchCancellation.lowerBound && !teardown.contains("Task {"),
               "deinit must synchronously retire the lease before cancelling the fetch")
        let memoryAt = show.range(of: "if displayReadyPreview(at: time, keys: keys, allowed: allowed) { return }")!.lowerBound
        let warmPath = show[show.range(of: "private func displayReadyPreview(")!.lowerBound...]
        expect(warmPath.range(of: "Self.localFrameCache.exactMemoryImage(")!.lowerBound
                < warmPath.range(of: "return true")!.lowerBound
                && memoryAt < show.range(of: "if !displaySavedPreview(at: time)")!.lowerBound
                && show.range(of: "if !displaySavedPreview(at: time)")!.lowerBound < show.range(of: "imageAsync")!.lowerBound
                && show.range(of: "cancelPendingLocalRead()")!.lowerBound < memoryAt
                && show.contains("self.pendingLocalReadLease === lease")
                && clear.contains("cancelPendingLocalRead()") && clear.contains("delayGate.cancel()"),
               "a newer warm preview or hidden scrub must retire the old lease and delay")
        expect(store.contains("CommunityTrickplay.fetch(key: key, endpoint: endpoint,")
                && store.contains("bucket: readBucket, current: stillCurrent)")
                && store.contains("metadata.matchesPreviewTimeline") && store.contains("!visit.window.hasHiddenScenes")
                && store.contains("let measured = captureDurations.duration(for: owner.source)")
                && store.contains("SeekPreviewWindow.matchesDuration(visit.window.duration, anchor: measured, episode: communityEpisode != nil)")
                && store.contains("claim.matches(now, measured: self.captureDurations.duration(for: owner.source))")
                && store.contains("savedVisit.matches(visit, measured: captureDurations.duration(for: visit.owner.source))")
                && store.contains("self.savedVisit == claim, self.savedEpoch == epoch")
                && store.contains("canReadSavedPreviews") && store.contains("now.owner == owner")
                && show.contains("displaySavedPreview(at: time)")
                && !store.contains(".nearestCrop(") && !store.contains("CommunityTrickplay.resolveIMDbID(")
                && show.contains("activeScrubTime = time") && show.contains("image = nil")
                && memoryAt < show.range(of: "imageAsync")!.lowerBound,
               "a verified episode, measured duration and a current unprotected visit are all required for shared previews")
        expect(store.contains("guard !Task.isCancelled, let self, self.hostedClaim == claim")
                && store.contains("self.previewCurrent?() == true && self.hostedClaim == claim")
                && store.contains("guard admitted(), let latest = self.activeScrubTime")
                && store.contains("self.previewWindow?.permits(latest) == true")
                && store.contains("self.showHostedCrop(at: latest)")
                && store.contains("if end <= window.duration { return window.permits(start, through: end) }")
                && store.contains("!window.hasHiddenScenes && end == last.end")
                && store.contains("SeekPreviewWindow.matchesDuration(end, anchor: displayDurationAnchor, episode: visit.isEpisode)")
                && store.contains("SeekPreviewWindow.matchesDuration(end, anchor: window.duration, episode: visit.isEpisode)")
                && store.contains("window.permits(start, through: window.duration)"),
               "hosted completion must recheck the claim, position, viewer and protected cue boundaries")
        expect(clear.contains("showToken &+= 1") && clear.contains("activeScrubTime = nil")
                && clear.contains("previewState = .hidden") && show.contains("else if self.image == nil")
                && show.contains("self.previewState = self.previewStateForRemoteState()")
                && store.contains("hostedTask == nil && savedPreviewTask == nil ? .unavailable : .loading"),
               "clear must hide, while a local miss remains loading only for an active remote fetch")
        expect(ui.contains("trickplayStatusBubble(timeString(shown))") && !ui.contains("Previews unavailable")
            && ui.contains(".frame(height: 28)") && ui.contains(".overlay(alignment: .bottomLeading)") &&
               ui.contains("TVSeekPreviewBubble(store: scrubThumbnails, visit: seekPreviewVisit"),
               "a missing thumbnail still gives an exact seek time without expanding an empty preview")
        expect(tv.contains("store.visibleImage(at: target, for: visit)") &&
               source("app/Sources/PlayerScreen.swift").contains("visibleImage(at: time, for: seekPreviewVisit)") &&
               show.contains("current.owner == visit.owner") && show.contains("current.isEpisode == visit.isEpisode") &&
               show.contains("current.window.permits(time)") &&
               show.contains("current.window.sameSceneRules(as: visit.window)") &&
               show.contains("savedFrameToken == showToken && !canReadSavedPreviews"),
               "the live render validates the current player and scene instead of the previous press")
    }

    private static func testProtectedUHDHDRCaptureContract() {
        let tv = source("app/SourcesTV/TVPlayerView.swift")
        guard let start = tv.range(of: "private func maybeCaptureLocalTrickplay"), let end = tv.range(of: "/// The one place a trickplay frame", range: start.upperBound..<tv.endIndex) else {
            fatalError("cannot inspect UHD-HDR capture guard")
        }
        let captureGate = tv[start.lowerBound..<end.lowerBound]
        expect(captureGate.contains("currentLocalTrickplayCaptureDecision()") && captureGate.contains("permitsLocalCapture") && captureGate.contains("captureTrickplayFrame(at: time)") && captureGate.range(of: "currentLocalTrickplayCaptureDecision()")!.lowerBound < captureGate.range(of: "captureTrickplayFrame(at: time)")!.lowerBound && tv.contains("TrickplayLocalCaptureEligibilityPolicy.decision") && tv.contains("isHDR = false") && !tv.contains("screenshot-raw") && tv.contains("captureFrameJPEGData"), "the executable UHD-HDR eligibility policy must guard only the local capture path before frame capture")
    }

    private static func testProductionWiringUsesThePolicies() {
        let community = source("app/SourcesShared/CommunityTrickplay.swift")
        let store = source("app/SourcesShared/ScrubThumbnails.swift")
        guard let configureStart = store.range(of: "func configure(localCacheKey: String?)"),
              let communityStart = store.range(
                  of: "func configureCommunity(",
                  range: configureStart.upperBound..<store.endIndex
              ) else {
            fatalError("cannot inspect the stable media-key configure boundary")
        }
        let localConfigure = store[configureStart.lowerBound..<communityStart.lowerBound]
        expect(
            community.contains("let parsed = TrickplayTimeline.parseVTT(")
                && community.contains("guard let vtt = TrickplayTimeline.makeVTT(")
                && community.contains("cues = parsed")
                && community.contains("parsedCues: cues"),
            "production must consume and publish the tested timestamp timeline"
        )
        expect(
            store.contains("TrickplaySessionFrameRetention.retainedIndices(")
                && !store.contains("sessionFrames.count < 600")
                && !store.contains("limit: 600")
                && store.contains("RemoteConfig.snapshot.trickplayFrameBounds.max")
                && store.contains("frameBoundsMax:")
                && community.contains("TrickplaySessionFrameRetention.evenlySpacedIndices("),
            "production must admit later captures without exceeding the live validated frame maximum"
        )
        expect(
            store.contains("intervalS: sessionNominalInterval")
                && store.contains("interval: durable.map { value in")
                && store.contains("fallbackInterval: value.snapshot.context.nominalInterval)")
                && store.contains("} ?? sessionNominalInterval,")
                && community.contains("let retainedInterval = TrickplayTimeline.nominalCadence(")
                && community.contains("effectiveInterval = retainedInterval * Double(stride)")
                && community.contains("TrickplayTimeline.selectedCueEndFences(")
                && community.contains("cueEndFences: picked.cueEndFences")
                && community.contains("gapFenceInterval: retainedInterval"),
            "coverage, metadata, and VTT must share retained cadence plus propagated pre-stride gap evidence"
        )
        expect(
            store.contains("guard MoatConsent.contributeAndConsume else { return false }")
                && store.contains("guard enabled, viewer == SeekPreviewViewer.current()")
                && store.contains("communityEnabled: CommunityTrickplay.isEnabled,")
                && !store.contains("communitySheet"),
            "contributions need consent and a current viewer, with no unverified preview consumption"
        )
        expect(
            localConfigure.contains("showToken &+= 1")
                && store.contains("TrickplayPreviewReadGate.accepts("),
            "production must generation-fence async local reads on media reconfigure"
        )
    }

    private static func source(_ relativePath: String) -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try! String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private static func cueIndex(
        at time: Double,
        parsed: [TrickplayTimelineCue]?,
        frameCount: Int
    ) -> Int? {
        TrickplayTimeline.cue(
            at: time,
            parsedCues: parsed,
            frameCount: frameCount,
            legacyInterval: 10,
            cols: 2,
            tileW: 320,
            tileH: 180
        )?.tileIndex
    }
}
