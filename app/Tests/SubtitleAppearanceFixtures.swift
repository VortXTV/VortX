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
