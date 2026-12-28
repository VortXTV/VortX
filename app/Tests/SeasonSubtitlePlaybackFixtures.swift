import Combine
import Foundation

// Only the account and renderer edges are synthetic. No singleton reaches a real viewer or session.
struct PlaybackMeta: Hashable, Sendable {
    let type, libraryId, videoId: String
    let season, episode: Int?
}
struct PlayerLoadToken: Hashable, Sendable { let id = UUID() }
struct PlaybackMutationTarget: Sendable, Equatable { let profileID: UUID }
enum FixtureScope: Sendable { case account(UUID), signedOutDevice }
struct FixtureCredential: Sendable {
    let namespace: String
    let scope: FixtureScope
}
struct DownloadRecord: Sendable {
    enum State: Sendable { case completed, failed }
    var state = State.completed
    var ownerUnknown: Bool?
    var queuedSignedOut: Bool?
    var heldForOwner: Bool?
    var ownerAccountID: String?
    let playbackMeta: PlaybackMeta
}
struct FixtureBinding: Sendable { let profileID: UUID; let credential: FixtureCredential }

@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    @Published var nativePlaylistChangeRevision = 0
    var installation = DownloadSubtitleLifetime()
    struct NativePlaybackReadCapability: Sendable {
        let binding: FixtureBinding
        let installation: DownloadSubtitleLifetime
        func owns(_ target: PlaybackMutationTarget) -> Bool { binding.profileID == target.profileID }
        func isCurrent() -> Bool { installation.isCurrent }
        func permitsSeasonSubtitles() -> Bool { isCurrent() }
    }
    func captureNativePlaybackReadCapability(_ target: PlaybackMutationTarget) -> NativePlaybackReadCapability? {
        .init(binding: .init(profileID: target.profileID, credential: .init(namespace: "fixture-a", scope: .account(target.profileID))),
              installation: installation)
    }
}

@MainActor enum SceneCareAccess {
    static let ownerChanged = Notification.Name("fixture.ownerChanged")
    static var lifetime = DownloadSubtitleLifetime()
    static var roster = "fixture-roster"
    static var viewer = "fixture-viewer"
    static var admitted = true

    static func seasonBinding(for target: PlaybackMutationTarget)
        -> (roster: String, viewer: String, lifetime: DownloadSubtitleLifetime)? {
        guard admitted, ProfileStore.shared.activeID == target.profileID else { return nil }
        return (roster, viewer, lifetime)
    }
}

struct PlayerSubtitleAlignmentOwner: Sendable {
    let applicationEpoch = UUID()
    @MainActor static func capture(core: CoreBridge, target: PlaybackMutationTarget) -> Self? { .init() }
}

enum SubtitlePoolClient {
    struct ContributionLoad: Sendable {
        let token: PlayerLoadToken
        let lifetime = DownloadSubtitleLifetime()
        var isCurrent: Bool { lifetime.isCurrent }
    }
}

@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    func captureSubtitleContributionLoad(for: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad?
}

@MainActor class SeasonPlayer: PlayerEngine {
    var load = SubtitlePoolClient.ContributionLoad(token: PlayerLoadToken())
    var activeLoadToken: PlayerLoadToken? { load.token }
    func captureSubtitleContributionLoad(for token: PlayerLoadToken) -> SubtitlePoolClient.ContributionLoad? {
        token == load.token ? load : nil
    }
}

enum LegacyWatchOwnership {
    static func applicationEpochIsCurrent(_ id: UUID) -> Bool { true }
}
struct UserProfile: Sendable { let id: UUID; var isKids: Bool }
@MainActor final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()
    @Published var activeID: UUID?
    @Published var profiles: [UserProfile] = []
    @Published var pickedThisLaunch = true
    var needsPicker = false
    struct Prompt { var pinChallenge: Bool? }
    func pickerPresentation() -> Prompt { Prompt() }
    var active: UserProfile? { profiles.first }
    static func activeIsKids() -> Bool { false }
}
enum VortXSyncManager { static let credentialScopeDidChangeNote = Notification.Name("synthetic") }
enum Theme { enum Space { static let sm: CGFloat = 8 } }

@MainActor struct DownloadSubtitleOwner {
    let capability: CoreBridge.NativePlaybackReadCapability
    let slot: DownloadSubtitleFile
    func isCurrent() -> Bool { capability.isCurrent() }
}

@MainActor final class MPVMetalViewController: SeasonPlayer {
    var withdrawals = 0
    func isDownloadSubtitle(track: Int, load: PlayerLoadToken) -> Bool { track == 4 && activeLoadToken == load }
    func withdrawExpiredDownloadSubtitle(load: PlayerLoadToken) { withdrawals += 1 }
}

@MainActor final class AVPlayerEngineController: SeasonPlayer {
    static let externalSubtitleTrackID = 5
    var externalLocalSubtitleID: URL?
    var withdrawals = 0
    func withdrawExpiredDownloadSubtitle(load: PlayerLoadToken, file: URL) {
        if file == externalLocalSubtitleID { withdrawals += 1 }
    }
}
