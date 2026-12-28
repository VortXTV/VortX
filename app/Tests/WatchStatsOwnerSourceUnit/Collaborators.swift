import Combine
import Foundation

// Synthetic applications of the viewer and history read ports. The visit, reader
// admission, epoch and calendar stay on their production paths.
@MainActor final class RecommendationFeedback: ObservableObject {
    static let shared = RecommendationFeedback()
    struct Viewer: Equatable { let target = UUID() }
    @Published var viewer: Viewer? = Viewer()
}

@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    let homeHistoryPublished = PassthroughSubject<UUID, Never>()
    let homeProfilePublished = PassthroughSubject<UUID, Never>()
    struct NativePlaybackReadCapability {
        let source: UUID
        @MainActor func isCurrent() -> Bool { source == CoreBridge.shared.source }
    }
    struct Snapshot: Sendable {
        let playback: VortxJSON
        let library: VortxJSON
    }
    var source = UUID()
    var reads = 0
    var changeOnRead = false
    var erase = false
    var onRead: (() -> Void)?
    func captureNativePlaybackReadCapability(_ target: UUID) -> NativePlaybackReadCapability? {
        guard RecommendationFeedback.shared.viewer?.target == target else { return nil }
        return .init(source: source)
    }
    func historyFileSnapshot(for reader: NativePlaybackReadCapability) -> Snapshot? {
        reads += 1
        if changeOnRead { source = UUID() }
        let removed = erase
        onRead?()
        let mark = VortxJSON.object(["metaId": .string("aa"), "type": .string("movie"),
                                     "name": .string("Example"), "watched": .bool(true), "updatedAt": .integer(1)])
        return Snapshot(playback: .object(["history": .array(removed ? [] : [mark]),
                                           "continueWatching": .array([]), "resumeById": .object([:])]),
                        library: .object([:]))
    }
}
