import SwiftUI

// Extra signature stubs for scripts/test-network-share-views.sh, on top of ForYouViewStubs.swift. Each
// mirrors the real declaration's name, labels and shape; behavior is irrelevant.

extension Theme.Radius { static let control: CGFloat = 12 }

extension View {
    func vortxDialogSurface() -> some View { self }
    func vortxGlassField<S: InsettableShape>(in shape: S) -> some View { background(shape.fill(Color.gray)) }
}

struct PrimaryActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

enum CredentialMutationResult: Equatable, Sendable { case success, failure }

enum CredentialDurableReadResult: Equatable, Sendable { case value(String), missing, failure }

#if !NEXTCLOUD_TV_SHARE_VIEWS
enum Keychain {
    static func confirmedString(_ account: String) -> CredentialDurableReadResult { .missing }
    @discardableResult static func set(_ value: String?, for account: String) -> CredentialMutationResult { .success }
}
#endif

#if os(tvOS)
struct TVShareMusic: View {
    init?(share: NetworkShare, folder: URL?, listing: NetworkShareListing?) { return nil }
    var body: some View { EmptyView() }
}

struct PlaybackRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    var headers: [String: String]? = nil
    var forceMPV: Bool = false
    var shareCaptions: NetworkShareCaptions? = nil
}

final class PlayerPresenter: ObservableObject {
    @Published var request: PlaybackRequest?
}
#else
struct iOSPlayerLaunch: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    var headers: [String: String]? = nil
    var shareCaptions: NetworkShareCaptions? = nil
}
#endif

#if NEXTCLOUD_TV_SHARE_VIEWS
extension CoreBridge.NativePlaybackReadCapability {
    struct Facade {
        struct Scope { let ownerProfileID: String = "" }
        let scope = Scope()
    }
    var facadeBinding: Facade { Facade() }
}
#endif
extension UserProfile {
    var isOwner: Bool { false }
    var id: UUID { UUID() }
    var pin: String? { nil }
}
extension ProfileStore {
    var needsPicker: Bool { false }
}
enum PreparedEpisodePickPolicy {
    struct ProfileLock: Equatable, Sendable {
        let profileID: UUID
        let pin: String?
        let isKids: Bool
    }
}
enum PlaybackMutationTarget: Equatable, Sendable {
    struct Binding: Equatable, Sendable {
        struct Credential: Equatable, Sendable { let namespace: String }
        let profileID: UUID
        let credential: Credential
        let accountGeneration: UUID?
    }
    case native(Binding?)
    static func capture(core: CoreBridge) -> Self { .native(nil) }
    func stillOwnsCurrentContext(core: CoreBridge) -> Bool { true }
}
