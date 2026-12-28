import Combine
import Foundation

// Synthetic frame publisher. EpisodePlaybackIdentityTests covers the production
// appleCWLaunchEpisodes identity checks, including wrong routes and duplicate IDs.
struct CoreVideo: Equatable { let id: String }
struct Details {
    let id: String
    let rows: [CoreVideo]
    func appleCWLaunchEpisodes(for requested: String) -> [CoreVideo] { id == requested ? rows : [] }
}

@MainActor final class CoreBridge {
    var metaDetails: Details?
    var owner = true
    var prepared = false
    var subscriptions = 0
    var cancellations = 0
    var reads = 0
    var onCancel: (() -> Void)?
    let metadata = CurrentValueSubject<Details?, Never>(nil)
    let streams = CurrentValueSubject<Int, Never>(0)
    var metaDetailsPublisher: AnyPublisher<Details?, Never> { observe(metadata) }
    var streamsEpochPublisher: AnyPublisher<Int, Never> { observe(streams) }
    private func observe<V>(_ subject: CurrentValueSubject<V, Never>) -> AnyPublisher<V, Never> {
        subject.handleEvents(receiveSubscription: { _ in self.subscriptions += 1 },
                             receiveCancel: { self.cancellations += 1; self.onCancel?() }).eraseToAnyPublisher()
    }
    func start(preparedPick: Bool = false, timeout: Duration = .seconds(2)) -> Task<[CoreVideo]?, Never> {
        Task {
            await awaitCWLaunchEpisodes(for: "show", deadline: .now + timeout,
                                        isCurrent: { self.reads += 1; return self.owner },
                                        sourceReady: { !preparedPick || self.prepared })
        }
    }
    func until(_ condition: () -> Bool) async {
        let limit = ContinuousClock.now + .seconds(1)
        while !condition() {
            precondition(ContinuousClock.now < limit, "missing publication")
            await Task.yield()
        }
    }
}

@main enum AppleCWLaunchInventoryTests {
    @MainActor static func main() async {
        let rows = [CoreVideo(id: "e"), CoreVideo(id: "e")]
        let exact = Details(id: "show", rows: rows)
        let cached = CoreBridge()
        cached.metaDetails = exact
        let resident = await cached.start().value
        precondition(resident == rows && cached.subscriptions == 0)
        cached.owner = false
        let rejected = await cached.start().value
        precondition(rejected == nil && cached.subscriptions == 0)

        let core = CoreBridge()
        let first = core.start(preparedPick: true)
        await core.until { core.subscriptions == 2 && core.reads >= 2 }
        core.metaDetails = Details(id: "other", rows: rows)
        let initial = core.reads
        core.metadata.send(exact)
        await core.until { core.reads > initial }
        precondition(core.cancellations == 0, "the event payload cannot substitute for committed state")
        core.metaDetails = exact
        let changed = core.reads
        core.metadata.send(exact)
        await core.until { core.reads > changed }
        precondition(core.cancellations == 0, "a prepared launch still needs its own source")
        core.prepared = true
        core.streams.send(1)
        let answer = await first.value
        precondition(answer == rows && core.cancellations == 2)

        let pending = CoreBridge()
        let cancelled = pending.start()
        let concurrent = pending.start()
        await pending.until { pending.subscriptions == 4 }
        cancelled.cancel()
        let abandoned = await cancelled.value
        precondition(abandoned == nil && pending.cancellations == 2)
        pending.metaDetails = exact
        pending.metadata.send(nil)
        let separate = await concurrent.value
        precondition(separate == rows && pending.cancellations == 4, "cancellation must be per press")

        let revoked = CoreBridge()
        let stale = revoked.start()
        await revoked.until { revoked.subscriptions == 2 }
        revoked.onCancel = { [weak revoked] in revoked?.owner = false }
        revoked.metaDetails = exact
        revoked.metadata.send(exact)
        let lost = await stale.value
        precondition(lost == nil && revoked.cancellations == 2, "teardown can revoke the owner")

        let noEvent = CoreBridge()
        let final = noEvent.start(timeout: .milliseconds(120))
        await noEvent.until { noEvent.reads >= 2 }
        noEvent.metaDetails = exact
        let atDeadline = await final.value
        precondition(atDeadline == rows && noEvent.cancellations == 2, "final authoritative read")
        let empty = CoreBridge()
        let miss = await empty.start(timeout: .milliseconds(30)).value
        precondition(miss == [] && empty.cancellations == 2, "an admitted timeout permits backfill")
        print("PASS CW inventory, wrong frame, prepared source, concurrent cancellation, revocation and final read")
    }
}
