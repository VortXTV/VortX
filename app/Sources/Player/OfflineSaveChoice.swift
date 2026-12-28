import Combine
import SwiftUI

/// Bind the command to the accepted frame and physical load that produced this menu.
@MainActor struct OfflineSaveChoice {
    private let source: OfflineSource
    private let input: PlayerReplayTools.Input
    private let viewer: OfflineViewer
    private let session: String
    private let taskID: UUID?
    let title: String
    let detail: String

    init?(stream: CoreStream?, mounted: URL?, meta: PlaybackMeta?, playback: PlayerReplayTools.Input?,
          target: PlaybackMutationTarget, session: String) {
        guard let stream, let mounted, let meta, let playback, playback.current, !playback.upNext,
              let source = OfflineSource(stream: stream, meta: meta, mounted: mounted, duration: playback.duration),
              let viewer = OfflineViewer.current, viewer.target == target else { return nil }
        self.source = source
        self.input = playback
        self.viewer = viewer
        self.session = session
        if let active = OfflineLibrary.shared.transfer(for: viewer) {
            guard active.session == session else { return nil }
            taskID = active.id
            title = String(localized: "Cancel offline save")
            detail = ByteCountFormatter.string(fromByteCount: active.received, countStyle: .file)
        } else {
            taskID = nil
            title = String(localized: "Save for offline")
            detail = source.estimatedBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                ?? String(localized: "Size unknown")
        }
    }

    func perform(ifCurrent fresh: Self?) -> String? {
        guard let fresh, input.matches(fresh.input), session == fresh.session, viewer == fresh.viewer,
              source == fresh.source, taskID == fresh.taskID, viewer.currentlyAdmitted else { return nil }
        if let taskID {
            OfflineLibrary.shared.cancel(taskID, viewer: viewer)
            return nil
        }
        if OfflineLibrary.shared.start(source, viewer: viewer, session: session, mounted: { input.current }) == nil {
            return String(localized: "Check Library → Offline for existing saves.")
        }
        return String(localized: "Saving for offline. Keep this video open.")
    }
}

/// A foreground save belongs to one presentation of one source. Replacing or closing that
/// presentation must also stop a stalled request that has no new chunks to check.
struct OfflinePlayerUpdates: ViewModifier {
    let viewer: OfflineViewer?
    let session: String
    let source: Int
    let episode: Int
    @Environment(\.scenePhase) private var phase
    let notify: (String) -> Void
    let leave: () -> Void

    func body(content: Content) -> some View {
        content
            .onValueChange(of: session) { previous, _ in OfflineLibrary.shared.stop(session: previous) }
            .onValueChange(of: source) { _ in OfflineLibrary.shared.stop(session: session) }
            .onValueChange(of: episode) { _ in OfflineLibrary.shared.stop(session: session) }
            .onValueChange(of: phase) { phase in
                if phase == .background { OfflineLibrary.shared.stop(session: session) }
            }
            .onDisappear { OfflineLibrary.shared.stop(session: session) }
            .onReceive(OfflineLibrary.shared.completed) { result in
                if result.session == session, result.viewer.currentlyAdmitted { notify(result.message) }
            }
            .onReceive(RecommendationFeedback.shared.$revision.dropFirst().map { _ in () }
                .merge(with: NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged).map { _ in () })
                .receive(on: DispatchQueue.main)) { _ in
                if let viewer, !viewer.currentlyAdmitted { leave() }
            }
    }
}
