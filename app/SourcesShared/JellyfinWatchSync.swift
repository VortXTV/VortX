import Foundation

struct JellyfinWatchMark: Equatable, Sendable {
    let watched: Bool
    let positionMS: Int64
    let updatedAt: Int64
    let remoteStamp: String?

    init(_ watched: Bool, positionMS: Int64 = 0, updatedAt: Int64 = 0, remoteStamp: String? = nil) {
        self.watched = watched
        self.positionMS = positionMS
        self.updatedAt = updatedAt
        self.remoteStamp = remoteStamp
    }
}

@MainActor
enum JellyfinWatchSync {
    static func reconcile(
        previous: Bool?, current: () -> Bool,
        local: () async -> JellyfinWatchMark?, remote: () async -> JellyfinWatchMark?,
        apply: (JellyfinWatchMark, Bool) async -> Bool, send: (Bool) async -> Bool
    ) async -> Bool? {
        guard current(), let here = await local(), current(), let there = await remote(), current() else { return nil }
        if here.watched == there.watched {
            guard await local()?.watched == here.watched, current() else { return nil }
            return here.watched
        }
        // Only an agreed checkpoint proves that a missing flag is an intentional reset.
        // A new resume is not an explicit reset. Preserve partial progress on either side.
        let desired = previous.map { !$0 } ?? true
        let importing = there.watched == desired
        guard (here.watched ? there : here).positionMS == 0,
              await remote() == there, current(), await local() == here, current() else { return nil }
        let accepted = importing ? await apply(here, desired) : await send(desired)
        // A queued mutation or a 2xx alone cannot advance the shared checkpoint.
        guard accepted, current(), await remote()?.watched == desired, current(),
              await local()?.watched == desired, current() else { return nil }
        return desired
    }
}
