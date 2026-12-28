import Foundation

/// Owned by one visible Playback info task. No timer, stream handle, source
/// metadata or persistent store. A sample after a seek needs a fresh baseline.
@MainActor final class PlaybackMeterHistory {
    private struct Point {
        let time: Double
        let input: PlaybackMeterInput
        let megabits: Double?
        let renderInterval: Double?
    }

    private var points: [Point] = []
    private var output: [String] = []
    private var routeStamp: Int?

    func reset() {
        points.removeAll(keepingCapacity: true)
        output.removeAll()
        routeStamp = nil
    }

    func sample(_ reading: PlaybackMeterInput, output: [String], routeStamp: Int? = nil, now: Double,
                thermal: ProcessInfo.ThermalState) -> [PlaybackInfo.Section] {
        guard now.isFinite else { reset(); return [] }
        var input = reading
        if input.path != .demux { input.inputBytesPerSecond = nil }
        if input.path != .demux && input.path != .sampleBuffer { input.outputCount = nil }
        if input.path != .hlsRemux { input.sourceBytes = nil }
        if let seconds = input.ahead, !(0...604_800).contains(seconds) { input.ahead = nil }
        if let bytes = input.bytes, bytes < 0 { input.bytes = nil }
        if let drops = input.dropped, drops < 0 { input.dropped = nil }
        if let bytes = input.sourceBytes, bytes < 0 { input.sourceBytes = nil }
        if let last = points.last {
            let old = last.input
            if self.output != output || self.routeStamp != routeStamp || old.path != input.path ||
                old.revision != input.revision ||
                old.running != input.running || old.sourceEpoch != input.sourceEpoch || now <= last.time || now - last.time > 3 ||
                (input.sourceBytes ?? .max) < (old.sourceBytes ?? 0) ||
                (input.bytes ?? .max) < (old.bytes ?? 0) || (input.dropped ?? .max) < (old.dropped ?? 0) ||
                (input.outputCount ?? .max) < (old.outputCount ?? 0) {
                reset()
            }
        }
        self.output = output
        self.routeStamp = routeStamp
        var megabits: Double?
        var sourceRate: Double?
        var renderInterval: Double?
        if let rate = input.inputBytesPerSecond, rate >= 0 {
            megabits = Double(rate) * 8 / 1e6
        }
        if let last = points.last, now - last.time >= 0.25 {
            let elapsed = now - last.time
            if let bytes = input.bytes, let before = last.input.bytes {
                megabits = Double(bytes - before) * 8 / 1e6 / elapsed
            }
            if let bytes = input.sourceBytes, let before = last.input.sourceBytes {
                sourceRate = Double(bytes - before) * 8 / 1e6 / elapsed
            }
            // Each observation is a window mean at the measured boundary.
            // A queue submission does not demonstrate a presented frame.
            if input.running, let count = input.outputCount, let before = last.input.outputCount, count > before {
                renderInterval = elapsed * 1000 / Double(count - before)
            }
        }
        points.append(.init(time: now, input: input, megabits: megabits, renderInterval: renderInterval))
        points.removeAll { now - $0.time > 30 }
        if points.count > 31 { points.removeFirst(points.count - 31) }

        var live: [PlaybackInfo.Row] = []
        if let ahead = input.ahead {
            live.append(.init(id: "Buffered ahead", value: String(format: "%.1f s", ahead)))
        }
        if let cached = input.cached, cached.lowerBound.isFinite, cached.upperBound.isFinite {
            let name = input.path == .demux ? "Seekable cache" : "Buffered range"
            live.append(.init(id: name, value: String(format: "%.1f–%.1f s", cached.lowerBound, cached.upperBound)))
        }
        func rate(_ value: Double) -> String {
            value > 0 && value < 0.005 ? "<0.01 Mb/s" : String(format: "%.2f Mb/s", value)
        }
        if let active = input.activeTransferMbps, active > 0, active <= 1e6 {
            live.append(.init(id: "Observed transfer", value: rate(active)))
        }
        if let sourceRate { live.append(.init(id: "Source input", value: rate(sourceRate))) }
        if let megabits { live.append(.init(id: "Player input", value: rate(megabits))) }
        if let bytes = input.bytes {
            live.append(.init(id: "Input bytes", value: String(format: "%.2f MB", Double(bytes) / 1e6)))
        }
        if let renderInterval {
            let label = input.path == .sampleBuffer ? "Queue interval" : "Render interval"
            live.append(.init(id: label, value: String(format: "%.1f ms", renderInterval)))
        }
        if let delay = input.totalFrameDelay, (0...604_800).contains(delay) {
            live.append(.init(id: "Total frame delay", value: String(format: "%.1f ms", delay * 1000)))
        }
        if let state = Self.thermalLabel(thermal) {
            live.append(.init(id: "Thermal state", value: state))
        }
        var recent: [PlaybackInfo.Row] = []
        if points.count > 1, let before = points.first?.input.dropped, let after = input.dropped,
           points.allSatisfy({ $0.input.dropped != nil }) {
            recent.append(.init(id: "Recent drops", value: String(after - before)))
        }
        func plot(_ key: String, _ values: [Double?], format: String) {
            let known = values.compactMap { $0 }
            guard known.count > 1, let low = known.min(), let high = known.max() else { return }
            recent.append(.init(id: key, value: String(format: format, low, high), trend: values))
        }
        plot("Buffer history", points.map(\.input.ahead), format: "%.1f–%.1f s")
        plot("Input history", points.map(\.megabits), format: "%.2f–%.2f Mb/s")
        let intervals = points.compactMap(\.renderInterval).sorted()
        if intervals.count >= 5 {
            func percentile(_ percent: Int) -> Double { intervals[(intervals.count * percent + 99) / 100 - 1] }
            let label = input.path == .sampleBuffer ? "Queue p50 / p95" : "Render p50 / p95"
            recent.append(.init(id: label,
                                value: String(format: "%.1f / %.1f ms", percentile(50), percentile(95))))
        }
        let note: String
        if input.outputCount == nil {
            note = String(localized: "Individual frame times are unavailable.")
        } else if input.path == .sampleBuffer {
            note = String(localized: "Queue timing averages the gaps between frames sent for display each second. Individual frame times are unavailable.")
        } else {
            note = String(localized: "Render timing averages the gaps between drawable acquisitions each second. Individual frame times are unavailable.")
        }
        return [PlaybackInfo.Section(id: "Live measurements", rows: live, note: note),
                PlaybackInfo.Section(id: "Recent history · up to 30 s", rows: recent)].filter { !$0.rows.isEmpty }
    }

    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String? {
        switch state {
        case .nominal: String(localized: "Normal")
        case .fair: String(localized: "Fair")
        case .serious: String(localized: "Serious")
        case .critical: String(localized: "Critical")
        @unknown default: nil
        }
    }
}
