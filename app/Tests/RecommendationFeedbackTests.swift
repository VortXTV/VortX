import Combine
import Foundation

/// Isolated hosts. No user defaults suite, credentials, account, player or transport is opened.
private final class Values: UserDefaults, @unchecked Sendable {
    var values: [String: Any] = [:]
    var writable = true
    override func dictionaryRepresentation() -> [String: Any] { values }
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { if writable { values[key] = value } }
    override func removeObject(forKey key: String) { if writable { values[key] = nil } }
}

struct MetaPreview: Equatable {
    let id: String
    let type: String
    let name: String
}

struct UserProfile {
    let id: UUID
    var isKids = false
    var pin: String?
    var usesOwnAccount = false
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    @Published var activeID: UUID?
    @Published var profiles: [UserProfile] = []
    @Published var pickedThisLaunch = true
    var needsPicker: Bool { !pickedThisLaunch }
    var active: UserProfile? { profiles.first { $0.id == activeID } }
    var challenged = false
    struct Picker { let pinChallenge: UserProfile? }
    func pickerPresentation() -> Picker { Picker(pinChallenge: challenged ? active : nil) }
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
    var accepted = true
    func nativePreferenceProjectionMatches(_ target: PlaybackMutationTarget) -> Bool {
        accepted && target == CoreBridge.shared.current
    }
}
struct CredentialScopeRegistry {
    enum Scope: Equatable { case signedOutDevice, account(UUID) }
    struct Capture: Equatable {
        var scope: Scope
        var generation: UInt64 = 0
        var namespace: String {
            guard case let .account(id) = scope else { return "signed-out-device" }
            return "account." + id.uuidString.lowercased()
        }
    }
}
enum PlaybackMutationTarget: Equatable {
    struct Binding: Equatable {
        let profileID: UUID
        let credential: CredentialScopeRegistry.Capture
        let sessionGeneration = UUID()
    }
    case native(Binding?)
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { self == core.current }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var current = PlaybackMutationTarget.native(nil)
}
enum DevicePlaybackMemory {
    static let ownerKey = "test.owner"
    static let signedOutOwner = "signed-out-device"
}
@MainActor final class VortXSyncManager {
    static let shared = VortXSyncManager()
    struct Account { let id: String }
    enum Restore { case ready, restoring, failed }
    @Published var isSignedIn = true
    @Published var accountRestoreState = Restore.ready
    @Published var accountReconnectRequired = false
    @Published var backupUploadReconnectRequired = false
    var accountReconnectChanges: AnyPublisher<Bool, Never> {
        $accountReconnectRequired.removeDuplicates().eraseToAnyPublisher()
    }
    var backupUploadReconnectChanges: AnyPublisher<Bool, Never> {
        $backupUploadReconnectRequired.removeDuplicates().eraseToAnyPublisher()
    }
    @Published var nativeOwnAccountResyncUnavailable: [UUID] = []
    var account: Account?
    static let credentialScopeDidChangeNote = Notification.Name("fixture.owner.changed")
    static func suppressHousekeeping(_ writes: @escaping @MainActor () -> Void) { writes() }
}

enum CaptionLookStorage {
    static func reconcile(retaining profiles: Set<UUID>? = nil, binding: (UUID, String)? = nil) {
        preconditionFailure("Fixture defaults must not retire installed caption styles")
    }
}

enum LiveRecordingStorage {
    static func retire(profileID: UUID) { preconditionFailure("Fixture defaults must not remove installed recordings") }
    static func reconcile(retaining: Set<UUID>) { preconditionFailure("Fixture defaults must not prune installed recordings") }
}

@MainActor final class MovieWatchCounts {
    static let shared = MovieWatchCounts()
    func reconcile(retaining profiles: Set<UUID>) {}
    func install(profileID: UUID, stamp: String) {}
}

