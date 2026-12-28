import SwiftUI
import AVFoundation

// Extra signature stubs for scripts/test-live-guide-views.sh, on top of ForYouViewStubs.swift and
// NetworkShareViewStubs.swift. Each mirrors the real declaration's name and shape; behavior is irrelevant.

extension ThemeManager { var effectiveTextScale: Double { 1 } }

#if os(iOS)
extension EnvironmentValues { var cinemaCompactBottomInset: CGFloat { 0 } }
#endif

extension Theme.Palette {
    static let surface1 = Color.gray
    @MainActor static var onAccent: Color { .white }
}

extension View {
    func vortxGlassListRow<S: InsettableShape>(in shape: S) -> some View { self }
    func vortxGlassActive<S: InsettableShape>(
        _ active: Bool, tint: Color = Theme.Palette.accent, in shape: S
    ) -> some View { self }
}

enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

struct CoreBoardRow: Identifiable {
    let id: String
    let title: String
    let type: String
    let items: [CoreMeta]
    let engineIndex: Int
}

// Keep the mounted item, time ranges, date seeks and asset loading on the real platform SDK.
struct PlayerLoadToken: Equatable {}
struct PlaybackMeta { let type, libraryId, videoId: String }
struct SourceOrigin { let engineBase: String? }
struct CoreStream: Decodable, Equatable, Sendable { let url, ytId: String?; let isTorrent, isUsenet: Bool }
struct CoreMetaDetails {
    struct Content { let ready: CoreMetaItem? }
    struct Path { let type, id, resource: String }
    struct Request { let base: String; let path: Path }
    struct Entry { let request: Request; let content: Content? }
    let metaItems: [Entry]
}
extension CoreBridge {
    @MainActor static var guideFixture: CoreMetaDetails?
    @MainActor var metaDetails: CoreMetaDetails? { Self.guideFixture }
}
@MainActor final class AVPlayerEngineController {
    let player = AVPlayer()
    var isRemuxMounted = false
    var nativeMediaAdmission: (@Sendable () -> Bool)?
    var currentItemGeneration: UInt64 = 0
    var activeLoadToken: PlayerLoadToken?
}

#if os(tvOS)
struct DetailView: View {
    let type: String
    let id: String
    var body: some View { Text(id) }
}
#endif
