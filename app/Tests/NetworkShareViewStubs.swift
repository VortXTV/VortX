import SwiftUI

// Extra signature stubs for scripts/test-network-share-views.sh, on top of ForYouViewStubs.swift. Each
// mirrors the real declaration's name, labels and shape; behavior is irrelevant.

extension Theme.Radius { static let control: CGFloat = 12 }

extension View {
    func vortxGlassField<S: InsettableShape>(in shape: S) -> some View { background(shape.fill(Color.gray)) }
}

struct PrimaryActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

enum CredentialMutationResult: Equatable, Sendable { case success, failure }

enum CredentialDurableReadResult: Equatable, Sendable { case value(String), missing, failure }

enum Keychain {
    static func confirmedString(_ account: String) -> CredentialDurableReadResult { .missing }
    @discardableResult static func set(_ value: String?, for account: String) -> CredentialMutationResult { .success }
}

#if os(tvOS)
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

extension UserProfile {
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
struct PlaybackMutationTarget: Equatable, Sendable {
    static func capture(core: CoreBridge) -> Self { Self() }
    func stillOwnsCurrentContext(core: CoreBridge) -> Bool { true }
}
