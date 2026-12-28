import SwiftUI

// The app's account authority and transport stay outside the offline renderer fixture.
@MainActor final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()
    @Published var sourceBadgeViewer: SourceBadgeViewer?
    var captures = 0
    func capturePlayback() { captures += 1 }
}
@MainActor final class VortXSyncManager: ObservableObject {
    static let shared = VortXSyncManager()
    static func suppressHousekeeping(_ changes: @escaping @MainActor () -> Void) { changes() }
}
@MainActor final class RecommendationFeedback: ObservableObject {
    static let shared = RecommendationFeedback()
    struct Viewer: Equatable {
        let stamp: String
        let epoch = UUID()
    }
    @Published var revision = 0
    @Published var viewer: Viewer? = Viewer(stamp: "adult") { didSet { revision &+= 1 } }
}
@MainActor enum PlayerActionSettings {
    static var canEdit = true
}
enum PinnedHTTPClient {
    struct Limits {
        var maximumBodyBytes = 0
        var maximumStreamBytes = 0
        var maximumWireBytes = 0
        var timeout = 0.0
    }
    struct Response { let statusCode: Int; let body: Data }
    static func execute(_ request: URLRequest, limits: Limits) async throws -> Response {
        fatalError("Preview must stay offline")
    }
}
#if os(tvOS)
struct ChipButtonStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
#endif
