import SwiftUI

/// Progress callbacks are throttled and may deliver a resumed prefix in one
/// update. Use a short rolling window of actual bytes, never progress fractions.
struct DownloadRateWindow {
    struct Input: Equatable {
        let transfer: UUID
        let bytes: Int64
        var task: Int?
        var attempt: UUID?

        func belongs(to other: Self) -> Bool {
            transfer == other.transfer && task == other.task && attempt == other.attempt
        }
    }

    private var baseline: [(time: Double, bytes: Int64)] = []
    private(set) var latest: Input?
    private(set) var speed: String?
    var spokenSpeed: String? {
        speed.map { $0.dropLast(5) + " " + String(localized: "megabytes per second") }
    }

    @discardableResult mutating func record(_ input: Input, now: Double) -> String? {
        guard input.bytes >= 0, now.isFinite else { self = Self(); return nil }
        if let latest, let last = baseline.last,
           !input.belongs(to: latest) || input.bytes < latest.bytes || now <= last.time || now - last.time >= 3 {
            self = Self()
        }
        latest = input
        baseline.removeAll { now - $0.time > 4 }
        if let first = baseline.first, now - first.time >= 0.5 {
            let rate = Double(input.bytes - first.bytes) / 1e6 / (now - first.time)
            speed = rate > 0 && rate < 0.005 ? "<0.01 MB/s" : String(format: "%.2f MB/s", rate)
        }
        if now - (baseline.last?.time ?? -.infinity) >= 0.25 {
            baseline.append((now, input.bytes))
        }
        return speed
    }
}

struct DownloadRateLabel: View {
    typealias Input = DownloadRateWindow.Input
    private let reading: Input?
    @Environment(\.scenePhase) private var phase
    @State private var window = DownloadRateWindow()

    static func input(_ record: DownloadRecord) -> Input? {
        guard record.state == .downloading, !record.isHLSPackage, record.heldForOwner != true,
              record.taskIdentifier != nil || record.macDownloadAttemptID != nil else { return nil }
        return Input(transfer: record.id, bytes: record.bytesDone,
                     task: record.taskIdentifier, attempt: record.macDownloadAttemptID)
    }

    init(record: DownloadRecord) { reading = Self.input(record) }
    init(transfer: UUID, bytes: Int64) { reading = Input(transfer: transfer, bytes: bytes) }

    var body: some View {
        let visible = phase == .active ? reading : nil
        HStack(spacing: 6) {
            if let visible, let latest = window.latest, visible.belongs(to: latest),
               visible.bytes >= latest.bytes, let speed = window.speed {
                Label {
                    Text(verbatim: speed).monospacedDigit()
                } icon: {
                    Image(systemName: "arrow.down")
                }
                .font(.subheadline)
                .accessibilityLabel("Download speed")
                .accessibilityValue(Text(verbatim: window.spokenSpeed ?? speed))
            }
        }
        .task(id: visible) {
            guard !Task.isCancelled else { return }
            guard let visible else { window = DownloadRateWindow(); return }
            window.record(visible, now: ProcessInfo.processInfo.systemUptime)
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            if !Task.isCancelled, window.latest == visible { window = DownloadRateWindow() }
        }
        .onDisappear { window = DownloadRateWindow() }
    }
}
