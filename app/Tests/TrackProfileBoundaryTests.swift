import Foundation
import SwiftUI

// RAM-only boundaries for the production settings, profile gate, chooser and selectors.
// The test never creates a view or opens a real defaults suite.
final class UserDefaults: @unchecked Sendable {
    static let standard = UserDefaults()
    var values: [String: Any] = [:]
    func object(forKey key: String) -> Any? { values[key] }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any, forKey key: String) { values[key] = value }
}
enum SubtitleTimingContract {
    static let SETTING_NATIVE_KEY = "fixture"
    static let AUTO_TIMING_DEFAULT = true
}
enum Theme {
    enum Space { static let sm: CGFloat = 8 }
    enum Typography { static let label = Font.caption, cardTitle = Font.headline }
    enum Palette { static let textPrimary = Color.primary, textSecondary = Color.secondary, accent = Color.orange }
}
struct ChipButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
struct PlaybackMeta { let libraryId: String, type: String }
struct Metadata { let id: String, genres: [String]; var type = "series" }
struct Details { let meta: Metadata? }
struct Credential {
    enum Scope: Equatable { case signedOutDevice, account(UUID) }
    var scope: Scope
}
enum PlaybackMutationTarget {
    struct Owner { let profileID: UUID, credential: Credential }
    case native(Owner?)
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool {
        guard case .native(let owner?) = self, case .native(let live?) = core.target else { return false }
        return owner.credential.scope == live.credential.scope && owner.profileID == live.profileID
    }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var target = PlaybackMutationTarget.native(nil)
    var metaDetails: Details?
    func captureNativePlaybackTarget() -> PlaybackMutationTarget { target }
    // A sync of the same viewer keeps this answer; the fixtures here have no sync running.
    func captureNativeViewerTarget() -> PlaybackMutationTarget { captureNativePlaybackTarget() }
}
@MainActor final class ProfileStore {
    struct Profile { let id: UUID; var isKids = false }
    struct Picker { var pinChallenge: Int? }
    static let shared = ProfileStore()
    var needsPicker = false
    var active: Profile?
    var challenge: Int?
    func pickerPresentation() -> Picker { Picker(pinChallenge: challenge) }
    static func activeIsKids() -> Bool { shared.active?.isKids ?? false }
}
@MainActor final class VortXSyncManager {
    struct Account { let id: String }
    static let shared = VortXSyncManager()
    var account: Account?
    var isSignedIn: Bool { account != nil }
}
enum DevicePlaybackMemory {
    static let signedOutOwner = "device"
    static let ownerKey = "device.owner"
}
enum SubtitlePoolClient { struct ContributionLoad { let isCurrent: Bool, token: Int } }
protocol PlayerEngine: AnyObject { var activeLoadToken: Int? { get } }
final class MPVMetalViewController: PlayerEngine {
    var activeLoadToken: Int?
    func isMountedAddonSubtitle(track: Int, load: Int, url: URL, key: String) -> Bool { false }
}
final class AVPlayerEngineController: PlayerEngine {
    var activeLoadToken: Int?
    static let externalSubtitleTrackID = 100
    var externalLocalSubtitleID: URL?
}

@main enum TrackProfileBoundaryTests {
    @MainActor static func main() throws {
        let core = CoreBridge(), profile = UUID(), second = UUID(), account = UUID(), replacement = UUID()
        let defaults = UserDefaults.standard
        let viewer = PlaybackMutationTarget.native(.init(profileID: profile, credential: .init(scope: .account(account))))
        core.target = viewer
        let store = ProfileStore.shared, sync = VortXSyncManager.shared
        store.active = .init(id: profile)
        sync.account = .init(id: account.uuidString.lowercased())
        let title = PlaybackMeta(libraryId: "tt100", type: "series")
        let options = ProfileTrackOptions(audio: "pt-br", captions: "fr-ca", hearing: .prefer,
                                          anime: true, animeFullCaptions: true)
        defaults.values = [ProfileTrackOptions.key(profile): try JSONEncoder().encode(options),
                           TrackPreferences.Key.audio: "en", TrackPreferences.Key.subtitle: "de"]
        func read() -> TrackPreferences {
            PlayerAutomaticCaptionChoice.preferences(target: viewer, core: core, media: title)
        }
        func refused() -> Bool { read() == .current }
        precondition(refused())
        defaults.values[DevicePlaybackMemory.ownerKey] = account.uuidString.lowercased()
        precondition(read().initialAudioLanguages.first == "pt-br" && read().subtitleLanguages.first == "fr-ca")
        let blocked = [AddonSubtitle(id: "0", url: "", lang: "fr-CA", addonName: "", installedBaseURL: URL(fileURLWithPath: "/"),
                                     releaseName: "Commentary"),
                       AddonSubtitle(id: "1", url: "", lang: "fr-FR", addonName: "", installedBaseURL: URL(fileURLWithPath: "/"),
                                     releaseName: "SDH")]
        let eligible = [AddonSubtitle(id: "2", url: "", lang: "fra_CA", addonName: "", installedBaseURL: URL(fileURLWithPath: "/"),
                                      releaseName: "Plain"),
                        AddonSubtitle(id: "3", url: "", lang: "fr-CA", addonName: "", installedBaseURL: URL(fileURLWithPath: "/"),
                                      releaseName: "SDH")]
        let picked = PlayerAutomaticCaptionChoice.dialogue(in: blocked + eligible, languages: read().subtitleLanguages,
                                                           preferences: read(), target: viewer, core: core)
        precondition(picked?.id == "3")
        core.metaDetails = .init(meta: .init(id: "tt100", genres: ["Anime"]))
        precondition(read().audioLanguages.first == "ja" && read().forcedPolicy == .always)
        core.metaDetails = .init(meta: .init(id: "tt100", genres: ["Anime"], type: "movie"))
        precondition(read().audioLanguages.first == "pt-br")
        for kind in ["channel", "tv", "live", "events", "trailer"] {
            let broadcast = PlaybackMeta(libraryId: "kitsu:99", type: kind)
            let session = PlayerAutomaticCaptionChoice.preferences(target: viewer, core: core, media: broadcast)
            precondition(session.audioLanguages.first == "pt-br")
        }
        core.metaDetails = .init(meta: .init(id: "tt200", genres: ["Anime"]))
        precondition(read().audioLanguages.first == "pt-br")
        store.needsPicker = true
        precondition(refused())
        store.needsPicker = false
        store.challenge = 9
        precondition(refused())
        store.challenge = nil
        store.active?.isKids = true
        precondition(refused())
        store.active = .init(id: second)
        precondition(refused())
        store.active = .init(id: profile)
        sync.account = .init(id: replacement.uuidString.lowercased())
        precondition(refused())
        defaults.values[DevicePlaybackMemory.ownerKey] = replacement.uuidString.lowercased()
        core.target = .native(.init(profileID: profile, credential: .init(scope: .account(replacement))))
        precondition(refused())
        core.target = .native(.init(profileID: profile, credential: .init(scope: .signedOutDevice)))
        precondition(PlayerAutomaticCaptionChoice.preferenceProfile(core.target, core: core) == nil)
        sync.account = nil
        precondition(PlayerAutomaticCaptionChoice.preferenceProfile(core.target, core: core) == nil)
        defaults.values[DevicePlaybackMemory.ownerKey] = DevicePlaybackMemory.signedOutOwner
        precondition(PlayerAutomaticCaptionChoice.preferenceProfile(core.target, core: core) == profile)
        print("PASS current title, installed SDH, locked, kids, stale viewer, account reuse and signed-out device boundaries")
    }
}
