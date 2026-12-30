import Foundation

/// Keeps every shared task thread busy, as the first minute after a launch can, until `release`.
/// Waits that need one of those threads cannot finish meanwhile.
@MainActor struct BusyTaskPool {
    private let gate = DispatchSemaphore(value: 0)
    private let probe = DispatchSemaphore(value: 0)
    private let jobs = ProcessInfo.processInfo.activeProcessorCount * 4

    init() async {
        for _ in 0..<jobs { Task.detached(priority: .userInitiated) { [gate] in Self.block(on: gate) } }
        await Self.mainQueue(0.2)
        Task.detached(priority: .userInitiated) { [probe] in probe.signal() }
    }

    var isFull: Bool { probe.wait(timeout: .now()) == .timedOut }

    /// Remote focus arrives in a main queue callback, which outranks a test's own task.
    func wait(for done: @escaping @MainActor () -> Bool, after action: @escaping @MainActor () -> Void) async {
        DispatchQueue.main.async { MainActor.assumeIsolated(action) }
        for _ in 0..<100 where !done() { await Self.mainQueue(0.05) }
    }

    func release() { for _ in 0..<jobs { gate.signal() } }

    private nonisolated static func block(on gate: DispatchSemaphore) { gate.wait() }

    private static func mainQueue(_ seconds: Double) async {
        await withCheckedContinuation { done in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.resume() }
        }
    }
}
