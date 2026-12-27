import Combine
import Foundation

extension CoreBridge {
    /// Watch the launch already dispatched by the press. Events are wake-ups only.
    /// Re-read the accepted frame after cancelling subscriptions, including on timeout.
    /// A revoked press returns nil. An admitted miss returns [] for the player to backfill.
    @MainActor
    func awaitCWLaunchEpisodes(for titleID: String,
                               deadline: ContinuousClock.Instant = .now + .milliseconds(1_500),
                               isCurrent: @MainActor () -> Bool,
                               sourceReady: @MainActor () -> Bool = { true }) async -> [CoreVideo]? {
        guard !Task.isCancelled, isCurrent() else { return nil }
        func ready() -> Bool {
            metaDetails?.appleCWLaunchEpisodes(for: titleID).isEmpty == false && sourceReady()
        }
        if !ready(), ContinuousClock.now < deadline {
            let (wakes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            // Install both observers before checking again. A stream-only publication can
            // supply the exact prepared source after the episode list has already arrived.
            let updates = metaDetailsPublisher.map { _ in () }
                .merge(with: streamsEpochPublisher.map { _ in () })
                .sink(receiveCompletion: { _ in signal.finish() }, receiveValue: { signal.yield(()) })
            let expiry = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                signal.finish()
            }
            defer {
                expiry.cancel()
                updates.cancel()
                signal.finish()
            }
            signal.yield(())
            for await _ in wakes {
                guard !Task.isCancelled, isCurrent() else { return nil }
                if ContinuousClock.now >= deadline || ready() { break }
            }
        }
        guard !Task.isCancelled, isCurrent() else { return nil }
        return metaDetails?.appleCWLaunchEpisodes(for: titleID) ?? []
    }
}
