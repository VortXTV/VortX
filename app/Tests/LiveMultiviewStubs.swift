import Combine
import Foundation
import SwiftUI

// Signatures for the isolated Live TV view checks. The transport and player
// frameworks, playback gate and two Live TV surfaces are production code.
extension View { func vortxSelfFocusButton() -> some View { buttonStyle(PlainButtonStyle()) } }

#if !os(tvOS)
extension View {
    func platformFullScreenPlayerCover<Item: Identifiable, C: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> C) -> some View {
        self
    }
}
#endif

extension CoreDescriptor.Manifest { var id: String? { nil } }
extension CoreDescriptor { var liveAllowance: CoreMeta.LiveAllowance? { nil } }

extension CoreStream {
    var isCommunityJavaScriptProvider: Bool { false }
    var communityPlaybackGrant: UUID? { nil }
    var vortxProvider: String? { nil }
    var requestHeaders: [String: String]? { nil }
}
enum DiagnosticsLog { static func log(_ category: String, _ text: String) {} }
enum DebridPublicURLPolicy { static func permits(_ url: URL) -> Bool { false } }
@MainActor final class CatalogPreferences {
    static let shared = CatalogPreferences()
    var regionOverride: String?
}
@MainActor final class WatchPartyLobby: ObservableObject {
    static let shared = WatchPartyLobby()
    @Published private(set) var connected = false
}
#if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
@MainActor final class GoogleCastManager: ObservableObject {
    static let shared = GoogleCastManager()
    struct State { var owned = false, connecting = false, suspended = false }
    @Published private(set) var state = State()
}
#endif
#if os(iOS) || os(tvOS)
enum AVPlayerAudioSession { static func activateForMovie(airPlayVideo: Bool = false) {} }
#endif
