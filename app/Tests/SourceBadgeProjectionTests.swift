import Foundation
import Combine
import os

// Synthetic account, picker, native transport and isolated preferences. The projection under test is production code.
enum ContinueWatchingPreferences { static let selectionEpoch: UInt64 = 1 }
enum RemoteConfig {
    static let allow = OSAllocatedUnfairLock(initialState: true)
    static let snapshot = Snapshot()
    struct Snapshot {
        func isFeatureOn(_ key: String, default fallback: Bool) -> Bool {
            key == "profileBadgeSync" && allow.withLock { $0 }
        }
    }
}
struct VortxCABI {}
struct VortxNativeRuntime {
    init(abi: VortxCABI, ownerID: String, ownerName: String) throws {}
    func close() -> Bool { true }
    func resolve(_ query: String) throws -> String {
        precondition(query == #"{"kind":"profile_features"}"#)
        return #"{"kind":"profile_features","badgeSettingsVersion":1}"#
    }
}
enum PlaybackMutationTarget: Equatable, Sendable {
    enum Scope { case account, device }
    struct Credential: Equatable, Sendable { let scope: Scope; let namespace: String }
    struct Binding: Equatable, Sendable { let credential: Credential; let profileID: UUID }
    case native(Binding?)
}
@MainActor enum VortXSyncManager {
    static func suppressHousekeeping(_ writes: @escaping @MainActor () -> Void) { writes() }
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    struct Viewer { let id: UUID; var isKids: Bool }
    @Published var profiles: [Viewer] = []
    @Published var activeID: UUID?
    @Published var pickedThisLaunch = true
    var active: Viewer? { profiles.first { $0.id == activeID } }
    var needsPicker: Bool { !pickedThisLaunch }
    var sourceBadgeViewer: SourceBadgeViewer?
    var accepted: PlaybackMutationTarget?
    func nativePreferenceProjectionMatches(_ target: PlaybackMutationTarget) -> Bool { target == accepted }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var actions = [VortxJSON]()
    var held: (@Sendable () -> Bool)?
    func saveNativeSourceBadges(_ change: SourceBadgePatch, expected: NativeBadgeRecord, target: PlaybackMutationTarget,
                                current: @escaping @Sendable () -> Bool) async throws {
        precondition(current())
        held = current
        actions.append(expected.action(change)!)
    }
}

@main enum TestProjection {
    @MainActor static func main() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProfileStore.shared
        let id = UUID()
        let target = PlaybackMutationTarget.native(.init(credential: .init(scope: .account, namespace: "A"), profileID: id))
        let viewer = SourceBadgeViewer(profile: id.uuidString, prefix: SourceBadgeChoice.ownerPrefix("A"), epoch: 1)
        let other = SourceBadgeViewer(profile: id.uuidString, prefix: SourceBadgeChoice.ownerPrefix("B"), epoch: 2)
        store.profiles = [.init(id: id, isKids: false)]
        store.activeID = id
        store.sourceBadgeViewer = viewer
        store.accepted = target
        let bridge = NativeBadgeProjection(defaults: defaults)
        let idString = id.uuidString
        func snapshot(_ revision: Int64, _ style: String) -> VortxJSON {
            .object(["activeProfileId": .string(idString), "roster": .object(["profiles": .object([
                idString: .object(["id": .string(idString), "rev": .integer(revision), "deleted": .bool(false),
                                   "parental": .object(["kids": .bool(false)]), "settings": .object(["badgeStyle": .string(style)])])
            ])])])
        }
        let state = snapshot(1, "plain")
        func local() -> SourceBadgeChoice { .read(viewer.key, defaults: defaults) }
        bridge.publish(state: state, target: target)
        precondition(local().style == "plain" && CoreBridge.shared.actions.isEmpty)
        let original = local()
        let basis = bridge.basis
        var next = original
        next.answer("tinted")
        bridge.choose(next, from: original, viewer: viewer, basis: basis)
        next.tints = ["audio": "#AABBCC"]
        bridge.choose(next, from: local(), viewer: viewer, basis: basis)
        try await Task.sleep(for: .milliseconds(300))
        precondition(local() == next && CoreBridge.shared.actions.count == 1)
        precondition(CoreBridge.shared.actions[0]["edits"]?.array?.count == 3)
        store.pickedThisLaunch = false
        store.pickedThisLaunch = true
        precondition(CoreBridge.shared.held?() == false)
        bridge.choose(original, from: local(), viewer: viewer, basis: basis)
        precondition(local() == next)
        store.sourceBadgeViewer = other
        bridge.publish(state: state, target: target)
        precondition(SourceBadgeChoice.read(other.key, defaults: defaults) == SourceBadgeChoice())
        precondition(bridge.basis == nil)
        store.sourceBadgeViewer = viewer
        store.profiles = [.init(id: id, isKids: true)]
        bridge.publish(state: state, target: target)
        precondition(bridge.basis == nil)
        store.profiles = [.init(id: id, isKids: false)]
        bridge.publish(state: state, target: target)
        var last = local()
        last.answer("classic")
        bridge.choose(last, from: local(), viewer: viewer, basis: bridge.basis)
        SourceBadgeChoice.store(original, profile: viewer.key, defaults: defaults)
        try await Task.sleep(for: .milliseconds(300))
        precondition(CoreBridge.shared.actions.count == 1 && local() == original)
        bridge.choose(last, from: local(), viewer: viewer, basis: bridge.basis)
        let newer = snapshot(2, "tinted")
        bridge.publish(state: newer, target: target)
        try await Task.sleep(for: .milliseconds(300))
        precondition(CoreBridge.shared.actions.count == 1 && local().style == "tinted",
                     "A concurrent revision must retire an unsent edit")
        let predecessor = bridge.basis!.record
        var follow = local()
        follow.answer("plain")
        bridge.choose(follow, from: local(), viewer: viewer, basis: bridge.basis)
        // A remote edit lands between our write and the next roster read.
        bridge.publish(state: snapshot(3, "classic"), target: target,
                       acknowledging: (predecessor, SourceBadgePatch(settings: ["badgeStyle": "plain"])))
        try await Task.sleep(for: .milliseconds(300))
        precondition(CoreBridge.shared.actions.count == 1 && local().style == "classic",
                     "A conflicting post-commit snapshot must retire the pending edit")
        let confirmed = bridge.basis!.record
        var colour = local()
        colour.tints = ["audio": "#FFEE22"]
        bridge.choose(colour, from: local(), viewer: viewer, basis: bridge.basis)
        bridge.publish(state: snapshot(4, "tinted"), target: target,
                       acknowledging: (confirmed, SourceBadgePatch(settings: ["badgeStyle": "tinted"])))
        try await Task.sleep(for: .milliseconds(300))
        precondition(local().style == "tinted" && local().tints == colour.tints && CoreBridge.shared.actions.count == 2)
        let followUp = CoreBridge.shared.actions[1]["edits"]?.array
        precondition(followUp?.count == 1 && followUp?.first?["field"] == .string("badgeTints"))
        last.answer("plain")
        bridge.choose(last, from: local(), viewer: viewer, basis: bridge.basis)
        RemoteConfig.allow.withLock { $0 = false }
        try await Task.sleep(for: .milliseconds(300))
        precondition(CoreBridge.shared.actions.count == 2 && local() == last)
        print("PASS selected adult, sparse projection, colour coalescing, stale picker, changed account, child, force-off")
    }
}