@main @MainActor enum RecommendationFeedbackTests {
    static func main() {
        let defaults = Values(suiteName: nil)!
        let profiles = ProfileStore.shared
        let core = CoreBridge.shared
        let sync = VortXSyncManager.shared
        let a = UUID(), b = UUID(), account = UUID()
        profiles.profiles = [UserProfile(id: a), UserProfile(id: b)]
        let store = RecommendationFeedback(defaults: defaults)
        func install(_ profile: UUID, _ id: UUID, _ slot: String = "original") {
            profiles.activeID = profile
            sync.account = .init(id: id.uuidString.lowercased())
            defaults.set(sync.account!.id, forKey: DevicePlaybackMemory.ownerKey)
            core.current = .native(.init(profileID: profile, credential: .init(scope: .account(id))))
            store.install(target: core.current, binding: slot)
        }
        let movie = MetaPreview(id: "Provider:Q/42?opaque=one", type: "movie", name: "  First\nStory  ")
        let series = MetaPreview(id: movie.id, type: "series", name: "A Series")
        let different = MetaPreview(id: movie.id.lowercased(), type: "movie", name: "Another")
        let source = [movie, series, different]
        precondition(store.viewer == nil)
        install(a, account)
        let viewer = store.viewer!
        let malformed = "vortx.local.detailPresentation.v1." + a.uuidString + "." + viewer.stamp
        defaults.set("invalid", forKey: malformed)
        guard store.detailData(for: viewer) == Data() else {
            print("FAIL malformed detail slot treated as first use")
            exit(1)
        }
        let details = Data("independent".utf8)
        precondition(store.saveDetailData(details, for: viewer))
        precondition(store.detailData(for: viewer) == details)
        precondition(store.rewindCaptionsEnabled(for: viewer))
        store.setRewindCaptions(false, for: viewer)
        precondition(!store.rewindCaptionsEnabled(for: viewer))
        let disabled = RecommendationFeedback(defaults: defaults)
        disabled.install(target: core.current, binding: "original")
        precondition(!disabled.rewindCaptionsEnabled(for: disabled.viewer!))
        store.setRewindCaptions(true, for: viewer)
        precondition(store.rewindCaptionsEnabled(for: viewer))
        precondition(store.postPlayEnabled(for: viewer))
        store.setPostPlay(false, for: viewer)
        precondition(!store.postPlayEnabled(for: viewer))
        store.setPostPlay(true, for: viewer)
        precondition(store.postPlayEnabled(for: viewer))
        let first = store.hide(movie, for: viewer)!
        precondition(store.visible(source) == [series, different] && source.count == 3)
        precondition(store.entries(for: viewer).map(\.name) == ["First Story"])
        let key = "vortx.local.hiddenRecommendations.v1." + a.uuidString
        let saved = defaults.data(forKey: key)!
        precondition(!String(decoding: saved, as: UTF8.self).contains("opaque"))
        precondition(store.hide(movie, for: viewer) == nil)
        precondition(store.undo(first) && store.visible(source) == source)
        precondition(!store.undo(first))
        let stale = store.hide(movie, for: viewer)!
        _ = store.hide(series, for: viewer)
        precondition(!store.undo(stale))
        let second = store.entries(for: viewer)[0]
        let rendered = store.revision
        precondition(store.restore(second, for: viewer, expectedRevision: rendered))
        precondition(store.visible(source) == [series, different])
        precondition(!store.restore(second, for: viewer, expectedRevision: rendered))
        _ = store.hide(series, for: viewer)
        precondition(!store.restore(second, for: viewer, expectedRevision: rendered))
        precondition(store.restore(second, for: viewer, expectedRevision: store.revision))
        let reopened = RecommendationFeedback(defaults: defaults)
        reopened.install(target: core.current, binding: "original")
        precondition(reopened.visible(source) == [series, different])
        precondition(reopened.rewindCaptionsEnabled(for: reopened.viewer!))
        precondition(reopened.postPlayEnabled(for: reopened.viewer!))
        profiles.pickedThisLaunch = false
        precondition(store.viewer == nil && store.entries(for: viewer).isEmpty)
        profiles.pickedThisLaunch = true
        precondition(store.hide(series, for: viewer) == nil)
        profiles.challenged = true
        precondition(store.viewer == nil)
        profiles.challenged = false
        profiles.profiles[0].pin = "set"
        precondition(store.viewer == nil)
        profiles.profiles[0].pin = nil
        profiles.profiles[0].isKids = true
        precondition(store.viewer == nil && store.hide(movie, for: viewer) == nil)
        profiles.profiles[0].isKids = false
        profiles.accepted = false
        precondition(store.viewer == nil)
        profiles.accepted = true
        sync.accountRestoreState = .restoring
        precondition(store.viewer == nil)
        sync.accountRestoreState = .ready
        let beforePull = store.viewer!
        sync.accountReconnectRequired = true
        precondition(store.viewer == nil)
        sync.accountReconnectRequired = false
        let beforeUpload = store.viewer!
        precondition(beforePull != beforeUpload && store.hide(series, for: beforePull) == nil)
        sync.backupUploadReconnectRequired = true
        sync.backupUploadReconnectRequired = false
        precondition(store.viewer != beforeUpload && store.hide(series, for: beforeUpload) == nil)
        let old = store.viewer!
        install(b, account)
        precondition(store.detailData(for: old) == nil && !store.saveDetailData(details, for: old))
        precondition(store.detailData(for: store.viewer!) == nil)
        precondition(store.saveDetailData(Data("other".utf8), for: store.viewer!))
        let secondaryDetails = "vortx.local.detailPresentation.v1." + b.uuidString + "." + store.viewer!.stamp
        precondition(store.postPlayEnabled(for: store.viewer!))
        precondition(store.rewindCaptionsEnabled(for: store.viewer!))
        precondition(!store.rewindCaptionsEnabled(for: old))
        store.setRewindCaptions(true, for: store.viewer!)
        store.setRewindCaptions(false, for: old)
        precondition(store.rewindCaptionsEnabled(for: store.viewer!))
        store.setPostPlay(true, for: store.viewer!)
        store.setPostPlay(false, for: old)
        precondition(store.postPlayEnabled(for: store.viewer!))
        precondition(store.entries(for: old).isEmpty && store.visible(source) == source)
        precondition(store.hide(series, for: old) == nil)
        _ = store.hide(series, for: store.viewer!)
        install(a, account)
        precondition(store.visible(source) == [series, different] && store.hide(series, for: old) == nil)
        let secondary = "vortx.local.hiddenRecommendations.v1." + b.uuidString
        precondition(defaults.data(forKey: secondary) != nil)
        let digest = String(repeating: "a", count: 64)
        let layout = "vortx.live.layout." + a.uuidString + "." + digest
        let group = layout + ".groups"
        let layoutB = "vortx.live.layout." + b.uuidString + "." + digest
        let groupB = layoutB + ".groups"
        let alternatives = layoutB + ".alternatives.station." + digest
        let unrelated = layoutB + ".other"
        let introB = "vortx.autoSkipIntro." + b.uuidString
        let titleSuffix = ".titleChoices.v1." + digest + "." + digest
        let removeB = ["vortx.local.seekPreviews.v1." + b.uuidString, introB + titleSuffix]
        let retainA = ["vortx.local.seekPreviews.v1." + a.uuidString,
                       "vortx.autoSkipIntro." + a.uuidString + titleSuffix, introB, introB + ".unrelated"]
        for key in removeB + retainA { defaults.set("stored", forKey: key) }
        let tripA = "vortx.local.downloadTrips.v1." + a.uuidString + "." + store.viewer!.stamp
        let tripB = "vortx.local.downloadTrips.v1." + b.uuidString + ".retired"
        defaults.set("one", forKey: tripA)
        defaults.set("two", forKey: tripB)
        let guideA = "vortx.live.layout." + a.uuidString + "." + store.viewer!.stamp + ".guide"
        let guideB = "vortx.live.layout." + b.uuidString + ".second.guide"
        let viewingA = "vortx.live.layout." + a.uuidString + "." + store.viewer!.stamp + ".viewing"
        let viewingB = "vortx.live.layout." + b.uuidString + ".second.viewing"
        for key in [layout, group, guideA, guideB, viewingA, viewingB, layoutB, groupB, alternatives, unrelated] {
            defaults.set("keep", forKey: key)
        }
        store.removeDeleted([b.uuidString])
        precondition(removeB.allSatisfy { defaults.string(forKey: $0) == nil })
        precondition(retainA.allSatisfy { defaults.string(forKey: $0) == "stored" })
        for key in removeB { defaults.set("stored", forKey: key) }
        guard defaults.string(forKey: tripB) == nil && defaults.string(forKey: tripA) == "one"
        else { print("FAIL deleted viewer retained trip consent"); exit(1) }
        guard defaults.string(forKey: viewingB) == nil, defaults.string(forKey: viewingA) == "keep"
        else { print("FAIL live viewing consent survived a profile deletion"); exit(1) }
        precondition(defaults.data(forKey: secondaryDetails) == nil && store.detailData(for: store.viewer!) == details)
        guard defaults.string(forKey: guideB) == nil && defaults.string(forKey: guideA) == "keep" &&
                defaults.string(forKey: layout) == "keep" else { print("FAIL explicit deletion of secondary guide"); exit(1) }
        guard [layoutB, groupB].allSatisfy({ defaults.string(forKey: $0) == nil }) &&
                [layout, group, alternatives, unrelated].allSatisfy({ defaults.string(forKey: $0) == "keep" })
        else { print("FAIL station tombstone retained deleted layout or affected other settings"); exit(1) }
        for key in [guideB, viewingB, layoutB, groupB] { defaults.set("keep", forKey: key) }
        defaults.set("keep", forKey: "unrelated")
        let liveA = "vortx.live.layout." + a.uuidString + ".stationPlayback." + store.viewer!.stamp
        let liveB = "vortx.live.layout." + b.uuidString + ".stationPlayback." + store.viewer!.stamp
        let disabledB = "vortx.live.layout." + b.uuidString + ".stationHistoryOff"
        let recentsB = "vortx.live.recents." + b.uuidString
        let presetB = "vortx.audio.savedPreset." + b.uuidString
        let soundB = presetB + ".sound.v1"
        let soundA = "vortx.audio.savedPreset." + a.uuidString + ".sound.v1"
        let otherKey = soundB + ".unrelated"
        for slot in [liveA, liveB, disabledB, recentsB, presetB, soundB, soundA, otherKey] {
            defaults.set(Data([1]), forKey: slot)
        }
        store.reconcile(retaining: [a, b])
        store.reconcile(retaining: [a])
        store.reconcile(retaining: [a, b])
        precondition(defaults.string(forKey: "vortx.local.rewindCaptions.v1." + b.uuidString) == nil)
        precondition(store.rewindCaptionsEnabled(for: store.viewer!))
        precondition(defaults.string(forKey: "vortx.local.postPlay.v1." + b.uuidString) == nil)
        precondition(store.postPlayEnabled(for: store.viewer!))
        precondition(removeB.allSatisfy { defaults.string(forKey: $0) == nil })
        precondition(retainA.allSatisfy { defaults.string(forKey: $0) == "stored" })
        precondition(defaults.data(forKey: secondary) == nil && store.visible(source) == [series, different])
        precondition(defaults.string(forKey: "unrelated") == "keep")
        guard defaults.data(forKey: soundB) == nil, defaults.data(forKey: presetB) == nil,
              defaults.data(forKey: soundA) != nil, defaults.data(forKey: otherKey) != nil else {
            print("FAIL remote deletion retained a sound preference or cleared an unrelated slot")
            exit(1)
        }
        defaults.set(Data([2]), forKey: soundB)
        store.removeDeleted([b.uuidString])
        precondition(defaults.data(forKey: soundB) == nil && defaults.data(forKey: soundA) != nil)
        guard defaults.data(forKey: liveB) == nil, defaults.data(forKey: disabledB) == nil,
              defaults.data(forKey: recentsB) == nil, defaults.data(forKey: liveA) != nil else {
            print("FAIL deleted profile retained station choices or another profile lost its own")
            exit(1)
        }
        precondition([guideB, viewingB, layoutB, groupB].allSatisfy { defaults.string(forKey: $0) == nil })
        precondition([guideA, viewingA, layout, group, alternatives, unrelated].allSatisfy { defaults.string(forKey: $0) == "keep" })
        install(a, account)
        precondition(defaults.string(forKey: guideA) == "keep")
        let previous = store.viewer!
        core.current = .native(nil)
        precondition(store.viewer == nil && store.entries(for: previous).isEmpty)
        install(a, account, "replacement")
        precondition(store.detailData(for: store.viewer!) == nil)
        precondition(defaults.data(forKey: liveA) == nil)
        guard defaults.string(forKey: viewingA) == nil else { print("FAIL retained replaced viewer time"); exit(1) }
        print("PASS live viewing consent and data revoked on roster deletion and binding replacement")
        precondition(store.postPlayEnabled(for: store.viewer!))
        precondition(store.visible(source) == source && store.entries(for: store.viewer!).isEmpty)
        install(a, account)
        precondition(store.entries(for: store.viewer!).isEmpty)
        precondition(store.postPlayEnabled(for: store.viewer!))
        precondition(store.rewindCaptionsEnabled(for: store.viewer!))
        precondition(defaults.string(forKey: tripA) == nil)
        precondition(defaults.string(forKey: guideA) == nil && defaults.string(forKey: layout) == "keep" &&
                     defaults.string(forKey: group) == "keep")
        print("PASS guide deletion, remote roster removal and binding replacement preserve independent layout")
        _ = store.hide(movie, for: store.viewer!)
        install(a, UUID())
        precondition(store.visible(source) == source)
        let next = store.viewer!
        defaults.set("unclaimed", forKey: DevicePlaybackMemory.ownerKey)
        precondition(store.entries(for: next).isEmpty && store.hide(movie, for: next) == nil)
        install(a, account)
        defaults.set(Data("broken".utf8), forKey: key)
        install(a, account)
        let current = store.viewer!
        precondition(store.entries(for: current).isEmpty)
        defaults.writable = false
        precondition(!store.saveDetailData(details, for: current))
        print("PASS detail settings ownership, failed writes, deletion and replacement")
        precondition(store.hide(movie, for: current) == nil && store.visible(source) == source)
        defaults.writable = true
        for n in 0..<RecommendationFeedback.limit {
            let item = MetaPreview(id: "opaque/\(n)", type: "series", name: "Series \(n)")
            precondition(store.hide(item, for: current) != nil)
        }
        let full = store.entries(for: current)
        let undo = store.hide(movie, for: current)!
        precondition(store.entries(for: current).count == RecommendationFeedback.limit)
        precondition(store.undo(undo) && store.entries(for: current) == full)
        defaults.removeObject(forKey: key)
        precondition(store.entries(for: current).isEmpty)
        precondition(!store.restore(full[0], for: current, expectedRevision: store.revision))
        let pending = store.hide(movie, for: current)!
        reopened.install(target: core.current, binding: "original")
        precondition(reopened.hide(series, for: reopened.viewer!) != nil)
        if store.undo(pending) || store.visible(source) != [different] {
            print("FAIL stale undo overwrote a later write to the same local preference")
            exit(1)
        }
        store.reconcile(retaining: [])
        precondition(store.viewer == nil && defaults.data(forKey: key) == nil)
        store.install(target: core.current, binding: "original")
        precondition(store.visible(source) == source && store.hide(movie, for: current) == nil)
        sync.isSignedIn = false
        sync.account = nil
        core.current = .native(.init(profileID: a, credential: .init(scope: .signedOutDevice)))
        store.install(target: core.current, binding: "device")
        precondition(store.viewer == nil)
        defaults.set(DevicePlaybackMemory.signedOutOwner, forKey: DevicePlaybackMemory.ownerKey)
        let guest = store.viewer!
        precondition(store.entries(for: guest).isEmpty)
        precondition(store.hide(movie, for: guest) != nil)
        sync.nativeOwnAccountResyncUnavailable = [a]
        precondition(store.viewer == nil && store.entries(for: guest).isEmpty)
        sync.nativeOwnAccountResyncUnavailable = []
        let active = store.viewer!
        precondition(store.visible(source) == [series, different])
        let unsafeTitle = MetaPreview(id: "safe", type: "movie", name: "https://example.invalid/title")
        precondition(store.hide(unsafeTitle, for: active) == nil)
        let latin = MetaPreview(id: "é", type: "movie", name: "First")
        let decomposed = MetaPreview(id: "e\u{301}", type: "movie", name: "Second")
        precondition(store.hide(latin, for: active) != nil && store.visible([latin, decomposed]) == [decomposed])
        let privateID = "opaque-id-never-a-title"
        let noTitle = MetaPreview(id: privateID, type: "movie", name: privateID)
        if store.hide(noTitle, for: active) == nil || store.entries(for: active).first?.name == privateID {
            print("FAIL missing title either prevented hiding or echoed a provider ID")
            exit(1)
        }
        store.retire()
        precondition(store.viewer == nil && store.entries(for: active).isEmpty)
        print("PASS stale undo, guest isolation, resync, private labels, Unicode and retirement")
        print("PASS viewer, picker, Kids, native rebind, reset, slot reuse, typed opaque IDs, local persistence, bounded undo and individual restore")
    }
}
