import Foundation

@main @MainActor enum RecentPlaybackTests {
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("fixture")
        let recorder = RecentPlayback(file: file)
        let a = UUID(), b = UUID()
        let empty = await recorder.read()
        precondition(empty == nil)
        recorder.record(.begin, screen: a, now: 3)
        let opening = await recorder.read()
        precondition(opening?.value.stage == .opening && opening?.value.first == nil)
        recorder.record(.begin, screen: a, now: 5)
        recorder.record(.started, screen: a, now: 5.25)
        recorder.record(.started, screen: a, now: 8)
        let started = await recorder.read()
        precondition(started?.value.first == 9 && started?.value.latest == 9)
        recorder.record(.load, screen: a, now: 55)
        recorder.record(.started, screen: a, now: 63)
        recorder.record(.failed, screen: a, now: 999)
        recorder.record(.closed, screen: a, now: 1200)
        guard let report = await recorder.read() else { fatalError("missing interruption") }
        precondition(report.value.stage == .interrupted && report.value.first == 9 && report.value.latest == 32)
        precondition(report.value.reloads == 1 && report.value.failures == 1)
        let bytes = try Data(contentsOf: file)
        precondition(Array(bytes) == [1, report.value.stage.rawValue, 9, 32, 1, 1])
        print("PASS one six-byte record, aggregate startup and reopen times, no playback length or identity")

        precondition(report.value.description.contains("2.25 s") && report.value.description.contains("8.00 s"))
        recorder.record(.begin, screen: a, now: 0)
        recorder.record(.started, screen: a, now: 1)
        recorder.record(.load, screen: a, now: 50)
        recorder.record(.failed, screen: a, now: 50.5)
        let remount = await recorder.read()
        precondition(remount?.value.stage == .failedToStart && remount?.value.latest == 2 && remount?.value.first == 4)
        print("PASS a failed replacement is distinct from an error while playing and includes both startup durations")
        recorder.record(.begin, screen: b, now: 22)
        recorder.record(.started, screen: a, now: 23)
        recorder.record(.closed, screen: a, now: 25)
        let oldClear = await recorder.clear(report)
        let current = await recorder.read()
        precondition(!oldClear && current?.value.stage == .opening && current?.value.first == nil)
        recorder.record(.failed, screen: b, now: 250)
        recorder.record(.closed, screen: b, now: 260)
        _ = await recorder.read() // Simulate relaunch after the asynchronous checkpoint reaches disk.
        let relaunched = RecentPlayback(file: file)
        guard let failed = await relaunched.read() else { fatalError("expected durable startup failure") }
        precondition(failed.value.stage == .failedToStart && failed.value.latest == 240 && failed.value.first == nil)
        let cleared = await relaunched.clear(failed)
        let erased = await relaunched.read()
        precondition(cleared && erased == nil && !FileManager.default.fileExists(atPath: file.path))
        print("PASS supersession, stale reset, clipped startup failure, relaunch and explicit erasure")

        for invalid in [[1, 0], [1, 255, 3, 2, 1, 1], [1, 1, 0, 241, 0, 0],
                        [2, 1, 0, 1, 0, 0], [1, 1, 0, 1, 200, 200], [1, 1, 255, 255, 0, 0, 0]] as [[UInt8]] {
            try Data(invalid).write(to: file)
            let value = await relaunched.read()
            precondition(value == nil && !FileManager.default.fileExists(atPath: file.path))
        }
        for delta in [-86_401, 3_600] {
            try bytes.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double(delta))], ofItemAtPath: file.path)
            let value = await relaunched.read()
            precondition(value == nil && !FileManager.default.fileExists(atPath: file.path))
        }
        print("PASS malformed, oversized, expired and future-dated cache entries are rejected and removed")

        try bytes.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_410)], ofItemAtPath: file.path)
        relaunched.removeExpired()
        for _ in 0..<100 where FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!FileManager.default.fileExists(atPath: file.path),
                     "expired summary still present at launch without a Tools read")
        print("PASS stale playback is purged at launch without opening Tools")

        recorder.record(.begin, screen: a, now: 10)
        recorder.record(.closed, screen: a, now: 11)
        let stopped = await recorder.read()
        precondition(stopped?.value.stage == .closedDuringStart && stopped?.value.latest == 4)
        recorder.record(.begin, screen: b, now: 100)
        for _ in 0...12 {
            recorder.record(.failed, screen: b, now: 101)
            recorder.record(.load, screen: b, now: 101)
        }
        recorder.record(.started, screen: b, now: 102)
        recorder.record(.closed, screen: b, now: 10_000)
        let closed = await recorder.read()
        precondition(closed?.value.stage == .closed && closed?.value.failures == 9 && closed?.value.reloads == 9)
        precondition(closed?.value.first == 8 && closed?.value.latest == 4)
        print("PASS dismissal before startup, capped counters and a successful retry")

        let nextBoot = RecentPlayback(file: file)
        let retained = await nextBoot.read()
        precondition(retained?.value == closed?.value, "first restore discarded the previous session")
        nextBoot.record(.begin, screen: a)
        nextBoot.retire()
        nextBoot.record(.started, screen: a)
        let retired = await nextBoot.read()
        precondition(retired == nil && !FileManager.default.fileExists(atPath: file.path),
                     "old playback survived a credential transition")
        nextBoot.record(.begin, screen: b)
        nextBoot.record(.started, screen: b)
        let fresh = await nextBoot.read()
        precondition(fresh?.value.stage == .started)
        let late = RecentPlayback(file: file)
        late.retire()
        let unseen = await late.read()
        precondition(unseen == nil, "a transition before the first Tools visit must also discard old data")
        print("PASS first restore, account retirement, late callback and cold access")
    }
}
