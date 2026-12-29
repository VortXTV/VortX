import Foundation

/// swiftc -parse-as-library app/SourcesShared/SeekPreviewTuning.swift app/Sources/Player/SkipSegments.swift app/Sources/Player/SeekPreviewTimeline.swift app/Tests/SeekPreviewTuningTests.swift
@main private enum SeekPreviewTuningTests {
    @MainActor static func main() async {
        let defaults = SeekPreviewOptions()
        precondition(defaults.density == .standard && defaults.delay == .short)
        precondition(SeekPreviewOptions.Density.light.interval(defaultSeconds: 10) == 20)
        precondition(SeekPreviewOptions.Density.standard.interval(defaultSeconds: 10) == 10)
        precondition(SeekPreviewOptions.Density.dense.interval(defaultSeconds: 10) == 5)
        precondition(SeekPreviewOptions.Density.dense.interval(defaultSeconds: 2) == 5)
        precondition(SeekPreviewOptions.Density.light.interval(defaultSeconds: 60) == 60)
        precondition(SeekPreviewOptions.Density.off.interval(defaultSeconds: 10) == nil)
        precondition(SeekPreviewOptions.Delay.long.milliseconds(tv: true) == 500)
        precondition(SeekPreviewOptions.Delay.long.milliseconds(tv: false) == 1000)
        precondition(SeekPreviewOptions.Delay.instant.milliseconds(tv: false) == 0)
        let suite = ProcessInfo.processInfo.environment["SEEK_PREVIEW_DEFAULTS"]!
        precondition(suite.hasPrefix("/"))
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        let first = UUID(), second = UUID()
        let sparse = SeekPreviewOptions(density: .light, delay: .instant)
        sparse.save(profile: first, stamp: "one", defaults: store)
        precondition(SeekPreviewOptions.read(profile: first, stamp: "one", defaults: store) == sparse)
        precondition(SeekPreviewOptions.read(profile: second, stamp: "one", defaults: store) == defaults)
        precondition(SeekPreviewOptions.read(profile: first, stamp: "two", defaults: store) == defaults)
        defaults.save(profile: first, stamp: "one", defaults: store)
        precondition(store.object(forKey: SeekPreviewOptions.prefix + first.uuidString) == nil)
        store.set(Data([0]), forKey: SeekPreviewOptions.prefix + first.uuidString)
        precondition(SeekPreviewOptions.read(profile: first, stamp: "one", defaults: store).density == .off)

        let safe = SeekPreviewWindow(duration: 100, pending: false, protected: [30..<40, 80..<90])
        precondition(safe.permits(0) && safe.permits(29.999) && safe.permits(40))
        for denied in [-1, .nan, Double.infinity, 30, 39, 85, 100] { precondition(!safe.permits(denied)) }
        precondition(!safe.permits(29, through: 31) && safe.permits(29, through: 30))
        precondition(!safe.permits(25, through: 50) && !safe.permits(98, through: 103))
        precondition(!SeekPreviewWindow(duration: 100, pending: true, protected: []).permits(2))

        precondition(!safe.permitsCapture(at: 28) && !safe.permitsCapture(at: 41.9))
        precondition(safe.permitsCapture(at: 42) && safe.permitsCapture(at: 0))
        let timeline = SkipTimeline(segments: [
            .init(kind: .intro, start: 0, end: 5),
            .init(kind: .credits, start: 70, end: 85),
            .init(kind: .preview, start: 95, end: 100)
        ], protectedUntil: 90, protectedSceneEnds: [90], protectedScenes: [85..<90])
        let protected = SeekPreviewWindow(duration: 100, timeline: timeline, pending: false,
                                          personal: [20..<25])!
        precondition(protected.permits(1) && !protected.permits(21) && !protected.permits(77))
        precondition(!protected.permits(88) && !protected.permits(96) && protected.hasHiddenScenes)
        precondition(SeekPreviewWindow(duration: 100, timeline: timeline.retiringDuration(pending: false),
                                        pending: false, personal: []) == nil)
        let watched = SeekPreviewWindow(duration: 100, timeline: timeline, pending: false,
                                        personal: [])!
        precondition(watched.hasHiddenScenes && !watched.permits(88))
        let clear = SeekPreviewWindow(duration: 100, timeline: .init(segments: [], protectedUntil: 0),
                                      pending: false, personal: [])!
        precondition(!clear.hasHiddenScenes && clear.permits(88))
        precondition(clear.permitsSharedFrame(at: 65, start: 61, end: 72))
        precondition(!clear.permitsSharedFrame(at: 65, start: 10, end: 72))
        precondition(!clear.permitsSharedFrame(at: 65, start: 65.01, end: 66))
        precondition(!clear.permitsSharedFrame(at: 65, start: 62, end: 65))
        precondition(!clear.permitsSharedFrame(at: 99, start: 96, end: 102))
        precondition(!protected.permitsSharedFrame(at: 5, start: 2, end: 6))
        precondition(!safe.permitsSharedFrame(at: 29, start: 23, end: 31))
        precondition(!safe.permitsSharedFrame(at: 41, start: 40, end: 44))

        let edit = SeekPreviewWindow(duration: 100, pending: false, protected: [12..<13])
        let beforeEdit = edit.localBuckets(at: 11, seconds: 2)
        let afterEdit = edit.localBuckets(at: 14, seconds: 2)
        precondition(!beforeEdit.contains(5) && beforeEdit.contains(4), "a newly protected scene may start inside the capture margin")
        precondition(!afterEdit.contains(7) && afterEdit.contains(8), "the same margin applies after the scene")
        var budget = SeekPreviewBudget()
        precondition(budget.begin(now: 0, interval: 5))
        precondition(!budget.begin(now: 2, interval: 5))
        precondition(!budget.admit(bytes: 0, now: 1) && !budget.admit(bytes: 1, now: 10))
        precondition(budget.begin(now: 20, interval: 5))
        precondition(!budget.admit(bytes: SeekPreviewBudget.frameBytes + 1, now: 21))
        var bytes = 0
        for second in stride(from: 30, through: 20_000, by: 5) {
            guard budget.begin(now: Double(second), interval: 5) else { break }
            if budget.admit(bytes: SeekPreviewBudget.frameBytes, now: Double(second) + 0.01) {
                bytes += SeekPreviewBudget.frameBytes
            }
        }
        precondition(bytes == SeekPreviewBudget.byteLimit)
        precondition(!budget.begin(now: 30_000, interval: 5))
        var attempts = SeekPreviewBudget()
        for second in 0..<SeekPreviewBudget.attemptLimit {
            precondition(attempts.begin(now: Double(second) * 5, interval: 5))
        }
        precondition(!attempts.begin(now: 50_000, interval: 5))

        let gate = SeekPreviewDebounce()
        var events: [Int] = []
        gate.schedule(milliseconds: 10) { events.append(1) }
        gate.schedule(milliseconds: 0) { events.append(2) }
        precondition(events == [2])
        gate.schedule(milliseconds: 10) { events.append(3) }
        gate.cancel()
        gate.schedule(milliseconds: 10) { events.append(4) }
        try? await Task.sleep(for: .milliseconds(100))
        precondition(events == [2, 4])

        let original = PlaybackPicture()
        for preset in PlaybackPicture.Preset.allCases {
            let values = preset.values
            precondition((preset == .original) == (values == original))
            precondition(values.preset == preset)
        }
        var settings = original
        settings[.brightness] = 999
        settings[.contrast] = -999
        precondition(settings[.brightness] == 30 && settings[.contrast] == -30 && settings.preset == nil)
        var applied = original
        var transaction = PictureTransaction()
        precondition(transaction.apply(.init(brightness: 10, contrast: 8, saturation: 3)) {
            applied[$0] = $1
            return true
        })
        let before = applied
        precondition(!transaction.apply(PlaybackPicture.Preset.night.values) { field, value in
            guard field != .contrast else { return false }
            applied[field] = value
            return true
        })
        precondition(applied == before && transaction.selection == before)
        precondition(!transaction.apply(original) { field, value in field == .brightness && value == 0 })
        precondition(transaction.selection == nil)
        precondition(transaction.apply(original) { applied[$0] = $1; return true })
        precondition(applied == original && transaction.selection == original)
        print("PASS  Viewer settings, TV timing, window, capture limits, scrub cancellation and picture rollback")
    }
}
