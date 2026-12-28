import Foundation
import SwiftUI

// These are only the fields the supervised download list supplies to its label.
struct DownloadRecord {
    enum State { case downloading, paused, completed }
    var id = UUID(), bytesDone: Int64 = 0, state: State = .downloading
    var taskIdentifier: Int? = 1, macDownloadAttemptID: UUID?
    var isHLSPackage = false, heldForOwner: Bool?
}

@main @MainActor enum PlaybackMeterTests {
    static func main() {
        func check(_ value: Bool, _ message: String) {
            guard value else { print("FAIL", message); exit(1) }
            print("PASS", message)
        }
        typealias Input = PlaybackMeterInput
        check(Input.bounds(at: 8, ranges: [(11, 15), (5, 10), (0, 5), (10, 10.5), (20, 50)]) == 0...10.5,
              "merge adjacent ranges covering the current playhead without crossing holes")
        check(Input.bounds(at: 3, ranges: [(0, 2), (4, 8), (4, 1), (.nan, 10), (0, .infinity)]) == nil &&
              Input.bounds(at: .nan, ranges: [(0, 10)]) == nil, "unknown and disjoint ranges cannot manufacture a buffer")
        check(Input.totalBytes([]) == nil && Input.totalBytes([0, 20, 10]) == 30 &&
              Input.totalBytes([1, -1]) == nil && Input.totalBytes([.max, 1]) == nil,
              "unreported access events and overflow are distinct from measured zero")
        let history = PlaybackMeterHistory()
        var input = Input(path: .direct, revision: 1, running: true)
        input.ahead = 8
        input.cached = 10...22
        input.dropped = 100
        input.bytes = 2_000_000
        var output = ["Built-in speaker"]
        func sample(_ now: Double) -> [String: PlaybackInfo.Row] {
            let sections = history.sample(input, output: output, now: now, thermal: .fair)
            return Dictionary(uniqueKeysWithValues: sections.flatMap(\.rows).map { ($0.id, $0) })
        }
        let first = sample(0)
        check(first["Player input"] == nil && first["Recent drops"] == nil && first["Thermal state"]?.value == "Fair",
              "first sample establishes a baseline without claiming pre-panel bytes or drops")
        check(first["Buffered range"]?.value == "10.0–22.0 s" && first["Buffered ahead"]?.value == "8.0 s",
              "range and forward duration retain stable seconds")
        input.bytes = 3_500_000
        input.dropped = 102
        let next = sample(1.5)
        check(next["Player input"]?.value == "8.00 Mb/s" && next["Recent drops"]?.value == "2",
              "monotonic elapsed time drives byte and drop deltas")
        check(sample(2.5)["Player input"]?.value == "0.00 Mb/s", "unchanged observed bytes are measured zero")
        input.bytes = 125
        input.dropped = 0
        let restart = sample(3.5)
        check(restart["Player input"] == nil && restart["Recent drops"] == nil, "counter rollback discards old history")
        input.bytes = nil
        input.path = .demux
        input.inputBytesPerSecond = 750_000
        check(sample(4.5)["Player input"]?.value == "6.00 Mb/s", "demux input is a byte rate, independent of declared bitrate")
        input.inputBytesPerSecond = -1
        input.ahead = .nan
        let missing = sample(5.5)
        check(missing["Buffered ahead"] == nil && missing["Player input"] == nil, "invalid readings stay missing")
        input.inputBytesPerSecond = 125_000
        input.ahead = 3
        for i in 6...90 {
            input.dropped = i
            input.ahead = Double(i)
            _ = sample(Double(i))
        }
        let full = sample(91)
        check(full["Buffer history"]?.trend.count == 31 && full["Buffer history"]?.trend.first == 61 &&
              full["Recent drops"]?.value == "29", "history is bounded by both 30 seconds and sample count")
        output = ["HDMI"]
        check(sample(92)["Buffer history"] == nil, "output changes reset the window")
        input.path = .remux
        check(sample(93)["Buffer history"] == nil, "transport changes reset the window")
        input.revision += 1
        check(sample(94)["Buffer history"] == nil, "a completed seek between polls resets the window")
        input.running = false
        check(sample(95)["Buffer history"] == nil, "pausing cannot distort recent render pace")
        input.running = true
        input.outputCount = 300
        input.path = .demux
        _ = sample(96)
        input.outputCount = 350
        let pace = sample(97)
        check(pace["Render interval"]?.value == "20.0 ms", "measured render interval uses actual drawable count and elapsed time")
        for i in 98...116 {
            input.outputCount! += i > 114 ? 20 : 50
            _ = sample(Double(i))
        }
        input.outputCount! += 50
        check(sample(117)["Render p50 / p95"]?.value == "20.0 / 50.0 ms", "nearest-rank percentiles are over measured one-second averages")
        let stalled = sample(118)
        check(stalled["Render interval"] == nil, "no new drawable cannot imply a frame duration")
        check(sample(130)["Buffer history"] == nil, "an interruption clears stale history")
        history.reset()
        check(sample(131)["Buffer history"] == nil, "hidden or revoked samples retire all history")
        input.path = .hlsRemux
        input.bytes = 1_000_000
        input.sourceBytes = 2_000_000
        input.outputCount = nil
        input.totalFrameDelay = 0.125
        _ = sample(132)
        input.bytes = 2_000_000
        input.sourceBytes = 6_000_000
        let remux = sample(133)
        check(remux["Player input"]?.value == "8.00 Mb/s" && remux["Source input"]?.value == "32.00 Mb/s"
              && remux["Total frame delay"]?.value == "125.0 ms",
              "the local consumer and source can move different byte counts while display delay is cumulative")
        input.sourceEpoch = 1
        check(sample(134)["Player input"] == nil, "a replaced reader needs a fresh byte baseline")
        input.path = .sampleBuffer
        input.outputCount = 12
        input.activeTransferMbps = 0.4
        _ = sample(135)
        input.outputCount = 37
        let queued = sample(136)
        check(queued["Queue interval"]?.value == "40.0 ms" && queued["Render interval"] == nil,
              "frame queue activity is distinct from drawable activity")
        check(queued["Observed transfer"]?.value == "0.40 Mb/s" &&
              queued["Observed transfer"]?.spokenValue == "0.40 megabits per second",
              "active delivery time is distinct from wall time and uses consistent spoken units")
        input.activeTransferMbps = .nan
        check(sample(137)["Observed transfer"] == nil, "invalid transfer telemetry remains unavailable")
        let grouped = PlaybackInfo.sections([("Indicated bitrate", "12 Mbps"), ("Transfer rate", "17 Mbps")])
        check(grouped.first { $0.id == "Source details" }?.rows.first?.id == "Indicated bitrate" &&
              grouped.first { $0.id == "Performance" }?.rows.first?.id == "Transfer rate",
              "server claims stay separate from measured transfer throughput")

        var record = DownloadRecord()
        var rate = DownloadRateWindow()
        let key = DownloadRateLabel.input(record)!
        check(rate.record(key, now: 0) == nil, "download starts without a fictitious rate")
        record.bytesDone = 1_500_000
        check(rate.record(DownloadRateLabel.input(record)!, now: 0.75) == "2.00 MB/s", "download bytes use elapsed time and decimal MB/s")
        check(rate.spokenSpeed == "2.00 megabytes per second", "spoken download units are unambiguous")
        record.bytesDone = 1_800_000
        record.taskIdentifier = 2
        check(rate.record(DownloadRateLabel.input(record)!, now: 1.5) == nil, "retries do not inherit the preceding task")
        record.bytesDone = 1_000
        check(rate.record(DownloadRateLabel.input(record)!, now: 2.5) == nil, "resumed prefix changes reset the download baseline")
        record.bytesDone = 2_000_000
        check(rate.record(DownloadRateLabel.input(record)!, now: 9) == nil, "long gaps do not display old throughput")
        record.taskIdentifier = nil
        check(DownloadRateLabel.input(record) == nil, "a stale record without a task cannot measure a transfer")
        record.macDownloadAttemptID = UUID()
        check(DownloadRateLabel.input(record) != nil, "external Mac attempts also have exact ownership")
        record.macDownloadAttemptID = UUID()
        check(rate.record(DownloadRateLabel.input(record)!, now: 10) == nil, "external attempt replacements clear speed")
        record.state = .paused
        check(DownloadRateLabel.input(record) == nil, "paused rows do not meter")
        record.state = .downloading
        record.isHLSPackage = true
        check(DownloadRateLabel.input(record) == nil, "HLS time coverage never becomes bytes")
        record.isHLSPackage = false
        record.heldForOwner = true
        check(DownloadRateLabel.input(record) == nil, "held transfers never provide a reading")
    }
}
